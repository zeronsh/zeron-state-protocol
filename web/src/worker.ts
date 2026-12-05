// A browser's device runs here, in a dedicated worker, for only there may files be read and written synchronously. Each
// tab of an origin has a worker of its own, but a store has one node: the worker that holds the store's lock runs it, and
// the others carry their tabs' pipes to it. When its tab goes, the lock goes with it; the next worker in line opens the
// store and says so, every pipe carried to the one before is broken, and every client dials again, as it does whenever a
// pipe breaks.

/// <reference lib="webworker" />

import { byHello, LOCAL_STORES, LocalRefused, Node, notLocal, openLocal, pipeLater, type FarWire, type Rights } from "./node.ts";
import { OpfsVolume, storePath } from "./volume-opfs.ts";
import { loadModule } from "./wasm.ts";

declare const self: DedicatedWorkerGlobalScope;
const tab = self; // this worker's own scope, by which its tab is told things: had once, as a test runs many in one
// What this worker throws, or lets be rejected, that nothing here catches, is said as it is, what and where: its tab hears
// that it threw, and so is gone, but not why, which only this says.
const why = (e: unknown) => (e instanceof Error ? (e.stack ?? `${e.name}: ${e.message}`) : String(e));
tab.addEventListener?.("error", (e: ErrorEvent) => console.error("zsp: the worker threw:", why(e.error ?? e.message), `at ${e.filename}:${e.lineno}:${e.colno}`));
tab.addEventListener?.("unhandledrejection", (e: PromiseRejectionEvent) => console.error("zsp: the worker left a rejection unhandled:", why(e.reason)));

export interface Options {
  /** Which store: a directory of the origin's private file system, under zsp/. */
  name: string;
  full?: boolean;
  keep?: { days?: number; bytes?: number } | false;
  credential?: string | Uint8Array;
  /** When the tab gave it, by Date.now(): what a tab gave later is presented rather than what it gave before. */
  credentialAt?: number;
  /** That the tab gave it before, to a worker it has since started again in this one's place. */
  credentialAgain?: boolean;
  /** Whether its tab is visible as it is opened; visible, when not said. */
  visible?: boolean;
  /** Where node.wasm is, if not beside this script. */
  wasm?: string;
}

/**
 * What a tab tells its worker: to open the store, a pipe, a question; to say when so many milliseconds are up, or no
 * longer, for a tab's timers are held back while it is hidden and a worker's are not; and that it is about to be stopped.
 */
export type Command =
  | { open: Options }
  | { away: true; drain?: true }
  | { connect: MessagePort }
  | { ask: number; op: Op; args: unknown[] }
  | { after: number; ms: number }
  | { visible: boolean }
  | { cancel: number };

/** What a device can be asked to do, by whichever tab. */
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

/**
 * What a worker tells its tab: an answer; that the node has stopped, its storage having failed; the space it is of; or
 * that a time asked for is up. Never a credential: the tab that gave one has it, and no other tab is given it.
 */
export type Report =
  | { answer: number; value?: unknown; error?: string; name?: string }
  | { failed: string; name?: string }
  | { space: string | undefined }
  | { due: number }
  | { credentialAt: number } // when what the tab gave is said to have been given: anew, or again as newer, never what it is
  | { started: true } // its module has run, before it has heard anything: what throws after it may have passed something on
  | { leading: true }; // a node runs the store anew, here or in another tab's worker: a client waiting to dial again may do so at once

// Between workers, on the store's channel.
type Shout =
  | { leader: true; from?: string; visible?: boolean } // a worker has opened the store: whatever was carried to another is broken; or, said again, that it runs it; and whether its tab is visible
  | { seen: boolean; from?: string } // the tab of the worker running the node is visible now, or hidden
  | { failed: string; name?: string; from?: string } // its storage has failed, or could not be opened: it has stopped, and lets another try
  | { space: string | undefined } // the space the device is of, now
  | { open: string } // a pipe, on the channel of that name
  | { ask: string; op: Op; args: unknown[]; to?: string } // of the leader of that leadership, and of none other
  | { taking: string; from?: string } // an ask the leader is doing now, which it may have done should it go before it answers
  | { answer: string; value?: unknown; error?: string; name?: string; from?: string }
  | Given // a credential a tab has given, for whichever worker runs the node now and later
  | { credentials: true } // a worker that has just begun, asking to be told the newest given before it
  | { anyone: true; probe?: string } // a worker whose asks nobody has answered: whoever holds the store says it is there
  | { holding: true; from?: string } // a worker has the store's lock, and is opening the store: whoever had it before has let go of it
  | { left: true; from?: string } // the holder is letting go of the store, as closed or put away: it does nothing more asked
  | { here: true; from?: string; running?: boolean; probes?: string[]; visible?: boolean }; // the worker that holds the store, opening it or running it, as asked by these; and whether its tab is visible

// What may be asked again of the next leader, as having been done or not it is the same: anything else, asked of one that
// went as it did it, may have been done, and is said to have failed rather than be done twice.
const AGAIN = new Set<Op>(["identity", "member", "members", "usage"]);

// The credential to present to relays: whichever a tab gave last, of those this worker has heard of. Every worker hears
// of every one given while it lives, and asks those there before it for the newest they know as it begins: so whichever
// runs the node next has the newest there is. `at` orders them, a clock of the machine's own and of what was given before:
// what is given anew is given no earlier than the time, nor than anything its worker has heard of, set back though the
// machine's clock may be; `by` breaks ties. What is said again, `old`, as a worker answers one that has just begun or as a
// tab starts its worker again, was given before: what a tab gave anew stays newer than any such, which its worker hears of
// only after, and is given again as newer still should it be said to be older.
type Given = { credential: string | Uint8Array; at: number; by: string; old?: boolean };
let newest: Given | undefined;
let mine: Given | undefined; // what this worker's tab gave anew, while it is the newest given
const me = crypto.randomUUID();

