import assert from "node:assert/strict";
import { setMaxListeners } from "node:events";
import { Client, columns } from "../src/client.ts";
import { where } from "../src/ask.ts";
import { Node } from "../src/node.ts";
import { Store } from "../src/store.ts";
import { ticker } from "./control.ts";
import { HELD_WITHIN, OpfsVolume, storePath, take } from "../src/volume-opfs.ts";
import { MemoryVolume, StoreLocked } from "../src/volume.ts";
import { loadModule } from "../src/wasm.ts";
import type { Op, Report } from "../src/worker.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const module = await loadModule();
const sleep = (ms: number) => new Promise((done) => setTimeout(done, ms));
const HELD = "Access Handles cannot be created if there is another open Access Handle or Writable stream associated with the same file.";

const open = new Set<Handle>();
let refused = 0;
let failFlush: string | undefined;
let failClose: string | undefined;
const heldForEver = new Set<string>();
const heldOnce = new Set<string>();
let writes = 0;
const flushes = new Map<string, number>();
const pauses = new Map<string, { reached: () => void; release: Promise<void> }>();

class Handle {
  readonly file: Entry;
  constructor(file: Entry) {
    this.file = file;
    open.add(this);
  }
  #check(): void {
    if (!open.has(this)) throw new DOMException("closed", "InvalidStateError");
  }
  read(into: Uint8Array, { at }: { at: number }): number {
    this.#check();
    const n = Math.max(0, Math.min(into.length, this.file.data.length - at));
    into.set(this.file.data.subarray(at, at + n));
    return n;
  }
  write(bytes: Uint8Array, { at }: { at: number }): number {
    writes++;
    this.#check();
    if (at + bytes.length > this.file.data.length) {
      const grown = new Uint8Array(at + bytes.length);
      grown.set(this.file.data);
      this.file.data = grown;
    }
    this.file.data.set(bytes, at);
    return bytes.length;
  }
  getSize(): number {
    return this.file.data.length;
  }
  truncate(size: number): void {
    this.#check();
    const cut = new Uint8Array(size);
    cut.set(this.file.data.subarray(0, Math.min(size, this.file.data.length)));
    this.file.data = cut;
  }
  flush(): void {
    this.#check();
    if (failFlush === "*" || failFlush === this.file.name) throw new DOMException("the disk is full", "QuotaExceededError");
    flushes.set(this.file.path, (flushes.get(this.file.path) ?? 0) + 1);
  }
  close(): void {
    if (failClose === this.file.name) throw new DOMException("it could not be closed", "UnknownError");
    open.delete(this);
    if (this.file.handle === this) this.file.handle = undefined;
  }
}

class Entry {
  readonly kind = "file";
  readonly name: string;
  readonly path: string;
  data = new Uint8Array(0);
  handle?: Handle;
  constructor(name: string, path: string) {
    this.name = name;
    this.path = path;
  }
  async createSyncAccessHandle(): Promise<Handle> {
    await Promise.resolve();
    if (this.handle || heldForEver.has(this.path) || heldOnce.delete(this.path)) {
      refused++;
      throw new DOMException(HELD, "NoModificationAllowedError");
    }
    const h = (this.handle = new Handle(this));
    const pause = pauses.get(this.path);
    if (pause) pauses.delete(this.path), pause.reached(), await pause.release;
    return h;
  }
}

class Dir {
  readonly kind = "directory";
  readonly path: string;
  entries = new Map<string, Dir | Entry>();
  constructor(path: string) {
    this.path = path;
  }
  async getDirectoryHandle(name: string, o?: { create?: boolean }): Promise<Dir> {
    let e = this.entries.get(name);
    if (!e && o?.create) this.entries.set(name, (e = new Dir(this.path + "/" + name)));
    if (!(e instanceof Dir)) throw new DOMException(name, e ? "TypeMismatchError" : "NotFoundError");
    return e;
  }
  async getFileHandle(name: string, o?: { create?: boolean }): Promise<Entry> {
    let e = this.entries.get(name);
    if (!e && o?.create) this.entries.set(name, (e = new Entry(name, this.path + "/" + name)));
    if (!(e instanceof Entry)) throw new DOMException(name, e ? "TypeMismatchError" : "NotFoundError");
    return e;
  }
  async removeEntry(name: string): Promise<void> {
    const e = this.entries.get(name);
    if (!e) throw new DOMException(name, "NotFoundError");
    if (e instanceof Entry && e.handle) throw new DOMException(HELD, "NoModificationAllowedError");
    this.entries.delete(name);
  }
  async *[Symbol.asyncIterator](): AsyncIterator<[string, Dir | Entry]> {
    for (const pair of this.entries) yield pair;
  }
}
const root = new Dir("");

function pause(store: string, name: string): { reached: Promise<void>; release: () => void } {
  let reached!: () => void, release!: () => void;
  const was = new Promise<void>((done) => (reached = done));
  pauses.set(`/zsp/${store}/${name}`, { reached, release: new Promise<void>((done) => (release = done)) });
  return { reached: was, release };
}

const held = (store: string) => [...open].filter((h) => h.file.path.startsWith(`/zsp/${store}/`)).length;

const locks = new Set<string>();
const lines = new Map<string, (() => void)[]>();
function request<T>(name: string, a: { signal?: AbortSignal } | (() => T | Promise<T>), b?: () => T | Promise<T>): Promise<T> {
  const f = (typeof a === "function" ? a : b)!;
  const signal = typeof a === "function" ? undefined : a.signal;
  return new Promise<T>((resolve, reject) => {
    const grant = () => {
      locks.add(name);
      setTimeout(async () => {
        try {
          resolve(await f());
        } catch (e) {
          reject(e);
        } finally {
          locks.delete(name);
          lines.get(name)?.shift()?.();
        }
      });
    };
    if (!locks.has(name)) return grant();
    const line = lines.get(name) ?? (lines.set(name, []), lines.get(name)!);
    line.push(grant);
    signal?.addEventListener("abort", () => {
      const at = line.indexOf(grant);
      if (at >= 0) line.splice(at, 1), reject(new DOMException("given up", "AbortError"));
    });
  });
}

const channels = new Map<string, Set<Channel>>();
let between: ((from: Channel, to: Channel, data: unknown, hear: () => void) => void) | undefined;
class Channel {
  readonly name: string;
  onmessage: ((e: { data: unknown }) => void) | null = null;
  constructor(name: string) {
    this.name = name;
    (channels.get(name) ?? (channels.set(name, new Set()), channels.get(name)!)).add(this);
  }
  postMessage(data: unknown): void {
    for (const c of channels.get(this.name) ?? []) {
      if (c === this) continue;
      const copy = structuredClone(data);
      const hear = () => c.onmessage?.({ data: copy });
      if (between) between(this, c, copy, hear);
      else setTimeout(hear);
    }
  }
  close(): void {
    channels.get(this.name)?.delete(this);
  }
}

Object.defineProperty(globalThis, "navigator", { value: { storage: { getDirectory: async () => root }, locks: { request } }, configurable: true });
Object.defineProperty(globalThis, "BroadcastChannel", { value: Channel, configurable: true });
Object.defineProperty(globalThis, "FileSystemFileHandle", { value: Entry, configurable: true });

let workers = 0;
let making: Promise<unknown> = Promise.resolve();
let importing = 0;
function worker(): Promise<{ said: Report[]; tell: (data: unknown) => Promise<void>; watch: (f: (r: Report) => void) => void }> {
  importing++;
  const made = making.then(workerNow).finally(() => importing--);
  making = made.catch(() => {});
  return made;
}
async function workerNow() {
  const said: Report[] = [];
  let onSaid: ((r: Report) => void) | undefined;
  const awaited = new Map<number, () => void>();
  const scope = {
    location: { href: "file:///" },
    onmessage: null as ((e: { data: unknown }) => Promise<void>) | null,
    postMessage: (r: Report) => {
      said.push(r), onSaid?.(r);
      if ("answer" in r) awaited.get(r.answer)?.(), awaited.delete(r.answer);
    },
  };
  Object.defineProperty(globalThis, "self", { value: scope, configurable: true });
  await import(`../src/worker.ts?${++workers}`);
  const on = scope.onmessage!;
  return {
    said,
    tell: async (data: unknown) => {
      const id = (data as { ask?: number }).ask;
      const answer = id === undefined ? undefined : new Promise<void>((r) => awaited.set(id, r));
      await on({ data });
      await answer;
    },
    watch: (f: (r: Report) => void) => void (onSaid = f),
  };
}
const answered = (said: Report[], id: number) => said.find((r) => "answer" in r && r.answer === id) as { answer: number; value?: unknown; error?: string; name?: string } | undefined;
async function until(what: string, f: () => boolean, ms = 5000): Promise<void> {
  for (const t = performance.now(); !f(); await sleep(1)) if (performance.now() - t > ms) throw new Error(`not in time: ${what}`);
}
const HANG = 20000;
async function ends(p: Promise<unknown>): Promise<void> {
  let guard: ReturnType<typeof setTimeout> | undefined;
  await Promise.race([p, new Promise((done) => (guard = setTimeout(done, HANG)))]);
  clearTimeout(guard);
}

{
  for (const name of ["NoModificationAllowedError", "InvalidStateError"]) {
    let tries = 0, waited = 0;
    const got = await take("f", async () => (++tries < 4 ? Promise.reject(new DOMException(HELD, name)) : "handle"), (ms) => ((waited += ms), sleep(ms).then(() => true)));
    assert.equal(got, "handle");
    assert.equal(tries, 4);
    assert(waited < 200, `it waited longer than it had to: ${waited} ms between tries`);
  }
  let tries = 0;
  await assert.rejects(take("f", async () => (tries++, Promise.reject(new DOMException("no", "NotAllowedError"))), async () => true), { name: "NotAllowedError" });
  assert.equal(tries, 1);
  const t = performance.now();
  let waited = 0;
  const wait = (ms: number) => ((waited += ms) < 600 ? sleep(ms).then(() => true) : Promise.resolve(false));
  const e = await take("f", () => Promise.reject(new DOMException(HELD, "NoModificationAllowedError")), wait, 300).catch((e) => e);
  const took = performance.now() - t;
  assert(waited < 600, `said to be locked after asking to wait ${waited} ms between tries, within 300`);
  assert(e instanceof StoreLocked && e.name === "StoreLocked", String(e));
  assert.equal((e.cause as DOMException).name, "NoModificationAllowedError");
  assert(took >= 300, `said to be locked after ${took} ms`);
}

{
  const volume = await OpfsVolume.at("zsp/held");
  const entry = await (await (await root.getDirectoryHandle("zsp")).getDirectoryHandle("held")).getFileHandle("tree", { create: true });
  const other = await entry.createSyncAccessHandle();
  setTimeout(() => other.close(), 30);
  const before = refused;
  const f = (await volume.open("tree", true))!;
  assert(refused > before, "it was never held");
  f.close();
  const another = await entry.createSyncAccessHandle();
  const fresh = await OpfsVolume.at("zsp/held");
  const control = ticker();
  const t = performance.now();
  await assert.rejects(fresh.open("tree", true), (e) => e instanceof StoreLocked);
  const took = performance.now() - t;
  const late = control.stop();
  assert(took >= HELD_WITHIN, `said to be locked after ${took} ms`);
  assert(took - HELD_WITHIN - late < 500, `said to be locked after ${took.toFixed(0)} ms, a timer beside it ${late.toFixed(0)} ms late at worst`);
  const letGo = await OpfsVolume.at("zsp/held");
  let e: unknown;
  const opening = letGo.open("tree", true).catch((x) => x).then((x) => (e = x));
  await sleep(20);
  letGo.close();
  await new Promise((done) => setImmediate(done));
  assert(e !== undefined, "it went on waiting once the volume was let go of");
  await opening;
  assert(!(e instanceof StoreLocked) && (e as DOMException).name === "NoModificationAllowedError", String(e));
  another.close();
}

{
  const volume = await OpfsVolume.at("zsp/episode");
  heldOnce.add("/zsp/episode/a");
  (await volume.open("a", true))!.close();
  await sleep(HELD_WITHIN + 50);
  heldOnce.add("/zsp/episode/b");
  const before = refused;
  (await volume.open("b", true))!.close();
  assert.equal(refused, before + 1, "found held once, and had at the next try");
  await sleep(HELD_WITHIN + 50);
  const dir = await (await root.getDirectoryHandle("zsp")).getDirectoryHandle("episode");
  const other = await (await dir.getFileHandle("a")).createSyncAccessHandle();
  setTimeout(() => other.close(), 30);
  await volume.remove("a");
  assert(!dir.entries.has("a"));
}

{
  const dir = await (await root.getDirectoryHandle("zsp")).getDirectoryHandle("removing", { create: true });
  const held = await (await dir.getFileHandle("00000003.log", { create: true })).createSyncAccessHandle();
  const volume = await OpfsVolume.at("zsp/removing");
  setTimeout(() => held.close(), 30);
  await volume.remove("00000003.log");
  assert(!dir.entries.has("00000003.log"), "a file held a while was not removed");
  const f = (await volume.open("tree", true))!;
  const slow = pause("removing", "find");
  const opening = volume.open("find", true).catch((e) => e);
  await slow.reached;
  volume.close();
  assert.equal(open.size - [...open].filter((h) => !h.file.path.startsWith("/zsp/removing/")).length, 1, "only what is being had is open");
  slow.release();
  assert(String(await opening).includes("let go of"), "a file had as its volume was let go of was handed over");
  assert.equal([...open].filter((h) => h.file.path.startsWith("/zsp/removing/")).length, 0, "a file of a volume let go of was left open");
  void f;
}

{
  const dir = await (await root.getDirectoryHandle("zsp", { create: true })).getDirectoryHandle("locked", { create: true });
  const other = await (await dir.getFileHandle("tree", { create: true })).createSyncAccessHandle();
  const w = await worker();
  await w.tell({ open: { name: "locked" } });
  await w.tell({ ask: 1, op: "identity", args: [] });
  assert.equal(answered(w.said, 1)?.name, "StoreLocked", JSON.stringify(answered(w.said, 1)));
  assert(w.said.some((r) => "failed" in r && r.name === "StoreLocked"), "its tab was not told the store is locked");
  await until("the lock is let go of", () => !locks.has("zsp:locked"));
  other.close();
}

{
  const volume = await OpfsVolume.at("zsp/inflight");
  failFlush = "device.1";
  const segment = pause("inflight", "00000000.log");
  let failed: unknown;
  const opening = Node.open({ volume, module }).catch((e) => (failed = e));
  await segment.reached;
  await sleep(20);
  assert.equal(failed, undefined, "said to have failed with a segment still being opened");
  assert(held("inflight") > 0);
  segment.release();
  const e = (await opening) as unknown;
  assert(e instanceof DOMException && e.name === "QuotaExceededError", String(e));
  assert.equal(held("inflight"), 0, "a file of a store that could not be opened was left open");
  failFlush = undefined;
}

for (const how of ["letGo", "closeNow", "close"] as const) {
  const volume = await OpfsVolume.at(`zsp/close-${how}`);
  const store = await Store.open(volume, 1 << 20);
  await sleep(10);
  failClose = "tree";
  await store[how]();
  failClose = undefined;
  assert.equal(held(`close-${how}`), 1, `${how}: a file that could not be closed kept others open`);
  for (const h of [...open]) if (h.file.path.startsWith(`/zsp/close-${how}/`)) h.close();
}

{
  for (const name of ["app", "app/", "/app", "app//", "//app/"]) assert.equal(storePath(name), "app");
  assert.equal(storePath("a//b/"), "a/b");
  for (const name of ["", "/", "//", ".", "a/./b", "a/../b", ".."]) assert.throws(() => storePath(name), RangeError, name);
  const a = await worker();
  await a.tell({ open: { name: "app" } });
  await a.tell({ ask: 1, op: "identity", args: [] });
  const b = await worker();
  await b.tell({ open: { name: "app//" } });
  const before = refused;
  const asking = b.tell({ ask: 1, op: "identity", args: [] });
  await ends(asking);
  assert.equal(refused, before, "the second worker opened the store's files, held by the first");
  assert.deepEqual(answered(b.said, 1)?.value, answered(a.said, 1)?.value, "the second tab's device is not the first's");
  await a.tell({ ask: 2, op: "close", args: [] });
  await b.tell({ ask: 2, op: "close", args: [] });
  assert.equal(held("app"), 0);
}

