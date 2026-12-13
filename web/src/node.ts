import { Store } from "./store.ts";
import { StoreLocked, Uncertain, type Volume } from "./volume.ts";

export interface Wire {
  send(data: Uint8Array): void;
  close(): void;
}

export interface FarWire extends Wire {
  credit(bytes: number): void;
}

export type Connect = (receive: (data: Uint8Array) => void, closed: (again?: boolean) => void) => Wire | undefined;

export type Level = "debug" | "info" | "warning" | "error";

export interface Datagrams {
  readonly port: number;
  readonly stun?: { ip: Uint8Array; port: number };
  listen(receive: (ip: Uint8Array, port: number, data: Uint8Array, local?: Uint8Array) => void): void;
  send(ip: Uint8Array, port: number, data: Uint8Array, from?: Uint8Array): void;
  bind6?(sources: Uint8Array[]): void;
  announce?(ip: Uint8Array, port: number, data: Uint8Array): void;
  interfaces(): { ip: Uint8Array; broadcast?: Uint8Array; v6?: V6State }[];
  close(): void;
}

export interface V6State {
  temporary: boolean;
  deprecated: boolean;
  tentative: boolean;
  duplicate: boolean;
}

export interface NodeOptions {
  volume: Volume;
  module: WebAssembly.Module;
  full?: boolean;
  keep?: { days?: number; bytes?: number } | false;
  credential?: string | Uint8Array;
  WebSocket?: typeof WebSocket;
  keepalive?: { idle: number; wait: number; handshake?: number };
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

export interface Rights {
  write?: boolean;
  call?: boolean;
  vouch?: boolean;
}

export interface Member {
  readonly key: string;
  readonly id: string;
  readonly owner: boolean;
  readonly admin: boolean;
  readonly active: boolean;
  readonly subject: string;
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
  [-8]: "a writer in a signed scope can be ended only by a full replica, which keeps every cell of theirs it has had: this node is partial",
  [-9]: "ending that writer again lets go of every cell an earlier ending held, and this node lacks some of them: try again once it has caught up",
};

const HIGH = 256 << 10;
const KEEP_DAYS = 30;
const KEEP_BYTES = 256 * 2 ** 20;
const KEEP_MOST_DAYS = 36500;
const DAY = 24 * 3600 * 1000;
const LONGEST = 2 ** 31 - 1;
const PIECE = 64 << 10;
const DRAIN_POLL = 4;
const HANDSHAKE_WAIT = 15000;
const HANDSHAKE_2 = 48;
const NOISE_MOST = 65535;
const LEVELS: Level[] = ["debug", "info", "warning", "error", "error"];

const hex = (bytes: Uint8Array): string => Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
const unhex = (s: string): Uint8Array => Uint8Array.from(s.match(/../g) ?? [], (b) => parseInt(b, 16));
const utf8 = new TextEncoder();

type Conn =
  | { kind: "client"; receive: (data: Uint8Array) => void; closed: () => void; inflight: number; open: boolean; far: boolean }
  | { kind: "socket"; ws: WebSocket; heard: number };

export function pipeLater(node: Promise<Node | undefined>, far: boolean, receive: (data: Uint8Array) => void, closed: () => void): FarWire {
  let wire: FarWire | undefined;
  let gone = false;
  const early: (Uint8Array | number)[] = [];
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
      else early.push(data.slice());
    },
    credit: (bytes) => {
      if (gone) return;
      if (wire) wire.credit(bytes);
      else early.push(bytes);
    },
    close: () => {
      if (gone) return;
      gone = true;
      early.length = 0;
      wire?.close();
    },
  };
}

export const LOCAL = "local";

export const LOCAL_STORES = "zsp-local";

export const LOCAL_MARK = "local-space";

export const DEVICE_KEYS = ["device.key", "device.0", "device.1"];

export const NOT_A_DEVICE =
  "is a device's local space, or in a device's directory, as every local space is: it is never opened as a device of its own, which could then be joined to a space and sent to its relays";

export async function notLocal(volume: Volume): Promise<void> {
  if ((await volume.list()).includes(LOCAL_MARK)) throw new Error(`this store ${NOT_A_DEVICE}`);
}

const localNodes = new WeakMap<object, () => Promise<Node>>();
export const keepLocalNode = (device: object, node: () => Promise<Node>): void => void localNodes.set(device, node);
export const localNodeOf = (device: object): Promise<Node> => localNodes.get(device)!();

const ownSecret = Symbol("the device's own secret");
let secretOf: (device: Node) => Uint8Array;

