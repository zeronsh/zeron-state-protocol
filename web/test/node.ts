// A device, on its own: what it keeps of itself, what it refuses, and what it does when there is nothing to do.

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

// `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const module = await loadModule();
const TMP = mkdtempSync(join(tmpdir(), "zsp-node-"));

// One that never joined anything closes as well as any.
{
  const node = await Node.open({ volume: new MemoryVolume(), module });
  assert.equal(node.space, undefined);
  assert.equal(node.member, false);
  assert.equal(node.connect(() => {}, () => {}), undefined, "no client before there is a space");
  await node.close();
}

// Its key is its own for good, and so is the space it joins.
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

// Its key kept where it cannot be had whole, as a disk's damage may leave it, or a slot torn: it is the device's all the
// same, and nothing stands in for it. The node does not start, and leaves what is there as it is; it never makes another.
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
  // Both slots damaged; then the one its key was kept in, the other never written, as the first a device keeps.
  assert(was.filter((bytes) => bytes.length > 0).length === 1, "its key was kept once, in one slot");
  for (const damaged of [
    [new Uint8Array(40).fill(7), new Uint8Array(25).fill(9)],
    was.map((bytes) => new Uint8Array(bytes.length).fill(3)), // the one written, the other never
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

// And one kept whole that is not a key, being of the wrong length.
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

// Nonsense, or a roster that is not its space's, does not make a device of a space; and it can join one after.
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

// By a roster alone, and a member at once.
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

// A torn tail of the log that cannot be cut off as the node starts: storage has failed, and the node stops, rather than go
// on writing after what it could not cut off and acknowledging it.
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
  volume.openNow = undefined; // through open, which is watched
  const first = await Node.open({ volume, module, log: () => {} });
  first.create();
  const client = new Client({ connect: first.connect });
  while (!client.may(1, "write")) await new Promise((done) => setTimeout(done, 1));
  await client.write(1, (change) => change.insert({}, "x", 1, {}));
  await client.close();
  await first.close();
  let last: File | undefined; // the last segment written to, of those opened ahead of need too
  for (const name of (await volume.list()).filter((name) => name.endsWith(".log")).sort()) {
    const f = (await volume.open(name, false))!;
    if (f.size() > 0) last?.close(), (last = f);
    else f.close();
  }
  last!.write(new Uint8Array(64).fill(7), last!.size()); // torn, as by a write the power went out in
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

// A segment of the log whose read fails as the node starts: storage has failed, and the node does not start, nor cut the
// log where the failure began. Taken for one of nothing there, as it was, the node started short and cut the log for good.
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
  await client.write(1, (change) => change.insert({}, "x", 1, {})); // durable, in the log past the last checkpoint
  // What is on the disk now, as a process killed leaves it: copied as it is, with nothing checkpointed at a close.
  const volume = new Unreadable();
  volume.openNow = undefined; // through open, which is watched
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
      if (f.size() > 0) all[name] = f.size(); // and not those made ahead of need, empty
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

// And its pages whose read fails as it starts, its headers among them: storage has failed, and the node does not start,
// nor write anything over what is there. Taken for pages not there, as they were, the node started as one never written
// down, its serial 0, and its next checkpoint written over the pages the last one named.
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
  volume.openNow = undefined; // through open, which is watched
  const first = await Node.open({ volume, module, log: () => {} });
  first.create();
  await first.close(); // which writes its pages down, and their header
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

// A segment the node drops, whose file then cannot be removed in the background: storage has failed, and the node stops
// at once, though it is idle, with nothing to make durable that would have found it so: woken by the store, within a turn
// or two, not by whatever timer it had set.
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
  node.store.logDrop(ahead); // as the node drops one it went on from, once a checkpoint has evacuated it
  for (let i = 0; i < 2 && !failure; i++) await new Promise((done) => setImmediate(done));
  assert(failure && /storage failed/.test(failure.message), `it went on: ${failure}`);
  void client.close();
  await node.close();
}

// Once its store has failed, nothing reaches the node's core: no turn of its own, nothing a relay's socket says nor its
// closing, no pong, nothing a client says nor its going, no datagram; and everything asked of it refuses, with what it
// failed of, a pipe asked for being none. So too as soon as the store has failed, before the turn in which the node would
// stop of itself: nobody is told something was done that was not kept.
for (const when of ["in the background", "as it is asked"] as const) {
  const calls: string[] = [];
  let counting = false;
  const Instance = WebAssembly.Instance;
  // The node's core, each call into which is counted while counting.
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
  volume.openNow = undefined; // through open, which is watched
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
  counting = true; // from as the store fails, which is not the core's doing
  if (when === "in the background") {
    node.store.logDrop(ahead);
    for (let i = 0; i < 2 && !failure; i++) await new Promise((done) => setImmediate(done));
    assert(failure, "the node went on");
  } else {
    assert.throws(() => node.store.keep("roster", new Uint8Array(8)), /cannot be written/);
    // And the node yet to have a turn since.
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
  // As the socket would have called them, were they kept.
  onmessage!({ data: new Uint8Array([1, 2, 3]).buffer });
  onmessage!({ data: "pong" });
  onopen!();
  onclose!();
  wire.send(Uint8Array.of(1, 2, 3));
  wire.close();
  heard!(new Uint8Array(16), 1, Uint8Array.of(1));
  await new Promise((done) => setTimeout(done, 20)); // whatever turns, timers and draining it had
  assert.deepEqual(calls, [], `${when}: the core was called after`);
  await node.close();
}

// A scope is named by the number it is, and one the space has: 2^32 is not 0, which is every scope, nor 2^32 + 1 scope 1,
// nor 1.5 scope 1; and a scope the space has not is no scope to admit to or revoke from.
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

// One made an admin, or an owner, may do everywhere what it could, and read and write too.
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

// What it cannot keep of the space, it does not go on without: keys it could not keep would be lost at the next start, and
// with them everything sealed under them, so the change is refused, the node stops, and nothing more is said durable.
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
  volume.openNow = undefined; // through open, which is watched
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

// What a change to the space is kept as is kept in order, its roster and then its keys, and nothing after what could not
// be. A roster that could not be kept is a change not done at all: its keys are not kept either, the change is said to
// have failed, and the next start does not find it done. Keys that could not be kept, after the roster was, lose
// nothing: the next start makes them again of the roster and the keys kept before; the change is done, and said so,
// though storage failed after it and the node stops.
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

// A change to the space during which storage fails, its roster written but its flush failing, may be found done at the next
// start, for what was written of it is read back: so it is said to be Uncertain, never that it failed, for an application
// told it failed may make it again.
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

// And so too after a segment being opened in the background has failed, though the node has yet to have the turn in which
// it would stop: a change asked for then is refused before it is begun, as the node stops at once, or, made, its roster
// written and its flush failing, may be found done at the next start, and is Uncertain: never said plainly to have failed
// and then found done. That storage had failed before does not by itself mean a change was refused.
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
  node.create(); // which writes, and so opens segments ahead, in the volume's own time
  while (volume.waiting === 0) await new Promise((done) => setTimeout(done, 1));
  clearInterval(settling);
  failingOpen = true;
  volume.settle(); // and opening one fails, in the background
  for (let i = 0; i < 10; i++) await Promise.resolve(); // heard by the store, before the node's next turn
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

// A volume whose files of the given name have their flush fail, what was written to them standing, while `failing.on`.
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

// What makes a device of a space, made, joined or adopted, its roster or its space written and its flush failing, may be
// found done at the next start: it is said to be Uncertain, never that it failed, nor that the roster was not taken. And a
// roster adopted in a space so, the same.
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
  a.admit(c.key, 1); // a roster newer than b has
  failing.on = true;
  assert.throws(() => b.adopt(a.store.kept("roster").latest!), uncertain, "a roster adopted as its flush failed said plainly not to have been taken");
  for (const n of [a, b, c]) await n.close().catch(() => {});
}

// But a change asked of a node whose storage had failed before is refused before anything of it is written: plainly failed.
{
  const { volume, failing } = flushFailing(/^roster\./);
  const node = await Node.open({ volume, module, log: () => {} });
  node.create();
  failing.on = true;
  assert.throws(() => node.scope(), uncertain); // failing as it is made
  assert.throws(() => node.scope(), (e) => e instanceof Error && !(e instanceof Uncertain), "refused, storage having failed before, and said to be Uncertain");
  await node.close().catch(() => {});
}

// A change to the space whose roster was kept is done, though storage failed after: what is said of it is what the next
// start finds.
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

// A space whose first roster could not be kept is not this device's: it may make another, rather than be of one it can
// never be a member of.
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
  const settled = await Promise.race([node.settled().then(() => "settled"), new Promise((done) => setTimeout(() => done("waiting"), 500))]);
  assert.equal(settled, "settled", "a node that has stopped is never settled");
  failing = false;
  const again = await Node.open({ volume, module, log: () => {} });
  assert.equal(again.space, undefined, "the device is of a space whose roster it never kept");
  assert.match(again.create(), /^[0-9a-f]{64}$/);
  assert(again.member);
  await again.close();
  // And so for a space adopted by its roster alone.
  const owner = join(TMP, "unkept-owner");
  const sid = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  const fresh = new Failing();
  fresh.openNow = undefined;
  const adopting = await Node.open({ volume: fresh, module, log: () => {} });
  execFileSync(BIN, ["admit", owner, adopting.key, "1"]);
  failing = true;
  // Uncertain, for what of it was written may yet be read back: here, nothing was.
  assert.throws(() => adopting.adopt(readFileSync(join(owner, sid, "roster"))), uncertain);
  assert.equal(adopting.space, undefined, "it says it is of a space whose roster it never kept");
  failing = false;
  const later = await Node.open({ volume: fresh, module, log: () => {} });
  assert.equal(later.space, undefined);
  assert(later.adopt(readFileSync(join(owner, sid, "roster"))));
  assert.equal(later.space, sid);
  await later.close();
}

