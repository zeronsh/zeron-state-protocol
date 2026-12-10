import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { createServer as tcp, connect as dial, type AddressInfo, type Socket } from "node:net";
import { join } from "node:path";
import { Client, columns } from "../src/client.ts";
import { Node } from "../src/node.ts";
import { MemoryVolume } from "../src/volume.ts";
import { loadModule } from "../src/wasm.ts";
import { delays, ticker } from "./control.ts";
import { cleanUp, cloud, node as zspdNode, stopAll, TMP, token, zspd, zspdConnect, type Started } from "./procs.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const module = await loadModule();
const sleep = (ms: number) => new Promise((done) => setTimeout(done, ms));
const RELAY_SECRET = randomBytes(32).toString("hex");
const relay = (accessToken: string, judgeMs = 0) =>
  cloud({ RELAY_SECRET, ...(accessToken ? { ACCESS_TOKEN: accessToken } : {}), ...(judgeMs ? { JUDGE_MS: String(judgeMs) } : {}) });

async function way(address: string) {
  let to = address;
  let allLag = 0;
  let refusing = false, accepted = 0, acceptedAt = 0;
  const conns: { device: boolean; hush: () => void; slow: (ms: number) => void; closed: () => boolean; texts: () => number }[] = [];
  const sockets = new Set<Socket>();
  const server = tcp((from: Socket) => {
    accepted++, (acceptedAt = performance.now());
    if (refusing) return void from.destroy();
    const at = to.lastIndexOf(":");
    const relay = dial(Number(to.slice(at + 1)), to.slice(0, at));
    for (const s of [from, relay]) sockets.add(s), s.on("close", () => sockets.delete(s));
    let hushed = false, lag = 0, gone = false, texts = 0;
    let rest = Buffer.alloc(0), opened = false;
    from.on("data", (d: Buffer) => {
      rest = Buffer.concat([rest, d]);
      if (!opened) {
        const end = rest.indexOf("\r\n\r\n");
        if (end < 0) return;
        rest = rest.subarray(end + 4);
        opened = true;
      }
      for (;;) {
        if (rest.length < 2) return;
        let len = rest[1] & 0x7f, at = 2;
        if (len === 126) (len = rest.length < 4 ? -1 : rest.readUInt16BE(2)), (at = 4);
        else if (len === 127) (len = rest.length < 10 ? -1 : Number(rest.readBigUInt64BE(2))), (at = 10);
        if (len < 0 || rest.length < at + 4 + len) return;
        if ((rest[0] & 0x0f) === 1) texts++;
        rest = rest.subarray(at + 4 + len);
      }
    });
    from.on("close", () => (gone = true));
    const conn = {
      device: false,
      closed: () => gone,
      texts: () => texts,
      hush: () => {
        hushed = true;
        relay.destroy();
      },
      slow: (ms: number) => (lag = ms),
    };
    conns.push(conn);
    from.once("data", (d: Buffer) => (conn.device = /^user-agent:\s*node/im.test(d.toString("latin1"))));
    from.on("data", (d: Buffer) => hushed || relay.write(d));
    relay.on("data", (d: Buffer) => {
      if (hushed) return;
      const late = Math.max(lag, allLag);
      if (late > 0) setTimeout(() => hushed || from.write(d), late);
      else from.write(d);
    });
    relay.on("error", () => hushed || from.destroy());
    relay.on("close", () => hushed || from.destroy());
    from.on("error", () => relay.destroy());
    from.on("close", () => relay.destroy());
  });
  await new Promise<void>((done) => server.listen(0, "127.0.0.1", done));
  return {
    url: `ws://127.0.0.1:${(server.address() as AddressInfo).port}`,
    to: (address: string) => (to = address),
    slowAll: (ms: number) => (allLag = ms),
    refuse: (yes: boolean) => (refusing = yes),
    accepted: () => accepted,
    acceptedAt: () => acceptedAt,
    device: () => conns.filter((c) => c.device),
    close: () => {
      server.close();
      for (const s of sockets) s.destroy();
    },
  };
}