export class LocalRefused extends Error {
  override name = "LocalRefused";
  constructor(where: string, why: string) {
    super(`the device's local space in ${where} ${why}: it is left as it is and does not open, and the device's space goes on without it. To have a new one made, remove ${where}, and all it holds with it`);
  }
}

export async function openLocal(device: Node, options: Pick<NodeOptions, "volume" | "module" | "log"> & { where: string }): Promise<Node> {
  const { volume, where } = options;
  const id = utf8.encode(device.id);
  try {
    const names = (await volume.list()).filter((name) => !name.startsWith("."));
    if (!names.includes(LOCAL_MARK)) {
      if (names.length > 0) throw new LocalRefused(where, "is not one, and may be a device's own, joined to a space");
      await mark(volume, id, where);
    } else {
      const file = await volume.open(LOCAL_MARK, false);
      if (!file) throw new LocalRefused(where, "has a mark that could not be read");
      const said = new Uint8Array(file.size());
      try {
        file.read(said, 0);
      } finally {
        file.close();
      }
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
      await node.close().catch(() => {});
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
      gone = true;
      wire?.close();
    },
  };
}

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

export function spaceUrl(url: string, space: string): string {
  const q = url.indexOf("?");
  const [base, query] = q >= 0 ? [url.slice(0, q), url.slice(q)] : [url, ""];
  return base.replace(/\/+$/, "") + "/" + space + query;
}

