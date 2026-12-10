import { spawn, type ChildProcess } from "node:child_process";
import { randomBytes } from "node:crypto";
import { createServer as http } from "node:http";
import { createServer as tcp, connect as dial, type AddressInfo, type Server, type Socket } from "node:net";
import { appendFileSync, existsSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Chrome, findChrome, LEFT, type Page } from "./chrome.ts";
import { ready, testBundle } from "./bundle.ts";
import { childrenWaited, ticker } from "./control.ts";
import { cleanUp, node, procs, relayEnv, relayKeeps, ROOT, stopAll, TMP, token, zspd, zspdConnect, type Started } from "./procs.ts";
import { Client, columns } from "../src/client.ts";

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
const said: string[] = [];
const pages: Page[] = [];
async function page(path = ""): Promise<Page> {
  const t = performance.now();
  const p = await chrome!.open(origin + path, (line) => (said.push(line), console.log("     page: " + line)));
  if (process.env.TRACE) console.log("     opened in", performance.now() - t);
  pages.push(p);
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
const within = <T>(ms: number, p: Promise<T>) => Promise.race([p.then((v) => v as T | string), sleep(ms).then(() => "not in time")]);
const holderOf = (p: Page, store: string) => p.evaluate<string>(`navigator.locks.query().then((q) => (q.held.find((l) => l.name === "zsp:${store}") ?? { clientId: "" }).clientId)`);
async function letGoBy(p: Page, store: string, client: string, who: string): Promise<number> {
  const t = performance.now();
  while ((await holderOf(p, store)) === client) {
    if (performance.now() - t > LET_GO_WITHIN) throw new Error(`the browser never let go of the store's lock held by ${who} (client ${client}): waited ${((performance.now() - t) / 1000).toFixed(1)} s`);
    await sleep(20);
  }
  if (performance.now() - t > 1000) console.log(`     the browser let go of the lock ${who} held ${((performance.now() - t) / 1000).toFixed(1)} s on`);
  return performance.now();
}
const LET_GO_WITHIN = 90000;
const LET_GO_TO_DONE = 2000 + 3000;
const HANG = 60000;
function heldUp(): { stop(): number } {
  const here = ticker();
  const there = childrenWaited();
  return { stop: () => here.stop() + there.stop() };
}
async function soonAfterLetGo<T>(p: Promise<T>, what: string): Promise<T | string> {
  const c = heldUp();
  const t = performance.now();
  const got = await within(HANG, p);
  const took = performance.now() - t;
  const late = c.stop();
  if (got !== "not in time" && took - late > LET_GO_TO_DONE) throw new Error(`${what}: ${took.toFixed(0)} ms after the lock was let go of (held up ${late.toFixed(0)} ms, as a timer here ran late and a thread of Chrome's waited for a core)`);
  return got;
}
async function eventuallySoonAfterLetGo(f: () => boolean | Promise<boolean>, what: string): Promise<void> {
  await soonAfterLetGo(eventually(f, what, HANG), what);
}
async function eventually(f: () => boolean | Promise<boolean>, what = "", ms = 10000): Promise<void> {
  for (const until = Date.now() + ms; Date.now() < until; await sleep(20)) if (await f()) return;
  throw new Error(`not in time: ${what}`);
}
function expectEqual<T>(got: T, want: T, what = ""): void {
  if (JSON.stringify(got) !== JSON.stringify(want)) throw new Error(`${what}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
}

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

async function reload(p: Page): Promise<void> {
  await p.evaluate("window.__old = 1, 1");
  await p.cdp("Page.reload");
  await eventually(async () => (await p.evaluate("typeof window.zsp === 'object' && window.__old === undefined").catch(() => false)) === true, "loaded again");
}

async function navigate(p: Page, path: string): Promise<void> {
  const r = await p.cdp<{ errorText?: string }>("Page.navigate", { url: new URL(path, origin).href });
  if (r.errorText) throw new Error(`navigating to ${path}: ${r.errorText}`);
}
async function back(p: Page): Promise<void> {
  const { currentIndex, entries } = await p.cdp<{ currentIndex: number; entries: { id: number }[] }>("Page.getNavigationHistory");
  if (currentIndex < 1) throw new Error("nothing to go back to");
  await p.cdp("Page.navigateToHistoryEntry", { entryId: entries[currentIndex - 1].id });
}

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
interface Silent {
  url: string;
  silence(): void;
  to(address: string): void;
  browsers(): { made: number; open: number; first: boolean };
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
      from.resume();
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
async function killed(p: ChildProcess): Promise<void> {
  if (p.exitCode !== null || p.signalCode !== null) return;
  const exited = new Promise((done) => p.once("exit", done));
  p.kill("SIGKILL");
  await exited;
}

const tests: Record<string, () => Promise<void>> = {
  async tab_frozen_leader() {
    const leader = await page();
    await call(leader, "device", "fz");
    await call(leader, "create", "fz");
    const follower = await page();
    await call(follower, "device", "fz");
    await call(follower, "put", "fz", "notes", ["one"]);
    await leader.cdp("Page.setWebLifecycleState", { state: "frozen" });
    expectEqual(await within(HANG, call(follower, "put", "fz", "notes", ["two"]).then(() => "written")), "written", "written while the leader is frozen");
    await leader.cdp("Page.setWebLifecycleState", { state: "active" });
    await call(leader, "put", "fz", "notes", ["three"]);
    expectEqual((await call<string[]>(follower, "titles", "fz", "notes", 3)).join(), "one,two,three", "and by the leader, thawed");
  },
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
    expectEqual(await within(HANG, call(follower, "put", "bf", "notes", ["two"]).then(() => "written")), "written", "written while it is cached");
    await eventually(async () => (await leader.evaluate("location.pathname").catch(() => "")) === "/elsewhere", "it is elsewhere");
    await leader.evaluate("window.__left = 1, 1");
    await back(leader);
    await eventually(async () => (await leader.evaluate("typeof window.zsp === 'object' && window.__left === undefined").catch(() => false)) === true, "it is back");
    const restored = (await leader.evaluate("window.__cached === 1")) === true;
    console.log(`     back ${restored ? "from the back/forward cache" : "loaded again, the browser having let go of what it cached"}`);
    if (!restored) await call(leader, "device", "bf");
    await call(leader, "put", "bf", "notes", ["three"]);
    expectEqual((await call<string[]>(follower, "titles", "bf", "notes", 3)).join(), "one,two,three", "and by the leader, back");
  },
  async tab_frozen_next() {
    const leader = await page();
    await call(leader, "device", "fn");
    await call(leader, "create", "fn");
    const frozen = await page();
    await call(frozen, "device", "fn");
    const last = await page();
    await call(last, "device", "fn");
    await call(last, "put", "fn", "notes", ["one"]);
    const closed = await holderOf(last, "fn");
    await frozen.cdp("Page.setWebLifecycleState", { state: "frozen" });
    await gone(leader);
    const writing = call(last, "put", "fn", "notes", ["two"]).then(() => "written");
    await letGoBy(last, "fn", closed, "the closed leader");
    expectEqual(await soonAfterLetGo(writing, "written with the next in line frozen"), "written", "written with the next in line frozen, once the closed leader let go");
    await frozen.cdp("Page.setWebLifecycleState", { state: "active" });
    expectEqual((await call<string[]>(frozen, "titles", "fn", "notes", 2)).join(), "one,two", "and the frozen one has it all, thawed");
  },
  async tab_reload_storm() {
    const p = await page();
    const watcher = await page();
    await call(p, "device", "rs");
    await call(p, "create", "rs");
    const put: string[] = [];
    for (const lag of [0, 150]) {
      await p.preamble(files({ who: `lag ${lag}`, lag }));
      for (let i = 0; i < 8; i++) {
        await reload(p);
        if (i % 2 === 1) {
          void call(p, "device", "rs").catch(() => {});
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
  async tab_away_back() {
    const leader = await page();
    const follower = await page();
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
    const writing = call(follower, "put", "ab", "notes", ["two"]).then(() => "written");
    await letGoBy(follower, "ab", leaderHeld, "the leader that left");
    expectEqual(await soonAfterLetGo(writing, "written while it is away"), "written", "written while it is away");
    const closedAll = (f?: { opened: number; closed: number }) => f !== undefined && f.opened > 0 && f.closed === f.opened;
    await eventually(async () => closedAll((await filesSaid(follower, "leader"))[0])).catch(() => {});
    const [had] = await filesSaid(follower, "leader");
    if (!had || had.opened === 0 || had.closed !== had.opened) throw new Error(`the leader's worker, stopped as its tab left, closed ${had?.closed} of the ${had?.opened} files it opened itself`);
    await eventually(async () => (await leader.evaluate("location.pathname").catch(() => "")) === "/elsewhere", "it is elsewhere");
    await leader.preamble(files({ who: "leader again", lag: 150 }));
    await back(leader);
    await eventually(async () => (await leader.evaluate("typeof window.zsp === 'object' && location.pathname === '/'").catch(() => false)) === true, "it is back");
    const restored = (await leader.evaluate("window.__here === 1")) === true;
    console.log(`     back ${restored ? "from the back/forward cache" : "loaded again"}`);
    if (!restored) await call(leader, "device", "ab");
    await call(leader, "put", "ab", "notes", ["three"]);
    await follower.evaluate("setTimeout(() => { for (const t = performance.now(); performance.now() - t < 500; ); }), 1");
    const followerHeld = await holderOf(leader, "ab");
    await gone(follower);
    await letGoBy(leader, "ab", followerHeld, "the closed follower");
    let again: { opened: number; held: number }[] = [];
    await eventuallySoonAfterLetGo(async () => (again = await filesSaid(leader, "leader again")).some((f) => f.opened > 0), "the leader has the store again");
    if (!again.some((f) => f.held > 0)) throw new Error("the files were not held after the follower went, as the test meant them to be");
    await call(leader, "put", "ab", "notes", ["four"]);
    expectEqual((await call<string[]>(leader, "titles", "ab", "notes", 4)).join(), "one,two,three,four");
  },
  async tab_worker_threw() {
    const p = await page();
    await p.preamble(files({ who: "threw" }));
    await call(p, "device", "tw");
    await call(p, "create", "tw");
    await call(p, "put", "tw", "notes", ["one"]);
    await call(p, "throwInWorker");
    const closedAll = (f?: { opened: number; closed: number }) => f !== undefined && f.opened > 0 && f.closed === f.opened;
    await eventually(async () => closedAll((await filesSaid(p, "threw"))[0])).catch(() => {});
    const [had] = await filesSaid(p, "threw");
    if (!closedAll(had)) throw new Error(`the worker that threw closed ${had?.closed} of the ${had?.opened} files it opened itself`);
    expectEqual(await within(HANG, call(p, "put", "tw", "notes", ["two"]).then(() => "written")), "written", "written after the worker threw");
    expectEqual((await call<string[]>(p, "titles", "tw", "notes", 2)).join(), "one,two");
  },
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
    const control = heldUp();
    const t = performance.now();
    const said = await within(HANG, call<string>(p, "deviceOrError", "kw"));
    const took = performance.now() - t;
    const late = control.stop();
    if (!said.startsWith("StoreLocked (StoreLocked): ")) throw new Error(`a store whose files are held for ever: ${said}`);
    console.log(`     said to be locked in ${took.toFixed(0)} ms: ${said}`);
    if (took - late > 6000) throw new Error(`said to be locked only after ${took.toFixed(0)} ms, held up ${late.toFixed(0)} ms, as a timer here ran late and a thread of Chrome's waited for a core`);
    await p.preamble(undefined);
    expectEqual(await call<string>(p, "deviceOrError", "kw"), "ok", "opened once its files are let go of");
    expectEqual((await call<string[]>(p, "titles", "kw", "notes", 2)).join(), "one,two");
  },
  async tab_open_fails() {
    const a = await page();
    await a.preamble(files({ who: "failing", slow: 100, slowLog: 2000, failCut: true }));
    const b = await page();
    await b.preamble(files({ who: "next" }));
    const failing = call<string>(a, "deviceOrError", "of");
    await eventually(async () => (await filesSaid(b, "failing")).some((f) => f.opened > 0), "the first has the store");
    const next = call<string>(b, "deviceOrError", "of");
    const failed = await failing;
    if (!/the disk is full/.test(failed)) throw new Error(`opened as it was made to fail: ${failed}`);
    const first = await next;
    if (first !== "ok") expectEqual(await call<string>(b, "deviceOrError", "of"), "ok", "the next in line opened the store");
    const [f] = await filesSaid(b, "failing");
    const n = await filesSaid(b, "next");
    if (n.length === 0) throw new Error("the next in line opened no file");
    expectEqual(n.reduce((k, x) => k + x.held, 0), 0, "the next in line found a file held: the lock was let go of with a file open or being opened");
    if (!f || f.opened !== 12 || f.closed !== f.opened) throw new Error(`the failing worker closed ${f?.closed} of ${f?.opened} files, of 12: it let go of the store with one being opened`);
    await call(b, "create", "of");
    await call(b, "put", "of", "notes", ["one"]);
  },
  async tab_hung_leader() {
    const leader = await page();
    await call(leader, "device", "hl");
    await call(leader, "create", "hl");
    await call(leader, "put", "hl", "notes", ["one"]);
    const worker = leader.workers[leader.workers.length - 1];
    await leader.cdp("Debugger.enable", {}, worker);
    await leader.cdp("Debugger.pause", {}, worker);
    const other = await page();
    const t = performance.now();
    const said = await within(HANG, call<string>(other, "deviceOrError", "hl"));
    const took = performance.now() - t;
    console.log(`     said to be locked in ${took.toFixed(0)} ms: ${said}`);
    if (!said.startsWith("StoreLocked (StoreLocked): ")) throw new Error(`a store held by a tab that answers nothing: ${said}`);
    await leader.cdp("Debugger.resume", {}, worker);
    await leader.cdp("Debugger.disable", {}, worker);
    expectEqual(await call<string>(other, "deviceOrError", "hl"), "ok", "opened once the other is back");
    await call(other, "put", "hl", "notes", ["two"]);
    expectEqual((await call<string[]>(other, "titles", "hl", "notes", 2)).join(), "one,two");
  },
  async tab_crashed_leader() {
    const p = await page();
    await call(p, "device", "rk");
    await call(p, "create", "rk");
    await call(p, "put", "rk", "notes", ["one", "two"]);
    const next = await page();
    await call(next, "device", "rk");
    await call(next, "put", "rk", "notes", ["three"]);
    void p.cdp("Page.crash").catch(() => {});
    const survived = (await within(2000, next.evaluate<number>("1"))) === 1;
    console.log(`     the leader's renderer crashed, ${survived ? "the next in line's renderer another" : "and the next in line's with it"}`);
    const after = await page();
    const crashed = performance.now();
    const opened = await within(HANG, call<string>(after, "deviceOrError", "rk"));
    const told = survived ? await within(2000, call<string[]>(next, "failures")) : [];
    console.log(`     a tab opened after was answered ${(performance.now() - crashed).toFixed(0)} ms later; the next in line was told ${JSON.stringify(told)}`);
    if (opened !== "ok") {
      if (!opened.startsWith("StoreLocked (StoreLocked): the store is held by something that does not answer")) throw new Error(`opened once the leader crashed: ${opened}`);
      console.log("     the crashed renderer's lock was never let go of: said to be locked");
      return;
    }
    expectEqual(await within(HANG, call(after, "put", "rk", "notes", ["four"]).then(() => "written")), "written", "written once the leader crashed");
    expectEqual((await call<string[]>(after, "titles", "rk", "notes", 4)).join(), "one,two,three,four");
  },
  async tab_frozen_closing() {
    const leader = await page();
    await leader.preamble(files({ who: "closing", slowLog: 4000 }));
    await call(leader, "device", "zc");
    await call(leader, "create", "zc");
    await leader.evaluate("window.__closed = window.zsp.close('zc'), 1");
    const other = await page();
    await sleep(50);
    await leader.cdp("Page.setWebLifecycleState", { state: "frozen" });
    const c = heldUp();
    const t = performance.now();
    const said = await within(HANG, call<string>(other, "deviceOrError", "zc"));
    const took = performance.now() - t;
    const late = c.stop();
    expectEqual(said, "ok", "opened while the other, frozen as it closed the device, let go of it");
    if (took - late > 2500) throw new Error(`opened only after ${took.toFixed(0)} ms (held up ${late.toFixed(0)} ms, as a timer here ran late and a thread of Chrome\'s waited for a core), the other frozen holding the store`);
    await leader.cdp("Page.setWebLifecycleState", { state: "active" });
    await leader.evaluate("window.__closed");
  },
  async tab_hidden_durable() {
    const writer = await page();
    await call(writer, "device", "hd");
    await call(writer, "create", "hd");
    await call(writer, "put", "hd", "warm", ["its client ready"]);
    await call(writer, "timeHidden", "hd");
    await call(writer, "type", "hd", "docs", ["typed ", "before ", "the tab was hidden"]);
    const other = await page();
    await eventually(async () => (await call<number>(writer, "hiddenTook")) >= 0, "all it typed is acknowledged, the tab hidden");
    console.log(`     sealed, delivered and durable ${(await call<number>(writer, "hiddenTook")).toFixed(1)} ms after the tab was hidden`);
    const writerHeld = await holderOf(other, "hd");
    await writer.cdp("Page.setWebLifecycleState", { state: "frozen" });
    await gone(writer);
    await letGoBy(other, "hd", writerHeld, "the thrown-away writer");
    expectEqual(await soonAfterLetGo(call<string>(other, "deviceOrError", "hd"), "the next tab has the store"), "ok", "the next tab has the store, once the thrown-away one let go");
    expectEqual(await call<string[]>(other, "bodies", "hd", "docs"), ["typed before the tab was hidden"], "what was typed before the tab was hidden, after it was thrown away");
  },
  async tab_frozen_draining() {
    const leader = await page();
    await call(leader, "device", "fd");
    await call(leader, "create", "fd");
    await call(leader, "put", "fd", "warm", ["its client ready"]);
    const follower = await page();
    await call(follower, "device", "fd");
    await call(follower, "put", "fd", "notes", ["one"]);
    await call(leader, "type", "fd", "docs", ["typed after the tab was hidden"]);
    await leader.cdp("Page.setWebLifecycleState", { state: "frozen" });
    const c = heldUp();
    const t = performance.now();
    void call(follower, "put", "fd", "notes", ["two"]).catch(() => {});
    const said = await within(HANG, call<string>(follower, "memberOrError", "fd"));
    const took = performance.now() - t;
    const late = c.stop();
    console.log(`     another tab, its leader frozen as it drained, was answered in ${took.toFixed(0)} ms: ${said}`);
    const locked = said.startsWith("error: the store is held by something that does not answer");
    if (!locked && !["true", "false"].includes(said)) throw new Error(`another tab, its leader frozen as it drained: ${said}`);
    if (locked && took - late > 3 * 3000 + 3000) throw new Error(`told the store is locked only after ${took.toFixed(0)} ms (held up ${late.toFixed(0)} ms, as a timer here ran late and a thread of Chrome\'s waited for a core)`);
    await leader.cdp("Page.setWebLifecycleState", { state: "active" });
    await eventually(async () => (await call<string>(follower, "putOrError", "fd", "notes", ["three"])) === "written", "written once the leader thawed", HANG);
    expectEqual((await call<string[]>(follower, "titles", "fd", "notes", 3)).join(), "one,two,three", "what it wrote meanwhile, once the leader thawed");
    let seen: string[] = [];
    await eventually(async () => (seen = await call<string[]>(follower, "bodies", "fd", "docs")).join() === "typed after the tab was hidden", "what was typed after the tab was hidden, once it thawed", HANG).catch((e) => {
      throw new Error(`${e.message}: ${JSON.stringify(seen)}`);
    });
  },
  async tab_discarded_draining() {
    const leader = await page();
    await call(leader, "device", "dd");
    await call(leader, "create", "dd");
    await call(leader, "put", "dd", "warm", ["its client ready"]);
    const follower = await page();
    await call(follower, "device", "dd");
    await call(follower, "put", "dd", "notes", ["one"]);
    const leaderHeld = await holderOf(follower, "dd");
    await call(leader, "type", "dd", "docs", ["typed after the tab was hidden"]);
    const worker = leader.workers[leader.workers.length - 1];
    await leader.cdp("Debugger.enable", {}, worker);
    await leader.cdp("Debugger.pause", {}, worker);
    await leader.cdp("Page.setWebLifecycleState", { state: "frozen" });
    const c = heldUp();
    const t = performance.now();
    void call(follower, "put", "dd", "notes", ["two"]).catch(() => {});
    const said = await within(HANG, call<string>(follower, "memberOrError", "dd"));
    const took = performance.now() - t;
    const late = c.stop();
    console.log(`     another tab, its leader stuck as it drained, was answered in ${took.toFixed(0)} ms: ${said}`);
    const locked = said.startsWith("error: the store is held by something that does not answer");
    if (!locked && !["true", "false"].includes(said)) throw new Error(`another tab, its leader stuck as it drained: ${said}`);
    if (locked && took - late > 3 * 3000 + 3000) throw new Error(`told the store is locked only after ${took.toFixed(0)} ms (held up ${late.toFixed(0)} ms, as a timer here ran late and a thread of Chrome\'s waited for a core)`);
    await gone(leader);
    await letGoBy(follower, "dd", leaderHeld, "the thrown-away leader");
    await eventuallySoonAfterLetGo(async () => ["true", "false"].includes(await call<string>(follower, "memberOrError", "dd")), "answered once the leader was thrown away");
    expectEqual((await call<string[]>(follower, "titles", "dd", "notes", 2)).join(), "one,two", "what it wrote meanwhile, once the leader was thrown away");
  },
  async tab_unheard() {
    const leader = await page();
    await call(leader, "device", "un");
    await call(leader, "create", "un");
    const follower = await page();
    await call(follower, "device", "un");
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
    expectEqual(await within(HANG, call(follower, "put", "un", "notes", ["one"]).then(() => "written")), "written", "written though the first pipe was lost");
  },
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
    await eventually(() => titles === "one", "the relay lets in what presents the credential it was opened with", HANG);
    const c = await page();
    await call(c, "device", "cr");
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
    await call(b, "device", "cr", "second");
    await eventually(() => titles === "one,two", "a credential a newer tab gives is presented", HANG);
    await gone(a);
    await call(c, "put", "cr", "notes", ["three"]);
    await eventually(() => titles === "one,two,three", "the next to run the device presents the newest given", HANG);
    await again("third");
    await call(b, "setCredential", "cr", "third");
    await call(b, "put", "cr", "notes", ["four"]);
    await eventually(() => titles === "one,two,three,four", "one set as the old expires is presented", HANG).catch(async (e) => {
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
    await eventually(() => titles === "one", "the relay lets in what presents the credential it was opened with", HANG);
    watching.close();
    await killed(o.p);
    const rows = async () => JSON.parse(await (await fetch(r.url.replace(/^ws/, "http") + "/" + sid + "?stats")).text()).storage.rowsWritten as number;
    const before = await rows();
    await call(a, "put", "ck", "notes", ["two"]);
    await eventually(async () => (await rows()) > before, "the relay keeps what the device wrote", HANG);
    await sleep(1000);
    await stop(r.p);
    r = await relay("second", port, r.kept);
    await call(a, "setCredential", "ck", "second");
    o = await node("run", owner, "--credential=second");
    watching = watch();
    await eventually(() => titles === "one,two", "what the relay acknowledged before it was started again", HANG).catch(async (e) => {
      const device = await call<string[]>(a, "titles", "ck", "notes", 2).catch((x) => String(x));
      throw new Error(`${e.message}: the device has ${device}; the owner ${titles}`);
    });
    watching.close();
  },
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
    await eventually(async () => (await seen()).sealed, "what a tab typed with its timers held back is sealed", 60000);
    expectEqual((await seen()).now, "typed while held back", "what the reader shows of it, sealed");
  },
  async tab_late_seal() {
    const writer = await page();
    await call(writer, "device", "ls");
    await call(writer, "create", "ls");
    await call(writer, "put", "ls", "warm", ["its client ready"]);
    const reader = await page();
    await call(reader, "device", "ls");
    await call(reader, "watchText", "ls", "docs");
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
    await eventually(async () => (await seen()).dropped, "the reader stops showing live text unconfirmed for ten seconds", HANG);
    const blank = await seen();
    expectEqual({ now: blank.now, sealed: blank.sealed }, { now: "", sealed: false }, "nothing sealed it meanwhile, and the reader shows none of it");
    expectEqual(await evaluate("self.letTimers()"), true, "the worker let its timers go");
    await eventually(async () => (await seen()).sealed, "what was typed is sealed once the worker goes on", 60000);
    expectEqual((await seen()).now, "typed and sealed late", "what the reader shows again, sealed");
  },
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
    const c = heldUp();
    const typedAt = performance.now();
    await eventually(() => call<boolean>(writer, "typedSealed"), "what a client of its own typed with its tab's timers held back is sealed", 60000);
    const sealedIn = performance.now() - typedAt;
    const late = c.stop();
    console.log(`     sealed ${sealedIn.toFixed(0)} ms after it was typed`);
    if (sealedIn - late >= 10000) throw new Error(`sealed ${sealedIn.toFixed(0)} ms after it was typed (held up ${late.toFixed(0)} ms, as a timer here ran late and a thread of Chrome\'s waited for a core): later than a reader shows live text unconfirmed`);
    const seen = () => call<{ shown: string; now: string; dropped: boolean; sealed: boolean }>(reader, "textSeen");
    await eventually(async () => (await seen()).sealed, "and the reader holds it sealed", 60000);
    const reached = performance.now() - typedAt;
    const s = await seen();
    expectEqual(s.now, "typed by a client of its own", "what the reader shows of it");
    if (s.dropped && reached < 9000) throw new Error(`the reader dropped what was sealed ${sealedIn.toFixed(0)} ms after it was typed, and reached it ${reached.toFixed(0)} ms after`);
  },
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
    await call(p, "unwatch", "own", "warm");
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
  async tab_own_client_timer_edges() {
    type Timers = { worker: boolean; broken: boolean; users: number; pending: number };
    const p = await page();
    const given = [0, -1, -1000, "NaN", "-Infinity", "Infinity", 2 ** 31, 2 ** 32 + 5, 0.5];
    const went = await call<{ given: number | string; ours: boolean; page: boolean }[]>(p, "timerDelays", given);
    for (const w of went) if (w.ours !== w.page) throw new Error(`a delay of ${w.given}: the worker's ${w.ours ? "went off" : "did not"}, setTimeout's ${w.page ? "did" : "did not"}`);
    expectEqual(await call<Timers>(p, "timers"), { worker: false, broken: false, users: 0, pending: 0 }, "each let go of");
    const slow = await call<{ took: number; went: boolean; asked: number; left: number }>(p, "timerSlowStart", 1000, 1000);
    if (!slow.went) throw new Error("a timer of a second, asked of a worker a second slow to start, never went off");
    if (!(slow.asked <= slow.left + 1)) throw new Error(`a timer of a second, asked of a worker a second slow to start, was given it as ${slow.asked} ms once it started, with ${slow.left.toFixed(0)} ms of it left: its delay counted from the worker's start`);
    expectEqual(await call<Timers>(p, "timers"), { worker: false, broken: false, users: 0, pending: 0 }, "that let go of too");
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
    expectEqual(await call<string>(p, "ownClientBadHost", "tt"), "no linger here", "a client of a host that throws is not made");
    expectEqual(await call<Timers>(p, "timers"), none, "and takes no share of the worker");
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
    expectEqual(
      await call<{ write: string; closing: string; timers: Timers }>(p, "closeAsWriteDelivered", "tt"),
      { write: "acknowledged", closing: "rejected: the pipe threw as it closed", timers: none },
      "closed with a write on its way, its pipe throwing as it is let go of",
    );
  },
  async tab_own_client_of_device() {
    type Timers = { worker: boolean; broken: boolean; users: number; pending: number };
    const p = await page();
    await call(p, "device", "od");
    await call(p, "create", "od");
    await call(p, "countTimerWorker");
    await call(p, "ownClient", "od", "own", false, 600000, true);
    await call(p, "put", "own", "warm", ["its client ready"]);
    await call(p, "watch", "own", "warm", 10);
    await call(p, "unwatch", "own", "warm");
    await call(p, "holdTimers");
    await call(p, "type", "own", "docs", ["typed ", "by a client of the device's connect"]);
    await eventually(() => call<boolean>(p, "typedSealed"), "what a client of its own, of a device's connect, typed with its tab's timers held back is sealed", 60000);
    expectEqual(await call<Timers>(p, "timers"), { worker: false, broken: false, users: 0, pending: 0 }, "the page's timer worker, of a client on a device's connect");
    expectEqual((await call<{ made: number }>(p, "timerTraffic")).made, 0, "timer workers made");
    await call(p, "closeClient", "own");
  },
  async tab_own_client_no_worker() {
    const p = await page("no-workers");
    await call(p, "device", "nw");
    await call(p, "create", "nw");
    await call(p, "ownClient", "nw", "own");
    await call(p, "put", "own", "warm", ["its client ready"]);
    await call(p, "type", "own", "docs", ["typed ", "with no timer worker"]);
    await eventually(() => call<boolean>(p, "typedSealed"), "what a client of its own typed with no timer worker is sealed");
    const t = await call<{ worker: boolean; broken: boolean; users: number; pending: number }>(p, "timers");
    expectEqual({ worker: t.worker, broken: t.broken, users: t.users }, { worker: false, broken: true, users: 1 }, "kept by the page's timers");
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
    const r = await page();
    await call(r, "device", "nx");
    await call(r, "create", "nx");
    await call(r, "noWorkers");
    await call(r, "ownClient", "nx", "own");
    await call(r, "put", "own", "warm", ["its client ready"]);
    await call(r, "type", "own", "docs", ["typed ", "with no Worker"]);
    await eventually(() => call<boolean>(r, "typedSealed"), "what a client of its own typed with no Worker is sealed");
    expectEqual(await call<{ worker: boolean; broken: boolean; users: number; pending: number }>(r, "timers"), { worker: false, broken: false, users: 0, pending: 0 }, "kept by the page's timers, with no share");
    const s = await page("no-workers");
    expectEqual(await call<string[]>(s, "timerOrder", 0), ["due at once", "due in 20 ms"], "the order of timers asked for as the worker is refused");
  },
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
    await eventually(() => titles === "one", "the relay lets in what presents the credential it was opened with", HANG);
    watching.close();
    way.silence();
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
    await eventually(() => titles === "one,two", "one set as the relay went without a word is presented, to the one in its place", HANG);
    console.log(`     presented, and what was written after delivered, ${Date.now() - t} ms after it was set`);
    await eventually(() => way.browsers().open === 1, "the session before given up on", HANG);
    expectEqual({ ...way.browsers(), most: way.most() }, { made: 2, open: 1, first: false, most: 2 }, "the device's connections with the relays");
    await call(a, "put", "cu", "notes", ["three"]);
    await eventually(() => titles === "one,two,three", "what is written after, through what took its place", HANG);
    watching.close();
  },
  async tab_credential_answered() {
    const r = await relay("");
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
    await eventually(() => titles === "one", "what the device wrote, through the relay", HANG);
    expectEqual(way.browsers(), { made: 1, open: 1, first: true }, "the device's sessions with the relay");
    await call(a, "setCredential", "ca", "second");
    await call(a, "put", "ca", "notes", ["two"]);
    await eventually(() => titles === "one,two", "what the device wrote after", HANG);
    await eventually(() => way.browsers().open === 1, "what was dialled meanwhile let go of, if anything was", HANG);
    expectEqual({ ...way.browsers(), most: way.most() }, { made: 1, open: 1, first: true, most: 1 }, "the device's sessions with the relay, a credential set as it answers");
    const made = way.browsers().made;
    for (let i = 0; i < 3; i++) await call(await page(), "device", "ca", "second");
    await sleep(3000);
    expectEqual(way.browsers(), { made, open: 1, first: true }, "the device's sessions with the relay, three tabs opened with the credential it has");
    watching.close();
  },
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
    await eventually(() => titles === "one", "the relay lets in what presents the credential it was opened with", HANG);
    const b = await page();
    await call(b, "device", "cl");
    await gone(a);
    await again("first");
    await call(b, "put", "cl", "notes", ["two"]);
    await eventually(() => titles === "one,two", "a tab opened after a credential was given presents it", HANG);
    said.length = 0;
    await call(b, "shout", "cl", null);
    await call(b, "shout", "cl", 7);
    await call(b, "shout", "cl", { failed: 5 });
    await call(b, "shout", "cl", { credential: "poison", at: Number.MAX_VALUE, by: "z" });
    await call(b, "shout", "cl", { credential: "poison", at: Date.now() + 2 ** 41, by: "z" });
    await call(b, "shout", "cl", { credential: "poison", at: 2 ** 52, by: "z" });
    const c = await page();
    await call(c, "device", "cl", "first");
    await again("second");
    await call(b, "setCredential", "cl", "second");
    await call(b, "put", "cl", "notes", ["three"]);
    await eventually(() => titles === "one,two,three", "a credential given after nonsense was said is presented", HANG);
    await c.cdp("Page.setWebLifecycleState", { state: "frozen" });
    await c.cdp("Page.setWebLifecycleState", { state: "active" });
    await call(c, "member", "cl");
    await again("second");
    await call(b, "put", "cl", "notes", ["four"]);
    await eventually(() => titles === "one,two,three,four", "what a tab back from being frozen gave before is not taken as newer", HANG);
    const back = "(() => { const was = Date.now; Date.now = () => was() - 300000; return 1; })()";
    for (const p of [b, c]) {
      await p.evaluate(back);
      await p.cdp("Runtime.evaluate", { expression: back }, p.workers[p.workers.length - 1]);
    }
    await again("third");
    await call(c, "setCredential", "cl", "third");
    await call(b, "put", "cl", "notes", ["five"]);
    await eventually(() => titles.split(",").includes("five"), "what is given after the clock was set back is presented", HANG);
    expectEqual(said.filter((l) => /uncaught/i.test(l)), [], "nonsense on the channel was thrown at");
    watching?.close();
  },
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
    await a.evaluate("(() => { const was = Date.now; Date.now = () => was() + 300000; return 1; })()");
    const { key } = await call<{ key: string }>(a, "device", "cc", "first");
    zspd("admit", owner, key, "1");
    await call(a, "join", "cc", sid, via);
    await call(a, "put", "cc", "notes", ["one"]);
    await eventually(() => titles === "one", "the relay lets in what presents the credential it was opened with", HANG);
    const d = await page();
    await call(d, "device", "cc");
    await again("second");
    await call(d, "setCredential", "cc", "second");
    await call(d, "put", "cc", "notes", ["two"]);
    await eventually(() => titles.split(",").includes("two"), "what a tab whose clock is behind gives is taken as newer", HANG);
    await again("third");
    const paused = d.workers[d.workers.length - 1];
    await d.cdp("Debugger.enable", {}, paused);
    await d.cdp("Debugger.pause", {}, paused);
    await call(d, "setCredentialAndFreeze", "cc", "third");
    await call(d, "put", "cc", "notes", ["two again"]);
    await eventually(() => titles.split(",").includes("two again"), "a credential given as its tab was put away is given by its next worker", HANG);
    await gone(a);
    await again("third");
    await call(d, "put", "cc", "notes", ["three"]);
    await eventually(() => titles.split(",").includes("three"), "and it is presented by the tab whose clock is behind, running it", HANG);
    const e = await page();
    await e.evaluate("(() => { const was = Date.now; Date.now = () => was() - 600000; return 1; })()");
    await call(e, "device", "cc");
    await gone(d);
    await again("third");
    await call(e, "put", "cc", "notes", ["four"]);
    await eventually(() => titles.split(",").includes("four"), "a tab whose clock is behind presents the newest given, given ahead of it", HANG);
    const g = await page();
    await g.evaluate("(() => { const was = Date.now; Date.now = () => was() + 300000; return 1; })()");
    await call(g, "device", "cc", "first");
    const f = await page();
    await call(f, "device", "cc", "fourth");
    await again("fourth");
    await call(e, "put", "cc", "notes", ["five"]);
    await eventually(() => titles.split(",").includes("five"), "a credential a tab opened with, given behind another, is given as newer", HANG);
    for (const p of [e, f, g]) await p.cdp("Page.setWebLifecycleState", { state: "frozen" });
    for (const p of [e, f, g]) await p.cdp("Page.setWebLifecycleState", { state: "active" });
    for (const p of [e, f, g]) await call(p, "member", "cc");
    await again("fourth");
    await call(e, "put", "cc", "notes", ["six"]);
    await eventually(() => titles.split(",").includes("six"), "and still once all are put away and back", HANG);
    watching?.close();
  },
  async tab_close_follower() {
    const leader = await page();
    await call(leader, "device", "cf");
    await call(leader, "create", "cf");
    const follower = await page();
    await call(follower, "device", "cf");
    await call(follower, "put", "cf", "notes", ["one"]);
    expectEqual(await call<boolean>(follower, "closeDevice", "cf"), true, "a client of a closed device was not told");
  },
  async tab_profile_left() {
    const left = mkdtempSync(join(tmpdir(), "zsp-chrome-"));
    writeFileSync(join(left, "Local State"), "{}");
    appendFileSync(LEFT, left + "\n");
    await chrome?.close();
    chrome = await Chrome.launch();
    if (existsSync(left)) throw new Error(`a profile left held was not removed as the next Chrome was launched: ${left}`);
  },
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
        await call(next, "put", store, "notes", ["one"]);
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
  async tab_frozen_lets_go() {
    const leader = await page();
    const next = await page();
    await leader.preamble(files({ who: "frozen" }));
    await call(leader, "device", "fl");
    await call(leader, "create", "fl");
    await call(leader, "put", "fl", "notes", ["one"]);
    await call(next, "device", "fl");
    await call(next, "put", "fl", "notes", ["two"]);
    await next.evaluate(`window.__left = 0; new BroadcastChannel("zsp:fl").onmessage = (e) => e.data && e.data.left && window.__left++; 1`);
    const c = heldUp();
    const t = performance.now();
    await leader.cdp("Page.setWebLifecycleState", { state: "frozen" });
    expectEqual(await within(HANG, call(next, "put", "fl", "notes", ["three"]).then(() => "written")), "written", "written once the leader's tab was frozen");
    const took = performance.now() - t;
    const late = c.stop();
    console.log(`     the next tab wrote ${took.toFixed(0)} ms after the leader's tab was frozen`);
    if (took - late > 3000) throw new Error(`the next tab wrote only after ${took.toFixed(0)} ms (held up ${late.toFixed(0)} ms, as a timer here ran late and a thread of Chrome\'s waited for a core)`);
    await eventually(async () => (await next.evaluate<number>("window.__left")) > 0, "the frozen tab's worker said it left", HANG);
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
    await call(next, "put", "cb", "notes", ["two"]);
    const closed = await holderOf(next, "cb");
    if (!closed) throw new Error("nobody held the store before the leader's tab was closed");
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
    const c = heldUp();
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
    await eventuallySoonAfterLetGo(() => wrote >= 0, "written once the closed tab's lock was let go of");
    await eventually(() => askedTook >= 0, "answered, or told the store is locked", HANG);
    c.stop();
    type Use = { first: number; last: number };
    const probe = await next.evaluate<{ lastOld: number; firstNew: number; wrote: number; queries: number; closed: Use; next: Use }>(
      `(() => { const p = window.lockProbe; p.stop = true; return { lastOld: p.lastOld, firstNew: p.firstNew, wrote: p.wrote, queries: p.queries, ...window.fileTimes }; })()`,
    );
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
    if (askedTook - askedLate > 3 * 3000 + 3000) throw new Error(`answered only after ${askedTook.toFixed(0)} ms (held up ${askedLate.toFixed(0)} ms, as a timer here ran late and a thread of Chrome\'s waited for a core)`);
    expectEqual((await call<string[]>(next, "titles", "cb", "notes", 3)).join(), "one,two,three", "everything written, the leader's tab closed");
  },
  async tab_gone_asking() {
    const leader = await page();
    await call(leader, "device", "ga");
    await call(leader, "create", "ga");
    const follower = await page();
    await call(follower, "device", "ga");
    expectEqual(await call<string>(follower, "scopeOrError", "ga"), "2");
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

const GRACE = 3;
const held: Record<string, () => Promise<void>> = {
  async tab_hidden_ask() {
    const p = await page();
    await call(p, "pageNode", 12000, 16);
    await page();
    await sleep(GRACE * 1000 + 1000);
    const ms = await call<number>(p, "pageNodeAsk", 20000);
    console.log(`     a question of 12000 rows answered in ${ms.toFixed(0)} ms in a hidden page`);
    if (ms < 0) throw new Error("a question of a node in a hidden page was not answered in 20 s: held back between its steps");
  },
  async tab_hidden_own_client() {
    const p = await page();
    await call(p, "device", "ho");
    await call(p, "create", "ho");
    await call(p, "ownClient", "ho", "own");
    await call(p, "ownClient", "ho", "paged", true);
    for (const as of ["paged", "own"]) await call(p, "begin", as, "docs");
    await page();
    await sleep(GRACE * 1000 + 1000);
    const at = await call<number>(p, "typeAtMinute", ["paged", "own"], "typed while hidden");
    const sealed = async (as: string) => call<boolean>(p, "begunSealed", as);
    let own = false, paged = false;
    for (const until = Date.now() + 120000; !own && !paged && Date.now() < until; await sleep(5)) [own, paged] = [await sealed("own"), await sealed("paged")];
    const took = Date.now() - at;
    if (!own || paged) throw new Error(`what a client of its own typed in a hidden tab was not sealed before what one keeping the page's time typed: ${own ? "both were" : paged ? "only the other was" : "neither was"} ${took} ms after`);
    console.log(`     sealed ${took} ms after it was typed, by the timer worker; by the page's timers, not yet`);
  },
  async tab_hidden_node() {
    const p = await page();
    await call(p, "pageNode", 2000);
    await page();
    await sleep(GRACE * 1000 + 1000);
    await call(p, "pageNodeRead");
    await sleep(8000);
    const c = heldUp();
    const { rows, ms } = await call<{ rows: number; ms: number }>(p, "pageNodeAnswers");
    const late = c.stop();
    console.log(`     a new client answered in ${ms.toFixed(0)} ms, the reader having ${rows} rows of 2000`);
    if (ms - late > 1000) throw new Error(`a new client of a node in a hidden page was answered after ${ms.toFixed(0)} ms (held up ${late.toFixed(0)} ms, as a timer here ran late and a thread of Chrome\'s waited for a core)`);
  },
};

async function main(): Promise<void> {
  const names = process.argv.slice(2).length > 0 ? process.argv.slice(2) : [...Object.keys(tests), ...Object.keys(held)];
  let failed = 0;
  let throttled: boolean | undefined;
  for (const name of names) {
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
