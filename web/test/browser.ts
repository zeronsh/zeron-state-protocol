import { open, Client, columns, StoreLocked, type Device, type Editor, type State } from "../src/browser.ts";
import { Node, type Connect, type Wire } from "../src/node.ts";
import { MemoryVolume } from "../src/volume.ts";
import { loadModule } from "../src/wasm.ts";
import { holdable, live } from "./live.ts";
import { where } from "../src/ask.ts";
import { binaryFromHex } from "../src/codec.ts";
import { cells } from "../src/client.ts";
import { pageTimers, timerInternals } from "../src/timers.ts";

const devices = new Map<string, Device>();

function slowTimerWorker(lag: number): typeof Worker {
  const Made = globalThis.Worker;
  globalThis.Worker = class extends Made {
    constructor(url: string | URL, options?: WorkerOptions) {
      let script = "";
      if (options?.name === "zsp timers") {
        const x = new XMLHttpRequest();
        x.open("GET", String(url), false);
        x.send();
        script = `{const s=Date.now();while(Date.now()-s<${lag});}\n${x.responseText}`;
      }
      super(script ? URL.createObjectURL(new Blob([script], { type: "text/javascript" })) : url, options);
    }
  };
  return Made;
}

const started: Worker[] = [];
const workerTraffic = { sent: 0, heard: 0 };
const portPost = MessagePort.prototype.postMessage;
(MessagePort.prototype as { postMessage: (...args: unknown[]) => void }).postMessage = function (this: MessagePort, ...args: unknown[]) {
  workerTraffic.sent++;
  return (portPost as (...a: unknown[]) => void).apply(this, args);
};
const PageWorker = Worker;
globalThis.Worker = class extends PageWorker {
  constructor(url: string | URL, options?: WorkerOptions) {
    super(url, options);
    started.push(this);
    this.addEventListener("message", () => void workerTraffic.heard++);
  }
  override postMessage(message: unknown, transfer?: unknown): void {
    workerTraffic.sent++;
    super.postMessage(message, transfer as Transferable[]);
  }
};

const files = new Map<string, { who: string; opened: number; closed: number; held: number }>();
new BroadcastChannel("zsp-files").onmessage = (e) => files.set(e.data.worker, e.data);
const failures: string[] = [];
const asked: string[] = [];

const pipes = new Set<{ wire: Wire; closed: () => void }>();
function breakable(connect: Connect): Connect {
  return (receive, closed) => {
    const wire = connect(receive, closed);
    if (!wire) return undefined;
    const entry = { wire, closed };
    pipes.add(entry);
    return {
      send: (data) => wire.send(data),
      close: () => {
        pipes.delete(entry);
        wire.close();
      },
    };
  };
}

function bridged(url: string): Connect {
  return (receive, closed) => {
    const ws = new WebSocket(url);
    ws.binaryType = "arraybuffer";
    const early: Uint8Array[] = [];
    let gone = false;
    ws.onopen = () => {
      for (const d of early.splice(0)) ws.send(d.slice());
    };
    ws.onmessage = (e) => receive(new Uint8Array(e.data as ArrayBuffer));
    ws.onclose = ws.onerror = () => {
      if (!gone) (gone = true), closed();
    };
    return { send: (data) => (ws.readyState === 1 ? ws.send(data.slice()) : early.push(data.slice())), close: () => ws.close() };
  };
}

export type Side = { device: string } | { bridge: string; token: string };

const Note = { title: columns.string(16) };
const clients = new Map<string, Client>();
const clientOf = (name: string) => {
  let c = clients.get(name);
  if (!c) clients.set(name, (c = devices.get(name)!.client({ linger: 200 })));
  return c;
};
const locals = new Map<string, Client>();
const localOf = (name: string) => {
  let c = locals.get(name);
  if (!c) locals.set(name, (c = devices.get(name)!.local({ linger: 200 })));
  return c;
};
const sleep = (ms: number) => new Promise((done) => setTimeout(done, ms));
const GUARD = 30000;
const windows =new Map<string, { state?: State<typeof Note>; stop: () => void }>();

const Doc = { body: columns.text(17) };
const Big = { more: columns.string(18) };
let hiddenTook = -1;
const editors: Editor[] = [];
let shownText = "", textNow = "", textDropped = false, textRow = "";
let textOf: Client | undefined;
let typed: { c: Client; id: string } | undefined;
const timerTraffic = { made: 0, sent: 0, heard: 0 };
const texts = new Map<string, { c: Client; id: string; editor: Editor }>();
let pageNodeOf: Node | undefined;
let pageNodeRows = 0;