async function space(name: string, accessToken: string, credential: string, judgeMs = 0, zspdCredential = credential) {
  let r = await relay(accessToken, judgeMs);
  const w = await way(r.address);
  const owner = join(TMP, name);
  const sid = zspd("create", owner);
  zspd("relay", owner, r.key, w.url);
  let o = await zspdNode("run", owner, `--credential=${zspdCredential}`);
  let titles = "";
  const watch = (o: Started) => {
    const c = new Client({ connect: zspdConnect(o.address), credential: token(owner) });
    c.window({ scope: 1, list: "notes", table: { title: columns.string(16) } }, (st) => (titles = st.rows.map((x) => x.title).join()));
    return c;
  };
  let reader = watch(o);
  const volume = new MemoryVolume();
  const dials: number[] = [];
  const Dialling = class extends WebSocket {
    constructor(url: string | URL) {
      dials.push(performance.now());
      super(url);
    }
  };
  let device = await Node.open({ volume, module, credential, WebSocket: Dialling, log: () => {} });
  zspd("admit", owner, device.key, "1");
  device.join(sid, { key: r.key, url: w.url });
  let writer = new Client({ connect: device.connect });
  const put = async (title: string) => {
    for (let i = 0; i < 500 && !writer.may(1, "write"); i++) await sleep(10);
    void writer.write(1, (change) => change.insert({ title: columns.string(16) }, "notes", Date.now() * 1000, { title }));
  };
  return {
    get device() {
      return device;
    },
    way: w,
    dials,
    pids: () => [r.p.pid, o.p.pid],
    put,
    titles: () => titles,
    replace: async (accessToken: string, judgeMs = 0) => {
      for (const c of w.device()) c.hush();
      reader.close();
      await stopAllOf([o, r]);
      r = await relay(accessToken, judgeMs);
      w.to(r.address);
      o = await zspdNode("run", owner, `--credential=${accessToken}`);
      reader = watch(o);
    },
    closeDevice: async () => {
      writer.close();
      await device.close();
    },
    reopen: async (credential: string, keepalive?: { idle: number; wait: number; handshake?: number }) => {
      device = await Node.open({ volume, module, credential, keepalive, WebSocket: Dialling, log: () => {} });
      writer = new Client({ connect: device.connect });
    },
    close: async () => {
      writer.close();
      reader.close();
      await device.close();
      w.close();
    },
  };
}
async function stopAllOf(started: Started[]): Promise<void> {
  await Promise.all(started.map((s) => (s.p.exitCode !== null ? undefined : new Promise((done) => (s.p.once("exit", done), s.p.kill())))));
}

async function sampled(device: Node, until: () => boolean, ms: number, give = false): Promise<{ most: number; stood: boolean; took: number; stoodAt: number; overAt: number }> {
  const t = performance.now();
  let most = 0, stood = false, stoodAt = NaN, overAt = NaN;
  for (;;) {
    const { ready, standing } = device.relaySessions();
    most = Math.max(most, ready);
    if (standing > 0 && !stood) (stood = true), (stoodAt = performance.now() - t);
    if (stood && standing === 0 && ready === 1 && isNaN(overAt)) overAt = performance.now() - t;
    assert(ready <= 1, `${ready} sessions with the relay ready at once, ${(performance.now() - t).toFixed(1)} ms after the credential was set`);
    if (until() || (give && performance.now() - t > ms)) return { most, stood, took: performance.now() - t, stoodAt, overAt };
    if (performance.now() - t > ms) throw new Error(`not in ${ms} ms`);
    await new Promise((done) => setImmediate(done));
  }
}

let failed = false;
const test = async (f: () => Promise<void>) => {
  try {
    await f();
  } catch (e) {
    failed = true;
    console.log(`FAIL ${e instanceof Error ? e.stack : e}`);
  }
};

