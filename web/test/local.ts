// A device's local space, in Node: what is written there is kept, across the device's closing and opening again, and
// never leaves the device, whatever space the device is of; and, idle, it wakes nothing. `node test/local.ts`

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import dgram from "node:dgram";
import { existsSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { Client, columns, type State } from "../src/client.ts";
import { open } from "../src/nodejs.ts";
import { LOCAL_MARK, localNodeOf, Node } from "../src/node.ts";
import { NodeVolume } from "../src/volume-node.ts";
import { loadModule } from "../src/wasm.ts";
import { BIN, cleanUp, eventually, node, relayKeeps, TMP, zspd } from "./procs.ts";

// `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const Ui = { panel: columns.string(16), width: columns.number(17) };
const Bytes = { v: columns.bytes(16) };
const sleep = (ms: number) => new Promise((done) => setTimeout(done, ms));
// What a directory holds, file by file, but for a directory's lock.
const files = (dir: string) =>
  Object.fromEntries(
    readdirSync(dir)
      .filter((n) => !n.startsWith("."))
      .sort()
      .map((n) => [n, createHash("sha256").update(readFileSync(join(dir, n))).digest("hex")]),
  );
const quiet = () => {}; // what a node says, unheard

async function writable(c: Client, what: string): Promise<void> {
  await eventually(what, () => c.may(1, "write"));
}

// The rows of a list of scope 1, once the window on it is ready.
async function rows(c: Client, list: string): Promise<{ panel?: string; width?: number }[]> {
  let st: State<typeof Ui> | undefined;
  const w = c.window({ scope: 1, list, table: Ui, size: 100 }, (s) => (st = s));
  await eventually(`${list} shows`, () => st?.status === "ready");
  w.stop();
  return st!.rows.map((r) => ({ panel: r.panel, width: r.width }));
}

// Runs f with the global WebSocket one that fails as it is made, saying each URL it was asked for: what is given no
// WebSocket of its own, as a local space's node never is, dials nothing that is not seen.
async function forbidSockets(f: (made: string[]) => Promise<void>): Promise<void> {
  const made: string[] = [];
  const Global = globalThis.WebSocket;
  globalThis.WebSocket = class {
    constructor(url: string | URL) {
      made.push(String(url));
      throw new Error(`a WebSocket was made to ${url}, as nothing here may`);
    }
  } as unknown as typeof WebSocket;
  try {
    await f(made);
  } finally {
    globalThis.WebSocket = Global;
  }
}

const sizeOf = (data: unknown): number =>
  typeof data === "string" ? data.length : ArrayBuffer.isView(data) || data instanceof ArrayBuffer ? data.byteLength : data instanceof Blob ? data.size : 0;

// What it can show: that a local space's node makes no WebSocket and binds no UDP port (any it made would fail the test,
// or be counted); that no WebSocket the devices' own nodes make is for a local space, by its URL, the one part of what
// goes out that is plain; and that writing a MiB in local spaces sends next to nothing from the devices, on WebSockets
// and UDP alike. What it cannot: say what an encrypted frame or datagram holds. A local space's id or rows sealed in one,
// as a device's own node would seal anything it was given, would look like any other; that the device's node is never
// given them is what the bytes counted, and every other test here, stand for.
async function neverLeaves(udp: boolean): Promise<void> {
  const at = (name: string) => join(TMP, `nl-${udp ? "udp" : "ws"}-${name}`);
  // What the devices' own nodes send, on the WebSockets they are given, and where to; and every datagram, and port bound.
  const urls: string[] = [];
  let bytes = 0;
  const Given = class extends globalThis.WebSocket {
    constructor(url: string | URL, protocols?: string | string[]) {
      super(url, protocols);
      urls.push(String(url));
    }
    override send(data: Parameters<WebSocket["send"]>[0]): void {
      bytes += sizeOf(data);
      super.send(data);
    }
  } as typeof WebSocket;
  let datagrams = 0;
  let bound = 0;
  const { send, bind } = dgram.Socket.prototype;
  dgram.Socket.prototype.send = function (this: dgram.Socket, msg: unknown, ...rest: unknown[]) {
    datagrams++;
    for (const m of Array.isArray(msg) ? msg : [msg]) bytes += sizeOf(m);
    return (send as (...a: unknown[]) => void).call(this, msg, ...rest);
  } as typeof send;
  dgram.Socket.prototype.bind = function (this: dgram.Socket, ...args: unknown[]) {
    bound++;
    return (bind as (...a: unknown[]) => dgram.Socket).apply(this, args);
  } as typeof bind;
  try {
    await forbidSockets(async (made) => {
      const relay = await node("serve", at("relay"));
      const owner = at("owner");
      const sid = zspd("create", owner);
      zspd("relay", owner, relay.key, relay.url);
      const owning = await node("run", owner);
      await relayKeeps(relay, sid);
      const options = { udp: udp ? {} : (false as const), log: quiet, WebSocket: Given };
      const a = await open({ dir: at("a"), ...options });
      const b = await open({ dir: at("b"), ...options });
      for (const d of [a, b]) {
        zspd("admit", owner, d.key, "1");
        await d.join(sid, relay);
      }
      const [ca, cb] = [a.client(), b.client()];
      for (const c of [ca, cb]) await writable(c, "every client of the shared space may write");
      const boundBefore = bound;
      const [la, lb] = [a.local(), b.local()];
      for (const c of [la, lb]) await writable(c, "every client of a local space may write");
      // What they share goes from one to the other, through the relay.
      await ca.write(1, (ch) => ch.insert(Ui, "shared", 1, { panel: "both" }));
      await eventually("b has what a wrote in the space they share", async () => (await rows(cb, "shared")).length === 1);
      const [na, nb] = [await localNodeOf(a), await localNodeOf(b)];
      const spaces = [na.space!, nb.space!];
      assert(!spaces.includes(sid) && spaces[0] !== spaces[1], "a local space is the shared one, or the other's");
      // Told of a relay, or anyone, a local space's node refuses.
      for (const n of [na, nb]) {
        assert.throws(() => n.relay(relay.key, relay.url), /never joined, adopted, governed or given a relay/);
        assert.throws(() => n.admit(a.key === n.key ? b.key : a.key, 1), /governed/);
      }
      // Quiet first: whatever the shared space still had to say, it has said.
      await sleep(500);
      const before = bytes;
      const MB = 1 << 20;
      for (let i = 0; i < 16; i++) await la.write(1, (ch) => ch.insert(Bytes, "a's own", i, { v: crypto.getRandomValues(new Uint8Array(MB / 16)) }));
      await lb.write(1, (ch) => ch.insert(Ui, "b's own", 1, { panel: "b's" }));
      await sleep(udp ? 3000 : 1000); // beacons and all
      const sent = bytes - before;
      assert(sent < 16 << 10, `${sent} bytes were sent, on WebSockets and UDP, as a MiB was written in local spaces`);
      assert.deepEqual(made, [], "a WebSocket was made but by a device's own node");
      assert.equal(bound, boundBefore, "a local space bound a UDP port");
      if (udp) assert(datagrams > 0, "nothing was sent over UDP: the beacons were not looked at");
      for (const url of urls) for (const s of spaces) assert(!url.includes(s), `a WebSocket was made for a local space: ${url}`);
      // Each has its own, and nothing of the other's.
      assert.deepEqual(await rows(la, "b's own"), []);
      assert.deepEqual(await rows(lb, "a's own"), []);
      assert.deepEqual(await rows(lb, "b's own"), [{ panel: "b's", width: undefined }]);
      // Nor is a local space's anything the shared space's: b sees nothing of it there.
      assert.deepEqual(await rows(cb, "a's own"), []);
      // And what is written in the shared space still goes through, the local spaces beside it: the measure measures.
      const control = bytes;
      await ca.write(1, (ch) => ch.insert(Bytes, "shared", 2, { v: crypto.getRandomValues(new Uint8Array(64 << 10)) }));
      await eventually("b has a's second", async () => (await rows(cb, "shared")).length === 2);
      assert(bytes - control >= 64 << 10, "what is written in the shared space was not sent: the measure measures nothing");
      for (const c of [ca, cb, la, lb]) await c.close();
      await a.close();
      await b.close();
      owning.p.kill();
    });
  } finally {
    dgram.Socket.prototype.send = send;
    dgram.Socket.prototype.bind = bind;
  }
}

const tests: Record<string, () => Promise<void>> = {
  // Of no space, the device has its local space all the same: written to, closed, and opened again, it is all there,
  // shown at once as it was written. Its node is opened only as the first client of it dials, kept in local/ beside the
  // device's own store, and is a space of its own of which the device is the only member.
  async kept_across_opening() {
    const dir = join(TMP, "kept");
    const d = await open({ dir, udp: false, log: quiet });
    assert.equal(d.space, undefined);
    assert(!existsSync(join(dir, "local")), "the local space was opened before anything asked for it");
    const c = d.local();
    await writable(c, "a client of the local space may write");
    let shown: number | undefined;
    const w = c.window({ scope: 1, list: "panels", table: Ui }, (s) => (shown = s.rows[0]?.width));
    await sleep(50);
    const written = c.write(1, (ch) => ch.insert(Ui, "panels", 1, { panel: "left", width: 320 }));
    await eventually("what is written is shown before it is durable", () => shown === 320);
    await written;
    w.stop();
    const n = await localNodeOf(d);
    assert(existsSync(join(dir, "local")), "the local space is not kept in local/");
    assert.notEqual(n.space, undefined);
    assert.equal(n.members().length, 1, "the local space has members besides this device");
    assert(n.members()[0].owner, "the device does not own its local space");
    assert.equal(n.members()[0].key, d.key, "the local space's member is not this device, by its own key");
    assert.equal(n.key, d.key);
    assert.deepEqual(n.relaySessions(), { ready: 0, standing: 0 });
    const space = n.space;
    await c.close();
    await d.close();

    const again = await open({ dir, udp: false, log: quiet });
    const c2 = again.local();
    assert.deepEqual(await rows(c2, "panels"), [{ panel: "left", width: 320 }], "what was written in the local space was not kept");
    assert.equal((await localNodeOf(again)).space, space, "the local space is not the one it was");
    await c2.close();
    await again.close();
  },

  // A client's `local()` is a client of the local space of the device it is of; and a client that asks for a local space,
  // of a node that does not say its session is of one, writes nothing there, and fails, the node's own space untouched.
  async client_local() {
    const d = await open({ dir: join(TMP, "client-local"), udp: false, log: quiet });
    await d.create();
    const c = d.client();
    const l = c.local();
    await writable(l, "a client of the local space, made from the device's, may write");
    await l.write(1, (ch) => ch.insert(Ui, "panels", 1, { panel: "from client" }));
    const [dl, ll] = [d.local(), l.local()];
    assert.deepEqual(await rows(dl, "panels"), [{ panel: "from client", width: undefined }]);
    assert.deepEqual(await rows(ll, "panels"), [{ panel: "from client", width: undefined }], "a local client's local() is not the same space");
    await writable(c, "the device's own client may write");
    assert.deepEqual(await rows(c, "panels"), [], "what was written in the local space is in the device's own");
    // The node's own pipes, which say no local space in their Hello: refused before anything is written.
    let dialled = 0;
    const wrong = new Client({ connect: (receive, closed) => (dialled++, d.node.connect(receive, closed)), local: true, linger: 50 });
    await sleep(500);
    assert(!wrong.ready && !wrong.may(1, "write"), "a client of a local space took a node with none for one");
    assert.throws(() => wrong.write(1, (ch) => ch.insert(Ui, "panels", 2, { panel: "leaked" })));
    assert.equal(dialled, 1, "a client refused a local space dialled again");
    await wrong.close().catch(() => {}); // given up on already, for good
    assert.deepEqual(await rows(c, "panels"), [], "what a local client wrote reached a node with no local space");
    // And the other way: a client of the space a device is of, dialling its local space's node, lets go of it.
    const node = await localNodeOf(d);
    const astray = new Client({ connect: (receive, closed) => node.connect(receive, closed), linger: 50 });
    await sleep(500);
    assert(!astray.ready && !astray.may(1, "write"), "a client of the device's space took its local space's node for one");
    await astray.close().catch(() => {});
    for (const x of [l, dl, ll, c]) await x.close();
    await d.close();
  },

  // A device whose store was made anew, its key with it, and its local space kept: the local space is the old key's, and is
  // refused, said once, naming the directory to remove; nothing of it is changed, and it is not tried again while the
  // device is open; the device's own space goes on as ever.
  async key_changed() {
    const dir = join(TMP, "key-changed");
    const first = await open({ dir, udp: false, log: quiet });
    const c = first.local();
    await writable(c, "a client of the local space may write");
    await c.write(1, (ch) => ch.insert(Ui, "panels", 1, { panel: "the old key's" }));
    await c.close();
    await first.close();
    for (const name of readdirSync(dir)) if (name !== "local") rmSync(join(dir, name), { recursive: true });
    const kept = join(dir, "local");
    const before = files(kept);

    const said: string[] = [];
    const d = await open({ dir, udp: false, log: (level, text) => level === "error" && said.push(text) });
    assert.notEqual(d.key, first.key, "the device's store was made anew with the key it had");
    await assert.rejects(localNodeOf(d), (e: Error) => e.name === "LocalRefused" && e.message.includes(`remove ${kept}`) && /another key/.test(e.message));
    const l = d.local({ linger: 50 });
    await sleep(1500); // dialled, and dialled again
    assert(!l.ready && !l.may(1, "write"), "a client of a refused local space may write");
    await assert.rejects(localNodeOf(d), /another key/);
    assert.equal(said.filter((s) => s.includes(kept)).length, 1, `not said once: ${JSON.stringify(said)}`);
    // The device's own space goes on.
    await d.create();
    const own = d.client();
    await writable(own, "the device's own client may write");
    await own.write(1, (ch) => ch.insert(Ui, "panels", 1, { panel: "its own" }));
    await l.close().catch(() => {});
    await own.close();
    await d.close();
    assert.deepEqual(files(kept), before, "what the refused local space holds was changed");
  },

  // Two devices of a space meet at a relay, and with UDP, link and beacon too. What either writes in its local space reaches
  // neither the relay nor the other: the devices' own nodes are given their WebSockets, and any other made, as a local
  // space's node would make one, fails the test outright; no datagram says a local space's id, and a local space binds no
  // UDP port; governing a local space's node, as giving it a relay, is refused; and the other device, which has a local
  // space of its own, sees none of it. What either writes in the space they share, the other has, as ever.
  async never_leaves() {
    for (const udp of [false, true]) await neverLeaves(udp);
  },

  // The local space's node is never governed, and never dials, whatever its roster names: told of a relay, as the device's
  // own node may be, it refuses; and one in its roster, as a store governed before that was refused would have, it dials
  // not, opened or opened again. Any WebSocket it made would fail the test.
  async never_dials() {
    const dir = join(TMP, "never-dials");
    const relayKey = "ab".repeat(32);
    const url = "ws://127.0.0.1:9/r";
    await forbidSockets(async (made) => {
      const d = await open({ dir, udp: false, log: quiet });
      const c = d.local();
      await writable(c, "a client of the local space may write");
      const n = await localNodeOf(d);
      assert.throws(() => n.relay(relayKey, url), /never joined, adopted, governed or given a relay/);
      assert.throws(() => n.admit("ab".repeat(64), 1), /never joined, adopted, governed or given a relay/);
      assert.throws(() => n.owner("ab".repeat(64)), /never joined, adopted, governed or given a relay/);
      assert.throws(() => n.join("cd".repeat(32), { key: relayKey, url }), /never joined/);
      await sleep(300);
      assert.deepEqual(made, [], "the local space's node made a WebSocket");
      // A relay in its roster all the same: its store opened as a device's own node, by the device's secret, as was
      // possible before governing it was refused, and told of one.
      const secret = d.node.store.kept("device").latest!;
      n.store.keep("device", secret);
      await c.close();
      await d.close();
      const dialled: string[] = [];
      const Dialled = class {
        constructor(u: string) {
          dialled.push(u);
          throw new Error("not dialled here");
        }
      } as unknown as typeof WebSocket;
      const governed = await Node.open({ volume: new NodeVolume(join(dir, "local")), module: await loadModule(), WebSocket: Dialled, log: quiet });
      governed.relay(relayKey, url);
      await eventually("a node of no local space dials the relay its roster names", () => dialled.length > 0);
      await governed.close();
      for (let i = 0; i < 2; i++) {
        const again = await open({ dir, udp: false, log: quiet });
        const l = again.local();
        await writable(l, "a client of the local space may write, opened again");
        await sleep(1500); // a dialler's first try is due at once
        await l.close();
        await again.close();
      }
      assert.deepEqual(made, [], "the local space's node dialled the relay its roster names");
    });
  },

  // Idle, a local space wakes nothing: no timer is set and nothing runs, its client watching it, for as long as it is
  // left so.
  async idle() {
    const d = await open({ dir: join(TMP, "idle"), udp: false, log: quiet });
    const c = d.local();
    await writable(c, "a client of the local space may write");
    const w = c.window({ scope: 1, list: "panels", table: Ui }, () => {});
    await c.write(1, (ch) => ch.insert(Ui, "panels", 1, { panel: "left" }));
    await (await localNodeOf(d)).settled();
    await sleep(500); // whatever the client keeps warm a moment, let go of
    const set = globalThis.setTimeout;
    const immediate = globalThis.setImmediate;
    let woken = 0;
    globalThis.setTimeout = ((f: () => void, ms?: number) => (woken++, set(f, ms))) as typeof setTimeout;
    globalThis.setImmediate = ((f: () => void) => (woken++, immediate(f))) as typeof setImmediate;
    try {
      await new Promise((done) => set(done, 3000));
    } finally {
      globalThis.setTimeout = set;
      globalThis.setImmediate = immediate;
    }
    assert.equal(woken, 0, "timers set, or turns asked for, by an idle local space and its client");
    w.stop();
    await c.close();
    await d.close();
  },

  // A device's local space is kept where another device could be opened, at dir/local: but neither is ever taken for the
  // other. A device there, which may have joined a space and its relays, is not taken for the local space, and is left as
  // it is; nor is a local space opened as a device, which could then be joined to a space and sent to its relays.
  async guarded() {
    const dir = join(TMP, "guarded");
    const squatter = await open({ dir: join(dir, "local"), udp: false, log: quiet });
    await squatter.create();
    await squatter.close();
    const theirs = files(join(dir, "local"));
    const d = await open({ dir, udp: false, log: quiet });
    await assert.rejects(localNodeOf(d), /is not one, and may be a device.s own.*remove /);
    await d.close();
    // Nor, its directory now a device's, is it opened as a device again: it may be a local space, as far as anyone knows.
    await assert.rejects(open({ dir: join(dir, "local"), udp: false, log: quiet }), /is a device's local space, or in a device's directory/);
    assert.deepEqual(files(join(dir, "local")), theirs, "the device kept where a local space would be was changed");

    const other = join(TMP, "guarded-other");
    const e = await open({ dir: other, udp: false, log: quiet });
    const c = e.local();
    await writable(c, "a client of the local space may write");
    await c.close();
    await e.close();
    await assert.rejects(open({ dir: join(other, "local"), udp: false, log: quiet }), /is a device's local space/);
    // And refused, it holds nothing: the device opens it as its local space again.
    const e2 = await open({ dir: other, udp: false, log: quiet });
    assert.notEqual((await localNodeOf(e2)).space, undefined);
    await e2.close();
  },

  // zspd and this package keep their local spaces alike, by one rule, and neither opens the other's as a device: a
  // directory marked as one (LOCAL_MARK, which both write), or in a device's directory of either kind, as every local
  // space is, is refused, whatever is asked there, and nothing in it is changed.
  async either_kind() {
    const refused = (args: string[]) => {
      const p = spawnSync(BIN, args, { encoding: "utf8" });
      assert(p.status !== 0 && p.stderr.includes("is a device's local space"), `zspd ${args.join(" ")}: ${p.status} ${p.stderr}`);
    };
    // zspd, at this package's.
    const w = join(TMP, "either-web");
    const d = await open({ dir: w, udp: false, log: quiet });
    const c = d.local();
    await writable(c, "a client of the local space may write");
    await c.write(1, (ch) => ch.insert(Ui, "panels", 1, { panel: "the web's" }));
    await c.close();
    await d.close();
    const webs = join(w, "local");
    const web = files(webs);
    assert(LOCAL_MARK in web, "this package made a local space it did not mark");
    for (const args of [["create", webs], ["run", webs, "--no-udp", "--listen=127.0.0.1:0"], ["key", webs]]) refused(args);
    assert.deepEqual(files(webs), web, "zspd changed what this package's local space holds");

    // This package, at zspd's: marked, as zspd makes them now; and not, as it made them before, known by its directory.
    const z = join(TMP, "either-zspd");
    zspd("create", z);
    const zs = join(z, "local");
    const native = files(zs);
    assert(LOCAL_MARK in native, "zspd made a local space it did not mark");
    for (const unmarked of [false, true]) {
      if (unmarked) rmSync(join(zs, LOCAL_MARK));
      const before = files(zs);
      await assert.rejects(open({ dir: zs, udp: false, log: quiet }), /is a device's local space, or in a device's directory/);
      assert.deepEqual(files(zs), before, "this package changed what zspd's local space holds");
      if (unmarked) refused(["run", zs, "--no-udp", "--listen=127.0.0.1:0"]); // nor does zspd, by its directory
    }
  },

  // A device opened at dir/local at the very moment dir's local space is, both empty: never both are had. Its parent a
  // device's directory, the device is refused before anything; and were it not, they hold the one directory by the one
  // lock file, and each looks at what is there only holding it.
  async raced() {
    for (let i = 0; i < 5; i++) {
      const dir = join(TMP, `raced-${i}`);
      const d = await open({ dir, udp: false, log: quiet });
      const [asDevice, asLocal] = await Promise.allSettled([open({ dir: join(dir, "local"), udp: false, log: quiet }), localNodeOf(d)]);
      assert(asDevice.status === "rejected" || asLocal.status === "rejected", "a device and a local space were opened in the one directory");
      if (asDevice.status === "fulfilled") await asDevice.value.close();
      await d.close();
      // And after, each is still refused as the other, whichever had it.
      if (asDevice.status === "fulfilled") {
        const again = await open({ dir, udp: false, log: quiet });
        await assert.rejects(localNodeOf(again), /is not one/);
        await again.close();
      } else if (asLocal.status === "fulfilled") {
        await assert.rejects(open({ dir: join(dir, "local"), udp: false, log: quiet }), /is a device's local space/);
      }
    }
  },

  // Closed, the device closes its local space too, and its clients have no node to dial; and the local space's node,
  // failing, is opened again as its client dials again, nothing lost of what was durable.
  async closed_and_failed() {
    const dir = join(TMP, "failed");
    const d = await open({ dir, udp: false, log: quiet });
    const c = d.local({ linger: 50 });
    await writable(c, "a client of the local space may write");
    await c.write(1, (ch) => ch.insert(Ui, "panels", 1, { panel: "kept" }));
    const first = await localNodeOf(d);
    // Its storage fails, as the store says when a file cannot be written: the node stops at its next turn.
    first.store.failure = new Error("the disk cannot be written, as a test says");
    first.store.onSettled?.();
    await eventually("the local space's node stops", async () => {
      try {
        void first.member;
        return false;
      } catch {
        return true;
      }
    });
    await eventually("it is opened anew as its client dials again", async () => (await localNodeOf(d).catch(() => first)) !== first, 20000);
    assert.deepEqual(await rows(c, "panels"), [{ panel: "kept", width: undefined }]);
    await c.close();
    await d.close();
    await assert.rejects(localNodeOf(d), /closed/);
  },
};

try {
  const only = process.argv.slice(2);
  for (const [name, test] of Object.entries(tests)) {
    if (only.length > 0 && !only.includes(name)) continue;
    const t = performance.now();
    await test();
    console.log(`ok   local ${name} (${Math.round(performance.now() - t)} ms)`);
  }
} finally {
  await cleanUp();
}
