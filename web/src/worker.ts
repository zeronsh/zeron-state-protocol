/// <reference lib="webworker" />

import { byHello, LOCAL_STORES, LocalRefused, Node, notLocal, openLocal, pipeLater, type FarWire, type Rights } from "./node.ts";
import { OpfsVolume, storePath } from "./volume-opfs.ts";
import { loadModule } from "./wasm.ts";

declare const self: DedicatedWorkerGlobalScope;
const tab = self;
const why = (e: unknown) => (e instanceof Error ? (e.stack ?? `${e.name}: ${e.message}`) : String(e));
tab.addEventListener?.("error", (e: ErrorEvent) => console.error("zsp: the worker threw:", why(e.error ?? e.message), `at ${e.filename}:${e.lineno}:${e.colno}`));
tab.addEventListener?.("unhandledrejection", (e: PromiseRejectionEvent) => console.error("zsp: the worker left a rejection unhandled:", why(e.reason)));

export interface Options {
  name: string;
  full?: boolean;
  keep?: { days?: number; bytes?: number } | false;
  credential?: string | Uint8Array;
  credentialAt?: number;
  credentialAgain?: boolean;
  visible?: boolean;
  wasm?: string;
}

export type Command =
  | { open: Options }
  | { away: true; drain?: true }
  | { connect: MessagePort }
  | { ask: number; op: Op; args: unknown[] }
  | { after: number; ms: number }
  | { visible: boolean }
  | { cancel: number };

export type Op =
  | "identity"
  | "join"
  | "adopt"
  | "member"
  | "create"
  | "scope"
  | "admit"
  | "revoke"
  | "subject"
  | "admin"
  | "owner"
  | "relay"
  | "members"
  | "usage"
  | "credential"
  | "close";

export type Report =
  | { answer: number; value?: unknown; error?: string; name?: string }
  | { failed: string; name?: string }
  | { space: string | undefined }
  | { due: number }
  | { credentialAt: number }
  | { started: true }
  | { leading: true };

type Shout =
  | { leader: true; from?: string; visible?: boolean }
  | { seen: boolean; from?: string }
  | { failed: string; name?: string; from?: string }
  | { space: string | undefined }
  | { open: string }
  | { ask: string; op: Op; args: unknown[]; to?: string }
  | { taking: string; from?: string }
  | { answer: string; value?: unknown; error?: string; name?: string; from?: string }
  | Given
  | { credentials: true }
  | { anyone: true; probe?: string }
  | { holding: true; from?: string }
  | { left: true; from?: string }
  | { here: true; from?: string; running?: boolean; probes?: string[]; visible?: boolean };

const AGAIN = new Set<Op>(["identity", "member", "members", "usage"]);

type Given = { credential: string | Uint8Array; at: number; by: string; old?: boolean };
let newest: Given | undefined;
let mine: Given | undefined;
const me = crypto.randomUUID();

const HEARD_WITHIN = 3000;

export type Say = { data: Uint8Array } | { credit: number } | { close: true };

let device: Node | undefined;
let compiled: Promise<WebAssembly.Module> | undefined;

let local: Promise<Node> | undefined;
let localGone: Promise<unknown> = Promise.resolve();
let localVolume: OpfsVolume | undefined;
let localRunning: Node | undefined;

let localRefused: LocalRefused | undefined;

function localHere(): Promise<Node> {
  if (!device || leaving) return Promise.reject(new Error("no node runs here"));
  if (localRefused) return Promise.reject(localRefused);
  if (local) return local;
  const opening = (local = localGone.then(async () => {
    if (!device || leaving) throw new Error("no node runs here");
    const path = `${LOCAL_STORES}/${options.name}`;
    const volume = (localVolume = await OpfsVolume.at(path));
    if (!device || leaving) throw (volume.close(), new Error("no node runs here"));
    return openLocal(device, { volume, module: await compiled!, where: `the origin's file system, at ${path}` });
  }));
  opening.then(
    (n) => {
      if (local !== opening) return void stopNow(n);
      localRunning = n;
      n.onFailure = () => {
        if (localRunning === n) localRunning = undefined;
        if (local === opening) local = undefined;
        localGone = n.close().catch(() => {});
      };
    },
    (e) => {
      if (local === opening) local = undefined;
      if (e instanceof LocalRefused && !localRefused) (localRefused = e), console.error(e.message);
    },
  );
  return opening;
}