const zsp = {
  async device(name: string, credential?: string, full?: boolean, keep?: { days?: number; bytes?: number }): Promise<{ id: string; key: string; space?: string }> {
    const d = await open({ name, credential, full, keep, onFailure: (e) => failures.push(e.message) });
    devices.set(name, d);
    return { id: d.id, key: d.key, space: d.space };
  },
  async deviceOrError(name: string): Promise<string> {
    clients.delete(name);
    locals.delete(name);
    try {
      await zsp.device(name);
      return "ok";
    } catch (e) {
      return `${(e as Error).name}${e instanceof StoreLocked ? " (StoreLocked)" : ""}: ${(e as Error).message}`;
    }
  },
  async throwInWorker(): Promise<void> {
    started[started.length - 1]?.dispatchEvent(new ErrorEvent("error", { message: "it threw" }));
  },
  async killWorker(name: string): Promise<void> {
    started[started.length - 1]?.terminate();
    clients.delete(name);
    locals.delete(name);
    devices.delete(name);
  },
  async files(): Promise<{ who: string; opened: number; closed: number; held: number }[]> {
    return [...files.values()];
  },
  async deviceWith(name: string, wasm: string): Promise<void> {
    devices.set(name, await open({ name, wasm: new URL(wasm, location.href), onFailure: (e) => failures.push(e.message) }));
  },
  async join(name: string, space: string, relay: { key: string; url: string }): Promise<void> {
    await devices.get(name)!.join(space, relay);
  },
  async setCredentialAndFreeze(name: string, credential: string): Promise<void> {
    const given = devices.get(name)!.setCredential(credential);
    document.dispatchEvent(new Event("freeze"));
    await new Promise((done) => setTimeout(done, 10));
    document.dispatchEvent(new Event("resume"));
    await given;
  },
  async setCredential(name: string, credential: string): Promise<void> {
    await devices.get(name)!.setCredential(credential);
  },
  async member(name: string): Promise<boolean> {
    return devices.get(name)!.member();
  },
  async close(name: string): Promise<void> {
    clients.get(name)?.close();
    clients.delete(name);
    locals.delete(name);
    await devices.get(name)?.close();
    devices.delete(name);
  },
  async serve(name: string, method: string, word: string): Promise<void> {
    const c = clientOf(name);
    for (let i = 0; i < 1000 && !c.may(1, "call"); i++) await sleep(10);
    c.serve(1, method, (call) => (call.send(word), call.finish()));
    const heard = await c.fetch({ scope: 1, table: Note, limit: 1 });
    if (heard.status !== "ready" && heard.status !== "stale") throw new Error(`the node did not answer: ${heard.status}`);
  },
  async request(name: string, method: string, ms: number): Promise<string> {
    const c = clientOf(name);
    for (let i = 0; i < 1000 && !(c.may(1, "call") && c.me()); i++) await sleep(10);
    const answer = c.request(c.me()!.id, 1, method).then(
      (b) => new TextDecoder().decode(b),
      (e: { fault: string }) => "fault " + e.fault,
    );
    return Promise.race([answer, sleep(ms).then(() => "nothing")]);
  },
  async failures(): Promise<string[]> {
    return failures;
  },
  async memberOrError(name: string): Promise<string> {
    return devices.get(name)!.member().then(String, (e: Error) => "error: " + e.message);
  },
  async spaceOf(name: string): Promise<string | undefined> {
    return devices.get(name)!.space;
  },
  async adopt(name: string, roster: number[]): Promise<boolean> {
    return devices.get(name)!.adopt(Uint8Array.from(roster));
  },
  async scopeOrError(name: string): Promise<string> {
    return devices.get(name)!.scope().then(String, (e: Error) => "error: " + e.message);
  },
  async scopeLater(name: string): Promise<void> {
    void devices.get(name)!.scope().then(
      (n) => asked.push(String(n)),
      (e: Error) => asked.push(`error: ${e.name}: ${e.message}`),
    );
  },
  async asked(): Promise<string[]> {
    return asked;
  },
  async create(name: string): Promise<string> {
    return devices.get(name)!.create();
  },
  async putRows(name: string, list: string, n: number): Promise<void> {
    const c = clientOf(name);
    for (let i = 0; i < 1000 && !c.may(1, "write"); i++) await sleep(10);
    for (let at = 0; at < n; at += 500) {
      await c.write(1, (change) => {
        for (let i = at; i < Math.min(n, at + 500); i++) change.insert(Note, list, i + 1, { title: "r".repeat(64) });
      });
    }
  },
  async putLarge(name: string, list: string, size: number): Promise<void> {
    const c = clientOf(name);
    void c.write(1, (change) => change.insert({ v: columns.bytes(16) }, list, Date.now(), { v: new Uint8Array(size).fill(7) }));
  },
  async sendView(name: string): Promise<string> {
    const big = new ArrayBuffer(1024);
    const hello = new Uint8Array(big, 100, 38);
    hello.set([37, 1, 1, 4]);
    let closed = false;
    const wire = devices.get(name)!.connect(() => {}, () => (closed = true))!;
    try {
      wire.send(hello);
    } catch (e) {
      return "threw: " + (e as Error).message;
    }
    await sleep(50);
    wire.close();
    return big.byteLength === 1024 && !closed ? "intact" : "detached";
  },
  async watch(name: string, list: string, size: number, from?: "start"): Promise<void> {
    const w = { state: undefined as State<typeof Note> | undefined, stop: () => {} };
    w.stop = clientOf(name).window({ scope: 1, list, table: Note, size, from }, (s) => (w.state = s)).stop;
    windows.set(`${name}/${list}/${from ?? ""}`, w);
  },
  async seen(name: string, list: string, from?: "start"): Promise<{ titles: string[]; status: string; before: number; after: number } | undefined> {
    const st = windows.get(`${name}/${list}/${from ?? ""}`)?.state;
    return st && { titles: st.rows.map((r) => r.title ?? ""), status: st.status, before: st.before, after: st.after };
  },
  async unwatch(name: string, list: string, from?: "start"): Promise<void> {
    windows.get(`${name}/${list}/${from ?? ""}`)?.stop();
    windows.delete(`${name}/${list}/${from ?? ""}`);
  },
  async usage(name: string): Promise<{ held: number; memory: number }> {
    return devices.get(name)!.usage();
  },
  async timeTail(name: string, list: string, size: number, last: string, ms: number): Promise<number> {
    const t = performance.now();
    let st: State<typeof Note> | undefined;
    const w = clientOf(name).window({ scope: 1, list, table: Note, size }, (s) => (st = s));
    while (!(st?.status === "ready" && st.rows.length >= size && st.rows[st.rows.length - 1].title === last)) {
      if (performance.now() - t > ms) return w.stop(), -1;
      await sleep(5);
    }
    w.stop();
    return performance.now() - t;
  },
  async timeText(name: string, list: string, length: number, ms: number): Promise<number> {
    const t = performance.now();
    let st: State<{ body: ReturnType<typeof columns.text> }> | undefined;
    const w = clientOf(name).window({ scope: 1, list, table: { body: columns.text(17) }, size: 1, from: "start" }, (s) => (st = s));
    while (!(st?.rows[0]?.body.length === length)) {
      if (performance.now() - t > ms) return w.stop(), -1;
      await sleep(5);
    }
    w.stop();
    return performance.now() - t;
  },
  async estimate(): Promise<number> {
    return (await navigator.storage.estimate()).usage ?? 0;
  },
  async localPut(name: string, list: string, titles: string[]): Promise<void> {
    const c = localOf(name);
    for (let i = 0; i < 1000 && !c.may(1, "write"); i++) await sleep(10);
    await c.write(1, (change) => titles.forEach((title, i) => change.insert(Note, list, Date.now() * 1000 + i, { title })));
  },
  async localTitles(name: string, list: string, least: number): Promise<string[]> {
    let state: State<typeof Note> | undefined;
    const w = localOf(name).window({ scope: 1, list, table: Note, size: 1000 }, (s) => (state = s));
    for (let i = 0; i < 1000 && !(state && state.status !== "loading" && state.rows.length >= least); i++) await sleep(10);
    w.stop();
    return state ? state.rows.map((r) => r.title ?? "") : [];
  },
  async localFromClient(name: string, list: string, least: number): Promise<string[]> {
    const own = devices.get(name)!.client({ linger: 50 });
    const c = own.local();
    let state: State<typeof Note> | undefined;
    const w = c.window({ scope: 1, list, table: Note, size: 1000 }, (s) => (state = s));
    for (let i = 0; i < 1000 && !(state && state.status !== "loading" && state.rows.length >= least); i++) await sleep(10);
    w.stop();
    await Promise.all([c.close(), own.close()]);
    return state ? state.rows.map((r) => r.title ?? "") : [];
  },
  async localIdle(name: string, list: string, ms: number): Promise<{ sent: number; heard: number }> {
    const w = localOf(name).window({ scope: 1, list, table: Note, size: 10 }, () => {});
    await sleep(500);
    const before = { ...workerTraffic };
    await sleep(ms);
    const traffic = { sent: workerTraffic.sent - before.sent, heard: workerTraffic.heard - before.heard };
    await localOf(name).write(1, (change) => change.insert(Note, list + " counted", 1, { title: "counted" }));
    if (workerTraffic.sent === before.sent + traffic.sent) throw new Error("a write passed nothing between the page and its workers: the measure measures nothing");
    w.stop();
    return traffic;
  },
  async localClose(name: string): Promise<void> {
    await locals.get(name)?.close();
    locals.delete(name);
  },
  async put(name: string, list: string, titles: string[]): Promise<void> {
    const c = clientOf(name);
    for (let i = 0; i < 1000 && !c.may(1, "write"); i++) await sleep(10);
    await c.write(1, (change) => titles.forEach((title, i) => change.insert(Note, list, Date.now() * 1000 + i, { title })));
  },
  async titles(name: string, list: string, least: number): Promise<string[]> {
    let state: State<typeof Note> | undefined;
    const w = clientOf(name).window({ scope: 1, list, table: Note, size: 1000 }, (s) => (state = s));
    for (let i = 0; i < 1000 && !(state && state.status !== "loading" && state.rows.length >= least); i++) await sleep(10);
    w.stop();
    return state ? state.rows.map((r) => r.title ?? "") : [];
  },
  async benchOpen(name: string): Promise<{ key: string; opened: number }> {
    const t = performance.now();
    const d = await open({ name });
    devices.set(name, d);
    return { key: d.key, opened: performance.now() - t };
  },
  async benchRun(name: string, rows: number, other?: string): Promise<Record<string, number>> {
    const median = (xs: number[]) => [...xs].sort((a, b) => a - b)[Math.floor(xs.length / 2)];
    const M = { author: columns.string(16), body: columns.text(17), stars: columns.number(18) };
    const c = clientOf(name);
    for (let i = 0; i < 2000 && !c.may(1, "write"); i++) await sleep(5);
    const writes: number[] = [];
    for (let i = 0; i < 100; i++) {
      const t = performance.now();
      await c.write(1, (ch) => ch.insert(M, "chat", i, { author: "wing", stars: i }));
      writes.push(performance.now() - t);
    }
    let t = performance.now();
    const all: Promise<void>[] = [];
    for (let i = 0; i < rows; i += 1000)
      all.push(c.write(1, (ch) => {
        for (let k = i; k < i + 1000 && k < rows; k++) ch.insert(M, "big", k, { author: "author " + (k % 100), stars: k, body: "the quick brown fox " + k });
      }));
    await Promise.all(all);
    const bulk = performance.now() - t;
    const pages: number[] = [];
    for (let i = 0; i < 20; i++) {
      const fresh = new Client({ connect: devices.get(name)!.connect });
      while (!fresh.ready) await sleep(0);
      t = performance.now();
      await new Promise<void>((done) => {
        const w = fresh.window({ scope: 1, list: "big", table: M, size: 50 }, (st) => {
          if (st.status === "ready" && st.rows.length === 50) (pages.push(performance.now() - t), w.stop(), done());
        });
      });
      fresh.close();
    }
    let id = "";
    await c.write(1, (ch) => (id = ch.insert(M, "tokens", 1, {})));
    const reader = new Client({ connect: devices.get(name)!.connect });
    const far = other ? new Client({ connect: devices.get(other)!.connect }) : undefined;
    let there = "";
    far?.window({ scope: 1, list: "tokens", table: M }, (st) => (there = st.rows[0]?.body ?? ""));
    let shown = "";
    reader.window({ scope: 1, list: "tokens", table: M }, (st) => (shown = st.rows[0]?.body ?? ""));
    for (let i = 0; i < 2000 && !reader.ready; i++) await sleep(1);
    await sleep(100);
    const editor = c.text(id, M.body);
    const tokens: number[] = [];
    let said = "";
    const turn = () => new Promise<void>((done) => { const ch = new MessageChannel(); ch.port1.onmessage = () => done(); ch.port2.postMessage(0); });
    for (let i = 0; i < 200; i++) {
      said += `token${i} `;
      t = performance.now();
      editor.append(`token${i} `);
      while (shown !== said) await turn();
      tokens.push(performance.now() - t);
    }
    const across: number[] = [];
    if (far) {
      for (let i = 0; i < 2000 && there !== said; i++) await sleep(5);
      for (let i = 0; i < 200; i++) {
        said += `far${i} `;
        t = performance.now();
        editor.append(`far${i} `);
        while (there !== said) await turn();
        across.push(performance.now() - t);
      }
      far.close();
    }
    editor.close();
    reader.close();
    return { write: median(writes), bulk, page: median(pages), token: median(tokens), across: far ? median(across) : NaN };
  },
  async holdTimers(): Promise<void> {
    globalThis.setTimeout = (() => 0) as unknown as typeof setTimeout;
  },
  async type(name: string, list: string, words: string[]): Promise<void> {
    const c = clientOf(name);
    let id = "";
    await c.write(1, (change) => (id = change.insert(Doc, list, 1, {})));
    const editor = c.text(id, Doc.body);
    editors.push(editor);
    typed = { c, id };
    for (const w of words) editor.append(w);
  },
  async putOrError(name: string, list: string, titles: string[]): Promise<string> {
    try {
      await zsp.put(name, list, titles);
      return "written";
    } catch (e) {
      return `${(e as Error).name}${e instanceof StoreLocked ? " (StoreLocked)" : ""}: ${(e as Error).message}`;
    }
  },
  async bodies(name: string, list: string): Promise<string[]> {
    let state: State<typeof Doc> | undefined;
    const w = clientOf(name).window({ scope: 1, list, table: Doc, size: 100 }, (s) => (state = s));
    for (let i = 0; i < 1000 && !(state && state.status !== "loading" && state.rows.length > 0); i++) await sleep(10);
    w.stop();
    return (state?.rows ?? []).map((r) => r.body);
  },
  async timeHidden(name: string): Promise<void> {
    const c = clientOf(name);
    hiddenTook = -1;
    const seen = () => {
      if (document.visibilityState !== "hidden") return;
      document.removeEventListener("visibilitychange", seen);
      const t = performance.now();
      void c.write(1, () => {}).then(() => (hiddenTook = performance.now() - t));
    };
    document.addEventListener("visibilitychange", seen);
  },
  async hiddenTook(): Promise<number> {
    return hiddenTook;
  },
  async begin(name: string, list: string): Promise<void> {
    const c = clientOf(name);
    for (let i = 0; i < 1000 && !c.may(1, "write"); i++) await sleep(10);
    let id = "";
    await c.write(1, (change) => (id = change.insert(Doc, list, 1, {})));
    texts.set(name, { c, id, editor: c.text(id, Doc.body) });
  },
  async typeAtMinute(names: string[], words: string): Promise<number> {
    return new Promise((done, fail) => {
      let hops = 0;
      const go = () => {
        const set = Date.now();
        setTimeout(() => {
          const at = Date.now();
          if (at - set < 5000) return ++hops < 40 ? go() : fail(new Error(`no timer of ${hops} chained was held back to the minute`));
          for (const name of names) texts.get(name)!.editor.append(words);
          done(at);
        }, 1);
      };
      go();
    });
  },
  async begunSealed(name: string): Promise<boolean> {
    const t = texts.get(name)!;
    const row = Client.internals(t.c).rows.get(binaryFromHex(t.id));
    return row !== undefined && cells(row, Doc.body.slot).length > 0;
  },
  async typedSealed(): Promise<boolean> {
    const row = typed && Client.internals(typed.c).rows.get(binaryFromHex(typed.id));
    return row !== undefined && cells(row, Doc.body.slot).length > 0;
  },
  async ownClient(name: string, as: string, pageTimers = false, linger = 200, ofDevice = false): Promise<void> {
    const after = (ms: number, f: () => void) => {
      const t = setTimeout(f, ms);
      return () => clearTimeout(t);
    };
    const device = devices.get(name)!;
    const connect: Connect = ofDevice ? device.connect : (receive, closed) => device.connect(receive, closed);
    clients.set(as, new Client({ connect, linger, ...(pageTimers ? { after } : {}) }));
  },
  async typeMore(words: string[]): Promise<void> {
    for (const w of words) editors[editors.length - 1].append(w);
  },
  async closeClient(as: string): Promise<string | undefined> {
    const c = clients.get(as);
    clients.delete(as);
    try {
      await c?.close();
    } catch (e) {
      return (e as Error).message;
    }
  },
  async closeAsSendThrows(name: string): Promise<{ closing: string; write: string; after: ReturnType<typeof timerInternals>; later: ReturnType<typeof timerInternals> }> {
    const device = devices.get(name)!;
    let mode: "pass" | "swallow" | "throw" = "pass";
    const connect: Connect = (receive, closed) => {
      const wire = device.connect(receive, closed);
      if (!wire) return undefined;
      return {
        send: (data) => {
          if (mode === "throw") throw new Error("the pipe threw as it was sent to");
          if (mode === "pass") wire.send(data);
        },
        close: () => wire.close(),
      };
    };
    const c = new Client({ connect, linger: 600000 });
    for (let i = 0; i < 1000 && !c.may(1, "write"); i++) await sleep(10);
    let id = "";
    await c.write(1, (change) => (id = change.insert(Doc, "zombie", 1, {})));
    const w = c.window({ scope: 1, list: "zombie", table: Doc, size: 10 }, () => {});
    mode = "swallow";
    let write = "pending";
    c.write(1, (change) => change.insert(Doc, "zombie", 2, {})).then(
      () => (write = "acknowledged"),
      (e) => (write = `refused: ${(e as Error).message}`),
    );
    c.text(id, Doc.body).append("typed, and to be sealed as it closes");
    await sleep(50);
    mode = "throw";
    let closing = "pending";
    try {
      await c.close().then(() => (closing = "resolved"), (e) => (closing = `rejected: ${(e as Error).message}`));
    } catch (e) {
      closing = `threw: ${(e as Error).message}`;
    }
    w.stop();
    const after = timerInternals();
    await sleep(500);
    return { closing, write, after, later: timerInternals() };
  },
  async closeAsWriteDelivered(name: string): Promise<{ write: string; closing: string; timers: ReturnType<typeof timerInternals> }> {
    const device = devices.get(name)!;
    const connect: Connect = (receive, closed) => {
      const wire = device.connect(receive, closed);
      if (!wire) return undefined;
      return {
        send: (data) => wire.send(data),
        close: () => {
          wire.close();
          throw new Error("the pipe threw as it closed");
        },
      };
    };
    const c = new Client({ connect });
    for (let i = 0; i < 1000 && !c.may(1, "write"); i++) await sleep(10);
    const write = c.write(1, (change) => change.insert(Doc, "brittle", 1, {})).then(() => "acknowledged", (e) => `refused: ${(e as Error).message}`);
    const closing = c.close().then(() => "resolved", (e) => `rejected: ${(e as Error).message}`);
    const r = { write: await write, closing: await closing };
    await sleep(100);
    return { ...r, timers: timerInternals() };
  },
  async ownClientBadHost(name: string): Promise<string> {
    const device = devices.get(name)!;
    try {
      new Client({
        connect: (receive, closed) => device.connect(receive, closed),
        get linger(): number {
          throw new Error("no linger here");
        },
      });
      return "made";
    } catch (e) {
      return (e as Error).message;
    }
  },
  async ownClientBrittle(name: string, as: string, linger = 200): Promise<void> {
    const connect: Connect = (receive, closed) => {
      const wire = devices.get(name)!.connect(receive, closed);
      if (!wire) return undefined;
      return {
        send: (data) => wire.send(data),
        close: () => {
          wire.close();
          throw new Error("the pipe threw as it closed");
        },
      };
    };
    clients.set(as, new Client({ connect, linger }));
  },
  async ownClientUnmade(): Promise<string> {
    try {
      new Client({
        connect: () => {
          throw new Error("no pipe here");
        },
      });
      return "made";
    } catch (e) {
      return (e as Error).message;
    }
  },
  async timerDelays(given: (number | string)[]): Promise<{ given: number | string; ours: boolean; page: boolean }[]> {
    const asked = given.map((g) => {
      const ms = typeof g === "string" ? Number(g) : g;
      const share = pageTimers()!;
      const seen = { given: g, ours: false, page: false };
      let both = () => {};
      const went = new Promise<void>((done) => (both = () => seen.ours && seen.page && done()));
      const cancel = share.after(ms, () => ((seen.ours = true), both()));
      const t = setTimeout(() => ((seen.page = true), both()), ms);
      return { seen, went, end: () => (cancel(), clearTimeout(t), share.release()) };
    });
    let guard: ReturnType<typeof setTimeout> | undefined;
    await Promise.race([Promise.all(asked.map((a) => a.went)), new Promise((done) => (guard = setTimeout(done, GUARD)))]);
    clearTimeout(guard);
    for (const a of asked) a.end();
    return asked.map((a) => a.seen);
  },
  async timerSlowStart(lag: number, ms: number): Promise<{ took: number; went: boolean; asked: number; left: number }> {
    const Made = slowTimerWorker(lag);
    const Slow = globalThis.Worker;
    let startedAt = NaN;
    let asked = NaN;
    globalThis.Worker = class extends Slow {
      constructor(url: string | URL, options?: WorkerOptions) {
        super(url, options);
        this.addEventListener("message", (e: MessageEvent) => e.data === 0 && Number.isNaN(startedAt) && (startedAt = performance.now()));
        const post = this.postMessage.bind(this) as (message: unknown) => void;
        this.postMessage = ((m: unknown) => (Array.isArray(m) && m.length === 2 && Number.isNaN(asked) && (asked = m[1]), post(m))) as Worker["postMessage"];
      }
    };
    try {
      const share = pageTimers()!;
      const t = performance.now();
      let fired = () => {};
      const went = new Promise<boolean>((done) => (fired = () => done(true)));
      share.after(ms, () => fired());
      const given = performance.now();
      const ok = await Promise.race([went, sleep(GUARD).then(() => false)]);
      const took = performance.now() - t;
      share.release();
      return { took, went: ok, asked, left: Math.max(0, ms - (startedAt - given)) };
    } finally {
      globalThis.Worker = Made;
    }
  },
  async timerOrder(lag: number): Promise<string[]> {
    const Made = lag > 0 ? slowTimerWorker(lag) : globalThis.Worker;
    try {
      const share = pageTimers()!;
      const went: string[] = [];
      const cancel = share.after(60000, () => went.push("made for"));
      await new Promise<void>((done) => {
        const now = performance.now();
        const read = performance.now;
        performance.now = () => now;
        try {
          share.after(20, () => (went.push("due in 20 ms"), went.length === 2 && done()));
          share.after(0, () => (went.push("due at once"), went.length === 2 && done()));
        } finally {
          performance.now = read;
        }
      });
      cancel();
      share.release();
      return went;
    } finally {
      globalThis.Worker = Made;
    }
  },
  async timerOutlivesRelease(): Promise<{ released: ReturnType<typeof timerInternals>; fired: ReturnType<typeof timerInternals>; went: boolean }> {
    const share = pageTimers()!;
    let fired = () => {};
    const gone = new Promise<boolean>((done) => (fired = () => done(true)));
    share.after(100, () => fired());
    share.release();
    const released = timerInternals();
    const went = await Promise.race([gone, sleep(GUARD).then(() => false)]);
    return { released, fired: timerInternals(), went };
  },
  async workersThrow(): Promise<void> {
    globalThis.Worker = class {
      constructor() {
        throw new DOMException("no workers here", "SecurityError");
      }
    } as unknown as typeof Worker;
  },
  async noWorkers(): Promise<void> {
    Reflect.deleteProperty(globalThis, "Worker");
  },
  async countTimerWorker(): Promise<void> {
    const Made = globalThis.Worker;
    globalThis.Worker = class extends Made {
      constructor(url: string | URL, options?: WorkerOptions) {
        super(url, options);
        if (options?.name !== "zsp timers") return;
        timerTraffic.made++;
        const post = this.postMessage.bind(this) as (message: unknown) => void;
        this.postMessage = ((message: unknown) => (timerTraffic.sent++, post(message))) as Worker["postMessage"];
        this.addEventListener("message", () => timerTraffic.heard++);
      }
    };
  },
  async timerTraffic(): Promise<{ made: number; sent: number; heard: number }> {
    return { ...timerTraffic };
  },
  async timers(): Promise<{ worker: boolean; broken: boolean; users: number; pending: number }> {
    return timerInternals();
  },
  async watchText(name: string, list: string): Promise<void> {
    textOf = clientOf(name);
    textOf.window({ scope: 1, list, table: Doc, size: 1 }, (st) => {
      const row = st.rows[0];
      textRow = row?.id ?? textRow;
      textNow = row?.body ?? "";
      if (shownText && !textNow) textDropped = true;
      shownText = textNow || shownText;
    });
  },
  async textSeen(): Promise<{ shown: string; now: string; dropped: boolean; sealed: boolean }> {
    const row = textOf && textRow ? Client.internals(textOf).rows.get(binaryFromHex(textRow)) : undefined;
    return { shown: shownText, now: textNow, dropped: textDropped, sealed: row !== undefined && cells(row, Doc.body.slot).length > 0 };
  },
  async pageNode(rows: number, size = 2048): Promise<void> {
    const node = await Node.open({ volume: new MemoryVolume(), module: await loadModule(new URL("/node.wasm", location.href)), log: () => {} });
    node.create();
    pageNodeOf = node;
    const writer = new Client({ connect: node.connect });
    while (!writer.may(1, "write")) await sleep(1);
    for (let i = 0; i < rows; i += 100)
      await writer.write(1, (change) => {
        for (let k = i; k < i + 100; k++) change.insert(Big, "big", k, { more: "x".repeat(size) });
      });
    writer.close();
  },
  async pageNodeRead(): Promise<void> {
    const reader = new Client({ connect: pageNodeOf!.connect });
    reader.window({ scope: 1, list: "big", table: Big, size: 100000 }, (st) => (pageNodeRows = st.rows.length));
  },
  async pageNodeAnswers(): Promise<{ rows: number; ms: number }> {
    const rows = pageNodeRows;
    const t = performance.now();
    const late = new Client({ connect: pageNodeOf!.connect });
    await Promise.race([new Promise<void>((done) => late.on("status", (ready) => ready && done())), sleep(120000)]);
    late.close();
    return { rows, ms: performance.now() - t };
  },
  async pageNodeAsk(ms: number): Promise<number> {
    const c = new Client({ connect: pageNodeOf!.connect });
    const t = performance.now();
    const answered = await new Promise<boolean>((done) => {
      const h = c.ask({ scope: 1, table: Big, where: where.inList("big"), limit: 10 }, (a) => a.status === "ready" && (h?.stop(), done(true)));
      const w = new Worker(URL.createObjectURL(new Blob([`setTimeout(() => postMessage(0), ${ms})`])));
      w.onmessage = () => (w.terminate(), done(false));
    });
    c.close();
    return answered ? performance.now() - t : -1;
  },
  async closeDevice(name: string): Promise<boolean> {
    const c = clientOf(name);
    let lost = false;
    c.on("status", (ready) => !ready && (lost = true));
    await devices.get(name)!.close();
    devices.delete(name);
    for (let i = 0; i < 100 && !lost; i++) await sleep(10);
    const told = lost;
    clients.delete(name);
    locals.delete(name);
    c.close();
    return told;
  },
  async shout(name: string, what: unknown): Promise<void> {
    const c = new BroadcastChannel("zsp:" + name);
    c.postMessage(what);
    c.close();
  },
  async live(a: Side, b: Side): Promise<string> {
    const lines: string[] = [];
    const page = pageTimers();
    const aTimers = holdable(page?.after);
    const client = (s: Side, after?: typeof aTimers.after) =>
      "device" in s
        ? new Client({ connect: breakable(devices.get(s.device)!.connect), linger: 200, after })
        : new Client({ connect: breakable(bridged(s.bridge)), credential: s.token, linger: 200, after });
    const ca = client(a, aTimers.after), cb = client(b);
    try {
      await live({
        a: ca,
        b: cb,
        aTimers,
        breakPipes: () => {
          for (const e of [...pipes]) pipes.delete(e), e.wire.close(), e.closed();
        },
        say: (line) => lines.push(line),
      });
    } finally {
      ca.close();
      cb.close();
      page?.release();
    }
    return lines.join("\n");
  },
};

declare global {
  interface Window {
    zsp: typeof zsp;
  }
}
window.zsp = zsp;
