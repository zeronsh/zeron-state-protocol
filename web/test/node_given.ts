// What a device's node is given that it should not be, by its host, a relay or a peer, and what it does: never taking
// more than anyone says at once, never called from within itself, never stopped by what it calls throwing, and never
// waiting for ever on a relay that says nothing more than its hello. `node test/node_given.ts`; needs build/zspd.

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Node, type NodeOptions } from "../src/node.ts";
import { Client, columns } from "../src/client.ts";
import { MemoryVolume, type File } from "../src/volume.ts";
import { loadModule } from "../src/wasm.ts";
import { BIN } from "./procs.ts";

// `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const module = await loadModule();
const TMP = mkdtempSync(join(tmpdir(), "zsp-given-"));
process.on("exit", () => rmSync(TMP, { recursive: true, force: true }));
const wait = (ms: number) => new Promise((done) => setTimeout(done, ms));
const MiB = 1 << 20;

type Core = Record<string, (...args: number[]) => number> & { memory: WebAssembly.Memory };

// A node, and its core as it is, each call into which is watched: how deep calls into it went, from within it, at most.
async function watched(options: Omit<NodeOptions, "module">): Promise<{ node: Node; core: Core; deepest: () => number }> {
  const Instance = WebAssembly.Instance;
  let core: Core | undefined;
  let depth = 0, deepest = 0;
  (WebAssembly as { Instance: unknown }).Instance = function (m: WebAssembly.Module, imports: WebAssembly.Imports) {
    const real = new Instance(m, imports).exports as Core;
    core = real;
    const exports: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(real)) {
      exports[k] =
        typeof v !== "function"
          ? v
          : (...args: number[]) => {
              deepest = Math.max(deepest, ++depth);
              try {
                return v(...args);
              } finally {
                depth--;
              }
            };
    }
    return { exports };
  };
  try {
    const node = await Node.open({ module, ...options });
    return { node, core: core!, deepest: () => deepest };
  } finally {
    (WebAssembly as { Instance: unknown }).Instance = Instance;
  }
}

// A WebSocket that does as it is told: opens a millisecond after it is made, unless told not to; and says what it sent.
type Fake = {
  readyState: number;
  sent: (Uint8Array | string)[];
  closed: boolean;
  onopen: (() => void) | null;
  onmessage: ((e: { data: unknown }) => void) | null;
  onclose: (() => void) | null;
  onerror: (() => void) | null;
};
function fakes(behave: { send?: (ws: Fake, data: Uint8Array | string) => void } = {}) {
  const made: Fake[] = [];
  class Socket {
    binaryType = "arraybuffer";
    readyState = 0;
    bufferedAmount = 0;
    sent: (Uint8Array | string)[] = [];
    closed = false;
    onopen: (() => void) | null = null;
    onmessage: ((e: { data: unknown }) => void) | null = null;
    onclose: (() => void) | null = null;
    onerror: (() => void) | null = null;
    constructor() {
      made.push(this);
      setTimeout(() => this.readyState === 0 && ((this.readyState = 1), this.onopen?.()), 1);
    }
    send(data: Uint8Array | string) {
      this.sent.push(data);
      behave.send?.(this, data);
    }
    close() {
      this.closed = true;
      this.readyState = 3;
    }
  }
  return { made, WebSocket: Socket as unknown as typeof WebSocket };
}

const until = async (what: string, f: () => boolean, ms = 5000) => {
  for (const end = performance.now() + ms; !f(); await wait(5)) assert(performance.now() < end, what);
};