// And it says so at once, though files are still being opened, which a full disk may keep from ever being done: it lets
// go of what it has open, and what is opened after is let go of as it comes.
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
  node.create(); // which writes, and so opens segments ahead, in the volume's own time
  while (volume.waiting === 0) await new Promise((done) => setTimeout(done, 1));
  clearInterval(settling); // and now nothing more is opened
  failing = true;
  assert.throws(() => node.scope(true), /storage has failed/);
  await new Promise((done) => setTimeout(done, 100));
  assert(failure, "it waited for files being opened to say it had stopped");
  // But whoever would open the store next must wait for them, or find them held: it is closed, as its worker waits for
  // before it lets go of the store's lock, only once they are had, and closed as they come.
  let closed = false;
  void node.close().then(() => (closed = true));
  await new Promise((done) => setTimeout(done, 20));
  assert(!closed, "said to be closed with files still being opened");
  while (volume.waiting > 0) volume.settle(), await new Promise((done) => setTimeout(done, 1));
  await new Promise((done) => setTimeout(done, 0));
  assert(closed, "not closed once nothing was being opened");
}

// Closed twice, it is closed once, and the second waits for the first: for what is being opened to be, and its files to be
// let go of.
{
  const volume = new MemoryVolume({ slow: true });
  const settling = setInterval(() => volume.settle(), 1);
  const node = await Node.open({ volume, module, log: () => {} });
  clearInterval(settling);
  node.create(); // which writes, and so opens segments ahead, in the volume's own time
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

// One client of a device that begins to look while another of its clients is typing sees what was typed before it
// looked, and the rest as it is typed: not once the piece is sealed, a second after it began; though it is sent more
// first than its pipe takes at once of live text.
{
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  node.create();
  const writer = new Client({ connect: node.connect }), reader = new Client({ connect: node.connect });
  while (!writer.may(1, "write") || !reader.may(1, "read")) await new Promise((done) => setTimeout(done, 1));
  // Clients in Node keep time by setTimeout, which nothing holds back here: they take no share of a page's timer worker.
  assert.deepEqual(timerInternals(), { worker: false, broken: false, users: 0, pending: 0 });
  const Note = { body: columns.text(17), more: columns.string(18) };
  let id = "";
  // Behind more than a pipe takes at once of live text: the reader is sent all of these first.
  await writer.write(1, (change) => {
    for (let i = 0; i < 40; i++) change.insert(Note, "late", i, { more: "x".repeat(512) });
  });
  await writer.write(1, (change) => (id = change.insert(Note, "late", 100, {})));
  const editor = writer.text(id, Note.body);
  editor.append("typed before it looked");
  await new Promise((done) => setTimeout(done, 200));
  let shown: string | undefined;
  // Shown within 500 ms of looking past how late a timer beside it went off at worst, where once sealed it would be some
  // 800 ms after: what the reader is sent first, and the rest, take turns of a loop a loaded machine makes late.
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

// A relay that cannot even be dialled, as a ws:// one from an https:// page cannot, is tried again soon, as any is.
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
  await new Promise((done) => setTimeout(done, 1500));
  assert(dials >= 3, `dialled ${dials} times in a second and a half`);
  await node.close();
}

// Nothing is said in text by a relay but "pong": one that says anything else is not gone on with, but dialled again.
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
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {}, WebSocket: Chatty as unknown as typeof WebSocket });
  node.join("ab".repeat(32), { key: "cd".repeat(32), url: "ws://127.0.0.1:1" });
  await new Promise((done) => setTimeout(done, 1000));
  assert(dials >= 2, `a relay that chatted in text was gone on with: dialled ${dials} times`);
  await node.close();
}

