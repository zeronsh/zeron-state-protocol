// Tabs as browsers treat them, rather than as a test would like: hidden, frozen, put in the back/forward cache, and held
// back. Headless Chrome, with the origin's device shared by its tabs. `node test/tabs.ts [names...]`

import { spawn, type ChildProcess } from "node:child_process";
import { randomBytes } from "node:crypto";
import { createServer as http } from "node:http";
import { createServer as tcp, connect as dial, type AddressInfo, type Server, type Socket } from "node:net";
import { appendFileSync, existsSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Chrome, findChrome, LEFT, type Page } from "./chrome.ts";
import { ready, testBundle } from "./bundle.ts";
import { ticker } from "./control.ts";
import { cleanUp, node, procs, relayEnv, relayKeeps, ROOT, stopAll, TMP, token, zspd, zspdConnect, type Started } from "./procs.ts";
import { Client, columns } from "../src/client.ts";

// `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

if (!findChrome()) {
  if (process.env.CI) throw new Error("no Chrome here: set CHROME to where it is");
  console.log("skip tabs: no Chrome here; set CHROME to where it is");
  process.exit(0);
}

const bundle = testBundle();

const TYPES: Record<string, string> = { ".js": "text/javascript", ".wasm": "application/wasm", ".html": "text/html" };
const site = http((req, res) => {
  const path = new URL(req.url!, "http://x").pathname;
  if (process.env.TRACE) console.log("     GET", path, performance.now().toFixed(0));
  if (path === "/" || path === "/again") {
    res.writeHead(200, { "content-type": "text/html" });
    res.end('<!doctype html><meta charset="utf-8"><script type="module" src="/test.js"></script>');
    return;
  }
  if (path === "/no-workers") {
    // A page whose policy lets it start no worker but its own scripts: none of a blob, as the clients' timer worker is.
    res.writeHead(200, { "content-type": "text/html", "content-security-policy": "worker-src 'self'" });
    res.end('<!doctype html><meta charset="utf-8"><script type="module" src="/test.js"></script>');
    return;
  }
  if (path === "/elsewhere") {
    res.writeHead(200, { "content-type": "text/html" });
    res.end('<!doctype html><meta charset="utf-8"><p>elsewhere</p>');
    return;
  }
  try {
    const body = bundle.get(path.slice(1));
    if (!body) throw new Error("not built");
    res.writeHead(200, { "content-type": TYPES[path.slice(path.lastIndexOf("."))] ?? "application/octet-stream" });
    res.end(body);
  } catch {
    res.writeHead(404).end();
  }
});
await new Promise<void>((done) => site.listen(0, "127.0.0.1", done));
const origin = `http://127.0.0.1:${(site.address() as AddressInfo).port}/`;

let chrome: Chrome | undefined;
const said: string[] = []; // what pages and their workers said
const pages: Page[] = [];
async function page(path = ""): Promise<Page> {
  const t = performance.now();
  const p = await chrome!.open(origin + path, (line) => (said.push(line), console.log("     page: " + line)));
  if (process.env.TRACE) console.log("     opened in", performance.now() - t);
  pages.push(p); // closed with the rest, whatever readying it finds
  await ready(chrome!, p);
  return p;
}
async function gone(p: Page): Promise<void> {
  pages.splice(pages.indexOf(p), 1);
  await p.close();
}

const T0 = performance.now();
const call = <T>(p: Page, f: string, ...args: unknown[]) =>
  (process.env.TRACE && console.log(`     ${((performance.now() - T0) / 1000).toFixed(2)} ${f}`), p.evaluate<T>(`window.zsp.${f}(${args.map((a) => (a === undefined ? "undefined" : JSON.stringify(a))).join(", ")})`));
const sleep = (ms: number) => new Promise((done) => setTimeout(done, ms));
// What a promise came to in so long, or "not in time".
const within = <T>(ms: number, p: Promise<T>) => Promise.race([p.then((v) => v as T | string), sleep(ms).then(() => "not in time")]);
// Which client holds a store's lock, as a page of the origin sees it; "" for none.
const holderOf = (p: Page, store: string) => p.evaluate<string>(`navigator.locks.query().then((q) => (q.held.find((l) => l.name === "zsp:${store}") ?? { clientId: "" }).clientId)`);
// Waits for a client to let go of a store's lock, for as long as the browser takes: a tab closed lets go of it only as the
// browser tears it down (a closing tab's worker is stopped forcibly within a millisecond or so of pagehide, and its
// renderer, run at the least priority there is, has been seen to take seconds to go on a busy machine). That is not the
// test's bound, which is what follows it (LET_GO_TO_DONE); but a browser that never lets go is a finding, and fails here,
// loudly, after LET_GO_WITHIN. Says when it was seen to.
async function letGoBy(p: Page, store: string, client: string, who: string): Promise<number> {
  const t = performance.now();
  while ((await holderOf(p, store)) === client) {
    if (performance.now() - t > LET_GO_WITHIN) throw new Error(`the browser never let go of the store's lock held by ${who} (client ${client}): waited ${((performance.now() - t) / 1000).toFixed(1)} s`);
    await sleep(20);
  }
  if (performance.now() - t > 1000) console.log(`     the browser let go of the lock ${who} held ${((performance.now() - t) / 1000).toFixed(1)} s on`);
  return performance.now();
}
// Twice the longest a test of these took in all under full load on WING-PC (tab_frozen_next 45 s, most of it its one
// wait on a closed tab's lock; a closed tab's lock let go of 12 to 13 s after it was closed in tab_closed_bound): a margin
// on what was seen, never the bound a test holds anything to.
const LET_GO_WITHIN = 90000;
// And from then: the next in line has the lock at once, waits up to HELD_WITHIN for a file the browser still holds, and
// what was waiting on it is answered within a silence.
const LET_GO_TO_DONE = 2000 + 3000;
async function eventually(f: () => boolean | Promise<boolean>, what = "", ms = 10000): Promise<void> {
  for (const until = Date.now() + ms; Date.now() < until; await sleep(20)) if (await f()) return;
  throw new Error(`not in time: ${what}`);
}
function expectEqual<T>(got: T, want: T, what = ""): void {
  if (JSON.stringify(got) !== JSON.stringify(want)) throw new Error(`${what}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
}

// What a worker evaluates before its own script, by Page.preamble: it says of every file of the origin's file system it
// opens, closes and finds held by another, as `who`, on a channel every tab of the test page listens to. And it may make the
// platform misbehave as it may: hold every file for `lag` ms from the first opened, as Chromium has been seen to after the
// worker that had them was gone, which with `lag` of Infinity it has been seen to do until the browser is restarted; take so
// many ms more to hand over a file, `slow`, or a segment of the log, `slowLog`, holding it meanwhile; or refuse to cut a file
// short, as a full disk may, `failCut`.
function files(o: { who: string; lag?: number; slow?: number; slowLog?: number; failCut?: boolean }): string {
  return `(() => {
    const o = ${JSON.stringify({ ...o, lag: o.lag === Infinity ? 1e12 : (o.lag ?? 0) })};
    const said = { who: o.who, worker: crypto.randomUUID(), opened: 0, closed: 0, held: 0 };
    const channel = new BroadcastChannel("zsp-files");
    const say = () => channel.postMessage(said);
    const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
    let first;
    const create = FileSystemFileHandle.prototype.createSyncAccessHandle;
    FileSystemFileHandle.prototype.createSyncAccessHandle = async function () {
      first ??= performance.now();
      if (performance.now() - first < o.lag) {
        said.held++, say();
        throw new DOMException("Access Handles cannot be created if there is another open Access Handle or Writable stream associated with the same file.", "NoModificationAllowedError");
      }
      let h;
      try {
        h = await create.call(this);
      } catch (e) {
        if (e.name === "NoModificationAllowedError" || e.name === "InvalidStateError") said.held++, say();
        throw e;
      }
      said.opened++, say();
      const close = h.close;
      let open = true;
      h.close = function () {
        if (open) (open = false), said.closed++, say();
        return close.call(this);
      };
      const slow = this.name.endsWith(".log") ? o.slowLog : o.slow;
      if (slow) await sleep(slow);
      return h;
    };
    if (o.failCut) FileSystemSyncAccessHandle.prototype.truncate = () => { throw new DOMException("the disk is full", "QuotaExceededError"); };
  })()`;
}
// A worker's preamble that says, as `who`, when it opens, writes or flushes a file of the origin's file system, on a clock
// every context of the origin shares, on a channel of its own.
function fileTimes(who: string): string {
  return `(() => {
    const channel = new BroadcastChannel("zsp-file-times");
    const say = () => channel.postMessage({ who: ${JSON.stringify(who)}, at: performance.timeOrigin + performance.now() });
    const create = FileSystemFileHandle.prototype.createSyncAccessHandle;
    FileSystemFileHandle.prototype.createSyncAccessHandle = async function () {
      const h = await create.call(this);
      say();
      return h;
    };
    for (const f of ["write", "flush", "truncate"]) {
      const was = FileSystemSyncAccessHandle.prototype[f];
      FileSystemSyncAccessHandle.prototype[f] = function (...args) {
        say();
        return was.apply(this, args);
      };
    }
  })()`;
}
const filesSaid = async (p: Page, who: string) => (await call<{ who: string; opened: number; closed: number; held: number }[]>(p, "files")).filter((f) => f.who === who);

// Loads a page again, and waits for it to be the test page anew.
async function reload(p: Page): Promise<void> {
  await p.evaluate("window.__old = 1, 1");
  await p.cdp("Page.reload");
  await eventually(async () => (await p.evaluate("typeof window.zsp === 'object' && window.__old === undefined").catch(() => false)) === true, "loaded again");
}

// Leaves a page for another of the site's, as a link does, and goes back, as the back button does: by CDP, rather than by a
// script evaluated in the page, whose answer the navigation it starts cuts off should it land first ("Inspected target
// navigated or closed"). Each returns once the browser has the navigation in hand, whatever the page is doing.
async function navigate(p: Page, path: string): Promise<void> {
  const r = await p.cdp<{ errorText?: string }>("Page.navigate", { url: new URL(path, origin).href });
  if (r.errorText) throw new Error(`navigating to ${path}: ${r.errorText}`);
}
async function back(p: Page): Promise<void> {
  const { currentIndex, entries } = await p.cdp<{ currentIndex: number; entries: { id: number }[] }>("Page.getNavigationHistory");
  if (currentIndex < 1) throw new Error("nothing to go back to");
  await p.cdp("Page.navigateToHistoryEntry", { entryId: entries[currentIndex - 1].id });
}

// A relay of the Durable Object's, under workerd, that lets in only what presents `token`: started again, with the same
// key, as a relay whose host has rotated what it accepts, by `relay(token, port, r.kept)`. And with the same storage,
// `kept`, as such a relay has: what it acknowledged before is still there. A relay is a full replica, and a device lets go
// of what one acknowledged, never to offer it again; one started again with nothing would have lost it for good, should
// the owner, killed as Windows kills it, have lost it too (as tab_credential failed on CI's Windows: tab_credential_kept).
const RELAY_SECRET = randomBytes(32).toString("hex");
type Relay = Started & { kept: string };
async function relay(token: string, port = 0, kept = mkdtempSync(join(TMP, "relay-kept-"))): Promise<Relay> {
  const p = spawn(process.execPath, [join(ROOT, "relay", "dev.mjs"), String(port)], {
    stdio: ["ignore", "pipe", "ignore"],
    env: { ...process.env, ...relayEnv(), ACCESS_TOKEN: token, RELAY_SECRET, PERSIST: kept },
  });
  procs.push(p);
  return new Promise((resolve, reject) => {
    let out = "";
    p.stdout!.on("data", (d) => {
      out += d;
      const m = /(\w{64}) listening on ws:\/\/(\S+)/.exec(out);
      if (m) resolve({ key: m[1], address: m[2], url: "ws://127.0.0.1:" + m[2].split(":").pop(), p, local: true, kept });
    });
    p.on("exit", (code) => reject(new Error(`the relay exited with ${code}`)));
  });
}
// A way to a relay, through this, that can go without a word, as a machine or a network can: every connection made
// through it then hears nothing more, and is not closed, nor is anything said to it; and those made after reach wherever
// it is told to go to then.
interface Silent {
  url: string;
  silence(): void;
  to(address: string): void;
  /** Of connections a browser made through it: how many, how many are still open, and whether the first is. */
  browsers(): { made: number; open: number; first: boolean };
  /** The most a browser has had open through it at once. */
  most(): number;
  close(): void;
}
const silents: Silent[] = [];
async function silent(address: string): Promise<Silent> {
  let to = address;
  const hushes = new Set<() => void>();
  const sockets = new Set<Socket>();
  const browsers = { made: 0, open: 0, first: false };
  let most = 0;
  const server: Server = tcp((from: Socket) => {
    // A browser's says what it is, as zspd's does not; and is let go of once the browser closes it, or says it is closing
    // it, as it does at once, whether anything answers or not.
    from.once("data", (d: Buffer) => {
      if (!/^user-agent:.*Chrome/im.test(d.toString("latin1"))) return;
      const first = ++browsers.made === 1;
      browsers.open++, (browsers.first ||= first), (most = Math.max(most, browsers.open));
      let open = true;
      const gone = () => {
        if (!open) return;
        open = false;
        browsers.open--;
        if (first) browsers.first = false;
      };
      from.once("close", gone);
      // Its frames, after the request that opened it: a close is opcode 8. Each is masked, as a client's are.
      let rest = d.subarray(d.indexOf("\r\n\r\n") + 4);
      const frames = (more: Buffer) => {
        rest = Buffer.concat([rest, more]);
        for (;;) {
          if (rest.length < 2) return;
          let len = rest[1] & 0x7f, at = 2;
          if (len === 126) (len = rest.length < 4 ? -1 : rest.readUInt16BE(2)), (at = 4);
          else if (len === 127) (len = rest.length < 10 ? -1 : Number(rest.readBigUInt64BE(2))), (at = 10);
          if (len < 0 || rest.length < at + 4 + len) return;
          if ((rest[0] & 0x0f) === 8) return gone();
          rest = rest.subarray(at + 4 + len);
        }
      };
      frames(Buffer.alloc(0));
      from.on("data", frames);
    });
    const at = to.lastIndexOf(":");
    const relay = dial(Number(to.slice(at + 1)), to.slice(0, at));
    for (const s of [from, relay]) sockets.add(s), s.on("close", () => sockets.delete(s));
    let hushed = false;
    from.pipe(relay).pipe(from);
    const hush = () => {
      hushed = true;
      from.unpipe(relay);
      relay.unpipe(from);
      relay.destroy();
      from.resume(); // what it says goes nowhere, and nothing comes back
    };
    hushes.add(hush);
    relay.on("error", () => hushed || from.destroy());
    from.on("error", () => relay.destroy());
    from.on("close", () => hushes.delete(hush));
  });
  await new Promise<void>((done) => server.listen(0, "127.0.0.1", done));
  const way: Silent = {
    url: `ws://127.0.0.1:${(server.address() as AddressInfo).port}`,
    silence: () => {
      for (const hush of [...hushes]) hush();
      hushes.clear();
    },
    to: (address) => (to = address),
    browsers: () => ({ ...browsers }),
    most: () => most,
    close: () => {
      server.close();
      for (const s of sockets) s.destroy();
    },
  };
  silents.push(way);
  return way;
}
async function stop(p: ChildProcess): Promise<void> {
  if (p.exitCode !== null) return;
  const exited = new Promise((done) => p.once("exit", done));
  p.kill();
  await exited;
}
// Ends a zspd as `stop` does on Windows, by TerminateProcess, whatever the system: it does not stop as it should, as it
// does on SIGTERM, and may lose what it took last and had yet to write, as one killed may (SPEC §8).
async function killed(p: ChildProcess): Promise<void> {
  if (p.exitCode !== null || p.signalCode !== null) return;
  const exited = new Promise((done) => p.once("exit", done));
  p.kill("SIGKILL");
  await exited;
}