// Every call into the core says how much of its buffer it reads, which is held to what the buffer holds, and to no less
// than none: what says otherwise is refused, as nonsense, and never read past the buffer, whatever it would be of. And
// the buffer is never made larger than anything the host has reason to give, nor of less than nothing.
{
  const datagrams = { port: 1, listen() {}, send() {}, interfaces: () => [], close() {} };
  const { node, core } = await watched({ volume: new MemoryVolume(), datagrams, log: () => {} });
  node.create();
  const id = core.client();
  for (const size of [-1, -(2 ** 31), 2 ** 31 - 1, 64 * MiB + 1]) assert.equal(core.buffer(size), 0, `a buffer of ${size} bytes was given`);
  const before = core.memory.buffer.byteLength;
  assert.notEqual(core.buffer(8), 0);
  for (const [what, call] of [
    ["genuine", () => core.genuine(4096)],
    ["adopt", () => core.adopt(4096)],
    ["relay", () => core.relay(4096)],
    ["a relay of less than a key", () => core.relay(-1)],
    ["credential_set", () => core.credential_set(4096)],
    ["govern", () => core.govern(2, 4096)],
    ["input", () => core.input(id, 4096)],
    ["input of less than nothing", () => core.input(core.client(), -5)], // another: the one told of too much is let go of
    ["packet", () => core.packet(4096)],
    ["links_open", () => core.links_open(1, 4096)],
  ] as const) {
    core.buffer(8);
    assert.doesNotThrow(call, `${what}, told of more than the buffer holds`);
  }
  assert.equal(core.govern(2, 4096), -2, "governing, told of more than the buffer holds, did not say it was nonsense");
  assert.equal(core.adopt(4096), 0, "a roster past the buffer's end was adopted");
  assert(core.memory.buffer.byteLength - before < MiB, "the core took memory for what it was told of past the buffer");
  let failed: Error | undefined;
  node.onFailure = (e) => (failed = e);
  await wait(20);
  assert.equal(failed, undefined);
  await node.close();
}

// A relay that says more at once than any relay says (SPEC.md §7): more than a handshake's answer as its first message,
// or a WebSocket message of 16 MiB, is let go of and dialled again, what it said never handed to the node, which would
// have had to hold it. Nothing else is: the node goes on.
{
  const { made, WebSocket } = fakes();
  const { node, core } = await watched({ volume: new MemoryVolume(), log: () => {}, WebSocket });
  let failed: Error | undefined;
  node.onFailure = (e) => (failed = e);
  node.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" });
  await until("never dialled, or never shook hands", () => made.length > 0 && made[0].sent.length > 0);
  const before = core.memory.buffer.byteLength;
  made[0].onmessage!({ data: new ArrayBuffer(16 * MiB) });
  await until("a relay that said more than a handshake's answer was gone on with", () => made[0].closed);
  await until("not dialled again", () => made.length > 1 && made[1].sent.length > 0);
  made[1].onmessage!({ data: new ArrayBuffer(49) });
  await until("a relay that said a byte more than a handshake's answer was gone on with", () => made[1].closed);
  assert(core.memory.buffer.byteLength - before < MiB, `the node took ${(core.memory.buffer.byteLength - before) / MiB} MiB for what a relay said`);
  assert.equal(failed, undefined, "the node stopped");
  await node.close();
}