/** How long a pipe carried to the leader waits to hear from it, before it is broken off and its client dials again. */
const HEARD_WITHIN = 3000;

/** On a pipe: from its client's end, data and credit; from the node's, data. Either may close it. */
export type Say = { data: Uint8Array } | { credit: number } | { close: true };

let device: Node | undefined;
let compiled: Promise<WebAssembly.Module> | undefined; // the node, once compiled

// The device's local space, run beside its node by whichever worker runs that, under the same lock, and so by one worker
// at a time; opened only as the first pipe to it comes, for a node costs some megabytes whether anything is written in it
// or not. Should it stop of itself, it is opened anew as a pipe to it next comes, once its files are let go of; and it is
// let go of with the device's node, as this worker lets go of the store.
let local: Promise<Node> | undefined;
let localGone: Promise<unknown> = Promise.resolve(); // the one before, until its files are let go of
let localVolume: OpfsVolume | undefined; // while it is being opened, or runs
let localRunning: Node | undefined; // once it is open

let localRefused: LocalRefused | undefined; // said once, and not tried again while this worker holds the store

function localHere(): Promise<Node> {
  if (!device || leaving) return Promise.reject(new Error("no node runs here"));
  if (localRefused) return Promise.reject(localRefused);
  if (local) return local;
  const opening = (local = localGone.then(async () => {
    if (!device || leaving) throw new Error("no node runs here");
    const path = `${LOCAL_STORES}/${options.name}`; // apart from every store a device may be named: see LOCAL_STORES
    const volume = (localVolume = await OpfsVolume.at(path));
    if (!device || leaving) throw (volume.close(), new Error("no node runs here"));
    // Compiled as the device's node was, before it ran.
    return openLocal(device, { volume, module: await compiled!, where: `the origin's file system, at ${path}` });
  }));
  opening.then(
    (n) => {
      if (local !== opening) return void stopNow(n); // let go of as it opened
      localRunning = n;
      n.onFailure = () => {
        if (localRunning === n) localRunning = undefined;
        if (local === opening) local = undefined;
        localGone = n.close().catch(() => {});
      };
    },
    (e) => {
      if (local === opening) local = undefined; // else tried again as a pipe to it next comes
      if (e instanceof LocalRefused && !localRefused) (localRefused = e), console.error(e.message);
    },
  );
  return opening;
}

// Lets go of the local space, once its files are closed: as the store is let go of, that whoever has it next may open it.
async function closeLocal(): Promise<void> {
  const l = local;
  local = undefined;
  localVolume = localRunning = localRefused = undefined;
  await Promise.all([l?.then((n) => n.close(), () => {}), localGone]);
}

// The same at once, as this worker leaves: what runs is stopped then and there, what it holds made durable and its files
// closed (Node.closeNow); what is still being opened is given up, its volume let go of, which closes what of it is open.
function stopLocalNow(): void {
  if (localRunning) return stopNow(localRunning);
  try {
    localVolume?.close();
  } catch {
    // let go of all the same
  }
}
let channel: BroadcastChannel;
const carried = new Set<() => void>(); // pipes carried to the leader: how to break each
const waiting = new Map<string, (answer: { value?: unknown; error?: string; name?: string }) => void>();
const unheard = new Map<string, Shout>(); // said to the leader, and not yet answered

const taken = new Set<string>(); // asks of this worker's that the leader said it was doing
// Asks of this worker's sent while another may have been running the node, as far as it has heard: done, it may be, by one
// that then went, its word of it still on its way, whatever comes on the channel and the store's lock not keeping order
// between them. Asked of one opening the store, which says it holds it, and answers nothing until it has opened it, they
// were done by nobody.
//
// So each time a worker comes to hold the store it is a leadership of its own, named afresh (`epoch`), which says so with
// all it says as it holds it; and an ask is said only to the leadership running the node, as far as this worker has heard
// (`leading`), and done only by that one, never by one after: kept until a node runs, or this worker runs it, what was
// never said was done by nobody, and is done once, by whoever runs it first. One said, and unanswered as whoever held the
// store lets go of it, may have been done by that leadership, as it went (`maybeDone`), and by no other: unless it says
// it has let go, not having said it was doing it, when it was done by nobody, and is said again. A leadership does what
// it is asked once, answering what is asked again as it answered it first (`executed`), and does what it is asked as it
// hears it, there and then, saying it is doing it first, and so before it says it has let go.
const posted = new Map<string, string>(); // asks said, and unanswered, to the leadership running the node now: to which
const maybeDone = new Map<string, string>(); // of those, the ones unanswered as whoever held the store let go of it
let epoch: string | undefined; // this worker's leadership, while it holds the store, and after, of what it says late
let holder: string | undefined; // the leadership holding the store, by what was heard last: what one that has gone says is late
let leading: string | undefined; // of that, the leadership known to be running the node, which asks are said to
const executed = new Map<string, { value?: unknown; error?: string; name?: string }>(); // done here, as leader, by id
const timers = new Map<number, ReturnType<typeof setTimeout>>(); // the tab's

// What this worker says of itself, rather than as it is asked: to its tab, and with tellAll to every other worker too. Once
// it is leaving, nothing: the store is let go of, or is being, which is no failure nor anything else to tell, and its tab
// is going. All a worker leaving still says is that it is there, asked while it holds the store and lets go of it, and
// what credentials its tab gave, which are its tab's to give.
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
    if (leaving) return; // the tab keeps it, for whichever worker it starts next
    const id = c.after;
    timers.set(id, setTimeout(() => (timers.delete(id), tell({ due: id })), c.ms));
  } else if ("cancel" in c) clearTimeout(timers.get(c.cancel)), timers.delete(c.cancel);
  else if ("ask" in c) ask(c.op, c.args, (a) => tab.postMessage({ answer: c.ask, ...a } satisfies Report));
  else if ("visible" in c) seen(c.visible === true);
};