const tests: Record<string, () => Promise<void>> = {
  // The tab running the device is frozen, as Chrome freezes a tab hidden for long: another tab goes on, and so does the
  // frozen one once it is back.
  async tab_frozen_leader() {
    const leader = await page();
    await call(leader, "device", "fz");
    await call(leader, "create", "fz");
    const follower = await page(); // and so the leader is hidden
    await call(follower, "device", "fz");
    await call(follower, "put", "fz", "notes", ["one"]);
    await leader.cdp("Page.setWebLifecycleState", { state: "frozen" });
    expectEqual(await within(10000, call(follower, "put", "fz", "notes", ["two"]).then(() => "written")), "written", "written while the leader is frozen");
    await leader.cdp("Page.setWebLifecycleState", { state: "active" });
    await call(leader, "put", "fz", "notes", ["three"]);
    expectEqual((await call<string[]>(follower, "titles", "fz", "notes", 3)).join(), "one,two,three", "and by the leader, thawed");
  },
  // Left for another page, the tab running the device is kept in the back/forward cache: another tab goes on, and so does
  // that one when it is gone back to.
  async tab_cached_leader() {
    const leader = await page();
    await call(leader, "device", "bf");
    await call(leader, "create", "bf");
    const follower = await page();
    await call(follower, "device", "bf");
    await call(follower, "put", "bf", "notes", ["one"]);
    await leader.evaluate(`addEventListener('pagehide', (e) => localStorage.setItem('cached', String(e.persisted)));
      window.__cached = 1; // on this very page, which a page loaded again has not
      1`);
    await navigate(leader, "/elsewhere");
    await eventually(async () => (await follower.evaluate("localStorage.getItem('cached')")) !== null);
    expectEqual(await follower.evaluate("localStorage.getItem('cached')"), "true", "the leader was put in the back/forward cache");
    expectEqual(await within(10000, call(follower, "put", "bf", "notes", ["two"]).then(() => "written")), "written", "written while it is cached");
    await eventually(async () => (await leader.evaluate("location.pathname").catch(() => "")) === "/elsewhere", "it is elsewhere");
    await leader.evaluate("window.__left = 1, 1"); // on the page it went to
    await back(leader);
    // Taken from the cache, as most often; or, as a browser may let go of what it cached whenever it likes, loaded again.
    await eventually(async () => (await leader.evaluate("typeof window.zsp === 'object' && window.__left === undefined").catch(() => false)) === true, "it is back");
    const restored = (await leader.evaluate("window.__cached === 1")) === true;
    console.log(`     back ${restored ? "from the back/forward cache" : "loaded again, the browser having let go of what it cached"}`);
    if (!restored) await call(leader, "device", "bf");
    await call(leader, "put", "bf", "notes", ["three"]);
    expectEqual((await call<string[]>(follower, "titles", "bf", "notes", 3)).join(), "one,two,three", "and by the leader, back");
  },
  // A frozen tab next in line for the store does not come to hold it, frozen: the one after it has it, as soon as the
  // browser lets go of the closed leader's lock, however long that takes (see letGoBy).
  async tab_frozen_next() {
    const leader = await page();
    await call(leader, "device", "fn");
    await call(leader, "create", "fn");
    const frozen = await page();
    await call(frozen, "device", "fn"); // in line
    const last = await page();
    await call(last, "device", "fn");
    await call(last, "put", "fn", "notes", ["one"]);
    const closed = await holderOf(last, "fn"); // the leader's worker
    await frozen.cdp("Page.setWebLifecycleState", { state: "frozen" });
    await gone(leader);
    const writing = call(last, "put", "fn", "notes", ["two"]).then(() => "written");
    await letGoBy(last, "fn", closed, "the closed leader");
    expectEqual(await within(LET_GO_TO_DONE, writing), "written", "written with the next in line frozen, once the closed leader let go");
    await frozen.cdp("Page.setWebLifecycleState", { state: "active" });
    expectEqual((await call<string[]>(frozen, "titles", "fn", "notes", 2)).join(), "one,two", "and the frozen one has it all, thawed");
  },
  // A tab loaded again and again, at times before its device has opened: every time, the worker it had is stopped with its
  // files held, and the next is opened as soon as it has the store's lock, as Chrome hands it over. As it is here, and as
  // it has been seen to be, the files still held a while after the lock is had.
  async tab_reload_storm() {
    const p = await page();
    const watcher = await page(); // which hears what each worker of the other says of its files
    await call(p, "device", "rs");
    await call(p, "create", "rs");
    const put: string[] = [];
    for (const lag of [0, 150]) {
      await p.preamble(files({ who: `lag ${lag}`, lag }));
      for (let i = 0; i < 8; i++) {
        await reload(p);
        if (i % 2 === 1) {
          void call(p, "device", "rs").catch(() => {}); // loaded again as it opens
          continue;
        }
        expectEqual(await call<string>(p, "deviceOrError", "rs"), "ok", `opened, loaded again ${i + 1} times, held ${lag} ms`);
        await call(p, "put", "rs", "notes", [`${lag}/${i}`]);
        put.push(`${lag}/${i}`);
      }
      const said = await filesSaid(watcher, `lag ${lag}`);
      const held = said.reduce((n, f) => n + f.held, 0);
      console.log(`     held ${lag} ms: ${said.length} workers opened ${said.reduce((n, f) => n + f.opened, 0)} files, finding one held ${held} times`);
      if (lag > 0 && held === 0) throw new Error("no file was held, as the test meant it to be");
    }
    await reload(p);
    expectEqual(await call<string>(p, "deviceOrError", "rs"), "ok");
    expectEqual((await call<string[]>(p, "titles", "rs", "notes", put.length)).join(), put.join(), "everything written in the storm");
  },
  // The tab running the device is left for another page, and gone back to: its worker closes every file of the store itself,
  // having made durable what it held, before it is stopped; another tab has the store meanwhile; and the first has it again
  // once the other has gone, the files held a while after, as Chromium has been seen to hold them. The other is busy as it is
  // closed, as a tab may be: Chrome says it has closed it before the tab has heard so, and until it has, its worker runs the
  // store, and answers what the first asks. What each worker says of its files is heard on a channel of its own, after
  // whatever it was asked may have been answered: and so it is waited for.
  async tab_away_back() {
    const leader = await page();
    const follower = await page(); // which hears all the leader's worker says of its files
    await leader.preamble(files({ who: "leader" }));
    await call(leader, "device", "ab");
    await call(leader, "create", "ab");
    await call(leader, "put", "ab", "notes", ["one"]);
    await follower.preamble(files({ who: "follower", lag: 150 }));
    await call(follower, "device", "ab");
    const leaderHeld = await holderOf(follower, "ab");
    await leader.evaluate(`addEventListener('pagehide', (e) => localStorage.setItem('left', String(e.persisted)));
      window.__here = 1;
      1`);
    await navigate(leader, "/elsewhere");
    await eventually(async () => (await follower.evaluate("localStorage.getItem('left')")) !== null, "it left");
    // Let go of at once, its worker told to go and stopped as its page was kept, as most often; or, the page unloaded, only
    // as the browser tears it down.
    const writing = call(follower, "put", "ab", "notes", ["two"]).then(() => "written");
    await letGoBy(follower, "ab", leaderHeld, "the leader that left");
    expectEqual(await within(LET_GO_TO_DONE, writing), "written", "written while it is away");
    const closedAll = (f?: { opened: number; closed: number }) => f !== undefined && f.opened > 0 && f.closed === f.opened;
    await eventually(async () => closedAll((await filesSaid(follower, "leader"))[0])).catch(() => {}); // and else said so here
    const [had] = await filesSaid(follower, "leader");
    if (!had || had.opened === 0 || had.closed !== had.opened) throw new Error(`the leader's worker, stopped as its tab left, closed ${had?.closed} of the ${had?.opened} files it opened itself`);
    await eventually(async () => (await leader.evaluate("location.pathname").catch(() => "")) === "/elsewhere", "it is elsewhere");
    await leader.preamble(files({ who: "leader again", lag: 150 }));
    await back(leader);
    await eventually(async () => (await leader.evaluate("typeof window.zsp === 'object' && location.pathname === '/'").catch(() => false)) === true, "it is back");
    const restored = (await leader.evaluate("window.__here === 1")) === true;
    // Most often loaded again, its back/forward cache let go of as its channels were spoken on while it was in it.
    console.log(`     back ${restored ? "from the back/forward cache" : "loaded again"}`);
    if (!restored) await call(leader, "device", "ab");
    await call(leader, "put", "ab", "notes", ["three"]);
    await follower.evaluate("setTimeout(() => { for (const t = performance.now(); performance.now() - t < 500; ); }), 1");
    const followerHeld = await holderOf(leader, "ab");
    await gone(follower);
    await letGoBy(leader, "ab", followerHeld, "the closed follower");
    // Its worker has the store once it has opened a file of it, having found them held first: the first it opens, it finds
    // held, as its preamble has it.
    let again: { opened: number; held: number }[] = [];
    await eventually(async () => (again = await filesSaid(leader, "leader again")).some((f) => f.opened > 0), "the leader has the store again", LET_GO_TO_DONE);
    if (!again.some((f) => f.held > 0)) throw new Error("the files were not held after the follower went, as the test meant them to be");
    await call(leader, "put", "ab", "notes", ["four"]);
    expectEqual((await call<string[]>(leader, "titles", "ab", "notes", 4)).join(), "one,two,three,four");
  },
  // A tab's worker that throws once it has started is gone: it is told to go before it is stopped, as any is, and so closes
  // every file of the store itself, rather than leave them held for whoever has the store next; and the device starts
  // another, which has the store, and what was written there is delivered.
  async tab_worker_threw() {
    const p = await page();
    await p.preamble(files({ who: "threw" }));
    await call(p, "device", "tw");
    await call(p, "create", "tw");
    await call(p, "put", "tw", "notes", ["one"]);
    await call(p, "throwInWorker");
    const closedAll = (f?: { opened: number; closed: number }) => f !== undefined && f.opened > 0 && f.closed === f.opened;
    await eventually(async () => closedAll((await filesSaid(p, "threw"))[0])).catch(() => {}); // and else said so here
    const [had] = await filesSaid(p, "threw");
    if (!closedAll(had)) throw new Error(`the worker that threw closed ${had?.closed} of the ${had?.opened} files it opened itself`);
    expectEqual(await within(10000, call(p, "put", "tw", "notes", ["two"]).then(() => "written")), "written", "written after the worker threw");
    expectEqual((await call<string[]>(p, "titles", "tw", "notes", 2)).join(), "one,two");
  },
  // A tab's worker is stopped without a word, as a crash stops it, and the device opened again at once: the files are let go
  // of as the browser stops it, and its next worker opens them, though they are held a while after it has the lock. Held
  // for ever, as Chromium has been seen to hold them until it is restarted, the store is said to be locked, in time, and is
  // opened once they are let go of.
  async tab_killed_worker() {
    const p = await page();
    await call(p, "device", "kw");
    await call(p, "create", "kw");
    await call(p, "put", "kw", "notes", ["one"]);
    await p.preamble(files({ who: "held", lag: 150 }));
    await call(p, "killWorker", "kw");
    expectEqual(await call<string>(p, "deviceOrError", "kw"), "ok", "opened again after its worker was killed");
    await call(p, "put", "kw", "notes", ["two"]);
    await call(p, "killWorker", "kw");
    await p.preamble(files({ who: "held for ever", lag: Infinity }));
    const control = ticker();
    const t = performance.now();
    const said = await within(15000, call<string>(p, "deviceOrError", "kw"));
    const took = performance.now() - t;
    const late = control.stop();
    if (!said.startsWith("StoreLocked (StoreLocked): ")) throw new Error(`a store whose files are held for ever: ${said}`);
    console.log(`     said to be locked in ${took.toFixed(0)} ms: ${said}`);
    if (took - late > 6000) throw new Error(`said to be locked only after ${took.toFixed(0)} ms, a timer beside it ${late.toFixed(0)} ms late at worst`);
    await p.preamble(undefined);
    expectEqual(await call<string>(p, "deviceOrError", "kw"), "ok", "opened once its files are let go of");
    expectEqual((await call<string[]>(p, "titles", "kw", "notes", 2)).join(), "one,two");
  },
  // A worker that has the store's lock fails to open the node after it has opened the store, its segments still being
  // opened: it lets go of the lock only once it has let go of every file, so the next in line never finds one held.
  async tab_open_fails() {
    const a = await page();
    await a.preamble(files({ who: "failing", slow: 100, slowLog: 2000, failCut: true }));
    const b = await page();
    await b.preamble(files({ who: "next" }));
    const failing = call<string>(a, "deviceOrError", "of");
    // a's worker has the lock once it has opened a file of the store, and opens the rest slowly.
    await eventually(async () => (await filesSaid(b, "failing")).some((f) => f.opened > 0), "the first has the store");
    const next = call<string>(b, "deviceOrError", "of"); // in line
    const failed = await failing;
    if (!/the disk is full/.test(failed)) throw new Error(`opened as it was made to fail: ${failed}`);
    // Told at once that the node it waited for could not be opened, as what is asked of one that never comes to be is: and
    // so it opens the store again, at once, while a's segment is still being opened.
    const first = await next;
    if (first !== "ok") expectEqual(await call<string>(b, "deviceOrError", "of"), "ok", "the next in line opened the store");
    const [f] = await filesSaid(b, "failing");
    const n = await filesSaid(b, "next");
    if (n.length === 0) throw new Error("the next in line opened no file");
    expectEqual(n.reduce((k, x) => k + x.held, 0), 0, "the next in line found a file held: the lock was let go of with a file open or being opened");
    // Eleven files, and the segment being opened as it failed, which it waited for, and closed: before it said it failed,
    // which is when its tab stops it.
    if (!f || f.opened !== 12 || f.closed !== f.opened) throw new Error(`the failing worker closed ${f?.closed} of ${f?.opened} files, of 12: it let go of the store with one being opened`);
    await call(b, "create", "of");
    await call(b, "put", "of", "notes", ["one"]);
  },
  // The tab running the device hangs, its worker answering nothing and holding the store: a tab that opens the device is
  // told the store is locked, in time, rather than waiting for ever; and has it once the other is back.
  async tab_hung_leader() {
    const leader = await page();
    await call(leader, "device", "hl");
    await call(leader, "create", "hl");
    await call(leader, "put", "hl", "notes", ["one"]);
    const worker = leader.workers[leader.workers.length - 1];
    await leader.cdp("Debugger.enable", {}, worker);
    await leader.cdp("Debugger.pause", {}, worker); // at whatever it next does, which is to hear the next tab
    const other = await page();
    const t = performance.now();
    const said = await within(15000, call<string>(other, "deviceOrError", "hl"));
    const took = performance.now() - t;
    console.log(`     said to be locked in ${took.toFixed(0)} ms: ${said}`);
    if (!said.startsWith("StoreLocked (StoreLocked): ")) throw new Error(`a store held by a tab that answers nothing: ${said}`);
    await leader.cdp("Debugger.resume", {}, worker);
    await leader.cdp("Debugger.disable", {}, worker);
    expectEqual(await call<string>(other, "deviceOrError", "hl"), "ok", "opened once the other is back");
    await call(other, "put", "hl", "notes", ["two"]);
    expectEqual((await call<string[]>(other, "titles", "hl", "notes", 2)).join(), "one,two");
  },
  // The renderer of the tab running the device crashes, worker and all: the device is had again by a tab opened after, if
  // the browser lets go of what the renderer held, as it does but on Linux, where Chrome has been seen to leave a crashed
  // renderer, and its lock, as they were; and if it does not, that tab is told the store is locked, rather than nothing.
  async tab_crashed_leader() {
    const p = await page();
    await call(p, "device", "rk");
    await call(p, "create", "rk");
    await call(p, "put", "rk", "notes", ["one", "two"]);
    // The next in line may have a renderer of its own, or share the leader's, as Chrome may put tabs of a site together,
    // and crash with it: a tab opened after has the device either way, run by the one or the other.
    const next = await page();
    await call(next, "device", "rk");
    await call(next, "put", "rk", "notes", ["three"]);
    void p.cdp("Page.crash").catch(() => {});
    const survived = (await within(2000, next.evaluate<number>("1"))) === 1;
    console.log(`     the leader's renderer crashed, ${survived ? "the next in line's renderer another" : "and the next in line's with it"}`);
    const after = await page();
    const crashed = performance.now();
    const opened = await within(15000, call<string>(after, "deviceOrError", "rk"));
    const told = survived ? await within(2000, call<string[]>(next, "failures")) : [];
    console.log(`     a tab opened after was answered ${(performance.now() - crashed).toFixed(0)} ms later; the next in line was told ${JSON.stringify(told)}`);
    if (opened !== "ok") {
      if (!opened.startsWith("StoreLocked (StoreLocked): the store is held by something that does not answer")) throw new Error(`opened once the leader crashed: ${opened}`);
      console.log("     the crashed renderer's lock was never let go of: said to be locked");
      return;
    }
    expectEqual(await within(10000, call(after, "put", "rk", "notes", ["four"]).then(() => "written")), "written", "written once the leader crashed");
    expectEqual((await call<string[]>(after, "titles", "rk", "notes", 4)).join(), "one,two,three,four");
  },
  // The tab running the device is frozen as it closes it, its worker still letting go of a segment being opened: the
  // worker is stopped, as a frozen tab's always is, rather than frozen holding the store; and another tab has it at once.
  async tab_frozen_closing() {
    const leader = await page();
    await leader.preamble(files({ who: "closing", slowLog: 4000 }));
    await call(leader, "device", "zc");
    await call(leader, "create", "zc");
    await leader.evaluate("window.__closed = window.zsp.close('zc'), 1");
    const other = await page();
    await sleep(50);
    await leader.cdp("Page.setWebLifecycleState", { state: "frozen" });
    const c = ticker();
    const t = performance.now();
    const said = await within(15000, call<string>(other, "deviceOrError", "zc"));
    const took = performance.now() - t;
    const late = c.stop();
    expectEqual(said, "ok", "opened while the other, frozen as it closed the device, let go of it");
    if (took - late > 2500) throw new Error(`opened only after ${took.toFixed(0)} ms (timer ${late.toFixed(0)} ms late), the other frozen holding the store`);
    await leader.cdp("Page.setWebLifecycleState", { state: "active" });
    await leader.evaluate("window.__closed");
  },
  // A tab hidden with text typed and not yet sealed: it is sealed, delivered and durable while the tab still runs, in a
  // few milliseconds, before the tab can be frozen; and frozen then, and thrown away, never back, the next tab has it.
  async tab_hidden_durable() {
    const writer = await page();
    await call(writer, "device", "hd");
    await call(writer, "create", "hd");
    await call(writer, "put", "hd", "warm", ["its client ready"]);
    await call(writer, "timeHidden", "hd");
    await call(writer, "type", "hd", "docs", ["typed ", "before ", "the tab was hidden"]);
    const other = await page(); // and so the writer is hidden
    await eventually(async () => (await call<number>(writer, "hiddenTook")) >= 0, "all it typed is acknowledged, the tab hidden");
    console.log(`     sealed, delivered and durable ${(await call<number>(writer, "hiddenTook")).toFixed(1)} ms after the tab was hidden`);
    const writerHeld = await holderOf(other, "hd");
    await writer.cdp("Page.setWebLifecycleState", { state: "frozen" });
    await gone(writer); // thrown away, frozen
    await letGoBy(other, "hd", writerHeld, "the thrown-away writer");
    expectEqual(await within(LET_GO_TO_DONE, call<string>(other, "deviceOrError", "hd")), "ok", "the next tab has the store, once the thrown-away one let go");
    expectEqual(await call<string[]>(other, "bodies", "hd", "docs"), ["typed before the tab was hidden"], "what was typed before the tab was hidden, after it was thrown away");
  },
  // A tab frozen as its worker has yet to make durable what was typed after the tab was hidden, which is as late as it can
  // be typed: whether the worker has done so and let go of the store before it is frozen, as on Linux, or is frozen first,
  // holding the store, as Chrome on macOS has been seen to freeze it, every other tab is answered in time, as of any holder
  // frozen, or told the store is locked, never left waiting. Thawed, the worker goes on, and what was typed is there.
  async tab_frozen_draining() {
    const leader = await page();
    await call(leader, "device", "fd");
    await call(leader, "create", "fd");
    await call(leader, "put", "fd", "warm", ["its client ready"]);
    const follower = await page(); // and so the leader is hidden
    await call(follower, "device", "fd");
    await call(follower, "put", "fd", "notes", ["one"]);
    await call(leader, "type", "fd", "docs", ["typed after the tab was hidden"]);
    await leader.cdp("Page.setWebLifecycleState", { state: "frozen" });
    // Asked something, it is answered, or told the store is locked within three silences, the worker frozen holding it, as
    // Chrome on macOS has been seen to freeze it; and what it writes waits, never dropped, till the store is had.
    const c = ticker();
    const t = performance.now();
    void call(follower, "put", "fd", "notes", ["two"]).catch(() => {});
    const said = await within(20000, call<string>(follower, "memberOrError", "fd"));
    const took = performance.now() - t;
    const late = c.stop();
    console.log(`     another tab, its leader frozen as it drained, was answered in ${took.toFixed(0)} ms: ${said}`);
    const locked = said.startsWith("error: the store is held by something that does not answer");
    if (!locked && !["true", "false"].includes(said)) throw new Error(`another tab, its leader frozen as it drained: ${said}`);
    if (locked && took - late > 3 * 3000 + 3000) throw new Error(`told the store is locked only after ${took.toFixed(0)} ms (timer ${late.toFixed(0)} ms late)`);
    await leader.cdp("Page.setWebLifecycleState", { state: "active" });
    await eventually(async () => (await call<string>(follower, "putOrError", "fd", "notes", ["three"])) === "written", "written once the leader thawed", 20000);
    expectEqual((await call<string[]>(follower, "titles", "fd", "notes", 3)).join(), "one,two,three", "what it wrote meanwhile, once the leader thawed");
    let seen: string[] = [];
    await eventually(async () => (seen = await call<string[]>(follower, "bodies", "fd", "docs")).join() === "typed after the tab was hidden", "what was typed after the tab was hidden, once it thawed", 20000).catch((e) => {
      throw new Error(`${e.message}: ${JSON.stringify(seen)}`);
    });
  },
  // And one whose worker is caught mid-way, holding the store, as one frozen before it is done would be (paused, for a
  // worker is not frozen with its tab at once, and is done in milliseconds): every other tab is told the store is locked,
  // in time, as of any holder that answers nothing, never left waiting; and has the store once the tab is thrown away.
  async tab_discarded_draining() {
    const leader = await page();
    await call(leader, "device", "dd");
    await call(leader, "create", "dd");
    await call(leader, "put", "dd", "warm", ["its client ready"]);
    const follower = await page(); // and so the leader is hidden
    await call(follower, "device", "dd");
    await call(follower, "put", "dd", "notes", ["one"]);
    const leaderHeld = await holderOf(follower, "dd");
    await call(leader, "type", "dd", "docs", ["typed after the tab was hidden"]);
    const worker = leader.workers[leader.workers.length - 1];
    await leader.cdp("Debugger.enable", {}, worker);
    await leader.cdp("Debugger.pause", {}, worker); // at whatever it next does, which is to hear its tab
    await leader.cdp("Page.setWebLifecycleState", { state: "frozen" }); // which seals it, and closes its pipes behind it
    // What it asks is answered, or said to fail as the store is locked, in time; and what it writes waits, never dropped, the
    // client trying still, till the store is had again.
    const c = ticker();
    const t = performance.now();
    void call(follower, "put", "dd", "notes", ["two"]).catch(() => {});
    const said = await within(20000, call<string>(follower, "memberOrError", "dd"));
    const took = performance.now() - t;
    const late = c.stop();
    console.log(`     another tab, its leader stuck as it drained, was answered in ${took.toFixed(0)} ms: ${said}`);
    // Answered, should the worker have been done before it was paused, the store had by another; told the store is locked,
    // in three intervals of hearing nothing at most, should it be caught holding it: never left waiting.
    const locked = said.startsWith("error: the store is held by something that does not answer");
    if (!locked && !["true", "false"].includes(said)) throw new Error(`another tab, its leader stuck as it drained: ${said}`);
    if (locked && took - late > 3 * 3000 + 3000) throw new Error(`told the store is locked only after ${took.toFixed(0)} ms (timer ${late.toFixed(0)} ms late)`);
    await gone(leader); // thrown away, never back
    await letGoBy(follower, "dd", leaderHeld, "the thrown-away leader"); // at once, should it have let go before it was paused
    await eventually(async () => ["true", "false"].includes(await call<string>(follower, "memberOrError", "dd")), "answered once the leader was thrown away", LET_GO_TO_DONE);
    expectEqual((await call<string[]>(follower, "titles", "dd", "notes", 2)).join(), "one,two", "what it wrote meanwhile, once the leader was thrown away");
  },
  // A tab's worker carries its pipe to the leader's, which never hears of it: the pipe is broken off, and the client
  // dials again, rather than waiting for ever.
  async tab_unheard() {
    const leader = await page();
    await call(leader, "device", "un");
    await call(leader, "create", "un");
    const follower = await page();
    await call(follower, "device", "un");
    // The first pipe the follower's worker asks the leader for goes astray.
    const worker = follower.workers[follower.workers.length - 1];
    const dropped = await follower.cdp<{ result: { value: number } }>(
      "Runtime.evaluate",
      {
        expression: `(() => { const post = BroadcastChannel.prototype.postMessage; let lost = false;
          BroadcastChannel.prototype.postMessage = function (m) { if (!lost && m && typeof m === "object" && "open" in m) { lost = true; return; } return post.call(this, m); };
          return 1; })()`,
        returnByValue: true,
      },
      worker,
    );
    expectEqual(dropped.result.value, 1, "the worker was reached");
    expectEqual(await within(15000, call(follower, "put", "un", "notes", ["one"]).then(() => "written")), "written", "written though the first pipe was lost");
  },
  // Every tab may give the device a credential, as the one it was opened with expires; whichever runs it presents the
  // newest given, and so does whichever runs it next.
  async tab_credential() {
    let r = await relay("first");
    const port = Number(r.address.split(":").pop());
    const via = { key: r.key, url: r.url };
    const owner = join(TMP, "cr-owner");
    const sid = zspd("create", owner);
    zspd("relay", owner, via.key, via.url);
    let o = await node("run", owner, "--credential=first");
    await relayKeeps(r, sid);
    const reader = () => new Client({ connect: zspdConnect(o.address), credential: token(owner) });
    let watching = reader();
    let titles = "";
    const watch = (c: Client) => c.window({ scope: 1, list: "notes", table: { title: columns.string(16) } }, (st) => (titles = st.rows.map((x) => x.title).join()));
    watch(watching);
    const a = await page();
    const { key } = await call<{ key: string }>(a, "device", "cr", "first");
    zspd("admit", owner, key, "1");
    await call(a, "join", "cr", sid, via);
    await call(a, "put", "cr", "notes", ["one"]);
    await eventually(() => titles === "one", "the relay lets in what presents the credential it was opened with", 20000);
    const c = await page();
    await call(c, "device", "cr"); // in line, and given no credential of its own
    // The relay now lets in only what presents "second", which the device was not opened with. The owner is killed, as
    // Windows kills it, and so may lose what it showed last and had yet to write, as it lost "three" on CI's Windows: the
    // relay, started again with what it kept, still has it, and gives it back (tab_credential_kept).
    const again = async (t: string) => {
      watching.close();
      await killed(o.p);
      await stop(r.p);
      r = await relay(t, port, r.kept);
      o = await node("run", owner, `--credential=${t}`);
      await relayKeeps(r, sid);
      watching = reader();
      watch(watching);
    };
    await again("second");
    await call(a, "put", "cr", "notes", ["two"]);
    await sleep(3000);
    expectEqual(titles.includes("two"), false, "what presents the old credential is not let in");
    const b = await page();
    await call(b, "device", "cr", "second"); // a tab opened with the new one gives it
    await eventually(() => titles === "one,two", "a credential a newer tab gives is presented", 20000);
    await gone(a); // and c, next in line, runs it, presenting the newest given, though not by it
    await call(c, "put", "cr", "notes", ["three"]);
    await eventually(() => titles === "one,two,three", "the next to run the device presents the newest given", 20000);
    await again("third");
    await call(b, "setCredential", "cr", "third"); // as a tab does when the one it was given expires
    await call(b, "put", "cr", "notes", ["four"]);
    await eventually(() => titles === "one,two,three,four", "one set as the old expires is presented", 20000).catch(async (e) => {
      // Where "four" got to, to say which way it stopped, the device's to the relay or the relay's to the owner; and what
      // else either lacks (on CI's Windows the owner once had all but "three", which it lost as it was killed, the relay
      // it was started again with holding nothing then).
      const fresh = reader();
      let owner = "";
      fresh.window({ scope: 1, list: "notes", table: { title: columns.string(16) } }, (st) => (owner = st.rows.map((x) => x.title).join()));
      const device = await call<string[]>(c, "titles", "cr", "notes", 4).catch((x) => String(x));
      await sleep(1000);
      fresh.close();
      throw new Error(`${e.message}: the device has ${device}; the owner ${owner}, read anew, and ${titles} as watched`);
    });
    watching.close();
  },
  // What a relay acknowledged it still has when started again with a rotated credential, as its host would start it,
  // storage and all: the device let go of it once acknowledged, and never offers it again, so the owner, which never had
  // it (down meanwhile, as one killed as it took it has it no more), has it from the relay alone. As tab_credential's
  // owner lost "three" on CI's Windows, the relay started again with nothing.
  async tab_credential_kept() {
    let r = await relay("first");
    const port = Number(r.address.split(":").pop());
    const via = { key: r.key, url: r.url };
    const owner = join(TMP, "ck-owner");
    const sid = zspd("create", owner);
    zspd("relay", owner, via.key, via.url);
    let o = await node("run", owner, "--credential=first");
    await relayKeeps(r, sid);
    let titles = "";
    const watch = () => {
      const c = new Client({ connect: zspdConnect(o.address), credential: token(owner) });
      c.window({ scope: 1, list: "notes", table: { title: columns.string(16) } }, (st) => (titles = st.rows.map((x) => x.title).join()));
      return c;
    };
    let watching = watch();
    const a = await page();
    const { key } = await call<{ key: string }>(a, "device", "ck", "first");
    zspd("admit", owner, key, "1");
    await call(a, "join", "ck", sid, via);
    await call(a, "put", "ck", "notes", ["one"]);
    await eventually(() => titles === "one", "the relay lets in what presents the credential it was opened with", 20000);
    watching.close();
    await killed(o.p);
    // Written with only the relay to take it: kept by the relay once its storage has written more rows, and acknowledged
    // as that write is done, which a second is ample for the device to hear. (Should it not have heard, it offers "two"
    // again, and this passes whatever the relay kept: never fails for that.)
    const rows = async () => JSON.parse(await (await fetch(r.url.replace(/^ws/, "http") + "/" + sid + "?stats")).text()).storage.rowsWritten as number;
    const before = await rows();
    await call(a, "put", "ck", "notes", ["two"]);
    await eventually(async () => (await rows()) > before, "the relay keeps what the device wrote", 20000);
    await sleep(1000);
    await stop(r.p);
    r = await relay("second", port, r.kept);
    await call(a, "setCredential", "ck", "second");
    o = await node("run", owner, "--credential=second");
    watching = watch();
    await eventually(() => titles === "one,two", "what the relay acknowledged before it was started again", 20000).catch(async (e) => {
      const device = await call<string[]>(a, "titles", "ck", "notes", 2).catch((x) => String(x));
      throw new Error(`${e.message}: the device has ${device}; the owner ${titles}`);
    });
    watching.close();
  },
  // A tab whose timers are held back, as a hidden tab's are, types: what it typed is sealed when it should be, by its
  // device's worker's timers, and so another tab comes to hold it sealed. Held back for good here, rather than a minute:
  // a piece sealed by one of the tab's own timers would never be, and the reader never hold it, however fast or slow the
  // machine. (Not that the reader never stops showing it: that the piece reaches it within the ten seconds it shows live
  // text unconfirmed rests on the machine, as tab_late_seal shows: a busy runner once took longer.)
  async tab_held_seal() {
    const writer = await page();
    await call(writer, "device", "hs");
    await call(writer, "create", "hs");
    await call(writer, "put", "hs", "warm", ["its client ready"]);
    const reader = await page();
    await call(reader, "device", "hs");
    await call(reader, "watchText", "hs", "docs");
    await call(writer, "holdTimers");
    await call(writer, "type", "hs", "docs", ["typed ", "while ", "held back"]);
    const seen = () => call<{ shown: string; now: string; dropped: boolean; sealed: boolean }>(reader, "textSeen");
    await eventually(async () => (await seen()).shown === "typed while held back", "the reader sees it");
    // However long the machine takes to say it: what is waited for is never done, if it leans on the tab's timers.
    await eventually(async () => (await seen()).sealed, "what a tab typed with its timers held back is sealed", 60000);
    expectEqual((await seen()).now, "typed while held back", "what the reader shows of it, sealed");
  },
  // What a tab typed is sealed later than another tab shows live text unconfirmed, as when the worker running the device
  // is held up, as a busy machine's storage may hold it: the reader stops showing it, as it would live text whose writer
  // went quiet, and shows it again, all of it, once it is sealed. Nothing typed is lost to a slow machine. (As
  // tab_held_seal once failed on CI's Windows, its reader having nothing of the piece ten seconds on.)
  async tab_late_seal() {
    const writer = await page();
    await call(writer, "device", "ls");
    await call(writer, "create", "ls");
    await call(writer, "put", "ls", "warm", ["its client ready"]);
    const reader = await page();
    await call(reader, "device", "ls");
    await call(reader, "watchText", "ls", "docs");
    // The writer's worker, which keeps its clients' time, says that a time asked for is up only once it is let: as when it
    // is held up, as is the node it runs.
    const worker = writer.workers[writer.workers.length - 1];
    const evaluate = async (expression: string) =>
      (await writer.cdp<{ result: { value: unknown } }>("Runtime.evaluate", { expression, returnByValue: true }, worker)).result.value;
    const holding = await evaluate(`(() => { const post = self.postMessage.bind(self); const held = [];
      self.postMessage = (m, t) => (m && typeof m === "object" && "due" in m ? void held.push(m) : post(m, t));
      self.letTimers = () => { self.postMessage = post; for (const m of held.splice(0)) post(m); return true; };
      return true; })()`);
    expectEqual(holding, true, "the worker was reached");
    await call(writer, "type", "ls", "docs", ["typed ", "and ", "sealed late"]);
    const seen = () => call<{ shown: string; now: string; dropped: boolean; sealed: boolean }>(reader, "textSeen");
    await eventually(async () => (await seen()).shown === "typed and sealed late", "the reader sees it");
    await eventually(async () => (await seen()).dropped, "the reader stops showing live text unconfirmed for ten seconds", 30000);
    const blank = await seen();
    expectEqual({ now: blank.now, sealed: blank.sealed }, { now: "", sealed: false }, "nothing sealed it meanwhile, and the reader shows none of it");
    expectEqual(await evaluate("self.letTimers()"), true, "the worker let its timers go");
    await eventually(async () => (await seen()).sealed, "what was typed is sealed once the worker goes on", 60000);
    expectEqual((await seen()).now, "typed and sealed late", "what the reader shows again, sealed");
  },
  // A client an application makes of its own, keeping time by nothing it was given, in a tab whose timers are held back:
  // it keeps time by the page's timer worker, so it seals what it types about a second on, long before a reader would stop
  // showing it. Held back for good here, so that one keeping time by the page's own timers would never seal it at all.
  async tab_own_client_seal() {
    const writer = await page();
    await call(writer, "device", "oc");
    await call(writer, "create", "oc");
    await call(writer, "ownClient", "oc", "own");
    await call(writer, "put", "own", "warm", ["its client ready"]);
    const reader = await page();
    await call(reader, "device", "oc");
    await call(reader, "watchText", "oc", "docs");
    await call(writer, "holdTimers");
    await call(writer, "type", "own", "docs", ["typed ", "by a client ", "of its own"]);
    const c = ticker();
    const typedAt = performance.now();
    await eventually(() => call<boolean>(writer, "typedSealed"), "what a client of its own typed with its tab's timers held back is sealed", 60000);
    const sealedIn = performance.now() - typedAt;
    const late = c.stop();
    console.log(`     sealed ${sealedIn.toFixed(0)} ms after it was typed`);
    if (sealedIn - late >= 10000) throw new Error(`sealed ${sealedIn.toFixed(0)} ms after it was typed (timer ${late.toFixed(0)} ms late): later than a reader shows live text unconfirmed`);
    const seen = () => call<{ shown: string; now: string; dropped: boolean; sealed: boolean }>(reader, "textSeen");
    await eventually(async () => (await seen()).sealed, "and the reader holds it sealed", 60000);
    const reached = performance.now() - typedAt;
    const s = await seen();
    expectEqual(s.now, "typed by a client of its own", "what the reader shows of it");
    // Never dropped: unless the machine took longer to bring the reader the piece, sealed in time, than a reader waits.
    if (s.dropped && reached < 9000) throw new Error(`the reader dropped what was sealed ${sealedIn.toFixed(0)} ms after it was typed, and reached it ${reached.toFixed(0)} ms after`);
  },
  // Clients of their own let go of the page's timer worker as they close, the last of them of all of it: nothing of theirs
  // is left to go off, and no worker is left awake. Each keeps a window warm for ten minutes once nobody looks at it, so
  // each has a timer pending however slow the machine. And a client made after keeps time by a worker made again, which
  // its timers go off by, and which goes as that client closes.
  async tab_own_client_closed() {
    type Timers = { worker: boolean; broken: boolean; users: number; pending: number };
    const p = await page();
    await call(p, "countTimerWorker");
    await call(p, "device", "ot");
    await call(p, "create", "ot");
    for (const as of ["a", "b"]) {
      await call(p, "ownClient", "ot", as, false, 600000);
      await call(p, "put", as, "warm", [`${as} ready`]);
      await call(p, "watch", as, "warm", 10);
      await call(p, "unwatch", as, "warm");
    }
    const both = await call<Timers>(p, "timers");
    expectEqual({ worker: both.worker, broken: both.broken, users: both.users }, { worker: true, broken: false, users: 2 }, "two clients keeping time by the worker");
    if (both.pending < 2) throw new Error(`${both.pending} timers pending for two windows kept warm`);
    await call(p, "closeClient", "a");
    const one = await call<Timers>(p, "timers");
    expectEqual({ worker: one.worker, users: one.users }, { worker: true, users: 1 }, "one closed, of two");
    if (one.pending >= both.pending) throw new Error(`the closed client's timers are pending still: ${one.pending} of ${both.pending}`);
    await call(p, "closeClient", "b");
    const none: Timers = { worker: false, broken: false, users: 0, pending: 0 };
    expectEqual(await call<Timers>(p, "timers"), none, "both closed");
    await sleep(1500);
    expectEqual(await call<Timers>(p, "timers"), none, "both closed, a while on");
    expectEqual((await call<{ made: number }>(p, "timerTraffic")).made, 1, "one worker made for both");
    await call(p, "ownClient", "ot", "c", false, 200);
    await call(p, "put", "c", "warm", ["c ready"]);
    await call(p, "watch", "c", "warm", 10);
    await call(p, "unwatch", "c", "warm");
    const again = await call<Timers>(p, "timers");
    expectEqual({ worker: again.worker, users: again.users }, { worker: true, users: 1 }, "a client made after, keeping a window warm");
    expectEqual((await call<{ made: number }>(p, "timerTraffic")).made, 2, "by a worker made again");
    await eventually(async () => (await call<Timers>(p, "timers")).pending === 0, "and the window it kept warm let go of by it");
    await call(p, "closeClient", "c");
    expectEqual(await call<Timers>(p, "timers"), none, "that client closed too");
  },
  // A client of its own that has nothing due costs the page's timer worker nothing: no message either way, and no timer
  // kept, however long it is left so; nor does one with a timer due ten minutes on, but the message that set it.
  async tab_own_client_idle() {
    type Timers = { worker: boolean; broken: boolean; users: number; pending: number };
    type Traffic = { made: number; sent: number; heard: number };
    const p = await page();
    await call(p, "countTimerWorker");
    await call(p, "device", "oi");
    await call(p, "create", "oi");
    await call(p, "ownClient", "oi", "own", false, 200);
    await call(p, "put", "own", "warm", ["its client ready"]);
    await call(p, "watch", "own", "warm", 10);
    await call(p, "unwatch", "own", "warm"); // and so the worker is made, for a window kept warm a moment
    await eventually(async () => (await call<Timers>(p, "timers")).pending === 0, "the window let go of");
    const idle = await call<Timers>(p, "timers");
    expectEqual({ worker: idle.worker, users: idle.users }, { worker: true, users: 1 }, "the worker made, for a client with nothing due");
    const before = await call<Traffic>(p, "timerTraffic");
    await sleep(4000);
    expectEqual(await call<Traffic>(p, "timerTraffic"), before, "what was said to and by the worker, the client with nothing due");
    expectEqual((await call<Timers>(p, "timers")).pending, 0, "timers it keeps, the client with nothing due");
    await call(p, "ownClient", "oi", "warm", false, 600000);
    await call(p, "put", "warm", "warm", ["the other ready"]);
    await call(p, "watch", "warm", "warm", 10);
    await call(p, "unwatch", "warm", "warm");
    const due = await call<Traffic>(p, "timerTraffic");
    expectEqual({ made: due.made, set: due.sent - before.sent, heard: due.heard - before.heard }, { made: 1, set: 1, heard: 0 }, "a window kept warm ten minutes, by the worker made before");
    await sleep(4000);
    expectEqual(await call<Traffic>(p, "timerTraffic"), due, "what was said to and by the worker since, a timer due ten minutes on");
    expectEqual((await call<Timers>(p, "timers")).pending, 1, "timers it keeps, one due ten minutes on");
  },
  // The page's timer worker takes a delay as setTimeout does: one less than none, or none at all (NaN), or past what a
  // timer holds, goes off at once, as it does there; no delay is taken for forgetting a timer; and none is counted from
  // when the worker has started, rather than from when it was asked for. A client of its own keeping
  // a window warm for less than no time lets it go at once. And a timer that outlasts its only client goes off, and then
  // the worker goes too.
  async tab_own_client_timer_edges() {
    type Timers = { worker: boolean; broken: boolean; users: number; pending: number };
    const p = await page();
    const given = [0, -1, -1000, "NaN", "-Infinity", "Infinity", 2 ** 31, 2 ** 32 + 5, 0.5];
    const went = await call<{ given: number | string; ours: boolean; page: boolean }[]>(p, "timerDelays", given);
    for (const w of went) if (w.ours !== w.page) throw new Error(`a delay of ${w.given}: the worker's ${w.ours ? "went off" : "did not"}, setTimeout's ${w.page ? "did" : "did not"}`);
    expectEqual(await call<Timers>(p, "timers"), { worker: false, broken: false, users: 0, pending: 0 }, "each let go of");
    // A timer asked for as the worker is made is due when it was asked for, however long the worker takes to start.
    const slow = await call<{ took: number; first: boolean }>(p, "timerSlowStart", 1000, 1000);
    if (!slow.first) throw new Error(`a timer of a second, asked of a worker a second slow to start, went off ${slow.took.toFixed(0)} ms on: its delay counted from the worker's start`);
    expectEqual(await call<Timers>(p, "timers"), { worker: false, broken: false, users: 0, pending: 0 }, "that let go of too");
    // Timers asked for as it starts, slow, go off in the order they are due, not as they were asked for, though both are
    // due by the time it has started.
    expectEqual(await call<string[]>(p, "timerOrder", 300), ["due at once", "due in 20 ms"], "the order of timers asked for as a slow worker starts");
    const outlived = await call<{ released: Timers; fired: Timers; went: boolean }>(p, "timerOutlivesRelease");
    expectEqual(outlived.released, { worker: true, broken: false, users: 0, pending: 1 }, "a timer pending, its client gone");
    expectEqual({ fired: outlived.fired, went: outlived.went }, { fired: { worker: false, broken: false, users: 0, pending: 0 }, went: true }, "and once it has gone off");
    await call(p, "device", "te");
    await call(p, "create", "te");
    await call(p, "ownClient", "te", "own", false, -1);
    await call(p, "put", "own", "warm", ["its client ready"]);
    await call(p, "watch", "own", "warm", 10);
    await call(p, "unwatch", "own", "warm");
    await eventually(async () => (await call<Timers>(p, "timers")).pending === 0, "a window kept warm for less than no time is let go at once", 5000);
    await call(p, "closeClient", "own");
    expectEqual(await call<Timers>(p, "timers"), { worker: false, broken: false, users: 0, pending: 0 }, "and its client closed");
  },
  // Nothing a pipe throws keeps a client of its own from letting go of the page's timer worker: not one that cannot be
  // asked for as the client is made, nor one that throws as it is closed, with a timer of the client's pending.
  async tab_own_client_throws() {
    type Timers = { worker: boolean; broken: boolean; users: number; pending: number };
    const p = await page();
    await call(p, "device", "tt");
    await call(p, "create", "tt");
    expectEqual(await call<string>(p, "ownClientUnmade"), "no pipe here", "a client whose pipe cannot be asked for is not made");
    expectEqual((await call<Timers>(p, "timers")).users, 0, "and takes no share of the worker");
    await call(p, "ownClientBrittle", "tt", "brittle", 600000);
    await call(p, "put", "brittle", "warm", ["its client ready"]);
    await call(p, "watch", "brittle", "warm", 10);
    await call(p, "unwatch", "brittle", "warm");
    const kept = await call<Timers>(p, "timers");
    expectEqual({ worker: kept.worker, users: kept.users, pending: kept.pending }, { worker: true, users: 1, pending: 1 }, "a window kept warm");
    expectEqual(await call<string | undefined>(p, "closeClient", "brittle"), "the pipe threw as it closed", "closing it");
    expectEqual(await call<Timers>(p, "timers"), { worker: false, broken: false, users: 0, pending: 0 }, "closed, though its pipe threw");
    const none: Timers = { worker: false, broken: false, users: 0, pending: 0 };
    // Nor does a host that throws as what it gives is read, after its connect.
    expectEqual(await call<string>(p, "ownClientBadHost", "tt"), "no linger here", "a client of a host that throws is not made");
    expectEqual(await call<Timers>(p, "timers"), none, "and takes no share of the worker");
    // Nor a pipe that throws as what a client closed with a write unacknowledged sends: closing it says the write may or
    // may not be durable, as it was said and never acknowledged, and the client is ended, asking for no time when the
    // window it kept is let go of, nor dialling again. (The write does not resolve, as none such ever does: close() says so.)
    const thrown = await call<{ closing: string; write: string; after: Timers; later: Timers }>(p, "closeAsSendThrows", "tt");
    expectEqual(
      thrown,
      {
        closing:
          "rejected: the pipe threw as it was sent to, after this was said and before the node acknowledged it: it may or may not be durable",
        write: "pending",
        after: none,
        later: none,
      },
      "closed with a write unacknowledged as its pipe threw",
    );
    // Nor one that throws as it is let go of once what was written as it was closed is acknowledged: nothing is thrown
    // that nobody waits for, and closing it says so.
    expectEqual(
      await call<{ write: string; closing: string; timers: Timers }>(p, "closeAsWriteDelivered", "tt"),
      { write: "acknowledged", closing: "rejected: the pipe threw as it closed", timers: none },
      "closed with a write on its way, its pipe throwing as it is let go of",
    );
  },
  // A client of its own made on a device's connect keeps time by the device's worker, as the device's own clients do: no
  // timer worker of the page's is made for it; and in a tab whose timers are held back for good it seals what it types.
  async tab_own_client_of_device() {
    type Timers = { worker: boolean; broken: boolean; users: number; pending: number };
    const p = await page();
    await call(p, "device", "od");
    await call(p, "create", "od");
    await call(p, "countTimerWorker");
    await call(p, "ownClient", "od", "own", false, 600000, true);
    await call(p, "put", "own", "warm", ["its client ready"]);
    await call(p, "watch", "own", "warm", 10);
    await call(p, "unwatch", "own", "warm"); // a window kept warm ten minutes, by a timer
    await call(p, "holdTimers");
    await call(p, "type", "own", "docs", ["typed ", "by a client of the device's connect"]);
    await eventually(() => call<boolean>(p, "typedSealed"), "what a client of its own, of a device's connect, typed with its tab's timers held back is sealed", 60000);
    expectEqual(await call<Timers>(p, "timers"), { worker: false, broken: false, users: 0, pending: 0 }, "the page's timer worker, of a client on a device's connect");
    expectEqual((await call<{ made: number }>(p, "timerTraffic")).made, 0, "timer workers made");
    await call(p, "closeClient", "own");
  },
  // In a page that may start no worker of its own, as one whose policy forbids it, a client of its own keeps time by the
  // page's timers, as it would anywhere, and seals what it types: whether starting one fails at once or only later.
  async tab_own_client_no_worker() {
    const p = await page("no-workers");
    await call(p, "device", "nw"); // the device's worker, of the page's own scripts, it may start
    await call(p, "create", "nw");
    await call(p, "ownClient", "nw", "own");
    await call(p, "put", "own", "warm", ["its client ready"]);
    await call(p, "type", "own", "docs", ["typed ", "with no timer worker"]);
    await eventually(() => call<boolean>(p, "typedSealed"), "what a client of its own typed with no timer worker is sealed");
    const t = await call<{ worker: boolean; broken: boolean; users: number; pending: number }>(p, "timers");
    expectEqual({ worker: t.worker, broken: t.broken, users: t.users }, { worker: false, broken: true, users: 1 }, "kept by the page's timers");
    // Chrome refuses such a worker once it has begun, and the timers it was given go to the page; other browsers refuse
    // one at once, as a page here whose Worker throws does.
    const q = await page();
    await call(q, "device", "nt");
    await call(q, "create", "nt");
    await call(q, "workersThrow");
    await call(q, "ownClient", "nt", "own");
    await call(q, "put", "own", "warm", ["its client ready"]);
    await call(q, "type", "own", "docs", ["typed ", "where no worker can start"]);
    await eventually(() => call<boolean>(q, "typedSealed"), "what a client of its own typed where no worker can start is sealed");
    const u = await call<{ worker: boolean; broken: boolean; users: number; pending: number }>(q, "timers");
    expectEqual({ worker: u.worker, broken: u.broken, users: u.users }, { worker: false, broken: true, users: 1 }, "kept by the page's timers there too");
    // And in a page with no Worker at all, which takes no share of a worker it could never have.
    const r = await page();
    await call(r, "device", "nx");
    await call(r, "create", "nx");
    await call(r, "noWorkers");
    await call(r, "ownClient", "nx", "own");
    await call(r, "put", "own", "warm", ["its client ready"]);
    await call(r, "type", "own", "docs", ["typed ", "with no Worker"]);
    await eventually(() => call<boolean>(r, "typedSealed"), "what a client of its own typed with no Worker is sealed");
    expectEqual(await call<{ worker: boolean; broken: boolean; users: number; pending: number }>(r, "timers"), { worker: false, broken: false, users: 0, pending: 0 }, "kept by the page's timers, with no share");
    // Timers asked for before the worker is refused go off by the page's in the order they are due, not as asked for.
    const s = await page("no-workers");
    expectEqual(await call<string[]>(s, "timerOrder", 0), ["due at once", "due in 20 ms"], "the order of timers asked for as the worker is refused");
  },
  // The relay a device's session is admitted by goes without a word, as a machine or a network may go: nothing more comes
  // of it, and nothing says it has gone, until a ping goes unanswered a minute on. Another comes in its place, which lets
  // in only another credential, and the device is given that one just then, as the old expires: the session is asked
  // whether it is there, and the relay dialled with the new one at once, standing by: let in by the relay come in its
  // place, it takes the session's place in the same step, rather than once the session is given up on. (As tab_credential
  // once failed on CI's Windows, its relay killed just before, and its going not yet seen.)
  async tab_credential_unseen() {
    let r = await relay("first");
    const way = await silent(r.address);
    const via = { key: r.key, url: way.url };
    const owner = join(TMP, "cu-owner");
    const sid = zspd("create", owner);
    zspd("relay", owner, via.key, via.url);
    let o = await node("run", owner, "--credential=first");
    await relayKeeps(r, sid);
    let titles = "";
    const watch = () => {
      const c = new Client({ connect: zspdConnect(o.address), credential: token(owner) });
      c.window({ scope: 1, list: "notes", table: { title: columns.string(16) } }, (st) => (titles = st.rows.map((x) => x.title).join()));
      return c;
    };
    let watching = watch();
    const a = await page();
    const { key } = await call<{ key: string }>(a, "device", "cu", "first");
    zspd("admit", owner, key, "1");
    await call(a, "join", "cu", sid, via);
    await call(a, "put", "cu", "notes", ["one"]);
    await eventually(() => titles === "one", "the relay lets in what presents the credential it was opened with", 20000);
    watching.close();
    way.silence(); // the device's session to the relay hears nothing more, and is not closed
    await killed(o.p);
    await stop(r.p);
    r = await relay("second", 0, r.kept);
    way.to(r.address);
    o = await node("run", owner, "--credential=second");
    await relayKeeps(r, sid);
    watching = watch();
    const t = Date.now();
    await call(a, "setCredential", "cu", "second");
    await call(a, "put", "cu", "notes", ["two"]);
    // In a round trip or so of what stood by being let in, not once the session gone quiet is given up on.
    await eventually(() => titles === "one,two", "one set as the relay went without a word is presented, to the one in its place", 10000);
    console.log(`     presented, and what was written after delivered, ${Date.now() - t} ms after it was set`);
    // What stood by took over, and the session before was let go of as it did: two connections at most at once, the second
    // carrying nothing until the first was let go of. (That no two sessions with a relay are ever ready at once is
    // test/renew.ts's, which can look at the device's sessions at every turn.)
    await eventually(() => way.browsers().open === 1, "the session before given up on", 30000);
    expectEqual({ ...way.browsers(), most: way.most() }, { made: 2, open: 1, first: false, most: 2 }, "the device's connections with the relays");
    await call(a, "put", "cu", "notes", ["three"]);
    await eventually(() => titles === "one,two,three", "what is written after, through what took its place", 20000);
    watching.close();
  },
  // A credential set while the relay the device's session is admitted by is there: the session answers when asked
  // whether it is, and goes on as it is, rather than being let go of for one that may yet be refused; nothing else is
  // dialled, and nothing is lost.
  async tab_credential_answered() {
    const r = await relay(""); // which lets in whatever is presented
    const way = await silent(r.address);
    const via = { key: r.key, url: way.url };
    const owner = join(TMP, "ca-owner");
    const sid = zspd("create", owner);
    zspd("relay", owner, via.key, via.url);
    const o = await node("run", owner, "--credential=any");
    await relayKeeps(r, sid);
    let titles = "";
    const watching = new Client({ connect: zspdConnect(o.address), credential: token(owner) });
    watching.window({ scope: 1, list: "notes", table: { title: columns.string(16) } }, (st) => (titles = st.rows.map((x) => x.title).join()));
    const a = await page();
    const { key } = await call<{ key: string }>(a, "device", "ca", "first");
    zspd("admit", owner, key, "1");
    await call(a, "join", "ca", sid, via);
    await call(a, "put", "ca", "notes", ["one"]);
    await eventually(() => titles === "one", "what the device wrote, through the relay", 20000);
    expectEqual(way.browsers(), { made: 1, open: 1, first: true }, "the device's sessions with the relay");
    await call(a, "setCredential", "ca", "second");
    await call(a, "put", "ca", "notes", ["two"]);
    await eventually(() => titles === "one,two", "what the device wrote after", 20000);
    await eventually(() => way.browsers().open === 1, "what was dialled meanwhile let go of, if anything was", 20000);
    // Nothing dialled meanwhile: the session, which answered, still open, the only one there has been.
    expectEqual({ ...way.browsers(), most: way.most() }, { made: 1, open: 1, first: true, most: 1 }, "the device's sessions with the relay, a credential set as it answers");
    // Tabs opening the device with the credential it has, as every tab that opens it gives its own: nothing is dialled
    // for it, however many.
    const made = way.browsers().made;
    for (let i = 0; i < 3; i++) await call(await page(), "device", "ca", "second");
    await sleep(3000);
    expectEqual(way.browsers(), { made, open: 1, first: true }, "the device's sessions with the relay, three tabs opened with the credential it has");
    watching.close();
  },
  // A tab that opens the device after a credential was given, and gives none, presents the newest given though it heard
  // of none being given; a tab that comes back from being frozen does not present what it gave as newer than what was
  // given while it was away; and nothing said on the channel, nonsense or a credential said to be from the future, is
  // thrown at, or keeps a credential given later from being presented.
  async tab_credential_later() {
    let r = await relay("first");
    const port = Number(r.address.split(":").pop());
    const via = { key: r.key, url: r.url };
    const owner = join(TMP, "cl-owner");
    const sid = zspd("create", owner);
    zspd("relay", owner, via.key, via.url);
    let o = await node("run", owner, "--credential=first");
    await relayKeeps(r, sid);
    let watching: Client | undefined;
    let titles = "";
    const watch = () => {
      watching?.close();
      watching = new Client({ connect: zspdConnect(o.address), credential: token(owner) });
      watching.window({ scope: 1, list: "notes", table: { title: columns.string(16) } }, (st) => (titles = st.rows.map((x) => x.title).join()));
    };
    watch();
    const again = async (t: string) => {
      watching?.close();
      await killed(o.p);
      await stop(r.p);
      r = await relay(t, port, r.kept);
      o = await node("run", owner, `--credential=${t}`);
      await relayKeeps(r, sid);
      watch();
    };
    const a = await page();
    const { key } = await call<{ key: string }>(a, "device", "cl", "first");
    zspd("admit", owner, key, "1");
    await call(a, "join", "cl", sid, via);
    await call(a, "put", "cl", "notes", ["one"]);
    await eventually(() => titles === "one", "the relay lets in what presents the credential it was opened with", 20000);
    const b = await page();
    await call(b, "device", "cl"); // after "first" was given, and given none
    await gone(a); // b runs it now
    await again("first"); // and so dials again, presenting what it has
    await call(b, "put", "cl", "notes", ["two"]);
    await eventually(() => titles === "one,two", "a tab opened after a credential was given presents it", 20000);
    // Nonsense on the channel, and credentials from the future.
    said.length = 0;
    await call(b, "shout", "cl", null);
    await call(b, "shout", "cl", 7);
    await call(b, "shout", "cl", { failed: 5 });
    await call(b, "shout", "cl", { credential: "poison", at: Number.MAX_VALUE, by: "z" });
    await call(b, "shout", "cl", { credential: "poison", at: Date.now() + 2 ** 41, by: "z" });
    await call(b, "shout", "cl", { credential: "poison", at: 2 ** 52, by: "z" });
    const c = await page();
    await call(c, "device", "cl", "first"); // given now, and so newest, until b gives another
    await again("second");
    await call(b, "setCredential", "cl", "second");
    await call(b, "put", "cl", "notes", ["three"]);
    await eventually(() => titles === "one,two,three", "a credential given after nonsense was said is presented", 20000);
    // c, which gave "first", is frozen and comes back: it does not give "first" as newer than "second".
    await c.cdp("Page.setWebLifecycleState", { state: "frozen" });
    await c.cdp("Page.setWebLifecycleState", { state: "active" });
    await call(c, "member", "cl"); // its worker started again, and has said what it gave
    await again("second"); // b dials again, presenting the newest
    await call(b, "put", "cl", "notes", ["four"]);
    await eventually(() => titles === "one,two,three,four", "what a tab back from being frozen gave before is not taken as newer", 20000);
    // The machine's clock is set back five minutes, in every tab and worker, as a clock put right is: what c gives now is
    // still the newest, and so taken by b, which runs the device. (Less than the quarter of an hour a relay allows a clock
    // to be wrong by: a machine set back further would be refused by relays anyway.)
    const back = "(() => { const was = Date.now; Date.now = () => was() - 300000; return 1; })()";
    for (const p of [b, c]) {
      await p.evaluate(back);
      await p.cdp("Runtime.evaluate", { expression: back }, p.workers[p.workers.length - 1]);
    }
    await again("third");
    await call(c, "setCredential", "cl", "third");
    await call(b, "put", "cl", "notes", ["five"]); // put in the list as of five minutes ago, by the clock as it is now
    await eventually(() => titles.split(",").includes("five"), "what is given after the clock was set back is presented", 20000);
    expectEqual(said.filter((l) => /uncaught/i.test(l)), [], "nonsense on the channel was thrown at");
    watching?.close();
  },
  // Tabs whose clocks are ahead of a tab opened after, as all are after the machine's clock is set back: the new one presents
  // what they gave, and what it gives is taken as newer by the one running the device, which presents it.
  async tab_credential_clock() {
    let r = await relay("first");
    const port = Number(r.address.split(":").pop());
    const via = { key: r.key, url: r.url };
    const owner = join(TMP, "cc-owner");
    const sid = zspd("create", owner);
    zspd("relay", owner, via.key, via.url);
    let o = await node("run", owner, "--credential=first");
    await relayKeeps(r, sid);
    let watching: Client | undefined;
    let titles = "";
    const watch = () => {
      watching?.close();
      watching = new Client({ connect: zspdConnect(o.address), credential: token(owner) });
      watching.window({ scope: 1, list: "notes", table: { title: columns.string(16) } }, (st) => (titles = st.rows.map((x) => x.title).join()));
    };
    watch();
    const again = async (t: string) => {
      watching?.close();
      await killed(o.p);
      await stop(r.p);
      r = await relay(t, port, r.kept);
      o = await node("run", owner, `--credential=${t}`);
      await relayKeeps(r, sid);
      watch();
    };
    const a = await page();
    await a.evaluate("(() => { const was = Date.now; Date.now = () => was() + 300000; return 1; })()"); // five minutes ahead
    const { key } = await call<{ key: string }>(a, "device", "cc", "first");
    zspd("admit", owner, key, "1");
    await call(a, "join", "cc", sid, via);
    await call(a, "put", "cc", "notes", ["one"]);
    await eventually(() => titles === "one", "the relay lets in what presents the credential it was opened with", 20000);
    const d = await page(); // its clock five minutes behind what a gave by
    await call(d, "device", "cc");
    await again("second");
    await call(d, "setCredential", "cc", "second");
    await call(d, "put", "cc", "notes", ["two"]);
    await eventually(() => titles.split(",").includes("two"), "what a tab whose clock is behind gives is taken as newer", 20000);
    // Given as the tab is put away, before its worker hears of it: its next worker gives it, as newest still.
    await again("third");
    const paused = d.workers[d.workers.length - 1]; // and so hears of nothing, until it is stopped
    await d.cdp("Debugger.enable", {}, paused);
    await d.cdp("Debugger.pause", {}, paused);
    await call(d, "setCredentialAndFreeze", "cc", "third");
    await call(d, "put", "cc", "notes", ["two again"]);
    await eventually(() => titles.split(",").includes("two again"), "a credential given as its tab was put away is given by its next worker", 20000);
    await gone(a); // d runs it now, presenting what it gave
    await again("third");
    await call(d, "put", "cc", "notes", ["three"]);
    await eventually(() => titles.split(",").includes("three"), "and it is presented by the tab whose clock is behind, running it", 20000);
    // And a tab opened after with none of its own presents the newest given, however far ahead of its clock.
    const e = await page();
    await e.evaluate("(() => { const was = Date.now; Date.now = () => was() - 600000; return 1; })()");
    await call(e, "device", "cc");
    await gone(d);
    await again("third");
    await call(e, "put", "cc", "notes", ["four"]);
    await eventually(() => titles.split(",").includes("four"), "a tab whose clock is behind presents the newest given, given ahead of it", 20000);
    // A tab whose clock is ahead gives one, and then one whose clock is behind another: its worker gives that again as newer,
    // and tells its tab, which gives it so to the next it starts. All put away and back, every worker begun again, it is
    // the newest still, though the first was said to be given later by its tab's clock.
    const g = await page();
    await g.evaluate("(() => { const was = Date.now; Date.now = () => was() + 300000; return 1; })()");
    await call(g, "device", "cc", "first");
    const f = await page();
    await call(f, "device", "cc", "fourth");
    await again("fourth");
    await call(e, "put", "cc", "notes", ["five"]);
    await eventually(() => titles.split(",").includes("five"), "a credential a tab opened with, given behind another, is given as newer", 20000);
    for (const p of [e, f, g]) await p.cdp("Page.setWebLifecycleState", { state: "frozen" });
    for (const p of [e, f, g]) await p.cdp("Page.setWebLifecycleState", { state: "active" });
    for (const p of [e, f, g]) await call(p, "member", "cc");
    await again("fourth");
    await call(e, "put", "cc", "notes", ["six"]);
    await eventually(() => titles.split(",").includes("six"), "and still once all are put away and back", 20000);
    watching?.close();
  },
  // A tab that closes its device, its node run by another tab's worker, tells its clients their pipes are gone.
  async tab_close_follower() {
    const leader = await page();
    await call(leader, "device", "cf");
    await call(leader, "create", "cf");
    const follower = await page();
    await call(follower, "device", "cf");
    await call(follower, "put", "cf", "notes", ["one"]);
    expectEqual(await call<boolean>(follower, "closeDevice", "cf"), true, "a client of a closed device was not told");
  },
  // A profile a Chrome of these tests left, held still as it closed, is removed as the next Chrome is launched.
  async tab_profile_left() {
    const left = mkdtempSync(join(tmpdir(), "zsp-chrome-"));
    writeFileSync(join(left, "Local State"), "{}");
    appendFileSync(LEFT, left + "\n");
    await chrome?.close();
    chrome = await Chrome.launch();
    if (existsSync(left)) throw new Error(`a profile left held was not removed as the next Chrome was launched: ${left}`);
  },
  // For a measurement, not a test (MEASURE=1): what handing the store from one tab's worker to another's costs, by how much
  // the store holds: the leader's tab frozen, whose worker, told to go, makes durable what it holds, closes every file and
  // lets go of the lock, as a yield would (docs/design/tab-leadership.md); and the next tab's worker has the lock, opens
  // the store and answers a write. Says, for each size, the time to the lock let go of and to the write acknowledged,
  // p50 and max of three, and how many files the next opened.
  async measure_handover() {
    if (!process.env.MEASURE) return;
    for (const rows of [0, 2000, 20000]) {
      const letGo: number[] = [];
      const done: number[] = [];
      const opened: number[] = [];
      for (let k = 0; k < 3; k++) {
        const store = `mh-${rows}-${k}`;
        const leader = await page();
        const next = await page();
        await next.preamble(files({ who: `next ${store}` }));
        await call(leader, "device", store);
        await call(leader, "create", store);
        if (rows > 0) await call(leader, "putRows", store, "rows", rows);
        await call(next, "device", store);
        await call(next, "put", store, "notes", ["one"]); // carried to the leader
        const held = await holderOf(next, store);
        const t = performance.now();
        await leader.cdp("Page.setWebLifecycleState", { state: "frozen" });
        const writing = call(next, "put", store, "notes", ["two"]).then(() => performance.now());
        letGo.push((await letGoBy(next, store, held, "the frozen leader")) - t);
        done.push((await writing) - t);
        opened.push((await filesSaid(next, `next ${store}`)).reduce((n, f) => n + f.opened, 0));
        await leader.cdp("Page.setWebLifecycleState", { state: "active" });
        for (const p of [next, leader]) await gone(p);
      }
      const q = (xs: number[]) => {
        const s = [...xs].sort((a, b) => a - b);
        return `p50 ${s[Math.floor(s.length / 2)].toFixed(0)} ms, max ${s[s.length - 1].toFixed(0)} ms`;
      };
      console.log(`     MEASURE hand-over, ${rows} rows: lock let go of ${q(letGo)}; written ${q(done)}; files opened by the next ${opened.join(", ")}`);
    }
  },
  // The tab running the device frozen: its worker, told to go and stopped, runs what it was told to the end first, as
  // Chrome runs what was sent a worker before it stops it: every file closed by it, the store's lock let go of, and that
  // it left said to every other tab's worker; and the next tab has the store within a silence (about 110 ms on Linux),
  // rather than waiting for the browser to tear the frozen tab's worker down.
  async tab_frozen_lets_go() {
    const leader = await page();
    const next = await page(); // which hears all the leader's worker says of its files, and on the store's channel
    await leader.preamble(files({ who: "frozen" }));
    await call(leader, "device", "fl");
    await call(leader, "create", "fl");
    await call(leader, "put", "fl", "notes", ["one"]);
    await call(next, "device", "fl");
    await call(next, "put", "fl", "notes", ["two"]); // carried to the leader
    await next.evaluate(`window.__left = 0; new BroadcastChannel("zsp:fl").onmessage = (e) => e.data && e.data.left && window.__left++; 1`);
    const c = ticker();
    const t = performance.now();
    await leader.cdp("Page.setWebLifecycleState", { state: "frozen" });
    expectEqual(await within(15000, call(next, "put", "fl", "notes", ["three"]).then(() => "written")), "written", "written once the leader's tab was frozen");
    const took = performance.now() - t;
    const late = c.stop();
    console.log(`     the next tab wrote ${took.toFixed(0)} ms after the leader's tab was frozen`);
    if (took - late > 3000) throw new Error(`the next tab wrote only after ${took.toFixed(0)} ms (timer ${late.toFixed(0)} ms late)`);
    await eventually(async () => (await next.evaluate<number>("window.__left")) > 0, "the frozen tab's worker said it left", 10000);
    // It says it left behind all it did, and then closes its files (worker.ts leave): what it says of them comes after.
    let had: { opened: number; closed: number } | undefined;
    await eventually(
      async () => (([had] = await filesSaid(next, "frozen")), !!had && had.opened > 0 && had.closed === had.opened),
      "the frozen tab's worker closed every file it opened, itself",
      10000,
    ).catch(() => {
      throw new Error(`the frozen tab's worker closed ${had?.closed} of the ${had?.opened} files it opened, itself`);
    });
    expectEqual((await call<string[]>(next, "titles", "fl", "notes", 3)).join(), "one,two,three", "everything written, the leader's tab frozen");
    await leader.cdp("Page.setWebLifecycleState", { state: "active" });
  },
  // The tab running the device closed: Chrome stops its worker forcibly within a millisecond or so of pagehide, nothing it
  // or its page does buying it time, and the store's lock and files are let go of only as the browser tears the closed tab
  // down, which on a busy machine, the closed tab's renderer run at the least priority there is, has been seen to take
  // seconds. That is the bound, the browser's, and nothing in time is: until then what the next tab asks is answered, or
  // it is told the store is locked, within three silences, never left waiting; what it writes is never lost; and once
  // the closed tab's lock is let go of, the next tab has the store, and what it wrote is acknowledged, within a silence and
  // the time a file still held is waited for.
  //
  // What the next tab writes as the leader's closes may yet be taken by the closing tab's worker, which the browser has not
  // stopped yet, under its lock, and acknowledged once durable: never by the next tab's worker before that one lets go.
  // That is what is held to here, on one clock: when each worker used the store's files, and when the lock was held by
  // whom, as the writing page asks it again and again with nothing between.
  async tab_closed_bound() {
    const leader = await page();
    const next = await page();
    await leader.preamble(fileTimes("closed"));
    await next.preamble(fileTimes("next"));
    await next.evaluate(`(window.fileTimes = { closed: { first: -1, last: -1 }, next: { first: -1, last: -1 } },
      new BroadcastChannel("zsp-file-times").onmessage = (e) => { const f = window.fileTimes[e.data.who]; if (f.first < 0) f.first = e.data.at; f.last = Math.max(f.last, e.data.at); }, 1)`);
    await call(leader, "device", "cb");
    await call(leader, "create", "cb");
    await call(leader, "put", "cb", "notes", ["one"]);
    await call(next, "device", "cb");
    await call(next, "put", "cb", "notes", ["two"]); // carried to the leader
    const closed = await holderOf(next, "cb"); // the leader's worker
    if (!closed) throw new Error("nobody held the store before the leader's tab was closed");
    // Asked from here, as letGoBy asks, a lock let go of is seen a round trip and up to 20 ms late, which a write done in
    // between would seem to come before: so it is asked by the writing page, on the clock the workers say their files by.
    await next.evaluate(`(() => {
      const p = (window.lockProbe = { old: ${JSON.stringify(closed)}, lastOld: -1, firstNew: -1, wrote: -1, queries: 0, stop: false });
      const now = () => performance.timeOrigin + performance.now();
      (async () => {
        while (!p.stop) {
          const began = now();
          const q = await navigator.locks.query();
          p.queries++;
          const holder = (q.held.find((l) => l.name === "zsp:cb") ?? { clientId: "" }).clientId;
          if (holder === p.old) p.lastOld = began; // held, by the closed worker, at least until it was asked
          else if (holder && p.firstNew < 0) p.firstNew = now(); // held by the next, by then
        }
      })();
      return 1;
    })()`);
    const c = ticker();
    const t = performance.now();
    await gone(leader);
    let wrote = -1;
    let told = "";
    let askedTook = -1;
    let askedLate = 0;
    void next
      .evaluate(`window.zsp.put("cb", "notes", ["three"]).then(() => (window.lockProbe.wrote = performance.timeOrigin + performance.now()))`)
      .then(() => (wrote = performance.now()));
    void call<string>(next, "memberOrError", "cb").then((said) => ((told = said), (askedTook = performance.now() - t), (askedLate = c.stop())));
    const letGo = await letGoBy(next, "cb", closed, "the closed leader");
    await eventually(() => wrote >= 0, "written once the closed tab's lock was let go of", LET_GO_TO_DONE);
    await eventually(() => askedTook >= 0, "answered, or told the store is locked", 20000);
    c.stop();
    type Use = { first: number; last: number };
    const probe = await next.evaluate<{ lastOld: number; firstNew: number; wrote: number; queries: number; closed: Use; next: Use }>(
      `(() => { const p = window.lockProbe; p.stop = true; return { lastOld: p.lastOld, firstNew: p.firstNew, wrote: p.wrote, queries: p.queries, ...window.fileTimes }; })()`,
    );
    // On the one clock, from when the leader's lock was last seen held by the closed worker.
    const at = (ms: number) => (ms < 0 ? "never" : (ms - probe.lastOld).toFixed(1));
    const by = probe.wrote < probe.next.first ? "the closed tab's worker, before it was stopped" : "the next tab's";
    console.log(`     the closed tab's lock let go of ${(letGo - t).toFixed(0)} ms after it was closed; written ${(wrote - letGo).toFixed(0)} ms after that; asked: ${told} in ${askedTook.toFixed(0)} ms`);
    console.log(
      `     from the closed worker's lock last seen held: its files last used at ${at(probe.closed.last)}, the next's lock first seen at ${at(probe.firstNew)}, its files first used at ${at(probe.next.first)}; written at ${at(probe.wrote)}, by ${by} (${probe.queries} queries)`,
    );
    if (probe.firstNew < 0 || probe.next.first < 0) throw new Error("the next tab's worker never held the store, or never used its files");
    if (probe.next.first <= probe.lastOld) throw new Error("the next tab's worker used the store's files while the closed tab's worker still held its lock");
    if (probe.next.first <= probe.closed.last) throw new Error("the next tab's worker used the store's files before the closed tab's worker was done with them");
    if (!["true", "false"].includes(told) && !told.startsWith("error: the store is held by something that does not answer")) throw new Error(`asked as the leader's tab closed: ${told}`);
    if (askedTook - askedLate > 3 * 3000 + 3000) throw new Error(`answered only after ${askedTook.toFixed(0)} ms (timer ${askedLate.toFixed(0)} ms late)`);
    expectEqual((await call<string[]>(next, "titles", "cb", "notes", 3)).join(), "one,two,three", "everything written, the leader's tab closed");
  },
  // What a tab asked of another's node, which went as it did it, is said to have failed, for it may have been done: it is
  // not done again by the next to run the device.
  async tab_gone_asking() {
    const leader = await page();
    await call(leader, "device", "ga");
    await call(leader, "create", "ga");
    const follower = await page();
    await call(follower, "device", "ga");
    expectEqual(await call<string>(follower, "scopeOrError", "ga"), "2");
    // The leader does what it is asked, and goes before its answer is had: its answer is kept in its worker, unsaid, and it
    // goes only once it has it, whenever its worker comes to it, as a tab in the back may be late to.
    const worker = leader.workers[leader.workers.length - 1];
    const inWorker = async <T>(expression: string) => (await leader.cdp("Runtime.evaluate", { expression, returnByValue: true }, worker)).result.value as T;
    await inWorker(`(() => { const post = BroadcastChannel.prototype.postMessage;
      BroadcastChannel.prototype.postMessage = function (m) { if (m && typeof m === "object" && "answer" in m) return void (self.unsaid = m); return post.call(this, m); };
      return 1; })()`);
    await call(follower, "scopeLater", "ga");
    await eventually(async () => (await inWorker<boolean>("self.unsaid !== undefined")) === true, "the leader has done it");
    expectEqual(await inWorker<string>("JSON.stringify(self.unsaid.value)"), "3", `the leader did it, as it said: ${await inWorker<string>("JSON.stringify(self.unsaid)")}`);
    await gone(leader);
    await eventually(async () => (await call<string[]>(follower, "asked")).length > 0, "what was asked is answered");
    const answer = (await call<string[]>(follower, "asked"))[0];
    expectEqual(answer.startsWith("error"), true, `asked as the leader went, it was answered ${answer}: done again`);
    expectEqual(await call<string>(follower, "scopeOrError", "ga"), "4", `what was done as the leader went, scope 3, was not kept, or was done twice; asked as it went, it was answered ${answer}`);
  },
};