// The same of a relay whose session is ready: a message of more than 65535 bytes, past the handshake, lets it go, and it is
// dialled again. And a WebSocket that says it closed as it is written to, its handlers called from within what wrote to it,
// has that heard once the node is done with what it was doing, as any loss: the node is never called from within itself.
{
  const relay = spawn(BIN, ["serve", join(TMP, "relay"), "--listen=127.0.0.1:0", "--no-udp"], { stdio: ["ignore", "pipe", "ignore"] });
  try {
    const said: string = await new Promise((done) => relay.stdout!.once("data", (d) => done(String(d))));
    const [, key, address] = said.match(/(\w{64}) listening on ws:\/\/(\S+)/)!;
    let dials = 0, closedByNode = 0, closeAsSent = false;
    const ways: Way[] = [];
    // A real WebSocket, that can be made to say it closed as it is written to.
    class Way {
      #ws: WebSocket;
      binaryType = "arraybuffer";
      onopen: ((e: Event) => void) | null = null;
      onmessage: ((e: { data: unknown }) => void) | null = null;
      onclose: ((e: CloseEvent) => void) | null = null;
      onerror: ((e: Event) => void) | null = null;
      constructor(url: string) {
        dials++;
        ways.push(this);
        this.#ws = new globalThis.WebSocket(url);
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
        return this.#ws.bufferedAmount;
      }
      send(data: Uint8Array<ArrayBuffer> | string) {
        this.#ws.send(data);
        if (closeAsSent && typeof data !== "string") {
          closeAsSent = false;
          this.#ws.close();
          this.onclose?.(new CloseEvent("close"));
        }
      }
      close() {
        closedByNode++;
        this.#ws.close();
      }
    }
    const { node, core, deepest } = await watched({ volume: new MemoryVolume(), log: () => {}, WebSocket: Way as unknown as typeof WebSocket });
    let failed: Error | undefined;
    node.onFailure = (e) => (failed = e);
    node.create();
    node.relay(key, `ws://${address}`);
    const client = new Client({ connect: node.connect });
    await until("never ready with the relay", () => node.relaySessions().ready === 1, 10000);
    const before = core.memory.buffer.byteLength;
    ways[ways.length - 1].onmessage!({ data: new ArrayBuffer(16 * MiB) });
    await until("a relay that said more than 65535 bytes at once was gone on with", () => closedByNode > 0);
    assert(core.memory.buffer.byteLength - before < MiB, `the node took ${(core.memory.buffer.byteLength - before) / MiB} MiB for what a relay said`);
    await until("not ready with the relay again", () => node.relaySessions().ready === 1, 10000);
    assert(dials >= 2);
    // Closed as it is next written to, as it is by a client's writing.
    const was = dials;
    while (!client.may(1, "write")) await wait(1);
    closeAsSent = true;
    for (let i = 0; closeAsSent && i < 100; i++) await client.write(1, (change) => change.insert({ v: columns.string(16) }, "x", i, { v: "y" }));
    assert(!closeAsSent, "nothing was written to the relay");
    await until("not dialled again, once its socket said it closed as it was written to", () => dials > was && node.relaySessions().ready === 1, 10000);
    assert.equal(deepest(), 1, "the node was called from within itself");
    assert.equal(failed, undefined, "the node stopped");
    client.close();
    await node.close();
  } finally {
    relay.kill("SIGKILL");
  }
}

// A WebSocket that says it closed as it is written to, as the node shakes hands: heard once the node is done.
{
  const { made, WebSocket } = fakes({
    send: (ws) => {
      ws.readyState = 3;
      ws.onclose?.();
    },
  });
  const { node, deepest } = await watched({ volume: new MemoryVolume(), log: () => {}, WebSocket });
  let failed: Error | undefined;
  node.onFailure = (e) => (failed = e);
  node.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" });
  await until("not dialled again", () => made.length >= 2);
  assert.equal(deepest(), 1, "the node was called from within itself");
  assert.equal(failed, undefined, "the node stopped");
  await node.close();
}

// UDP that hands each packet to whoever it is for at once, from within what sent it: each node hears it once it is done
// with what it was doing, and is never called from within itself; and what is written goes by the link.
{
  const loopback = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const peers = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  const datagrams = (port: number) => ({
    port,
    listen: (f: (ip: Uint8Array, port: number, data: Uint8Array) => void) => void peers.set(port, f),
    send: (_ip: Uint8Array, to: number, data: Uint8Array) => {
      if (to === 9083) for (const [p, g] of peers) p !== port && g(loopback, port, data); // a beacon
      else peers.get(to)?.(loopback, port, data);
    },
    interfaces: () => [{ ip: loopback, broadcast: Uint8Array.of(127, 0, 0, 1) }],
    close: () => void peers.delete(port),
  });
  const a = await watched({ volume: new MemoryVolume(), datagrams: datagrams(40051), log: () => {} });
  const b = await watched({ volume: new MemoryVolume(), datagrams: datagrams(40052), log: () => {} });
  let failed: Error | undefined;
  for (const n of [a, b]) n.node.onFailure = (e) => (failed = e);
  a.node.create();
  a.node.admit(b.node.key, 1);
  assert(b.node.adopt(a.node.store.kept("roster").latest!));
  const ca = new Client({ connect: a.node.connect }), cb = new Client({ connect: b.node.connect });
  const T = { v: columns.string(16) };
  let got = 0;
  const w = cb.window({ scope: 1, list: "udp", table: T, size: 10 }, (st) => (got = st.rows.length));
  while (!ca.may(1, "write") || !cb.ready) await wait(1);
  await wait(300); // linked
  await ca.write(1, (change) => change.insert(T, "udp", 1, { v: "x".repeat(3000) }));
  await until("not had over the link", () => got === 1);
  assert.equal(a.deepest(), 1, "a was called from within itself");
  assert.equal(b.deepest(), 1, "b was called from within itself");
  assert.equal(failed, undefined, "a node stopped");
  w.stop(), ca.close(), cb.close();
  await Promise.all([a.node.close(), b.node.close()]);
}