// Whether this worker's tab is visible, as its tab says: said to every other worker while this one runs
// the node, so that each knows whether the tab running it is one the user sees (docs/design/tab-leadership.md). One stuck
// opening the store says nothing of itself (here), and so nothing of this.
let visible = true;
function seen(now: boolean): void {
  if (now === visible) return;
  visible = now;
  if (holding && device) channel.postMessage({ seen: now, from: epoch } satisfies Shout);
}

let options: Options;
let contending = false; // in line for the store, or running it
let leaving = false; // closed, or about to be stopped: the store is let go of, and never had again
let letGo: (() => void) | undefined; // ends the running of the node here, closed or put away, and so the hold on the store
let line: AbortController | undefined; // gives up this worker's place in line for the store, while it is in line
let held: Promise<void> = Promise.resolve(); // resolves once this worker holds the store no longer, nor is in line for it
let holding = false; // has the store's lock, and is opening it, running it or letting go of it
let opening: OpfsVolume | undefined; // the store's directory, while this worker holds it
let stage = 0; // how far it has got in opening the store, or letting it go: see here()
// What waits on another worker holding the store (see listen): had only while this worker neither holds it nor is leaving.
let silence: ReturnType<typeof setTimeout> | undefined; // until what waits on whoever holds the store is given up on
let holderHeard = false; // whoever holds the store, since this worker last looked
let probeHeard = false; // another worker asking whether it is there, since this one last looked
let otherHeard = false; // a holder other than this worker's saying it is there, since this one last looked
// Asked whether it is there, the holder says so, and which of what it was asked it answers: what answers this worker's
// asking since it last had the holder held the store after that, and so is the holder there is now, or one after it;
// whereas anything else a holder says may come after what the next said. So the holder is had anew only so (`heldBy`),
// and anything else that says another holds the store has this worker ask (`doubt`), saying nothing more to the holder it
// had until it is answered.
const probes = new Set<string>(); // this worker's asking whether the holder is there, since it last had the holder
const doubted = new Set<string>(); // leaderships that said they hold the store, since then, as this worker asked
let doubt = false;
let asking: string[] = []; // others' asking, as this worker holds the store, not yet answered
let hereLater: ReturnType<typeof setTimeout> | undefined; // the holder's answer to what it was asked within a second of the last
const ended = new Set<string>(); // leaderships that said they let go, or failed: nothing they say holds the store again
const forget = () => ended.size > 1024 && ended.delete(ended.values().next().value!); // the oldest, long gone
const awaiting = new Map<string, number>(); // pipes carried to the leader, sent something it has not answered, as of when
const echoing = new Set<string>(); // of those, the pipes let go of, waiting for the leader to say it has closed its end
let quiets = 0; // times this worker has begun to look whether whoever holds the store is there: when, for `awaiting`

/** What went wrong, as a tab is told it: the error's name too, where it is one an application may tell apart. */
export type Failure = { message: string; name?: string };
const failure = (e: unknown): Failure =>
  e instanceof Error ? { message: e.message, ...(told(e.name) ? { name: e.name } : {}) } : { message: String(e) };
// The names of errors an application may tell apart, as a tab is told them: any other is an Error.
const told = (name: unknown): name is "StoreLocked" | "Uncertain" => name === "StoreLocked" || name === "Uncertain";

