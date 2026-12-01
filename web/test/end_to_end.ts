// Real processes on real sockets: relays, zspd devices, and web devices, which are this very process's. Each way devices
// can meet runs test/live.ts: the TypeScript client against zspd as the Luau client is, and web devices against zspd
// devices through a relay of zspd's and through the Durable Object. `node test/end_to_end.ts [names...]`

import { spawn } from "node:child_process";
import { availableParallelism } from "node:os";
import { join } from "node:path";
import { readFileSync } from "node:fs";
import { Client, columns, type Answer, type Host, type State } from "../src/client.ts";
import { where as w } from "../src/ask.ts";
import type { Connect, Wire } from "../src/node.ts";
import { open } from "../src/nodejs.ts";
import { live } from "./live.ts";
import { mirrorSuite } from "./mirror.ts";
import { cloud, eventually, exists, expectEqual, node, relayKeeps, stopAll, cleanUp, proxy, TMP, token, zspd, zspdConnect } from "./procs.ts";

// `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

// Pipes that can be broken, as a crash of the pipe breaks them.
class Pipes {
  #open = new Set<{ wire: Wire; closed: () => void }>();

  wrap(connect: Connect): Connect {
    return (receive, closed) => {
      const wire = connect(receive, closed);
      if (!wire) return undefined;
      const entry = { wire, closed };
      this.#open.add(entry);
      return {
        send: (data) => wire.send(data),
        close: () => {
          this.#open.delete(entry);
          wire.close();
        },
      };
    };
  }