// What the node calls that throws is never thrown through it: whoever it says things to throwing, UDP that cannot say
// what addresses the machine has, or says something of them that is none, or a WebSocket that cannot be written to.
{
  let threw = 0;
  const loopback = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  for (const interfaces of [
    () => {
      throw new Error("no interfaces to be had");
    },
    () => [{ ip: Uint8Array.of(127, 0, 0, 1) }, { ip: loopback, broadcast: new Uint8Array(16) }, { ip: new Uint8Array(4096) }],
  ]) {
    const datagrams = { port: 40061, listen() {}, send() {}, interfaces, close() {} };
    const log = () => {
      threw++;
      throw new Error("whoever is told cannot be");
    };
    const node = await Node.open({ module, volume: new MemoryVolume(), datagrams, log: log as NodeOptions["log"] });
    let failed: Error | undefined;
    node.onFailure = (e) => (failed = e);
    node.create();
    const c = new Client({ connect: node.connect });
    while (!c.may(1, "write")) await wait(1);
    await c.write(1, (change) => change.insert({}, "x", 1, {}));
    await wait(300);
    assert.equal(failed, undefined, `the node stopped: ${failed?.message}`);
    c.close();
    await node.close();
  }
  assert(threw > 0, "nothing was said");
  const { made, WebSocket } = fakes({
    send: () => {
      throw new DOMException("cannot be written to", "InvalidStateError");
    },
  });
  const node = await Node.open({ module, volume: new MemoryVolume(), log: () => {}, WebSocket });
  let failed: Error | undefined;
  node.onFailure = (e) => (failed = e);
  node.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" });
  await until("a WebSocket that could not be written to was not let go of, and dialled again", () => made.length >= 2 && made[0].closed);
  assert.equal(failed, undefined, `the node stopped: ${failed?.message}`);
  await node.close();
}

// A log whose length cannot be had is storage failed, as any file that cannot be read: said so, and never taken for an
// empty log, as returning 0 would (the node calls logEnd through guard, which turns the throw into -1).
{
  class Sizeless extends MemoryVolume {
    failing = false;
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f) return f;
      const size = f.size.bind(f);
      f.size = () => {
        if (this.failing) throw new Error("the file cannot be looked at");
        return size();
      };
      return f;
    }
  }
  const volume = new Sizeless();
  volume.openNow = undefined;
  const node = await Node.open({ module, volume, log: () => {} });
  let failed: Error | undefined;
  node.onFailure = (e) => (failed = e);
  node.create();
  volume.failing = true;
  assert.throws(() => node.store.logEnd());
  assert(node.store.failure !== undefined, "storage was not said to have failed");
  await until("the node went on", () => failed !== undefined);
  assert.match(failed!.message, /storage failed/);
  await node.close();
}