await test(async () => {
  const s = await space("renew-silent", "first", "first");
  await s.put("one");
  await sampled(s.device, () => s.titles() === "one", 20000);
  await s.replace("second");
  const control = delays(...s.pids());
  s.device.setCredential("second");
  await s.put("two");
  const seen = await sampled(s.device, () => s.titles() === "one,two", 10000);
  const { both: late } = control.stop();
  assert(seen.stood, "nothing stood by: dialled only once the session before was given up on");
  const end = s.device.relaySessions();
  assert.deepEqual(end, { ready: 1, standing: 0 }, "the device's sessions with the relay once it was handed over");
  const handed = seen.overAt - seen.stoodAt;
  assert(handed - late < 500, `handed over ${handed.toFixed(0)} ms after it began to stand by, a timer beside it and a thread of the relay or zspd ${late.toFixed(0)} ms late at worst`);
  assert(seen.took - late < 2500, `delivered ${seen.took.toFixed(0)} ms after the credential was set, a timer beside it and a thread of the relay or zspd ${late.toFixed(0)} ms late at worst`);
  console.log(`ok   a relay gone without a word: what stood by from ${seen.stoodAt.toFixed(0)} ms took over at ${seen.overAt.toFixed(0)} ms, and what was written was delivered at ${seen.took.toFixed(0)} ms, after the credential was set`);
  await s.close();
});

await test(async () => {
  const s = await space("renew-alive", "", "c0");
  await s.put("one");
  await sampled(s.device, () => s.titles() === "one", 20000);
  const first = s.way.device()[0];
  await sleep(1100);
  const pings = first.texts();
  for (let i = 0; i < 10; i++) s.device.setCredential("c0"), await sleep(20);
  await sleep(500);
  assert.equal(first.texts() - pings, 0, "the same credential given again pinged the session it has");
  assert.equal(s.way.device().length, 1, "the same credential given again dialled the relay");
  const before = s.way.device().length;
  let expected = "one";
  let handed = 0;
  for (const [i, lag] of [0, 1, 2, 4, 8, 16, 32, 64, 128].entries()) {
    await sleep(1100);
    const was = s.way.device().filter((c) => !c.closed());
    assert.equal(was.length, 1, "the device's connections to the relay, before");
    was[0].slow(lag);
    const t = performance.now();
    s.device.setCredential(`c${i + 1}`);
    await sampled(s.device, () => performance.now() - t > lag + 500, 5000);
    for (const c of s.way.device()) c.slow(0);

    await s.put(`n${i}`);
    expected += `,n${i}`;
    const one = () => s.device.relaySessions().ready === 1 && s.device.relaySessions().standing === 0 && s.way.device().filter((c) => !c.closed()).length === 1;
    await sampled(s.device, () => s.titles() === expected && one(), 15000, true);
    assert.equal(s.titles(), expected, `what was written not delivered, its answer ${lag} ms late`);
    const now = s.device.relaySessions();
    assert.deepEqual(now, { ready: 1, standing: 0 }, `the device's sessions with the relay, its answer ${lag} ms late`);
    const live = s.way.device().filter((c) => !c.closed());
    assert.equal(live.length, 1, `the device's connections to the relay, its answer ${lag} ms late`);
    if (live[0] !== was[0]) handed++;
  }
  void first;
  console.log(`ok   a relay that answers, though later and later: one session ready throughout, and one connection left each time; handed over ${handed} times of 9, of ${s.way.device().length - before} dialled`);
  await sleep(1100);
  const live = s.way.device().filter((c) => !c.closed());
  live[0].slow(300);
  const made = s.dials.length;
  const control = ticker();
  const t = performance.now();
  for (let i = 0; i < 10; i++) s.device.setCredential(`burst ${i}`), await sleep(20);
  const burst = performance.now() - t;
  await sampled(s.device, () => performance.now() - t > 1500, 5000);
  for (const c of s.way.device()) c.slow(0);
  const late = control.stop();
  const dialled = s.dials.slice(made - 1);
  const gaps = dialled.slice(1).map((at, i) => at - dialled[i]);
  assert(gaps.every((gap) => gap + late >= 1000), `a credential changed 10 times, its session slow to answer, dialled ${gaps.length} times, ${gaps.map((gap) => gap.toFixed(0)).join(", ")} ms after the dial before, a timer beside it ${late.toFixed(0)} ms late at worst`);
  console.log(`ok   a credential changed 10 times in ${burst.toFixed(0)} ms, its session slow to answer, dials ${gaps.length} times, each a second or more after the dial before`);
  await s.close();
});