function open(o: Options): void {
  let name: string;
  try {
    name = storePath(o.name); // what its lock, its channel and its directory are all named by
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

// This tab's credential: to the node, if it runs here, and to every other worker. Given anew, it is the newest; given again,
// it is as it was given, and only if it is the newest still. Returns when it is said to have been given.
function give(credential: string | Uint8Array, at: number, anew: boolean): number {
  const given: Given = anew ? { credential, at: Math.max(at, (newest?.at ?? 0) + 1), by: me } : { credential, at, by: me, old: true };
  if (!anew && !newer(given)) return given.at;
  newest = given;
  mine = anew ? given : undefined;
  present();
  channel.postMessage(given satisfies Shout);
  if (anew) tell({ credentialAt: given.at }); // for its tab to give again, as of then, should it start another worker
  return given.at;
}

function newer(g: Given): boolean {
  return !newest || g.at > newest.at || (g.at === newest.at && g.by > newest.by);
}

// To the node running here, if it is: one that has stopped presents nothing, and the next is opened with the newest.
function present(): void {
  try {
    device?.setCredential(newest!.credential);
  } catch {
    // stopped, and so about to be let go of
  }
}

// Another tab's: taken if it is newer than any this worker knows of, unless it was given before what this worker's own tab
// gave anew, which is then given again as newer. Anything on the channel is of this origin, which may open the device and
// do as it likes with it anyway; but what is not a credential is not taken as one, nor one said to have been given further
// ahead of any this worker knows of, or of its time, than any clock could be: what is given after it would be later still,
// and at last too late to be counted. Judged by what it knows as much as by its clock, which may have been set back since
// the others gave what they did: what is given here after it is given later anyway. (A script of the origin that said one
// further ahead again, eight thousand times over, could count them out at last: as it could give a credential itself, or
// open the device and do as it likes with it. The origin is what a browser trusts its device to.)
function heardGiven(g: Given): void {
  if (!(typeof g.credential === "string" || g.credential instanceof Uint8Array) || typeof g.at !== "number" || typeof g.by !== "string") return;
  if (!(g.at > 0 && g.at <= Math.max(Date.now(), newest?.at ?? 0) + AHEAD) || !newer(g)) return;
  if (g.old === true && mine && mine === newest) {
    give(mine.credential, g.at + 1, true); // what this tab gave since stays the newest
    return;
  }
  newest = { credential: g.credential, at: g.at, by: g.by };
  if (g.old !== true) mine = undefined; // given since, by another
  present();
}

const AHEAD = 2 ** 40; // ms, some thirty years: more than any clock is wrong by, and less than counting can be thrown out by

// Gets in line for the store. Whoever holds its lock runs the node, for as long as its tab lives; one whose node stopped,
// or never started, gets in line again when it is next wanted, by its tab asking or dialling, and tries again then: so a
// store whose storage failed is run again once it can be, and one that cannot be is tried no more often than its clients
// dial, which they do less and less often while they cannot.
function contend(): void {
  if (contending || leaving) return;
  contending = true;
  const o = options;
  // Nothing of the store is let go of, lock and all, while any of its files is open or being opened: the next to have the
  // lock would find it held. Node.open, failing, has let go of every one; and `close` says when they are.
  const giveUp = (line = new AbortController());
  const request = navigator.locks.request("zsp:" + o.name, { signal: giveUp.signal }, async () => {
    if (line === giveUp) line = undefined; // had: nothing to give up now but the store itself
    if (leaving) return;
    holding = true;
    holderChanged(); // what waited on whoever held the store waits on this worker now, which answers it or says it failed
    holder = epoch = crypto.randomUUID(); // a leadership of its own: what it did before, it did with a node gone
    leading = undefined;
    executed.clear();
    hereAnew(); // and, holding it anew, it has said nothing of how far it has got, nor been asked anything
    channel.postMessage({ holding: true, from: epoch } satisfies Shout); // and on every other, which waits on this one now
    try {
      await hold(o);
    } finally {
      // Whatever came of it, the lock is let go of now, and this worker says it is there no more: what waits on whoever
      // has it next, as asks made while this one let go of it do, waits as any does.
      holding = false;
      opening = undefined;
      hereAnew(); // nor answers, later, what it was asked as it held it: the next leadership here is asked anew
      listen();
    }
  });
  held = Promise.all([held, request.catch(() => {})]).then(() => {}); // given up while in line, it is refused
}

// Runs the node, with the store's lock: from opening the store, step by step, each of which counts as getting on (see
// here()), to letting it go once every file is closed. Left as it opens, it opens nothing more, and tells nobody it failed.
async function hold(o: Options): Promise<void> {
  let node: Node;
  let ended: Promise<Error | undefined>; // failed, or closed or put away
  let stopped: Error | undefined;
  try {
    const volume = (opening = await OpfsVolume.at("zsp/" + o.name));
    volume.onStep = gotOn;
    stage++, gotOn();
    if (leaving) return volume.close();
    try {
      await notLocal(volume); // a device's local space, as a store named so as to be one would be, is no device
    } catch (e) {
      volume.close();
      throw e;
    }
    // Compiled once, and kept for every time this worker holds the store again: under load, compiling the node was the
    // longest step a worker coming to hold the store took itself (docs/design/tab-leadership.md, cost of a hand-over).
    const module = await (compiled ??= loadModule(o.wasm ? new URL(o.wasm, tab.location.href) : undefined).catch((e) => {
      compiled = undefined; // tried again, the next time
      throw e;
    }));
    stage++, gotOn();
    if (leaving) return volume.close();
    // Partial unless told otherwise: a browser holds what its tabs watch and ask about, not the whole space.
    const given = newest;
    node = await Node.open({ volume, module, full: o.full === true, keep: o.keep, credential: given?.credential });
    stage++, gotOn();
    ended = new Promise((done) => {
      letGo = () => done(undefined);
      node.onFailure = (e) => done((stopped ??= e)); // at once, should it have failed in its first turn, as it opened
    });
    if (newest !== given && !stopped) node.setCredential(newest!.credential); // given while it opened
  } catch (error) {
    contending = false;
    if (!leaving) fail(failure(error)); // and else let go of as asked, which is no failure
    return;
  }
  if (leaving) stopNow(node), letGo!(); // closed or put away as it opened
  else if (!stopped) {
    device = node;
    holderChanged(); // what waited on this worker has it here now
    tell({ leading: true }); // and its tab's clients may dial it at once
    leading = epoch;
    channel.postMessage({ leader: true, from: epoch, visible } satisfies Shout);
    gotOn(); // and so there, for whatever asked whether it is as it got nowhere
    tellSpace();
    // What this worker itself was waiting to hear, it now answers: but what the one before may have done already, it says
    // may have been.
    for (const [id, s] of unheard) if ("ask" in s) settle(id, gone(id, s.op) ?? answer(s.op, s.args));
  }
  // Held until the worker is gone with its tab, or the node is closed or put away; or until it stops of itself: then
  // every tab is told, at once, and another worker may have the store, and try, once its files are let go of.
  const error = await ended;
  letGo = undefined;
  if (device === node) device = undefined;
  if (error) {
    contending = false;
    fail(failure(error));
  }
  await Promise.all([node.close(), closeLocal()]); // the lock let go of only once neither has a file open
}

// Lets go of the store for good, as the device is closed or its tab is about to stop this worker: the node is stopped, what
// it holds made durable, and every file closed, at once, for nothing after this is sure to be run; what is being opened is
// given up, and what of it is open closed; a place in line is given up; and the lock is let go of once nothing is being
// opened, unless the worker is stopped first, which lets go of it anyway. Resolves once it is. Chrome runs what was sent a
// worker before it stops it, and so this; and whatever any of it throws, the rest is done. Nothing here waits on whoever
// holds the store any more: what this worker asked of it is answered no more, the pipes it carried to it are broken, and
// its tab, going, is told nothing more but what it asks.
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
  // Doing nothing more asked, it says so, behind all it did: whatever it had not said it was doing, it did not do.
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

// Stops a node at once, as this worker leaves, whatever stopping it throws: its files are closed all the same
// (Node.closeNow), and the store is let go of once they are, as ever.
function stopNow(node: Node | undefined): void {
  try {
    void node?.closeNow().catch(() => {});
  } catch {
    // stopped all the same
  }
}

const away = () => void leave();

// Its tab's pipes still open, here or carried to the leader: by one way and another of letting go of each.
const tabPipes = new Set<object>();
let drained: (() => void) | undefined; // what is done once there are none, as this worker goes at its tab's word
function tabPipeEnded(pipe: object): void {
  tabPipes.delete(pipe);
  const then = drained;
  if (then && tabPipes.size === 0) (drained = undefined), then();
}

// Put away by a tab that has what it wrote still to be acknowledged: it has closed every pipe, each close behind what the
// pipe carried, and is not stopping this worker, which goes itself once it has had all of that, every pipe closed. What
// came to the node here is then made durable, as the node is stopped (leave); what was carried to the leader has been
// heard by it, its close with it.
function drainAway(): void {
  drained = () => void leave().then(() => (tab as { close?: () => void }).close?.());
  if (tabPipes.size === 0) tabPipeEnded({});
}

// Every tab hears that the node has stopped, its storage having failed; this one too, which hears nothing it says.
function fail(f: Failure): void {
  leading = undefined; // nobody runs the node now, until another says it has opened it
  failedAsks(f);
  // What waited on this worker is answered, it having failed: every client dials again, and so it is wanted, and tries again.
  holderChanged();
  tellAll({ failed: f.message, name: f.name });
}

// Every tab hears what space the device is of, whichever tab changed it.
function tellSpace(): void {
  tellAll({ space: device?.space });
}

function breakCarried(): void {
  for (const breakOff of [...carried]) breakOff();
}

// ---------------------------------------------------------------- the device, for any tab

// Answered by `reply`, there and then as it is settled, so that its tab hears the answer before anything said after it, as
// that the store has failed: every answer settled is said before the failure that settled it.
function ask(op: Op, args: unknown[], reply: (answer: { value?: unknown; error?: string; name?: string }) => void): void {
  if (!channel && op !== "close") return reply({ error: "the device was never opened: its name names no store" });
  if (op === "credential") {
    const c = args[0];
    const at = args[1];
    if (!(typeof c === "string" || c instanceof Uint8Array) || typeof at !== "number") return reply({ error: "a credential is a string or bytes" });
    return reply({ value: give(c, at, true) }); // given now, and so after any this worker knows of
  }
  if (op === "close") {
    // This tab's device goes: if this worker runs the node, or is opening it, it is stopped as it should be, what it holds
    // written down, and the store let go of, before the worker goes and another takes it. Another's node is not this
    // tab's to stop: this worker's place in line for it is given up.
    return void leave().then(() => reply({}));
  }
  if (device) return reply(answer(op, args));
  if (leaving) return reply({ error: "the device is closed" }); // and nothing waits on whoever holds the store
  contend();
  const id = crypto.randomUUID();
  waiting.set(id, reply);
  shout(id, { ask: id, op, args });
}

// A node's storage failing as something is done means that what was done may or may not be durable: what was written of it
// may be read back once the store is opened again, though its flush failed. So what fails as storage does is Uncertain,
// unless it may be done again; what was refused because storage had failed before is plainly failed, never begun. The store's
// directory counts what of its files failed, as it does, whatever the node makes of it then.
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
        return { value: { taken, space: d.space } }; // the space it is of with it, as one answer: nothing more to ask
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
        return {}; // see ask
    }
  } catch (e) {
    const error = e instanceof Error ? e.message : String(e);
    if (e instanceof Error && e.name === "Uncertain") return { error, name: "Uncertain" }; // as the node says
    if ((volume?.failures ?? 0) !== before && !AGAIN.has(op)) return { error: `${error}, as this was done: it may or may not have been`, name: "Uncertain" };
    return { error };
  }
}