// A partial replica with nothing to do but, in a month, let go of what it no longer watches sets no timer for longer than
// a timer can be set for: one that is goes off at once, and again, and again.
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

// A pipe waiting for room is given its turn after whatever else is waiting, and that holds nothing else back: not when
// a timer would take a minute to go off, as a browser makes one take in a tab hidden for long, nor four milliseconds, as
// it makes one set from another take. A client that comes meanwhile is answered at once.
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
    // More than a pipe takes at once is on its way to the reader, which waits its turn for the rest: another comes now.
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
  // At once: within a second of asking, past how late a timer beside it went off at worst, where a turn waited for by a
  // timer held back would be a minute.
  assert(answered >= 0, "a client that came while another waited for room was not answered at all");
  assert(answered - lateness < 1000, `a client that came while another waited for room was answered after ${answered.toFixed(0)} ms, a timer beside it ${lateness.toFixed(0)} ms late at worst`);
  assert.equal(held, 0, "a turn was waited for by a timer");
  w.stop();
  reader.close();
  late.close();
  writer.close();
  await node.close();
}

// A credential given as the old one expires, the relay dialled and its handshake not yet ended: it is not dialled again,
// nor what was dialled cut short, for what was dialled presents the new one once its handshake ends. (See also
// test/credential.ts.)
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
      setTimeout(() => ((this.readyState = 1), this.onopen?.()), 1); // and then says nothing, as one judging a credential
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