{
  const w = await worker();
  await w.tell({ open: { name: "a/../b" } });
  await w.tell({ ask: 1, op: "credential", args: ["c", Date.now()] });
  assert.match(answered(w.said, 1)?.error ?? "", /never opened/, JSON.stringify(w.said));
  const { port1, port2 } = new MessageChannel();
  let broken = false;
  port1.onmessage = (e) => void ((e.data as { close?: true }).close && (broken = true));
  await w.tell({ connect: port2 });
  await until("the pipe is broken", () => broken);
}

{
  const roster = pause("closing", "roster.1");
  const w = await worker();
  await w.tell({ open: { name: "closing" } });
  void w.tell({ ask: 1, op: "identity", args: [] });
  await roster.reached;
  assert(held("closing") > 5);
  let then: { files: number; lock: boolean } | undefined;
  w.watch((r) => "answer" in r && r.answer === 2 && (then = { files: held("closing"), lock: locks.has("zsp:closing") }));
  const closing = w.tell({ ask: 2, op: "close", args: [] });
  await sleep(20);
  assert.equal(then, undefined, "said to be closed while it was still opening the store");
  roster.release();
  await closing;
  assert.deepEqual(then, { files: 0, lock: false }, "said to be closed with files open, or the lock held");
}

{
  const a = await worker();
  await a.tell({ open: { name: "line" } });
  await a.tell({ ask: 1, op: "identity", args: [] });
  const b = await worker();
  await b.tell({ open: { name: "line" } });
  await b.tell({ ask: 1, op: "identity", args: [] });
  const c = ticker();
  const t0 = performance.now();
  const res = await Promise.race([b.tell({ ask: 2, op: "close", args: [] }).then(() => "closed"), sleep(10000).then(() => "waiting")]);
  const took0 = performance.now() - t0;
  const late0 = c.stop();
  assert.equal(res, "closed");
  assert(took0 - late0 < 500, `closed after ${took0.toFixed(0)} ms, a timer beside it ${late0.toFixed(0)} ms late at worst`);
  await a.tell({ ask: 2, op: "close", args: [] });
  assert(!locks.has("zsp:line"), "the store was had by one closed");
  assert.equal(lines.get("zsp:line")?.length ?? 0, 0, "one closed is still in line");
}

{
  let letGo!: () => void;
  void request("zsp:mute", () => new Promise<void>((done) => (letGo = done)));
  const w = await worker();
  await w.tell({ open: { name: "mute" } });
  const c = ticker();
  const t = performance.now();
  await Promise.race([w.tell({ ask: 1, op: "identity", args: [] }), sleep(20000)]);
  const took = performance.now() - t;
  const late = c.stop();
  assert.equal(answered(w.said, 1)?.name, "StoreLocked", `asked of a store held by what answers nothing: ${JSON.stringify(answered(w.said, 1))}`);
  assert(took > 2 * 3000 - 50 && took - 2 * 3000 - late < 1000, `said to be locked after ${took.toFixed(0)} ms, a timer beside it ${late.toFixed(0)} ms late at worst`);
  assert(w.said.some((r) => "failed" in r && r.name === "StoreLocked"), "its tab was not told the store is locked");
  letGo();
  await w.tell({ ask: 2, op: "identity", args: [] });
  assert.equal(answered(w.said, 2)?.error, undefined, "not run once it was let go of");

  let opened!: () => void;
  void request("zsp:slow", () => new Promise<void>((done) => (opened = done)));
  const holder = new Channel("zsp:slow");
  holder.onmessage = (e) => (e.data as { anyone?: true }).anyone && holder.postMessage({ here: true });
  const s = await worker();
  await s.tell({ open: { name: "slow" } });
  setTimeout(() => (holder.close(), opened()), 8000);
  await s.tell({ ask: 1, op: "identity", args: [] });
  assert.equal(answered(s.said, 1)?.error, undefined, `one there, if slow, was given up on: ${JSON.stringify(answered(s.said, 1))}`);
  await w.tell({ ask: 3, op: "close", args: [] });
  await s.tell({ ask: 2, op: "close", args: [] });
}

{
  const w = await worker();
  await w.tell({ open: { name: "away" } });
  await w.tell({ ask: 1, op: "create", args: [] });
  await until("its segments opened ahead", () => held("away") > 12);
  await new Promise((done) => setImmediate(done));
  void w.tell({ away: true });
  assert.equal(held("away"), 0, "files left open as it was put away");
  await until("the lock is let go of", () => !locks.has("zsp:away"));
}

async function firstTurnWrites(store: string): Promise<void> {
  const other = await Node.open({ volume: new MemoryVolume(), module });
  const node = await Node.open({ volume: await OpfsVolume.at(`zsp/${store}`), module, full: true });
  node.create();
  node.admit(other.key, 1);
  const c = new Client({ connect: node.connect });
  while (!c.may(1, "write")) await sleep(1);
  await c.write(1, (change) => change.insert({}, "x", 1, {}));
  await node.settled();
  const tree = await (await (await root.getDirectoryHandle("zsp")).getDirectoryHandle(store)).getFileHandle("tree");
  const before = tree.data.slice();
  node.revoke(other.key, 1);
  await node.settled();
  c.close();
  await node.close();
  await other.close();
  tree.data = before;
}

{
  await firstTurnWrites("first");
  failFlush = "*";
  const w = await worker();
  await w.tell({ open: { name: "first", full: true } });
  await until("its tab is told", () => w.said.some((r) => "failed" in r), 2000);
  await until("the lock is let go of", () => !locks.has("zsp:first"), 2000);
  assert.equal(held("first"), 0);
  failFlush = undefined;
}

{
  await firstTurnWrites("first-away");
  const told: unknown[] = [];
  const spy = new Channel("zsp:first-away");
  spy.onmessage = (e) => void ((e.data as { failed?: string }).failed !== undefined && told.push(e.data));
  const w = await worker();
  const open = Store.open;
  let opened = false;
  Store.open = async (...args) => {
    const store = await open.apply(Store, args);
    opened = true;
    void w.tell({ away: true });
    return store;
  };
  try {
    await w.tell({ open: { name: "first-away", full: true } });
    await until("its store is opened", () => opened);
  } finally {
    Store.open = open;
  }
  await until("the lock is let go of", () => !locks.has("zsp:first-away"));
  await sleep(20);
  spy.close();
  assert.deepEqual(told, [], "another tab was told the store failed, as one put away let go of it");
  assert(!w.said.some((r) => "failed" in r), JSON.stringify(w.said));
}

{
  const w = await worker();
  await w.tell({ open: { name: "away-timers" } });
  await w.tell({ ask: 1, op: "identity", args: [] });
  void w.tell({ after: 1, ms: 20 });
  void w.tell({ away: true });
  void w.tell({ after: 2, ms: 20 });
  await sleep(200);
  assert(!w.said.some((r) => "due" in r), `a worker put away said a time was up: ${JSON.stringify(w.said)}`);
}

{
  const datagrams = { port: 1, listen() {}, send() {}, interfaces: () => [], close: () => { throw new Error("UDP would not close"); } };
  for (const how of ["close", "closeNow"] as const) {
    const node = await Node.open({ volume: await OpfsVolume.at(`zsp/stop-${how}`), module, datagrams, log: () => {} });
    node.create();
    await sleep(10);
    let threw: unknown;
    try {
      await node[how]();
    } catch (e) {
      threw = e;
    }
    await node.close().catch(() => {});
    assert.match(String(threw), /UDP would not close/, `${how}: what stopping it threw was not said`);
    assert.equal(held(`stop-${how}`), 0, `${how}: files left open, stopping it having thrown`);
  }
  const node = await Node.open({ volume: await OpfsVolume.at("zsp/stop-fail"), module, datagrams, log: () => {} });
  node.create();
  await sleep(10);
  let told: Error | undefined;
  let written = -1;
  node.onFailure = (e) => ((told = e), (written = writes));
  const client = new Client({ connect: node.connect });
  while (!client.may(1, "write")) await sleep(1);
  failFlush = "*";
  void client.write(1, (c) => c.insert({}, "x", 1, {})).catch(() => {});
  await until("it is told", () => told !== undefined);
  await node.close();
  failFlush = undefined;
  assert.equal(held("stop-fail"), 0, "files left open as it failed, stopping it having thrown");
  assert.equal(writes, written, "something was written as a node whose storage failed was stopped");
  client.close();
}

{
  const w = await worker();
  await w.tell({ open: { name: "relisten" } });
  const segment = pause("relisten", "00000001.log");
  await w.tell({ ask: 1, op: "identity", args: [] });
  await segment.reached;
  await w.tell({ ask: 2, op: "create", args: [] });
  failFlush = "*";
  void w.tell({ ask: 4, op: "scope", args: [] });
  await until("the node has failed", () => w.said.some((r) => "failed" in r));
  failFlush = undefined;
  void request("zsp:relisten", () => new Promise<void>(() => {}));
  const asked = w.tell({ ask: 3, op: "member", args: [] });
  await sleep(20);
  segment.release();
  const c = ticker();
  const t = performance.now();
  await Promise.race([asked, sleep(20000)]);
  const took = performance.now() - t;
  const late = c.stop();
  assert.equal(answered(w.said, 3)?.name, "StoreLocked", `asked as its node let go, of a store then held by what answers nothing: ${JSON.stringify(answered(w.said, 3))}`);
  assert(took - 2 * 3000 - late < 1500, `given up on after ${took.toFixed(0)} ms, a timer beside it ${late.toFixed(0)} ms late at worst`);
}

{
  const w = await worker();
  await w.tell({ open: { name: "relisten-pipe" } });
  const segment = pause("relisten-pipe", "00000001.log");
  await w.tell({ ask: 1, op: "identity", args: [] });
  await segment.reached;
  await w.tell({ ask: 2, op: "create", args: [] });
  failFlush = "*";
  void w.tell({ ask: 3, op: "scope", args: [] });
  await until("the node has failed", () => w.said.some((r) => "failed" in r));
  failFlush = undefined;
  void request("zsp:relisten-pipe", () => new Promise<void>(() => {}));
  const { port1, port2 } = new MessageChannel();
  await w.tell({ connect: port2 });
  await sleep(20);
  segment.release();
  await until("the tab is told the store is locked", () => w.said.some((r) => "failed" in r && r.name === "StoreLocked"), 10000);
  port1.close();
}

{
  const w = await worker();
  await w.tell({ open: { name: "leave-throws" } });
  await w.tell({ ask: 1, op: "create", args: [] });
  await sleep(20);
  const closeNow = Node.prototype.closeNow;
  Node.prototype.closeNow = () => {
    throw new Error("it would not stop");
  };
  try {
    void w.tell({ away: true });
  } finally {
    Node.prototype.closeNow = closeNow;
  }
  assert.equal(held("leave-throws"), 0, "files left open as it left, stopping its node having thrown");
  await until("the lock is let go of", () => !locks.has("zsp:leave-throws"));

  const v = await worker();
  await v.tell({ open: { name: "close-rejects" } });
  await v.tell({ ask: 1, op: "create", args: [] });
  const close = Node.prototype.close;
  Node.prototype.close = function () {
    return close.call(this).then(() => Promise.reject(new Error("it would not close")));
  };
  try {
    await v.tell({ ask: 2, op: "close", args: [] });
  } finally {
    Node.prototype.close = close;
  }
  await until("the lock is let go of", () => !locks.has("zsp:close-rejects"));
  let here = false;
  const probe = new Channel("zsp:close-rejects");
  probe.onmessage = (e) => void ((e.data as { here?: true }).here && (here = true));
  probe.postMessage({ anyone: true });
  await sleep(50);
  probe.close();
  assert(!here, "a worker that let go of the store says it is there");

  const segment = pause("opened-away", "00000000.log");
  const u = await worker();
  const open = Node.open;
  Node.open = async (o) => {
    const node = await open.call(Node, o);
    Node.prototype.closeNow = () => {
      throw new Error("it would not stop");
    };
    void u.tell({ away: true });
    return node;
  };
  try {
    await u.tell({ open: { name: "opened-away" } });
    await segment.reached;
    await sleep(20);
  } finally {
    Node.open = open;
    Node.prototype.closeNow = closeNow;
  }
  assert(locks.has("zsp:opened-away"), "the lock was let go of with a file of the store being opened");
  segment.release();
  await until("the lock is let go of", () => !locks.has("zsp:opened-away"));
  assert.equal(held("opened-away"), 0);
}

{
  const dir = await (await root.getDirectoryHandle("zsp")).getDirectoryHandle("closing-held", { create: true });
  const other = await (await dir.getFileHandle("tree", { create: true })).createSyncAccessHandle();
  let told = false;
  const bystander = new Channel("zsp:closing-held");
  bystander.onmessage = (e) => void ((e.data as { failed?: string }).failed !== undefined && (told = true));
  const w = await worker();
  await w.tell({ open: { name: "closing-held" } });
  void w.tell({ ask: 1, op: "identity", args: [] });
  await sleep(200);
  const c = ticker();
  const t = performance.now();
  await w.tell({ ask: 2, op: "close", args: [] });
  const took = performance.now() - t;
  const late = c.stop();
  await sleep(50);
  bystander.close();
  other.close();
  assert(took - late < 300, `closed only after ${took.toFixed(0)} ms (timer ${late.toFixed(0)} ms late), waiting for a file held by another`);
  assert(!told, "other tabs were told the store failed, as one left it");
  assert(!locks.has("zsp:closing-held"));

  const roster = pause("away-opening", "roster.1");
  const a = await worker();
  await a.tell({ open: { name: "away-opening" } });
  void a.tell({ ask: 1, op: "identity", args: [] });
  await roster.reached;
  assert(held("away-opening") > 5);
  void a.tell({ away: true });
  assert(held("away-opening") <= 1, `${held("away-opening")} files left open as it was put away opening the store, but for the one being had`);
  roster.release();
  await until("the lock is let go of", () => !locks.has("zsp:away-opening"));
  assert.equal(held("away-opening"), 0);
}

{
  heldForEver.add("/zsp/segment-held/00000001.log");
  const node = await Node.open({ volume: await OpfsVolume.at("zsp/segment-held"), module, log: () => {} });
  let told: Error | undefined;
  node.onFailure = (e) => (told = e);
  node.create();
  const client = new Client({ connect: node.connect });
  while (!client.may(1, "write")) await sleep(1);
  await sleep(HELD_WITHIN + 200);
  void client.write(1, (c) => c.insert({}, "x", 1, {})).catch(() => {});
  await until("it is told", () => told !== undefined);
  assert(told instanceof StoreLocked, `told ${told}`);
  client.close();
  await node.close();
  heldForEver.clear();
}