// Whatever was asked of a node that stopped, or of one that never came to be, and not answered, was not done, and the tab
// is told it failed: it is not to be done by the next, either.
// What the leader said it was doing, before it failed or went quiet, may have been done: Uncertain, never plainly failed.
// And given up on as it says nothing, a holder may yet do whatever was said to it, as one frozen does once it is thawed:
// what it was asked is Uncertain then, said or not that it was doing it. One that said it failed did nothing more.
function failedAsks(f: Failure, silent = false): void {
  for (const [id, done] of waiting) {
    const u = unheard.get(id);
    unheard.delete(id);
    const begun = taken.delete(id) || maybeDone.has(id) || (silent && posted.has(id));
    maybeDone.delete(id);
    posted.delete(id);
    const again = u !== undefined && "ask" in u && AGAIN.has(u.op); // done or not, it is the same: never Uncertain
    done(begun && !again ? { error: `${f.message}, as the device's leader did this: it may or may not have been done`, name: "Uncertain" } : { error: f.message, name: f.name });
  }
  waiting.clear();
}

// What a leader that has gone was doing as it went, or may have been, and so may have done: unless it may be done again, it
// is Uncertain, rather than done twice.
function gone(id: string, op: Op): { error: string; name: string } | undefined {
  const begun = taken.delete(id);
  const maybe = maybeDone.delete(id);
  posted.delete(id);
  if (AGAIN.has(op) || !(begun || maybe)) return undefined;
  return { error: "the tab running the device went as it did this, which may or may not have been done", name: "Uncertain" };
}

// Says something to the leader, and again to every new one until it is answered: one opening its store hears nothing.
function shout(id: string, s: Shout): void {
  unheard.set(id, s);
  if ("ask" in s) {
    if (holding || leading === undefined || doubt) return void listen(); // kept, until a node runs, as it is known to: said then, or done here
    posted.set(id, leading);
    s = { ...s, to: leading };
  }
  channel.postMessage(s);
  listen();
}

