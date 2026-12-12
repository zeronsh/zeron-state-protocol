import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Node, spaceUrl, type Connect } from "../src/node.ts";
import { Client, columns } from "../src/client.ts";
import { MemoryVolume, Uncertain, type File } from "../src/volume.ts";
import { Store } from "../src/store.ts";
import { loadModule } from "../src/wasm.ts";
import { timerInternals } from "../src/timers.ts";
import { where } from "../src/ask.ts";
import { ticker } from "./control.ts";
import { BIN } from "./procs.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const module = await loadModule();
const TMP = mkdtempSync(join(tmpdir(), "zsp-node-"));
async function ends(p: Promise<unknown>, then: string): Promise<string> {
  let guard: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([p.then(() => then), new Promise<string>((done) => (guard = setTimeout(() => done("waiting"), 20000)))]);
  } finally {
    clearTimeout(guard);
  }
}

{
  const node = await Node.open({ volume: new MemoryVolume(), module });
  assert.equal(node.space, undefined);
  assert.equal(node.member, false);
  assert.equal(node.connect(() => {}, () => {}), undefined, "no client before there is a space");
  await node.close();
}

{
  const volume = new MemoryVolume();
  const first = await Node.open({ volume, module });
  assert.match(first.key, /^[0-9a-f]{128}$/);
  assert.equal(first.key.slice(0, 64), first.id);
  assert.throws(() => first.join("no", { key: "a".repeat(64), url: "ws://127.0.0.1:1" }));
  first.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" });
  assert.throws(() => first.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" }), "one space, once");
  await first.close();
  const again = await Node.open({ volume, module });
  assert.equal(again.key, first.key);
  assert.equal(again.space, "ab".repeat(32));
  await again.close();
}

{
  const volume = new MemoryVolume();
  const first = await Node.open({ volume, module });
  const key = first.key;
  await first.close();
  const slots = ["device.0", "device.1"];
  const was = slots.map((name) => {
    const f = volume.openNow!(name, false)!;
    const all = new Uint8Array(f.size());
    f.read(all, 0);
    f.close();
    return all;
  });
  const damage = (name: string, bytes: Uint8Array) => {
    const f = volume.openNow!(name, true)!;
    f.truncate(0);
    f.write(bytes, 0);
    f.flush();
    f.close();
  };
  const now = () =>
    slots.map((name) => {
      const f = volume.openNow!(name, false);
      const all = new Uint8Array(f?.size() ?? 0);
      f?.read(all, 0);
      f?.close();
      return all;
    });
  assert(was.filter((bytes) => bytes.length > 0).length === 1, "its key was kept once, in one slot");
  for (const damaged of [
    [new Uint8Array(40).fill(7), new Uint8Array(25).fill(9)],
    was.map((bytes) => new Uint8Array(bytes.length).fill(3)),
  ]) {
    damaged.forEach((bytes, i) => damage(slots[i], bytes));
    await assert.rejects(Node.open({ volume, module, log: () => {} }), /neither device\.0 nor device\.1 whole/);
    assert.deepEqual(now(), damaged, "what was kept of the device's key was written over");
  }
  was.forEach((bytes, i) => damage(slots[i], bytes));
  const again = await Node.open({ volume, module });
  assert.equal(again.key, key, "the device's key is not the one it was");
  await again.close();
}

for (const length of [31, 33]) {
  const volume = new MemoryVolume();
  const store = await Store.open(volume, 1 << 20);
  store.keep("device", new Uint8Array(length).fill(5));
  await store.close();
  await assert.rejects(Node.open({ volume, module, log: () => {} }), new RegExp(`${length} bytes, not 32`));
  const store2 = await Store.open(volume, 1 << 20);
  assert.deepEqual(store2.kept("device").latest, new Uint8Array(length).fill(5), "a device's key of the wrong length was replaced");
  await store2.close();
}

{
  const volume = new MemoryVolume();
  const node = await Node.open({ volume, module, log: () => {} });
  const forged = new Uint8Array(200);
  forged.set(new TextEncoder().encode("zsp-r1"));
  crypto.getRandomValues(forged.subarray(6));
  assert(!node.adopt(forged));
  assert.equal(node.space, undefined, "a forged roster made it of a space");
  const owner = join(TMP, "forged-owner");
  const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  execFileSync(BIN, ["admit", owner, node.key, "1"]);
  await node.close();
  const again = await Node.open({ volume, module, log: () => {} });
  assert.equal(again.space, undefined, "and is so after a restart");
  assert(again.adopt(readFileSync(join(owner, space, "roster"))));
  assert.equal(again.space, space);
  await again.close();
}

{
  const owner = join(TMP, "owner");
  const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  const node = await Node.open({ volume: new MemoryVolume(), module });
  execFileSync(BIN, ["admit", owner, node.key, "1"]);
  assert(node.adopt(readFileSync(join(owner, space, "roster"))));
  assert.equal(node.space, space);
  assert(node.member);
  assert(!node.adopt(new Uint8Array(100)), "nonsense is not a roster");
  await node.close();
}

{
  let failing = false;
  class Uncut extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f || !name.endsWith(".log")) return f;
      const truncate = f.truncate.bind(f);
      f.truncate = (size) => {
        if (failing) throw new Error("the disk cannot be written");
        truncate(size);
      };
      return f;
    }
  }
  const volume = new Uncut();
  volume.openNow = undefined;
  const first = await Node.open({ volume, module, log: () => {} });
  first.create();
  const client = new Client({ connect: first.connect });
  while (!client.may(1, "write")) await new Promise((done) => setTimeout(done, 1));
  await client.write(1, (change) => change.insert({}, "x", 1, {}));
  await client.close();
  await first.close();
  let last: File | undefined;
  for (const name of (await volume.list()).filter((name) => name.endsWith(".log")).sort()) {
    const f = (await volume.open(name, false))!;
    if (f.size() > 0) last?.close(), (last = f);
    else f.close();
  }
  last!.write(new Uint8Array(64).fill(7), last!.size());
  last!.close();
  failing = true;
  const node = await Node.open({ volume, module, log: () => {} });
  let failure: Error | undefined;
  node.onFailure = (e) => (failure = e);
  let durable = false;
  const again = new Client({ connect: node.connect });
  for (let i = 0; i < 100 && !failure && !again.may(1, "write"); i++) await new Promise((done) => setTimeout(done, 5));
  if (again.may(1, "write")) void again.write(1, (change) => change.insert({}, "x", 2, {})).then(() => (durable = true));
  for (let i = 0; i < 100 && !failure; i++) await new Promise((done) => setTimeout(done, 5));
  assert(failure && /storage failed/.test(failure.message), `it went on: ${failure}`);
  assert(!durable, "and said something was durable after");
  void again.close();
  await node.close();
}

{
  let failing = false;
  class Unreadable extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f || !name.endsWith(".log")) return f;
      const read = f.read.bind(f);
      f.read = (into, at) => {
        if (failing) throw new Error("NotReadableError: the file could not be read");
        return read(into, at);
      };
      return f;
    }
  }
  const running = new MemoryVolume();
  const first = await Node.open({ volume: running, module, log: () => {} });
  first.create();
  const client = new Client({ connect: first.connect });
  while (!client.may(1, "write")) await new Promise((done) => setTimeout(done, 1));
  await client.write(1, (change) => change.insert({}, "x", 1, {}));
  const volume = new Unreadable();
  volume.openNow = undefined;
  for (const name of await running.list()) {
    const from = (await running.open(name, false))!;
    const bytes = new Uint8Array(from.size());
    from.read(bytes, 0);
    from.close();
    const to = (await volume.open(name, true))!;
    to.write(bytes, 0);
    to.close();
  }
  await client.close();
  await first.close();
  const sizes = async () => {
    const all: Record<string, number> = {};
    for (const name of (await volume.list()).filter((name) => name.endsWith(".log")).sort()) {
      const f = (await volume.open(name, false))!;
      if (f.size() > 0) all[name] = f.size();
      f.close();
    }
    return all;
  };
  const before = await sizes();
  assert(Object.values(before).some((n) => n > 0), "nothing was written to the log");
  failing = true;
  let failure: unknown;
  try {
    const node = await Node.open({ volume, module, log: () => {} });
    node.onFailure = (e) => (failure = e);
    for (let i = 0; i < 100 && !failure; i++) await new Promise((done) => setTimeout(done, 5));
    await node.close();
  } catch (e) {
    failure = e;
  }
  assert(failure, "the node started though its log could not be read");
  failing = false;
  assert.deepEqual(await sizes(), before, "the log was cut where it could not be read");
  const again = await Node.open({ volume, module, log: () => {} });
  await again.close();
  assert.deepEqual(await sizes(), before, "and is whole when it can be");
}

{
  let failing = false;
  class Unreadable extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f || name !== "tree") return f;
      const read = f.read.bind(f);
      f.read = (into, at) => {
        if (failing) throw new Error("NotReadableError: the file could not be read");
        return read(into, at);
      };
      return f;
    }
  }
  const volume = new Unreadable();
  volume.openNow = undefined;
  const first = await Node.open({ volume, module, log: () => {} });
  first.create();
  await first.close();
  const tree = async () => {
    const f = (await volume.open("tree", false))!;
    const bytes = new Uint8Array(f.size());
    const was = failing;
    failing = false;
    f.read(bytes, 0);
    failing = was;
    f.close();
    return bytes;
  };
  const before = await tree();
  assert(before.length > 0, "nothing was written down");
  failing = true;
  let failure: unknown;
  try {
    const node = await Node.open({ volume, module, log: () => {} });
    node.onFailure = (e) => (failure = e);
    for (let i = 0; i < 100 && !failure; i++) await new Promise((done) => setTimeout(done, 5));
    await node.close();
  } catch (e) {
    failure = e;
  }
  assert(failure, "the node started though its pages could not be read");
  failing = false;
  assert.deepEqual(await tree(), before, "its pages were written over while they could not be read");
}