// A relay that says its hello and answers pings, and goes no further, its handshake never ended, is let go of once it has
// had as long as one is given to be ready, and dialled again: never asked whether it is there, as it is never ready.
{
  const { made, WebSocket } = fakes({
    send: (ws, data) => {
      if (data === "ping") setTimeout(() => ws.onmessage?.({ data: "pong" }), 1);
    },
  });
  const node = await Node.open({ module, volume: new MemoryVolume(), log: () => {}, WebSocket, keepalive: { idle: 50, wait: 200, handshake: 500 } });
  node.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" });
  const t = performance.now();
  await until("a relay that never ended its handshake was gone on with", () => made.length > 0 && made[0].closed, 3000);
  const took = performance.now() - t;
  assert(took >= 400, `let go of after ${took.toFixed(0)} ms`);
  await until("not dialled again", () => made.length >= 2, 3000);
  assert(!made.some((ws) => ws.sent.includes("ping")), "pinged before it was ready");
  await node.close();
}

// A device linked straight to another, and told nothing for a quarter of an hour and more, takes what comes over the link
// as of now, as it does what comes by a relay: not as of when it last had anything to do, when what the other has written
// since would seem to come from a clock far ahead, and its session would end.
{
  const loopback = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const peers = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  const datagrams = (port: number) => ({
    port,
    listen: (f: (ip: Uint8Array, port: number, data: Uint8Array) => void) => void peers.set(port, f),
    send: (_ip: Uint8Array, to: number, data: Uint8Array) => {
      const f = peers.get(to);
      if (f) queueMicrotask(() => f(loopback, port, data));
      else if (to === 9083) for (const [p, g] of peers) if (p !== port) queueMicrotask(() => g(loopback, port, data));
    },
    interfaces: () => [{ ip: loopback, broadcast: Uint8Array.of(127, 0, 0, 1) }],
    close: () => void peers.delete(port),
  });
  const said: string[] = [];
  const a = await Node.open({ module, volume: new MemoryVolume(), datagrams: datagrams(40071), log: () => {} });
  // b's core given no turn of its own while `idle`, as one with nothing to do has none: what comes over the link it hears.
  let idle = false;
  const Instance = WebAssembly.Instance;
  (WebAssembly as { Instance: unknown }).Instance = function (m: WebAssembly.Module, imports: WebAssembly.Imports) {
    const exports = { ...(new Instance(m, imports).exports as Record<string, (...a: number[]) => number>) };
    const tick = exports.tick;
    exports.tick = () => (idle ? -1 : tick());
    return { exports };
  };
  let b: Node;
  try {
    b = await Node.open({ module, volume: new MemoryVolume(), datagrams: datagrams(40072), log: (_l, text) => void said.push(text) });
  } finally {
    (WebAssembly as { Instance: unknown }).Instance = Instance;
  }
  a.create();
  a.admit(b.key, 1);
  assert(b.adopt(a.store.kept("roster").latest!));
  const ca = new Client({ connect: a.connect }), cb = new Client({ connect: b.connect });
  const T = { v: columns.string(16) };
  let got = 0;
  const w = cb.window({ scope: 1, list: "later", table: T, size: 10 }, (st) => (got = st.rows.length));
  while (!ca.may(1, "write") || !cb.ready) await wait(1);
  await wait(300); // linked
  await b.settled();
  const realNow = Date.now;
  idle = true;
  Date.now = () => realNow() + 20 * 60 * 1000;
  try {
    const from = said.length;
    await ca.write(1, (change) => change.insert(T, "later", 1, { v: "x" }));
    await wait(100); // what it wrote heard by b, which has no turn of its own meanwhile
    idle = false;
    await until("not had over the link", () => got === 1, 3000);
    assert(said.slice(0, from).includes("linked directly"), "never linked");
    const lost = said.slice(from).filter((s) => /linked|clock/.test(s));
    assert.deepEqual(lost, [], "the link went, and was made again, for what came over it seemed to come from a clock far ahead");
  } finally {
    Date.now = realNow;
  }
  w.stop(), ca.close(), cb.close();
  await Promise.all([a.close(), b.close()]);
}

rmSync(TMP, { recursive: true, force: true });
console.log("ok");
