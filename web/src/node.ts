// A device's node, which is ../wasm compiled to WebAssembly, with the device's key and store. This file is plumbing between
// the node and the platform: files, WebSockets, a clock and entropy go in; bytes to send, and when next to wake, come out.
// Nothing runs unless something happened: an idle device sets no timer but the one that pings its relays.

import { Store } from "./store.ts";
import { StoreLocked, Uncertain, type Volume } from "./volume.ts";

/** A pipe to a node: what a client sends and is sent. */
export interface Wire {
  send(data: Uint8Array): void;
  close(): void;
}

/** A pipe whose other end is elsewhere, which says itself when it has taken what was sent it. */
export interface FarWire extends Wire {
  /** So many bytes of what was received have been dealt with: the node may send that much more. */
  credit(bytes: number): void;
}

/**
 * Opens a pipe: `receive` is called for every message and `closed` once; with `again` true where a node is there to be
 * dialled at once, as a browser's tab's is when the store has changed hands and the next runs it.
 */
export type Connect = (receive: (data: Uint8Array) => void, closed: (again?: boolean) => void) => Wire | undefined;

export type Level = "debug" | "info" | "warning" | "error";

/** UDP, where the platform has it, as Node does and a browser does not: for direct links between devices. */
export interface Datagrams {
  /** The port it is bound to. */
  readonly port: number;
  /** A STUN server, by which to learn this machine's outside address. */
  readonly stun?: { ip: Uint8Array; port: number };
  /**
   * Every packet that comes, from an address as 16 bytes, IPv4 mapped, and a port; and by IPv6 the address of this
   * machine's it came to, which what answers it is sent from (`local`, one given to `bind6`, or ::1).
   */
  listen(receive: (ip: Uint8Array, port: number, data: Uint8Array, local?: Uint8Array) => void): void;
  /**
   * By IPv6, `from` is the address of this machine's to send from, as given to `bind6`: a packet with none, or one not
   * bound, goes nowhere, but to ::1 (from ::1). By IPv4 there is none.
   */
  send(ip: Uint8Array, port: number, data: Uint8Array, from?: Uint8Array): void;
  /**
   * The only addresses of this machine's to send from by IPv6, and hear at, each by a socket bound to it, so that the
   * system picks no other, as one made from the network card's hardware address (SPEC.md §14): those not given are let
   * go of. Without it, nothing is sent by IPv6 but to ::1.
   */
  bind6?(sources: Uint8Array[]): void;
  /** The same to everyone on a network, by a socket that may broadcast, which `send`'s should not: `send` if not said. */
  announce?(ip: Uint8Array, port: number, data: Uint8Array): void;
  /**
   * This machine's addresses, each with its network's broadcast address if it is IPv4, and of an IPv6 one what the
   * system says of it: one it says nothing of is told to no peer, nor sent from (SPEC.md §14).
   */
  interfaces(): { ip: Uint8Array; broadcast?: Uint8Array; v6?: V6State }[];
  close(): void;
}

/** What the system says of one of this machine's IPv6 addresses. */
export interface V6State {
  /** RFC 4941's, made afresh every so often. */
  temporary: boolean;
  /** To be used no longer. */
  deprecated: boolean;
  /** Not yet known to be this machine's alone (or optimistic, sent from meanwhile). */
  tentative: boolean;
  /** Found not to be. */
  duplicate: boolean;
}

export interface NodeOptions {
  /** Where it keeps what it holds. */
  volume: Volume;
  /** The node, compiled: see ./wasm.ts for where it comes from. */
  module: WebAssembly.Module;
  /**
   * Replicate everything, rather than what clients here watch and ask about: the default, as for zspd; in a browser,
   * `open` makes it partial unless told otherwise. A store may be opened either way, and lose nothing: see docs/web.md.
   */
  full?: boolean;
  /**
   * What a partial replica keeps of what it no longer watches: what nobody here has watched for so many days goes, 30
   * unless said; and when it holds more than so many bytes, 256 MiB unless said, what was watched least lately goes
   * first. Never what it wrote and nobody else is known to have, nor what is watched or asked about. `false` keeps all.
   */
  keep?: { days?: number; bytes?: number } | false;
  /** Presented to relays, whose hosts decide by it whom they serve. */
  credential?: string | Uint8Array;
  /** By default the platform's own. */
  WebSocket?: typeof WebSocket;
  /**
   * Milliseconds a connection to a relay may be quiet before it is pinged, 45,000, and then has to answer, 15,000: for
   * networks that forget sooner. And one dialled has `handshake`, 15,000, to have a session the relay is ready for.
   */
  keepalive?: { idle: number; wait: number; handshake?: number };
  /** UDP, for links straight to other devices; without it, everything goes through relays. */
  datagrams?: Datagrams;
  log?: (level: Level, text: string) => void;
}

interface Exports {
  memory: WebAssembly.Memory;
  buffer(size: number): number;
  data(): number;
  identity(secret: number, into: number): void;
  start(full: number, age: number, bytes: number, local: number): number;
  member(): number;
  held(): number;
  adopt(size: number): number;
  relay(size: number): void;
  stop(): void;
  client(): number;
  input(id: number, size: number): void;
  heard(id: number): void;
  opened(id: number): void;
  closed(id: number): void;
  tick(): number;
  keepalive(idle: number, wait: number, handshake: number): void;
  relays_ready(): number;
  credential_set(size: number): void;
  segment(): number;
  genuine(size: number): number;
  create(): number;
  govern(op: number, size: number): number;
  members(): number;
  held_bytes(): number;
  links_open(port: number, size: number): void;
  links_announce(): void;
  packet(size: number): void;
}

/** What a device may be granted in a scope, beyond reading, which every grant includes. */
export interface Rights {
  write?: boolean;
  call?: boolean;
  /** To be believed about for whom it writes and calls. */
  vouch?: boolean;
}

/** A member of the space, as its roster says. */
export interface Member {
  /** Its key, as `key` gives it: device and signer. */
  readonly key: string;
  readonly id: string;
  readonly owner: boolean;
  readonly admin: boolean;
  /** Whether anything is in force for it. */
  readonly active: boolean;
  /** Whose it is. */
  readonly subject: string;
  /** Its rights in force, by scope. */
  readonly grants: ReadonlyMap<number, Required<Rights> & { read: boolean }>;
}

const GOVERN = { scope: 1, admit: 2, revoke: 3, subject: 4, admin: 5, owner: 6, relay: 7 } as const;
const REFUSED: Record<number, string> = {
  [-1]: "this device is of no space yet",
  [-2]: "no such member, or no sense",
  [-3]: "this device is not an admin of the space",
  [-4]: "only an owner can do that, or an admin who may read every scope",
  [-5]: "that would make an unsound roster: only signed scopes may have readers who do not write",
  [-6]: "the roster was not taken",
  [-7]: "storage has failed, and the node has stopped",
};

const HIGH = 256 << 10; // bytes in flight to a pipe before the node waits for it
const KEEP_DAYS = 30; // what a partial replica keeps of what nobody here watches, unless told otherwise
const KEEP_BYTES = 256 * 2 ** 20;
const KEEP_MOST_DAYS = 36500; // a hundred years, as good as for ever
const DAY = 24 * 3600 * 1000;
const LONGEST = 2 ** 31 - 1; // ms a timer may be set for: one set for longer goes off at once
const PIECE = 64 << 10; // of what a client says, handed to the node at a time
const DRAIN_POLL = 4; // ms between looks at a WebSocket's backlog, while it has one: nothing says when it drains
const HANDSHAKE_WAIT = 15000; // ms a relay dialled has to be ready, as web/wasm/node.odin's handshake_wait
// What a relay says in one WebSocket message, at most (SPEC.md §7): its handshake's answer, and then Noise transport
// messages. One that says more is let go of, and what it said never handed to the node, which would have to hold it.
const HANDSHAKE_2 = 48;
const NOISE_MOST = 65535;
const LEVELS: Level[] = ["debug", "info", "warning", "error", "error"];