{
  class Unremovable extends MemoryVolume {
    failing = false;
    override async remove(name: string): Promise<void> {
      if (this.failing) throw new Error("the disk cannot be written");
      return super.remove(name);
    }
  }
  const volume = new Unremovable();
  const node = await Node.open({ volume, module, log: () => {} });
  node.create();
  const client = new Client({ connect: node.connect });
  while (!client.may(1, "write")) await new Promise((done) => setTimeout(done, 1));
  await client.write(1, (change) => change.insert({}, "x", 1, {}));
  await node.settled();
  let failure: Error | undefined;
  node.onFailure = (e) => (failure = e);
  volume.failing = true;
  const ahead = Math.max(...(await volume.list()).filter((name) => name.endsWith(".log")).map((name) => parseInt(name, 16)));
  node.store.logDrop(ahead);
  for (let i = 0; i < 2 && !failure; i++) await new Promise((done) => setImmediate(done));
  assert(failure && /storage failed/.test(failure.message), `it went on: ${failure}`);
  void client.close();
  await node.close();
}

for (const when of ["in the background", "as it is asked"] as const) {
  const calls: string[] = [];
  let counting = false;
  const Instance = WebAssembly.Instance;
  (WebAssembly as { Instance: unknown }).Instance = function (m: WebAssembly.Module, imports: WebAssembly.Imports) {
    const real = new Instance(m, imports).exports as Record<string, unknown>;
    const exports: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(real)) {
      exports[k] = typeof v !== "function" ? v : (...args: unknown[]) => (counting && calls.push(k), (v as (...a: unknown[]) => unknown)(...args));
    }
    return { exports };
  };
  const sockets: Fake[] = [];
  class Fake {
    binaryType = "arraybuffer";
    readyState = 0;
    bufferedAmount = 0;
    onopen: (() => void) | null = null;
    onmessage: ((e: { data: unknown }) => void) | null = null;
    onclose: (() => void) | null = null;
    onerror: (() => void) | null = null;
    constructor() {
      sockets.push(this);
    }
    send() {}
    close() {
      this.readyState = 3;
    }
  }
  let heard: ((ip: Uint8Array, port: number, data: Uint8Array) => void) | undefined;
  const datagrams = { port: 1, listen: (f: typeof heard) => (heard = f), send() {}, interfaces: () => [], close() {} };
  class Failing extends MemoryVolume {
    failing = false;
    override async remove(name: string): Promise<void> {
      if (this.failing) throw new Error("the disk cannot be written");
      return super.remove(name);
    }
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f) return f;
      const write = f.write.bind(f);
      f.write = (bytes, at) => {
        if (this.failing) throw new Error("the disk cannot be written");
        return write(bytes, at);
      };
      return f;
    }
  }
  const volume = new Failing();
  volume.openNow = undefined;
  let node: Node;
  try {
    node = await Node.open({ volume, module, datagrams, log: () => {}, WebSocket: Fake as unknown as typeof WebSocket });
  } finally {
    (WebAssembly as { Instance: unknown }).Instance = Instance;
  }
  node.create();
  node.relay("cd".repeat(32), "ws://127.0.0.1:1");
  const wire = node.connect(() => {}, () => {})!;
  await node.settled();
  assert(sockets.length > 0 && heard, "no relay dialled, or no datagrams listened for");
  const ws = sockets[sockets.length - 1];
  const { onopen, onmessage, onclose } = ws;
  ws.readyState = 1;
  onopen!();
  await node.settled();
  let failure: Error | undefined;
  node.onFailure = (e) => (failure = e);
  volume.failing = true;
  const ahead = Math.max(...(await volume.list()).filter((name) => name.endsWith(".log")).map((name) => parseInt(name, 16)));
  counting = true;
  if (when === "in the background") {
    node.store.logDrop(ahead);
    for (let i = 0; i < 2 && !failure; i++) await new Promise((done) => setImmediate(done));
    assert(failure, "the node went on");
  } else {
    assert.throws(() => node.store.keep("roster", new Uint8Array(8)), /cannot be written/);
    wire.send(Uint8Array.of(1, 2, 3));
    assert.equal(node.connect(() => {}, () => {}), undefined, "a pipe was given");
    assert.deepEqual(calls, [], "what a client said after reached the core");
  }
  const key = node.key;
  for (const [what, ask] of [
    ["setCredential", () => node.setCredential("new")],
    ["member", () => node.member],
    ["join", () => node.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" })],
    ["adopt", () => node.adopt(new Uint8Array(64))],
    ["create", () => node.create()],
    ["scope", () => node.scope()],
    ["admit", () => node.admit(key, 1)],
    ["revoke", () => node.revoke(key, 1)],
    ["subject", () => node.subject(key, "someone")],
    ["admin", () => node.admin(key)],
    ["owner", () => node.owner(key)],
    ["relay", () => node.relay("ef".repeat(32), "ws://127.0.0.1:2")],
    ["members", () => node.members()],
  ] as const) {
    assert.throws(ask, (e) => e === failure && /storage failed/.test((e as Error).message), `${when}: ${what} did not refuse with what the node failed of`);
  }
  assert(failure, `${when}: the node was not told`);
  assert.equal(node.connect(() => {}, () => {}), undefined, `${when}: a pipe was given`);
  assert.equal(node.attach(() => {}, () => {}), undefined, `${when}: a far pipe was given`);
  assert(ws.onopen === null && ws.onmessage === null && ws.onclose === null && ws.onerror === null, `${when}: the socket's handlers were kept`);
  onmessage!({ data: new Uint8Array([1, 2, 3]).buffer });
  onmessage!({ data: "pong" });
  onopen!();
  onclose!();
  wire.send(Uint8Array.of(1, 2, 3));
  wire.close();
  heard!(new Uint8Array(16), 1, Uint8Array.of(1));
  await new Promise((done) => setTimeout(done, 20));
  assert.deepEqual(calls, [], `${when}: the core was called after`);
  await node.close();
}

{
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  const other = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  node.create();
  node.admit(other.key, 1);
  const grants = () => JSON.stringify([...node.members().find((m) => m.id === other.id)!.grants]);
  const before = grants();
  for (const scope of [2 ** 32, 2 ** 32 + 1, 1.5, -1, NaN, Infinity]) {
    assert.throws(() => node.revoke(other.key, scope), RangeError, `revoke from ${scope}`);
    assert.throws(() => node.admit(other.key, scope), RangeError, `admit to ${scope}`);
  }
  assert.throws(() => node.admit(other.key, 0), RangeError, "admit to every scope");
  assert.throws(() => node.admit(other.key, 99), /no such member, or no sense/, "admit to a scope the space has not");
  assert.throws(() => node.revoke(other.key, 99), /no such member, or no sense/, "revoke from a scope the space has not");
  assert.equal(grants(), before, "what it may do was changed by a scope that is none");
  node.revoke(other.key, 1);
  assert.notEqual(grants(), before, "and a scope it has is revoked from as ever");
  await other.close();
  await node.close();
}

{
  const partial = await Node.open({ volume: new MemoryVolume(), module, full: false, log: () => {} });
  const full = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  const other = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  for (const node of [partial, full]) {
    node.create();
    const signed = node.scope(true);
    node.admit(other.key, 1);
    node.admit(other.key, signed);
    const grants = () => JSON.stringify([...node.members().find((m) => m.id === other.id)!.grants]);
    const before = grants();
    if (node === partial) {
      assert.throws(() => node.revoke(other.key, signed), /only by a full replica/, "a partial node ended a writer in a signed scope");
      assert.throws(() => node.admit(other.key, signed, {}), /only by a full replica/, "a partial node took a writer's Write in a signed scope");
      assert.equal(grants(), before, "a partial node changed a writer's grants");
      node.revoke(other.key, 1);
      assert.notEqual(grants(), before, "and in a scope that is not signed it revokes as ever");
    } else {
      node.revoke(other.key, signed);
      assert.notEqual(grants(), before, "a full node ended a writer in a signed scope");
    }
  }
  for (const node of [partial, full, other]) await node.close();
}

{
  const node = await Node.open({ volume: new MemoryVolume(), module });
  const other = await Node.open({ volume: new MemoryVolume(), module });
  node.create();
  const signed = node.scope(true);
  for (const scope of [1, signed]) node.admit(other.key, scope, { write: true, vouch: true });
  for (const make of [() => node.admin(other.key), () => node.owner(other.key)]) {
    make();
    const grants = node.members().find((m) => m.key === other.key)!.grants;
    for (const scope of [1, signed]) assert.deepEqual(grants.get(scope), { read: true, write: true, call: true, vouch: true }, `in scope ${scope}`);
  }
  await other.close();
  await node.close();
}

{
  let failing = false;
  const order: string[] = [];
  class Failing extends MemoryVolume {
    close() {
      order.push("files let go of");
    }
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f || !/^(keys|roster)\./.test(name)) return f;
      const write = f.write.bind(f);
      f.write = (b, at) => {
        if (failing) throw new Error("the disk is full");
        return write(b, at);
      };
      return f;
    }
  }
  const volume = new Failing();
  volume.openNow = undefined;
  const node = await Node.open({ volume, module, log: () => {} });
  let failure: Error | undefined;
  node.onFailure = (e) => ((failure = e), order.push("told"));
  node.create();
  const client = new Client({ connect: node.connect });
  while (!client.may(1, "write")) await new Promise((done) => setTimeout(done, 1));
  failing = true;
  assert.throws(() => node.scope(true), /storage has failed/);
  let durable = false;
  void client.write(1, (change) => change.insert({}, "x", 1, {})).then(() => (durable = true));
  await new Promise((done) => setTimeout(done, 300));
  assert(failure, "it says that it has stopped");
  assert.deepEqual(order, ["files let go of", "told"], "it said so before its files were let go of, which whoever is told may want");
  assert(!durable, "and says nothing more is durable");
  assert.throws(() => node.member, /storage/, "and answers nothing it would make up");
  assert.throws(() => node.members());
  client.close();
}