// What it keeps is said in days and bytes, of none or more.
for (const keep of [{ days: -1 }, { bytes: -5 }, { days: NaN }, { bytes: Infinity }, { days: 1e15 }, { bytes: 2 ** 60 }]) {
  await assert.rejects(Node.open({ volume: new MemoryVolume(), module, full: false, keep, log: () => {} }), RangeError);
}

// A browser's device, closed twice, or twice at once, is closed once: its node stopped before its worker goes, and neither
// close waits for ever. (With a worker of nothing but what the device says to it.)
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
    const over = await Promise.race([both.then(() => "closed"), new Promise((done) => setTimeout(() => done("waiting"), 500))]);
    assert.equal(over, "closed");
    assert.equal(await Promise.race([device.close().then(() => "closed"), new Promise((done) => setTimeout(() => done("waiting"), 500))]), "closed");
    assert.equal(closes, 1);
  } finally {
    (globalThis as { Worker?: unknown }).Worker = was;
  }
}

// A node that cannot be opened lets go of what it opened, and of the UDP it was given: a file left open would hold the
// store against the next to open it, as a browser's are held.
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

// One client that throws at what it is told does not keep the node's clients from being told the rest of theirs, itself
// included; and what it threw is thrown, once all are told.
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
  // It throws once, at the first piece of a row bigger than the node sends at once: the rest is sent it in the same turn.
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

// What a link straight to another device has to say once what it acknowledges is durable is said then: not when something
// else next happens, which may be never.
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
      else if (to === 9083) for (const [p, g] of peers) if (p !== port) queueMicrotask(() => g(loopback, port, data)); // a beacon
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
  await new Promise((done) => setTimeout(done, 300)); // linked
  await ca.write(1, (change) => change.insert(T, "udp", 1, { v: "x".repeat(3000) })); // more than a packet
  for (let i = 0; i < 200 && got === 0; i++) await new Promise((done) => setTimeout(done, 5));
  assert.equal(got, 1, "not had over the link");
  await new Promise((done) => setTimeout(done, 400));
  const before = fromB.length;
  b.connect(() => {}, () => {})!.close(); // something else happens on b, which says nothing over the link of itself
  await new Promise((done) => setTimeout(done, 100));
  assert.equal(fromB.length, before, `${fromB.length - before} packets were waiting to be said until something else happened`);
  w.stop(), ca.close(), cb.close();
  await a.close();
  await b.close();
}