const hex = (bytes: Uint8Array): string => Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
const unhex = (s: string): Uint8Array => Uint8Array.from(s.match(/../g) ?? [], (b) => parseInt(b, 16));
const utf8 = new TextEncoder();

type Conn =
  | { kind: "client"; receive: (data: Uint8Array) => void; closed: () => void; inflight: number; open: boolean; far: boolean }
  | { kind: "socket"; ws: WebSocket; heard: number }; // binary messages, so far

/**
 * A pipe to a node that may not be open yet, as a device's local space is opened only once a client of it first dials:
 * what is sent and credited meanwhile waits, and is said to the node in order once it is open. Should it not open, or
 * have no space, or stop, the pipe is closed, as any is whose node is gone, and its client dials again. `far` as `attach`.
 */
export function pipeLater(node: Promise<Node | undefined>, far: boolean, receive: (data: Uint8Array) => void, closed: () => void): FarWire {
  let wire: FarWire | undefined;
  let gone = false;
  const early: (Uint8Array | number)[] = []; // data, or credit
  const end = () => {
    if (gone) return;
    gone = true;
    early.length = 0;
    closed();
  };
  node.then(
    (n) => {
      if (gone) return;
      wire = n && (far ? n.attach(receive, end) : (n.connect(receive, end) as FarWire | undefined));
      if (!wire) return end();
      for (const e of early.splice(0)) typeof e === "number" ? wire.credit(e) : wire.send(e);
    },
    () => end(),
  );
  return {
    send: (data) => {
      if (gone) return;
      if (wire) wire.send(data);
      else early.push(data.slice()); // a copy: what was given may be a view of something its giver goes on using
    },
    credit: (bytes) => {
      if (gone) return;
      if (wire) wire.credit(bytes);
      else early.push(bytes);
    },
    close: () => {
      if (gone) return;
      gone = true; // closed from this end: its client is not told so
      early.length = 0;
      wire?.close();
    },
  };
}

/**
 * Where a device in Node keeps its local space: a directory of this name within its own. A device opened there, at
 * `dir/local`, holds the same directory, by the same lock file as its local space's node, so that only one of them has it
 * at a time, and each looks at what is there (LOCAL_MARK) only holding it. A browser's are kept apart from every store a
 * device can be named, under zsp-local/ (LOCAL_STORES), and so share no directory with any.
 */
export const LOCAL = "local";

/** Where a browser keeps its devices' local spaces, each under its device's name: never under zsp/, where stores are. */
export const LOCAL_STORES = "zsp-local";

/**
 * What says a store is a device's local space, and no device's own: a file of this name in its directory, made before
 * anything else is, saying the device's id. A local space opens no store without it, which may be a device's that has
 * joined a space and has relays, as one opened at `dir/local` would be; nor one another device's key made; and a device
 * opens no store with it, which it could otherwise join to a relay, and so send all of it there.
 */
export const LOCAL_MARK = "local-space";

/**
 * The files a device's directory has its key in: zspd's, and this package's in Node (its store's two copies of what it
 * keeps). A directory in one is a local space, or may be: see host/local.odin's local_dir, which zspd goes by too.
 */
export const DEVICE_KEYS = ["device.key", "device.0", "device.1"];

export const NOT_A_DEVICE =
  "is a device's local space, or in a device's directory, as every local space is: it is never opened as a device of its own, which could then be joined to a space and sent to its relays";

/**
 * Refuses a store that is a device's local space, zspd's or this package's, before anything of it is opened: see
 * LOCAL_MARK. (In Node a store in a device's directory is refused too, as zspd refuses it: see nodejs.ts.)
 */
export async function notLocal(volume: Volume): Promise<void> {
  if ((await volume.list()).includes(LOCAL_MARK)) throw new Error(`this store ${NOT_A_DEVICE}`);
}

// Each device's way to its local space's node, opened if it is not: for its tests, not its users, to whom it is never given
// (this module is not the package's), for the node is not for anyone to govern, join or dial with.
const localNodes = new WeakMap<object, () => Promise<Node>>();
export const keepLocalNode = (device: object, node: () => Promise<Node>): void => void localNodes.set(device, node);
/** For tests: a device's local space's node, opened if it is not. */
export const localNodeOf = (device: object): Promise<Node> => localNodes.get(device)!();

// The device's own secret, for its local space's node to go by: given it, and not kept in that store too.
const ownSecret = Symbol("the device's own secret");
let secretOf: (device: Node) => Uint8Array;

/**
 * A device's local space that will not open, and is not tried again while the device is open: what is kept there is
 * another key's, as one the device had before its store was made anew, or no local space at all, or cannot be read. It is
 * left as it is, nothing of it changed, removed or made again; the device's own space goes on without it; and the message
 * names what to remove to have a new one made.
 */
export class LocalRefused extends Error {
  override name = "LocalRefused";
  constructor(where: string, why: string) {
    super(`the device's local space in ${where} ${why}: it is left as it is and does not open, and the device's space goes on without it. To have a new one made, remove ${where}, and all it holds with it`);
  }
}

/**
 * A device's local space, opened where it is kept (`where` names it, as a refusal says), and made there if it never was:
 * a space of its own, of which the device, by its own key, is the only member and owner, scope 1 and all, never joined to a
 * relay, dialled or admitted to; and with no UDP, so that nothing of it is said to anyone, its beacons included. A full
 * replica, which keeps everything: there is nobody else to have any of it from. Its mark (LOCAL_MARK) says the device's id,
 * and is read before anything else there is opened: a store there that is not one, or is another key's, is LocalRefused.
 */
export async function openLocal(device: Node, options: Pick<NodeOptions, "volume" | "module" | "log"> & { where: string }): Promise<Node> {
  const { volume, where } = options;
  const id = utf8.encode(device.id);
  try {
    const names = (await volume.list()).filter((name) => !name.startsWith(".")); // but a directory's lock, as Node's has
    if (!names.includes(LOCAL_MARK)) {
      if (names.length > 0) throw new LocalRefused(where, "is not one, and may be a device's own, joined to a space");
      await mark(volume, id, where); // first, before anything else is: so nothing there is without it
    } else {
      const file = await volume.open(LOCAL_MARK, false);
      if (!file) throw new LocalRefused(where, "has a mark that could not be read");
      const said = new Uint8Array(file.size());
      try {
        file.read(said, 0);
      } finally {
        file.close();
      }
      // Marked, and nothing more made, as when it went as it was being made: made now, as it would have been.
      if (said.length === 0 && names.length === 1) await mark(volume, id, where);
      else if (said.length !== id.length || !said.every((b, i) => b === id[i])) {
        throw new LocalRefused(where, "was made by another key than this device's (as one it had before its store was made anew)");
      }
    }
  } catch (e) {
    volume.close?.();
    throw e;
  }
  const own: NodeOptions = { volume, module: options.module, log: options.log, full: true, keep: false };
  Object.assign(own, { [ownSecret]: secretOf(device) });
  const node = await Node.open(own);
  if (node.space === undefined) {
    try {
      node.create();
    } catch (e) {
      await node.close().catch(() => {}); // its files let go of, for whoever opens it next
      throw e;
    }
  }
  return node;
}