for (const which of ["roster", "keys"]) {
  let failing = false;
  class Failing extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f || !name.startsWith(which + ".")) return f;
      const write = f.write.bind(f);
      f.write = (b, at) => {
        if (failing) throw new Error("the disk is full");
        return write(b, at);
      };
      return f;
    }
  }
  const volume = new Failing();
  volume.openNow = undefined;
  const node = await Node.open({ volume, module, log: () => {} });
  node.create();
  failing = true;
  if (which === "roster") {
    assert.throws(() => node.scope(), /storage has failed/);
  } else {
    assert.equal(node.scope(), 2, "a change whose roster was kept, its keys not, was not said to be done");
    assert.throws(() => node.scope(), /storage/, "a node whose storage failed went on");
  }
  failing = false;
  const again = await Node.open({ volume, module, log: () => {} });
  assert.equal(again.scope(), which === "roster" ? 2 : 3, which === "roster" ? "the scope said not to have been made was made" : "the scope said made was not found made");
  await again.close();
}

{
  let failing = false;
  class Failing extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f || name !== "roster.0") return f;
      const flush = f.flush.bind(f);
      f.flush = () => {
        if (failing) throw new Error("the disk is full");
        flush();
      };
      return f;
    }
  }
  const volume = new Failing();
  volume.openNow = undefined;
  const node = await Node.open({ volume, module, log: () => {} });
  node.create();
  failing = true;
  assert.throws(() => node.scope(), (e) => e instanceof Uncertain, "a change storage failed as it made, which may be found done, said plainly to have failed");
  failing = false;
  const again = await Node.open({ volume, module, log: () => {} });
  const next = again.scope();
  console.log(`     a change storage failed as it made: said to be Uncertain, and found ${next === 3 ? "done" : "not done"} at the next start`);
  await again.close();
}

{
  let failingOpen = false;
  let failingFlush = false;
  let refused = 0;
  class Failing extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (failingOpen && /\.log$/.test(name)) {
        refused++;
        f?.close();
        throw new Error("the disk is full");
      }
      if (!f || name !== "roster.0") return f;
      const flush = f.flush.bind(f);
      f.flush = () => {
        if (failingFlush) throw new Error("the disk is full");
        flush();
      };
      return f;
    }
  }
  const volume = new Failing({ slow: true });
  const settling = setInterval(() => volume.settle(), 1);
  const node = await Node.open({ volume, module, log: () => {} });
  node.create();
  while (volume.waiting === 0) await new Promise((done) => setTimeout(done, 1));
  clearInterval(settling);
  failingOpen = true;
  volume.settle();
  for (let i = 0; i < 10; i++) await Promise.resolve();
  assert(refused > 0, "no segment failed to open");
  failingFlush = true;
  const told = (() => {
    try {
      return node.scope();
    } catch (e) {
      return e as Error;
    }
  })();
  failingOpen = failingFlush = false;
  const letting = setInterval(() => volume.settle(), 1);
  await node.close().catch(() => {});
  const again = await Node.open({ volume, module, log: () => {} });
  const next = again.scope();
  await again.close();
  clearInterval(letting);
  assert(told instanceof Error, `a change storage failed as it made was said to be done: ${told}`);
  assert(told instanceof Uncertain || next === 2, `said plainly to have failed (${told.message}), and found done at the next start: the next scope is ${next}`);
}

function flushFailing(names: RegExp) {
  const failing = { on: false };
  class Failing extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f || !names.test(name)) return f;
      const flush = f.flush.bind(f);
      f.flush = () => {
        if (failing.on) throw new Error("the disk is full");
        flush();
      };
      return f;
    }
  }
  const volume = new Failing();
  volume.openNow = undefined;
  return { volume, failing };
}
const uncertain = (e: unknown) => e instanceof Uncertain;

{
  for (const how of ["create", "join", "adopt"] as const) {
    const { volume, failing } = flushFailing(how === "join" ? /^space\./ : /^(space|roster)\./);
    const node = await Node.open({ volume, module, log: () => {} });
    failing.on = true;
    if (how === "create") assert.throws(() => node.create(), uncertain, `${how}: said plainly to have failed`);
    else if (how === "join") assert.throws(() => node.join("ab".repeat(32), { key: "cd".repeat(32), url: "wss://relay.example" }), uncertain, `${how}: said plainly to have failed`);
    else {
      const owner = join(TMP, "adopt-unkept");
      const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
      execFileSync(BIN, ["admit", owner, node.key, "1"]);
      assert.throws(() => node.adopt(readFileSync(join(owner, space, "roster"))), uncertain, `${how}: said plainly not to have been taken, or to have failed`);
    }
    await node.close().catch(() => {});
  }
  const a = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  a.create();
  const { volume, failing } = flushFailing(/^roster\./);
  const b = await Node.open({ volume, module, log: () => {} });
  a.admit(b.key, 1);
  assert(b.adopt(a.store.kept("roster").latest!));
  const c = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  a.admit(c.key, 1);
  failing.on = true;
  assert.throws(() => b.adopt(a.store.kept("roster").latest!), uncertain, "a roster adopted as its flush failed said plainly not to have been taken");
  for (const n of [a, b, c]) await n.close().catch(() => {});
}

{
  const { volume, failing } = flushFailing(/^roster\./);
  const node = await Node.open({ volume, module, log: () => {} });
  node.create();
  failing.on = true;
  assert.throws(() => node.scope(), uncertain);
  assert.throws(() => node.scope(), (e) => e instanceof Error && !(e instanceof Uncertain), "refused, storage having failed before, and said to be Uncertain");
  await node.close().catch(() => {});
}

{
  let failing = false;
  class Failing extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f || name !== "tree") return f;
      const write = f.write.bind(f);
      f.write = (b, at) => (failing ? (() => { throw new Error("the disk is full"); })() : write(b, at));
      return f;
    }
  }
  const volume = new Failing();
  volume.openNow = undefined;
  const node = await Node.open({ volume, module, log: () => {} });
  node.create();
  failing = true;
  let said: number | string;
  try {
    said = node.scope();
  } catch (e) {
    said = "error: " + (e as Error).message;
  }
  failing = false;
  const again = await Node.open({ volume, module, log: () => {} });
  const next = again.scope();
  assert(said === 2 ? next === 3 : next === 2, `said ${said}, and the next start made scope ${next}`);
  await again.close();
}

{
  let failing = false;
  class Failing extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f || !/^roster\./.test(name)) return f;
      const write = f.write.bind(f);
      f.write = (b, at) => (failing ? (() => { throw new Error("the disk is full"); })() : write(b, at));
      return f;
    }
  }
  const volume = new Failing();
  volume.openNow = undefined;
  const node = await Node.open({ volume, module, log: () => {} });
  failing = true;
  assert.throws(() => node.create(), /storage failed/);
  assert.equal(node.space, undefined, "it says it is of a space it never kept, though only until it stops");
  const settled = await ends(node.settled(), "settled");
  assert.equal(settled, "settled", "a node that has stopped is never settled");
  failing = false;
  const again = await Node.open({ volume, module, log: () => {} });
  assert.equal(again.space, undefined, "the device is of a space whose roster it never kept");
  assert.match(again.create(), /^[0-9a-f]{64}$/);
  assert(again.member);
  await again.close();
  const owner = join(TMP, "unkept-owner");
  const sid = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  const fresh = new Failing();
  fresh.openNow = undefined;
  const adopting = await Node.open({ volume: fresh, module, log: () => {} });
  execFileSync(BIN, ["admit", owner, adopting.key, "1"]);
  failing = true;
  assert.throws(() => adopting.adopt(readFileSync(join(owner, sid, "roster"))), uncertain);
  assert.equal(adopting.space, undefined, "it says it is of a space whose roster it never kept");
  failing = false;
  const later = await Node.open({ volume: fresh, module, log: () => {} });
  assert.equal(later.space, undefined);
  assert(later.adopt(readFileSync(join(owner, sid, "roster"))));
  assert.equal(later.space, sid);
  await later.close();
}

{
  let failing = false;
  class Failing extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f || !/^(keys|roster)\./.test(name)) return f;
      const write = f.write.bind(f);
      f.write = (b, at) => {
        if (failing) throw new Error("the disk is full");
        return write(b, at);
      };
      return f;
    }
  }
  const volume = new Failing({ slow: true });
  const settling = setInterval(() => volume.settle(), 1);
  const node = await Node.open({ volume, module, log: () => {} });
  let failure: Error | undefined;
  node.onFailure = (e) => (failure = e);
  node.create();
  while (volume.waiting === 0) await new Promise((done) => setTimeout(done, 1));
  clearInterval(settling);
  failing = true;
  assert.throws(() => node.scope(true), /storage has failed/);
  await new Promise((done) => setTimeout(done, 100));
  assert(failure, "it waited for files being opened to say it had stopped");
  let closed = false;
  void node.close().then(() => (closed = true));
  await new Promise((done) => setTimeout(done, 20));
  assert(!closed, "said to be closed with files still being opened");
  while (volume.waiting > 0) volume.settle(), await new Promise((done) => setTimeout(done, 1));
  await new Promise((done) => setTimeout(done, 0));
  assert(closed, "not closed once nothing was being opened");
}

{
  const volume = new MemoryVolume({ slow: true });
  const settling = setInterval(() => volume.settle(), 1);
  const node = await Node.open({ volume, module, log: () => {} });
  clearInterval(settling);
  node.create();
  const first = node.close();
  let second = false;
  void node.close().then(() => (second = true));
  await new Promise((done) => setTimeout(done, 50));
  assert(!second, "the second close was done before the first");
  const letting = setInterval(() => volume.settle(), 1);
  await first;
  clearInterval(letting);
  await new Promise((done) => setTimeout(done, 0));
  assert(second);
}