async function closeLocal(): Promise<void> {
  const l = local;
  local = undefined;
  localVolume = localRunning = localRefused = undefined;
  await Promise.all([l?.then((n) => n.close(), () => {}), localGone]);
}

function stopLocalNow(): void {
  if (localRunning) return stopNow(localRunning);
  try {
    localVolume?.close();
  } catch {
  }
}
let channel: BroadcastChannel;
const carried = new Set<() => void>();
const waiting = new Map<string, (answer: { value?: unknown; error?: string; name?: string }) => void>();
const unheard = new Map<string, Shout>();

const taken = new Set<string>();
const posted = new Map<string, string>();
const maybeDone = new Map<string, string>();
let epoch: string | undefined;
let holder: string | undefined;
let leading: string | undefined;
const executed = new Map<string, { value?: unknown; error?: string; name?: string }>();
const timers = new Map<number, ReturnType<typeof setTimeout>>();

function tell(r: Report): void {
  if (!leaving) tab.postMessage(r);
}
function tellAll(r: Report & Shout): void {
  if (leaving) return;
  tab.postMessage(r);
  channel.postMessage({ ...r, from: epoch } as Shout);
}

tab.onmessage = async (e: MessageEvent<Command>) => {
  const c = e.data;
  if ("away" in c) c.drain ? drainAway() : away();
  else if ("open" in c) open(c.open);
  else if ("connect" in c) connect(c.connect);
  else if ("after" in c) {
    if (leaving) return;
    const id = c.after;
    timers.set(id, setTimeout(() => (timers.delete(id), tell({ due: id })), c.ms));
  } else if ("cancel" in c) clearTimeout(timers.get(c.cancel)), timers.delete(c.cancel);
  else if ("ask" in c) ask(c.op, c.args, (a) => tab.postMessage({ answer: c.ask, ...a } satisfies Report));
  else if ("visible" in c) seen(c.visible === true);
};

let visible = true;
function seen(now: boolean): void {
  if (now === visible) return;
  visible = now;
  if (holding && device) channel.postMessage({ seen: now, from: epoch } satisfies Shout);
}

let options: Options;
let contending = false;
let leaving = false;
let letGo: (() => void) | undefined;
let line: AbortController | undefined;
let held: Promise<void> = Promise.resolve();
let holding = false;
let opening: OpfsVolume | undefined;
let stage = 0;
let silence: ReturnType<typeof setTimeout> | undefined;
let holderHeard = false;
let probeHeard = false;
let otherHeard = false;
const probes = new Set<string>();
const doubted = new Set<string>();
let doubt = false;
let asking: string[] = [];
let hereLater: ReturnType<typeof setTimeout> | undefined;
const ended = new Set<string>();
const forget = () => ended.size > 1024 && ended.delete(ended.values().next().value!);
const awaiting = new Map<string, number>();
const echoing = new Set<string>();
let quiets = 0;

export type Failure = { message: string; name?: string };
const failure = (e: unknown): Failure =>
  e instanceof Error ? { message: e.message, ...(told(e.name) ? { name: e.name } : {}) } : { message: String(e) };
const told = (name: unknown): name is "StoreLocked" | "Uncertain" => name === "StoreLocked" || name === "Uncertain";

function open(o: Options): void {
  let name: string;
  try {
    name = storePath(o.name);
  } catch (e) {
    return void tell({ failed: failure(e).message });
  }
  options = { ...o, name };
  visible = o.visible !== false;
  channel = new BroadcastChannel("zsp:" + name);
  channel.onmessage = (e: MessageEvent<Shout>) => heard(e.data);
  channel.postMessage({ credentials: true } satisfies Shout);
  if (o.credential !== undefined) give(o.credential, o.credentialAt ?? Date.now(), o.credentialAgain !== true);
  contend();
}