async function mark(volume: Volume, id: Uint8Array, where: string): Promise<void> {
  const file = await volume.open(LOCAL_MARK, true);
  if (!file) throw new LocalRefused(where, "could not be marked as one");
  try {
    file.write(id, 0);
    file.flush();
  } finally {
    file.close();
  }
}

/**
 * A pipe a client dialled, which goes where its Hello says, as zspd binds a client by its first message: to the device's
 * local space if the Hello has flag 32, else to its node. What is credited before the Hello waits for it; a first message
 * that does not begin with a whole Hello ends the pipe. `to` makes the pipe it goes on with, or none, which ends it.
 */
export function byHello(to: (local: boolean, receive: (data: Uint8Array) => void, closed: () => void) => FarWire | undefined, receive: (data: Uint8Array) => void, closed: (again?: boolean) => void): FarWire {
  let wire: FarWire | undefined;
  let gone = false;
  const credits: number[] = [];
  const end = (again?: boolean) => {
    if (gone) return;
    gone = true;
    closed(again);
  };
  return {
    send: (data) => {
      if (gone) return;
      if (wire) return wire.send(data);
      const flags = helloFlags(data);
      wire = flags === undefined ? undefined : to((flags & 32) !== 0, (d) => !gone && receive(d), end);
      if (!wire) return end();
      for (const c of credits.splice(0)) wire.credit(c);
      wire.send(data);
    },
    credit: (bytes) => {
      if (gone) return;
      if (wire) wire.credit(bytes);
      else credits.push(bytes);
    },
    close: () => {
      gone = true; // closed from this end: its client is not told so
      wire?.close(); // passed on though the node ended it first, as closing a pipe twice is closing it once
    },
  };
}

// The flags of the Hello a client's first message begins with: its frame's length, a varint, then the kind (1, Hello), the
// version and the flags. Undefined unless it begins with a whole one.
function helloFlags(data: Uint8Array): number | undefined {
  let n = 0;
  let at = 0;
  for (let shift = 0; ; shift += 7) {
    if (at >= data.length || shift > 28) return undefined;
    const b = data[at++];
    n += (b & 0x7f) * 2 ** shift;
    if (b < 0x80) break;
  }
  if (n < 3 || at + n > data.length || data[at] !== 1) return undefined;
  return data[at + 2];
}

/** Where a relay keeps a space: its base URL with the space after it, a query the relay's proxy wants staying at the end. */
export function spaceUrl(url: string, space: string): string {
  const q = url.indexOf("?");
  const [base, query] = q >= 0 ? [url.slice(0, q), url.slice(q)] : [url, ""];
  return base.replace(/\/+$/, "") + "/" + space + query;
}

export class Node {
  #id = "";
  #key = "";
  // Set in #begin, before Node.open gives the node to anyone: nothing outside that, and nothing the node is told or calls,
  // can reach it unset, so it is read plainly. (Only Node.open's own clean-up of a node that failed to open looks first.)
  #store!: Store;
  #options: NodeOptions;
  #keep: { age: number; bytes: number };
  #secret!: Uint8Array;
  #local = false; // its device's local space, given the device's secret: see openLocal
  #wasm?: Exports;
  #instance?: WebAssembly.Instance;
  #conns = new Map<number, Conn>();
  #space?: string;
  #scheduled = false; // a tick, once the current work is done
  #later = false; // a tick, once whatever else is waiting has had its turn
  #turn: () => void; // asks for that turn
  #channel?: MessageChannel;
  #credential: Uint8Array;
  #timer?: ReturnType<typeof setTimeout>;
  #draining?: ReturnType<typeof setTimeout>;
  #deliveries: [Conn & { kind: "client" }, Uint8Array][] = [];
  #ticking = false;
  #stopped = false;
  #closing?: Promise<void>;
  #failure?: Error;
  #waiting: (() => void)[] = [];
  #onFailure?: (error: Error) => void;
  #keepsFailed = 0; // keys and rosters that could not be kept, which may or may not be found kept at the next start
  #toldFailure = false;
  #inside = false; // in the node's core: see #instantiate
  #events: (() => void)[] = []; // what a socket or UDP said while the core was busy, to be heard once it is not: see #event