{
  const a = await worker();
  await a.tell({ open: { name: "pipes" } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const leaders = [...(channels.get("zsp:pipes") ?? [])];
  const b = await worker();
  await b.tell({ open: { name: "pipes" } });
  const { port1, port2 } = new MessageChannel();
  let closed = false;
  port1.onmessage = (e) => void ((e.data as { close?: true }).close && (closed = true));
  await b.tell({ connect: port2 });
  await until("the pipe is carried", () => [...channels.keys()].some((n) => n.startsWith("zsp:pipes:") && channels.get(n)!.size === 2));
  await sleep(50);
  const hang = (c: Channel) => ((c.onmessage = null), (c.postMessage = () => {}));
  for (const c of leaders) hang(c);
  for (const [n, set] of channels) if (n.startsWith("zsp:pipes:")) hang([...set][1]);
  const c = ticker();
  const t = performance.now();
  port1.postMessage({ data: new Uint8Array([1, 2, 3]) });
  await until("the pipe is broken", () => closed, 20000);
  const took = performance.now() - t;
  const late = c.stop();
  assert(b.said.some((r) => "failed" in r && r.name === "StoreLocked"), "the tab was not told the store is locked");
  assert(took - 3 * 3000 - late < 500, `broken after ${took.toFixed(0)} ms, a timer beside it ${late.toFixed(0)} ms late at worst`);
  port1.close();
}

for (const how of ["heard of late", "crossed", "there"] as const) {
  const store = "echo-" + how.replaceAll(" ", "-");
  const a = await worker();
  await a.tell({ open: { name: store } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const main = [...channels.get("zsp:" + store)!][0];
  const b = await worker();
  await b.tell({ open: { name: store } });
  let holdBack = how === "heard of late", frozen = false, armed = false;
  const held: { data: unknown }[] = [];
  const hear = main.onmessage!;
  main.onmessage = (e) => void (frozen ? undefined : holdBack ? held.push(e) : hear(e));
  const say = main.postMessage.bind(main);
  main.postMessage = (data) => {
    if (frozen) return;
    say(data);
    if (armed && "here" in (data as object)) frozen = true;
  };
  const { port1, port2 } = new MessageChannel();
  await b.tell({ connect: port2 });
  const far = [...channels].find(([n]) => n.startsWith(`zsp:${store}:`))!;
  const pipe = far[0], farEnd = [...far[1]][0];
  let heardBack = false;
  const heardOnPipe = farEnd.onmessage!;
  farEnd.onmessage = (e) => ((heardBack = true), heardOnPipe(e));
  const leaderSays = Channel.prototype.postMessage;
  Channel.prototype.postMessage = function (this: Channel, data: unknown) {
    if (this.name !== pipe || this === farEnd || !(data as { close?: true }).close) return leaderSays.call(this, data);
    if (how !== "there") frozen = true;
    if (how === "crossed") leaderSays.call(this, { credit: 0 });
  };
  if (how !== "heard of late") await until("the leader is heard from on the pipe", () => heardBack);
  port2.onmessage!(new MessageEvent("message", { data: { close: true } }));
  armed = true;
  if (holdBack) {
    holdBack = false;
    for (const e of held.splice(0)) hear(e);
  }
  await until(`${how}: the leader is frozen`, () => frozen, 2 * 3000 + 1000);
  await until(`${how}: the pipe's lock is let go of`, () => !locks.has(pipe), 3 * 3000 + 1000);
  assert(heardBack, `${how}: the leader was never heard from on the pipe`);
  assert(b.said.some((r) => "failed" in r && r.name === "StoreLocked"), `${how}: the tab was not told the store is locked`);
  Channel.prototype.postMessage = leaderSays;
  port1.close();
}

{
  const tree = pause("unanswered-own", "tree");
  const a = await worker();
  await a.tell({ open: { name: "unanswered-own" } });
  await tree.reached;
  const { port1, port2 } = new MessageChannel();
  let broken = false;
  port1.onmessage = (e) => void ((e.data as { close?: true }).close && (broken = true));
  await a.tell({ connect: port2 });
  await until("the pipe is broken, unanswered", () => broken, 2 * 3000);
  tree.release();
  await a.tell({ ask: 1, op: "identity", args: [] });
  assert.equal(answered(a.said, 1)?.error, undefined);

  void request("zsp:mute-leaving", () => new Promise<void>(() => {}));
  const b = await worker();
  await b.tell({ open: { name: "mute-leaving" } });
  void b.tell({ ask: 1, op: "identity", args: [] });

  let anyone = 0;
  const spies = ["zsp:unanswered-own", "zsp:mute-leaving"].map((name) => {
    const spy = new Channel(name);
    spy.onmessage = (e) => void ((e.data as { anyone?: true }).anyone && anyone++);
    return spy;
  });
  await a.tell({ ask: 2, op: "close", args: [] });
  void b.tell({ away: true });
  await sleep(2 * 3000 + 500);
  for (const spy of spies) spy.close();
  port1.close();
  assert.equal(anyone, 0, "a worker that left asked whether anyone holds the store");
  for (const w of [a, b]) assert(!w.said.some((r) => "failed" in r), `a worker that left told its tab: ${JSON.stringify(w.said)}`);
}

{
  let opened!: () => void;
  void request("zsp:heard-after", () => new Promise<void>((done) => (opened = done)));
  let anyone = 0;
  const holder = new Channel("zsp:heard-after");
  holder.onmessage = (e) => void ((e.data as { anyone?: true }).anyone && (anyone++, holder.postMessage({ here: true })));
  const w = await worker();
  await w.tell({ open: { name: "heard-after" } });
  const { port1, port2 } = new MessageChannel();
  let broken = false;
  port1.onmessage = (e) => void ((e.data as { close?: true }).close && (broken = true));
  await w.tell({ connect: port2 });
  await until("the pipe is broken, unanswered, and the holder asked whether it is there", () => broken && anyone > 0, 2 * 3000);
  await sleep(2 * 3000 + 1000);
  assert.equal(anyone, 1, "the holder was asked again whether it is there, having said so since the pipe was sent anything");
  assert(!w.said.some((r) => "failed" in r), JSON.stringify(w.said));
  await w.tell({ ask: 1, op: "close", args: [] });
  holder.close();
  opened();
  port1.close();
}

{
  let failedGone!: () => void;
  void request("zsp:handoff", () => new Promise<void>((done) => (failedGone = done)));
  void request("zsp:handoff", () => new Promise<void>(() => {}));
  let anyone = 0;
  let next = false;
  const holders = new Channel("zsp:handoff");
  holders.onmessage = (e) => void ((e.data as { anyone?: true }).anyone && (anyone++, next && holders.postMessage({ here: true })));
  const w = await worker();
  await w.tell({ open: { name: "handoff" } });
  const first = new MessageChannel();
  await w.tell({ connect: first.port2 });
  await until("the holder is asked whether it is there", () => anyone === 1, 2 * 3000);
  await sleep(500);
  holders.postMessage({ failed: "the disk is full" });
  next = true;
  failedGone();
  await until("its tab is told", () => w.said.some((r) => "failed" in r));
  const again = new MessageChannel();
  await w.tell({ connect: again.port2 });
  await until("the next holder is asked whether it is there", () => anyone === 2, 2 * 3000);
  assert(!w.said.some((r) => "failed" in r && r.name === "StoreLocked"), `given up on the next holder, never asked: ${JSON.stringify(w.said)}`);
  await w.tell({ ask: 1, op: "close", args: [] });
  holders.close();
  for (const c of [first, again]) c.port1.close();
}

for (const [i, { before, next }] of [
  { before: "says nothing", next: "another worker" },
  { before: "says it failed", next: "another worker" },
  { before: "says nothing", next: "the one waiting" },
  { before: "says it failed", next: "the one waiting" },
].entries()) {
  const store = `holder-change-${i}`;
  let gone!: () => void;
  void request(`zsp:${store}`, () => new Promise<void>((done) => (gone = done)));
  const tree = next === "another worker" ? pause(store, "tree") : undefined;
  const b = tree && (await worker());
  await b?.tell({ open: { name: store } });
  const a = await worker();
  await a.tell({ open: { name: store } });
  let anyone = 0;
  let here = 0;
  const spy = new Channel(`zsp:${store}`);
  spy.onmessage = (e) => void ((e.data as { anyone?: true }).anyone && anyone++, (e.data as { here?: true }).here && here++);
  void a.tell({ ask: 1, op: "identity", args: [] });
  await until("the holder is asked whether it is there", () => anyone === 1, 2 * 3000);
  if (before === "says it failed") spy.postMessage({ failed: "the disk is full" });
  gone();
  let ask = 1;
  if (before === "says it failed") {
    await until("its tab is told", () => a.said.some((r) => "failed" in r));
    void a.tell({ ask: (ask = 2), op: "identity", args: [] });
  }
  if (tree) {
    await tree.reached;
    await until("the next holder is asked whether it is there, and says so", () => anyone === 2 && here === 1, 2 * 3000);
    tree.release();
  }
  await until("what was asked is answered", () => answered(a.said, ask) !== undefined, 3000);
  assert.equal(answered(a.said, ask)?.error, undefined, `the one before ${before}, the next being ${next}: ${JSON.stringify(a.said)}`);
  await a.tell({ ask: 9, op: "close", args: [] });
  await b?.tell({ ask: 9, op: "close", args: [] });
  spy.close();
}

async function clocked(
  f: (advance: (ms: number) => Promise<void>, turns: () => Promise<void>, later: (at: number, f: () => void) => void, clock: () => number) => Promise<void>,
): Promise<void> {
  const timers = new Map<object, { at: number; f: () => void }>();
  let now = 0;
  const realSet = globalThis.setTimeout;
  const realClear = globalThis.clearTimeout;
  const turns = async () => {
    for (let i = 0; i < 10; i++) await new Promise((done) => realSet(done, 0));
  };
  const advance = async (ms: number) => {
    const until = now + ms;
    for (;;) {
      const due = [...timers].filter(([, t]) => t.at <= until).sort(([, x], [, y]) => x.at - y.at)[0];
      if (!due) break;
      timers.delete(due[0]);
      now = due[1].at;
      due[1].f();
      await turns();
    }
    now = until;
  };
  globalThis.setTimeout = ((f: () => void, ms = 0, ...rest: unknown[]) => {
    if (ms < 1000) return realSet(f, ms, ...rest);
    const handle = {};
    timers.set(handle, { at: now + ms, f });
    return handle;
  }) as typeof setTimeout;
  globalThis.clearTimeout = ((h: unknown) => (timers.has(h as object) ? timers.delete(h as object) : realClear(h as ReturnType<typeof setTimeout>))) as typeof clearTimeout;
  const later = (at: number, g: () => void) => void timers.set({}, { at: Math.max(at, now), f: g });
  try {
    await f(advance, turns, later, () => now);
  } finally {
    globalThis.setTimeout = realSet;
    globalThis.clearTimeout = realClear;
  }
}

const HELLO = Uint8Array.of(1 + 1 + 1 + 32 + 1 + 1, 1, 1, 4, ...new Uint8Array(32), 0, 0);

for (const when of ["heard of", "not yet heard of"] as const) {
  const store = when === "heard of" ? "fifo" : "fifo-early";
  const got: { bytes: number; closed: boolean }[] = [];
  const attach = Node.prototype.attach;
  Node.prototype.attach = function (receive, closed) {
    const wire = attach.call(this, receive, closed);
    if (!wire) return wire;
    const seen = { bytes: 0, closed: false };
    got.push(seen);
    return {
      send: (data) => (seen.closed || (seen.bytes += data.length), wire.send(data)),
      close: () => ((seen.closed = true), wire.close()),
      credit: (n) => wire.credit(n),
    };
  };
  try {
    const a = await worker();
    await a.tell({ open: { name: store } });
    await a.tell({ ask: 1, op: "create", args: [] });
    const b = await worker();
    await b.tell({ open: { name: store } });
    const { port1, port2 } = new MessageChannel();
    await b.tell({ connect: port2 });
    port1.postMessage({ data: HELLO });
    if (when === "heard of") {
      await until("the pipe is carried", () => got.length === 1);
      await sleep(50);
    }
    port1.postMessage({ data: new Uint8Array(7) });
    port1.postMessage({ close: true });
    await until("the leader's end is closed", () => got.length === 1 && got[0].closed);
    assert.equal(got[0].bytes, HELLO.length + 7, `${when}: what was sent before the pipe was closed never reached the node`);
    await a.tell({ ask: 2, op: "close", args: [] });
    await b.tell({ ask: 2, op: "close", args: [] });
  } finally {
    Node.prototype.attach = attach;
  }
}

await clocked(async (advance, turns) => {
  void request("zsp:leader-lost", () => new Promise<void>(() => {}));
  let anyone = 0;
  let there = true;
  const leaders = new Channel("zsp:leader-lost");
  leaders.onmessage = (e) => {
    const d = e.data as { ask?: string; op?: string; anyone?: true; probe?: string; credentials?: true };
    if (d.anyone) anyone++;
    if (d.anyone && there) leaders.postMessage({ here: true, from: "gone", running: true, probes: [d.probe] });
    if (d.credentials) leaders.postMessage({ leader: true, from: "gone" });
    if (d.ask && d.op === "create") leaders.postMessage({ taking: d.ask, from: "gone" });
  };
  const w = await worker();
  await w.tell({ open: { name: "leader-lost" } });
  void w.tell({ ask: 1, op: "create", args: [] });
  void w.tell({ ask: 2, op: "member", args: [] });
  await turns();
  there = false;
  leaders.postMessage({ holding: true, from: "next" });
  leaders.postMessage({ leader: true, from: "next" });
  await turns();
  const asked = anyone;
  const locked = () => w.said.some((r) => "failed" in r && r.name === "StoreLocked");
  await advance(3000 - 1);
  assert.equal(anyone, asked, "the new leader was asked again before the silence ended");
  await advance(1);
  assert.equal(anyone, asked + 1, "the new leader, unanswered, was not asked again as the silence ended");
  assert(!locked(), "given up on as it was asked again");
  await advance(3000 - 1);
  assert(!locked(), "given up on before a silence passed after it was asked again");
  await advance(1);
  assert(locked(), "the new leader, asked and silent, was not given up on after as long again");
  assert.match(answered(w.said, 1)?.error ?? "", /may or may not have been done/, JSON.stringify(w.said));
  assert.equal(answered(w.said, 1)?.name, "Uncertain", "what the leader that went may have done was said plainly to have failed");
  assert.notEqual(answered(w.said, 2)?.name, "Uncertain", "what may be asked again was said to be Uncertain");
  leaders.close();
});

await clocked(async (advance, turns) => {
  for (const how of ["fails", "goes quiet"] as const) {
    const store = how === "fails" ? "taken-fails" : "taken-quiet";
    void request(`zsp:${store}`, () => new Promise<void>(() => {}));
    const leader = new Channel(`zsp:${store}`);
    let there = true;
    leader.onmessage = (e) => {
      const d = e.data as { ask?: string; op?: string; credentials?: true; anyone?: true; probe?: string };
      if (d.credentials) leader.postMessage({ leader: true, from: "it" });
      if (d.anyone && there) leader.postMessage({ here: true, from: "it", running: true, probes: [d.probe] });
      if (d.ask && (d.op === "scope" || d.op === "members")) (there = false), leader.postMessage({ taking: d.ask, from: "it" });
    };
    const w = await worker();
    await w.tell({ open: { name: store } });
    void w.tell({ ask: 1, op: "scope", args: [] });
    void w.tell({ ask: 2, op: "create", args: [] });
    void w.tell({ ask: 3, op: "members", args: [] });
    await turns();
    if (how === "fails") leader.postMessage({ failed: "the disk is full", from: "it" });
    else await advance(3 * 3000);
    await turns();
    assert.equal(answered(w.said, 1)?.name, "Uncertain", `${how}: what the leader said it was doing was said plainly to have failed: ${JSON.stringify(answered(w.said, 1))}`);
    if (how === "fails") assert.notEqual(answered(w.said, 2)?.name, "Uncertain", `${how}: what it never began was said to be Uncertain`);
    else assert.equal(answered(w.said, 2)?.name, "Uncertain", `${how}: what a holder given up on may yet do was said plainly to have failed`);
    assert(answered(w.said, 2)?.error, `${how}: what it never began was not said to have failed`);
    assert(answered(w.said, 3)?.error, `${how}: what it may have done was said to be done`);
    assert.notEqual(answered(w.said, 3)?.name, "Uncertain", `${how}: what may be asked again was said to be Uncertain`);
    leader.close();
  }
});

{
  const a = await worker();
  await a.tell({ open: { name: "late-word" } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const b = await worker();
  await b.tell({ open: { name: "late-word" } });
  await b.tell({ ask: 1, op: "scope", args: [] });
  const before = answered(b.said, 1)?.value as number;
  const leaderChannel = [...channels.get("zsp:late-word")!][0];
  const post = leaderChannel.postMessage.bind(leaderChannel);
  const onItsWay: unknown[] = [];
  leaderChannel.postMessage = (data: unknown) => void onItsWay.push(data);
  void b.tell({ ask: 2, op: "scope", args: [] });
  await until("the leader has done it", () => onItsWay.some((d) => (d as { answer?: unknown }).answer !== undefined));
  void a.tell({ away: true });
  await until("the asker is told", () => answered(b.said, 2) !== undefined);
  for (const d of onItsWay) post(d);
  await b.tell({ ask: 3, op: "scope", args: [] });
  const told = answered(b.said, 2)!;
  const next = answered(b.said, 3)?.value;
  assert.equal(next, before + 2, `done ${(next as number) - before - 1} times, told ${JSON.stringify(told)}`);
  assert.equal(told.name, "Uncertain", `what the leader that went may have done was said to be ${JSON.stringify(told)}`);
  await b.tell({ ask: 9, op: "close", args: [] });
}

{
  const a = await worker();
  await a.tell({ open: { name: "once" } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const b = await worker();
  await b.tell({ open: { name: "once" } });
  await b.tell({ ask: 1, op: "scope", args: [] });
  const before = answered(b.said, 1)?.value as number;
  const said: unknown[] = [];
  const spy = new Channel("zsp:once");
  spy.onmessage = (e) => void ((e.data as { op?: string }).op === "scope" && said.push(e.data));
  await b.tell({ ask: 2, op: "scope", args: [] });
  assert.equal(answered(b.said, 2)?.value, before + 1);
  for (const d of [...said, ...said]) spy.postMessage(d);
  await b.tell({ ask: 3, op: "scope", args: [] });
  assert.equal(answered(b.said, 3)?.value, before + 2, "what was said again was done again");
  const spaces = () => b.said.filter((r) => "space" in r).length;
  const told = spaces();
  await a.tell({ ask: 9, op: "close", args: [] });
  await until("the next leads", () => spaces() > told);
  for (const d of said) spy.postMessage(d);
  await new Promise<void>((done) => setTimeout(done));
  await b.tell({ ask: 4, op: "scope", args: [] });
  assert.equal(answered(b.said, 4)?.value, before + 3, "what was said to the leadership before was done by the next");
  await b.tell({ ask: 9, op: "close", args: [] });
  spy.close();
}

{
  const a = await worker();
  await a.tell({ open: { name: "left" } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const b = await worker();
  await b.tell({ open: { name: "left" } });
  await b.tell({ ask: 1, op: "scope", args: [] });
  const before = answered(b.said, 1)?.value as number;
  const closing = a.tell({ ask: 9, op: "close", args: [] });
  await b.tell({ ask: 2, op: "scope", args: [] });
  await closing;
  assert.equal(answered(b.said, 2)?.value, before + 1, JSON.stringify(answered(b.said, 2)));
  await b.tell({ ask: 3, op: "scope", args: [] });
  assert.equal(answered(b.said, 3)?.value, before + 2, "done more than once");
  await b.tell({ ask: 9, op: "close", args: [] });
}

for (const whose of ["another's", "its own"] as const) {
  const store = whose === "its own" ? "failing-own" : "failing-other";
  const a = await worker();
  await a.tell({ open: { name: store } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const b = whose === "its own" ? a : await worker();
  if (b !== a) await b.tell({ open: { name: store } }), await b.tell({ ask: 1, op: "scope", args: [] });
  failFlush = "*";
  await b.tell({ ask: 2, op: "scope", args: [] });
  const told = answered(b.said, 2)!;
  assert.equal(told.name, "Uncertain", `${whose}: ${JSON.stringify(told)}`);
  await until("the tab is told the node failed", () => b.said.some((r) => "failed" in r));
  assert(b.said.indexOf(told) < b.said.findIndex((r) => "failed" in r), `${whose}: told the node failed before what it asked: ${JSON.stringify(b.said)}`);
  failFlush = undefined;
  if (b !== a) await b.tell({ ask: 9, op: "close", args: [] });
  await until("the store is let go of", () => !locks.has(`zsp:${store}`));
  await a.tell({ ask: 3, op: "scope", args: [] });
  const after = answered(a.said, 3)!;
  assert.equal(after.error, undefined, `${whose}: what one tab alone asked after its storage came back: ${JSON.stringify(after)}`);
  await a.tell({ ask: 9, op: "close", args: [] });
}

{
  void request("zsp:late-leader", () => new Promise<void>(() => {}));
  const asked: { ask: string; to?: string }[] = [];
  const holders = new Channel("zsp:late-leader");
  let now = { from: "before", running: true };
  holders.onmessage = (e) => {
    const d = e.data as { ask?: string; to?: string; credentials?: true; anyone?: true; probe?: string };
    if (d.credentials) holders.postMessage({ leader: true, from: "before" });
    if (d.anyone) holders.postMessage({ here: true, ...now, probes: [d.probe] });
    if (d.ask) asked.push(d as { ask: string; to?: string });
  };
  const w = await worker();
  await w.tell({ open: { name: "late-leader" } });
  void w.tell({ ask: 1, op: "member", args: [] });
  await until("it is asked of the one leading", () => asked.length === 1);
  holders.postMessage({ answer: asked[0].ask, value: false, from: "before" });
  await until("it is answered", () => answered(w.said, 1) !== undefined);
  now = { from: "next", running: false };
  holders.postMessage({ holding: true, from: "next" });
  holders.postMessage({ taking: "nothing of this one's", from: "before" });
  holders.postMessage({ answer: "nor this", from: "before" });
  holders.postMessage({ leader: true, from: "before" });
  await new Promise<void>((done) => setTimeout(done));
  void w.tell({ ask: 2, op: "scope", args: [] });
  now = { from: "next", running: true };
  holders.postMessage({ leader: true, from: "next" });
  await until("it is asked", () => asked.length === 2);
  assert.equal(asked[1].to, "next", `asked of a holder still opening the store, as a leadership gone said it led: ${JSON.stringify(asked)}`);
  holders.postMessage({ answer: asked[1].ask, value: 7, from: "next" });
  await until("it is answered", () => answered(w.said, 2) !== undefined);
  assert.equal(answered(w.said, 2)?.value, 7, JSON.stringify(answered(w.said, 2)));
  await w.tell({ ask: 9, op: "close", args: [] });
  holders.close();
}

{
  const a = await worker();
  await a.tell({ open: { name: "frozen-leader" } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const b = await worker();
  await b.tell({ open: { name: "frozen-leader" } });
  await b.tell({ ask: 1, op: "scope", args: [] });
  const before = answered(b.said, 1)?.value as number;
  const leader = [...channels.get("zsp:frozen-leader")!][0];
  const hear = leader.onmessage!, say = leader.postMessage.bind(leader);
  const toHear: { data: unknown }[] = [], toSay: unknown[] = [];
  leader.onmessage = (e) => void toHear.push(e);
  leader.postMessage = (data) => void toSay.push(data);
  await b.tell({ ask: 2, op: "scope", args: [] });
  const told = answered(b.said, 2)!;
  assert(b.said.some((r) => "failed" in r && r.name === "StoreLocked"), JSON.stringify(b.said));
  assert.equal(told.name, "Uncertain", `what a frozen leader was asked was said to be ${JSON.stringify(told)}`);
  leader.onmessage = hear;
  leader.postMessage = say;
  for (const e of toHear.splice(0)) hear(e);
  for (const d of toSay.splice(0)) say(d);
  await b.tell({ ask: 3, op: "scope", args: [] });
  assert.equal(answered(b.said, 3)?.value, before + 2, "what the leader was asked as it was frozen was not done once thawed, though said to be Uncertain");
  await b.tell({ ask: 9, op: "close", args: [] });
  await a.tell({ ask: 9, op: "close", args: [] });
}

const leads = (w: Awaited<ReturnType<typeof worker>>, id: number) => w.tell({ ask: id, op: "identity", args: [] });
for (const how of ["the one before came late", "one gone answered first"] as const) {
  const store = how === "the one before came late" ? "late-holding" : "late-answer";
  const name = "zsp:" + store;
  const mine = () => new Set(channels.get(name) ?? []);
  const a = await worker();
  await a.tell({ open: { name: store } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const [aCh] = mine();
  const b = await worker();
  await b.tell({ open: { name: store } });
  await b.tell({ ask: 1, op: "identity", args: [] });
  const bCh = [...mine()].find((x) => x !== aCh)!;
  const c = how === "the one before came late" ? await worker() : undefined;
  await c?.tell({ open: { name: store } });
  await c?.tell({ ask: 1, op: "identity", args: [] });
  const known = mine();
  const held: (() => void)[] = [], later: (() => void)[] = [];
  let f!: Awaited<ReturnType<typeof worker>>;
  let fCh: Channel | undefined;
  if (how === "the one before came late") {
    f = await worker();
    await f.tell({ open: { name: store } });
    await f.tell({ ask: 1, op: "identity", args: [] });
    fCh = [...mine()].find((x) => !known.has(x))!;
    between = (from, to, data, hear) => {
      if (to !== fCh || from !== bCh) return void setTimeout(hear);
      if (!("left" in (data as object))) held.push(hear);
    };
    await a.tell({ ask: 9, op: "close", args: [] });
    await leads(b, 2);
    void b.tell({ away: true });
    await leads(c!, 2);
  } else {
    between = (from, to, data, hear) => {
      if (known.has(to)) return void setTimeout(hear);
      if (from === aCh && !("left" in (data as object))) held.push(hear);
      else if (from === bCh && !("holding" in (data as object))) later.push(hear);
      else if (from !== aCh && from !== bCh) setTimeout(hear);
    };
    f = await worker();
    await f.tell({ open: { name: store } });
    await until("a has answered f", () => held.length > 0);
    await a.tell({ ask: 9, op: "close", args: [] });
    await leads(b, 2);
  }
  for (const h of [...held.splice(0), ...later.splice(0)]) h();
  between = undefined;
  await Promise.race([f.tell({ ask: 2, op: "identity", args: [] }), sleep(2 * 3000)]);
  const told = answered(f.said, 2);
  assert(told, `${how}: unanswered: ${JSON.stringify(f.said)}`);
  assert.equal(told.error, undefined, `${how}: ${JSON.stringify(told)}`);
  for (const w of [f, c, b]) await w?.tell({ ask: 9, op: "close", args: [] });
}

{
  const store = "visible";
  const heard: { leader?: true; here?: true; seen?: boolean; visible?: boolean; from?: string }[] = [];
  const spy = new Channel("zsp:" + store);
  spy.onmessage = (e) => void heard.push(e.data as (typeof heard)[number]);
  const tree = pause(store, "tree");
  const a = await worker();
  await a.tell({ open: { name: store, visible: false } });
  void a.tell({ ask: 1, op: "create", args: [] });
  await tree.reached;
  await a.tell({ visible: true });
  await sleep(20);
  assert(!heard.some((h) => "seen" in h), `a holder stuck opening the store said it was seen: ${JSON.stringify(heard)}`);
  tree.release();
  await until("it says it runs the node", () => heard.some((h) => h.leader));
  const leader = heard.find((h) => h.leader);
  assert.equal(leader?.visible, true, `it said it runs the node, but not that its tab is visible: ${JSON.stringify(leader)}`);
  await a.tell({ visible: false });
  await until("it says its tab is hidden", () => heard.some((h) => h.seen === false));
  assert.equal(heard.find((h) => "seen" in h)?.from, leader?.from, "said by another leadership than its own");
  spy.postMessage({ anyone: true, probe: "hidden?" });
  await until("it answers whether it is there", () => heard.some((h) => h.here));
  assert.equal(heard.find((h) => h.here)?.visible, false, `it said it is there, but not that its tab is hidden: ${JSON.stringify(heard.find((h) => h.here))}`);
  const b = await worker();
  await b.tell({ open: { name: store, visible: true } });
  await b.tell({ ask: 1, op: "identity", args: [] });
  const before = heard.filter((h) => "seen" in h).length;
  await b.tell({ visible: false });
  await sleep(20);
  assert.equal(heard.filter((h) => "seen" in h).length, before, "a follower said whether its tab is seen");
  spy.close();
  for (const w of [b, a]) await w.tell({ ask: 9, op: "close", args: [] });
}

{
  const store = "leading";
  const a = await worker();
  await a.tell({ open: { name: store } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const b = await worker();
  await b.tell({ open: { name: store } });
  await b.tell({ ask: 1, op: "identity", args: [] });
  const f = await worker();
  await f.tell({ open: { name: store } });
  await f.tell({ ask: 1, op: "identity", args: [] });
  const leadings = (w: Awaited<ReturnType<typeof worker>>) => w.said.filter((r) => "leading" in r).length;
  const before = { b: leadings(b), f: leadings(f) };
  const tree = pause(store, "tree");
  await a.tell({ ask: 9, op: "close", args: [] });
  await tree.reached;
  await sleep(50);
  assert.deepEqual({ b: leadings(b), f: leadings(f) }, before, "told a node runs while the next was still opening the store");
  tree.release();
  await until("the next runs the node, and says so to its tab", () => leadings(b) === before.b + 1);
  await until("and another, which hears it, to its own", () => leadings(f) === before.f + 1, 3000);
  await f.tell({ ask: 2, op: "identity", args: [] });
  await sleep(50);
  assert.equal(leadings(f), before.f + 1, "told more than once that one node runs");
  for (const w of [f, b]) await w.tell({ ask: 9, op: "close", args: [] });
}

{
  const compile = WebAssembly.compile;
  let compiles = 0;
  WebAssembly.compile = ((bytes: BufferSource) => (compiles++, compile(bytes))) as typeof WebAssembly.compile;
  try {
    const w = await worker();
    await w.tell({ open: { name: "compiled-once" } });
    await w.tell({ ask: 1, op: "create", args: [] });
    failFlush = "*";
    await w.tell({ ask: 2, op: "scope", args: [] });
    await until("its node fails", () => w.said.some((r) => "failed" in r));
    failFlush = undefined;
    await until("the store is let go of", () => !locks.has("zsp:compiled-once"));
    await w.tell({ ask: 3, op: "identity", args: [] });
    assert.equal(answered(w.said, 3)?.error, undefined, JSON.stringify(answered(w.said, 3)));
    assert.equal(compiles, 1, `compiled ${compiles} times`);
    await w.tell({ ask: 9, op: "close", args: [] });
  } finally {
    WebAssembly.compile = compile;
  }
}

{
  const a = await worker();
  await a.tell({ open: { name: "asked-at-once" } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const answeredFor = new Set<string>();
  const spy = new Channel("zsp:asked-at-once");
  spy.onmessage = (e) => {
    const d = e.data as { here?: true; probes?: string[] };
    if (d.here) for (const p of d.probes ?? []) answeredFor.add(p);
  };
  const asked = ["first", "second", "third"];
  for (const p of asked) spy.postMessage({ anyone: true, probe: p });
  await until("every one asking is answered", () => asked.every((p) => answeredFor.has(p)), HANG);
  const crowd = Array.from({ length: 70 }, (_, i) => `crowd ${i}`);
  for (const p of crowd) spy.postMessage({ anyone: true, probe: p });
  await until("every one of a crowd asking is answered", () => crowd.every((p) => answeredFor.has(p)), HANG).catch(() => {});
  const unanswered = crowd.filter((p) => !answeredFor.has(p));
  assert.deepEqual(unanswered, [], "asked by a crowd within the second, it let some go unanswered");
  spy.close();
  await a.tell({ ask: 9, op: "close", args: [] });
}

{
  const store = "asked-across";
  const w = await worker();
  await w.tell({ open: { name: store } });
  await w.tell({ ask: 1, op: "create", args: [] });
  const heard: { probes: string[]; from?: string }[] = [];
  const spy = new Channel("zsp:" + store);
  spy.onmessage = (e) => {
    const d = e.data as { here?: true; probes?: string[]; from?: string };
    if (d.here) heard.push({ probes: d.probes ?? [], from: d.from });
  };
  spy.postMessage({ anyone: true, probe: "first" });
  await until("it says it is there", () => heard.some((h) => h.probes.includes("first")));
  const before = heard[0].from;
  spy.postMessage({ anyone: true, probe: "within the second" });
  await sleep(20);
  failFlush = "*";
  await w.tell({ ask: 2, op: "scope", args: [] });
  await until("its node fails", () => w.said.some((r) => "failed" in r));
  failFlush = undefined;
  await until("the store is let go of", () => !locks.has("zsp:" + store));
  const tree = pause(store, "tree");
  void w.tell({ ask: 3, op: "identity", args: [] });
  await tree.reached;
  await sleep(1000 + 100);
  const unprompted = heard.filter((h) => h.from !== before && !h.probes.length);
  spy.postMessage({ anyone: true, probe: "of the next" });
  await until("the next leadership answers its first asking, stuck", () => heard.some((h) => h.probes.includes("of the next")), HANG).catch(() => {});
  const answeredNext = heard.some((h) => h.probes.includes("of the next"));
  tree.release();
  await w.tell({ ask: 9, op: "close", args: [] });
  spy.close();
  assert.deepEqual(unprompted, [], "the next leadership said it is there, unprompted, of what the one before was asked");
  assert(answeredNext, "the next leadership, stuck, did not answer its first asking");
}

{
  const store = "asked-stuck";
  const a = await worker();
  await a.tell({ open: { name: store } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const b = await worker();
  await b.tell({ open: { name: store } });
  await b.tell({ ask: 1, op: "identity", args: [] });
  const tree = pause(store, "tree");
  const answeredFor = new Map<string, boolean>();
  const spy = new Channel("zsp:" + store);
  spy.onmessage = (e) => {
    const d = e.data as { here?: true; running?: boolean; probes?: string[] };
    if (d.here) for (const p of d.probes ?? []) answeredFor.set(p, d.running === true);
  };
  await a.tell({ ask: 9, op: "close", args: [] });
  await tree.reached;
  spy.postMessage({ anyone: true, probe: "first" });
  await until("it says it is there, having got on since it came to hold the store", () => answeredFor.has("first"));
  spy.postMessage({ anyone: true, probe: "then" });
  await sleep(1000 + 100);
  assert(!answeredFor.has("then"), "stuck, it said it is there");
  tree.release();
  await until("asked as it got nowhere, it answers once it gets on", () => answeredFor.has("then"), HANG);
  await b.tell({ ask: 2, op: "identity", args: [] });
  spy.postMessage({ anyone: true, probe: "running" });
  await until("it says it runs the node", () => answeredFor.get("running") === true, HANG);
  spy.close();
  await b.tell({ ask: 9, op: "close", args: [] });
}

{
  const a = await worker();
  await a.tell({ open: { name: "closed-asks-nothing" } });
  await a.tell({ ask: 1, op: "create", args: [] });
  await a.tell({ ask: 9, op: "close", args: [] });
  const said: unknown[] = [];
  const spy = new Channel("zsp:closed-asks-nothing");
  spy.onmessage = (e) => void said.push(e.data);
  spy.postMessage({ holding: true, from: "next" });
  spy.postMessage({ leader: true, from: "next" });
  spy.postMessage({ here: true, from: "next", running: true, probes: [] });
  await sleep(50);
  spy.close();
  assert.deepEqual(said, [], "a worker closed said something of a holder it heard of after");
}

await clocked(async (_advance, turns) => {
  const store = "doubt-stuck";
  const name = "zsp:" + store;
  const a = await worker();
  await a.tell({ open: { name: store } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const b = await worker();
  await b.tell({ open: { name: store } });
  await b.tell({ ask: 1, op: "identity", args: [] });
  const f = await worker();
  await f.tell({ open: { name: store } });
  await f.tell({ ask: 1, op: "scope", args: [] });
  const before = answered(f.said, 1)?.value as number;
  const [aCh, bCh, fCh] = channels.get(name)!;
  const tree = pause(store, "tree");
  const ofA: (() => void)[] = [];
  const toB: (() => void)[] = [];
  let holdA = true;
  let holdF = true;
  between = (from, to, _data, hear) => {
    if (from === aCh && to === fCh && holdA) ofA.push(hear);
    else if (from === fCh && to === bCh && holdF) toB.push(hear);
    else setTimeout(hear);
  };
  const spy = new Channel(name);
  const answeredFor = new Set<string>();
  spy.onmessage = (e) => {
    const d = e.data as { here?: true; probes?: string[] };
    if (d.here) for (const p of d.probes ?? []) answeredFor.add(p);
  };
  try {
    await a.tell({ ask: 9, op: "close", args: [] });
    await tree.reached;
    await until("f asks whether b is there, as it heard b holds the store", () => toB.length > 0);
    spy.postMessage({ anyone: true, probe: "another's" });
    await until("b says it is there, stuck, as it got on since it came to hold the store", () => answeredFor.has("another's"), HANG);
    await turns();
    holdA = false;
    for (const hear of ofA.splice(0)) hear();
    await turns();
    holdF = false;
    for (const hear of toB.splice(0)) hear();
    spy.postMessage({ anyone: true, probe: "another's again" });
    await turns();
    void f.tell({ ask: 2, op: "scope", args: [] });
    await turns();
    tree.release();
    await b.tell({ ask: 2, op: "identity", args: [] });
    await until("f has what it asked done", () => answered(f.said, 2) !== undefined, HANG);
    assert.equal(answered(f.said, 2)?.value, before + 1, JSON.stringify(answered(f.said, 2)));
  } finally {
    between = undefined;
    spy.close();
  }
  for (const w of [f, b]) await w.tell({ ask: 9, op: "close", args: [] });
});

await clocked(async (advance, turns) => {
  const store = "doubt-unanswered";
  const name = "zsp:" + store;
  const l = await worker();
  await l.tell({ open: { name: store } });
  await l.tell({ ask: 1, op: "create", args: [] });
  const f = await worker();
  await f.tell({ open: { name: store } });
  await f.tell({ ask: 1, op: "scope", args: [] });
  const before = answered(f.said, 1)?.value as number;
  const answeredFor = new Set<string>();
  const spy = new Channel(name);
  spy.onmessage = (e) => {
    const d = e.data as { here?: true; probes?: string[] };
    if (d.here) for (const p of d.probes ?? []) answeredFor.add(p);
  };
  const ask = async (p: string) => {
    spy.postMessage({ anyone: true, probe: p });
    await until(`l answers ${p}`, () => answeredFor.has(p), HANG);
  };
  const [lCh, fCh] = channels.get(name)!;
  let lost = 0;
  between = (from, to, data, hear) => {
    if (from === fCh && to === lCh && (data as { anyone?: true }).anyone && lost++ === 0) return;
    setTimeout(hear);
  };
  try {
    spy.postMessage({ holding: true, from: "someone else" });
    await until("f asks", () => lost > 0);
    void f.tell({ ask: 2, op: "scope", args: [] });
    await ask("another's");
    await advance(3000);
    await until("f has what it asked done, or is told, after a silence", () => answered(f.said, 2) !== undefined, HANG);
    assert.equal(answered(f.said, 2)?.value, before + 1, `doubting, its asking unanswered: ${JSON.stringify(answered(f.said, 2))}`);
  } finally {
    between = undefined;
    spy.close();
  }
  for (const w of [f, l]) await w.tell({ ask: 9, op: "close", args: [] });
});

{
  const a = await worker();
  await a.tell({ open: { name: "late-word-gone" } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const [aCh] = channels.get("zsp:late-word-gone")!;
  const b = await worker();
  await b.tell({ open: { name: "late-word-gone" } });
  await b.tell({ ask: 1, op: "identity", args: [] });
  const f = await worker();
  await f.tell({ open: { name: "late-word-gone" } });
  await f.tell({ ask: 1, op: "scope", args: [] });
  const before = answered(f.said, 1)?.value as number;
  const fCh = [...channels.get("zsp:late-word-gone")!].at(-1)!;
  const late: (() => void)[] = [];
  const spy = new Channel("zsp:late-word-gone");
  const ofB: (() => void)[] = [];
  let holdB = true;
  between = (from, to, data, hear) => {
    if (holdB && to === fCh && from !== aCh && from !== spy) return void ofB.push(hear);
    if (from !== aCh) return void setTimeout(hear);
    if ("left" in (data as object)) return;
    if (to === fCh) late.push(hear);
    else setTimeout(hear);
  };
  spy.postMessage({ anyone: true, probe: "before it went" });
  await until("a says it is there", () => late.length > 0);
  spy.close();
  await a.tell({ ask: 9, op: "close", args: [] });
  await leads(b, 2);
  const asked = f.tell({ ask: 5, op: "identity", args: [] });
  holdB = false;
  for (const hear of ofB.splice(0)) setTimeout(hear);
  await asked;
  await f.tell({ ask: 2, op: "scope", args: [] });
  assert.equal(answered(f.said, 2)?.value, before + 1, JSON.stringify(answered(f.said, 2)));
  const asking = f.tell({ ask: 3, op: "scope", args: [] });
  for (const hear of late.splice(0)) hear();
  between = undefined;
  await asking;
  assert.equal(answered(f.said, 3)?.value, before + 2, `what f asked of the holder there, as a gone one's word came late: ${JSON.stringify(answered(f.said, 3))}`);
  await f.tell({ ask: 4, op: "scope", args: [] });
  assert.equal(answered(f.said, 4)?.value, before + 3, JSON.stringify(answered(f.said, 4)));
  for (const w of [f, b]) await w.tell({ ask: 9, op: "close", args: [] });
}

for (const seed of [1, 2, 3, 4]) {
  let r = seed * 2654435761;
  const random = () => ((r = (r * 1103515245 + 12345) % 2 ** 31) / 2 ** 31);
  const store = `shuffled-${seed}`;
  const a = await worker();
  await a.tell({ open: { name: store } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const next = [];
  for (let i = 0; i < 3; i++) {
    const w = await worker();
    await w.tell({ open: { name: store } });
    await w.tell({ ask: 1, op: "identity", args: [] });
    next.push(w);
  }
  const known = new Set(channels.get("zsp:" + store));
  const due = new Map<Channel, number>();
  between = (from, to, _data, hear) => {
    if (known.has(to)) return void setTimeout(hear);
    const at = Math.max(performance.now() + random() * 40, due.get(from) ?? 0);
    due.set(from, at);
    setTimeout(hear, at - performance.now());
  };
  const f = await worker();
  await f.tell({ open: { name: store } });
  const asking: Promise<void>[] = [];
  let id = 1;
  const ops = new Map<number, Op>();
  const ask = () => {
    const op: Op = random() < 0.5 ? "identity" : "scope";
    ops.set(id, op);
    asking.push(f.tell({ ask: id++, op, args: [] }));
  };
  ask();
  for (const [i, w] of [a, ...next].entries()) {
    ask();
    if (i < next.length) {
      void (random() < 0.5 ? w.tell({ ask: 9, op: "close", args: [] }) : w.tell({ away: true }));
      await leads(next[i], 2);
      ask();
    }
  }
  const t = performance.now();
  await Promise.race([Promise.all(asking), sleep(3 * 3000)]);
  const unanswered = [...Array(id - 1).keys()].map((i) => i + 1).filter((i) => answered(f.said, i) === undefined);
  assert.deepEqual(unanswered, [], `${seed}: unanswered after ${performance.now() - t} ms: ${JSON.stringify(f.said)}`);
  const told = [...ops].map(([i, op]) => ({ op, ...answered(f.said, i)! }));
  assert.deepEqual(told.filter((t) => t.error !== undefined), [], `${seed}: against holders there, each saying it let go`);
  const made = told.filter((t) => t.op === "scope").map((t) => t.value as number);
  await f.tell({ ask: id, op: "scope", args: [] });
  const last = answered(f.said, id)?.value as number;
  assert.equal(new Set(made).size, made.length, `${seed}: scopes ${made}, one said twice`);
  assert(made.every((m) => m < last) && last - (made.length ? Math.min(...made) : last) === made.length, `${seed}: scopes ${made}, then ${last}: one done twice, or not at all`);
  between = undefined;
  for (const w of [f, next[next.length - 1]]) await w.tell({ ask: 9, op: "close", args: [] });
}

for (const seed of [1, 2, 3, 4, 5, 6, 7, 8]) {
  let r = seed * 2654435761;
  const random = () => ((r = (r * 1103515245 + 12345) % 2 ** 31) / 2 ** 31);
  const store = `hard-ways-${seed}`;
  const name = "zsp:" + store;
  const a = await worker();
  await a.tell({ open: { name: store } });
  await a.tell({ ask: 1, op: "create", args: [] });
  const holders = [a];
  for (let i = 0; i < 4; i++) {
    const w = await worker();
    await w.tell({ open: { name: store } });
    await w.tell({ ask: 1, op: "identity", args: [] });
    holders.push(w);
  }
  const chOf = new Map<(typeof holders)[number], Channel>();
  {
    const seen = [...channels.get(name)!];
    holders.forEach((w, i) => chOf.set(w, seen[i]));
  }
  const known = new Set(channels.get(name));
  const gone = new Set<Channel>();
  const frozen = new Set<Channel>();
  const thawed: (() => void)[] = [];
  const due = new Map<Channel, Map<Channel, number>>();
  between = (from, to, data, hear) => {
    if (gone.has(from) && "left" in (data as object)) return;
    if (frozen.has(from) || frozen.has(to)) return void thawed.push(hear);
    if (known.has(to)) return void setTimeout(hear);
    const of = due.get(from) ?? (due.set(from, new Map()), due.get(from)!);
    const at = Math.max(performance.now() + random() * 40, of.get(to) ?? 0);
    of.set(to, at);
    setTimeout(hear, at - performance.now());
  };
  const followers: Awaited<ReturnType<typeof worker>>[] = [];
  for (let i = 0; i < 3; i++) {
    const f = await worker();
    await f.tell({ open: { name: store } });
    followers.push(f);
  }
  const base = await (async () => {
    await followers[0].tell({ ask: 100, op: "scope", args: [] });
    return answered(followers[0].said, 100)!.value as number;
  })();
  const asks: { w: (typeof followers)[number]; id: number; op: Op }[] = [];
  const asking: Promise<void>[] = [];
  let id = 1;
  const ask = (w = followers[Math.floor(random() * followers.length)], op: Op = random() < 0.5 ? "identity" : "scope") => {
    asks.push({ w, id, op });
    asking.push(w.tell({ ask: id++, op, args: [] }));
  };
  const ways = ["closed", "put away", "gone without a word", "frozen a while, then closed", "its storage failing"] as const;
  for (let i = 0; i < holders.length - 1; i++) {
    const w = holders[i];
    const way = ways[Math.floor(random() * ways.length)];
    ask(), ask();
    if (way === "frozen a while, then closed") {
      frozen.add(chOf.get(w)!);
      ask();
      await sleep(200 + random() * 1300);
      frozen.delete(chOf.get(w)!);
      for (const hear of thawed.splice(0)) setTimeout(hear);
      ask();
    }
    if (way === "its storage failing") {
      failFlush = "*";
      ask(w, "scope");
      await until(`${seed}: its storage failed`, () => w.said.some((s) => "failed" in s), 3000);
      failFlush = undefined;
    } else if (way === "gone without a word") {
      gone.add(chOf.get(w)!);
      void w.tell({ away: true });
    } else if (way === "put away") void w.tell({ away: true });
    else void w.tell({ ask: 9, op: "close", args: [] });
    ask();
    await leads(holders[i + 1], 50 + i);
    ask();
  }
  const t = performance.now();
  await Promise.race([Promise.all(asking), sleep(4 * 3000)]);
  const told = asks.map((x) => ({ ...x, said: answered(x.w.said, x.id) }));
  const unanswered = told.filter((x) => x.said === undefined).map((x) => `${x.op} ${x.id}`);
  assert.deepEqual(unanswered, [], `${seed}: unanswered after ${performance.now() - t} ms`);
  const scopes = told.filter((x) => x.op === "scope");
  const done = scopes.filter((x) => x.said!.error === undefined).map((x) => x.said!.value as number);
  const maybe = scopes.filter((x) => x.said!.name === "Uncertain").length;
  await followers[0].tell({ ask: 101, op: "scope", args: [] });
  const last = answered(followers[0].said, 101)!.value as number;
  const made = last - base - 1;
  assert.equal(new Set(done).size, done.length, `${seed}: scopes ${done}: one said to be done twice`);
  assert(done.every((d) => d > base && d < last), `${seed}: scopes ${done}, between ${base} and ${last}`);
  assert(made >= done.length && made <= done.length + maybe, `${seed}: ${made} made, ${done.length} said to be done and ${maybe} Uncertain: done twice, or said done and not`);
  between = undefined;
  for (const w of [...followers, holders[holders.length - 1]]) await w.tell({ ask: 9, op: "close", args: [] });
}

{
  let uncertain = 0;
  for (const file of ["*", "roster.0", "roster.1", "keys.0", "keys.1"]) {
    const store = "governing-" + (file === "*" ? "all" : file.replace(/[^a-z0-9]/g, ""));
    const a = await worker();
    await a.tell({ open: { name: store } });
    await a.tell({ ask: 1, op: "create", args: [] });
    const b = await worker();
    await b.tell({ open: { name: store } });
    await b.tell({ ask: 1, op: "scope", args: [] });
    const before = answered(b.said, 1)?.value as number;
    failFlush = file;
    await b.tell({ ask: 2, op: "scope", args: [] });
    const told = answered(b.said, 2)!;
    failFlush = undefined;
    await until("both hear", () => a.said.some((r) => "failed" in r) && b.said.some((r) => "failed" in r), 3000).catch(() => {});
    await a.tell({ ask: 9, op: "close", args: [] });
    await b.tell({ ask: 3, op: "scope", args: [] });
    const next = answered(b.said, 3)?.value;
    const all = `told ${JSON.stringify(told)}, the scope before ${before}, the next ${next}; the leader said ${JSON.stringify(a.said)}, the asker ${JSON.stringify(b.said)}`;
    assert(next === before + 1 || next === before + 2, `${file}: done more than once, or the store lost what was made before: ${all}`);
    const done = next === before + 2;
    if (told.error !== undefined && told.name !== "Uncertain") assert(!done, `${file}: said to have failed, and done: ${all}`);
    if (told.error === undefined) assert(done && told.value === before + 1, `${file}: said to be done, and not: ${all}`);
    if (told.name === "Uncertain") uncertain++;
    await b.tell({ ask: 9, op: "close", args: [] });
  }
  assert(uncertain > 0, "no file failing as the change was made was said to make it Uncertain");
}

await clocked(async (advance, turns) => {
  const stuck = pause("stuck", "tree");
  const a = await worker();
  await a.tell({ open: { name: "stuck" } });
  void a.tell({ ask: 1, op: "identity", args: [] });
  await stuck.reached;
  let anyone = 0;
  const spy = new Channel("zsp:stuck");
  spy.onmessage = (e) => void ((e.data as { anyone?: true }).anyone && anyone++);
  const waiting: Awaited<ReturnType<typeof worker>>[] = [];
  for (let i = 0; i < 8; i++) {
    const f = await worker();
    await f.tell({ open: { name: "stuck" } });
    void f.tell({ ask: 1, op: "identity", args: [] });
    waiting.push(f);
    await turns();
    await advance(100);
  }
  await advance(4 * 3000);
  spy.close();
  console.log(`     eight waiting on a holder stuck opening the store: ${anyone} asked whether it is there`);
  const said = waiting.map((f) => answered(f.said, 1));
  assert(said.every((x) => x?.name === "StoreLocked"), `asked of a holder stuck opening the store: ${JSON.stringify(said)}`);
  assert.equal(anyone, 2, `${anyone} asked whether it is there, rather than one at a time`);
});

for (const seed of [1, 2, 3, 4, 5, 6]) {
  await clocked(async (advance, turns, later, clock) => {
    let r = seed * 2654435761;
    const random = () => ((r = (r * 1103515245 + 12345) % 2 ** 31) / 2 ** 31);
    const store = `stuck-late-${seed}`;
    const stuck = pause(store, "tree");
    const a = await worker();
    await a.tell({ open: { name: store } });
    void a.tell({ ask: 1, op: "identity", args: [] });
    await stuck.reached;
    const [aCh] = channels.get("zsp:" + store)!;
    const asked = new Map<Channel, number>();
    const last = new Map<Channel, Map<Channel, number>>();
    between = (from, to, data, hear) => {
      if (to === aCh && (data as { anyone?: true }).anyone) asked.set(from, (asked.get(from) ?? 0) + 1);
      const of = last.get(from) ?? (last.set(from, new Map()), last.get(from)!);
      const at = Math.max(clock() + Math.floor(random() * 2000), of.get(to) ?? 0);
      of.set(to, at);
      later(at, hear);
    };
    const waiting: Awaited<ReturnType<typeof worker>>[] = [];
    try {
      for (let i = 0; i < 8; i++) {
        const f = await worker();
        await f.tell({ open: { name: store } });
        void f.tell({ ask: 1, op: "identity", args: [] });
        waiting.push(f);
        await turns();
        await advance(100);
      }
      await advance(10 * 3000);
    } finally {
      between = undefined;
    }
    const said = waiting.map((f) => answered(f.said, 1));
    assert(said.every((x) => x?.name === "StoreLocked"), `${seed}: asked of a holder stuck opening the store: ${JSON.stringify(said)}`);
    const most = Math.max(0, ...asked.values());
    assert(most <= 2, `${seed}: a worker asked whether it is there ${most} times`);
  });
}

{
  const w = await worker();
  let here = 0;
  const probe = new Channel("zsp:said-again");
  probe.onmessage = (e) => void ((e.data as { here?: true }).here && here++);
  failFlush = "device.1";
  const journal = pause("said-again", "journal");
  await w.tell({ open: { name: "said-again" } });
  void w.tell({ ask: 1, op: "identity", args: [] });
  await journal.reached;
  probe.postMessage({ anyone: true });
  await until("it says it is there", () => here === 1);
  journal.release();
  await until("its node fails", () => w.said.some((r) => "failed" in r));
  failFlush = undefined;
  const tree = pause("said-again", "tree");
  void w.tell({ ask: 2, op: "identity", args: [] });
  await tree.reached;
  for (const t = performance.now(); here === 1 && performance.now() - t < 5000; await sleep(100)) probe.postMessage({ anyone: true });
  assert.equal(here, 2, "holding the store again, it did not say it is there when first asked");
  tree.release();
  await w.tell({ ask: 3, op: "close", args: [] });
  probe.close();
}

{
  const l = await worker();
  await l.tell({ open: { name: "busy" } });
  await l.tell({ ask: 1, op: "create", args: [] });
  const here: number[] = [];
  for (const c of channels.get("zsp:busy") ?? []) {
    const hear = c.onmessage!;
    c.onmessage = (e) => void (!(e.data as { ask?: string }).ask && hear(e));
    const say = c.postMessage.bind(c);
    c.postMessage = (data) => ((data as { here?: true }).here && here.push(performance.now()), say(data));
  }
  const followers: Awaited<ReturnType<typeof worker>>[] = [];
  for (let i = 0; i < 8; i++) {
    const f = await worker();
    await f.tell({ open: { name: "busy" } });
    followers.push(f);
  }
  for (const f of followers) void f.tell({ ask: 1, op: "member", args: [] });
  await until("it says it is there", () => here.length > 0, 10000);
  await sleep(500);
  console.log(`     eight asking at once of a leader slow to answer: it said it is there ${here.length} times`);
  const gaps = here.slice(1).map((t, i) => t - here[i]);
  assert(gaps.every((g) => g > 999), `it said it is there more often than once a second: ${gaps.map((g) => g.toFixed(3))} ms apart`);
  assert(here.length > 0, "it never said it is there");
}

{
  assert.throws(() => storePath("a\\b"), RangeError);
  const store = await Store.open(await OpfsVolume.at("zsp/drop"), 1 << 20);
  store.logWrite(0, new Uint8Array(10));
  await sleep(10);
  failClose = "00000000.log";
  store.logDrop(0);
  failClose = undefined;
  await store.close();
}

{
  let store = await Store.open(await OpfsVolume.at("zsp/found"), 1 << 20);
  for (const what of ["device", "space", "keys", "roster"] as const) store.keep(what, new Uint8Array(4)), store.keep(what, new Uint8Array(5));
  assert(store.logWrite(0, new Uint8Array(10)));
  await sleep(10);
  assert(store.logSync());
  await store.close();
  const count = (of: RegExp) => [...flushes].reduce((n, [path, k]) => n + (of.test(path) ? k : 0), 0);
  const kept = count(/^\/zsp\/found\/(device|space|keys|roster)\.[01]$/), logs = count(/^\/zsp\/found\/.*\.log$/);
  store = await Store.open(await OpfsVolume.at("zsp/found"), 1 << 20);
  assert.equal(count(/^\/zsp\/found\/(device|space|keys|roster)\.[01]$/) - kept, 4, "the latest of each thing kept was not made durable");
  assert(store.logSync());
  assert(count(/^\/zsp\/found\/.*\.log$/) > logs, "a sync of the log made nothing it found durable");
  await store.close();
}

const page = new EventTarget();
const tabDocument = new EventTarget();
setMaxListeners(0, page, tabDocument);
Object.defineProperty(tabDocument, "visibilityState", { value: "visible", writable: true });
Object.assign(globalThis, { document: tabDocument, addEventListener: page.addEventListener.bind(page), removeEventListener: page.removeEventListener.bind(page) });
const posted: { to: "worker" | "pipe"; what: any; cells?: number[] }[] = [];
const workerEnds = new WeakSet<MessagePort>();
const portPost = MessagePort.prototype.postMessage;
MessagePort.prototype.postMessage = function (this: MessagePort, message: unknown, ...rest: unknown[]) {
  if (!workerEnds.has(this)) posted.push({ to: "pipe", what: message, cells: cellKinds((message as { data?: unknown } | null)?.data) });
  return (portPost as (...a: unknown[]) => void).call(this, message, ...rest);
} as typeof portPost;
let refusePipes = false;
let dials = 0;
let keepTimes = false;
const afters: number[] = [];
let tabSide: { onmessage: ((e: { data: Report }) => void) | null } | undefined;
const lost = new Set<string>();
let throwing = false;
let unheardNext = false;
const tabWorkers: TabWorker[] = [];
class TabWorker {
  onmessage: ((e: { data: Report }) => void) | null = null;
  onerror: unknown = null;
  readonly url: string;
  channel?: Channel;
  #w = worker();
  #ends: MessagePort[] = [];
  #stopped = false;
  constructor(url?: unknown) {
    this.url = String(url);
    tabSide = this;
    tabWorkers.push(this);
    const unheard = unheardNext;
    const say = (r: Report) => setTimeout(() => this.#stopped || unheard || this.onmessage?.({ data: r }));
    void this.#w.then((w) => (w.said.forEach(say), w.watch(say)));
    if (throwing) queueMicrotask(() => (this.onerror as (e: { message: string }) => void)({ message: "it could not be started" }));
  }
  postMessage(c: { connect?: MessagePort; after?: number; op?: string }): void {
    posted.push({ to: "worker", what: c });
    if (this.#stopped || (c.op && lost.has(c.op))) return;
    if (c.connect) {
      dials++;
      if (refusePipes) return void c.connect.postMessage({ close: true });
      workerEnds.add(c.connect);
      this.#ends.push(c.connect);
    }
    if (c.after !== undefined && keepTimes) return void afters.push(c.after);
    void this.#w.then((w) =>
      setTimeout(() => {
        const open = (c as { open?: { name: string } }).open;
        const before = new Set(open ? channels.get("zsp:" + open.name) : []);
        void w.tell(c);
        if (open) this.channel = [...(channels.get("zsp:" + open.name) ?? [])].find((x) => !before.has(x));
      }),
    );
  }
  crash(): void {
    this.terminate();
    void this.#w.then((w) => setTimeout(() => void w.tell({ away: true })));
  }
  terminate(): void {
    this.#stopped = true;
    for (const end of this.#ends) end.close();
  }
  get stopped(): boolean {
    return this.#stopped;
  }
  get ran(): Promise<unknown> {
    return this.#w;
  }
}
Object.defineProperty(globalThis, "Worker", { value: TabWorker, configurable: true });
const { open: openDevice } = await import("../src/browser.ts");
const Notes = { title: columns.string(16), body: columns.text(17) };
const cellKinds = (data: unknown): number[] => {
  const kinds: number[] = [];
  if (!(data instanceof Uint8Array)) return kinds;
  for (let at = 0; at < data.length; ) {
    let n = 0, shift = 0;
    while (data[at] & 128) (n += (data[at++] & 127) * 2 ** shift), (shift += 7);
    n += data[at++] * 2 ** shift;
    const frame = data.subarray(at, at + n);
    at += n;
    if (frame[0] !== 7) continue;
    let p = 1;
    while (frame[p] & 128) p++;
    p++;
    while (p < frame.length) {
      const kind = frame[p++];
      kinds.push(kind & 127);
      if (!(kind & 128)) p += 16;
      p += 1 + 16;
      let len = 0, sh = 0;
      while (frame[p] & 128) (len += (frame[p++] & 127) * 2 ** sh), (sh += 7);
      len += frame[p++] * 2 ** sh;
      p += len;
    }
  }
  return kinds;
};
async function typing(name: string, typed: string, made = (device: Awaited<ReturnType<typeof openDevice>>) => device.client()) {
  const device = await openDevice({ name });
  await device.create();
  const client = made(device);
  await until("the client may write", () => client.may(1, "write"));
  let id = "";
  await client.write(1, (change) => (id = change.insert(Notes, "notes", 1, { title: "t" })));
  const editor = client.text(id, Notes.body);
  editor.append(typed);
  await until("it is typed", () => editor.read() === typed);
  return { device, client, editor, id };
}
async function bodyOf(device: Awaited<ReturnType<typeof openDevice>>, id: string): Promise<string | undefined> {
  const reader = device.client();
  await until("the reader is up", () => reader.ready);
  const answer = await reader.fetch({ scope: 1, table: Notes, where: where.ids([id]) });
  await reader.close();
  return answer.rows[0]?.body;
}
{
  refusePipes = keepTimes = true;

  const device = await openDevice({ name: "tab-closing" });
  const client = device.client();
  await until("its client is to dial again", () => afters.length > 0);
  const dialled = dials;
  const closing = device.close();
  tabSide!.onmessage!({ data: { due: afters[0] } });
  await closing;
  assert.equal(dials, dialled, "a client dialled again as its device closed");
  void client.close();
  refusePipes = keepTimes = false;
}

{
  const device = await openDevice({ name: "tab-crossed" });
  await device.create();
  const asking = device.scope().then(String, (e: Error) => "error: " + e.message);
  tabSide!.onmessage!({ data: { failed: "storage failed: the node has stopped rather than lose what it said was durable" } });
  const said = await asking;
  const next = String(await device.scope());
  assert.equal(next, said.startsWith("error") ? "2" : "3", `told ${said}, and the next scope made is ${next}: what was told it failed was done`);
  await device.close();
}

{
  const { device, editor } = await typing("tab-frozen", "typed as the tab froze");
  const from = posted.length;
  tabDocument.dispatchEvent(new Event("freeze"));
  const stopped = posted.findIndex((x, i) => i >= from && x.to === "worker" && "away" in x.what);
  assert(stopped >= 0, "the worker was not told to stop");
  assert(posted.slice(from, stopped).some((x) => x.to === "pipe" && x.cells?.includes(4)), "what was typed was not sealed and sent before the worker was stopped");
  tabDocument.dispatchEvent(new Event("resume"));
  await editor.close();
  await device.close();
}

{
  const { device, client, id } = await typing("tab-hidden", "typed as the tab was hidden");
  page.addEventListener("pagehide", () => void client.close(), { once: true });
  page.dispatchEvent(new Event("pagehide"));
  page.dispatchEvent(Object.assign(new Event("pageshow"), { persisted: true }));
  assert.equal(await bodyOf(device, id), "typed as the tab was hidden", "what was typed as the tab was hidden was lost");
  await device.close();
}

{
  const { device, id } = await typing("tab-closed", "typed as the device closed");
  await device.close();
  const again = await openDevice({ name: "tab-closed" });
  assert.equal(await bodyOf(again, id), "typed as the device closed", "what was typed was lost as the device closed");
  await again.close();
}

{
  const { device, client, id } = await typing("tab-unseen", "typed before the tab was hidden");
  (tabDocument as unknown as { visibilityState: string }).visibilityState = "hidden";
  tabDocument.dispatchEvent(new Event("visibilitychange"));
  await client.write(1, () => {});
  const other = await openDevice({ name: "tab-unseen" });
  assert.equal(await bodyOf(other, id), "typed before the tab was hidden", "what was typed before the tab was hidden was not durable then");
  await other.close();
  (tabDocument as unknown as { visibilityState: string }).visibilityState = "visible";
  await device.close();
}

{
  const { id } = await typing("tab-discarded", "typed as the tab froze, for good");
  tabDocument.dispatchEvent(new Event("freeze"));
  const next = await openDevice({ name: "tab-discarded" });
  assert.equal(await bodyOf(next, id), "typed as the tab froze, for good", "what was typed as the tab froze was lost with it");
  await next.close();
}

{
  const leader = await openDevice({ name: "tab-follower" });
  await leader.create();
  const follower = await openDevice({ name: "tab-follower" });
  const client = follower.client();
  await until("the follower's client may write", () => client.may(1, "write"));
  let id = "";
  await client.write(1, (change) => (id = change.insert(Notes, "notes", 1, { title: "acknowledged" })));
  tabWorkers[tabWorkers.length - 1].terminate();
  await leader.close();
  const again = await openDevice({ name: "tab-follower" });
  const reader = again.client();
  await until("the reader is up", () => reader.ready);
  const answer = await reader.fetch({ scope: 1, table: Notes, where: where.ids([id]) });
  assert.equal(answer.rows[0]?.title, "acknowledged", "a write acknowledged to a follower was lost as the follower went");
  await reader.close();
  await again.close();
}

{
  const { device, id } = await typing("tab-made", "typed by a client made on connect", (d) => new Client({ connect: d.connect }));
  await device.close();
  const again = await openDevice({ name: "tab-made" });
  assert.equal(await bodyOf(again, id), "typed by a client made on connect", "what a client made on connect typed was lost as the device closed");
  await again.close();
}

const settles = (p: Promise<void>) => Promise.race([p.then(() => "resolved", (e: Error) => `rejected: ${e.name}`), sleep(5000).then(() => "hangs")]);
for (const how of ["closed away", "away as it closes", "its worker gone", "of no space"] as const) {
  const store = "settles-" + how.replace(/ /g, "-");
  let device: Awaited<ReturnType<typeof openDevice>>;
  if (how === "of no space") {
    device = await openDevice({ name: store });
    const editor = device.client().text("00000001" + Math.floor(Date.now() / 1000).toString(16).padStart(8, "0") + "0102030405060708", Notes.body);
    editor.append("typed where there is no space");
  } else ({ device } = await typing(store, "typed as the device closed"));
  const w = tabWorkers[tabWorkers.length - 1];
  if (how === "closed away") tabDocument.dispatchEvent(new Event("freeze"));
  if (how === "its worker gone") {
    w.terminate();
    (w as unknown as { onerror: (e: { message: string }) => void }).onerror({ message: "it was stopped" });
  }
  const closing = device.close();
  if (how === "away as it closes") tabDocument.dispatchEvent(new Event("freeze"));
  const came = await settles(closing);
  assert.notEqual(came, "hangs", `${how}: the device's close never settled`);
  assert(w.stopped || how === "closed away" || how === "away as it closes", `${how}: its worker was not stopped`);
  if (how === "closed away" || how === "away as it closes") tabDocument.dispatchEvent(new Event("resume"));
  console.log(`     a device ${how}: its close ${came}`);
}

{
  const { device, client } = await typing("redial-away", "typed as the tab froze");
  client.on("status", (up) => void (up || device.connect(() => {}, () => {})));
  tabDocument.dispatchEvent(new Event("freeze"));
  await until("the worker lets go of the store", () => !locks.has("zsp:redial-away"), 5000);
  tabDocument.dispatchEvent(new Event("resume"));
  await device.close().catch(() => {});
}

{
  const leader = await openDevice({ name: "frozen-echo" });
  await leader.create();
  const follower = await openDevice({ name: "frozen-echo" });
  const client = follower.client();
  await until("the follower's client may write", () => client.may(1, "write"));
  for (const [n, set] of channels) if (n.startsWith("zsp:frozen-echo:")) [...set][1].postMessage = () => {};
  void client.write(1, (change) => change.insert(Notes, "notes", 1, { title: "had, never acknowledged" }));
  await sleep(2 * 3000 + 1000);
  for (const c of [...(channels.get("zsp:frozen-echo") ?? [])].slice(0, 1)) (c.onmessage = null), (c.postMessage = () => {});
  const pipeLocks = () => [...locks].filter((n) => n.startsWith("zsp:frozen-echo:"));
  tabDocument.dispatchEvent(new Event("freeze"));
  await until("the follower's pipes are let go of", () => pipeLocks().length === 0, 3 * 3000 + 3000);
  tabDocument.dispatchEvent(new Event("resume"));
}

{
  const device = await openDevice({ name: "early-closed" });
  await device.create();
  const client = device.client();
  await until("the client may write", () => client.may(1, "write"));
  let id = "";
  await client.write(1, (change) => (id = change.insert(Notes, "notes", 1, { title: "t" })));
  client.text(id, Notes.body).append("typed as the tab closed");
  page.dispatchEvent(new Event("pagehide"));
  const again = await openDevice({ name: "early-closed" });
  assert.equal(await bodyOf(again, id), "typed as the tab closed", "what was typed before its row was looked for was lost as the tab closed");
  await again.close();
}

for (const how of ["answered since", "back since"] as const) {
  const name = "failed-" + how.replaceAll(" ", "-");
  const { device, editor, id } = await typing(name, "typed");
  tabSide!.onmessage!({ data: { failed: "the store failed for a while" } });
  if (how === "answered since") await device.usage();
  else tabDocument.dispatchEvent(new Event("freeze")), tabDocument.dispatchEvent(new Event("resume"));
  editor.append(" since");
  await device.close();
  const again = await openDevice({ name });
  assert.equal(await bodyOf(again, id), "typed since", `${how}: what was typed was not delivered`);
  await again.close();
}

{
  const { device } = await typing("threw-before", "typed");
  (tabWorkers[tabWorkers.length - 1] as unknown as { onerror: (e: { message: string }) => void }).onerror({ message: "it threw" });
  tabDocument.dispatchEvent(new Event("freeze"));
  tabDocument.dispatchEvent(new Event("resume"));
  const from = posted.length;
  await device.close().catch(() => {});
  assert(posted.slice(from).some((x) => x.to === "worker" && x.what.op === "close"), "the worker started anew was not asked to close");
}

{
  const from = posted.length;
  Object.defineProperty(tabDocument, "visibilityState", { value: "hidden", writable: true });
  const device = await openDevice({ name: "tab-visible" });
  const open = posted.slice(from).find((x) => x.to === "worker" && x.what.open);
  assert.equal(open?.what.open.visible, false, `opened hidden, its worker was told ${JSON.stringify(open?.what.open)}`);
  for (const state of ["visible", "hidden"] as const) {
    const at = posted.length;
    Object.defineProperty(tabDocument, "visibilityState", { value: state, writable: true });
    tabDocument.dispatchEvent(new Event("visibilitychange"));
    const told = posted.slice(at).filter((x) => x.to === "worker").map((x) => x.what);
    assert.deepEqual(told[0], { visible: state === "visible" }, `${state}: its worker was told ${JSON.stringify(told)}`);
  }
  Object.defineProperty(tabDocument, "visibilityState", { value: "visible", writable: true });
  await device.close();
}

{
  refusePipes = keepTimes = true;
  const timed = afters.length;
  const device = await openDevice({ name: "tab-leading" });
  const client = device.client();
  await until("its client waits to dial again", () => afters.length > timed);
  const dialled = dials;
  tabSide!.onmessage!({ data: { leading: true } });
  await until("a client waiting to dial again dials, told a node runs now", () => dials > dialled);
  refusePipes = keepTimes = false;
  void client.close();
  await device.close();
}

{
  const device = await openDevice({ name: "asked-as-it-went" });
  await device.create();
  const away = device.scope().then(() => undefined, (e: Error) => e);
  tabDocument.dispatchEvent(new Event("freeze"));
  assert.equal((await away)?.name, "Uncertain", `put away: ${await away}`);
  tabDocument.dispatchEvent(new Event("resume"));
  lost.add("scope").add("members");
  const closing = device.scope().then(() => undefined, (e: Error) => e);
  const again = device.members().then(() => undefined, (e: Error) => e);
  await device.close();
  assert.equal((await closing)?.name, "Uncertain", `closed: ${await closing}`);
  assert((await again) instanceof Error && (await again)!.name !== "Uncertain", `what may be asked again: ${await again}`);
  lost.clear();
  const adopting = await openDevice({ name: "adopting" });
  const from = posted.length;
  assert.equal(await adopting.adopt(new Uint8Array(200)), false);
  assert.equal(adopting.space, undefined);
  assert.deepEqual(posted.slice(from).flatMap((x) => (x.to === "worker" && x.what.op ? [x.what.op] : [])), ["adopt"], "it asked more after adopting");
  await adopting.close();
}

{
  const { device, client, id } = await typing("threw", "typed");
  lost.add("scope");
  const doing = device.scope().then(() => undefined, (e: Error) => e);
  const again = device.members().then((v) => v, (e: Error) => e);
  const up: boolean[] = [];
  client.on("status", (u) => void up.push(u));
  const wrote = client.write(1, (change) => change.set(id, Notes, { title: "as it threw" }));
  const w = tabWorkers[tabWorkers.length - 1];
  w.terminate();
  (w as unknown as { onerror: (e: { message: string }) => void }).onerror({ message: "it threw" });
  lost.clear();
  const soon = <T>(p: Promise<T>) => Promise.race([p.then((v) => v, (e: Error) => e), sleep(5000).then(() => "still waiting" as const)]);
  const after = await soon(device.usage());
  assert.equal(typeof (after as { held?: number }).held, "number", `asked after, it was ${after}`);
  assert.equal(await soon(wrote), undefined, "what a client wrote was not delivered by the next");
  assert(up.includes(false), "its clients were not told their pipes broke");
  assert(Array.isArray(await soon(again)), "what may be asked again was not asked of the next");
  assert.equal((await doing)?.name, "Uncertain", `asked of a worker that threw: ${await doing}`);
  const later = device.client();
  await until("a client dialled after is up", () => later.ready);
  await later.close();
  await device.close();
  const again_ = await openDevice({ name: "threw" });
  const reader = again_.client();
  await until("the reader is up", () => reader.ready);
  const { rows } = await reader.fetch({ scope: 1, table: Notes, where: where.ids([id]) });
  assert.equal(rows[0]?.title, "as it threw", "what was written as the worker threw was lost");
  await reader.close();
  await again_.close();
}

{
  const device = await openDevice({ name: "threw-anew" });
  await device.create();
  const client = device.client();
  await until("the client may write", () => client.may(1, "write"));
  throwing = true;
  (tabWorkers[tabWorkers.length - 1] as unknown as { onerror: (e: { message: string }) => void }).onerror({ message: "it threw" });
  void client.write(1, (change) => change.insert(Notes, "notes", 2, { title: "never to be" })).catch(() => {});
  const asked = await Promise.race([device.usage().then(() => "answered", (e: Error) => e), sleep(5000).then(() => "waiting")]);
  throwing = false;
  assert(asked instanceof Error && asked.name !== "Uncertain", `asked of a device whose worker cannot start: ${asked}`);
  assert.equal(device.connect(() => {}, () => {}), undefined, "dialled a worker that will never be");
  const closed = await Promise.race([client.close().then(() => "closed", (e: Error) => e), sleep(5000).then(() => "waiting")]);
  assert(closed instanceof Error, `a client of a device whose worker cannot start: ${closed}`);
  const workers = tabWorkers.length;
  await until("another is started", () => tabWorkers.length > workers, 3 * 3000);
  assert.equal(typeof (await device.usage()).held, "number", "the device was not asked again once another was started");
  const later = device.client();
  await until("a client dialled once another was started is up", () => later.ready);
  await later.close();
  await device.close().catch(() => {});
  throwing = true;
  const never = await openDevice({ name: "never-started" }).then(() => undefined, (e: Error) => e);
  throwing = false;
  assert(never instanceof Error && never.name !== "Uncertain", `a worker that could not be started: ${never}`);
}

await clocked(async (advance, turns) => {
  type Tab = { onerror: (e: { message: string }) => void; terminate: () => void; ran: Promise<unknown> };
  const device = await openDevice({ name: "throwing-in-turn" });
  await device.create();
  const latest = () => tabWorkers[tabWorkers.length - 1] as unknown as Tab;
  const settled = <T>(p: Promise<T>) => {
    const s: { at?: number; value?: T | Error } = {};
    p.then((v) => ((s.at = throws), (s.value = v)), (e: Error) => ((s.at = throws), (s.value = e)));
    return s;
  };
  let throws = 0;
  lost.add("scope").add("usage");
  const asked: { scope: ReturnType<typeof settled<number>>; usage: ReturnType<typeof settled<unknown>>; at: number }[] = [];
  const waits = [0, 2000, 4000, 8000, 16000, 30000, 30000];
  for (const wait of waits) {
    const w = latest();
    await w.ran;
    await turns();
    const count = tabWorkers.length;
    w.terminate();
    throws++;
    w.onerror({ message: "it threw" });
    if (wait > 0) {
      asked.push({ scope: settled(device.scope()), usage: settled(device.usage()), at: throws });
      await advance(wait - 1);
      assert.equal(tabWorkers.length, count, `throw ${throws}: another was started before ${wait} ms`);
      assert(asked.at(-1)!.scope.at === undefined && asked.at(-1)!.usage.at === undefined, `throw ${throws}: what was asked as there was no worker was settled before one was started`);
      await advance(1);
    }
    await turns();
    assert.equal(tabWorkers.length, count + 1, `throw ${throws}: none was started ${wait} ms after`);
    for (const a of asked) {
      const n = throws - a.at;
      assert.equal(a.scope.at === undefined, n === 0, `asked after throw ${a.at}, as of throw ${throws}: scope ${a.scope.at === undefined ? "unsettled" : "settled"}`);
      assert.equal(a.usage.at === undefined, n < 2, `asked after throw ${a.at}, as of throw ${throws}: usage ${a.usage.at === undefined ? "unsettled" : "settled"}`);
    }
  }
  for (const a of asked.filter((a) => a.usage.at !== undefined)) {
    assert.equal(a.scope.at, a.at + 1);
    assert((a.scope.value as Error).name === "Uncertain", `what may not be asked again, of a worker that threw: ${a.scope.value}`);
    assert.equal(a.usage.at, a.at + 2);
    assert(a.usage.value instanceof Error && a.usage.value.name !== "Uncertain", `what may be asked again, of two workers that threw: ${a.usage.value}`);
  }
  lost.clear();
  const used = settled(device.usage());
  await until("it is answered", () => used.at !== undefined);
  assert.equal(typeof (used.value as { held?: number }).held, "number", `asked of a worker that runs: ${used.value}`);
  const count = tabWorkers.length;
  await turns();
  latest().terminate();
  latest().onerror({ message: "it threw" });
  await turns();
  assert.equal(tabWorkers.length, count + 1, "once a worker answered, the next that threw was not started again at once");
  await device.close().catch(() => {});
});

await clocked(async (advance, turns) => {
  type Tab = { onerror: (e: { message: string }) => void; ran: Promise<unknown> };
  const latest = () => tabWorkers[tabWorkers.length - 1] as unknown as Tab;
  let throwOnFailure = false;
  const device = await openDevice({
    name: "threw-redialled",
    onFailure: () => {
      if (throwOnFailure) throw new Error("the application threw, told the worker failed");
    },
  });
  await device.create();
  await latest().ran;
  await turns();
  unheardNext = true;
  let count = tabWorkers.length;
  latest().onerror({ message: "it threw" });
  await turns();
  unheardNext = false;
  assert.equal(tabWorkers.length, count + 1, "none was started at once after one that threw once it ran");
  await latest().ran;
  let again: unknown = "not dialled again";
  let closedAgain = false;
  const first = device.connect(
    () => {},
    () => void (again = device.connect(() => {}, () => void (closedAgain = true))),
  );
  assert(first, "the device was not dialled");
  const thrown: unknown[] = [];
  const caught = (e: unknown) => void thrown.push(e);
  process.on("uncaughtException", caught);
  try {
    throwOnFailure = true;
    count = tabWorkers.length;
    latest().onerror({ message: "it could not be started" });
    throwOnFailure = false;
    await turns();
  } finally {
    process.off("uncaughtException", caught);
  }
  assert(again === undefined || closedAgain, `dialled again as its pipe broke, a worker never started, it was handed ${again === "not dialled again" ? "nothing, never told" : "a pipe that goes nowhere"}`);
  assert.equal(again, undefined, "dialled again as its pipe broke, a worker never started");
  assert.equal(thrown.length, 1, `what the application threw was not thrown after: ${thrown}`);
  await advance(2000);
  await turns();
  assert.equal(tabWorkers.length, count + 1, "no worker was started after the application threw, told the last failed");
  assert.equal(typeof (await device.usage()).held, "number", "the device was not asked again");
  await device.close().catch(() => {});
});

for (const how of ["after one threw", "after its tab was back"] as const) {
  type Tab = { onerror: (e: { message: string }) => void; terminate: () => void };
  const name = "threw-follower-" + how.replaceAll(" ", "-");
  const leader = await openDevice({ name });
  await leader.create();
  const before = await leader.scope();
  const tab = await openDevice({ name });
  if (how === "after one threw") {
    const first = tabWorkers[tabWorkers.length - 1] as unknown as Tab;
    first.terminate();
    first.onerror({ message: "it threw" });
  } else tabDocument.dispatchEvent(new Event("freeze")), tabDocument.dispatchEvent(new Event("resume"));
  const workers = tabWorkers.length;
  let answer: (() => void) | undefined;
  between = (_from, _to, data, hear) => {
    const d = data as { answer?: unknown; value?: unknown };
    if (answer === undefined && typeof d.answer === "string" && typeof d.value === "number") return void (answer = hear);
    setTimeout(hear);
  };
  const scoping = tab.scope().then((v) => v, (e: Error) => e);
  await until("the leader has done it, its answer on its way", () => answer !== undefined, 10000);
  const w = tabWorkers[tabWorkers.length - 1] as unknown as Tab;
  w.terminate();
  w.onerror({ message: "it threw again" });
  between = undefined;
  const told = await scoping;
  assert(told instanceof Error && told.name === "Uncertain", `${how}: what the leader did as the follower's worker threw: ${told}`);
  assert.equal(await leader.scope(), before + 2, `${how}: done other than once`);
  await until(`${how}: another is started`, () => tabWorkers.length > workers, 3 * 3000);
  assert.equal(typeof (await tab.usage()).held, "number", `${how}: the device was not asked again`);
  assert.notEqual(tab.connect(() => {}, () => {}), undefined, `${how}: the device was not dialled again`);
  await tab.close().catch(() => {});
  await leader.close();
}

async function virtually(
  f: (v: { run: (ms: number) => Promise<void>; until: (what: () => boolean, ms: number) => Promise<boolean>; now: () => number }) => Promise<void>,
): Promise<void> {
  const real = { setTimeout: globalThis.setTimeout, clearTimeout: globalThis.clearTimeout, perf: performance.now, date: Date.now };
  const base = Date.now();
  let now = 0;
  let order = 0;
  const timers = new Map<object, { at: number; order: number; f: () => void }>();
  const busy = async () => {
    for (let i = 0; i < 10; i++) await new Promise((done) => setImmediate(done));
  };
  const next = () => {
    let first: [object, { at: number; order: number; f: () => void }] | undefined;
    for (const e of timers) if (!first || e[1].at < first[1].at || (e[1].at === first[1].at && e[1].order < first[1].order)) first = e;
    return first;
  };
  const until = async (what: () => boolean, ms: number) => {
    const end = now + ms;
    for (;;) {
      await busy();
      while (importing > 0) await new Promise((done) => real.setTimeout(done, 1)), await busy();
      if (what()) return true;
      const t = next();
      if (!t || t[1].at > end) {
        now = end;
        return what();
      }
      timers.delete(t[0]);
      now = Math.max(now, t[1].at);
      t[1].f();
    }
  };
  globalThis.setTimeout = ((g: (...a: unknown[]) => void, ms?: number, ...a: unknown[]) => {
    const h = {};
    timers.set(h, { at: now + Math.max(0, Number(ms) || 0), order: order++, f: () => g(...a) });
    return h;
  }) as typeof setTimeout;
  globalThis.clearTimeout = ((h: unknown) => void (h && timers.delete(h as object))) as typeof clearTimeout;
  performance.now = () => now;
  Date.now = () => base + Math.floor(now);
  const realFetch = globalThis.fetch;
  const realCompile = WebAssembly.compileStreaming;
  globalThis.fetch = ((u: unknown, ...a: unknown[]) => (String(u) === WASM_HERE ? Promise.resolve(new Response()) : (realFetch as (...x: unknown[]) => Promise<Response>)(u, ...a))) as typeof fetch;
  WebAssembly.compileStreaming = async () => module;
  try {
    await f({ run: async (ms) => void (await until(() => false, ms)), until, now: () => now });
  } finally {
    globalThis.setTimeout = real.setTimeout;
    globalThis.clearTimeout = real.clearTimeout;
    performance.now = real.perf;
    Date.now = real.date;
    globalThis.fetch = realFetch;
    WebAssembly.compileStreaming = realCompile;
  }
}
const WASM_HERE = "zsp-test:node.wasm";

{
  type Device = Awaited<ReturnType<typeof openDevice>>;
  type Op = "scope" | "members" | "usage";
  const [from, to] = (process.env.ZSP_SEEDS ?? "1-12").split("-").map(Number);
  const HEARD = 3000;
  for (let seed = from; seed <= (to ?? from); seed++) {
    await virtually(async ({ run, until, now }) => {
      let r = seed * 2654435761;
      const random = () => ((r = (r * 1103515245 + 12345) % 2 ** 31) / 2 ** 31);
      let j = seed * 40503;
      const jitter = () => ((j = (j * 1103515245 + 12345) % 2 ** 31) / 2 ** 31);
      const pick = <T>(xs: T[]) => xs[Math.floor(random() * xs.length)];
      const name = `wide-${seed}`;
      let failures = 0;
      type Tab = { n: number; device: Device; gone: boolean };
      const tabs: Tab[] = [];
      const workerOf = (t: Tab) => tabWorkers.findLast((w) => w.url === `file:///tab-${t.n}`)!;
      const live = () => tabs.filter((t) => !t.gone);
      type Trouble = { kind: "throws" | "crashes" | "is frozen" | "fails storage"; from: number; to: number };
      const troubles: Trouble[] = [];
      const trouble = (kind: Trouble["kind"], from: number) => {
        const t = { kind, from, to: Infinity };
        troubles.push(t);
        return t;
      };
      const settled = <T>(p: Promise<T>) => {
        const s: { at?: number; value?: T | Error } = {};
        p.then((v) => ((s.at = now()), (s.value = v)), (e: Error) => ((s.at = now()), (s.value = e)));
        return s;
      };
      const drive = async <T>(what: string, p: Promise<T>, ms = 3 * HEARD): Promise<T> => {
        const s = settled(p);
        if (!(await until(() => s.at !== undefined, ms))) throw new Error(`${seed}: ${what}: not in ${ms} ms on the test's clock`);
        if (s.value instanceof Error) throw s.value;
        return s.value as T;
      };
      const openTab = async () => {
        const n = tabs.length;
        const device = await drive(`tab ${n} opens`, openDevice({ name, worker: `file:///tab-${n}`, wasm: WASM_HERE, onFailure: () => void failures++ }));
        tabs.push({ n, device, gone: false });
      };
      for (let i = 0; i < 6; i++) await openTab();
      await drive("create", tabs[0].device.create());
      const base = await drive("the first scope", tabs[0].device.scope());
      const muted = new Set<Channel>();
      const frozen = new Set<Channel>();
      const thawed: (() => void)[] = [];
      let leader: Channel | undefined;
      const due = new Map<Channel, Map<Channel, number>>();
      between = (from, to, data, hear) => {
        if (muted.has(from) || muted.has(to)) return;
        if ((data as { leader?: true }).leader) leader = from;
        if (frozen.has(from) || frozen.has(to)) return void thawed.push(hear);
        const of = due.get(from) ?? (due.set(from, new Map()), due.get(from)!);
        const at = Math.max(now() + Math.floor(jitter() * 30), of.get(to) ?? 0);
        of.set(to, at);
        setTimeout(hear, at - now());
      };
      type Asked = { tab: Tab; op: Op; at: number; s: ReturnType<typeof settled<unknown>> };
      const asked: Asked[] = [];
      const ask = (tab = pick(live()), op: Op = random() < 0.6 ? "scope" : random() < 0.5 ? "members" : "usage") =>
        void asked.push({ tab, op, at: now(), s: settled(tab.device[op]() as Promise<unknown>) });
      const target = () => {
        const t = live().find((t) => workerOf(t).channel === leader);
        return t && random() < 0.6 ? t : pick(live());
      };
      const throwOnce = async (t: Tab) => {
        const w = workerOf(t);
        await w.ran;
        await run(0);
        ask(t, "scope");
        await run(Math.floor(random() * 40));
        const tr = trouble("throws", now());
        (w as unknown as { onerror: (e: { message: string }) => void }).onerror({ message: "it threw" });
        if (!(await until(() => workerOf(t) !== w, 30000))) throw new Error(`${seed}: tab ${t.n}: no worker was started 30 s after one threw`);
        tr.to = now();
        await workerOf(t).ran;
      };
      const events: string[] = [];
      for (let step = 0; step < 16; step++) {
        for (let k = 1 + Math.floor(random() * 3); k > 0; k--) ask();
        const t = target();
        const e = random();
        const way = e < 0.25 ? "throws" : e < 0.35 ? "throws again and again" : e < 0.47 ? "crashes" : e < 0.6 ? "is frozen a while" : e < 0.7 ? "fails storage" : e < 0.8 ? "is joined by another tab" : "";
        events.push(`${now()} ${t.n}${workerOf(t).channel === leader ? " (leading)" : ""} ${way}`);
        if (way === "throws") await throwOnce(t);
        else if (way === "throws again and again") {
          for (let k = 2 + Math.floor(random() * 3); k > 0; k--) {
            await throwOnce(t);
            if (random() < 0.5) ask(t);
          }
        } else if (way === "crashes") {
          const w = workerOf(t);
          await w.ran;
          await run(0);
          ask(), ask(t, "scope");
          await run(Math.floor(random() * 40));
          const tr = trouble("crashes", now());
          muted.add(w.channel!);
          w.crash();
          t.gone = true;
          await openTab();
          tr.to = now();
        } else if (way === "is frozen a while") {
          await workerOf(t).ran;
          await run(0);
          const ch = workerOf(t).channel!;
          const tr = trouble("is frozen", now());
          frozen.add(ch);
          ask(), ask();
          await run(Math.floor(random() * 2.5 * HEARD));
          frozen.delete(ch);
          for (const hear of thawed.splice(0)) setTimeout(hear);
          tr.to = now();
        } else if (way === "fails storage") {
          const before = failures;
          const tr = trouble("fails storage", now());
          failFlush = "*";
          ask(t, "scope");
          await until(() => failures > before, HEARD);
          failFlush = undefined;
          tr.to = now();
        } else if (way === "is joined by another tab" && live().length < 9) await openTab();
        await run(Math.floor(random() * 1500));
      }
      const last = now();
      const answered = await until(() => asked.every((a) => a.tab.gone || a.s.at !== undefined), 3 * HEARD);
      const all = events.join("; ");
      const unanswered = asked.filter((a) => !a.tab.gone && a.s.at === undefined).map((a) => `tab ${a.tab.n} ${a.op} at ${a.at}`);
      assert(answered, `${seed}: unanswered three silences after ${last}: ${unanswered.join(", ")}, as ${all}`);
      const right = (op: Op, v: unknown) =>
        op === "scope" ? Number.isInteger(v) : op === "members" ? Array.isArray(v) : typeof (v as { held?: unknown })?.held === "number";
      for (const a of asked.filter((a) => a.s.at !== undefined)) {
        const during = troubles.filter((t) => t.from <= a.s.at! && t.to + 3 * HEARD >= a.at).map((t) => t.kind);
        const v = a.s.value;
        const what = `${seed}: tab ${a.tab.n}'s ${a.op}, asked at ${a.at} and settled at ${a.s.at}, ${during.length ? `as it ${[...new Set(during)].join(", ")}` : "nothing going wrong"}: ${v instanceof Error ? `${v.name}: ${v.message}` : JSON.stringify(v)}; as ${all}`;
        if (!(v instanceof Error)) assert(right(a.op, v), what);
        else if (during.length === 0) assert.fail(what);
        else if (v.name === "Uncertain") assert(a.op === "scope", what);
        else if (v.name === "StoreLocked") assert(during.includes("is frozen"), what);
        else assert(during.some((k) => k !== "is frozen"), what);
      }
      between = undefined;
      for (const hear of thawed.splice(0)) setTimeout(hear);
      const scopes = asked.filter((a) => a.op === "scope");
      const done = scopes.filter((a) => a.s.at !== undefined && !(a.s.value instanceof Error)).map((a) => a.s.value as number);
      const maybe = scopes.filter((a) => a.s.at === undefined || (a.s.value as Error).name === "Uncertain").length;
      const lastScope = await drive("the last scope", live()[0].device.scope());
      const made = lastScope - base - 1;
      assert.equal(new Set(done).size, done.length, `${seed}: scopes ${done}: one said to be done twice, as ${all}`);
      assert(done.every((d) => d > base && d < lastScope), `${seed}: scopes ${done}, between ${base} and ${lastScope}`);
      assert(made >= done.length && made <= done.length + maybe, `${seed}: ${made} made, ${done.length} said to be done and ${maybe} Uncertain or unheard, as ${all}`);
      for (const t of live()) {
        const used = await drive(`tab ${t.n} is answered after`, t.device.usage());
        assert.equal(typeof used.held, "number", `${seed}: tab ${t.n} after: ${JSON.stringify(used)}`);
      }
      for (const t of live()) await drive(`tab ${t.n} closes`, t.device.close()).catch(() => {});
      console.log(`     seed ${seed}: ${tabs.length} tabs, ${asked.length} asks, ${troubles.length} holders and others gone wrong, ${Math.round(now() / 1000)} s on its clock`);
    });
  }
}

console.log("ok");
process.exit(0);