// A UDP send that throws, as Node's does for a port of 0 that a peer may say it is at, is a packet lost: not a node stopped,
// nor one left in the midst of a tick, never settled again. And UDP refuses what it is told that is no address, before it
// binds anything.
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
  await new Promise((done) => setTimeout(done, 300)); // beacons heard, and answered, by a send that throws
  assert(thrown > 0, "b never sent");
  assert.equal(failed, undefined, "a send that threw stopped the node");
  await cb.write(1, (change) => change.insert({}, "x", 1, {}));
  const settled = await Promise.race([b.settled().then(() => "settled"), new Promise((done) => setTimeout(() => done("waiting"), 1000))]);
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

// A STUN request is answered only if it is as large as the answer, and each sender only so often; and by IPv6 only from
// an address told of (SPEC.md §14), which the node has bound (bind6) and names as the source of each packet: never one
// made from a card's hardware address, nor one the system says nothing of, nor any where Datagrams cannot bind. Every
// interface is looked at, however many there are.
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
  // The answers sent back, each as its size and the address it was sent from; and what was bound, last.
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
  let took = 0; // ms, that the requests took to hear
  const v4 = [{ ip: loopback, broadcast: Uint8Array.of(127, 0, 0, 1) }];
  assert.deepEqual((await answers(v4, loopback, [ask(20), ask(31)])).sent, [], "a request smaller than its answer was answered");
  assert.deepEqual((await answers(v4, loopback, [ask(44)])).sent, ["32 none"]);
  // 32 at once, and one more each 31.25 ms they took.
  const flood = (await answers(v4, loopback, Array.from({ length: 200 }, () => ask(44)))).sent.length;
  assert(flood >= 32 && flood <= 33 + took / 31.25, `a flood from one sender, not held: ${flood} answered in ${took} ms`);
  const both = await answers([...v4, { ip: temp, v6: state(true) }, { ip: eui, v6: state(false) }], peer, [ask(43), ask(44)]);
  assert.deepEqual(both, { sent: [`44 ${hex(temp)}`], bound: [hex(temp)] }, "not answered from the temporary address alone");
  assert.deepEqual(await answers([...v4, { ip: eui, v6: state(false) }], peer, [ask(44)]), { sent: [], bound: [] }, "sent by IPv6 from a hardware address");
  assert.deepEqual(await answers([...v4, { ip: temp }], peer, [ask(44)]), { sent: [], bound: [] }, "sent by IPv6 where the system said nothing of its address");
  assert.deepEqual((await answers([...v4, { ip: temp, v6: state(true) }], peer, [ask(44)], false)).sent, [], "sent by IPv6 where nothing could be bound");
  // Answered from where it was asked (RFC 8489), not from the address nearest the asker.
  const ula = v6("fd12:3456:789a:1:a1b2:c3d4:e5f6:789");
  const at = await answers([...v4, { ip: temp, v6: state(true) }, { ip: ula, v6: state(false) }], peer, [ask(44)], true, ula);
  assert.deepEqual(at.sent, [`44 ${hex(ula)}`], "not answered from the address it was asked at");
  // Past the 64 a first look has room for: the temporary address is still found, and bound.
  const many = Array.from({ length: 70 }, (_, k) => ({ ip: Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 10, 0, 0, k + 1) }));
  assert.deepEqual(await answers([...many, { ip: eui, v6: state(false) }, { ip: temp, v6: state(true) }], peer, [ask(44)]), { sent: [`44 ${hex(temp)}`], bound: [hex(temp)] }, "an interface past the 64th was not looked at");
}