// In a Chrome that holds back hidden tabs as it does for anyone, and after three seconds rather than five minutes.
const GRACE = 3;
const held: Record<string, () => Promise<void>> = {
  // A node in a hidden page, rather than a worker, finding an answer a step at a time: it is not held back between steps.
  async tab_hidden_ask() {
    const p = await page();
    await call(p, "pageNode", 12000, 16);
    await page(); // and so the first is hidden
    await sleep(GRACE * 1000 + 1000);
    // Held back, each step would wait for the next minute; not, they take milliseconds, or a second or two on a machine
    // that runs a hidden tab at the least priority there is, as macOS does.
    const ms = await call<number>(p, "pageNodeAsk", 20000);
    console.log(`     a question of 12000 rows answered in ${ms.toFixed(0)} ms in a hidden page`);
    if (ms < 0) throw new Error("a question of a node in a hidden page was not answered in 20 s: held back between its steps");
  },
  // A client of its own in a hidden tab, whose timers Chrome holds back as it does for anyone: what it types is sealed a
  // second on, by the page's timer worker, though the page's own timers next go off a minute on. Typed at one of the
  // page's wake-ups held back to the minute, beside a client keeping time by the page's own timers, which types first: so
  // that were both held back alike, the other's would be sealed first, or as it is, at the next a minute on.
  async tab_hidden_own_client() {
    const p = await page();
    await call(p, "device", "ho");
    await call(p, "create", "ho");
    await call(p, "ownClient", "ho", "own");
    await call(p, "ownClient", "ho", "paged", true);
    for (const as of ["paged", "own"]) await call(p, "begin", as, "docs");
    await page(); // and so the first is hidden
    await sleep(GRACE * 1000 + 1000);
    const at = await call<number>(p, "typeAtMinute", ["paged", "own"], "typed while hidden");
    const sealed = async (as: string) => call<boolean>(p, "begunSealed", as);
    let own = false, paged = false;
    for (const until = Date.now() + 120000; !own && !paged && Date.now() < until; await sleep(5)) [own, paged] = [await sealed("own"), await sealed("paged")]; // the other looked at after
    const took = Date.now() - at;
    if (!own || paged) throw new Error(`what a client of its own typed in a hidden tab was not sealed before what one keeping the page's time typed: ${own ? "both were" : paged ? "only the other was" : "neither was"} ${took} ms after`);
    console.log(`     sealed ${took} ms after it was typed, by the timer worker; by the page's timers, not yet`);
  },
  // A node in a hidden page, rather than a worker, whose client waits for room: another client is answered at once.
  async tab_hidden_node() {
    const p = await page();
    await call(p, "pageNode", 2000);
    await page(); // and so the first is hidden
    await sleep(GRACE * 1000 + 1000);
    await call(p, "pageNodeRead");
    await sleep(8000); // long enough for each turn it waits for to be a timer held back to the minute, were it one
    const c = ticker();
    const { rows, ms } = await call<{ rows: number; ms: number }>(p, "pageNodeAnswers");
    const late = c.stop();
    console.log(`     a new client answered in ${ms.toFixed(0)} ms, the reader having ${rows} rows of 2000`);
    if (ms - late > 1000) throw new Error(`a new client of a node in a hidden page was answered after ${ms.toFixed(0)} ms (timer ${late.toFixed(0)} ms late)`);
  },
};