  break(): void {
    for (const e of [...this.#open]) {
      this.#open.delete(e);
      e.wire.close();
      e.closed();
    }
  }
}

// A space as live.ts wants it: scope 1, and scope 2 signed, in which b may vouch; a goes by "ann" and b by "bob". Web
// devices are partial replicas, as a browser's are, unless they are "full" ones.
async function space(
  name: string,
  relay: { key: string; url: string; local?: boolean },
  sides: ("zspd" | "web" | "full")[],
  options: string[] = [],
  relayCredential?: string,
  noReader = false,
  firstAfter?: Host["after"], // the first side's client's timers, should a test want them otherwise
) {
  const owner = join(TMP, name + "-owner");
  const sid = zspd("create", owner);
  zspd("relay", owner, relay.key, relay.url);
  expectEqual(zspd("scope", owner, "signed"), "2");
  const pipes = new Pipes();
  const clients: Client[] = [];
  const closers: (() => Promise<void>)[] = [];
  let ownerNode: Awaited<ReturnType<typeof node>> | undefined;
  if (sides[0] !== "zspd") {
    // The owner is zspd's, and runs only to tell the others who belongs.
    const n = (ownerNode = await node("run", owner, ...options));
    closers.push(async () => void n.p.kill());
    await relayKeeps(relay, sid);
  }
  for (const [i, kind] of sides.entries()) {
    const subject = i === 0 ? "ann" : "bob";
    let key: string, connect: Connect, credential = "";
    if (kind === "zspd") {
      const dir = i === 0 ? owner : join(TMP, `${name}-${i}`);
      if (i > 0) {
        key = zspd("key", dir);
        zspd("admit", owner, key, "1");
        zspd("join", dir, sid, relay.key, relay.url);
      } else key = zspd("key", owner);
      const n = await node("run", dir, ...options);
      await eventually("it hears who belongs", () => exists(join(dir, sid, "roster")));
      if (i === 0) await relayKeeps(relay, sid);
      connect = zspdConnect(n.address);
      credential = token(dir);
    } else {
      const d = await open({ dir: join(TMP, `${name}-${i}`), full: kind === "full", credential: relayCredential, log: (l, t) => l !== "debug" && console.error(`[web ${i}] ${l}: ${t}`) });
      key = d.key;
      zspd("admit", owner, key, "1");
      await d.join(sid, relay);
      connect = d.connect;
      closers.push(() => d.close());
    }
    if (i === 1) zspd("admit", owner, key, "2", "vouch");
    else if (kind !== "zspd") zspd("admit", owner, key, "2");
    zspd("subject", owner, key, subject);
    clients.push(new Client({ connect: pipes.wrap(connect), credential, linger: 200, ...(i === 0 && firstAfter ? { after: firstAfter } : {}) }));
  }
  if (noReader) {
    // Once all belong, nobody who can read holds everything: only the relay does.
    await eventually("both may write", () => clients[0].may(2, "write") && clients[1].may(2, "write"));
    ownerNode?.p.kill();
  }
  return { a: clients[0], b: clients[1], breakPipes: () => pipes.break(), close: () => Promise.all(closers.map((f) => f())) };
}

const ROWS = 2000;

// Rows of a list, as a zspd device's client sees them.
function watched(client: Client, list: string): () => number {
  let rows = 0;
  client.window({ scope: 1, list, table: {}, size: 1000 }, (st) => (rows = st.rows.length));
  return () => rows;
}

const tests: Record<string, () => Promise<void>> = {
  // A relay answers a ping said in text, and nothing else in text; and nothing may come within a message in several
  // frames, a ping included.
  async text_ping() {
    const relay = await node("serve", join(TMP, "p-relay"));
    const { connect } = await import("node:net");
    const frame = (op: number, fin: boolean, payload: Uint8Array) => {
      const mask = crypto.getRandomValues(new Uint8Array(4));
      const out = new Uint8Array(6 + payload.length);
      out[0] = (fin ? 0x80 : 0) | op;
      out[1] = 0x80 | payload.length;
      out.set(mask, 2);
      payload.forEach((b, i) => (out[6 + i] = b ^ mask[i % 4]));
      return out;
    };
    const ask = (frames: Uint8Array[]) =>
      new Promise<{ heard: string; closed: boolean }>((done) => {
        const port = Number(relay.address.split(":").pop());
        const sock = connect(port, "127.0.0.1", () => {
          sock.write(`GET /${"ab".repeat(32)} HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n`);
          for (const f of frames) sock.write(f);
        });
        let got = Buffer.alloc(0);
        sock.on("data", (d) => (got = Buffer.concat([got, d])));
        const end = (closed: boolean) => {
          sock.destroy();
          const head = got.indexOf("\r\n\r\n");
          done({ heard: head < 0 ? "" : got.subarray(head + 4).toString("latin1"), closed });
        };
        sock.on("close", () => end(true));
        setTimeout(() => end(false), 1000);
      });
    const ping = new TextEncoder().encode("ping");
    const alone = await ask([frame(1, true, ping)]);
    expectEqual(alone.heard.includes("pong"), true);
    const within = await ask([frame(2, false, Uint8Array.of(1, 2, 3)), frame(1, true, ping)]);
    expectEqual(within.heard.includes("pong"), false);
    expectEqual(within.closed, true);
  },
  // An owner that has heard nothing for a while revokes a member: what that member rightly wrote meanwhile stands. A grant
  // ends when it is ended, not when its node last heard anything.
  async revoke_when_quiet() {
    const relay = await node("serve", join(TMP, "q-relay"));
    const owner = await open({ dir: join(TMP, "q-owner"), udp: false, log: () => {} }); // no relay: it hears nothing
    const sid = await owner.create();
    expectEqual(await owner.scope(true), 2);
    const [alice, bob] = [await open({ dir: join(TMP, "q-alice"), udp: false, log: () => {} }), await open({ dir: join(TMP, "q-bob"), udp: false, log: () => {} })];
    for (const d of [alice, bob]) await owner.admit(d.key, 1), await owner.admit(d.key, 2);
    const roster = () => owner.node.store.kept("roster").latest!;
    for (const d of [alice, bob]) await d.join(sid, relay), await d.adopt(roster());
    const ca = new Client({ connect: alice.connect }), cb = new Client({ connect: bob.connect });
    await eventually("both may write in the signed scope", () => ca.may(2, "write") && cb.may(2, "write"));
    await new Promise((done) => setTimeout(done, 1500));
    const Note = { title: columns.string(16) };
    let rows = 0;
    ca.window({ scope: 2, list: "notes", table: Note }, (st) => (rows = st.rows.length));
    await cb.write(2, (change) => change.insert(Note, "notes", 1, { title: "before" }));
    await eventually("alice has bob's row", () => rows === 1);
    await owner.revoke(bob.key, 2);
    await alice.adopt(roster());
    await new Promise((done) => setTimeout(done, 500));
    expectEqual(rows, 1);
    for (const c of [ca, cb]) c.close();
    for (const d of [owner, alice, bob]) await d.close();
  },
  // Introduced by a relay, a web device and a zspd device link directly, and need it no more.
  async web_links() {
    const relay = await node("serve", join(TMP, "l-relay"));
    const owner = join(TMP, "l-owner");
    const sid = zspd("create", owner);
    zspd("relay", owner, relay.key, relay.url);
    let linked = false;
    const d = await open({ dir: join(TMP, "l-web"), log: (_, text) => (linked ||= text === "linked directly") });
    zspd("admit", owner, d.key, "1");
    const o = await node("run", owner, "--udp=0");
    await d.join(sid, relay);
    const ca = new Client({ connect: d.connect });
    const cb = new Client({ connect: zspdConnect(o.address), credential: token(owner) });
    await eventually("both may write", () => ca.may(1, "write") && cb.may(1, "write"));
    const seen = watched(cb, "x");
    await ca.write(1, (change) => change.insert({}, "x", 0, {}));
    await eventually("they link directly", () => linked, 15000);
    await new Promise((done) => setTimeout(done, 300));
    relay.p.kill(); // and nothing is missed
    for (let i = 1; i <= 50; i++) void ca.write(1, (change) => change.insert({ v: columns.bytes(16) }, "x", i, { v: crypto.getRandomValues(new Uint8Array(2000)) }));
    await eventually("what is written arrives, with no relay", () => seen() === 51);
    // And live text goes the same way.
    let body = "";
    const Note = { body: columns.text(17) };
    let id = "";
    await ca.write(1, (change) => (id = change.insert(Note, "notes", 1, {})));
    cb.window({ scope: 1, list: "notes", table: Note }, (st) => (body = st.rows[0]?.body ?? ""));
    await new Promise((done) => setTimeout(done, 200));
    const editor = ca.text(id, Note.body);
    editor.append("direct");
    await eventually("live text arrives directly", () => body === "direct");
    editor.close();
    ca.close();
    cb.close();
    await d.close();
  },
  // On one network, with no relay at all: a web device and a zspd device hear each other's beacons.
  async web_lan() {
    const owner = join(TMP, "n-owner");
    const sid = zspd("create", owner);
    let linked = false;
    const d = await open({ dir: join(TMP, "n-web"), log: (_, text) => (linked ||= text === "linked directly") });
    zspd("admit", owner, d.key, "1");
    if (!(await d.adopt(readFileSync(join(owner, sid, "roster"))))) throw new Error("the roster was not taken");
    const o = await node("run", owner, "--udp=0");
    const ca = new Client({ connect: d.connect });
    const cb = new Client({ connect: zspdConnect(o.address), credential: token(owner) });
    await eventually("both may write", () => ca.may(1, "write") && cb.may(1, "write"));
    const seen = watched(ca, "x");
    await eventually("beacons meet", () => linked, 15000);
    await cb.write(1, (change) => change.insert({}, "x", 1, {}));
    await eventually("no servers", () => seen() === 1);
    ca.close();
    cb.close();
    await d.close();
  },
  // A web device makes the space and governs it: zspd devices are admitted to it as to any other.
  async web_governs() {
    const relay = await node("serve", join(TMP, "g-relay"));
    const a = await open({ dir: join(TMP, "g-a"), log: () => {} });
    const sid = await a.create();
    await a.relay(relay.key, relay.url);
    expectEqual(await a.scope(true), 2);
    const dir = join(TMP, "g-b");
    const bob = zspd("key", dir);
    await a.admit(bob, 1);
    await a.admit(bob, 2, { write: true, call: true, vouch: true });
    await a.subject(a.key, "ann");
    await a.subject(bob, "bob");
    zspd("join", dir, sid, relay.key, relay.url);
    const b = await node("run", dir);
    await eventually("it hears who belongs", () => exists(join(dir, sid, "roster")));
    const pipes = new Pipes();
    const ca = new Client({ connect: pipes.wrap(a.connect), linger: 200 });
    const cb = new Client({ connect: pipes.wrap(zspdConnect(b.address)), credential: token(dir), linger: 200 });
    await live({ a: ca, b: cb, breakPipes: () => pipes.break(), say: () => {} });
    const members = await a.members();
    expectEqual(members.length, 2);
    const them = members.find((m) => m.key === bob)!;
    expectEqual(them.subject, "bob");
    expectEqual(them.grants.get(2)?.vouch, true);
    expectEqual(members.find((m) => m.key === a.key)!.owner, true);

    // Another web device, made an admin, governs; unmade, does not.
    const c = await open({ dir: join(TMP, "g-c"), log: () => {} });
    await a.admit(c.key, 1);
    await c.join(sid, relay);
    const cc = new Client({ connect: c.connect, linger: 200 });
    await eventually("c may write", () => cc.may(1, "write"));
    await a.admin(c.key);
    await eventually("c hears that it is an admin", async () => (await c.members()).some((m) => m.key === c.key && m.admin));
    const three = await c.scope();
    await eventually("a hears of the scope c made", () => ca.may(three, "write"));
    await a.admin(c.key, false);
    await eventually("c hears that it is not", async () => (await c.members()).some((m) => m.key === c.key && !m.admin));
    await c.scope().then(
      () => Promise.reject(new Error("an admin no more made a scope")),
      () => {},
    );
    // Revoked, it is told so, and reads nothing written after.
    let rows = 0, status = "";
    cc.window({ scope: 1, list: "after", table: {} }, (st) => ((rows = st.rows.length), (status = st.status)));
    await a.revoke(c.key);
    await eventually("c is told", () => status === "denied");
    await ca.write(1, (change) => change.insert({}, "after", 1, {}));
    await new Promise((done) => setTimeout(done, 500));
    expectEqual(rows, 0);
    for (const x of [ca, cb, cc]) x.close();
    await a.close();
    await c.close();
  },
  // A browser cannot ping a WebSocket, so a web device says "ping", which every relay answers: a quiet connection is
  // kept, and one that has quietly died is known to have, and dialled again.
  // One who begins to look while another is typing sees what was typed before it looked, and the rest as it is typed:
  // not once the piece is sealed, a second after it began, as when frames from the middle of a piece reached a reader that
  // had missed its start. Through zspd's relay and the Durable Object, a web device typing and a zspd device looking.
  async late_reader() {
    for (const kind of ["zspd", "cloud"]) {
      const relay = kind === "zspd" ? await node("serve", join(TMP, "lr-relay")) : await cloud();
      // The writer seals no piece of itself: what the late reader is shown can only have come live, however slow the machine.
      const s = await space("lr-" + kind, relay, ["web", "zspd"], [], undefined, false, () => () => {});
      const Note = { title: columns.string(16), body: columns.text(17) };
      await eventually("it may write", () => s.a.may(1, "write") && s.b.may(1, "read"));
      let id = "";
      await s.a.write(1, (change) => (id = change.insert(Note, "late", 1, { title: "note" })));
      const editor = s.a.text(id, Note.body);
      editor.append("typed before anyone looked");
      await new Promise((done) => setTimeout(done, 200)); // said, and dropped, as nobody looked
      let shown: string | undefined;
      const w = s.b.window({ scope: 1, list: "late", table: Note }, (state) => (shown = state.rows[0]?.body));
      await eventually(`${kind}: what was typed before it looked, live`, () => shown === "typed before anyone looked");
      editor.append(", and after"); // in the same piece, which is never sealed
      await eventually(`${kind}: and what is typed after, live`, () => shown === "typed before anyone looked, and after");
      editor.close();
      w.stop();
      await s.close();
      await stopAll();
    }
  },
  async keepalive() {
    for (const kind of ["zspd", "cloud"]) {
      const relay = kind === "zspd" ? await node("serve", join(TMP, "k-relay")) : await cloud();
      const through = await proxy(relay.url);
      const owner = join(TMP, "k-owner-" + kind);
      const sid = zspd("create", owner);
      // Through the proxy, the only way there is to the relay: a device that could also go straight there would, once
      // the relay has heard it belongs, while its way through the proxy waits to be tried again.
      zspd("relay", owner, relay.key, through.url);
      await node("run", owner);
      await relayKeeps(relay, sid);
      const d = await open({ dir: join(TMP, "k-web-" + kind), keepalive: { idle: 500, wait: 2000 }, log: () => {} });
      zspd("admit", owner, d.key, "1");
      await d.join(sid, { key: relay.key, url: through.url });
      const c = d.client();
      await eventually("it is admitted", () => c.may(1, "write"));
      const before = through.connections();
      await new Promise((done) => setTimeout(done, 2500));
      expectEqual(through.connections(), before); // pinged, and answered, five times over
      through.swallow();
      await eventually("a connection that died without a word is dialled again", () => through.connections() > before, 5000);
      await eventually("and works", async () => {
        await c.write(1, (change) => change.insert({}, "x", 1, {}));
        return true;
      });
      c.close();
      await d.close();
      await stopAll();
    }
  },
  // A partial web device has at once what it watches of a big space, and no more; says honestly whether what it shows is
  // kept up; shows what it holds when it reaches nobody, and keeps what is written meanwhile; lets go of what nobody has
  // watched for long enough, but not of what it wrote or what is watched; and has what it let go of again once it is
  // watched. A Node device that is not told otherwise is a full replica, and has everything when it reaches nobody. Through
  // zspd's relay and the Durable Object.
  async web_partial() {
    for (const kind of ["zspd", "cloud"]) await partialThrough(kind);
  },
  // A space of partial devices, with no full replica that can read but a relay: what a question names the lists of is
  // fetched through the relay, so that it is answered whole, and said to be once the relay has confirmed it; what one
  // does not name is answered from what is held, and said to be no more than that.
  async web_no_reader() {
    for (const kind of ["zspd", "cloud"]) {
      const relay = kind === "zspd" ? await node("serve", join(TMP, "nr-relay")) : await cloud();
      const owner = join(TMP, `nr-${kind}-owner`);
      const sid = zspd("create", owner);
      zspd("relay", owner, relay.key, relay.url);
      const quiet = (l: string, t: string) => l === "error" && console.error(`[web] ${t}`);
      const [a, b] = [await open({ dir: join(TMP, `nr-${kind}-a`), udp: false, full: false, log: quiet }), await open({ dir: join(TMP, `nr-${kind}-b`), udp: false, full: false, log: quiet })];
      for (const d of [a, b]) zspd("admit", owner, d.key, "1");
      const o = await node("run", owner);
      await relayKeeps(relay, sid);
      for (const d of [a, b]) await d.join(sid, relay);
      const ca = a.client(), cb = b.client();
      await eventually("both may write", () => ca.may(1, "write") && cb.may(1, "write"));
      o.p.kill(); // and nobody who can read holds everything
      const Track = { name: columns.string(16), length: columns.number(18) };
      for (let i = 1; i <= 300; i++) void ca.write(1, (c) => c.insert(Track, "tracks", i, { name: "track " + i, length: i * 10 }));
      await ca.write(1, (c) => c.insert(Track, "other", 1, { name: "elsewhere", length: 5000 }));
      await new Promise((done) => setTimeout(done, 500));
      let got: Answer<typeof Track> | undefined;
      const asked = cb.ask({ scope: 1, table: Track, where: w.all(w.inList("tracks"), w.over("length", 2500)), order: ["-length"], limit: 10 }, (x) => (got = x));
      await eventually("a question about a list is answered whole", () => got?.status === "ready" && got.total === 50 && got.rows[0].length === 3000, 15000);
      void ca.write(1, (c) => c.insert(Track, "tracks", 301, { name: "new", length: 9999 }));
      await eventually("and kept so", () => got?.total === 51 && got.rows[0].name === "new");
      asked.stop();
      let wide: Answer<typeof Track> | undefined;
      const anywhere = cb.ask({ scope: 1, table: Track, where: w.over("length", 4000) }, (x) => (wide = x));
      await eventually("one about no list is answered from what is held, and says so", () => wide?.status === "stale" && wide.total === 1 && wide.rows[0].name === "new");
      anywhere.stop();
      for (const c of [ca, cb]) c.close();
      await a.close();
      await b.close();
      await stopAll();
    }
  },
  // A window had again as its pipe comes up again, over a slow way, as its rows are being sent afresh: what its client
  // writes to one of them meanwhile, acknowledged before the window is all sent again, is not let go of as the window ends
  // as said, though the node never says back what its client wrote; and the window shows it, as anyone else reads it.
  // 2000 rows of 16 KiB, 32 MB: more than the sockets between hold, else the Ack would come only after all of it.
  async acked_as_a_window_is_had_again() {
    const owner = join(TMP, "aw-owner");
    zspd("create", owner);
    const n = await node("run", owner);
    const credential = token(owner);
    const Big = { title: columns.string(16), blob: columns.bytes(17) };
    const writer = new Client({ connect: zspdConnect(n.address), credential });
    await eventually("it may write", () => writer.may(1, "write"));
    let r0 = "";
    const blob = new Uint8Array(16 << 10).fill(7);
    for (let i = 1; i <= ROWS; i++) {
      void writer.write(1, (change) => {
        const id = change.insert(Big, "big", i, { title: `row ${i}`, blob });
        if (i === 1) r0 = id;
      });
    }
    await writer.write(1, () => {}); // all of it durable
    // The first pipe straight to the node; the next through a way of 4 MiB/s, and 5 ms there and back.
    const slow = await proxy(n.url, { bytesPerSecond: 4 << 20, latency: 2.5 });
    let dials = 0;
    const pipes = new Pipes();
    const viewer = new Client({ connect: pipes.wrap((receive, closed) => zspdConnect(dials++ === 0 ? n.address : slow.url.slice("ws://".length))(receive, closed)), credential });
    let st: State<typeof Big> | undefined;
    viewer.window({ scope: 1, list: "big", table: Big, size: ROWS }, (x) => (st = x));
    await eventually("it is all shown", () => st?.status === "ready" && st.rows.length === ROWS, 60000);
    pipes.break(); // and the window is had again on the next pipe, all 32 MB of it, 8 s at that rate
    await eventually("the pipe is up again", () => viewer.ready, 10000);
    await new Promise((done) => setTimeout(done, 200));
    await viewer.write(1, (change) => change.set(r0, Big, { title: "ACKED-DURABLE" }));
    if (st!.status === "ready") throw new Error("the window was had again before what was written was acknowledged: no race to see");
    await eventually("the window is had again", () => st?.status === "ready" && st.rows.length === ROWS, 60000);
    const shown = st!.rows.find((r) => r.id === r0)?.title;
    expectEqual(shown, "ACKED-DURABLE"); // what was acknowledged as durable was let go of as the window was said again
    let theirs: string | undefined;
    const reader = new Client({ connect: zspdConnect(n.address), credential });
    reader.window({ scope: 1, list: "big", table: Big, size: ROWS }, (x) => (theirs = x.rows.find((r) => r.id === r0)?.title));
    await eventually("and anyone else reads it so", () => theirs === "ACKED-DURABLE", 30000);
    for (const c of [writer, viewer, reader]) c.close();
    await stopAll();
  },
  // And a row of such a window moved out of it while its client was away, which the client writes to and has
  // acknowledged as the window is had again: it leaves the window, and nothing else of it is lost, what an editor of it
  // has least of all.
  async acked_in_a_row_gone_from_a_window_had_again() {
    const owner = join(TMP, "ag-owner");
    zspd("create", owner);
    const n = await node("run", owner);
    const credential = token(owner);
    const Big = { title: columns.string(16), blob: columns.bytes(17), body: columns.text(18), note: columns.string(19) };
    const writer = new Client({ connect: zspdConnect(n.address), credential });
    await eventually("it may write", () => writer.may(1, "write"));
    let r0 = "";
    await writer.write(1, (change) => void (r0 = change.insert(Big, "big", 0, { title: "KEEP-ME" })));
    const blob = new Uint8Array(16 << 10).fill(7);
    for (let i = 1; i <= ROWS; i++) void writer.write(1, (change) => change.insert(Big, "big", i, { title: `row ${i}`, blob }));
    await writer.write(1, () => {});
    const slow = await proxy(n.url, { bytesPerSecond: 4 << 20, latency: 2.5 });
    let dials = 0, away = false;
    const pipes = new Pipes();
    const viewer = new Client({
      connect: pipes.wrap((receive, closed) => (away ? undefined : zspdConnect(dials++ === 0 ? n.address : slow.url.slice("ws://".length))(receive, closed))),
      credential,
    });
    let st: State<typeof Big> | undefined;
    viewer.window({ scope: 1, list: "big", table: Big, size: ROWS + 1 }, (x) => (st = x));
    await eventually("it is all shown", () => st?.status === "ready" && st.rows.length === ROWS + 1, 60000);
    const editor = viewer.text(r0, Big.body);
    editor.append("base text");
    await editor.commit();
    away = true;
    pipes.break();
    await writer.write(1, (change) => change.place(r0, "archive", 1)); // moved out of the window as the viewer is away
    away = false; // and the window is had again, without it, through the slow way
    await eventually("the pipe is up again", () => viewer.ready, 20000);
    await new Promise((done) => setTimeout(done, 200));
    await viewer.write(1, (change) => change.set(r0, Big, { note: "ACKED" }));
    if (st!.status === "ready") throw new Error("the window was had again before what was written was acknowledged: no race to see");
    await eventually("the window is had again, without it", () => st?.status === "ready" && st.rows.length === ROWS, 60000);
    expectEqual(editor.read(), "base text"); // what was in the row was let go of with its place in the window
    for (const c of [writer, viewer]) c.close();
    await stopAll();
  },
  // A relay named two ways is reached one way: the one the device was joined through, though the roster names another.
  // Through two, all that came in by one would go back by the other.
  async one_way_to_a_relay() {
    const relay = await node("serve", join(TMP, "ow-relay"));
    const named = await proxy(relay.url), joined = await proxy(relay.url);
    const owner = join(TMP, "ow-owner");
    const sid = zspd("create", owner);
    zspd("relay", owner, relay.key, named.url);
    await node("run", owner);
    const d = await open({ dir: join(TMP, "ow-web"), udp: false, log: () => {} });
    zspd("admit", owner, d.key, "1");
    await d.join(sid, { key: relay.key, url: joined.url });
    const c = d.client();
    await eventually("it is admitted", () => c.may(1, "write"));
    await new Promise((done) => setTimeout(done, 3000)); // the roster's way has been tried, if it is to be
    expectEqual(joined.live(), 1);
    expectEqual(named.live(), 1); // the owner's, and nobody else's
    // And the way not taken sets the node no time to look again: it settles.
    const settled = await Promise.race([d.node.settled().then(() => true), new Promise<boolean>((done) => setTimeout(() => done(false), 3000))]);
    expectEqual(settled, true);
    c.close();
    await d.close();
    await stopAll();
  },
  // What the tests' proxy says is live through it is what asked for a WebSocket: not whatever else looks at its port, as
  // something on a machine may, and Zeron's engine does with `HEAD /` 3.5 s after any port opens. Counted, such a look
  // once had one_way_to_a_relay find two connections where the device had one.
  async proxy_counts_websockets() {
    const relay = await node("serve", join(TMP, "pc-relay"));
    const through = await proxy(relay.url);
    const { connect } = await import("node:net");
    const port = Number(new URL(through.url.replace(/^ws/, "http")).port);
    const open = (said: string) =>
      new Promise<import("node:net").Socket>((done) => {
        const s = connect(port, "127.0.0.1", () => (s.write(said), done(s)));
      });
    const look = await open("HEAD / HTTP/1.1\r\nHost: localhost\r\n"); // and the rest of it yet to come, as a slow look's
    const ws = await open("GET /x HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n");
    await eventually("the WebSocket is counted", () => through.connections() === 1);
    expectEqual(through.live(), 1);
    look.destroy();
    ws.destroy();
    await stopAll();
  },
  // The TypeScript client, of zspd, as the Luau client is: the same suite, the same answers.
  async zspd_clients() {
    const relay = await node("serve", join(TMP, "z-relay"));
    const s = await space("z", relay, ["zspd", "zspd"]);
    await live(s);
    await s.close();
  },
  // A web device, a partial replica, reads what a zspd device writes, through zspd's relay; and one that is a full replica.
  async web_reads() {
    const relay = await node("serve", join(TMP, "r-relay"));
    const s = await space("r", relay, ["zspd", "web"]);
    await live(s);
    await s.close();
    const t = await space("rf", relay, ["zspd", "full"]);
    await live(t);
    await t.close();
  },
  // A web device writes what a zspd device reads, through the Durable Object; and reads what it writes.
  async web_writes_cloud() {
    const relay = await cloud({ ACCESS_TOKEN: "sesame" });
    const s = await space("c", relay, ["web", "zspd"], ["--credential=sesame"], "sesame");
    await live(s);
    await s.close();
    const t = await space("cr", relay, ["zspd", "web"], ["--credential=sesame"], "sesame");
    await live(t);
    await t.close();
  },
  // Two web devices, and nothing else but a relay.
  async web_and_web() {
    const relay = await node("serve", join(TMP, "w-relay"));
    const s = await space("w", relay, ["web", "web"]);
    await live(s);
    await s.close();
  },
  // Structured state, by two web devices through a relay: test/mirror.ts, as luau/tests/mirror.luau is run on zspd's; and
  // again with nobody who can read holding everything, as in a space of browsers and a Durable Object.
  async mirror() {
    const relay = await node("serve", join(TMP, "m-relay"));
    const s = await space("m", relay, ["web", "web"]);
    await mirrorSuite(s);
    await s.close();
    const t = await space("mn", await cloud(), ["web", "web"], [], undefined, true);
    await mirrorSuite(t);
    await t.close();
  },
};

async function partialThrough(kind: string): Promise<void> {
  const relay = kind === "zspd" ? await node("serve", join(TMP, "pw-relay")) : await cloud();
  const through = await proxy(relay.url);
  const owner = join(TMP, `pw-${kind}-owner`);
  const sid = zspd("create", owner);
  zspd("relay", owner, relay.key, through.url);
  const o = await node("run", owner);
  await relayKeeps(relay, sid);
  const writer = new Client({ connect: zspdConnect(o.address), credential: token(owner) });
  const quiet = (l: string, t: string) => l === "error" && console.error(`[web] ${t}`);
  const AGE = 1.5; // seconds
  const p = await open({ dir: join(TMP, `pw-${kind}-partial`), udp: false, full: false, keep: { days: AGE / 86400 }, log: quiet });
  const f = await open({ dir: join(TMP, `pw-${kind}-full`), udp: false, log: quiet });
  for (const d of [p, f]) {
    zspd("admit", owner, d.key, "1");
    await d.join(sid, { key: relay.key, url: through.url });
  }
  const Row = { n: columns.number(16), body: columns.text(17) };
  await eventually("the writer may write", () => writer.may(1, "write"));
  for (let i = 0; i < 2000; i++) void writer.write(1, (c) => c.insert(Row, "feed", i, { n: i, body: "x".repeat(100) }));
  for (let i = 0; i < 5; i++) await writer.write(1, (c) => c.insert(Row, "other", i, { n: i }));
  const cp = p.client(), cf = f.client();
  await eventually("both may read", () => cp.may(1, "write") && cf.may(1, "write"));
  const watch = (c: Client, list: string, size: number, from?: "start") => {
    const w = { state: undefined as State<typeof Row> | undefined, stop: () => {} };
    w.stop = c.window({ scope: 1, list, table: Row, size, from }, (s) => (w.state = s)).stop;
    return w;
  };
  const full = watch(cf, "feed", 3000, "start");
  await eventually("the full device has everything", () => full.state?.rows.length === 2000 && full.state.status === "ready", 20000);
  full.stop();
  const tail = watch(cp, "feed", 20);
  await eventually("the tail, at once", () => tail.state?.status === "ready" && tail.state.rows.length === 20 && tail.state.before === 1980);
  expectEqual(tail.state!.rows[19].n, 1999);
  const other = watch(cp, "other", 50);
  await eventually("another list", () => other.state?.status === "ready" && other.state.rows.length === 5);
  other.stop();
  const held = p.node.held;
  if (held > 300 * 160) throw new Error(`the partial device holds ${held} bytes, as though it held much more than it watched`);

  // It reaches nobody: what it shows is no longer kept up, and is said to be no more than what it holds.
  through.cut();
  await eventually("the tail is said to be what is held", () => tail.state?.status === "stale");
  const p0 = watch(cp, "feed", 3000, "start"), f0 = watch(cf, "feed", 3000, "start");
  await eventually("a partial device shows what it holds", () => p0.state?.status === "stale" && p0.state.rows.length === 20);
  await eventually("a full one, everything", () => f0.state?.rows.length === 2000);
  p0.stop(), f0.stop();
  // What it writes meanwhile is durable here, and stays.
  await cp.write(1, (c) => c.insert(Row, "feed", 5000, { n: -1 }));
  const last = () => tail.state!.rows[tail.state!.rows.length - 1];
  await eventually("and is shown", () => last()?.n === -1);
  // And what is typed in a text it holds.
  const typed = tail.state!.rows[0];
  const editor = cp.text(typed.id, Row.body);
  await eventually("the text is had", () => editor.read() === typed.body);
  editor.append(" and typed while away");
  editor.close();

  // What nobody has watched for long enough goes; what is watched, and what it wrote, stay.
  // Once its window has been let go of, as a client does when nobody has looked for a while, 5 s, and then once it is of age.
  await eventually("the list nobody watches is let go of", () => p.node.held < held, AGE * 1000 + 5000 + 10000);
  const o0 = watch(cp, "other", 50);
  await eventually("and is no longer there", () => o0.state?.status === "stale" && o0.state.rows.length === 0);
  o0.stop();
  expectEqual(tail.state!.rows.length, 21);

  // Back: what it wrote reaches the others, what it shows is kept up again, and what went comes again when watched.
  through.mend();
  await eventually("kept up again", () => tail.state?.status === "ready", 15000);
  const seen = watch(writer, "feed", 1);
  await eventually("what it wrote while away is had by the others", () => seen.state?.rows.at(-1)?.n === -1);
  seen.stop();
  let body = "";
  writer.window({ scope: 1, list: "feed", table: Row, size: 30 }, (x) => (body = x.rows.find((r) => r.id === typed.id)?.body ?? ""));
  await eventually("and what was typed", () => body.endsWith(" and typed while away"));
  const o1 = watch(cp, "other", 50);
  await eventually("what went comes again", () => o1.state?.status === "ready" && o1.state.rows.length === 5);
  o1.stop();
  tail.stop();
  for (const c of [writer, cp, cf]) c.close();
  await p.close();
  await f.close();
  await stopAll();
}

async function main(): Promise<void> {
  const names = process.argv.slice(2).length > 0 ? process.argv.slice(2) : Object.keys(tests);
  if (names.length > 1) {
    // Side by side, each in a process of its own, as tests/end_to_end.py runs; but no more at once than half the machine
    // has cores for, since some say how fast things are, and a machine with more to do than it can is not fast.
    const room = Math.max(2, Math.floor(availableParallelism() / 2));
    const run = (name: string) =>
      new Promise<[string, number]>((done) => {
        const p = spawn(process.execPath, [process.argv[1], name], { stdio: ["ignore", "pipe", "pipe"] });
        let out = "";
        p.stdout.on("data", (d) => (out += d));
        p.stderr.on("data", (d) => (out += d));
        p.on("close", (code) => done([out, code ?? 1])); // once all it said is read, not only once it has ended
      });
    const results: Promise<[string, number]>[] = [];
    const running = new Set<Promise<unknown>>();
    for (const name of names) {
      while (running.size >= room) await Promise.race(running);
      const r = run(name);
      results.push(r);
      const held: Promise<boolean> = r.then(() => running.delete(held));
      running.add(held);
    }
    const runs = results;
    let failed = false;
    for (const [out, code] of await Promise.all(runs)) {
      process.stdout.write(out);
      failed ||= code !== 0;
    }
    await cleanUp();
    process.exit(failed ? 1 : 0);
  }
  const name = names[0];
  const start = performance.now();
  let failed = false;
  try {
    await tests[name]();
    console.log(`ok   ${name} ${((performance.now() - start) / 1000).toFixed(2)}s`);
  } catch (e) {
    failed = true;
    console.log(`FAIL ${name}: ${e instanceof Error ? e.stack : e}\n     in ${TMP}`);
  } finally {
    await stopAll();
  }
  if (!failed) await cleanUp();
  process.exit(failed ? 1 : 0);
}

await main();