await test(async () => {
  const s = await space("renew-stalled", "", "first");
  await s.put("one");
  await sampled(s.device, () => s.titles() === "one", 20000);
  const [old] = s.way.device();
  s.way.slowAll(5000);
  const t = performance.now();
  s.device.setCredential("second");
  await sampled(s.device, () => performance.now() - t > 7000, 10000);
  s.way.slowAll(0);
  assert(!old.closed(), "a session let go of though its relay was only slow to answer");
  await sampled(s.device, () => s.device.relaySessions().standing === 0, 10000);
  assert.deepEqual(s.device.relaySessions(), { ready: 1, standing: 0 }, "the device's sessions with a relay slow to answer");
  await s.put("two");
  await sampled(s.device, () => s.titles() === "one,two", 20000);
  console.log("ok   a relay stalled for five seconds as the credential changes: its session goes on");
  await s.close();
});

await test(async () => {
  const s = await space("renew-unjudged", "first", "first", 600000);
  await sleep(1500);
  assert.deepEqual(s.device.relaySessions(), { ready: 0, standing: 0 }, "the device's sessions with a relay yet to judge it");
  await s.replace("second");
  const t = performance.now();
  s.device.setCredential("second");
  await s.put("one");
  await sampled(s.device, () => s.titles() === "one", 10000);
  assert.equal(s.way.device().length, 2, "the device's connections to the relays, standing by for one yet to hear its verdict");
  console.log(`ok   a session yet to hear its verdict, its relay gone: what stood by delivered what was written ${(performance.now() - t).toFixed(0)} ms after the credential was set`);
  await s.close();
});

await test(async () => {
  const s = await space("renew-slow-judge", "second", "first", 6000, "second");
  await sleep(1200);
  const control = delays(...s.pids());
  const t = performance.now();
  s.device.setCredential("second");
  await sampled(s.device, () => s.device.relaySessions().ready === 1, 15000);
  const took = performance.now() - t;
  const { both: late } = control.stop();
  assert.equal(s.way.device().length, 2, "the device's connections to a relay judging slowly");
  assert(took - 6000 - late < 3000, `let in ${took.toFixed(0)} ms after the credential was set, a verdict taking 6 s, a timer beside it and a thread of the relay or zspd ${late.toFixed(0)} ms late at worst`);
  console.log(`ok   a session yet to be judged, as its relay answers pings: what stood by was let in ${took.toFixed(0)} ms after the credential was set, 2 connections`);
  await s.close();
});

await test(async () => {
  const s = await space("renew-returning", "first", "first");
  await s.put("one");
  await sampled(s.device, () => s.titles() === "one", 20000);
  await s.closeDevice();
  await s.replace("second", 6000);
  const made = s.way.device().length;
  await s.reopen("first");
  await sleep(1200);
  const before = s.device.relaySessions();
  const control = delays(...s.pids());
  const t = performance.now();
  s.device.setCredential("second");
  await s.put("two");
  await sampled(s.device, () => s.titles() === "one,two", 20000);
  const took = performance.now() - t;
  const { both: late } = control.stop();
  const dialled = s.way.device().length - made;
  assert.equal(dialled, 2, `a device coming back, ready as the relay said hello (${JSON.stringify(before)}), dialled ${dialled} times`);
  assert(took - 6000 - late < 3000, `what it wrote after delivered ${took.toFixed(0)} ms after the credential was set, a verdict taking 6 s, a timer beside it and a thread of the relay or zspd ${late.toFixed(0)} ms late at worst`);
  console.log(`ok   a device coming back, ready before it was judged: delivered ${took.toFixed(0)} ms after the credential was set, 2 connections`);
  await s.close();
});