async function main(): Promise<void> {
  const names = process.argv.slice(2).length > 0 ? process.argv.slice(2) : [...Object.keys(tests), ...Object.keys(held)];
  let failed = 0;
  let throttled: boolean | undefined;
  for (const name of names) {
    // Every test of a kind in one Chrome: the held back ones in one of their own.
    if (throttled !== name in held) {
      await chrome?.close();
      throttled = name in held;
      const flags = [`--enable-features=IntensiveWakeUpThrottling:grace_period_seconds/${GRACE}`];
      chrome = await Chrome.launch(throttled ? { throttled, flags } : {});
    }
    const start = performance.now();
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const limit = new Promise<never>((_, fail) => (timer = setTimeout(() => fail(new Error("not done in three minutes")), 180000)));
      chrome!.uncaught.length = 0;
      await Promise.race([(tests[name] ?? held[name])(), limit]);
      // What a page threw that nothing caught fails the test, though nothing it looked at went wrong.
      if (chrome!.uncaught.length > 0) throw new Error("uncaught in a page: " + chrome!.uncaught.join("; "));
      console.log(`ok   ${name} ${((performance.now() - start) / 1000).toFixed(2)}s`);
    } catch (e) {
      failed++;
      console.log(`FAIL ${name}: ${e instanceof Error ? e.stack : e}`);
    } finally {
      clearTimeout(timer);
      for (const p of pages.splice(0)) await p.close().catch(() => {});
      for (const way of silents.splice(0)) way.close();
      await stopAll();
    }
  }
  await chrome?.close();
  site.close();
  if (!failed) await cleanUp();
  process.exit(failed ? 1 : 0);
}

await main();