{
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  node.create();
  const writer = new Client({ connect: node.connect }), reader = new Client({ connect: node.connect });
  while (!writer.may(1, "write") || !reader.may(1, "read")) await new Promise((done) => setTimeout(done, 1));
  assert.deepEqual(timerInternals(), { worker: false, broken: false, users: 0, pending: 0 });
  const Note = { body: columns.text(17), more: columns.string(18) };
  let id = "";
  await writer.write(1, (change) => {
    for (let i = 0; i < 40; i++) change.insert(Note, "late", i, { more: "x".repeat(512) });
  });
  await writer.write(1, (change) => (id = change.insert(Note, "late", 100, {})));
  const editor = writer.text(id, Note.body);
  editor.append("typed before it looked");
  await new Promise((done) => setTimeout(done, 200));
  let shown: string | undefined;
  const control = ticker();
  const looked = performance.now();
  const w = reader.window({ scope: 1, list: "late", table: Note, size: 100 }, (state) => (shown = state.rows.find((r) => r.id === id)?.body));
  while (shown !== "typed before it looked" && performance.now() - looked < 10000) await new Promise((done) => setTimeout(done, 1));
  const took = performance.now() - looked;
  const late = control.stop();
  assert(took - late < 500, `shown ${took.toFixed(0)} ms after looking, a timer beside it ${late.toFixed(0)} ms late at worst: once sealed, not live`);
  editor.close();
  w.stop();
  writer.close();
  reader.close();
  await node.close();
}

{
  let dials = 0;
  class Refused {
    constructor() {
      dials++;
      throw new DOMException("refused", "SecurityError");
    }
  }
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {}, WebSocket: Refused as unknown as typeof WebSocket });
  node.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" });
  for (const t = performance.now(); dials < 3 && performance.now() - t < 20000; ) await new Promise((done) => setTimeout(done, 10));
  assert(dials >= 3, `dialled ${dials} times in 20 s, its WebSocket refusing it`);
  await node.close();
}

{
  let dials = 0;
  class Chatty extends EventTarget {
    binaryType = "arraybuffer";
    readyState = 0;
    bufferedAmount = 0;
    onopen: (() => void) | null = null;
    onmessage: ((e: { data: unknown }) => void) | null = null;
    onclose: (() => void) | null = null;
    onerror: (() => void) | null = null;
    constructor() {
      super();
      dials++;
      setTimeout(() => {
        this.readyState = 1;
        this.onopen?.();
        this.onmessage?.({ data: "hello" });
      }, 1);
    }
    send() {}
    close() {
      this.readyState = 3;
    }
  }
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {}, WebSocket: Chatty as unknown as typeof WebSocket, keepalive: { idle: 600000, wait: 600000, handshake: 600000 } });
  node.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" });
  for (const t = performance.now(); dials < 2 && performance.now() - t < 20000; ) await new Promise((done) => setTimeout(done, 10));
  assert(dials >= 2, `a relay that chatted in text was gone on with: dialled ${dials} times in 20 s`);
  await node.close();
}

{
  const owner = join(TMP, "keep-owner");
  const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  const node = await Node.open({ volume: new MemoryVolume(), module, full: false, log: () => {} });
  execFileSync(BIN, ["admit", owner, node.key, "1"]);
  const longest: number[] = [];
  const set = globalThis.setTimeout;
  globalThis.setTimeout = ((f: () => void, ms?: number) => (longest.push(ms ?? 0), set(f, ms))) as typeof setTimeout;
  try {
    assert(node.adopt(readFileSync(join(owner, space, "roster"))));
    const c = new Client({ connect: node.connect });
    while (!c.may(1, "write")) await new Promise((done) => set(done, 10));
    await c.write(1, (change) => change.insert({}, "x", 1, {}));
    c.close();
    await new Promise((done) => set(done, 300));
  } finally {
    globalThis.setTimeout = set;
  }
  assert(longest.length > 0 && longest.every((ms) => ms <= 2 ** 31 - 1), `timers set for ${Math.max(...longest)} ms`);
  assert(longest.length < 50, `${longest.length} timers set while there was nothing to do`);
  await node.close();
}

{
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  node.create();
  const writer = new Client({ connect: node.connect });
  while (!writer.may(1, "write")) await new Promise((done) => setTimeout(done, 1));
  await writer.write(1, (change) => {
    for (let i = 0; i < 400; i++) change.insert({ more: columns.string(18) }, "big", i, { more: "x".repeat(2048) });
  });
  const set = globalThis.setTimeout;
  let held = 0;
  globalThis.setTimeout = ((f: () => void, ms?: number) => (ms ? set(f, ms) : (held++, set(f, 60000)))) as typeof setTimeout;
  let answered = -1;
  const reader = new Client({ connect: node.connect, after: (ms, f) => ((t) => () => clearTimeout(t))(set(f, ms)) });
  let late: Client | undefined;
  const control = ticker();
  const asked = performance.now();
  const w = reader.window({ scope: 1, list: "big", table: { more: columns.string(18) }, size: 400 }, (state) => {
    if (state.rows.length > 0 && !late) {
      late = new Client({ connect: node.connect, after: (ms, f) => ((t) => () => clearTimeout(t))(set(f, ms)) });
      late.on("status", (ready) => ready && answered < 0 && (answered = performance.now() - asked));
    }
  });
  try {
    for (const t = performance.now(); answered < 0 && performance.now() - t < 10000; ) await new Promise((done) => set(done, 5));
  } finally {
    globalThis.setTimeout = set;
  }
  const lateness = control.stop();
  assert(late, "the reader was sent nothing");
  assert(answered >= 0, "a client that came while another waited for room was not answered at all");
  assert(answered - lateness < 1000, `a client that came while another waited for room was answered after ${answered.toFixed(0)} ms, a timer beside it ${lateness.toFixed(0)} ms late at worst`);
  assert.equal(held, 0, "a turn was waited for by a timer");
  w.stop();
  reader.close();
  late.close();
  writer.close();
  await node.close();
}

{
  const dialled: number[] = [];
  let closed = 0;
  class Silent extends EventTarget {
    binaryType = "arraybuffer";
    readyState = 0;
    bufferedAmount = 0;
    onopen: (() => void) | null = null;
    onmessage: ((e: { data: unknown }) => void) | null = null;
    onclose: (() => void) | null = null;
    onerror: (() => void) | null = null;
    constructor() {
      super();
      dialled.push(performance.now());
      setTimeout(() => ((this.readyState = 1), this.onopen?.()), 1);
    }
    send() {}
    close() {
      this.readyState = 3;
      closed++;
    }
  }
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {}, credential: "old", WebSocket: Silent as unknown as typeof WebSocket });
  node.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" });
  await new Promise((done) => setTimeout(done, 100));
  assert.equal(dialled.length, 1);
  node.setCredential("new");
  await new Promise((done) => setTimeout(done, 100));
  assert.equal(dialled.length, 1, "dialled again for the new credential, though what was dialled presents it");
  assert.equal(closed, 0, "what was dialled cut short for the new credential");
  await node.close();
  assert.throws(() => node.setCredential("later"), /closed/);
}

for (const keep of [{ days: -1 }, { bytes: -5 }, { days: NaN }, { bytes: Infinity }, { days: 1e15 }, { bytes: 2 ** 60 }]) {
  await assert.rejects(Node.open({ volume: new MemoryVolume(), module, full: false, keep, log: () => {} }), RangeError);
}

{
  let terminated = false, closes = 0, release!: () => void;
  const finished = new Promise<void>((done) => (release = done));
  let closed = false;
  class FakeWorker {
    onmessage: ((e: { data: unknown }) => void) | null = null;
    onerror: unknown = null;
    postMessage(msg: { ask?: number; op?: string }) {
      if (terminated || msg.ask === undefined) return;
      const answer = (value?: unknown) => queueMicrotask(() => terminated || this.onmessage?.({ data: { answer: msg.ask, value } }));
      if (msg.op === "identity") answer({ id: "a", key: "b" });
      else if (msg.op === "close") {
        closes++;
        void finished.then(() => ((closed = true), answer()));
      }
    }
    terminate() {
      assert(closed, "the worker went before its node was stopped");
      terminated = true;
    }
  }
  const was = (globalThis as { Worker?: unknown }).Worker;
  (globalThis as { Worker?: unknown }).Worker = FakeWorker;
  try {
    const { open } = await import("../src/browser.ts");
    const device = await open();
    const both = Promise.all([device.close(), device.close()]);
    release();
    const over = await ends(both, "closed");
    assert.equal(over, "closed");
    assert.equal(await ends(device.close(), "closed"), "closed");
    assert.equal(closes, 1);
  } finally {
    (globalThis as { Worker?: unknown }).Worker = was;
  }
}

{
  let opened = 0, closed = 0, udpClosed = false;
  class Full extends MemoryVolume {
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f) return f;
      opened++;
      const close = f.close.bind(f);
      f.close = () => (closed++, close());
      if (name.startsWith("device.")) f.write = () => { throw new Error("the disk is full"); };
      return f;
    }
  }
  const datagrams = { port: 1, listen() {}, send() {}, interfaces: () => [], close: () => (udpClosed = true) };
  await assert.rejects(Node.open({ volume: new Full(), module, datagrams, log: () => {} }), /full/);
  assert(opened > 0);
  assert.equal(closed, opened, "files it opened were left open");
  assert(udpClosed, "the UDP it was given was left open");
  udpClosed = false;
  let volumeClosed = false;
  const refused: MemoryVolume & { close?: () => void } = new MemoryVolume();
  refused.close = () => void (volumeClosed = true);
  await assert.rejects(Node.open({ volume: refused, module, datagrams, keep: { days: -1 } }), RangeError);
  assert(udpClosed, "the UDP it was given was left open, though it refused what it was told to keep");
  assert(volumeClosed, "the volume it was given was left open, though it refused what it was told to keep");
}