// What waits on whoever holds the store, asks and pipes carried to it, is given up on, said to have failed as the store is
// locked, should nothing that holds it say anything for HEARD_WITHIN, nor when asked whether it is there for as long again:
// for a live one answers at once, or, opening the store, says it is there while it gets on with it. One that answers
// nothing holds it all the same, and this worker would wait in line for ever, as when a tab's renderer has hung, or crashed
// and not been let go of, which Chrome has been seen to do on Linux: its tab is told so, rather than nothing, and every
// pipe carried to it is broken. This worker stays in line, and has the store should it ever be let go of. A pipe that was
// sent something and answered nothing is waited on until the holder is heard from, by the pipe or as asked; with nothing
// waiting, nothing is asked, and no timer is set. Asked by another worker meanwhile, this one need not ask too: what the
// holder says, every worker hears.
//
// Only another worker is waited on so: one holding the store answers what is asked of it, or says it failed, itself, and
// one leaving waits on nobody. So the silence is kept only while this worker neither holds the store nor is leaving, and
// let go of as it comes to hold it, or leaves. What waits on the holder is kept whoever that is, but by one leaving, and let
// go of as that holder is waited on no more (holderChanged). Asked, or a pipe carried, as a node that failed lets go of the
// store, it waits on the next holder, as it would once this worker held the store no more.
const waitingOnHolder = () => waiting.size > 0 || awaiting.size > 0;
const listening = () => !holding && !leaving;
function listen(): void {
  if (silence !== undefined || !listening() || !waitingOnHolder()) return;
  let askedHolder = false;
  // Each time it looks, anew: what was sent before, the holder has once it is heard from after.
  const look = () => {
    quiets++;
    holderHeard = probeHeard = otherHeard = false;
    silence = setTimeout(quiet, HEARD_WITHIN);
  };
  const quiet = () => {
    silence = undefined;
    // What was sent it before it was last heard from, it has, being there; what since, it may yet answer. A pipe's close is
    // had only once the holder says it has closed its end, there or not.
    if (holderHeard) for (const [n, at] of awaiting) if (at < quiets && !echoing.has(n)) awaiting.delete(n);
    if (!waitingOnHolder()) return;
    // Asked, by this worker or another, a holder that is there answers within a second: so another's asking, unanswered
    // for as long as this waited, is this worker's too. But one that answered another is there, though not the holder
    // this worker had: it asks, and waits for it. And one doubting which holds the store waits on the answer to its own
    // asking, and nothing else: what the holder it had says to others is no answer to that, nor what another's asking
    // has answered; unanswered for a silence, it asks again, and given up on after another.
    const heardHolder = holderHeard && !doubt;
    if (heardHolder || !askedHolder || otherHeard) {
      if (!heardHolder && (doubt || !probeHeard || otherHeard)) probe();
      askedHolder = !heardHolder;
      return look();
    }
    const f: Failure = { message: "the store is held by something that does not answer: another tab of this site, hung, or the browser, until it is restarted", name: "StoreLocked" };
    failedAsks(f, true);
    breakCarried(); // and so every client dials again, and is told so again should it be so still
    unlisten(); // and nothing waits on it any more
    tell({ failed: f.message, name: f.name });
  };
  look();
}

// A pipe carried to the leader has been sent something it has not answered, as of `at`, or now: waited on, if another holds
// the store.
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

// Whoever holds the store has changed, or has answered, or failed, all that waited on it. Its lock is had by one at a time,
// and whoever has it says so as it does, however the one before went: so every change of holder is heard by every worker,
// and comes here. The ways it changes, and what each worker hears of it:
//   the holder fails, as it opens or after: it says so, { failed }; and the next to have the lock says so, { holding };
//   it is closed, put away, or gone with its tab, its worker stopped or its renderer crashed: nothing; but the next says so;
//   it never lets go, hung: nothing, and what waits on it is given up on (listen), this worker staying in line;
//   this worker has the lock (contend), and then opens its node, or fails (hold);
//   the next, once it has opened its node, says so, { leader }, and answers what was asked of the one before, asked again.
// Each ends all of waiting on the one before: the pipes carried to it, which it serves no more, what was sent it, the
// silence, and that it was asked whether it is there and said nothing. What is still waiting waits on the next afresh,
// asked whether it is there before it is given up on. (test/worker.ts goes through each of these.)
function holderChanged(): void {
  breakCarried();
  unlisten();
  listen();
  // What was asked while the one before may have run the node, and is unanswered, it may have done as it went.
  for (const [id, to] of posted) if (unheard.has(id)) maybeDone.set(id, to);
  posted.clear();
}

// Asked whether it is there, the worker that holds the store says so if it is running the node, or if it has got on with
// opening the store, or letting it go, since it last said so: one stuck, waiting on a file that never opens, a fetch that
// never ends, is not there for anything that waits on it. Said once a second at most, for every worker hears it. How far
// it has got is counted in part by its volume, had anew each time it comes to hold the store, and so may come to what it
// said as it held it before: what it said then is let go of as it holds it again, and it says it is there when first asked.
let saidStage = -1;
let saidAt = -Infinity;
// Each leadership's own: what one was asked, and how far it said it had got, and when, are none of the next's.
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
  if (!device && got === saidStage) return; // stuck: not there
  // Asked again within the second, it answers at the end of it, all it was asked: none goes unanswered by one there. But
  // asked by more than it keeps, it answers them at once, rather than let one go unanswered.
  if (now - saidAt < 1000 && !crowded) return void (hereLater ??= setTimeout(() => ((hereLater = undefined), holding && here()), 1000 - (now - saidAt)));
  clearTimeout(hereLater);
  hereLater = undefined;
  saidStage = got;
  saidAt = now;
  // Which leadership it is, and whether it runs the node: so whoever hears it has the holder as it is, whatever it heard
  // before, in whatever order what each holder said came.
  channel.postMessage({ here: true, from: epoch, running: device !== undefined, probes: asking.splice(0), visible } satisfies Shout);
}

// Asked whether it is there as it got nowhere, since it last said so, the holder says nothing then; but what asked is
// answered once it gets on, by a step of its volume's or of its own, or runs the node: else it would wait for another to
// ask, and give up on a holder there, as another's asking it heard kept it from asking again.
function gotOn(): void {
  if (holding && asking.length > 0) here();
}