function give(credential: string | Uint8Array, at: number, anew: boolean): number {
  const given: Given = anew ? { credential, at: Math.max(at, (newest?.at ?? 0) + 1), by: me } : { credential, at, by: me, old: true };
  if (!anew && !newer(given)) return given.at;
  newest = given;
  mine = anew ? given : undefined;
  present();
  channel.postMessage(given satisfies Shout);
  if (anew) tell({ credentialAt: given.at });
  return given.at;
}

function newer(g: Given): boolean {
  return !newest || g.at > newest.at || (g.at === newest.at && g.by > newest.by);
}

function present(): void {
  try {
    device?.setCredential(newest!.credential);
  } catch {
  }
}

function heardGiven(g: Given): void {
  if (!(typeof g.credential === "string" || g.credential instanceof Uint8Array) || typeof g.at !== "number" || typeof g.by !== "string") return;
  if (!(g.at > 0 && g.at <= Math.max(Date.now(), newest?.at ?? 0) + AHEAD) || !newer(g)) return;
  if (g.old === true && mine && mine === newest) {
    give(mine.credential, g.at + 1, true);
    return;
  }
  newest = { credential: g.credential, at: g.at, by: g.by };
  if (g.old !== true) mine = undefined;
  present();
}

const AHEAD = 2 ** 40;

function contend(): void {
  if (contending || leaving) return;
  contending = true;
  const o = options;
  const giveUp = (line = new AbortController());
  const request = navigator.locks.request("zsp:" + o.name, { signal: giveUp.signal }, async () => {
    if (line === giveUp) line = undefined;
    if (leaving) return;
    holding = true;
    holderChanged();
    holder = epoch = crypto.randomUUID();
    leading = undefined;
    executed.clear();
    hereAnew();
    channel.postMessage({ holding: true, from: epoch } satisfies Shout);
    try {
      await hold(o);
    } finally {
      holding = false;
      opening = undefined;
      hereAnew();
      listen();
    }
  });
  held = Promise.all([held, request.catch(() => {})]).then(() => {});
}

async function hold(o: Options): Promise<void> {
  let node: Node;
  let ended: Promise<Error | undefined>;
  let stopped: Error | undefined;
  try {
    const volume = (opening = await OpfsVolume.at("zsp/" + o.name));
    volume.onStep = gotOn;
    stage++, gotOn();
    if (leaving) return volume.close();
    try {
      await notLocal(volume);
    } catch (e) {
      volume.close();
      throw e;
    }
    const module = await (compiled ??= loadModule(o.wasm ? new URL(o.wasm, tab.location.href) : undefined).catch((e) => {
      compiled = undefined;
      throw e;
    }));
    stage++, gotOn();
    if (leaving) return volume.close();
    const given = newest;
    node = await Node.open({ volume, module, full: o.full === true, keep: o.keep, credential: given?.credential });
    stage++, gotOn();
    ended = new Promise((done) => {
      letGo = () => done(undefined);
      node.onFailure = (e) => done((stopped ??= e));
    });
    if (newest !== given && !stopped) node.setCredential(newest!.credential);
  } catch (error) {
    contending = false;
    if (!leaving) fail(failure(error));
    return;
  }
  if (leaving) stopNow(node), letGo!();
  else if (!stopped) {
    device = node;
    holderChanged();
    tell({ leading: true });
    leading = epoch;
    channel.postMessage({ leader: true, from: epoch, visible } satisfies Shout);
    gotOn();
    tellSpace();
    for (const [id, s] of unheard) if ("ask" in s) settle(id, gone(id, s.op) ?? answer(s.op, s.args));
  }
  const error = await ended;
  letGo = undefined;
  if (device === node) device = undefined;
  if (error) {
    contending = false;
    fail(failure(error));
  }
  await Promise.all([node.close(), closeLocal()]);
}

function leave(): Promise<void> {
  leaving = true;
  unlisten();
  waiting.clear();
  unheard.clear();
  taken.clear();
  posted.clear();
  maybeDone.clear();
  breakCarried();
  for (const t of timers.values()) clearTimeout(t);
  timers.clear();
  line?.abort();
  const d = device;
  device = undefined;
  if (holding && channel) channel.postMessage({ left: true, from: epoch } satisfies Shout);
  stopNow(d);
  stopLocalNow();
  try {
    opening?.close();
  } finally {
    letGo?.();
  }
  return held;
}