{
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  node.create();
  let throwing = false;
  const thrown: unknown[] = [];
  const catching = (e: unknown) => thrown.push(e);
  process.on("uncaughtException", catching);
  const Note = { title: columns.string(16), more: columns.bytes(18) };
  const fail = (): never => {
    throw new Error("the application's own");
  };
  const first = new Client({ connect: (receive, closed) => node.connect((data) => (receive(data), throwing && data.length > 32 << 10 && ((throwing = false), fail())), closed) });
  const second = new Client({ connect: node.connect });
  const writer = new Client({ connect: node.connect });
  const seen = [0, 0];
  const windows = [first, second].map((c, k) => c.window({ scope: 1, list: "n", table: Note }, (st) => (seen[k] = st.rows.length)));
  while (!writer.may(1, "write") || !first.ready || !second.ready) await new Promise((done) => setTimeout(done, 1));
  await new Promise((done) => setTimeout(done, 50));
  let lost = 0;
  for (const c of [first, second]) c.on("status", (ready) => !ready && lost++);
  throwing = true;
  let written = false;
  void writer.write(1, (change) => change.insert(Note, "n", 1, { title: "one", more: new Uint8Array(200 << 10).fill(1) })).then(() => (written = true));
  for (let i = 0; i < 400 && !(written && seen.join() === "1,1"); i++) await new Promise((done) => setTimeout(done, 5));
  process.off("uncaughtException", catching);
  assert(written, "the writer was never told its write was durable, another client having thrown");
  assert.deepEqual(seen, [1, 1], "a client was never told the rest, one having thrown");
  assert.equal(lost, 0, "what was for a client was dropped, one having thrown, and its pipe broke on what it was told after");
  assert.equal(thrown.length, 1, "what it threw was not thrown");
  windows.forEach((w) => w.stop());
  first.close(), second.close(), writer.close();
  await node.close();
}

{
  const loopback = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const peers = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  const datagrams = (port: number, out?: Uint8Array[]) => ({
    port,
    listen: (f: (ip: Uint8Array, port: number, data: Uint8Array) => void) => void peers.set(port, f),
    send: (_ip: Uint8Array, to: number, data: Uint8Array) => {
      out?.push(data);
      const f = peers.get(to);
      if (f) queueMicrotask(() => f(loopback, port, data));
      else if (to === 9083) for (const [p, g] of peers) if (p !== port) queueMicrotask(() => g(loopback, port, data));
    },
    interfaces: () => [{ ip: loopback, broadcast: Uint8Array.of(127, 0, 0, 1) }],
    close: () => void peers.delete(port),
  });
  const fromB: Uint8Array[] = [];
  const a = await Node.open({ module, volume: new MemoryVolume(), datagrams: datagrams(40011), log: () => {} });
  const b = await Node.open({ module, volume: new MemoryVolume(), datagrams: datagrams(40012, fromB), log: () => {} });
  a.create();
  a.admit(b.key, 1);
  assert(b.adopt(a.store.kept("roster").latest!));
  const ca = new Client({ connect: a.connect }), cb = new Client({ connect: b.connect });
  const T = { v: columns.string(16) };
  let got = 0;
  const w = cb.window({ scope: 1, list: "udp", table: T, size: 10 }, (st) => (got = st.rows.length));
  while (!ca.may(1, "write") || !cb.ready) await new Promise((done) => setTimeout(done, 1));
  await new Promise((done) => setTimeout(done, 300));
  await ca.write(1, (change) => change.insert(T, "udp", 1, { v: "x".repeat(3000) }));
  for (let i = 0; i < 200 && got === 0; i++) await new Promise((done) => setTimeout(done, 5));
  assert.equal(got, 1, "not had over the link");
  await new Promise((done) => setTimeout(done, 400));
  const before = fromB.length;
  b.connect(() => {}, () => {})!.close();
  await new Promise((done) => setTimeout(done, 100));
  assert.equal(fromB.length, before, `${fromB.length - before} packets were waiting to be said until something else happened`);
  w.stop(), ca.close(), cb.close();
  await a.close();
  await b.close();
}

{
  const loopback = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const peers = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  let thrown = 0;
  const datagrams = (port: number, throwing: boolean) => ({
    port,
    listen: (f: (ip: Uint8Array, port: number, data: Uint8Array) => void) => void peers.set(port, f),
    send: (_ip: Uint8Array, to: number, data: Uint8Array) => {
      if (throwing) {
        thrown++;
        throw new RangeError("ERR_SOCKET_BAD_PORT");
      }
      if (to === 9083) for (const [p, g] of peers) if (p !== port) queueMicrotask(() => g(loopback, port, data));
    },
    interfaces: () => [{ ip: loopback, broadcast: Uint8Array.of(127, 0, 0, 1) }],
    close: () => void peers.delete(port),
  });
  const a = await Node.open({ module, volume: new MemoryVolume(), datagrams: datagrams(40021, false), log: () => {} });
  const b = await Node.open({ module, volume: new MemoryVolume(), datagrams: datagrams(40022, true), log: () => {} });
  let failed: Error | undefined;
  b.onFailure = (e) => (failed = e);
  a.create();
  a.admit(b.key, 1);
  assert(b.adopt(a.store.kept("roster").latest!));
  const cb = new Client({ connect: b.connect });
  while (!cb.may(1, "write")) await new Promise((done) => setTimeout(done, 1));
  await new Promise((done) => setTimeout(done, 300));
  assert(thrown > 0, "b never sent");
  assert.equal(failed, undefined, "a send that threw stopped the node");
  await cb.write(1, (change) => change.insert({}, "x", 1, {}));
  const settled = await ends(b.settled(), "settled");
  assert.equal(settled, "settled", "a send that threw left the node never settled");
  cb.close();
  await a.close();
  await b.close();
  const { nodeDatagrams } = await import("../src/udp-node.ts");
  const udp = () => process.getActiveResourcesInfo().filter((r) => r === "UDPWrap").length;
  const before = udp();
  for (const stun of ["127.0.0.1:0", "127.0.0.1:abc", "127.0.0.1:70000", "nowhere"]) await assert.rejects(nodeDatagrams({ stun }), RangeError, stun);
  await assert.rejects(nodeDatagrams({ port: -1 }), RangeError);
  await new Promise((done) => setTimeout(done, 50));
  assert.equal(udp(), before, "UDP that refused what it was told left sockets bound");
}

{
  const v6 = (s: string) => {
    const out = new Uint8Array(16);
    const [h, t = ""] = s.split("::");
    const g = (x: string) => (x ? x.split(":").map((y) => parseInt(y, 16)) : []);
    const all = [...g(h), ...Array(8 - g(h).length - g(t).length).fill(0), ...g(t)];
    all.forEach((x, i) => ((out[2 * i] = x >> 8), (out[2 * i + 1] = x & 255)));
    return out;
  };
  const ask = (size: number) => {
    const b = new Uint8Array(size);
    b[1] = 1;
    b.set([0x21, 0x12, 0xa4, 0x42], 4);
    crypto.getRandomValues(b.subarray(8, 20));
    if (size >= 44) b.set([0, 24], 2), b.set([0x80, 0x22, 0, 20], 20), b.fill(32, 24, 44);
    return b;
  };
  const loopback = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const state = (temporary: boolean) => ({ temporary, deprecated: false, tentative: false, duplicate: false });
  const eui = v6("2001:db8:1:2:21b:21ff:fe3a:4b5c");
  const temp = v6("2001:db8:1:2:5a1e:77c2:d00b:3e41");
  const peer = v6("2001:db8:9:9::7");
  const hex = (b?: Uint8Array) => (b ? Buffer.from(b).toString("hex") : "none");
  type Interface = { ip: Uint8Array; broadcast?: Uint8Array; v6?: ReturnType<typeof state> };
  const answers = async (interfaces: Interface[], from: Uint8Array, requests: Uint8Array[], binds = true, local?: Uint8Array) => {
    let hear: ((ip: Uint8Array, port: number, data: Uint8Array, local?: Uint8Array) => void) | undefined;
    const sent: string[] = [];
    let bound: string[] = [];
    const node = await Node.open({
      module,
      volume: new MemoryVolume(),
      datagrams: {
        port: 40031,
        listen: (f) => void (hear = f),
        send: (ip, _to, data, source) => void (ip.every((b, i) => b === from[i]) && data[0] === 1 && data[1] === 1 && sent.push(`${data.length} ${hex(source)}`)),
        ...(binds ? { bind6: (list: Uint8Array[]) => void (bound = list.map(hex)) } : {}),
        interfaces: () => interfaces,
        close: () => {},
      },
      log: () => {},
    });
    node.create();
    for (let i = 0; i < 100 && !hear; i++) await new Promise((done) => setTimeout(done, 5));
    const began = performance.now();
    for (const r of requests) hear!(from, 5000, r, local);
    took = performance.now() - began;
    await new Promise((done) => setTimeout(done, 50));
    await node.close();
    return { sent, bound };
  };
  let took = 0;
  const v4 = [{ ip: loopback, broadcast: Uint8Array.of(127, 0, 0, 1) }];
  assert.deepEqual((await answers(v4, loopback, [ask(20), ask(31)])).sent, [], "a request smaller than its answer was answered");
  assert.deepEqual((await answers(v4, loopback, [ask(44)])).sent, ["32 none"]);
  const flood = (await answers(v4, loopback, Array.from({ length: 200 }, () => ask(44)))).sent.length;
  assert(flood >= 32 && flood <= 33 + took / 31.25, `a flood from one sender, not held: ${flood} answered in ${took} ms`);
  const both = await answers([...v4, { ip: temp, v6: state(true) }, { ip: eui, v6: state(false) }], peer, [ask(43), ask(44)]);
  assert.deepEqual(both, { sent: [`44 ${hex(temp)}`], bound: [hex(temp)] }, "not answered from the temporary address alone");
  assert.deepEqual(await answers([...v4, { ip: eui, v6: state(false) }], peer, [ask(44)]), { sent: [], bound: [] }, "sent by IPv6 from a hardware address");
  assert.deepEqual(await answers([...v4, { ip: temp }], peer, [ask(44)]), { sent: [], bound: [] }, "sent by IPv6 where the system said nothing of its address");
  assert.deepEqual((await answers([...v4, { ip: temp, v6: state(true) }], peer, [ask(44)], false)).sent, [], "sent by IPv6 where nothing could be bound");
  const ula = v6("fd12:3456:789a:1:a1b2:c3d4:e5f6:789");
  const at = await answers([...v4, { ip: temp, v6: state(true) }, { ip: ula, v6: state(false) }], peer, [ask(44)], true, ula);
  assert.deepEqual(at.sent, [`44 ${hex(ula)}`], "not answered from the address it was asked at");
  const many = Array.from({ length: 70 }, (_, k) => ({ ip: Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 10, 0, 0, k + 1) }));
  assert.deepEqual(await answers([...many, { ip: eui, v6: state(false) }, { ip: temp, v6: state(true) }], peer, [ask(44)]), { sent: [`44 ${hex(temp)}`], bound: [hex(temp)] }, "an interface past the 64th was not looked at");
}