await test(async () => {
  const s = await space("renew-never-judged", "first", "first");
  await s.put("one");
  await sampled(s.device, () => s.titles() === "one", 20000);
  await s.closeDevice();
  await s.replace("first", 600000);
  const made = s.way.device().length;
  const control = ticker();
  const t = performance.now();
  await s.reopen("first", { idle: 100, wait: 15000, handshake: 2000 });
  for (; s.way.device().length === made && performance.now() - t < 30000; ) await sleep(10);
  const dialled = performance.now() - t;
  const [first] = s.way.device().slice(made);
  assert(first, "never dialled");
  for (; !first.closed() && performance.now() - t < 30000; ) await sleep(10);
  const took = performance.now() - t;
  assert(first.closed(), `a relay that never judged it, answering pings, was gone on with for ${took.toFixed(0)} ms`);
  assert(took >= 1900, `let go of after ${took.toFixed(0)} ms`);
  assert.equal(first.texts(), 0, "asked whether it was there before it was let in");
  for (; s.way.device().length < made + 2 && performance.now() - t < 30000; ) await sleep(10);
  const again = performance.now() - t;
  const late = control.stop();
  assert(s.way.device().length >= made + 2, "not dialled again");
  assert(dialled - late < 5000, `dialled ${dialled.toFixed(0)} ms after it opened, a timer beside it ${late.toFixed(0)} ms late at worst`);
  assert(took - late < 6000, `a relay that never judged it, answering pings, was gone on with for ${took.toFixed(0)} ms, a timer beside it ${late.toFixed(0)} ms late at worst`);
  assert(again - late < 10000, `dialled again ${again.toFixed(0)} ms after it opened, a timer beside it ${late.toFixed(0)} ms late at worst`);
  console.log(`ok   a relay that never judges a device ready at its hello: let go of after ${took.toFixed(0)} ms, never pinged`);
  await s.close();
});

await test(async () => {
  const s = await space("renew-backoff", "", "first");
  await s.put("one");
  await sampled(s.device, () => s.titles() === "one", 20000);
  for (const c of s.way.device()) c.hush();
  s.way.refuse(true);
  const start = s.way.accepted();
  s.device.setCredential("second");
  for (let i = 0; i < 600 && s.way.accepted() < start + 5; i++) await sleep(10);
  const failed = s.way.accepted() - start;
  while (performance.now() - s.way.acceptedAt() < 1100) await sleep(10);
  const before = s.way.accepted();
  const c = ticker();
  const t = performance.now();
  s.device.setCredential("third");
  for (; s.way.accepted() === before && performance.now() - t < 5000; ) await sleep(10);
  const took = performance.now() - t;
  const late = c.stop();
  assert(s.way.accepted() > before && took - late < 1000, `dialled after ${took.toFixed(0)} ms (timer ${late.toFixed(0)} ms late) for a credential given more than a second after the last, of ${failed} refused`);
  console.log(`ok   what stood by refused ${failed} times: another credential dialled for ${took.toFixed(0)} ms after it was given`);
  s.way.refuse(false);
  await s.close();
});

await test(async () => {
  const s = await space("renew-refused", "first", "first");
  await s.put("one");
  await sampled(s.device, () => s.titles() === "one", 20000);
  const [old] = s.way.device();
  old.slow(1500);
  const t = performance.now();
  s.device.setCredential("second");
  await sampled(s.device, () => performance.now() - t > 2500 && s.device.relaySessions().standing === 0, 15000, true);
  old.slow(0);
  assert.deepEqual(s.device.relaySessions(), { ready: 1, standing: 0 }, "the device's sessions with the relay, the new credential refused");
  assert(!old.closed(), "the session the new credential was to take the place of, let go of though the new one was refused");
  await s.put("two");
  await sampled(s.device, () => s.titles() === "one,two", 10000);
  console.log("ok   a new credential the relay refuses: the session it was to take the place of goes on");
  await s.close();
});

await stopAll();
if (!failed) await cleanUp();
process.exit(failed ? 1 : 0);