// Asks whoever holds the store whether it is there: it says so, and who it is.
function probe(): void {
  const p = crypto.randomUUID();
  probes.add(p);
  if (probes.size > 64) probes.delete(probes.values().next().value!);
  channel.postMessage({ anyone: true, probe: p } satisfies Shout);
}

// Leadership `e` may hold the store, rather than the holder this worker has: it asks, once for each that says so, and
// says nothing more to the holder it has until it is answered. One leaving waits on no holder, and asks nothing.
function doubtHolder(e: string): void {
  if (leaving) return;
  doubt = true;
  if (doubted.has(e)) return;
  doubted.add(e);
  probe();
}

// The store is held by leadership `e`, running the node or still opening the store, as it says itself: whatever this
// worker had of the holder before, which may be one gone, its word come late, the channel keeping no order between what
// different workers say. Once it runs the node, what was asked and never said is said to it; what was said to one before
// may have been done there, unless it may be done again.
function heldBy(e: string, running: boolean): void {
  if (ended.has(e) || holding) return; // gone, or this worker holds the store itself: what it says comes late
  // What was carried to one that is gone, or to this one as it opened, which served none of it, is waited on no more, and
  // the holder is waited on afresh: as it changes, or comes to run the node. But the first heard of, as this worker has
  // just begun, running the node, is the one all that was carried went to, and was waited on.
  if (holder === undefined ? !running : e !== holder || (running && leading !== e)) holderChanged();
  const anew = running && leading !== e;
  holder = e;
  leading = running ? e : undefined;
  if (anew) tell({ leading: true }); // a node runs now: this tab's clients may dial it at once
  if (!running || doubt) return;
  for (const [id, u] of [...unheard]) {
    if ("open" in u || posted.has(id)) continue;
    const lost = "ask" in u ? gone(id, u.op) : undefined;
    if (lost) settle(id, lost); // no word from the new one, which is waited on as it was
    else {
      if ("ask" in u) posted.set(id, e);
      channel.postMessage("ask" in u ? { ...u, to: e } : u);
    }
  }
}

// What was asked is answered: by whoever holds the store, or here, by this worker as it opens its node or as the one that
// went may have done it. Only what is heard from the holder is word from it (heard).
function settle(id: string, a: { value?: unknown; error?: string; name?: string }): void {
  const done = waiting.get(id);
  unheard.delete(id);
  waiting.delete(id);
  taken.delete(id);
  posted.delete(id);
  maybeDone.delete(id);
  if (!waitingOnHolder()) clearTimeout(silence), (silence = undefined); // nothing more to wait on it for
  done?.({ value: a.value, error: a.error, name: told(a.name) ? a.name : undefined });
}

// Anything on the channel is of this origin; but what is not as a worker says it is ignored, rather than thrown at.
function heard(s: Shout): void {
  if (typeof s !== "object" || s === null) return;
  const said = (s as { from?: unknown }).from;
  // What a leadership that has gone says, late, is of no holder now: it settles what it answers, which it did, and no more.
  const fromHolder = typeof said !== "string" || holder === undefined || said === holder;
  // Whoever holds the store is there: as this worker has it, which a word from another is not.
  if (("leader" in s || "taking" in s || "answer" in s) && (typeof said !== "string" || said === holder)) holderHeard = true;
  if ("failed" in s) {
    if (typeof said === "string") ended.add(said), forget();
    if (typeof s.failed !== "string" || !fromHolder) return;
    leading = undefined; // nobody runs the node now, until another says it has opened it
    const f: Failure = { message: s.failed, ...(s.name === "StoreLocked" ? { name: s.name } : {}) }; // a holder's failure, which is never Uncertain
    failedAsks(f);
    holderChanged();
    tell({ failed: f.message, name: f.name });
  } else if ("space" in s) {
    if (s.space !== undefined && typeof s.space !== "string") return;
    tell({ space: s.space });
  } else if ("left" in s) {
    if (typeof said !== "string") return;
    ended.add(said), forget();
    // Whatever it was asked and had not said it was doing, it did not do, whenever this is heard: said again, to the next.
    for (const [id, to] of [...posted, ...maybeDone]) if (to === said && !taken.has(id)) posted.delete(id), maybeDone.delete(id);
    if (said !== holder) return; // late: another holds the store already
    leading = undefined;
    holderChanged();
  } else if ("holding" in s) {
    // A new holder, opening the store, the one before having let go of it: or so it said, before another may have.
    if (typeof said !== "string") (leading = undefined), holderChanged(); // of a holder that says nothing of who it is
    else if (said !== holder && !ended.has(said)) doubtHolder(said);
  } else if ("leader" in s) {
    if (typeof said !== "string" || ended.has(said)) return;
    // The holder this worker has, come to run the node, as it says behind what it said before; or another, which may be
    // late, or this worker's holder one gone: which, it asks.
    if (said === holder) heldBy(said, true);
    else doubtHolder(said);
  } else if ("here" in s) {
    if (typeof said !== "string") return void (holderHeard = true); // of a holder that says nothing of who it is
    if (ended.has(said)) return;
    const fresh = Array.isArray(s.probes) && s.probes.some((p) => probes.has(p));
    if (fresh) {
      // The holder there is, or one after it: had from now, and what was asked since, before, is of no holder now.
      probes.clear();
      doubted.clear();
      doubt = false;
      holderHeard = true;
      heldBy(said, s.running === true);
    } else if (said === holder) {
      holderHeard = true;
      if (s.running === true && leading !== said) heldBy(said, true);
    } else if (holder === undefined && s.running !== true) {
      holderHeard = true; // the only holder it knows of, opening the store: there, with nothing to say to it yet
    } else (otherHeard = true), doubtHolder(said);
  } else if ("by" in s) {
    heardGiven(s);
  } else if ("credentials" in s) {
    if (newest) channel.postMessage({ ...newest, old: true } satisfies Shout); // to one that has just begun, and so to all
    if (device) channel.postMessage({ leader: true, from: epoch, visible } satisfies Shout); // and which leadership it may ask
  } else if ("anyone" in s) {
    probeHeard = true;
    if (typeof s.probe === "string" && holding) asking.push(s.probe);
    // Asked by more than it keeps, it answers at once; or, stuck, lets go of the oldest, which asks again after a silence.
    if (holding) here(asking.length > 64);
    if (asking.length > 64) asking.shift();
  } else if ("taking" in s) {
    if (typeof s.taking === "string" && waiting.has(s.taking)) taken.add(s.taking);
  } else if ("answer" in s) {
    if (typeof s.answer !== "string") return;
    settle(s.answer, s);
  } else if (device && "ask" in s) {
    if (typeof s.ask !== "string" || typeof s.op !== "string" || !Array.isArray(s.args) || s.to !== epoch) return; // another's
    // Done once, whatever is said again as messages cross: asked again, it is answered as it was first.
    const first = executed.get(s.ask);
    if (first) return void channel.postMessage({ answer: s.ask, ...first, from: epoch } satisfies Shout);
    // Said before it is done, so that should this worker go as it does it, the asker knows it may have been.
    if (!AGAIN.has(s.op)) channel.postMessage({ taking: s.ask, from: epoch } satisfies Shout);
    const done = answer(s.op, s.args);
    executed.set(s.ask, done);
    if (executed.size > 4096) executed.delete(executed.keys().next().value!); // the oldest, long answered
    channel.postMessage({ answer: s.ask, ...done, from: epoch } satisfies Shout);
  } else if (device && "open" in s) {
    if (typeof s.open !== "string" || !s.open.startsWith(channel.name + ":")) return;
    serve(new BroadcastChannel(s.open));
  }
}