export class Node {
  #id = "";
  #key = "";
  #store!: Store;
  #options: NodeOptions;
  #keep: { age: number; bytes: number };
  #secret!: Uint8Array;
  #local = false;
  #wasm?: Exports;
  #instance?: WebAssembly.Instance;
  #conns = new Map<number, Conn>();
  #space?: string;
  #scheduled = false;
  #later = false;
  #turn: () => void;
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
  #keepsFailed = 0;
  #toldFailure = false;
  #inside = false;
  #events: (() => void)[] = [];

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
    const go = () => {
      if (!this.#later) return;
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

  static async open(options: NodeOptions): Promise<Node> {
    let d: Node | undefined;
    try {
      d = new Node(options);
      return await d.#begin();
    } catch (e) {
      if (d) d.#channel?.port1.close();
      options.datagrams?.close();
      const store = d && (d.#store as Store | undefined);
      if (store) await store.letGo();
      else options.volume.close?.();
      throw e;
    }
  }

  async #begin(): Promise<Node> {
    const d = this as Node;
    const options = this.#options;
    const wasm = d.#wasm!;
    const store = (d.#store = await Store.open(options.volume, wasm.segment()));
    const own = (options as NodeOptions & { [ownSecret]?: Uint8Array })[ownSecret];
    let secret = own ?? store.kept("device").latest;
    if (own) (secret = own), (d.#local = true);
    else if (secret === undefined) {
      secret = crypto.getRandomValues(new Uint8Array(32));
      store.keep("device", secret);
    } else if (secret.length !== 32) {
      throw new Error(`the device's secret kept here is ${secret.length} bytes, not 32: it is left as it is, and the node does not start (see README.md, on a store that will not open)`);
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

  get id(): string {
    return this.#id;
  }

  get key(): string {
    return this.#key;
  }

  get memory(): number {
    return this.#wasm?.memory.buffer.byteLength ?? 0;
  }

  get heap(): number {
    return this.#wasm?.held_bytes() ?? 0;
  }

  get held(): number {
    return this.#wasm && this.#space !== undefined && !this.#stopped ? this.#wasm.held() : 0;
  }

  get store(): Store {
    return this.#store;
  }

  get space(): string | undefined {
    return this.#space;
  }

  #working(): void {
    if (!this.#failure && !this.#ticking && this.#store.failure !== undefined) this.#storeFailed();
    if (this.#failure) throw this.#failure;
    if (this.#stopped) throw new Error("the node is closed");
  }

  setCredential(credential: string | Uint8Array): void {
    this.#working();
    const bytes = (this.#credential = Node.#credentialBytes(credential));
    if (this.#space === undefined) return;
    const wasm = this.#wasm!;
    this.#bytes(wasm.buffer(bytes.length), bytes.length).set(bytes);
    wasm.credential_set(bytes.length);
    this.#kick();
  }

  get member(): boolean {
    this.#working();
    return this.#wasm !== undefined && this.#space !== undefined && this.#wasm.member() !== 0;
  }

  relaySessions(): { ready: number; standing: number } {
    const n = this.#wasm!.relays_ready();
    return { ready: n & 0xffff, standing: n >>> 16 };
  }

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

  #keepSpace(space: Uint8Array): void {
    try {
      this.store.keep("space", space);
    } catch (e) {
      throw this.#unkept(`the space could not be kept: ${e instanceof Error ? e.message : e}`);
    }
  }

  #unkept(why: string, written = true): Error {
    const error = written
      ? new Uncertain(`storage failed: the node has stopped rather than be of a space it may not have kept (${why})`)
      : new Error(`storage failed: the node has stopped rather than be of a space it did not keep (${why})`);
    this.#space = undefined;
    this.#fail(error);
    return error;
  }

  adopt(roster: Uint8Array): boolean {
    this.#working();
    this.#ungoverned();
    if (this.#space === undefined) {
      const wasm = this.#wasm!;
      this.#bytes(wasm.buffer(roster.length), roster.length).set(roster);
      if (roster.length < 38 || !wasm.genuine(roster.length)) return false;
      this.#start(roster.slice(6, 38));
      const failed = this.#keepsFailed;
      if (!this.#adopt(roster, false)) {
        const error = this.#unkept("its first roster could not be kept", this.#keepsFailed !== failed);
        if (error instanceof Uncertain) throw error;
        return false;
      }
      this.#keepSpace(roster.slice(6, 38));
      return true;
    }
    return this.#adopt(roster);
  }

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

  scope(signed = false): number {
    return this.#govern(GOVERN.scope, Uint8Array.of(signed ? 1 : 0));
  }

  admit(key: string, scope: number, rights: Rights = { write: true, call: true }): void {
    Node.#scope(scope, 1);
    const b = new Uint8Array(69);
    b.set(Node.#parseKey(key, 64));
    new DataView(b.buffer).setUint32(64, scope, true);
    b[68] = 1 | (rights.write ? 2 : 0) | (rights.call ? 4 : 0) | (rights.vouch ? 8 : 0);
    this.#govern(GOVERN.admit, b);
  }

  revoke(key: string, scope = 0): void {
    Node.#scope(scope, 0);
    const b = new Uint8Array(36);
    b.set(Node.#device(key));
    new DataView(b.buffer).setUint32(32, scope, true);
    this.#govern(GOVERN.revoke, b);
  }

  subject(key: string, subject: string): void {
    const name = utf8.encode(subject);
    const b = new Uint8Array(32 + name.length);
    b.set(Node.#device(key));
    b.set(name, 32);
    this.#govern(GOVERN.subject, b);
  }

  admin(key: string, on = true): void {
    const b = new Uint8Array(65);
    b.set(Node.#parseKey(key, 64));
    b[64] = on ? 1 : 0;
    this.#govern(GOVERN.admin, b);
  }

  owner(key: string): void {
    this.#govern(GOVERN.owner, Node.#parseKey(key, 64));
  }

  relay(key: string, url: string): void {
    const at = utf8.encode(spaceUrl(url, this.#space ?? ""));
    const b = new Uint8Array(32 + at.length);
    b.set(Node.#parseKey(key, 32));
    b.set(at, 32);
    this.#govern(GOVERN.relay, b);
  }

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

  static #device(key: string): Uint8Array {
    return Node.#parseKey(key.length === 128 ? key.slice(0, 64) : key, 32);
  }

  static #parseKey(key: string, bytes: number): Uint8Array {
    if (!new RegExp(`^[0-9a-f]{${bytes * 2}}$`).test(key)) {
      throw new Error(bytes === 64 ? "a device's key is 128 hex digits, as `key` gives it" : "a key is 64 hex digits");
    }
    return unhex(key);
  }

  static #scope(scope: number, least: number): void {
    if (!Number.isInteger(scope) || scope < least || scope > 0xffffffff) throw new RangeError(`no such scope: ${scope}`);
  }

  #ungoverned(): void {
    if (this.#local) throw new Error("the device's local space is never joined, adopted, governed or given a relay: it has this device alone, and never leaves it");
  }

  #govern(op: number, payload: Uint8Array): number {
    this.#working();
    this.#ungoverned();
    const wasm = this.#wasm!;
    const keeps = this.#keepsFailed;
    this.#bytes(wasm.buffer(payload.length), payload.length).set(payload);
    const r = wasm.govern(op, payload.length);
    this.#kick();
    if (r === -7 && this.#keepsFailed !== keeps) throw new Uncertain(`${REFUSED[r]}, as this was done: it may or may not have been`);
    if (r < 0) throw new Error(REFUSED[r] ?? "the roster could not be changed");
    return r;
  }

  readonly connect: Connect = (receive, closed) => this.#open(receive, closed, false);

  attach(receive: (data: Uint8Array) => void, closed: () => void): FarWire | undefined {
    return this.#open(receive, closed, true);
  }

  #open(receive: (data: Uint8Array) => void, closed: () => void, far: boolean): FarWire | undefined {
    const wasm = this.#wasm;
    if (!wasm || this.#space === undefined || this.#stopped || this.#store.failure !== undefined) return undefined;
    const id = wasm.client();
    const c: Conn & { kind: "client" } = { kind: "client", receive, closed, inflight: 0, open: true, far };
    this.#conns.set(id, c);
    this.#kick();
    return {
      send: (data) => {
        if (!c.open || this.#stopped || this.#store.failure !== undefined) return;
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

  async settled(): Promise<void> {
    while (!this.#stopped && (this.#scheduled || this.#later || this.#ticking || !this.store.settled || this.#deliveries.length > 0 || this.#events.length > 0)) {
      await new Promise<void>((done) => this.#waiting.push(done));
    }
  }

  abandon(): void {
    this.#stopped = true;
    this.#closing = Promise.resolve();
    clearTimeout(this.#timer);
    clearTimeout(this.#draining);
    for (const [, c] of this.#conns) if (c.kind === "socket") (c.ws.onclose = c.ws.onerror = c.ws.onmessage = null), c.ws.close();
    this.#conns.clear();
    this.#channel?.port1.close();
    this.#store.abandon();
    for (const done of this.#waiting.splice(0)) done();
  }

  close(): Promise<void> {
    return (this.#closing ??= this.#close());
  }

  closeNow(): Promise<void> {
    let thrown: { error: unknown } | undefined;
    try {
      if (!this.#closing) this.#stop(true);
    } catch (error) {
      thrown = { error };
    }
    const shut = this.#store.closeNow();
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
      if (c.kind === "socket") (c.ws.onclose = c.ws.onerror = c.ws.onmessage = c.ws.onopen = null), step(() => c.ws.close());
      else if (c.open) (c.open = false), step(c.closed);
    }
    this.#conns.clear();
    if (durable) step(() => this.#wasm?.stop());
    step(() => this.#options.datagrams?.close());
    step(() => this.#channel?.port1.close());
    for (const done of this.#waiting.splice(0)) done();
    if (thrown) throw thrown.error;
  }

  #bytes(ptr: number, len: number): Uint8Array<ArrayBuffer> {
    if (ptr === 0 && len > 0) throw new RangeError(`the node cannot take ${len} bytes at once`);
    return new Uint8Array(this.#wasm!.memory.buffer, ptr >>> 0, len);
  }

  #put(data: Uint8Array): void {
    this.#bytes(this.#wasm!.buffer(data.length), data.length).set(data);
  }

  #instantiate(): Exports {
    const view = (ptr: number, len: number) => this.#bytes(ptr, len);
    const log = (level: Level, text: string) => {
      try {
        if (this.#options.log) this.#options.log(level, text);
        else if (level !== "debug") console[level === "warning" ? "warn" : level === "info" ? "log" : "error"]("zsp:", text);
      } catch {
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
    const broken = (id: number, e: unknown) => {
      log("warning", `a relay's socket failed: ${e instanceof Error ? e.message : e}`);
      const c = this.#conns.get(id);
      if (c?.kind === "socket") {
        c.ws.onclose = c.ws.onerror = c.ws.onmessage = c.ws.onopen = null;
        try {
          c.ws.close();
        } catch {
        }
      }
      this.#conns.delete(id);
      this.#event(() => (this.#wasm!.closed(id), this.#kick()));
    };
    const host = {
      log_write: (off: number, ptr: number, len: number) => guard(() => this.#store.logWrite(off, view(ptr, len)), false),
      log_read: (off: number, ptr: number, len: number) => guard(() => (this.#store.logRead(off, view(ptr, len)) ? 1 : 0), -1),
      log_end: () => guard(() => this.#store.logEnd(), -1),
      log_drop: (segment: number) => guard(() => this.#store.logDrop(segment), undefined),
      log_truncate: (off: number) => guard(() => this.#store.logTruncate(off), undefined),
      log_sync: () => this.#store.logSync(),
      page_read: (no: number, ptr: number) => guard(() => this.#store.pageRead(no, view(ptr, 4096)), false),
      page_write: (no: number, ptr: number, len: number) => guard(() => this.#store.pageWrite(no, view(ptr, len)), false),
      page_sync: () => this.#store.pageSync(),
      find_read: (no: number, ptr: number) => guard(() => this.#store.findRead(no, view(ptr, 4096)), false),
      find_write: (no: number, ptr: number, len: number) => guard(() => this.#store.findWrite(no, view(ptr, len)), false),
      find_sync: () => this.#store.findSync(),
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
          c.ws.onclose = c.ws.onerror = c.ws.onmessage = c.ws.onopen = null;
          guard(() => c.ws.close(), undefined);
        } else if (c?.kind === "client" && c.open) (c.open = false), this.#deliveries.push([c, new Uint8Array(0)]);
      },
      udp_send: (ip: number, port: number, ptr: number, len: number, from: number) =>
        guard(() => this.#options.datagrams?.send(view(ip, 16).slice(), port, view(ptr, len).slice(), from ? view(from, 16).slice() : undefined), undefined),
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
    if (!this.#scheduled && !this.#later && !this.#ticking) for (const done of this.#waiting.splice(0)) done();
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
          if (this.#stopped || ip?.length !== 16 || !(data?.length <= 65535)) return;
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

  #dial(id: number, url: string): void {
    const Socket = this.#options.WebSocket ?? globalThis.WebSocket;
    let ws: WebSocket;
    try {
      ws = new Socket(url);
    } catch (e) {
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
          if (e.data === "pong") this.#wasm!.heard(id);
          else this.#lost(id, true);
          return;
        }
        const d: unknown = e.data;
        const data = d instanceof ArrayBuffer ? new Uint8Array(d) : ArrayBuffer.isView(d) ? new Uint8Array(d.buffer, d.byteOffset, d.byteLength) : undefined;
        if (!data || data.length > (c.heard++ === 0 ? HANDSHAKE_2 : NOISE_MOST)) return this.#lost(id, true);
        this.#put(data);
        this.#wasm!.input(id, data.length);
        this.#kick();
      });
    ws.onclose = ws.onerror = () => this.#event(() => this.#lost(id));
  }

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

  #backlog(id: number): number {
    const c = this.#conns.get(id);
    if (!c) return 0;
    if (c.kind === "client") return c.inflight;
    if (c.ws.readyState !== 1) return 0;
    if (c.ws.bufferedAmount > 0) this.#drain();
    return c.ws.bufferedAmount;
  }

  #drain(): void {
    if (this.#draining !== undefined) return;
    this.#draining = setTimeout(() => {
      this.#draining = undefined;
      this.#kick();
    }, DRAIN_POLL);
  }

  #kick(): void {
    if (this.#scheduled || this.#stopped) return;
    this.#scheduled = true;
    queueMicrotask(() => this.#tick());
  }

  #tick(): void {
    this.#scheduled = false;
    this.#later = false;
    if (this.#stopped || !this.#wasm || this.#space === undefined) return;
    this.#ticking = true;
    clearTimeout(this.#timer);
    let wait: number;
    try {
      wait = this.#store.failure === undefined ? this.#wasm.tick() : -2;
    } catch (e) {
      this.#ticking = false;
      this.#fail(new Error(`the node stopped, as what it was given threw: ${e instanceof Error ? e.message : e}`));
      return;
    }
    this.#ticking = false;
    if (wait === -2 || this.#store.failure !== undefined) {
      this.#storeFailed();
      return;
    }
    if (wait === 0) this.#soon();
    else if (wait > 0) this.#timer = setTimeout(() => this.#kick(), Math.min(wait, LONGEST));
    let thrown: { error: unknown } | undefined;
    for (const [c, data] of this.#deliveries.splice(0)) {
      try {
        if (data.length === 0) c.closed();
        else c.receive(data);
      } catch (error) {
        thrown ??= { error };
      }
      if (data.length === 0 || c.far) continue;
      c.inflight -= data.length;
      if (c.open && c.inflight + data.length > HIGH / 2) this.#soon();
    }
    if (!this.#scheduled && !this.#later && this.#events.length === 0) for (const done of this.#waiting.splice(0)) done();
    if (thrown) throw thrown.error;
  }

  #soon(): void {
    if (this.#later || this.#scheduled || this.#stopped) return;
    this.#later = true;
    this.#turn();
  }

  #storeFailed(): void {
    const cause = this.#store.failure;
    this.#fail(cause instanceof StoreLocked ? cause : new Error("storage failed: the node has stopped rather than lose what it said was durable", { cause }));
  }

  #fail(error: Error): void {
    if (this.#failure) return;
    this.#failure = error;
    if (!this.#closing) {
      try {
        this.#stop(false);
      } catch {
      } finally {
        this.#closing = this.store.letGo();
      }
    }
    if (this.#onFailure) (this.#toldFailure = true), this.#onFailure(error);
  }
}