{
  const relay = spawn(BIN, ["serve", join(TMP, "told-relay"), "--listen=127.0.0.1:0", "--no-udp"], { stdio: ["ignore", "pipe", "ignore"] });
  const [key, address] = await new Promise<string[]>((done) => relay.stdout.once("data", (d) => done(/(\w{64}) listening on ws:\/\/(\S+)/.exec(String(d))!.slice(1))));
  const url = "ws://127.0.0.1:" + address.split(":")[1];
  const owner = join(TMP, "told-owner");
  const sid = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  execFileSync(BIN, ["relay", owner, key, url]);
  const ownerNode = spawn(BIN, ["run", owner, "--listen=127.0.0.1:0", "--no-udp"], { stdio: ["ignore", "pipe", "ignore"] });
  await new Promise((done) => ownerNode.stdout.once("data", done));
  const loopback = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const temp = Uint8Array.of(0x20, 0x01, 0x0d, 0xb8, 0, 1, 0, 2, 0x5a, 0x1e, 0x77, 0xc2, 0xd0, 0x0b, 0x3e, 0x41);
  const state = { temporary: true, deprecated: false, tentative: false, duplicate: false };
  const knockedOn = async (binds: boolean) => {
    const hear = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
    const toA: string[] = [];
    const datagrams = (port: number, interfaces: { ip: Uint8Array; v6?: typeof state }[], out?: string[], bind = false) => ({
      port,
      listen: (f: (ip: Uint8Array, port: number, data: Uint8Array) => void) => void hear.set(port, f),
      send: (ip: Uint8Array, to: number, data: Uint8Array) => {
        out?.push(`${Buffer.from(ip).toString("hex")} ${to}`);
        const f = hear.get(to);
        if (f && out) queueMicrotask(() => f(loopback, port, data));
      },
      ...(bind ? { bind6: () => {} } : {}),
      interfaces: () => interfaces,
      close: () => void hear.delete(port),
    });
    const lan = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 10, 9, 9, 1);
    const a = await Node.open({ module, volume: new MemoryVolume(), datagrams: datagrams(40041, [{ ip: lan }, { ip: temp, v6: state }], undefined, binds), log: () => {} });
    const lanB = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 10, 9, 9, 2);
    const tempB = Uint8Array.of(0x20, 0x01, 0x0d, 0xb8, 0, 1, 0, 2, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88);
    const b = await Node.open({ module, volume: new MemoryVolume(), datagrams: datagrams(40042, [{ ip: lanB }, { ip: tempB, v6: state }], toA, true), log: () => {} });
    for (const node of [a, b]) {
      execFileSync(BIN, ["admit", owner, node.key, "1"]);
      node.join(sid, { key, url });
    }
    const ca = new Client({ connect: a.connect });
    const cb = new Client({ connect: b.connect });
    while (!ca.may(1, "write") || !cb.may(1, "write")) await new Promise((done) => setTimeout(done, 5));
    await ca.write(1, (change) => change.insert({}, "x", 1, {}));
    await cb.write(1, (change) => change.insert({}, "y", 1, {}));
    const lan4 = Buffer.from(lan).toString("hex") + " 40041";
    for (let i = 0; i < 400 && !toA.includes(lan4); i++) await new Promise((done) => setTimeout(done, 10));
    assert(toA.includes(lan4), "b never knocked on a at all");
    ca.close(), cb.close();
    await a.close();
    await b.close();
    return toA.some((t) => t.startsWith(Buffer.from(temp).toString("hex")));
  };
  try {
    assert.equal(await knockedOn(true), true, "an address bound was not told of");
    assert.equal(await knockedOn(false), false, "an address told of that its Datagrams could not bind");
  } finally {
    ownerNode.kill();
    relay.kill();
  }
}

{
  const { open: openDevice } = await import("../src/nodejs.ts");
  const udp = () => process.getActiveResourcesInfo().filter((r) => r === "UDPWrap").length;
  const compile = WebAssembly.compile;
  WebAssembly.compile = () => Promise.reject(new Error("out of memory"));
  try {
    await assert.rejects(openDevice({ dir: join(TMP, "nodejs-a"), udp: false }), /out of memory/);
  } finally {
    WebAssembly.compile = compile;
  }
  const d = await openDevice({ dir: join(TMP, "nodejs-a"), udp: false });
  await d.close();
  const sockets = udp();
  await assert.rejects(openDevice({ dir: join(TMP, "nodejs-b"), keep: { days: -1 } }), RangeError);
  await new Promise((done) => setTimeout(done, 50));
  assert.equal(udp(), sockets, "a device that could not be opened left its sockets open");
}

{
  let terminated = false;
  class Failing {
    onmessage: ((e: { data: unknown }) => void) | null = null;
    onerror: unknown = null;
    postMessage(msg: { ask?: number }) {
      const failed = "the origin's file system is not there";
      if (msg.ask !== undefined) queueMicrotask(() => (this.onmessage?.({ data: { answer: msg.ask, error: failed } }), this.onmessage?.({ data: { failed } })));
    }
    terminate() {
      terminated = true;
    }
  }
  const was = (globalThis as { Worker?: unknown }).Worker;
  (globalThis as { Worker?: unknown }).Worker = Failing;
  try {
    const { open } = await import("../src/browser.ts");
    await assert.rejects(open(), /file system/);
    assert(terminated, "the worker was left running");
  } finally {
    (globalThis as { Worker?: unknown }).Worker = was;
  }
}

{
  const owner = join(TMP, "revoking-owner");
  const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  const ip = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const hear = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  const sent: { from: number; to: number; type: number }[] = [];
  let toB = 0;
  const datagrams = (port: number) => ({
    port,
    interfaces: () => [{ ip, broadcast: Uint8Array.of(127, 0, 0, 255) }],
    send(_to: Uint8Array, to: number, data: Uint8Array) {
      const at = to === 9083 ? (port === 40001 ? 40002 : 40001) : to;
      sent.push({ from: port, to: at, type: data[0] });
      if (port === 40001 && at === 40002) toB = Date.now();
      const receive = hear.get(at);
      if (receive) queueMicrotask(() => receive(ip, port, data.slice()));
    },
    listen(receive: (ip: Uint8Array, port: number, data: Uint8Array) => void) {
      hear.set(port, receive);
    },
    close() {
      hear.delete(port);
    },
  });
  const until = async (what: string, f: () => boolean, within = 5000) => {
    for (const end = Date.now() + within; !f(); await new Promise((done) => setTimeout(done, 10))) {
      if (Date.now() > end) throw new Error("never: " + what);
    }
  };
  const a = await Node.open({ volume: new MemoryVolume(), module, datagrams: datagrams(40001), log: () => {} });
  const kept = new MemoryVolume();
  const b = await Node.open({ volume: kept, module, datagrams: datagrams(40002), log: () => {} });
  execFileSync(BIN, ["admit", owner, a.key, "1"]);
  execFileSync(BIN, ["admit", owner, b.key, "1"]);
  const first = readFileSync(join(owner, space, "roster"));
  assert(a.adopt(first) && b.adopt(first));
  await until("a links to b directly", () => sent.some((p) => p.from === 40001 && p.to === 40002 && p.type === 0x43));
  await b.close();
  execFileSync(BIN, ["revoke", owner, b.key]);
  const c = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  execFileSync(BIN, ["admit", owner, c.key, "1"]);
  execFileSync(BIN, ["subject", owner, c.key, "after b"]);
  assert(a.adopt(readFileSync(join(owner, space, "roster"))));
  await until("a lets go of its link to b", () => Date.now() - toB > 4000, 30_000);
  sent.length = 0;
  const again = await Node.open({ volume: kept, module, datagrams: datagrams(40002), log: () => {} });
  await until("b says where it is", () => sent.some((p) => p.from === 40002 && p.to === 40001));
  await new Promise((done) => setTimeout(done, 1000));
  const answered = sent.filter((p) => p.from === 40001 && p.to === 40002 && (p.type === 0x41 || p.type === 0x42));
  assert.equal(answered.length, 0, "a revoked device was knocked for, or answered");
  assert(!again.members().some((m) => m.subject === "after b"), "a revoked device learned of a roster after it");
  await Promise.all([a.close(), again.close(), c.close()]);
}