  /**
   * Told once if the node stops of itself: storage has failed, and nothing more can be made durable. Told at once if it has
   * already, as it may have before whoever opened it could say whom to tell: its first turn comes as it is opened.
   */
  get onFailure(): ((error: Error) => void) | undefined {
    return this.#onFailure;
  }
  set onFailure(f: ((error: Error) => void) | undefined) {
    this.#onFailure = f;
    if (f && this.#failure && !this.#toldFailure) (this.#toldFailure = true), f(this.#failure);
  }

  private constructor(options: NodeOptions) {
    this.#options = options;
    const keep = options.keep === false ? { days: 0, bytes: 0 } : (options.keep ?? {});
    this.#keep = { age: (keep.days ?? KEEP_DAYS) * DAY, bytes: keep.bytes ?? KEEP_BYTES };
    if (!(this.#keep.age >= 0 && this.#keep.bytes >= 0 && this.#keep.age <= KEEP_MOST_DAYS * DAY && this.#keep.bytes <= Number.MAX_SAFE_INTEGER)) {
      throw new RangeError(`what is kept is kept for so many days, of none to ${KEEP_MOST_DAYS}, and so many bytes, of none or more`);
    }
    const wasm = this.#instantiate();
    if (options.keepalive) wasm.keepalive(options.keepalive.idle, options.keepalive.wait, options.keepalive.handshake ?? HANDSHAKE_WAIT);
    this.#credential = Node.#credentialBytes(options.credential);
    // A turn after everything already waiting: never a timer, which a browser holds back in a tab nobody looks at, by as
    // much as a minute, and which is made to wait four milliseconds when set from another; nor a microtask, which
    // would run before what is waiting rather than after.
    const go = () => {
      if (!this.#later) return; // had already
      this.#later = false;
      this.#tick();
    };
    if (typeof setImmediate === "function") this.#turn = () => setImmediate(go);
    else {
      const channel = (this.#channel = new MessageChannel());
      channel.port1.onmessage = go;
      this.#turn = () => channel.port2.postMessage(null);
    }
  }

  static {
    secretOf = (device) => device.#secret.slice();
  }

  static #credentialBytes(credential: string | Uint8Array | undefined): Uint8Array {
    return typeof credential === "string" ? utf8.encode(credential) : (credential?.slice() ?? new Uint8Array());
  }

  /** Opens the device kept in a volume, making it if there is none; and its node, if it belongs to a space. */
  static async open(options: NodeOptions): Promise<Node> {
    let d: Node | undefined;
    try {
      d = new Node(options);
      return await d.#begin();
    } catch (e) {
      // What it was given to own, and what it opened, are let go of: a file left open would hold the store against the next
      // to open it, as a browser's are held. And what was being opened, which is closed as it comes, is waited for: until
      // then a file of the store may be held, and whoever is told this failed may well open it next.
      if (d) d.#channel?.port1.close();
      options.datagrams?.close();
      const store = d && (d.#store as Store | undefined);
      if (store) await store.letGo(); // and with it the volume
      else options.volume.close?.();
      throw e;
    }
  }

  async #begin(): Promise<Node> {
    const d = this as Node;
    const options = this.#options;
    const wasm = d.#wasm!;
    const store = (d.#store = await Store.open(options.volume, wasm.segment()));
    const own = (options as NodeOptions & { [ownSecret]?: Uint8Array })[ownSecret]; // a local space's: its device's
    let secret = own ?? store.kept("device").latest;
    // Made only where none was ever kept: one kept that is not a secret is the device's all the same, and nothing may
    // stand in for it (see Store.open, which does not open where one is there and cannot be read).
    if (own) (secret = own), (d.#local = true);
    else if (secret === undefined) {
      secret = crypto.getRandomValues(new Uint8Array(32));
      store.keep("device", secret);
    } else if (secret.length !== 32) {
      throw new Error(`the device's secret kept here is ${secret.length} bytes, not 32: it is left as it is, and the node does not start (see docs/web.md, on a store that will not open)`);
    }
    d.#secret = secret;
    const at = wasm.buffer(96);
    d.#bytes(at, 32).set(secret);
    wasm.identity(at, at + 32);
    const identity = d.#bytes(at + 32, 64).slice();
    d.#id = hex(identity.subarray(0, 32));
    d.#key = hex(identity);
    store.onSettled = () => d.#kick();
    const space = store.kept("space").latest;
    if (space && space.length >= 32) d.#start(space);
    return d;
  }

  /** This device's key, which peers know it by. */
  get id(): string {
    return this.#id;
  }

  /** What an admin needs to admit it: its key and its signer's. */
  get key(): string {
    return this.#key;
  }

  /** Bytes of memory the node has, all of which it may be using. */
  get memory(): number {
    return this.#wasm?.memory.buffer.byteLength ?? 0;
  }

  /**
   * Bytes of that memory the node is using now, but for the pages it keeps of what it read, which it lets go of as it
   * needs: what the most it ever used, which is all `memory` says, does not. Counted when asked, from the allocator's
   * books.
   */
  get heap(): number {
    return this.#wasm?.held_bytes() ?? 0;
  }

  /** How much it holds, about, in bytes: of cells, and what each costs to keep. What `keep.bytes` bounds. */
  get held(): number {
    return this.#wasm && this.#space !== undefined && !this.#stopped ? this.#wasm.held() : 0;
  }

  /** Where it keeps what it holds. */
  get store(): Store {
    return this.#store;
  }

  /** The space this device is of, as 64 hex digits, once it has joined one. */
  get space(): string | undefined {
    return this.#space;
  }

  // A node that has stopped of itself answers nothing: what it would say is not so. Nor one whose store has failed, though
  // it has not yet had the turn in which it would stop of itself: it stops now, as that turn would have it.
  #working(): void {
    if (!this.#failure && !this.#ticking && this.#store.failure !== undefined) this.#storeFailed();
    if (this.#failure) throw this.#failure;
    if (this.#stopped) throw new Error("the node is closed");
  }

  /**
   * Presents this to relays from now on, rather than what it was opened with: as when that has expired. The same as it
   * has changes nothing. Another is presented by whatever is dialled from now on, and by what is dialled already once its
   * handshake ends, nothing being cut short for it; a relay that refused the one before is dialled again with it soon, a
   * second after it was last dialled at the soonest. A session one has let in is asked whether it is still there, and its
   * relay dialled with this to stand by, carrying nothing: let go of should the session answer, or put in its place, in the
   * same step, should the relay let it in first. See web/wasm/node.odin's credential_set.
   */
  setCredential(credential: string | Uint8Array): void {
    this.#working();
    const bytes = (this.#credential = Node.#credentialBytes(credential));
    if (this.#space === undefined) return; // given it as it starts
    const wasm = this.#wasm!;
    this.#bytes(wasm.buffer(bytes.length), bytes.length).set(bytes);
    wasm.credential_set(bytes.length);
    this.#kick();
  }

  /** Whether the roster it holds lets it do anything at all. */
  get member(): boolean {
    this.#working();
    return this.#wasm !== undefined && this.#space !== undefined && this.#wasm.member() !== 0;
  }

  /** For tests: how many sessions with relays are ready, and how many stand by, carrying nothing. */
  relaySessions(): { ready: number; standing: number } {
    const n = this.#wasm!.relays_ready();
    return { ready: n & 0xffff, standing: n >>> 16 };
  }

  /**
   * Becomes a device of a space that has admitted it, or will: by a relay, which it then keeps going back to, whatever
   * the roster says of relays. `url` is the relay's, as `zspd relay` is given it, and the space is put after it.
   */
  join(space: string, relay: { key: string; url: string }): void {
    this.#working();
    this.#ungoverned();
    if (this.#space !== undefined) throw new Error("this device is of a space already");
    if (!/^[0-9a-f]{64}$/.test(space) || !/^[0-9a-f]{64}$/.test(relay.key)) throw new Error("a space and a relay's key are 64 hex digits");
    const url = utf8.encode(spaceUrl(relay.url, space));
    const kept = new Uint8Array(64 + url.length);
    kept.set(unhex(space));
    kept.set(unhex(relay.key), 32);
    kept.set(url, 64);
    this.#start(kept);
    this.#keepSpace(kept);
  }

  // Kept only once the node is of the space, and, made or adopted, holds its roster: should it not be, the device is of no
  // space after all, and may be made one again, rather than of one it can never be a member of. Should it not be kept, the
  // node stops, as for anything else it cannot keep.
  #keepSpace(space: Uint8Array): void {
    try {
      this.store.keep("space", space);
    } catch (e) {
      throw this.#unkept(`the space could not be kept: ${e instanceof Error ? e.message : e}`);
    }
  }

  // A space this device was becoming one of, and is not, for what makes it so could not be kept: the node stops at once, as
  // of no space. At the next start it may be of it all the same, for what was written of it may be read back, its flush
  // failed: so it is Uncertain.
  #unkept(why: string, written = true): Error {
    const error = written
      ? new Uncertain(`storage failed: the node has stopped rather than be of a space it may not have kept (${why})`)
      : new Error(`storage failed: the node has stopped rather than be of a space it did not keep (${why})`);
    this.#space = undefined;
    this.#fail(error);
    return error;
  }

  /** Becomes a device of a space by its roster alone, as `zspd peer` does; for there is no relay, or none yet. */
  adopt(roster: Uint8Array): boolean {
    this.#working();
    this.#ungoverned();
    if (this.#space === undefined) {
      // Taken for the space it names only if it is that space's: anything else would leave this device of no space at all.
      const wasm = this.#wasm!;
      this.#bytes(wasm.buffer(roster.length), roster.length).set(roster);
      if (roster.length < 38 || !wasm.genuine(roster.length)) return false;
      this.#start(roster.slice(6, 38));
      const failed = this.#keepsFailed;
      if (!this.#adopt(roster, false)) {
        const error = this.#unkept("its first roster could not be kept", this.#keepsFailed !== failed);
        if (error instanceof Uncertain) throw error;
        return false; // as before: refused, nothing of it written
      }
      this.#keepSpace(roster.slice(6, 38));
      return true;
    }
    return this.#adopt(roster);
  }

  // Whether the roster is taken and kept: a roster said not to be taken is not found taken at the next start. One that
  // could not be kept as it was taken may be found taken all the same: Uncertain, thrown unless the caller says so itself.
  #adopt(roster: Uint8Array, throws = true): boolean {
    const wasm = this.#wasm!;
    const failed = this.#keepsFailed;
    this.#bytes(wasm.buffer(roster.length), roster.length).set(roster);
    const ok = wasm.adopt(roster.length) !== 0;
    this.#kick();
    if (this.#keepsFailed !== failed) {
      if (!throws) return false;
      throw new Uncertain("storage failed as the roster was taken: it may or may not have been");
    }
    return ok;
  }

  /** Makes a space this device owns, as `zspd create` does, and becomes its first device. Returns its name. */
  create(): string {
    this.#working();
    if (this.#space !== undefined) throw new Error("this device is of a space already");
    const wasm = this.#wasm!;
    this.#bytes(wasm.buffer(32), 32).set(this.#secret);
    const n = wasm.create();
    if (n < 32) throw new Error("could not make a space");
    const made = this.#bytes(wasm.data(), n).slice();
    this.#start(made.subarray(0, 32));
    const failed = this.#keepsFailed;
    if (!this.#adopt(made.subarray(32), false)) throw this.#unkept("could not take the space's first roster", this.#keepsFailed !== failed);
    this.#keepSpace(made.subarray(0, 32));
    return this.#space!;
  }

  /** Adds a scope, signed or not: what one key opens. Returns its number. */
  scope(signed = false): number {
    return this.#govern(GOVERN.scope, Uint8Array.of(signed ? 1 : 0));
  }

  /** Lets a device, by the key it says, read a scope, and unless said otherwise write and call there. */
  admit(key: string, scope: number, rights: Rights = { write: true, call: true }): void {
    Node.#scope(scope, 1);
    const b = new Uint8Array(69);
    b.set(Node.#parseKey(key, 64));
    new DataView(b.buffer).setUint32(64, scope, true);
    b[68] = 1 | (rights.write ? 2 : 0) | (rights.call ? 4 : 0) | (rights.vouch ? 8 : 0);
    this.#govern(GOVERN.admit, b);
  }

  /** Ends a device's grants, by its key or id, in a scope or every scope; the scope's key changes, so that it can read nothing written after. */
  revoke(key: string, scope = 0): void {
    Node.#scope(scope, 0);
    const b = new Uint8Array(36);
    b.set(Node.#device(key));
    new DataView(b.buffer).setUint32(32, scope, true);
    this.#govern(GOVERN.revoke, b);
  }

  /** Says whose a device is, by its key or id: an account, a name, as you know them. */
  subject(key: string, subject: string): void {
    const name = utf8.encode(subject);
    const b = new Uint8Array(32 + name.length);
    b.set(Node.#device(key));
    b.set(name, 32);
    this.#govern(GOVERN.subject, b);
  }

  /** Lets a device govern the space but for making admins and owners, or no longer. */
  admin(key: string, on = true): void {
    const b = new Uint8Array(65);
    b.set(Node.#parseKey(key, 64));
    b[64] = on ? 1 : 0;
    this.#govern(GOVERN.admin, b);
  }

  /** Makes a device an owner too, for good. */
  owner(key: string): void {
    this.#govern(GOVERN.owner, Node.#parseKey(key, 64));
  }

  /** Names a relay for the space's devices to meet at, by its key and URL, the space being put after it. */
  relay(key: string, url: string): void {
    const at = utf8.encode(spaceUrl(url, this.#space ?? ""));
    const b = new Uint8Array(32 + at.length);
    b.set(Node.#parseKey(key, 32));
    b.set(at, 32);
    this.#govern(GOVERN.relay, b);
  }

  /** Who is in the space, by the roster this device holds. */
  members(): Member[] {
    this.#working();
    const wasm = this.#wasm!;
    const n = wasm.members();
    const b = this.#bytes(wasm.data(), n).slice();
    const v = new DataView(b.buffer);
    const out: Member[] = [];
    const decoder = new TextDecoder();
    for (let at = 0; at < n; ) {
      const key = hex(b.subarray(at, at + 64));
      const flags = b[at + 64];
      const sl = v.getUint32(at + 65, true);
      const subject = decoder.decode(b.subarray(at + 69, at + 69 + sl));
      at += 69 + sl;
      const grants = new Map<number, Required<Rights> & { read: boolean }>();
      for (let k = v.getUint32(at, true), p = at + 4; k > 0; k--, p += 5) {
        const r = b[p + 4];
        grants.set(v.getUint32(p, true), {
          read: (r & 1) !== 0,
          write: (r & 2) !== 0,
          call: (r & 4) !== 0,
          vouch: (r & 8) !== 0,
        });
      }
      at += 4 + grants.size * 5;
      out.push(Object.freeze({ key, id: key.slice(0, 64), owner: (flags & 1) !== 0, admin: (flags & 2) !== 0, active: (flags & 4) !== 0, subject, grants }));
    }
    return out;
  }

  // A device by its key, or by its id: the key's first half.
  static #device(key: string): Uint8Array {
    return Node.#parseKey(key.length === 128 ? key.slice(0, 64) : key, 32);
  }

  static #parseKey(key: string, bytes: number): Uint8Array {
    if (!new RegExp(`^[0-9a-f]{${bytes * 2}}$`).test(key)) {
      throw new Error(bytes === 64 ? "a device's key is 128 hex digits, as `key` gives it" : "a key is 64 hex digits");
    }
    return unhex(key);
  }

  // A scope's number as the 32 bits it is on the wire, or a refusal: never 2^32 taken for 0, which is every scope, nor 1.5
  // for 1, as setUint32 would take them.
  static #scope(scope: number, least: number): void {
    if (!Number.isInteger(scope) || scope < least || scope > 0xffffffff) throw new RangeError(`no such scope: ${scope}`);
  }

  // A device's local space has this device alone, and no relay, for good: it is joined, adopted, governed and told of a
  // relay by nobody, and so never names one to dial (as web/wasm's dial_relay, which dials none for it, has it too).
  #ungoverned(): void {
    if (this.#local) throw new Error("the device's local space is never joined, adopted, governed or given a relay: it has this device alone, and never leaves it");
  }

  #govern(op: number, payload: Uint8Array): number {
    this.#working();
    this.#ungoverned();
    const wasm = this.#wasm!;
    // Storage failing as the change is made, as its keys or roster are kept, may leave what was written of it to be read back
    // at the next start, its flush failed: Uncertain. Storage that had failed before, kept nothing of this, refuses it before
    // it is begun, plainly; what failed before in the store's own time, as a segment was opened, is no refusal of this, which
    // was made, and kept or not, as the roster's flush says.
    const keeps = this.#keepsFailed;
    this.#bytes(wasm.buffer(payload.length), payload.length).set(payload);
    const r = wasm.govern(op, payload.length);
    this.#kick();
    if (r === -7 && this.#keepsFailed !== keeps) throw new Uncertain(`${REFUSED[r]}, as this was done: it may or may not have been`);
    if (r < 0) throw new Error(REFUSED[r] ?? "the roster could not be changed");
    return r;
  }

  /**
   * Opens a pipe to the node for a client. Undefined until the device is of a space, and once the node has stopped, as when
   * its store has failed: a client then has no node to dial, rather than one that is thrown at as it dials.
   */
  readonly connect: Connect = (receive, closed) => this.#open(receive, closed, false);

  /**
   * Opens a pipe for a client elsewhere, as in another thread: what is sent it counts against its room until it says, by
   * `credit`, that it has dealt with it.
   */
  attach(receive: (data: Uint8Array) => void, closed: () => void): FarWire | undefined {
    return this.#open(receive, closed, true);
  }

  #open(receive: (data: Uint8Array) => void, closed: () => void, far: boolean): FarWire | undefined {
    const wasm = this.#wasm;
    if (!wasm || this.#space === undefined || this.#stopped || this.#store.failure !== undefined) return undefined; // as a node closed gives none
    const id = wasm.client();
    const c: Conn & { kind: "client" } = { kind: "client", receive, closed, inflight: 0, open: true, far };
    this.#conns.set(id, c);
    this.#kick();
    return {
      send: (data) => {
        // Nor is anything heard once the store has failed: the node stops at its next turn, as onSettled has asked for.
        if (!c.open || this.#stopped || this.#store.failure !== undefined) return;
        // A piece at a time, so that the node never holds more than a piece of what was said at once.
        for (let at = 0; at < data.length && c.open; at += PIECE) {
          const piece = data.subarray(at, at + PIECE);
          this.#put(piece);
          wasm.input(id, piece.length);
        }
        this.#kick();
      },
      close: () => {
        if (!c.open) return;
        c.open = false;
        this.#conns.delete(id);
        if (!this.#stopped && this.#store.failure === undefined) wasm.closed(id), this.#kick();
      },
      credit: (bytes) => {
        const before = c.inflight;
        c.inflight = Math.max(0, c.inflight - bytes);
        if (c.open && before >= HIGH / 2 && c.inflight < HIGH / 2) this.#soon();
      },
    };
  }

  /** Resolves once the node is idle: everything said, everything durable, nothing waiting for a file; or it has stopped. */
  async settled(): Promise<void> {
    while (!this.#stopped && (this.#scheduled || this.#later || this.#ticking || !this.store.settled || this.#deliveries.length > 0 || this.#events.length > 0)) {
      await new Promise<void>((done) => this.#waiting.push(done));
    }
  }

  /** Stops at once, as a machine does that loses its power: nothing more is written, synced or said. For tests. */
  abandon(): void {
    this.#stopped = true;
    this.#closing = Promise.resolve(); // nothing more is done, closing included
    clearTimeout(this.#timer);
    clearTimeout(this.#draining);
    for (const [, c] of this.#conns) if (c.kind === "socket") (c.ws.onclose = c.ws.onerror = c.ws.onmessage = null), c.ws.close();
    this.#conns.clear();
    this.#channel?.port1.close();
    this.#store.abandon();
    for (const done of this.#waiting.splice(0)) done();
  }

  /**
   * Stops the node, makes what it was given durable, and closes the store. Resolves once every file is closed and none is
   * being opened, as it does whenever the node has stopped, however it did: only then may another open the store.
   */
  close(): Promise<void> {
    return (this.#closing ??= this.#close());
  }

  /**
   * Stops the node and closes the store at once, making durable what it was given, as a worker about to be stopped must,
   * for it cannot wait: what is being opened is closed as it comes. Resolves as `close` does.
   */
  closeNow(): Promise<void> {
    let thrown: { error: unknown } | undefined;
    try {
      if (!this.#closing) this.#stop(true);
    } catch (error) {
      thrown = { error };
    }
    const shut = this.#store.closeNow(); // whatever stopping it threw: else every file would be left open, and held
    this.#closing ??= shut;
    if (thrown) throw thrown.error;
    return shut;
  }

  async #close(): Promise<void> {
    try {
      this.#stop(true);
    } finally {
      await this.store.close();
    }
  }

  // Everything is stopped, whatever any of it throws, which is thrown once all is: a client told its pipe is closed, the
  // node, UDP. The node makes durable what it holds as it stops, unless storage has failed, when nothing more is to be.
  #stop(durable: boolean): void {
    this.#stopped = true;
    clearTimeout(this.#timer);
    clearTimeout(this.#draining);
    let thrown: { error: unknown } | undefined;
    const step = (f: () => void) => {
      try {
        f();
      } catch (error) {
        thrown ??= { error };
      }
    };
    for (const [, c] of this.#conns) {
      // Nothing a socket says reaches the node after, nor that it closed: its handlers are let go of first.
      if (c.kind === "socket") (c.ws.onclose = c.ws.onerror = c.ws.onmessage = c.ws.onopen = null), step(() => c.ws.close());
      else if (c.open) (c.open = false), step(c.closed);
    }
    this.#conns.clear();
    if (durable) step(() => this.#wasm?.stop());
    step(() => this.#options.datagrams?.close());
    step(() => this.#channel?.port1.close());
    for (const done of this.#waiting.splice(0)) done(); // idle for good
    if (thrown) throw thrown.error;
  }

  // ---------------------------------------------------------------- the module

  // A pointer the core gave, which is unsigned: one past 2 GiB comes as below zero. None, for bytes to put there, is the
  // core refusing to take them (its buffer).
  #bytes(ptr: number, len: number): Uint8Array<ArrayBuffer> {
    if (ptr === 0 && len > 0) throw new RangeError(`the node cannot take ${len} bytes at once`);
    return new Uint8Array(this.#wasm!.memory.buffer, ptr >>> 0, len);
  }

  #put(data: Uint8Array): void {
    this.#bytes(this.#wasm!.buffer(data.length), data.length).set(data);
  }

  #instantiate(): Exports {
    const view = (ptr: number, len: number) => this.#bytes(ptr, len);
    // Whatever whoever is told throws, the node goes on regardless: never thrown through it.
    const log = (level: Level, text: string) => {
      try {
        if (this.#options.log) this.#options.log(level, text);
        else if (level !== "debug") console[level === "warning" ? "warn" : level === "info" ? "log" : "error"]("zsp:", text);
      } catch {
        // told nothing, then
      }
    };
    const guard = <T>(f: () => T, otherwise: T | (() => T)): T => {
      try {
        return f();
      } catch (e) {
        log("error", String(e));
        return typeof otherwise === "function" ? (otherwise as () => T)() : otherwise;
      }
    };
    const decoder = new TextDecoder();
    // What could not be sent on a socket, or pinged, or dialled: let go of, as though it had closed, and heard of so once
    // the core is done with what it was doing, which it does as it does of any connection lost. Never thrown through the
    // core, which would be left in the midst of something.
    const broken = (id: number, e: unknown) => {
      log("warning", `a relay's socket failed: ${e instanceof Error ? e.message : e}`);
      const c = this.#conns.get(id);
      if (c?.kind === "socket") {
        c.ws.onclose = c.ws.onerror = c.ws.onmessage = c.ws.onopen = null;
        try {
          c.ws.close();
        } catch {
          // gone already
        }
      }
      this.#conns.delete(id);
      this.#event(() => (this.#wasm!.closed(id), this.#kick()));
    };
    const host = {
      log_write: (off: number, ptr: number, len: number) => guard(() => this.#store.logWrite(off, view(ptr, len)), false),
      // 1 read whole, 0 not all there, -1 failed: a failure is never taken for nothing there (zsp.Log_Read), and the store
      // does not open, nor cut the log, on one; the store's failure, set as it threw, stops the node.
      log_read: (off: number, ptr: number, len: number) => guard(() => (this.#store.logRead(off, view(ptr, len)) ? 1 : 0), -1),
      log_end: () => guard(() => this.#store.logEnd(), -1), // -1 if it could not be told, as log_read's failure is
      log_drop: (segment: number) => guard(() => this.#store.logDrop(segment), undefined),
      log_truncate: (off: number) => guard(() => this.#store.logTruncate(off), undefined),
      log_sync: () => this.#store.logSync(),
      page_read: (no: number, ptr: number) => guard(() => this.#store.pageRead(no, view(ptr, 4096)), false),
      page_write: (no: number, ptr: number, len: number) => guard(() => this.#store.pageWrite(no, view(ptr, len)), false),
      page_sync: () => this.#store.pageSync(),
      find_read: (no: number, ptr: number) => guard(() => this.#store.findRead(no, view(ptr, 4096)), false),
      find_write: (no: number, ptr: number, len: number) => guard(() => this.#store.findWrite(no, view(ptr, len)), false),
      find_sync: () => this.#store.findSync(),
      // Counted should it fail, for what was written of it may be read back at the next start, its flush failed.
      keep: (what: number, ptr: number, len: number) => guard(() => (this.#store.keep(what === 0 ? "keys" : "roster", view(ptr, len).slice()), true), () => (this.#keepsFailed++, false)),
      now: () => Date.now(),
      dial: (id: number, ptr: number, len: number) => {
        try {
          this.#dial(id, decoder.decode(view(ptr, len)));
        } catch (e) {
          broken(id, e);
        }
      },
      send: (id: number, ptr: number, len: number) => {
        try {
          this.#send(id, view(ptr, len));
        } catch (e) {
          broken(id, e);
        }
      },
      room: (id: number) => guard(() => this.#room(id), 0),
      backlog: (id: number) => guard(() => this.#backlog(id), 0),
      ping: (id: number) => {
        const c = this.#conns.get(id);
        try {
          if (c?.kind === "socket" && c.ws.readyState === 1) c.ws.send("ping");
        } catch (e) {
          broken(id, e);
        }
      },
      hangup: (id: number) => {
        const c = this.#conns.get(id);
        this.#conns.delete(id);
        if (c?.kind === "socket") {
          // Nothing it says reaches the core after, nor that it closed, which the core has let go of already.
          c.ws.onclose = c.ws.onerror = c.ws.onmessage = c.ws.onopen = null;
          guard(() => c.ws.close(), undefined);
        } else if (c?.kind === "client" && c.open) (c.open = false), this.#deliveries.push([c, new Uint8Array(0)]);
      },
      udp_send: (ip: number, port: number, ptr: number, len: number, from: number) =>
        guard(() => this.#options.datagrams?.send(view(ip, 16).slice(), port, view(ptr, len).slice(), from ? view(from, 16).slice() : undefined), undefined),
      // n addresses of 16 bytes: whether the host binds them (Datagrams.bind6), else nothing is sent by IPv6 but to ::1.
      udp_bind6: (ptr: number, n: number) =>
        guard(() => {
          const d = this.#options.datagrams;
          if (!d?.bind6) return 0;
          d.bind6(Array.from({ length: n }, (_, k) => view(ptr + 16 * k, 16).slice()));
          return 1;
        }, 0),
      udp_announce: (ip: number, port: number, ptr: number, len: number) =>
        guard(() => {
          const d = this.#options.datagrams;
          (d?.announce ?? d?.send)?.call(d, view(ip, 16).slice(), port, view(ptr, len).slice());
        }, undefined),
      // 24 bytes each: the address, its broadcast address or 0 (4), what the system says of it (1, as
      // web/wasm/links.odin's interfaces reads it), and 0 (3). As many as there is room for; how many there are.
      // Of what Datagrams says, only what is an address: 16 bytes, and a broadcast address of 4, or none.
      udp_interfaces: (into: number, most: number) =>
        guard(() => {
          const all = (this.#options.datagrams?.interfaces() ?? []).filter((i) => i?.ip instanceof Uint8Array && i.ip.length === 16);
          const list = all.slice(0, Math.max(0, most));
          const b = view(into, 24 * list.length);
          list.forEach((i, k) => {
            b.set(i.ip, 24 * k);
            b.fill(0, 24 * k + 16, 24 * k + 24);
            if (i.broadcast instanceof Uint8Array && i.broadcast.length === 4) b.set(i.broadcast, 24 * k + 16);
            const v = i.v6;
            if (v) b[24 * k + 20] = 1 | (+v.temporary << 1) | (+v.deprecated << 2) | (+v.tentative << 3) | (+v.duplicate << 4);
          });
          return all.length;
        }, 0),
      say: (level: number, ptr: number, len: number) => log(LEVELS[Math.min(4, Math.floor(level / 10))], decoder.decode(view(ptr, len))),
    };
    const odin_env = {
      rand_bytes: (ptr: number, len: number) => crypto.getRandomValues(view(ptr, len)),
      write: (_fd: number, ptr: number, len: number) => log("info", decoder.decode(view(ptr, len))),
      tick_now: () => performance.now(),
      time_now: () => BigInt(Date.now()) * 1000000n,
      ln: Math.log,
    };
    this.#instance = new WebAssembly.Instance(this.#options.module, { host, odin_env } as unknown as WebAssembly.Imports);
    // The core is called by one thing at a time, from first to last: never again from within what it calls, which it would
    // meet in the midst of something, as a buffer it reads being moved or a connection it holds being let go of. What a
    // socket or UDP says as the core calls them, as some say they closed as they are written to, waits until it is done
    // (#event); anything else that calls it then is refused.
    const wasm: Record<string, unknown> = {};
    for (const [name, f] of Object.entries(this.#instance.exports)) {
      if (typeof f !== "function") {
        wasm[name] = f;
        continue;
      }
      wasm[name] = (...args: unknown[]) => {
        if (this.#inside) throw new Error(`the node was called from within itself (${name})`);
        this.#inside = true;
        try {
          return (f as (...a: unknown[]) => unknown)(...args);
        } finally {
          this.#inside = false;
        }
      };
    }
    this.#wasm = wasm as unknown as Exports;
    return this.#wasm;
  }

  // What a socket or UDP said, heard now; or, should it be said while the core is busy, as it calls them, once it is
  // not, in the order said. Whatever the core throws of it, as it would of what it was given garbled, stops it: never
  // thrown on to whoever said it, the node going on in the midst of whatever it was doing.
  #event(f: () => void): void {
    if (this.#stopped) return;
    if (this.#inside || this.#events.length > 0) {
      if (this.#events.push(f) === 1) queueMicrotask(() => this.#heard());
      return;
    }
    this.#hear(f);
  }

  #heard(): void {
    while (this.#events.length > 0) {
      if (this.#stopped) return void (this.#events.length = 0);
      this.#hear(this.#events.shift()!);
    }
    if (!this.#scheduled && !this.#later && !this.#ticking) for (const done of this.#waiting.splice(0)) done(); // see settled
  }

  #hear(f: () => void): void {
    try {
      f();
    } catch (e) {
      this.#fail(new Error(`the node stopped, as what it was given threw: ${e instanceof Error ? e.message : e}`));
    }
  }

  #start(space: Uint8Array): void {
    const wasm = this.#wasm!;
    const credential = this.#credential;
    const keys = this.store.kept("keys").latest ?? new Uint8Array();
    const { latest: roster = new Uint8Array(), before = new Uint8Array() } = this.store.kept("roster");
    const parts = [credential, keys, roster, before];
    const size = 64 + parts.reduce((n, p) => n + 4 + p.length, 0);
    const at = wasm.buffer(size);
    const b = this.#bytes(at, size);
    b.set(this.#secret);
    b.set(space.subarray(0, 32), 32);
    let p = 64;
    for (const part of parts) {
      new DataView(b.buffer, b.byteOffset + p, 4).setUint32(0, part.length, true);
      b.set(part, p + 4);
      p += 4 + part.length;
    }
    if (!wasm.start(this.#options.full === false ? 0 : 1, this.#keep.age, this.#keep.bytes, this.#local ? 1 : 0)) throw new Error("could not open the store");
    this.#space = hex(space.subarray(0, 32));
    const udp = this.#options.datagrams;
    if (udp) {
      udp.listen((ip, port, data, local) =>
        this.#event(() => {
          if (this.#stopped || ip?.length !== 16 || !(data?.length <= 65535)) return; // as no packet is
          const b = this.#bytes(wasm.buffer(34 + data.length), 34 + data.length);
          b.set(ip);
          b[16] = port >> 8;
          b[17] = port & 255;
          b.fill(0, 18, 34);
          if (local?.length === 16) b.set(local, 18);
          b.set(data, 34);
          wasm.packet(34 + data.length);
          this.#kick();
        }),
      );
      const stun = udp.stun;
      const at = wasm.buffer(stun ? 18 : 0);
      if (stun) {
        const b = this.#bytes(at, 18);
        b.set(stun.ip);
        b[16] = stun.port >> 8;
        b[17] = stun.port & 255;
      }
      wasm.links_open(udp.port, stun ? 18 : 0);
    }
    if (space.length > 64) {
      const relay = space.subarray(32);
      this.#bytes(wasm.buffer(relay.length), relay.length).set(relay);
      wasm.relay(relay.length);
    }
    this.#kick();
  }

  // ---------------------------------------------------------------- connections

  #dial(id: number, url: string): void {
    const Socket = this.#options.WebSocket ?? globalThis.WebSocket;
    let ws: WebSocket;
    try {
      ws = new Socket(url);
    } catch (e) {
      // Refused at once, as a ws:// relay from an https:// page is: lost, and tried again in a while, as any.
      this.#options.log?.("warning", `cannot reach a relay at ${url}: ${e instanceof Error ? e.message : e}`);
      queueMicrotask(() =>
        this.#event(() => {
          this.#wasm!.closed(id);
          this.#kick();
        }),
      );
      return;
    }
    ws.binaryType = "arraybuffer";
    const c = { kind: "socket" as const, ws, heard: 0 };
    this.#conns.set(id, c);
    ws.onopen = () =>
      this.#event(() => {
        if (this.#conns.get(id) !== c) return;
        this.#wasm!.opened(id);
        this.#kick();
      });
    ws.onmessage = (e: MessageEvent) =>
      this.#event(() => {
        if (this.#conns.get(id) !== c) return;
        if (typeof e.data === "string") {
          // Nothing is said in text but "pong", to a ping: whatever says anything else is not a relay to go on with.
          if (e.data === "pong") this.#wasm!.heard(id);
          else this.#lost(id, true);
          return;
        }
        const d: unknown = e.data;
        const data = d instanceof ArrayBuffer ? new Uint8Array(d) : ArrayBuffer.isView(d) ? new Uint8Array(d.buffer, d.byteOffset, d.byteLength) : undefined;
        // Nor is anything said that no relay says, nor more than one says at once, which the node would have to hold.
        if (!data || data.length > (c.heard++ === 0 ? HANDSHAKE_2 : NOISE_MOST)) return this.#lost(id, true);
        this.#put(data);
        this.#wasm!.input(id, data.length);
        this.#kick();
      });
    ws.onclose = ws.onerror = () => this.#event(() => this.#lost(id));
  }

  // A connection gone, or let go of, `close` saying so, as what it said is no relay's.
  #lost(id: number, close = false): void {
    const c = this.#conns.get(id);
    if (!c || this.#stopped) return;
    this.#conns.delete(id);
    if (c.kind === "socket") {
      c.ws.onclose = c.ws.onerror = c.ws.onmessage = c.ws.onopen = null;
      if (close) {
        try {
          c.ws.close();
        } catch {
          // gone already
        }
      }
    }
    this.#wasm!.closed(id);
    this.#kick();
  }

  #send(id: number, bytes: Uint8Array): void {
    const c = this.#conns.get(id);
    if (!c) return;
    if (c.kind === "socket") {
      if (c.ws.readyState === 1) c.ws.send(bytes.slice());
      return;
    }
    if (!c.open) return;
    c.inflight += bytes.length;
    this.#deliveries.push([c, bytes.slice()]);
  }

  #room(id: number): number {
    const c = this.#conns.get(id);
    if (!c) return 0;
    if (c.kind === "client") return c.open ? HIGH - c.inflight : 0;
    if (c.ws.readyState !== 1) return 0;
    const room = HIGH - c.ws.bufferedAmount;
    if (room <= 0) this.#drain();
    return room;
  }

  // What was handed to a pipe and is not yet on its way; and while there is any, the node is woken as it drains, for it is
  // asked only when something waits on it.
  #backlog(id: number): number {
    const c = this.#conns.get(id);
    if (!c) return 0;
    if (c.kind === "client") return c.inflight;
    if (c.ws.readyState !== 1) return 0;
    if (c.ws.bufferedAmount > 0) this.#drain();
    return c.ws.bufferedAmount;
  }

  // A WebSocket says nothing when its backlog clears, so while there is one it is looked at now and then.
  #drain(): void {
    if (this.#draining !== undefined) return;
    this.#draining = setTimeout(() => {
      this.#draining = undefined;
      this.#kick();
    }, DRAIN_POLL);
  }

  // ---------------------------------------------------------------- running

  // Something happened: the node hears of it once the current work is done, however many things happened.
  #kick(): void {
    if (this.#scheduled || this.#stopped) return;
    this.#scheduled = true;
    queueMicrotask(() => this.#tick());
  }

  #tick(): void {
    this.#scheduled = false;
    this.#later = false; // what it was to do is done now
    if (this.#stopped || !this.#wasm || this.#space === undefined) return;
    this.#ticking = true;
    clearTimeout(this.#timer);
    let wait: number;
    try {
      // Nothing more is done once storage has failed, whatever the node has heard of it: the store says so of itself, of
      // what failed as the node asked for it, as a segment is dropped, and of what failed in the background.
      wait = this.#store.failure === undefined ? this.#wasm.tick() : -2;
    } catch (e) {
      // Thrown through the node, which was in the midst of something, and so is in no state to go on in.
      this.#ticking = false;
      this.#fail(new Error(`the node stopped, as what it was given threw: ${e instanceof Error ? e.message : e}`));
      return;
    }
    this.#ticking = false;
    if (wait === -2 || this.#store.failure !== undefined) {
      this.#storeFailed();
      return;
    }
    // More to do at once, but others first: the same turn as a pipe waiting for room, never a timer of no time, which a
    // browser holds back in a hidden tab, to the minute once set from one another often enough.
    if (wait === 0) this.#soon();
    else if (wait > 0) this.#timer = setTimeout(() => this.#kick(), Math.min(wait, LONGEST));
    // Said only now, so that no client is told anything while the node is in the middle of something. Each is told what is
    // for it whatever another does with what is for it: what one throws is thrown once all are told, and counted as dealt with.
    let thrown: { error: unknown } | undefined;
    for (const [c, data] of this.#deliveries.splice(0)) {
      try {
        if (data.length === 0) c.closed();
        else c.receive(data);
      } catch (error) {
        thrown ??= { error };
      }
      if (data.length === 0 || c.far) continue; // a far one says when it has dealt with it
      c.inflight -= data.length;
      if (c.open && c.inflight + data.length > HIGH / 2) this.#soon(); // it was waiting for room: let others have a turn first
    }
    if (!this.#scheduled && !this.#later && this.#events.length === 0) for (const done of this.#waiting.splice(0)) done();
    if (thrown) throw thrown.error;
  }

  // Again, but after whatever else is waiting to happen, rather than before. Anything that happens meanwhile is heard of
  // at once, as ever: waiting for a turn holds nothing back.
  #soon(): void {
    if (this.#later || this.#scheduled || this.#stopped) return;
    this.#later = true;
    this.#turn();
  }

  // Said as what it was, should the store have found a file of its held by another as it opened one in its own time.
  #storeFailed(): void {
    const cause = this.#store.failure;
    this.#fail(cause instanceof StoreLocked ? cause : new Error("storage failed: the node has stopped rather than lose what it said was durable", { cause }));
  }

  // Said once the files it has open are let go of, and at once, for nothing more is made durable: so whoever is told need
  // not wait for what is being opened, which `close` waits for, as whoever would open the store next must.
  #fail(error: Error): void {
    if (this.#failure) return;
    this.#failure = error;
    if (!this.#closing) {
      try {
        this.#stop(false);
      } catch {
        // it has failed: that is what is told, whatever stopping it threw
      } finally {
        this.#closing = this.store.letGo();
      }
    }
    if (this.#onFailure) (this.#toldFailure = true), this.#onFailure(error);
  }
}