// What a device tells another of itself through a relay: an IPv6 address only where it has it bound, and so sends from
// it (Datagrams.bind6); a Datagrams without bind6 has none told of. The other knocks on all it is told of, by UDP that
// carries what goes to a port of theirs between them, at whatever address: which IPv6 address it knocks on is what it
// was told of.
{
  const relay = spawn(BIN, ["serve", join(TMP, "told-relay"), "--listen=127.0.0.1:0", "--no-udp"], { stdio: ["ignore", "pipe", "ignore"] });
  const [key, address] = await new Promise<string[]>((done) => relay.stdout.once("data", (d) => done(/(\w{64}) listening on ws:\/\/(\S+)/.exec(String(d))!.slice(1))));
  const url = "ws://127.0.0.1:" + address.split(":")[1];
  const owner = join(TMP, "told-owner");
  const sid = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  execFileSync(BIN, ["relay", owner, key, url]);
  // The owner's device, there to hand the relay the roster that admits the two.
  const ownerNode = spawn(BIN, ["run", owner, "--listen=127.0.0.1:0", "--no-udp"], { stdio: ["ignore", "pipe", "ignore"] });
  await new Promise((done) => ownerNode.stdout.once("data", done));
  const loopback = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const temp = Uint8Array.of(0x20, 0x01, 0x0d, 0xb8, 0, 1, 0, 2, 0x5a, 0x1e, 0x77, 0xc2, 0xd0, 0x0b, 0x3e, 0x41);
  const state = { temporary: true, deprecated: false, tentative: false, duplicate: false };
  const knockedOn = async (binds: boolean) => {
    const hear = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
    const toA: string[] = []; // where b sent, as 32 hex digits and a port
    // What a sends goes nowhere: so b learns of a only by what a tells of itself, and knocks on all of it, answered or
    // not, rather than having a link already by a's knock.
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
    // b has an IPv6 address of its own to knock from, bound.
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
    await ca.write(1, (change) => change.insert({}, "x", 1, {})); // something to say: worth a direct path
    await cb.write(1, (change) => change.insert({}, "y", 1, {}));
    // Its knocks on a's IPv4 address, which a tells of with the rest, all at once: the rest are knocked on with it.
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

// A device in Node whose node could not be compiled tries again the next time, rather than failing for ever; and one that
// cannot be opened leaves no socket open.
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

// A browser's device whose worker cannot open it lets go of the worker, which would hold whatever it had of the store.
{
  let terminated = false;
  class Failing {
    onmessage: ((e: { data: unknown }) => void) | null = null;
    onerror: unknown = null;
    // As a worker does: what it was asked answered, and then that it failed.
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

// A device revoked is answered no more over UDP, however well it was known: once the link it had is gone, it says where it
// is, or knocks, and is told nothing, nor learns of any roster after it.
{
  const owner = join(TMP, "revoking-owner");
  const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  // Two ports on one network of nothing: broadcasts reach the other, and the test sees what goes where.
  const ip = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const hear = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  const sent: { from: number; to: number; type: number }[] = [];
  let toB = 0; // when a last sent b anything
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
  // Gone, as a process is, before it is revoked: so that it is told nothing then, on the session it had.
  await b.close();
  execFileSync(BIN, ["revoke", owner, b.key]);
  const c = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  execFileSync(BIN, ["admit", owner, c.key, "1"]);
  execFileSync(BIN, ["subject", owner, c.key, "after b"]);
  assert(a.adopt(readFileSync(join(owner, space, "roster"))));
  // What its session there says as it ends goes unanswered, and the link with it, in LINK_DEAD: after which a probes no
  // more, as it would at least every PROBE_MOST while it had it.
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

// A device whose process went without a word, and started again elsewhere, is found again soon by the beacon it says as it
// starts, though the link to where it was has not yet been given up: as zspd finds it (host's peer_suspect), the link is
// asked after, and when nothing answers, the device is sought where the beacon says. Else it was found only once the dead
// link was given up, 14 s on, if a beacon came after that, which none does.
{
  const owner = join(TMP, "again-owner");
  const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  const ip = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const hear = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  const muted = new Set<number>(); // a process gone: nothing it sends goes, nothing comes to it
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
  // Once a's own beacons are over (at once, then 0.3, 1.2 and 4.8 s apart), which b would hear and dial by.
  await new Promise((done) => setTimeout(done, Math.max(0, opened + 7000 - Date.now())));
  muted.add(40012);
  await b.close();
  // Before the old link is given up, 14 s on: within 9 s, past how late a timer beside it went off at worst. Waited for
  // past that, for the bound is what is asserted after; and else never, as no beacon comes after.
  const control = ticker();
  const start = performance.now();
  const again = await Node.open({ volume: kept, module, datagrams: datagrams(40013), log: () => {} });
  await until("a links to b where it is now", () => sent.some((p) => p.from === 40011 && p.to === 40013 && p.type === 0x43), 30_000);
  const took = performance.now() - start;
  const late = control.stop();
  assert(took - late < 9000, `a linked to b where it is now ${took.toFixed(0)} ms on, a timer beside it ${late.toFixed(0)} ms late at worst: once the old link was given up`);
  await Promise.all([a.close(), again.close()]);
}

// A member that says it is at port 0, or anywhere that is nobody, is sent nothing there: it is knocked for only where it
// could be.
{
  const owner = join(TMP, "nowhere-owner");
  const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
  const ip = Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1);
  const hear = new Map<number, (ip: Uint8Array, port: number, data: Uint8Array) => void>();
  const sent: number[] = []; // ports a sent to
  // b says it is at port 0, and the network of nothing carries what it says from 40002.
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
  // a dials, being the lesser key: so that, hearing b, it knocks where b says it is.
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

// While the way to the relay is full, what a link it carries would send waits in the link, unsent: not handed on to be
// dropped, which the link would take for the path's congestion and send again. Not one packet of a burst sent while the
// WebSocket says it is full is dropped by the node. (What either burst costs on the wire is no measure of that: a link
// whose acknowledgements are late, as a busy machine's are, may send a packet again, with or without anything held.)
{
  const { spawn } = await import("node:child_process");
  const relay = spawn(BIN, ["serve", join(TMP, "full-relay"), "--listen=127.0.0.1:0", "--no-udp"], { stdio: ["ignore", "pipe", "ignore"] });
  try {
    const said: string = await new Promise((done) => relay.stdout!.once("data", (d) => done(String(d))));
    const [, key, address] = said.match(/(\w{64}) listening on ws:\/\/(\S+)/)!;
    let full = false;
    let wire = 0;
    // A WebSocket that says it is full while told to, and counts what is sent on it.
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
      const want = got + 2 * 50 * chunk.length; // more than a relay queues for a session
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

// A relay that turns this device away, as one does a device whose clock is far ahead of its own, is asked again ever
// less often: not every quarter of a second for as long as it says no, its session having been ready first.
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
    Date.now = () => realNow() + 20 * 60 * 1000; // a quarter of an hour and more ahead of the relay's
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
    // 200, 400, 800 ms apart and more, with up to half again of each: four at most in 2.8 s, where it was eleven.
    assert(dials >= 1 && dials <= 5, `the relay was dialled ${dials} times in 2.8 s`);
  } finally {
    Date.now = realNow;
    relay.kill("SIGKILL");
  }
}

// What a node sends is only ever where one peer could be. A beacon is answered where it says its device is, from the
// address it came from, not at that address's port, which may be anyone's, as the shared port beacons are said from
// is; nothing from port 0 or nobody is answered at all, a beacon nor a request for this machine's outside address; and
// beacons go to everyone only by what may broadcast, never by what packets for peers go by.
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
  // The one with the lesser key dials; the other answers a beacon with its own, so that the first knows to.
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
  answer(loopback, 50000, beacon.data); // from a port that may be anyone's, saying it is at sayerPort
  answer(loopback, 0, beacon.data);
  await wait(300);
  assert(!out.some((p) => p.to === 50000 || p.to === 0), `answered where a beacon came from, not where it said: ${out.map((p) => p.to)}`);
  assert(out.some((p) => p.to === sayerPort && p.type === 0x44), "a beacon went unanswered");
  // As large as the answer, as a device's own are (SPEC.md §14): the header, and a SOFTWARE attribute of 20 spaces.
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

// A client's right to write in one scope ends as it writes there and in another, the two crossing the new roster: only what
// it wrote in that scope is lost, and said to be. The node refuses no more than that, and the client neither gives up on
// what it wrote elsewhere nor stops dialling.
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
  owner.revoke(node.key, 1); // as both are on their way
  assert(node.adopt(roster()));
  await other; // delivered, after the other was refused, or not: the node refusing the client would leave it waiting
  assert.deepEqual(errors, [], "the node refused the client");
  assert(client.ready && !one, `ready ${client.ready}, delivered ${one}`);
  assert(!client.may(1, "write") && client.may(two, "write"));
  await client.write(two, (change) => change.insert({}, "x", 2, {})); // and goes on
  await assert.rejects(client.close(), /no longer write/);
  await Promise.all([node.close(), owner.close()]);
}

// What a client wrote that its node refused, its right having ended as it came, a set over a row, a row inserted and a row
// deleted, is taken back from the window it shows, which comes to show what the node holds: whether the node refuses them
// in its Ack, the roster changed before its turn took them, or the client hears of the change before it says them, and
// says none of them. What it wrote elsewhere is delivered.
for (const when of ["refused in the Ack", "heard before they are said"] as const) {
  const owner = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  owner.create();
  const one = owner.scope(true), two = owner.scope();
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
  const downgrade = () => (owner.admit(node.key, one, { write: false, call: true }), assert(node.adopt(roster())));
  if (when === "heard before they are said") downgrade(); // which the node tells the client in its turn, before the client's
  void client.write(one, (change) => {
    change.set(r1, Item, { title: "GHOST-MUTATION" });
    change.insert(Item, "x", 3, { title: "PHANTOM-INSERT" });
    change.delete(r2);
  });
  if (when === "refused in the Ack") downgrade(); // before the client's turn says them: the node refuses them as they come
  const other = client.write(two, (change) => change.insert(Item, "y", 1, { title: "elsewhere" }));
  await other;
  const deadline = setTimeout(() => assert.fail(`${when}: the window shows ${JSON.stringify(shown)}`), 5000);
  await showing(["real-1", "alive-2"]);
  clearTimeout(deadline);
  assert(client.ready && !client.may(one, "write"));
  await assert.rejects(client.close(), /no longer write/);
  await Promise.all([node.close(), owner.close()]);
}

// And so is it taken back from what a question shows: asked again, as the node has it, the rows it was shown already are
// sent again, not taken to be held as they were, so that they come to show what the node holds rather than nothing: by
// one question, or two that show the same rows, each of which is ended before either is asked again.
for (const questions of [1, 2]) {
  const owner = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  owner.create();
  const one = owner.scope(true);
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  owner.admit(node.key, one);
  const roster = () => owner.store.kept("roster").latest!;
  assert(node.adopt(roster()));
  // What the client says comes to the node a frame at a time, the node having a turn between each, as frames that come
  // apart over a network may: else all it said at once would be taken in at once.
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
  const told: string[] = []; // all they were shown, in turn
  for (let q = 0; q < questions; q++) {
    client.ask({ scope: one, table: Item, where: where.inList("x"), limit: 10 + q }, (a) => {
      if (a.status !== "ready") return;
      told.push((shown[q] = a.rows.map((r) => String(r.title)).sort().join(",")));
      changed();
    });
  }
  const all = (want: string) => shown.length === questions && shown.every((x) => x === want);
  while (!all("alive-2,real-1")) await new Promise<void>((done) => (changed = done));
  void client.write(one, (change) => {
    change.set(r1, Item, { title: "GHOST-MUTATION" });
    change.delete(r2);
  });
  owner.admit(node.key, one, { write: false, call: true }); // before the client says them: the node refuses them
  assert(node.adopt(roster()));
  const from = told.length;
  const deadline = setTimeout(() => assert.fail(`${questions}: the questions were shown ${JSON.stringify(told.slice(from))}`), 5000);
  while (told.length < from + questions || !all("alive-2,real-1")) await new Promise<void>((done) => (changed = done));
  clearTimeout(deadline);
  await assert.rejects(client.close(), /no longer write/);
  await Promise.all([node.close(), owner.close()]);
}

// Where a relay keeps a space, a proxy's query staying at the end.
assert.equal(spaceUrl("wss://relay.example/", "ab"), "wss://relay.example/ab");
assert.equal(spaceUrl("wss://relay.example/zsp?key=1", "ab"), "wss://relay.example/zsp/ab?key=1");

rmSync(TMP, { recursive: true, force: true });
// A client serves as many methods as a node lets it, 256: all are taken, and the client is not refused, as a 257th would
// have it be, and every time it dialled again for good; the 257th is refused here, at once. A call to the last answers.
{
  const node = await Node.open({ volume: new MemoryVolume(), module, log: () => {} });
  node.create();
  const client = new Client({ connect: node.connect });
  while (!client.may(1, "write")) await new Promise((done) => setTimeout(done, 1));
  for (let i = 0; i < 256; i++) client.serve(1, `m${i}`, (call, data) => (call.send(data), call.finish()));
  assert.throws(() => client.serve(1, "m256", () => {}), /256 methods at most/);
  await client.write(1, (change) => change.insert({}, "x", 1, {})); // acknowledged: the node took every offer
  const echoed = await client.request(node.id, 1, "m255", "echo");
  assert.equal(new TextDecoder().decode(echoed), "echo");
  await client.close();
  await node.close();
}

console.log("ok");