{
  const owner = join(TMP, "again-owner");
  const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  const ip = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const hear = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  const muted = new Set<number>();
  const sent: { from: number; to: number; type: number }[] = [];
  const datagrams = (port: number) => ({
    port,
    interfaces: () => [{ ip, broadcast: Uint8Array.of(127, 0, 0, 255) }],
    send(_to: Uint8Array, to: number, data: Uint8Array) {
      if (muted.has(port)) return;
      for (const at of to === 9083 ? [...hear.keys()].filter((p) => p !== port) : [to]) {
        sent.push({ from: port, to: at, type: data[0] });
        const receive = hear.get(at);
        if (receive && !muted.has(at)) queueMicrotask(() => receive(ip, port, data.slice()));
      }
    },
    listen(receive: (ip: Uint8Array, port: number, data: Uint8Array) => void) {
      hear.set(port, receive);
    },
    close() {
      hear.delete(port);
    },
  });
  const until = async (what: string, f: () => boolean, within = 5000) => {
    for (const end = Date.now() + within; !f(); await new Promise((done) => setTimeout(done, 10))) {
      if (Date.now() > end) throw new Error("never: " + what);
    }
  };
  const a = await Node.open({ volume: new MemoryVolume(), module, datagrams: datagrams(40011), log: () => {} });
  const kept = new MemoryVolume();
  const b = await Node.open({ volume: kept, module, datagrams: datagrams(40012), log: () => {} });
  execFileSync(BIN, ["admit", owner, a.key, "1"]);
  execFileSync(BIN, ["admit", owner, b.key, "1"]);
  const roster = readFileSync(join(owner, space, "roster"));
  assert(a.adopt(roster) && b.adopt(roster));
  const opened = Date.now();
  await until("a links to b directly", () => sent.some((p) => p.from === 40011 && p.to === 40012 && p.type === 0x43));
  await new Promise((done) => setTimeout(done, Math.max(0, opened + 7000 - Date.now())));
  muted.add(40012);
  await b.close();
  const control = ticker();
  const start = performance.now();
  const again = await Node.open({ volume: kept, module, datagrams: datagrams(40013), log: () => {} });
  await until("a links to b where it is now", () => sent.some((p) => p.from === 40011 && p.to === 40013 && p.type === 0x43), 30_000);
  const took = performance.now() - start;
  const late = control.stop();
  assert(took - late < 9000, `a linked to b where it is now ${took.toFixed(0)} ms on, a timer beside it ${late.toFixed(0)} ms late at worst: once the old link was given up`);
  await Promise.all([a.close(), again.close()]);
}

{
  const owner = join(TMP, "nowhere-owner");
  const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  const ip = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const hear = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  const sent: number[] = [];
  const datagrams = (port: number, says: number) => ({
    port: says,
    interfaces: () => [{ ip, broadcast: Uint8Array.of(127, 0, 0, 255) }],
    send(_to: Uint8Array, to: number, data: Uint8Array) {
      const at = to === 9083 ? (port === 40001 ? 40002 : 40001) : to;
      if (port === 40001) sent.push(at);
      const receive = hear.get(at);
      if (receive) queueMicrotask(() => receive(ip, port, data.slice()));
    },
    listen(receive: (ip: Uint8Array, port: number, data: Uint8Array) => void) {
      hear.set(port, receive);
    },
    close() {
      hear.delete(port);
    },
  });
  let a: Node, b: Node;
  for (;;) {
    a = await Node.open({ volume: new MemoryVolume(), module, datagrams: datagrams(40001, 40001), log: () => {} });
    b = await Node.open({ volume: new MemoryVolume(), module, datagrams: datagrams(40002, 0), log: () => {} });
    if (a.id < b.id) break;
    await Promise.all([a.close(), b.close()]);
  }
  execFileSync(BIN, ["admit", owner, a.key, "1"]);
  execFileSync(BIN, ["admit", owner, b.key, "1"]);
  const roster = readFileSync(join(owner, space, "roster"));
  assert(a.adopt(roster) && b.adopt(roster));
  await new Promise((done) => setTimeout(done, 1000));
  assert(!sent.includes(0), `sent to port 0: ${sent.filter((p) => p === 0).length} packets`);
  await Promise.all([a.close(), b.close()]);
}

{
  const { spawn } = await import("node:child_process");
  const relay = spawn(BIN, ["serve", join(TMP, "full-relay"), "--listen=127.0.0.1:0", "--no-udp"], { stdio: ["ignore", "pipe", "ignore"] });
  try {
    const said: string = await new Promise((done) => relay.stdout!.once("data", (d) => done(String(d))));
    const [, key, address] = said.match(/(\w{64}) listening on ws:\/\/(\S+)/)!;
    let full = false;
    let wire = 0;
    class Counted {
      #ws: WebSocket;
      binaryType = "arraybuffer";
      onopen: ((e: Event) => void) | null = null;
      onmessage: ((e: MessageEvent) => void) | null = null;
      onclose: ((e: CloseEvent) => void) | null = null;
      onerror: ((e: Event) => void) | null = null;
      constructor(url: string) {
        this.#ws = new WebSocket(url);
        this.#ws.binaryType = "arraybuffer";
        this.#ws.onopen = (e) => this.onopen?.(e);
        this.#ws.onmessage = (e) => this.onmessage?.(e);
        this.#ws.onclose = (e) => this.onclose?.(e);
        this.#ws.onerror = (e) => this.onerror?.(e);
      }
      get readyState() {
        return this.#ws.readyState;
      }
      get bufferedAmount() {
        return full ? 300_000 : this.#ws.bufferedAmount;
      }
      send(data: Uint8Array<ArrayBuffer> | ArrayBuffer | string) {
        if (typeof data !== "string") wire += data.byteLength;
        this.#ws.send(data);
      }
      close() {
        this.#ws.close();
      }
    }
    let dropped = 0;
    const a = await Node.open({
      volume: new MemoryVolume(),
      module,
      log: (_level, text) => void (text.includes("a link's packet was dropped") && dropped++),
      WebSocket: Counted as unknown as typeof WebSocket,
    });
    const b = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
    const space = a.create();
    a.relay(key, `ws://${address}`);
    a.admit(b.key, 1);
    b.join(space, { url: `ws://${address}`, key });
    const ca = new Client({ connect: a.connect });
    const cb = new Client({ connect: b.connect });
    await Promise.all([ca.ready, cb.ready]);
    let got = 0;
    cb.serve(1, "sink", (call) => {
      call.ondata = (chunk: Uint8Array) => void (got += chunk.length);
    });
    for (const end = Date.now() + 10_000; !ca.devices.some((d) => d.id === b.id); await new Promise((done) => setTimeout(done, 25))) {
      assert(Date.now() < end, "b never came online");
    }
    const calls = [ca.call(b.id, 1, "sink", new Uint8Array(0)), ca.call(b.id, 1, "sink", new Uint8Array(0))];
    for (const c of calls) c.send(Uint8Array.of(1, 2, 3, 4));
    for (const end = Date.now() + 10_000; got < 8; await new Promise((done) => setTimeout(done, 10))) assert(Date.now() < end, "the calls never began");
    const chunk = new Uint8Array(4096).fill(0x5a);
    const burst = async (held: boolean) => {
      wire = 0;
      dropped = 0;
      const want = got + 2 * 50 * chunk.length;
      full = held;
      for (let i = 0; i < 50; i++) for (const c of calls) c.send(chunk);
      if (held) await new Promise((done) => setTimeout(done, 200));
      full = false;
      for (const end = Date.now() + 20_000; got < want; await new Promise((done) => setTimeout(done, 5))) assert(Date.now() < end, "the burst never arrived");
      assert(wire >= 2 * 50 * chunk.length, `only ${wire} bytes of a burst went by the counted way`);
      return dropped;
    };
    assert.equal(await burst(false), 0, "packets of a burst dropped by the node, its way not full");
    assert.equal(await burst(true), 0, "packets of a burst dropped by the node while its way was full");
    ca.close();
    cb.close();
    await Promise.all([a.close(), b.close()]);
  } finally {
    relay.kill();
  }
}

{
  const { spawn } = await import("node:child_process");
  const relay = spawn(BIN, ["serve", join(TMP, "refusing-relay"), "--listen=127.0.0.1:0", "--no-udp"], { stdio: ["ignore", "pipe", "ignore"] });
  const realNow = Date.now;
  try {
    const said: string = await new Promise((done) => relay.stdout!.once("data", (d) => done(String(d))));
    const [, key, address] = said.match(/(\w{64}) listening on ws:\/\/(\S+)/)!;
    const owner = join(TMP, "refused-owner");
    const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
    execFileSync(BIN, ["relay", owner, key, `ws://${address}`]);
    Date.now = () => realNow() + 20 * 60 * 1000;
    const volume = new MemoryVolume();
    const prep = await Node.open({ volume, module, log: () => {} });
    execFileSync(BIN, ["admit", owner, prep.key, "1"]);
    assert(prep.adopt(readFileSync(join(owner, space, "roster"))));
    const writer = new Client({ connect: prep.connect });
    while (!writer.may(1, "write")) await new Promise((done) => setTimeout(done, 1));
    await writer.write(1, (change) => change.insert({ title: columns.string(16) }, "items", 1, { title: "from later" }));
    writer.close();
    await prep.close();
    let dials = 0;
    class Counting extends WebSocket {
      constructor(url: string | URL, protocols?: string | string[]) {
        super(url, protocols);
        dials++;
      }
    }
    const node = await Node.open({ volume, module, log: () => {}, WebSocket: Counting });
    await new Promise((done) => setTimeout(done, 2800));
    await node.close();
    assert(dials >= 1 && dials <= 5, `the relay was dialled ${dials} times in 2.8 s`);
  } finally {
    Date.now = realNow;
    relay.kill("SIGKILL");
  }
}