function stopNow(node: Node | undefined): void {
  try {
    void node?.closeNow().catch(() => {});
  } catch {
  }
}

const away = () => void leave();

const tabPipes = new Set<object>();
let drained: (() => void) | undefined;
function tabPipeEnded(pipe: object): void {
  tabPipes.delete(pipe);
  const then = drained;
  if (then && tabPipes.size === 0) (drained = undefined), then();
}

function drainAway(): void {
  drained = () => void leave().then(() => (tab as { close?: () => void }).close?.());
  if (tabPipes.size === 0) tabPipeEnded({});
}

function fail(f: Failure): void {
  leading = undefined;
  failedAsks(f);
  holderChanged();
  tellAll({ failed: f.message, name: f.name });
}

function tellSpace(): void {
  tellAll({ space: device?.space });
}

function breakCarried(): void {
  for (const breakOff of [...carried]) breakOff();
}

function ask(op: Op, args: unknown[], reply: (answer: { value?: unknown; error?: string; name?: string }) => void): void {
  if (!channel && op !== "close") return reply({ error: "the device was never opened: its name names no store" });
  if (op === "credential") {
    const c = args[0];
    const at = args[1];
    if (!(typeof c === "string" || c instanceof Uint8Array) || typeof at !== "number") return reply({ error: "a credential is a string or bytes" });
    return reply({ value: give(c, at, true) });
  }
  if (op === "close") {
    return void leave().then(() => reply({}));
  }
  if (device) return reply(answer(op, args));
  if (leaving) return reply({ error: "the device is closed" });
  contend();
  const id = crypto.randomUUID();
  waiting.set(id, reply);
  shout(id, { ask: id, op, args });
}

function answer(op: Op, args: unknown[]): { value?: unknown; error?: string; name?: string } {
  const d = device!;
  const volume = opening;
  const before = volume?.failures ?? 0;
  try {
    switch (op) {
      case "identity":
        return { value: { id: d.id, key: d.key, space: d.space } };
      case "join":
        d.join(args[0] as string, args[1] as { key: string; url: string });
        tellSpace();
        return { value: d.space };
      case "adopt": {
        const taken = d.adopt(args[0] as Uint8Array);
        tellSpace();
        return { value: { taken, space: d.space } };
      }
      case "member":
        return { value: d.member };
      case "create": {
        const space = d.create();
        tellSpace();
        return { value: space };
      }
      case "scope":
        return { value: d.scope(args[0] as boolean | undefined) };
      case "admit":
        return { value: d.admit(args[0] as string, args[1] as number, args[2] as Rights | undefined) };
      case "revoke":
        return { value: d.revoke(args[0] as string, args[1] as number | undefined) };
      case "subject":
        return { value: d.subject(args[0] as string, args[1] as string) };
      case "admin":
        return { value: d.admin(args[0] as string, args[1] as boolean | undefined) };
      case "owner":
        return { value: d.owner(args[0] as string) };
      case "relay":
        return { value: d.relay(args[0] as string, args[1] as string) };
      case "members":
        return { value: d.members() };
      case "usage":
        return { value: { held: d.held, memory: d.memory } };
      case "close":
      case "credential":
        return {};
    }
  } catch (e) {
    const error = e instanceof Error ? e.message : String(e);
    if (e instanceof Error && e.name === "Uncertain") return { error, name: "Uncertain" };
    if ((volume?.failures ?? 0) !== before && !AGAIN.has(op)) return { error: `${error}, as this was done: it may or may not have been`, name: "Uncertain" };
    return { error };
  }
}

function failedAsks(f: Failure, silent = false): void {
  for (const [id, done] of waiting) {
    const u = unheard.get(id);
    unheard.delete(id);
    const begun = taken.delete(id) || maybeDone.has(id) || (silent && posted.has(id));
    maybeDone.delete(id);
    posted.delete(id);
    const again = u !== undefined && "ask" in u && AGAIN.has(u.op);
    done(begun && !again ? { error: `${f.message}, as the device's leader did this: it may or may not have been done`, name: "Uncertain" } : { error: f.message, name: f.name });
  }
  waiting.clear();
}