// ---------------------------------------------------------------- pipes

// A tab's client wants a pipe: to the node here, or carried to the leader.
function connect(port: MessagePort): void {
  const toTab = (say: Say) => ("data" in say ? port.postMessage(say, [say.data.buffer as ArrayBuffer]) : port.postMessage(say));
  // Draining, as its tab is put away, it takes no pipe it would then wait on: its tab dials those of the next worker.
  if (drained) return toTab({ close: true }), port.close();
  const pipe = {};
  if (device) {
    tabPipes.add(pipe);
    const wire = attach(toTab, () => (port.close(), tabPipeEnded(pipe)));
    port.onmessage = (e: MessageEvent<Say>) => (wire ? onSay(wire, e.data) : undefined);
    return;
  }
  if (leaving || !channel) return toTab({ close: true }), port.close(); // carried nowhere: the device is closed, or never was
  contend();
  // The leader may not be listening on the pipe's own channel until it says so: until then what the tab says waits here.
  const name = channel.name + ":" + crypto.randomUUID();
  const far = new BroadcastChannel(name);
  let heardBack = false;
  const early: Say[] = [];
  let open = true;
  let ending = false; // its client has let go of it: that is on its way to the leader, behind all it said
  // Should the leader not hear of it, or not answer, as one opening the store, closing it or frozen does not, the client
  // is told it is broken: it dials again, and this worker, in line for the store, may by then have it.
  let unanswered: ReturnType<typeof setTimeout> | undefined;
  // Held for as long as the pipe is: the leader waits for it, and so learns when this end has gone, tab and all.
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
  // Its client lets go of it: the close goes to the leader behind everything it said, as all it says does, those waiting
  // for the leader to hear of the pipe included; and the pipe's lock, by which the leader learns that this end has gone,
  // is let go of only once the leader has heard the close and closed its end, saying so. Let go of sooner, the leader
  // could close its end before it had read what was sent ahead of the close.
  const hangUp = () => {
    if (!open || ending) return;
    ending = true;
    port.close(); // nothing more is to come from the client, nor go to it
    if (heardBack) far.postMessage({ close: true } satisfies Say);
    else early.push({ close: true });
    // Waited on, as anything said to the leader is, till it says it has closed its end, and nothing else it says ends that:
    // should it say nothing, it is asked whether it is there, and given up on, the pipe broken, so that nothing waits on it
    // for ever.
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
    holderHeard = true; // the leader, by the pipe
    if (!ending) awaiting.delete(name); // answered; but let go of, only its close is
    if (!heardBack) {
      heardBack = true;
      clearTimeout(unanswered);
      unheard.delete(name);
      for (const s of early.splice(0)) {
        far.postMessage(s);
        if ("data" in s) awaited(name); // sent only now, and so not yet answered
      }
    }
    if ("close" in say) breakOff();
    else if ("data" in say && !ending) toTab(say);
  };
  void navigator.locks.request(name, () => {
    if (open) {
      awaited(name);
      shout(name, { open: name });
      // Broken off unanswered, it is waited on still, as of when it was sent what it was, until the holder is heard from
      // or given up on: else a client that dials again only now and then would never wait long enough on a holder that
      // answers nothing to be told so.
      unanswered = setTimeout(() => {
        const at = awaiting.get(name);
        breakOff();
        if (at !== undefined) awaited(name, at);
      }, HEARD_WITHIN);
    }
    return held;
  });
}

// A pipe from another tab's worker, on a channel of its own, for as long as that worker holds the pipe's lock: once it lets
// go, by breaking the pipe off or by being gone with its tab, the lock is had here, and the pipe is closed. Said again, it
// is the same pipe.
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
  c.postMessage({ credit: 0 } satisfies Say); // that it is heard
  c.onmessage = (e: MessageEvent<Say>) => onSay(wire, e.data);
  void navigator.locks.request(name, () => {
    served.delete(name);
    onSay(wire, { close: true });
  });
}

// Joins a pipe to the node, or to the local space's as its Hello says (byHello), which may first have to be opened: what is
// said meanwhile waits for it (pipeLater). What is sent it counts against its room until its client's end says it has
// dealt with it.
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

// Its module has run: said first, before anything is heard, so that its tab can tell one that threw as it began from one
// that may have passed on what it was asked.
tab.postMessage({ started: true } satisfies Report);