{
  const owner = join(TMP, "answers-owner");
  const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  const loopback = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const nobody = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0, 0, 0, 0);
  type Sent = { ip: number[]; to: number; type: number; data: Uint8Array; announced: boolean };
  const sent = new Map<number, Sent[]>();
  const hear = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  const datagrams = (port: number) => {
    sent.set(port, []);
    const put = (announced: boolean) => (ip: Uint8Array, to: number, data: Uint8Array) =>
      sent.get(port)!.push({ ip: [...ip.subarray(12)], to, type: data[0], data: data.slice(), announced });
    return {
      port,
      interfaces: () => [{ ip: loopback, broadcast: Uint8Array.of(127, 255, 255, 255) }],
      send: put(false),
      announce: put(true),
      listen: (receive: (ip: Uint8Array, port: number, data: Uint8Array) => void) => void hear.set(port, receive),
      close: () => void hear.delete(port),
    };
  };
  const a = await Node.open({ volume: new MemoryVolume(), module, datagrams: datagrams(40001), log: () => {} });
  const b = await Node.open({ volume: new MemoryVolume(), module, datagrams: datagrams(40002), log: () => {} });
  execFileSync(BIN, ["admit", owner, a.key, "1"]);
  execFileSync(BIN, ["admit", owner, b.key, "1"]);
  const roster = readFileSync(join(owner, space, "roster"));
  assert(a.adopt(roster) && b.adopt(roster));
  const [sayerPort, answererPort] = a.id < b.id ? [40001, 40002] : [40002, 40001];
  const wait = (ms: number) => new Promise((done) => setTimeout(done, ms));
  for (let i = 0; i < 200 && !sent.get(sayerPort)!.some((p) => p.type === 0x44); i++) await wait(10);
  const beacon = sent.get(sayerPort)!.find((p) => p.type === 0x44);
  assert(beacon, "no beacon was said");
  const all = [...sent.values()].flat();
  assert(all.every((p) => p.announced === (p.ip.join() === "255,255,255,255" || p.ip.join() === "127,255,255,255")), "a broadcast sent as to a peer, or the other way");
  const out = sent.get(answererPort)!;
  const answer = hear.get(answererPort)!;
  out.length = 0;
  answer(loopback, 50000, beacon.data);
  answer(loopback, 0, beacon.data);
  await wait(300);
  assert(!out.some((p) => p.to === 50000 || p.to === 0), `answered where a beacon came from, not where it said: ${out.map((p) => p.to)}`);
  assert(out.some((p) => p.to === sayerPort && p.type === 0x44), "a beacon went unanswered");
  const ask = new Uint8Array(44);
  ask.set([0, 1, 0, 24, 0x21, 0x12, 0xa4, 0x42], 0);
  ask.set([0x80, 0x22, 0, 20], 20);
  ask.fill(32, 24);
  out.length = 0;
  answer(nobody, 0, ask);
  answer(nobody, 50001, ask);
  answer(loopback, 50002, ask);
  await wait(100);
  assert.deepEqual(out.filter((p) => p.type === 1).map((p) => p.to), [50002], "asked from nowhere, and answered there");
  await Promise.all([a.close(), b.close()]);
}

{
  const owner = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  owner.create();
  const two = owner.scope();
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  owner.admit(node.key, 1);
  owner.admit(node.key, two);
  const roster = () => owner.store.kept("roster").latest!;
  assert(node.adopt(roster()));
  const client = new Client({ connect: node.connect });
  const errors: number[] = [];
  client.on("error", (code) => errors.push(code));
  while (!client.may(1, "write") || !client.may(two, "write")) await new Promise((done) => setTimeout(done, 1));
  let one = false;
  void client.write(1, (change) => change.insert({}, "x", 1, {})).then(() => (one = true));
  const other = client.write(two, (change) => change.insert({}, "x", 1, {}));
  owner.revoke(node.key, 1);
  assert(node.adopt(roster()));
  await other;
  assert.deepEqual(errors, [], "the node refused the client");
  assert(client.ready && !one, `ready ${client.ready}, delivered ${one}`);
  assert(!client.may(1, "write") && client.may(two, "write"));
  await client.write(two, (change) => change.insert({}, "x", 2, {}));
  await assert.rejects(client.close(), /no longer write/);
  await Promise.all([node.close(), owner.close()]);
}

async function relayed(owner: Node, name: string): Promise<() => void> {
  const relay = spawn(BIN, ["serve", join(TMP, name), "--listen=127.0.0.1:0", "--no-udp"], { stdio: ["ignore", "pipe", "ignore"] });
  const said: string = await new Promise((done) => relay.stdout!.once("data", (d) => done(String(d))));
  const [, key, address] = said.match(/(\w{64}) listening on ws:\/\/(\S+)/)!;
  owner.relay(key, `ws://${address}`);
  return () => relay.kill();
}

async function holding(owner: Node, scope: number, rows: number): Promise<void> {
  const watcher = new Client({ connect: owner.connect });
  let held = 0;
  watcher.window({ scope, list: "x", table: { title: columns.string(16) } }, (st) => (held = st.rows.length));
  for (const end = Date.now() + 10_000; held < rows; await new Promise((done) => setTimeout(done, 10))) {
    assert(Date.now() < end, `the owner never held the ${rows} rows it is to keep as it ends a grant`);
  }
  await watcher.close();
}

for (const when of ["refused in the Ack", "heard before they are said"] as const) {
  const owner = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  owner.create();
  const one = owner.scope(true), two = owner.scope();
  const unrelay = await relayed(owner, `downgrade-${when.length}`);
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  owner.admit(node.key, one);
  owner.admit(node.key, two);
  const roster = () => owner.store.kept("roster").latest!;
  assert(node.adopt(roster()));
  const client = new Client({ connect: node.connect });
  while (!client.may(one, "write") || !client.may(two, "write")) await new Promise((done) => setTimeout(done, 1));
  const Item = { title: columns.string(16) };
  let r1 = "", r2 = "";
  await client.write(one, (change) => {
    r1 = change.insert(Item, "x", 1, { title: "real-1" });
    r2 = change.insert(Item, "x", 2, { title: "alive-2" });
  });
  let shown: (string | undefined)[] = [];
  let changed = () => {};
  client.window({ scope: one, list: "x", table: Item }, (st) => ((shown = st.rows.map((r) => r.title)), changed()));
  const showing = async (want: string[]) => {
    while (JSON.stringify(shown) !== JSON.stringify(want)) await new Promise<void>((done) => (changed = done));
  };
  await showing(["real-1", "alive-2"]);
  await holding(owner, one, 2);
  const downgrade = () => (owner.admit(node.key, one, { write: false, call: true }), assert(node.adopt(roster())));
  if (when === "heard before they are said") downgrade();
  void client.write(one, (change) => {
    change.set(r1, Item, { title: "GHOST-MUTATION" });
    change.insert(Item, "x", 3, { title: "PHANTOM-INSERT" });
    change.delete(r2);
  });
  if (when === "refused in the Ack") downgrade();
  const other = client.write(two, (change) => change.insert(Item, "y", 1, { title: "elsewhere" }));
  await other;
  const deadline = setTimeout(() => assert.fail(`${when}: the window shows ${JSON.stringify(shown)}`), 5000);
  await showing(["real-1", "alive-2"]);
  clearTimeout(deadline);
  assert(client.ready && !client.may(one, "write"));
  await assert.rejects(client.close(), /no longer write/);
  await Promise.all([node.close(), owner.close()]);
  unrelay();
}

for (const questions of [1, 2]) {
  const owner = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  owner.create();
  const one = owner.scope(true);
  const unrelay = await relayed(owner, `questions-${questions}`);
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  owner.admit(node.key, one);
  const roster = () => owner.store.kept("roster").latest!;
  assert(node.adopt(roster()));
  const apart: Connect = (receive, closed) => {
    const wire = node.connect(receive, closed);
    if (!wire) return undefined;
    let line = Promise.resolve();
    return {
      send: (data) => {
        const copy = data.slice();
        for (let at = 0; at < copy.length; ) {
          let n = 0, shift = 0, p = at;
          while (copy[p] & 128) n += (copy[p++] & 127) * 2 ** shift, (shift += 7);
          n += copy[p++] * 2 ** shift;
          const frame = copy.subarray(at, p + n);
          at = p + n;
          line = line.then(() => new Promise<void>((done) => setImmediate(() => (wire.send(frame), done()))));
        }
      },
      close: () => void line.then(() => wire.close()),
    };
  };
  const client = new Client({ connect: apart });
  while (!client.may(one, "write")) await new Promise((done) => setTimeout(done, 1));
  const Item = { title: columns.string(16) };
  let r1 = "", r2 = "";
  await client.write(one, (change) => {
    r1 = change.insert(Item, "x", 1, { title: "real-1" });
    r2 = change.insert(Item, "x", 2, { title: "alive-2" });
  });
  const shown: string[] = [];
  let changed = () => {};
  const told: string[] = [];
  for (let q = 0; q < questions; q++) {
    client.ask({ scope: one, table: Item, where: where.inList("x"), limit: 10 + q }, (a) => {
      if (a.status !== "ready") return;
      told.push((shown[q] = a.rows.map((r) => String(r.title)).sort().join(",")));
      changed();
    });
  }
  const all = (want: string) => shown.length === questions && shown.every((x) => x === want);
  while (!all("alive-2,real-1")) await new Promise<void>((done) => (changed = done));
  await holding(owner, one, 2);
  void client.write(one, (change) => {
    change.set(r1, Item, { title: "GHOST-MUTATION" });
    change.delete(r2);
  });
  owner.admit(node.key, one, { write: false, call: true });
  assert(node.adopt(roster()));
  const from = told.length;
  const deadline = setTimeout(() => assert.fail(`${questions}: the questions were shown ${JSON.stringify(told.slice(from))}`), 5000);
  while (told.length < from + questions || !all("alive-2,real-1")) await new Promise<void>((done) => (changed = done));
  clearTimeout(deadline);
  await assert.rejects(client.close(), /no longer write/);
  await Promise.all([node.close(), owner.close()]);
  unrelay();
}

assert.equal(spaceUrl("wss://relay.example/", "ab"), "wss://relay.example/ab");
assert.equal(spaceUrl("wss://relay.example/zsp?key=1", "ab"), "wss://relay.example/zsp/ab?key=1");

rmSync(TMP, { recursive: true, force: true });
{
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  node.create();
  const client = new Client({ connect: node.connect });
  while (!client.may(1, "write")) await new Promise((done) => setTimeout(done, 1));
  for (let i = 0; i < 256; i++) client.serve(1, `m${i}`, (call, data) => (call.send(data), call.finish()));
  assert.throws(() => client.serve(1, "m256", () => {}), /256 methods at most/);
  await client.write(1, (change) => change.insert({}, "x", 1, {}));
  const echoed = await client.request(node.id, 1, "m255", "echo");
  assert.equal(new TextDecoder().decode(echoed), "echo");
  await client.close();
  await node.close();
}

console.log("ok");