function gone(id: string, op: Op): { error: string; name: string } | undefined {
  const begun = taken.delete(id);
  const maybe = maybeDone.delete(id);
  posted.delete(id);
  if (AGAIN.has(op) || !(begun || maybe)) return undefined;
  return { error: "the tab running the device went as it did this, which may or may not have been done", name: "Uncertain" };
}

function shout(id: string, s: Shout): void {
  unheard.set(id, s);
  if ("ask" in s) {
    if (holding || leading === undefined || doubt) return void listen();
    posted.set(id, leading);
    s = { ...s, to: leading };
  }
  channel.postMessage(s);
  listen();
}

const waitingOnHolder = () => waiting.size > 0 || awaiting.size > 0;
const listening = () => !holding && !leaving;
function listen(): void {
  if (silence !== undefined || !listening() || !waitingOnHolder()) return;
  let askedHolder = false;
  const look = () => {
    quiets++;
    holderHeard = probeHeard = otherHeard = false;
    silence = setTimeout(quiet, HEARD_WITHIN);
  };
  const quiet = () => {
    silence = undefined;
    if (holderHeard) for (const [n, at] of awaiting) if (at < quiets && !echoing.has(n)) awaiting.delete(n);
    if (!waitingOnHolder()) return;
    const heardHolder = holderHeard && !doubt;
    if (heardHolder || !askedHolder || otherHeard) {
      if (!heardHolder && (doubt || !probeHeard || otherHeard)) probe();
      askedHolder = !heardHolder;
      return look();
    }
    const f: Failure = { message: "the store is held by something that does not answer: another tab of this site, hung, or the browser, until it is restarted", name: "StoreLocked" };
    failedAsks(f, true);
    breakCarried();
    unlisten();
    tell({ failed: f.message, name: f.name });
  };
  look();
}

function awaited(name: string, at = quiets): void {
  if (leaving) return;
  awaiting.set(name, at);
  listen();
}

function unlisten(): void {
  clearTimeout(silence);
  silence = undefined;
  awaiting.clear();
  holderHeard = probeHeard = otherHeard = false;
}

function holderChanged(): void {
  breakCarried();
  unlisten();
  listen();
  for (const [id, to] of posted) if (unheard.has(id)) maybeDone.set(id, to);
  posted.clear();
}

let saidStage = -1;
let saidAt = -Infinity;
function hereAnew(): void {
  clearTimeout(hereLater);
  hereLater = undefined;
  asking = [];
  saidStage = -1;
  saidAt = -Infinity;
}
function here(crowded = false): void {
  const now = performance.now();
  const got = stage + (opening?.steps ?? 0);
  if (!device && got === saidStage) return;
  if (now - saidAt < 1000 && !crowded) return void (hereLater ??= setTimeout(() => ((hereLater = undefined), holding && here()), 1000 - (now - saidAt)));
  clearTimeout(hereLater);
  hereLater = undefined;
  saidStage = got;
  saidAt = now;
  channel.postMessage({ here: true, from: epoch, running: device !== undefined, probes: asking.splice(0), visible } satisfies Shout);
}

function gotOn(): void {
  if (holding && asking.length > 0) here();
}

function probe(): void {
  const p = crypto.randomUUID();
  probes.add(p);
  if (probes.size > 64) probes.delete(probes.values().next().value!);
  channel.postMessage({ anyone: true, probe: p } satisfies Shout);
}

function doubtHolder(e: string): void {
  if (leaving) return;
  doubt = true;
  if (doubted.has(e)) return;
  doubted.add(e);
  probe();
}

function heldBy(e: string, running: boolean): void {
  if (ended.has(e) || holding) return;
  if (holder === undefined ? !running : e !== holder || (running && leading !== e)) holderChanged();
  const anew = running && leading !== e;
  holder = e;
  leading = running ? e : undefined;
  if (anew) tell({ leading: true });
  if (!running || doubt) return;
  for (const [id, u] of [...unheard]) {
    if ("open" in u || posted.has(id)) continue;
    const lost = "ask" in u ? gone(id, u.op) : undefined;
    if (lost) settle(id, lost);
    else {
      if ("ask" in u) posted.set(id, e);
      channel.postMessage("ask" in u ? { ...u, to: e } : u);
    }
  }
}

function settle(id: string, a: { value?: unknown; error?: string; name?: string }): void {
  const done = waiting.get(id);
  unheard.delete(id);
  waiting.delete(id);
  taken.delete(id);
  posted.delete(id);
  maybeDone.delete(id);
  if (!waitingOnHolder()) clearTimeout(silence), (silence = undefined);
  done?.({ value: a.value, error: a.error, name: told(a.name) ? a.name : undefined });
}

function heard(s: Shout): void {
  if (typeof s !== "object" || s === null) return;
  const said = (s as { from?: unknown }).from;
  const fromHolder = typeof said !== "string" || holder === undefined || said === holder;
  if (("leader" in s || "taking" in s || "answer" in s) && (typeof said !== "string" || said === holder)) holderHeard = true;
  if ("failed" in s) {
    if (typeof said === "string") ended.add(said), forget();
    if (typeof s.failed !== "string" || !fromHolder) return;
    leading = undefined;
    const f: Failure = { message: s.failed, ...(s.name === "StoreLocked" ? { name: s.name } : {}) };
    failedAsks(f);
    holderChanged();
    tell({ failed: f.message, name: f.name });
  } else if ("space" in s) {
    if (s.space !== undefined && typeof s.space !== "string") return;
    tell({ space: s.space });
  } else if ("left" in s) {
    if (typeof said !== "string") return;
    ended.add(said), forget();
    for (const [id, to] of [...posted, ...maybeDone]) if (to === said && !taken.has(id)) posted.delete(id), maybeDone.delete(id);
    if (said !== holder) return;
    leading = undefined;
    holderChanged();
  } else if ("holding" in s) {
    if (typeof said !== "string") (leading = undefined), holderChanged();
    else if (said !== holder && !ended.has(said)) doubtHolder(said);
  } else if ("leader" in s) {
    if (typeof said !== "string" || ended.has(said)) return;
    if (said === holder) heldBy(said, true);
    else doubtHolder(said);
  } else if ("here" in s) {
    if (typeof said !== "string") return void (holderHeard = true);
    if (ended.has(said)) return;
    const fresh = Array.isArray(s.probes) && s.probes.some((p) => probes.has(p));
    if (fresh) {
      probes.clear();
      doubted.clear();
      doubt = false;
      holderHeard = true;
      heldBy(said, s.running === true);
    } else if (said === holder) {
      holderHeard = true;
      if (s.running === true && leading !== said) heldBy(said, true);
    } else if (holder === undefined && s.running !== true) {
      holderHeard = true;
    } else (otherHeard = true), doubtHolder(said);
  } else if ("by" in s) {
    heardGiven(s);
  } else if ("credentials" in s) {
    if (newest) channel.postMessage({ ...newest, old: true } satisfies Shout);
    if (device) channel.postMessage({ leader: true, from: epoch, visible } satisfies Shout);
  } else if ("anyone" in s) {
    probeHeard = true;
    if (typeof s.probe === "string" && holding) asking.push(s.probe);
    if (holding) here(asking.length > 64);
    if (asking.length > 64) asking.shift();
  } else if ("taking" in s) {
    if (typeof s.taking === "string" && waiting.has(s.taking)) taken.add(s.taking);
  } else if ("answer" in s) {
    if (typeof s.answer !== "string") return;
    settle(s.answer, s);
  } else if (device && "ask" in s) {
    if (typeof s.ask !== "string" || typeof s.op !== "string" || !Array.isArray(s.args) || s.to !== epoch) return;
    const first = executed.get(s.ask);
    if (first) return void channel.postMessage({ answer: s.ask, ...first, from: epoch } satisfies Shout);
    if (!AGAIN.has(s.op)) channel.postMessage({ taking: s.ask, from: epoch } satisfies Shout);
    const done = answer(s.op, s.args);
    executed.set(s.ask, done);
    if (executed.size > 4096) executed.delete(executed.keys().next().value!);
    channel.postMessage({ answer: s.ask, ...done, from: epoch } satisfies Shout);
  } else if (device && "open" in s) {
    if (typeof s.open !== "string" || !s.open.startsWith(channel.name + ":")) return;
    serve(new BroadcastChannel(s.open));
  }
}

function connect(port: MessagePort): void {
  const toTab = (say: Say) => ("data" in say ? port.postMessage(say, [say.data.buffer as ArrayBuffer]) : port.postMessage(say));
  if (drained) return toTab({ close: true }), port.close();
  const pipe = {};
  if (device) {
    tabPipes.add(pipe);
    const wire = attach(toTab, () => (port.close(), tabPipeEnded(pipe)));
    port.onmessage = (e: MessageEvent<Say>) => (wire ? onSay(wire, e.data) : undefined);
    return;
  }
  if (leaving || !channel) return toTab({ close: true }), port.close();
  contend();
  const name = channel.name + ":" + crypto.randomUUID();
  const far = new BroadcastChannel(name);
  let heardBack = false;
  const early: Say[] = [];
  let open = true;
  let ending = false;
  let unanswered: ReturnType<typeof setTimeout> | undefined;
  let letGo!: () => void;
  const held = new Promise<void>((done) => (letGo = done));
  tabPipes.add(pipe);
  const breakOff = () => {
    if (!open) return;
    open = false;
    tabPipeEnded(pipe);
    clearTimeout(unanswered);
    carried.delete(breakOff);
    unheard.delete(name);
    awaiting.delete(name);
    echoing.delete(name);
    far.postMessage({ close: true } satisfies Say);
    far.close();
    toTab({ close: true });
    port.close();
    letGo();
  };
  carried.add(breakOff);
  const hangUp = () => {
    if (!open || ending) return;
    ending = true;
    port.close();
    if (heardBack) far.postMessage({ close: true } satisfies Say);
    else early.push({ close: true });
    echoing.add(name);
    awaited(name);
  };
  port.onmessage = (e: MessageEvent<Say>) => {
    const say = e.data;
    if (ending) return;
    if ("close" in say) return hangUp();
    else if (heardBack) far.postMessage(say);
    else early.push(say);
    if ("data" in say && open) awaited(name);
  };
  far.onmessage = (e: MessageEvent<Say>) => {
    const say = e.data;
    holderHeard = true;
    if (!ending) awaiting.delete(name);
    if (!heardBack) {
      heardBack = true;
      clearTimeout(unanswered);
      unheard.delete(name);
      for (const s of early.splice(0)) {
        far.postMessage(s);
        if ("data" in s) awaited(name);
      }
    }
    if ("close" in say) breakOff();
    else if ("data" in say && !ending) toTab(say);
  };
  void navigator.locks.request(name, () => {
    if (open) {
      awaited(name);
      shout(name, { open: name });
      unanswered = setTimeout(() => {
        const at = awaiting.get(name);
        breakOff();
        if (at !== undefined) awaited(name, at);
      }, HEARD_WITHIN);
    }
    return held;
  });
}

const served = new Set<string>();
function serve(c: BroadcastChannel): void {
  const name = c.name;
  if (served.has(name)) return c.close();
  served.add(name);
  const wire = attach(
    (say) => c.postMessage(say),
    () => c.close(),
  );
  if (!wire) return void served.delete(name);
  c.postMessage({ credit: 0 } satisfies Say);
  c.onmessage = (e: MessageEvent<Say>) => onSay(wire, e.data);
  void navigator.locks.request(name, () => {
    served.delete(name);
    onSay(wire, { close: true });
  });
}

function attach(post: (say: Say) => void, release: () => void): FarWire | undefined {
  let open = true;
  const close = () => {
    if (!open) return;
    open = false;
    post({ close: true });
    release();
  };
  const wire = byHello((local, receive, end) => (local ? pipeLater(localHere(), true, receive, end) : device?.attach(receive, end)), (data) => post({ data }), close);
  if (!wire) close();
  else closers.set(wire, close);
  return wire;
}

const closers = new WeakMap<FarWire, () => void>();

function onSay(wire: FarWire, say: Say): void {
  if ("close" in say) {
    wire.close();
    closers.get(wire)?.();
  } else if ("data" in say) wire.send(say.data);
  else wire.credit(say.credit);
}

tab.postMessage({ started: true } satisfies Report);
