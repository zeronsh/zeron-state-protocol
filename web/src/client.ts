import * as ask from "./ask.ts";
import * as codec from "./codec.ts";
import { sha256 } from "./sha256.ts";
import * as text from "./text.ts";
import { pageTimers } from "./timers.ts";
import type { Connect, Wire } from "./node.ts";
import { Uncertain } from "./volume.ts";

const HELLO = 1, ROSTER = 2, WATCH = 3, UNWATCH = 4, CELLS = 7, ACK = 8;
const ASK = 32, UNASK = 33, ANSWER = 34, FETCH = 35;
const LIVE = 9, SYNCED = 10, PRESENCE = 12, ERROR = 13, SERVE = 14, CALL = 15, FLOW = 16, AUTHOR = 17;
const GRAVE = 1, PLACE = 2, VALUE = 3, PIECE = 4, BUNDLE = 5;
const W_DATA = 1, W_LIVE = 2, W_BACK = 4, W_ADOPT = 8, W_COUNTS = 32;
const MESSAGE_MOST = 1 << 20;
const MAX_FRAME = 4 << 20;
const MAX_COMMIT = MAX_FRAME - 64;
const SEALED = 20, SEALED_SIGNED = 154;
const F_DATA = 0, F_END = 1, F_FAULT = 2, F_CANCEL = 3, F_CREDIT = 4;
const CALL_WINDOW = 262144;
const MAX_SERVED = 256;
const WINDOW_MOST = 16 * CALL_WINDOW;
const WINDOW_QUICK = 250;
const MAX_OPEN = 1048576 - 192;
const ZERO16 = "\0".repeat(16);
const ZERO24 = "\0".repeat(24);
const ZERO40 = "\0".repeat(40);

const PIECE_BYTES = 4096;
const PIECE_MOST = 65536 - 128;
const INSERT_MOST = 1 + 2 * (1 + 8 + 5) + 5;
const PIECE_MS = 1000;
const LIVE_MS = 10000;
const LEAP_MS = 15 * 60 * 1000;
const LEAD_MS = 60 * 1000;
const SKEW_MS = 11 * 60 * 1000;
const FLOORED = 64;

const utf8 = new TextEncoder();
const fromUtf8 = new TextDecoder("utf-8", { ignoreBOM: true });
const strictUtf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
function decodeStrictUtf8(b: Uint8Array): string {
  try {
    return strictUtf8.decode(b);
  } catch {
    throw new codec.Malformed("not UTF-8");
  }
}
const ROW_ID = /^[0-9a-fA-F]{32}$/, DEVICE_ID = /^[0-9a-fA-F]{64}$/;

function rowId(id: string): string {
  if (!ROW_ID.test(id)) throw new RangeError("a row's id is 32 hex digits");
  return codec.binary(codec.unhex(id));
}
const toBytes = (data: Uint8Array | string): Uint8Array => (typeof data === "string" ? utf8.encode(data) : data);

function whole(scope: number): void {
  if (!Number.isInteger(scope) || scope < 0 || scope > 0xffffffff) throw new RangeError("a scope is a whole number below 2^32");
}

export interface Host {
  connect: Connect;
  credential?: string | Uint8Array;
  linger?: number;
  random?: (bytes: number) => Uint8Array;
  now?: () => number;
  defer?: (f: () => void) => void;
  after?: (ms: number, f: () => void) => () => void;
  local?: boolean;
}

interface Lent {
  connect: Connect;
  local: boolean;
  credential: Uint8Array;
  linger: number;
  random: (bytes: number) => Uint8Array;
  now: () => number;
  defer: (f: () => void) => void;
  after: (ms: number, f: () => void) => () => void;
}

export type Is = "string" | "number" | "boolean" | "id" | "text" | "author" | "bytes";

export interface Column<T = unknown> {
  readonly slot: number;
  readonly text: boolean;
  readonly is: Is;
  readonly encode: (value: T) => Uint8Array;
  readonly decode: (bytes: Uint8Array) => T;
  readonly who?: "last" | "all";
}

export type Table = { readonly [name: string]: Column<any> };

declare const textBrand: unique symbol;
declare const allBrand: unique symbol;
export type TextColumn = Column<string> & { readonly [textBrand]: true };
export type AuthorsColumn = Column<readonly string[]> & { readonly [allBrand]: true };

export type Row<T extends Table = Table> = {
  readonly id: string;
  readonly order: number;
} & {
  readonly [K in keyof T]: T[K] extends TextColumn ? string : T[K] extends AuthorsColumn ? readonly string[] : T[K] extends Column<infer V> ? V | undefined : never;
};

function column<T>(slot: number, is: Is, encode: (v: T) => Uint8Array, decode: (b: Uint8Array) => T, who?: "last" | "all"): Column<T> {
  if (!Number.isInteger(slot) || slot < 16 || slot > 255) throw new RangeError("data slots are 16 to 255");
  return Object.freeze({ slot, text: is === "text", is, encode, decode, who });
}

const unwritable = (): never => {
  throw new Error("whose a row is cannot be written");
};

const encodeString = (v: string): Uint8Array => utf8.encode(v);
const decodeString = (b: Uint8Array): string => fromUtf8.decode(b);
const encodeNumber = (v: number): Uint8Array => {
  const b = new Uint8Array(8);
  new DataView(b.buffer).setFloat64(0, v);
  return b;
};
const decodeNumber = (b: Uint8Array): number => (b.length >= 8 ? new DataView(b.buffer, b.byteOffset, 8).getFloat64(0) : (undefined as unknown as number));

export const columns = Object.freeze({
  string: (slot: number): Column<string> => column(slot, "string", encodeString, decodeString),
  bytes: (slot: number): Column<Uint8Array> => column<Uint8Array>(slot, "bytes", (v) => v, (b) => b.slice()),
  number: (slot: number): Column<number> => column(slot, "number", encodeNumber, decodeNumber),
  boolean: (slot: number): Column<boolean> => column(slot, "boolean", (v: boolean) => Uint8Array.of(v ? 1 : 0), (b) => b.length === 1 && b[0] === 1),
  row: (slot: number): Column<string> => column(slot, "id", (v: string) => codec.unhex(v), (b) => codec.hex(b)),
  custom: <T>(slot: number, encode: (v: T) => Uint8Array, decode: (b: Uint8Array) => T): Column<T> => column(slot, "string", encode, decode),
  json: <T = unknown>(slot: number): Column<T> =>
    column(slot, "string", (v: T) => utf8.encode(JSON.stringify(v)), (b) => JSON.parse(fromUtf8.decode(b)) as T),
  author: (slot: number): Column<string> => column(slot, "author", unwritable, (b) => fromUtf8.decode(b), "last"),
  authors: (slot: number): AuthorsColumn => column<readonly string[]>(slot, "author", unwritable, () => [], "all") as unknown as AuthorsColumn,
  text: (slot: number): TextColumn => column(slot, "text", (v: string) => utf8.encode(v), (b) => fromUtf8.decode(b)) as TextColumn,
});

export type Status = "loading" | "stale" | "ready" | "denied";

export interface State<T extends Table = Table> {
  readonly rows: readonly Row<T>[];
  readonly status: Status;
  readonly before: number;
  readonly after: number;
}

export interface Answer<T extends Table = Table> {
  readonly rows: readonly Row<T>[];
  readonly status: "loading" | "indexing" | "ready" | "stale" | "denied" | "faulty";
  readonly progress: number;
  readonly total: number;
  readonly first: number;
  readonly totals: { readonly [name: string]: unknown };
}

export interface Device {
  readonly id: string;
  readonly subject: string;
}

export type Fault = "denied" | "unreachable" | "unserved" | "lost" | "overrun" | "busy" | "cancelled";
const FAULTS: Fault[] = ["cancelled", "denied", "unreachable", "unserved", "lost", "overrun", "busy"];

export interface Call {
  readonly device: string;
  readonly method: string;
  readonly subject?: string;
  readonly room: number;
  send(data: Uint8Array | string): void;
  finish(): void;
  cancel(): void;
  consumed(n: number): void;
  ondata?: (data: Uint8Array) => boolean | void;
  onend?: () => void;
  onfault?: (fault: Fault) => void;
  onroom?: () => void;
}

export interface CallOptions {
  urgency?: number;
}

export interface Query<T extends Table = Table> {
  scope: number;
  list: string;
  table: T;
  size?: number;
  from?: "start" | "end";
  bare?: boolean;
}

export interface Window {
  visible(first: number, last: number): void;
  loadBefore(): void;
  loadAfter(): void;
  entries(): readonly Entry[];
  stop(): void;
}

export interface Asking {
  move(offset: number, limit?: number): void;
  stop(): void;
}

export interface Editor {
  read(): string;
  insert(index: number, s: string): void;
  append(s: string): void;
  delete(index: number, count: number): void;
  commit(): Promise<void>;
  close(): Promise<void>;
}

export interface Change {
  insert<T extends Table>(table: T, list: string, order: number, values: Partial<Values<T>>): string;
  set<T extends Table>(id: string, table: T, values: Partial<Values<T>>): void;
  place(id: string, list: string, order: number, slot?: number): void;
  delete(id: string): void;
  edit(id: string, slot: number, f: (t: text.Text, fresh: () => string) => void): void;
}

export type Values<T extends Table> = { [K in keyof T]: T[K] extends Column<infer V> ? V : never };

export type Event = "status" | "devices" | "self" | "error";
type Told = { status: boolean; devices: readonly Device[]; self: Device; error: number };

export interface Cell {
  kind: number;
  stamp: string;
  body: Uint8Array;
  author?: Device;
}

type Held = string;
type Cells = Held | Map<string, Held>;

export interface Stored {
  readonly id: string;
  hex: string | undefined;
  slots: (number | Cells | undefined)[];
  pages: number;
  version: number;
  dead: boolean;
  authors: Map<string, Device> | undefined;
  texts: Map<number, text.Text> | undefined;
  held: Map<number, number> | undefined;
  asking: (() => void) | undefined;
  awaited: (() => void)[] | undefined;
  lives: Map<number, number> | undefined;
  views: Map<Table, Row<any>> | undefined;
  dirty: Set<number> | undefined;
  topMs: number;
  topN: number;
}

export interface Entry {
  readonly key: string;
  readonly row: Stored;
}

type Said = Map<string, Set<string>>;

interface Page {
  id: number;
  window: Win;
  lo: string;
  hi: string;
  open: boolean;
  settled: boolean;
  before: number;
  after: number;
  limit: number;
  back: boolean;
  keeps?: boolean;
  stale?: Said;
  acked?: Said;
}

interface Win {
  key: string;
  scope: number;
  list: string;
  schema: Table;
  size: number;
  back: boolean;
  pages: Page[];
  keys: string[];
  held: Stored[];
  at: Map<Stored, string>;
  bare: boolean;
  observers: Set<(state: State<any>) => void>;
  watching: number;
  state?: State<any>;
  changed: boolean;
  denied: boolean;
  linger?: () => void;
}

interface Asked {
  id: number;
  question: ask.Question;
  schema: Table;
  totalsOf: ask.Told[];
  observer: (answer: Answer<any>) => void;
  ids: string[];
  said?: Said;
  acked?: Said;
  shown: Set<string>;
  once?: (answer: Answer<any>) => void;
  stopped: boolean;
  answer?: Answer<any>;
  status: Answer["status"];
  progress: number;
  total: number;
  first: number;
  totals: { readonly [name: string]: unknown };
  changed: boolean;
}

interface Follower {
  readonly f: (row: Stored) => void;
  on: boolean;
}

interface LiveCall {
  call: Call;
  side: number;
  finishing: boolean;
  mineEnded: boolean;
  theirsEnded: boolean;
  credit: number;
  queue: Uint8Array[];
  queued: number;
  window: number;
  used: number;
  since: number;
  holding: boolean;
  held: { kind: number; data: Uint8Array }[];
}

interface Written {
  row: string;
  slot: number;
  kind: number;
  stamp: string;
  body: Uint8Array;
}

interface Pending {
  seq: number;
  scope: number;
  body: Uint8Array;
  rows: string[];
  cells: number;
  texts: string[];
  done: () => void;
  fail: (e: Error) => void;
}

interface Barrier {
  seq: number;
  failed?: Error;
  resolve: () => void;
  reject: (e: Error) => void;
}

const handled = <T>(p: Promise<T>): Promise<T> => (p.catch(() => {}), p);
const noLongerWrites = () => new Error("this client may no longer write there");
const worse = (was: Error | undefined, e: Error): Error => (was === undefined || (e instanceof Uncertain && !(was instanceof Uncertain)) ? e : was);
const uncertain = (e: Error) => new Uncertain(`${e.message}, after this was said and before the node acknowledged it: it may or may not be durable`);

export const sealNow = Symbol("seal now");

export const unacknowledged = Symbol("unacknowledged");

export const dialNow = Symbol("dial now");

export const madeOn = Symbol("made on");

export const keepsTime = Symbol("keeps time");

const LOCAL_FLAG = 32;

export class Undelivered extends Error {
  readonly rows: number;
  readonly cells: number;
  readonly bytes: number;
  constructor(rows: number, cells: number, bytes: number, closed: boolean) {
    super(`${closed ? "the client was closed and gave up on" : "gave up waiting for"} ${cells} cells of ${rows} rows, ${bytes} bytes, not yet acknowledged`);
    this.name = "Undelivered";
    this.rows = rows;
    this.cells = cells;
    this.bytes = bytes;
  }
}

let versions = 0;

function newRow(id: string): Stored {
  return {
    id,
    hex: undefined,
    slots: new Array(8),
    pages: 0,
    version: ++versions,
    dead: false,
    authors: undefined,
    texts: undefined,
    held: undefined,
    asking: undefined,
    awaited: undefined,
    lives: undefined,
    views: undefined,
    dirty: undefined,
    topMs: 0,
    topN: 0,
  };
}

export function hexOf(row: Stored): string {
  return (row.hex ??= codec.hex(row.id));
}

function slotOf(row: Stored, slot: number): Cells | undefined {
  const a = row.slots;
  for (let i = 0; i < a.length; i += 2) {
    const s = a[i];
    if (s === slot) return a[i + 1] as Cells;
    if (s === undefined) return undefined;
  }
  return undefined;
}

function setSlot(row: Stored, slot: number, v: Cells | undefined): void {
  const a = row.slots;
  let i = 0;
  for (; i < a.length && a[i] !== undefined; i += 2) {
    if (a[i] !== slot) continue;
    if (v !== undefined) {
      a[i + 1] = v;
      return;
    }
    let last = i;
    while (last + 2 < a.length && a[last + 2] !== undefined) last += 2;
    a[i] = a[last];
    a[i + 1] = a[last + 1];
    a[last] = a[last + 1] = undefined;
    return;
  }
  if (v === undefined) return;
  a[i] = slot;
  a[i + 1] = v;
}

function eachSlot(row: Stored, f: (slot: number, v: Cells) => void): void {
  const a = row.slots;
  for (let i = 0; i < a.length && a[i] !== undefined; i += 2) f(a[i] as number, a[i + 1] as Cells);
}

export function slotsHeld(row: Stored): number[] {
  return slotsOf(row);
}

function slotsOf(row: Stored): number[] {
  const out: number[] = [];
  eachSlot(row, (slot) => out.push(slot));
  return out;
}

const kindOf = (c: Held): number => c.charCodeAt(0);
const stampOf = (c: Held): string =>
  String.fromCharCode(
    c.charCodeAt(1), c.charCodeAt(2), c.charCodeAt(3), c.charCodeAt(4), c.charCodeAt(5), c.charCodeAt(6), c.charCodeAt(7), c.charCodeAt(8),
    c.charCodeAt(9), c.charCodeAt(10), c.charCodeAt(11), c.charCodeAt(12), c.charCodeAt(13), c.charCodeAt(14), c.charCodeAt(15), c.charCodeAt(16),
  );
function cmp16(a: string, at: number, b: string, bt: number): number {
  for (let i = 0; i < 16; i++) {
    const d = a.charCodeAt(at + i) - b.charCodeAt(bt + i);
    if (d !== 0) return d;
  }
  return 0;
}
const SLAB = 1024;
const HEARD_MOST = 1 << 24;
let slab = new Uint8Array(0);
let slabAt = 0;
function textBody(c: Held, heard: Map<Held, Uint8Array>): Uint8Array {
  const n = c.length - 17;
  if (n > SLAB / 4) return heard.get(c) ?? bodyOf(c);
  if (slabAt + n > slab.length) (slab = new Uint8Array(SLAB)), (slabAt = 0);
  const out = slab.subarray(slabAt, slabAt + n);
  slabAt += n;
  for (let i = 0; i < n; i++) out[i] = c.charCodeAt(17 + i);
  return out;
}
function bodyOf(c: Held): Uint8Array {
  const out = new Uint8Array(c.length - 17);
  for (let i = 0; i < out.length; i++) out[i] = c.charCodeAt(17 + i);
  return out;
}
const cellOf = (kind: number, stamp: string, body: Uint8Array): Held => String.fromCharCode(kind) + stamp + codec.binary(body);

function addTo(said: Said, id: string, stamp: string): void {
  let s = said.get(id);
  if (!s) said.set(id, (s = new Set()));
  s.add(stamp);
}

function written(body: Uint8Array, f: (row: string, kind: number, slot: number, stamp: string, body: Uint8Array) => void): void {
  const r = codec.reader(body);
  let id = "";
  while (r.pos < r.len) {
    const tag = codec.u8(r);
    if (!(tag & 128)) id = codec.takeBinary(r, 16);
    const slot = codec.u8(r), stamp = codec.takeBinary(r, 16);
    f(id, tag & 127, slot, stamp, codec.bytes(r));
  }
}

export function latest(row: Stored, slot: number): Held | undefined {
  const v = slotOf(row, slot);
  if (typeof v === "string") return v.charCodeAt(0) === VALUE ? v : undefined;
  if (v === undefined) return undefined;
  let best: Held | undefined;
  for (const c of v.values()) if (c.charCodeAt(0) === VALUE && (best === undefined || c > best)) best = c;
  return best;
}

export function cells(row: Stored, slot: number): Cell[] {
  const v = slotOf(row, slot);
  const all = typeof v === "string" ? [v] : v === undefined ? [] : [...v.values()];
  return all.map((c) => {
    const stamp = stampOf(c);
    const author = row.authors?.get(String.fromCharCode(slot) + stamp);
    return author ? { kind: kindOf(c), stamp, body: bodyOf(c), author } : { kind: kindOf(c), stamp, body: bodyOf(c) };
  });
}

export function whose(row: Stored, slot: number, all: boolean): string | readonly string[] | undefined {
  const v = slotOf(row, slot);
  const authors = row.authors;
  let last: Held | undefined;
  const names = new Set<string>();
  const see = (c: Held) => {
    if (last === undefined || cmp16(c, 1, last, 1) > 0) last = c;
    const who = authors?.get(String.fromCharCode(slot) + stampOf(c));
    if (who && who.subject !== "") names.add(who.subject);
  };
  if (typeof v === "string") see(v);
  else if (v !== undefined) for (const c of v.values()) see(c);
  if (all) return Object.freeze([...names].sort());
  const who = last !== undefined ? authors?.get(String.fromCharCode(slot) + stampOf(last)) : undefined;
  return who && who.subject !== "" ? who.subject : undefined;
}

function forgetAuthor(row: Stored, slot: number, stamp: string): void {
  const authors = row.authors;
  if (authors) {
    authors.delete(String.fromCharCode(slot) + stamp);
    if (authors.size === 0) row.authors = undefined;
  }
}

function compact(row: Stored, slot: number): void {
  const v = slotOf(row, slot);
  if (v === undefined || typeof v === "string") return;
  if (v.size === 0) setSlot(row, slot, undefined);
  else if (v.size === 1) setSlot(row, slot, v.values().next().value!);
}

function unview(row: Stored): void {
  row.version = ++versions;
  row.views = undefined;
}

const MAX_CELL = 1048576;
const u32At = (s: string, at: number): number =>
  ((s.charCodeAt(at) << 24) | (s.charCodeAt(at + 1) << 16) | (s.charCodeAt(at + 2) << 8) | s.charCodeAt(at + 3)) >>> 0;

function shaped(id: string, slot: number, c: Held): boolean {
  const n = c.length - 17;
  if (n > MAX_CELL || c.charCodeAt(1) >= 128) return false;
  const kind = c.charCodeAt(0);
  if (kind === GRAVE) return slot === 0;
  if (kind === PLACE) {
    if (slot < 1 || slot > 15 || n < 24 || u32At(c, 17) !== u32At(id, 0)) return false;
    return u32At(c, 21) !== 0 || u32At(c, 25) !== 0 || u32At(c, 29) !== 0;
  }
  if (kind === VALUE || kind === PIECE) return slot >= 16;
  if (kind === BUNDLE) {
    if (slot < 16 || n < 4) return false;
    const count = u32At(c, 17);
    if (count === 0 || count > MAX_CELL / 16 || n < 4 + count * 16) return false;
    for (let i = 1; i < count; i++) if (cmp16(c, 21 + i * 16, c, 5 + i * 16) <= 0) return false;
    return cmp16(c, 5 + count * 16, c, 1) < 0;
  }
  return false;
}

function placeFine(buf: Uint8Array, pos: number, size: number, id: string): boolean {
  if (size < 24 || ((buf[pos] << 24) | (buf[pos + 1] << 16) | (buf[pos + 2] << 8) | buf[pos + 3]) >>> 0 !== u32At(id, 0)) return false;
  for (let i = 4; i < 16; i++) if (buf[pos + i] !== 0) return true;
  return false;
}

function sameBody(held: Held, buf: Uint8Array, pos: number, size: number): boolean {
  for (let i = 0; i < size; i++) if (held.charCodeAt(17 + i) !== buf[pos + i]) return false;
  return true;
}

function bundleHas(c: Held, s: string, at: number): boolean {
  if (c.length < 21) return false;
  const n = ((c.charCodeAt(17) << 24) | (c.charCodeAt(18) << 16) | (c.charCodeAt(19) << 8) | c.charCodeAt(20)) >>> 0;
  let lo = 0, hi = n;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    const d = cmp16(c, 21 + mid * 16, s, at);
    if (d === 0) return true;
    if (d < 0) lo = mid + 1;
    else hi = mid;
  }
  return false;
}

function rank(kind: number): number {
  return kind === PIECE ? 0 : kind === BUNDLE ? 1 : 2;
}

function outranks(c: Held, x: Held): boolean {
  return rank(c.charCodeAt(0)) > rank(x.charCodeAt(0));
}

function merge(row: Stored, slot: number, c: Held, author?: Device): boolean {
  if (row.dead) return false;
  const kind = c.charCodeAt(0);
  if (kind === GRAVE) {
    row.dead = true;
    row.slots = [];
    row.authors = undefined;
    return true;
  }
  const v = slotOf(row, slot);
  if (v === undefined) {
    setSlot(row, slot, c);
  } else if (typeof v === "string") {
    const d = cmp16(c, 1, v, 1);
    const k = v.charCodeAt(0);
    if (d === 0) {
      if (!outranks(c, v)) return false;
      forgetAuthor(row, slot, stampOf(v));
      setSlot(row, slot, c);
    } else {
      if ((k === PLACE || k === VALUE) && d < 0) return false;
      if (k === BUNDLE && (kind === PIECE || kind === BUNDLE) && bundleHas(v, c, 1)) return false;
      let drop = false;
      if (kind === PLACE || kind === VALUE) drop = d > 0;
      else if (kind === BUNDLE) drop = (k === PIECE || k === BUNDLE) && bundleHas(c, v, 1);
      if (drop) {
        forgetAuthor(row, slot, stampOf(v));
        setSlot(row, slot, c);
      } else {
        setSlot(
          row,
          slot,
          new Map([
            [stampOf(v), v],
            [stampOf(c), c],
          ]),
        );
      }
    }
  } else {
    const stamp = stampOf(c);
    const held = v.get(stamp);
    if (held !== undefined && !outranks(c, held)) return false;
    for (const x of v.values()) {
      const k = x.charCodeAt(0);
      if ((k === PLACE || k === VALUE) && cmp16(c, 1, x, 1) < 0) return false;
      if (k === BUNDLE && (kind === PIECE || kind === BUNDLE) && bundleHas(x, c, 1)) return false;
    }
    if (held !== undefined) {
      v.delete(stamp);
      forgetAuthor(row, slot, stamp);
    }
    if (kind === PLACE || kind === VALUE) {
      for (const [s, x] of [...v]) {
        if (cmp16(x, 1, c, 1) < 0) {
          v.delete(s);
          forgetAuthor(row, slot, s);
        }
      }
    } else if (kind === BUNDLE) {
      for (const [s, x] of [...v]) {
        const k = x.charCodeAt(0);
        if ((k === PIECE || k === BUNDLE) && bundleHas(c, x, 1)) {
          v.delete(s);
          forgetAuthor(row, slot, s);
        }
      }
    }
    v.set(stamp, c);
    compact(row, slot);
  }
  if (author) (row.authors ??= new Map()).set(String.fromCharCode(slot) + stampOf(c), author);
  return true;
}

function concat(parts: Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) out.set(p, at), (at += p.length);
  return out;
}

function stampTime(ms: number, n: number): string {
  return codec.u32Binary(Math.floor(ms / 65536)) + String.fromCharCode((ms % 65536) >> 8, ms % 256, n >> 8, n & 255);
}

function placeKey(c: Held, id: string): string {
  return c.slice(17, 41) + id;
}

function wanted(row: Stored, lo: string, hi: string): string | undefined {
  if (row.dead) return undefined;
  let want: string | undefined;
  const a = row.slots;
  for (let i = 0; i < a.length && a[i] !== undefined; i += 2) {
    if ((a[i] as number) > 15 || a[i] === 0) continue;
    const v = a[i + 1] as Cells;
    if (typeof v === "string") {
      const key = placeKey(v, row.id);
      if (key >= lo && key < hi && (want === undefined || key < want)) want = key;
    } else {
      for (const c of v.values()) {
        const key = placeKey(c, row.id);
        if (key >= lo && key < hi && (want === undefined || key < want)) want = key;
      }
    }
  }
  return want;
}

let scratch = new Uint8Array(4096);

export class Client {
  #host: Lent;
  #given: Host;
  #letTimersGo?: () => void;
  #wire?: Wire;
  #hangUp: () => void = () => {};
  #ready = false;
  #closed = false;
  #failures = 0;
  #redial: (() => void) | undefined;
  #faulted = false;
  #input: Uint8Array[] = [];
  #inputBytes = 0;
  #inputWants = 0;
  #heardBodies = new Map<Held, Uint8Array>();
  #heardBytes = 0;
  #clockMs = 0;
  #clockN = 0;
  #scopes = new Map<number, { rights: number; key: Uint8Array; floorMs: number; floorN: number }>();
  #authors = new Map<number, Device>();
  #devices: readonly Device[] = Object.freeze([]);
  #watchers = new Map<Event, Set<(value: any) => void>>();
  #rows = new Map<string, Stored>();
  #takenBack = new Set<string>();
  #windows = new Map<string, Win>();
  #pages = new Map<number, Page>();
  #nextPage = 0;
  #asked = new Map<number, Asked>();
  #nextAsk = 0;
  #loose = new Set<string>();
  #shapes = new WeakMap<Table, number>();
  #nextShape = 0;
  #seq = 0;
  #resync = new Set<number>();
  #framed = 0;
  #handed = 0;
  #pending: Pending[] = [];
  #barriers: Barrier[] = [];
  #closing: Promise<void> | undefined;
  #early = new Set<Promise<void>>();
  #abandoned: Error | undefined;
  #givenUp: Pending[] = [];
  #owed: Error | undefined;
  #neverDelivered: Error | undefined;
  #refusedTexts = new Map<string, Error>();
  #unacked = new Map<string, number>();
  #out = codec.writer();
  #flushing = false;
  #tells = new Map<Event, number>();
  #faults = new Map<LiveCall, Fault>();
  #calls = new Map<number, LiveCall>();
  #answers = new Map<number, LiveCall>();
  #nextCall = 0;
  #handlers = new Map<string, (call: Call, data: Uint8Array) => void>();
  #followers: readonly Follower[] = [];
  #typing = new Set<Stored>();
  #tags = new Map<string, string>();
  #bulk?: Map<Win, Stored[]>;
  #timers = new Set<() => void>();
  #done = false;

  constructor(host: Host) {
    this.#given = { ...host };
    const credential = host.credential ?? new Uint8Array();
    const connect = host.connect as Connect & { [madeOn]?: (client: Client, local: boolean) => void; [keepsTime]?: Host["after"] };
    const given = {
      connect,
      local: host.local === true,
      credential: typeof credential === "string" ? utf8.encode(credential) : credential,
      linger: host.linger ?? 5000,
      random: host.random ?? ((n: number) => crypto.getRandomValues(new Uint8Array(n))),
      now: host.now ?? (() => Date.now()),
      defer: host.defer ?? ((f: () => void) => queueMicrotask(f)),
      after: host.after ?? connect[keepsTime],
      made: connect[madeOn],
    };
    const page = given.after ? undefined : pageTimers();
    this.#letTimersGo = page?.release;
    const { made, ...lent } = given;
    this.#host = {
      ...lent,
      after:
        given.after ??
        page?.after ??
        ((ms, f) => {
          const t = setTimeout(f, ms);
          return () => clearTimeout(t);
        }),
    };
    try {
      made?.call(connect, this, given.local);
      this.#dial();
    } catch (e) {
      this.#closed = true;
      this.#letGo();
      throw e;
    }
  }

  #dial(): void {
    if (this.#done || this.#wire || this.#abandoned || (this.#closed && this.#pending.length === 0)) return;
    let over = false;
    const closed = (again?: boolean) => {
      if (over) return;
      over = true;
      this.#lost(again === true);
    };
    this.#hold();
    this.#out = codec.writer();
    this.#framed = 0;
    this.#faulted = false;
    const wire = this.#host.connect((data) => {
      if (!over) this.#receive(data);
    }, closed);
    if (!wire) {
      if (this.#closed) this.#giveUp(new Error("the client was closed with no node to deliver what it wrote to"));
      closed();
      return;
    }
    this.#wire = wire;
    this.#hangUp = () => {
      try {
        wire.close();
      } finally {
        closed();
      }
    };
    const w = codec.writer();
    codec.putU8(w, 1);
    codec.putU8(w, 4 | (this.#host.local ? LOCAL_FLAG : 0));
    codec.putBinary(w, ZERO16 + ZERO16);
    codec.putVarint(w, 0);
    codec.putBytes(w, this.#host.credential);
    this.#frame(HELLO, w);
  }

  #lost(again = false): void {
    const well = this.#ready && !this.#faulted;
    this.#forgetHeard();
    this.#wire = undefined;
    this.#ready = false;
    this.#authors.clear();
    for (const set of [this.#calls, this.#answers]) {
      for (const live of set.values()) this.#faults.set(live, "lost");
      set.clear();
    }
    for (const window of this.#windows.values()) {
      for (const page of window.pages) page.settled = false;
      this.#touch(window);
    }
    for (const a of [...this.#asked.values()]) {
      if (a.stopped) this.#unasked(a);
      else if (a.status === "ready") {
        a.status = "stale";
        this.#touchAnswer(a);
      }
    }
    this.#sweep();
    if (!this.#closed || this.#pending.length > 0) {
      if (well) this.#failures = 0;
      const wait = well && again ? 0 : Math.min(100 * 2 ** this.#failures, 10000);
      this.#failures++;
      this.#redial = this.#after(wait, () => ((this.#redial = undefined), this.#dial()));
    }
    for (const live of [...this.#faults.keys()]) this.#fault(live);
    this.#tell("status", false);
  }

  close(options: { signal?: AbortSignal } = {}): Promise<void> {
    const signal = options.signal;
    let forget = () => {};
    if (signal) {
      const giveUp = () => this.#abandon(new Undelivered(0, 0, 0, true));
      if (signal.aborted) giveUp();
      else signal.addEventListener("abort", giveUp, { once: true }), (forget = () => signal.removeEventListener("abort", giveUp));
    }
    if (this.#closing) return void this.#closing.then(forget, forget), this.#closing;
    this.#closed = true;
    const after = () => this.#quiet();
    const deliver = (): Promise<void> => {
      this.#sealAll();
      if (this.#abandoned) {
        this.#out = codec.writer();
        const why = this.#abandon(this.#abandoned);
        try {
          this.#hangUp();
        } catch {}
        after();
        if (why instanceof Undelivered && why.cells === 0) {
          if (this.#owed) this.#take();
          return this.#neverDelivered ? Promise.reject(this.#neverDelivered) : Promise.resolve();
        }
        return Promise.reject(this.#neverDelivered instanceof Uncertain && !(why instanceof Undelivered) ? this.#neverDelivered : why);
      }
      this.#flush();
      if (this.#pending.length === 0) {
        this.#hangUp();
        after();
        if (this.#owed) this.#take();
        return this.#neverDelivered ? Promise.reject(this.#neverDelivered) : Promise.resolve();
      }
      after();
      const lost = () => {
        if (this.#neverDelivered) throw this.#neverDelivered;
      };
      const end = () => {
        for (const cancel of [...this.#timers]) cancel();
        if (this.#wire) this.#hangUp();
      };
      const ended = handled(
        this.#barrier()
          .then(lost)
          .then(end, (e) => {
            try {
              end();
            } catch {}
            throw e;
          }),
      );
      if (!this.#wire) this.#dial();
      return ended;
    };
    const safely = (): Promise<void> => {
      try {
        return deliver();
      } catch (e) {
        return this.#broken(e as Error);
      }
    };
    const early = [...this.#early];
    if (early.length > 0) after();
    this.#closing = handled(early.length === 0 ? safely() : Promise.all(early).then(safely));
    this.#closing.then(forget, forget);
    const letGo = () => this.#letGo();
    this.#closing.then(letGo, letGo);
    return this.#closing;
  }

  #broken(e: Error): Promise<void> {
    this.#done = true;
    try {
      this.#out = codec.writer();
      this.#abandon(e);
      if (this.#wire) this.#hangUp();
    } catch {
    } finally {
      try {
        this.#quiet();
      } finally {
        this.#letGo();
      }
    }
    return Promise.reject(this.#neverDelivered instanceof Uncertain ? this.#neverDelivered : e);
  }

  #quiet(): void {
    for (const cancel of [...this.#timers]) cancel();
    for (const a of [...this.#asked.values()]) this.#fetched(a);
    for (const live of [...this.#faults.keys()]) this.#fault(live);
  }

  #letGo(): void {
    this.#done = true;
    try {
      for (const cancel of [...this.#timers]) cancel();
    } finally {
      const release = this.#letTimersGo;
      this.#letTimersGo = undefined;
      release?.();
    }
  }

  #abandon(why: Error): Error {
    this.#abandoned = why;
    const told = why instanceof Undelivered ? this.#undelivered(true) : why;
    this.#giveUp(told);
    if (why instanceof Undelivered) this.#abandoned = told;
    return told;
  }

  #take(): Error {
    const e = this.#owed!;
    this.#owed = undefined;
    return e;
  }

  #undelivered(closed: boolean, upTo = Infinity): Undelivered {
    const rows = new Set<string>();
    let cells = 0, bytes = 0;
    for (const p of closed ? [...this.#givenUp, ...this.#pending] : this.#pending) {
      if (p.seq > upTo) break;
      for (const id of p.rows) rows.add(id);
      cells += p.cells;
      bytes += p.body.length;
    }
    return new Undelivered(rows.size, cells, bytes, closed);
  }

  [unacknowledged](): boolean {
    return this.#pending.length > 0 || this.#early.size > 0;
  }

  [dialNow](): void {
    const waiting = this.#redial;
    if (!waiting) return;
    this.#redial = undefined;
    waiting();
    this.#dial();
  }

  [sealNow](): void {
    if (this.#abandoned) return;
    for (const row of this.#rows.values()) {
      const awaited = row.awaited;
      if (awaited === undefined || awaited.length === 0) continue;
      row.awaited = undefined;
      for (const f of awaited) f();
    }
    this.#sealAll();
    this.#flush();
  }

  #sealAll(): void {
    const sealed = new Set<Stored>();
    for (const row of this.#rows.values()) for (const [slot, t] of row.texts ?? []) if (t.open !== "" && this.#seal(row, slot)) sealed.add(row);
    if (!this.#closed && sealed.size > 0) this.#placeAll(sealed);
  }

  #barrier(): Promise<void> {
    const owed = this.#owed && this.#take();
    const last = this.#pending[this.#pending.length - 1];
    if (!last) return owed ? Promise.reject(owed) : Promise.resolve();
    return new Promise((resolve, reject) => this.#barriers.push({ seq: last.seq, failed: owed, resolve, reject }));
  }

  #unbar(): void {
    const lowest = this.#pending.length > 0 ? this.#pending[0].seq : Infinity;
    while (this.#barriers.length > 0 && this.#barriers[0].seq < lowest) {
      const b = this.#barriers.shift()!;
      if (b.failed) b.reject(b.failed);
      else b.resolve();
    }
  }

  #fail(p: Pending, e: Error): void {
    this.#pending.splice(this.#pending.indexOf(p), 1);
    this.#unwrite(p.scope, p.body);
    this.#settle(p);
    let told = false;
    for (const b of this.#barriers) if (b.seq >= p.seq) (b.failed = worse(b.failed, e)), (told = true);
    if (!told) this.#owed = worse(this.#owed, e);
    this.#neverDelivered = worse(this.#neverDelivered, e);
    for (const t of p.texts) this.#refusedTexts.set(t, worse(this.#refusedTexts.get(t), e));
    p.fail(e);
    this.#unbar();
  }

  #giveUp(e: Error): void {
    for (const p of [...this.#pending]) this.#givenUp.push(p), this.#lose(p, e);
  }

  #lose(p: Pending, e: Error): void {
    this.#fail(p, p.seq <= this.#handed ? uncertain(e) : e);
  }

  #after(ms: number, f: () => void): () => void {
    if (this.#done || (this.#closed && this.#pending.length === 0)) return () => {};
    let stop = (): void => {};
    const cancel = (): void => {
      if (this.#timers.delete(cancel)) stop();
    };
    this.#timers.add(cancel);
    stop = this.#host.after(ms, () => {
      this.#timers.delete(cancel);
      this.#closingSafely(f);
    });
    return cancel;
  }

  #closingSafely(f: () => void): void {
    try {
      f();
    } catch (e) {
      if (!this.#closed || this.#done) throw e;
      handled(this.#broken(e as Error));
    }
  }

  #frame(kind: number, w?: codec.Writer): void {
    const out = this.#out;
    codec.putVarint(out, 1 + (w ? w.pos : 0));
    codec.putU8(out, kind);
    if (w) codec.put(out, codec.written(w));
    this.#later();
  }

  #later(): void {
    if (!this.#flushing) {
      this.#flushing = true;
      this.#host.defer(() => this.#closingSafely(() => this.#flush()));
    }
  }

  #flush(): void {
    this.#flushing = false;
    const typing = this.#typing;
    this.#typing = new Set();
    for (const row of typing) if (row.dirty && row.dirty.size > 0) this.#sendLive(row);
    if (this.#resync.size > 0) this.#resynced();
    const out = this.#out;
    if (this.#abandoned) out.pos = 0;
    if (out.pos > 0 && this.#wire) {
      const written = codec.written(out).slice();
      out.pos = 0;
      this.#handed = Math.max(this.#handed, this.#framed);
      const wire = this.#wire;
      for (let at = 0; at < written.length && this.#wire === wire; at += MESSAGE_MOST) wire.send(written.slice(at, at + MESSAGE_MOST));
    }
    try {
      for (const window of [...this.#windows.values()]) if (window.changed) this.#publish(window);
      for (const a of [...this.#asked.values()]) {
        if (a.changed && !a.stopped) {
          a.changed = false;
          this.#hand(a.observer, this.#answer(a));
        }
      }
    } finally {
      this.#forgetHeard();
    }
  }

  #hold(rest?: Uint8Array, wants = 0): void {
    this.#input = rest && rest.length > 0 ? [rest.slice()] : [];
    this.#inputBytes = rest?.length ?? 0;
    this.#inputWants = wants;
  }

  #forgetHeard(): void {
    if (this.#heardBytes > 0) this.#heardBodies.clear(), (this.#heardBytes = 0);
  }

  #receive(data: Uint8Array): void {
    let s = data.constructor === Uint8Array ? data : new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
    if (this.#input.length > 0) {
      this.#input.push(s.slice());
      this.#inputBytes += s.length;
      if (this.#inputBytes < this.#inputWants) return;
      s = new Uint8Array(this.#inputBytes);
      let at = 0;
      for (const piece of this.#input) s.set(piece, at), (at += piece.length);
      this.#hold();
    }
    let at = 0;
    while (at < s.length) {
      let n = 0, scale = 1, p = at;
      for (;;) {
        if (p >= s.length) {
          this.#hold(s.subarray(at), s.length - at + 1);
          return;
        }
        const b = s[p++];
        if (p - at > 5) {
          this.#hold();
          this.#faulted = true;
          this.#closingSafely(() => this.#hangUp());
          return;
        }
        n += (b & 127) * scale;
        if (b < 128) break;
        scale *= 128;
      }
      if (n > MAX_FRAME) {
        this.#hold();
        this.#faulted = true;
        this.#closingSafely(() => this.#hangUp());
        return;
      }
      if (p + n > s.length) {
        this.#hold(s.subarray(at), p + n - at);
        return;
      }
      const r = codec.reader(s.subarray(p, p + n));
      at = p + n;
      const wire = this.#wire;
      try {
        this.#handle(codec.u8(r), r);
      } catch (e) {
        if (!(e instanceof codec.Malformed)) {
          if (this.#wire === wire) {
            this.#hold(s.subarray(at));
            this.#host.defer(() => this.#closingSafely(() => void (this.#wire === wire && this.#receive(new Uint8Array(0)))));
          }
          throw e;
        }
        this.#hold();
        this.#faulted = true;
        this.#closingSafely(() => this.#hangUp());
        return;
      }
      if (this.#wire !== wire) return;
    }
    this.#hold();
    this.#later();
  }

  #handle(kind: number, r: codec.Reader): void {
    if (this.#closed && kind !== HELLO && kind !== ACK && kind !== ROSTER && kind !== ERROR && kind !== FLOW && kind !== CALL) return;
    switch (kind) {
      case HELLO: {
        codec.u8(r);
        const local = (codec.u8(r) & LOCAL_FLAG) !== 0;
        if (local !== this.#host.local) {
          this.#faulted = true;
          this.#abandon(new Error(local ? "the node is its device's local space, not the space it is of" : "the node has no local space"));
          void this.close().catch(() => {});
          this.#closingSafely(() => this.#hangUp());
        }
        return;
      }
      case CELLS:
        return this.#onCells(r);
      case LIVE:
        return this.#onLive(r);
      case SYNCED:
        return this.#onSynced(r);
      case ANSWER:
        return this.#onAnswer(r);
      case ACK:
        return this.#onAck(r);
      case FLOW:
        return this.#onFlow(r);
      case CALL:
        return this.#onCall(r);
      case AUTHOR: {
        const number = codec.varint(r);
        const id = codec.hex(codec.take(r, 32));
        const who: Device = Object.freeze({ id, subject: fromUtf8.decode(codec.bytes(r)) });
        const was = this.#authors.get(number);
        this.#authors.set(number, who);
        if (number === 0 && !(was && was.id === id && was.subject === who.subject)) this.#tell("self", who);
        return;
      }
      case ROSTER:
        return this.#onScopes(r);
      case PRESENCE: {
        const devices: Device[] = [];
        while (r.pos < r.len) {
          const id = codec.hex(codec.take(r, 32));
          devices.push(Object.freeze({ id, subject: fromUtf8.decode(codec.bytes(r)) }));
        }
        this.#devices = Object.freeze(devices);
        this.#tell("devices", this.#devices);
        return;
      }
      case ERROR: {
        const code = codec.u8(r);
        this.#faulted = true;
        this.#tell("error", code);
        if (code === 2 || code === 3) {
          this.#abandon(new Error(code === 2 ? "the node refused this client" : "the node speaks another version"));
          void this.close();
        }
        return;
      }
    }
  }

  #onScopes(r: codec.Reader): void {
    this.#heard(codec.takeBinary(r, 8));
    this.#scopes.clear();
    for (const a of this.#asked.values()) {
      const said: Said = new Map();
      for (const id of a.ids) said.set(id, new Set());
      a.said = said;
      a.acked = undefined;
    }
    while (r.pos < r.len) {
      const scope = codec.varint(r);
      const rights = codec.u8(r);
      const key = codec.take(r, 32).slice();
      const [floorMs, floorN] = rights & FLOORED ? codec.clock(codec.takeBinary(r, 8)) : [0, 0];
      this.#scopes.set(scope, { rights, key, floorMs, floorN });
    }
    if (this.#ready) {
      this.#refuseUnwritable();
      if (this.#closed) return;
      for (const window of this.#windows.values()) {
        if (window.denied && this.#scopes.has(window.scope)) {
          for (const page of window.pages) this.#watch(page);
          if (window.pages.length === 0) this.#open(window);
          window.denied = false;
          this.#touch(window);
        }
      }
      for (const a of [...this.#asked.values()]) if (a.status === "denied" && !a.stopped) this.#ask(a, a.question, true);
      this.#tell("status", true);
      return;
    }
    this.#ready = true;
    if (!this.#closed) for (const key of this.#handlers.keys()) this.#serve(key, true);
    for (const p of [...this.#pending]) {
      if (!this.may(p.scope, "write")) {
        this.#lose(p, noLongerWrites());
        continue;
      }
      const w = codec.writer();
      codec.putVarint(w, p.seq);
      codec.put(w, p.body);
      this.#frame(CELLS, w);
      this.#framed = p.seq;
    }
    if (this.#closed) return;
    this.#resync.clear();
    for (const window of this.#windows.values()) {
      if (window.pages.length === 0) this.#open(window);
      else for (const page of window.pages) this.#watch(page);
    }
    for (const a of [...this.#asked.values()]) this.#ask(a, a.question, true);
    this.#tell("status", true);
  }

  #refuseUnwritable(): void {
    if (this.#out.pos === 0) return;
    const unwritable = new Map<number, Pending>();
    for (const p of this.#pending) if (!this.may(p.scope, "write")) unwritable.set(p.seq, p);
    if (unwritable.size === 0) return;
    const was = codec.written(this.#out);
    const out = codec.writer(was.length);
    const r = codec.reader(was);
    const unsaid: Pending[] = [];
    while (r.pos < r.len) {
      const at = r.pos;
      const n = codec.varint(r);
      const frame = codec.reader(was.subarray(r.pos, r.pos + n));
      r.pos += n;
      const p = codec.u8(frame) === CELLS ? unwritable.get(codec.varint(frame)) : undefined;
      if (p) unsaid.push(p);
      else codec.put(out, was.subarray(at, r.pos));
    }
    this.#out = out;
    for (const p of unsaid) this.#lose(p, noLongerWrites());
  }

  #hand<A>(f: (a: A) => unknown, a: A, that?: unknown): unknown {
    try {
      return f.call(that, a);
    } catch (e) {
      this.#host.defer(() => {
        throw e;
      });
      return undefined;
    }
  }

  #tell<E extends Event>(what: E, value: Told[E]): void {
    const set = this.#watchers.get(what);
    if (!set) return;
    const told = (this.#tells.get(what) ?? 0) + 1;
    this.#tells.set(what, told);
    for (const f of [...set]) {
      if (this.#tells.get(what) !== told) return;
      if (set.has(f)) this.#hand(f, value);
    }
  }

  on<E extends Event>(what: E, f: (value: Told[E]) => void): () => void {
    let set = this.#watchers.get(what);
    if (!set) this.#watchers.set(what, (set = new Set()));
    const own = (value: Told[E]) => f(value);
    set.add(own);
    if (what === "status") this.#hand(f as (v: boolean) => void, this.#ready);
    else if (what === "devices") this.#hand(f as (v: readonly Device[]) => void, this.#devices);
    else if (what === "self" && this.#authors.has(0)) this.#hand(f as (v: Device) => void, this.#authors.get(0)!);
    return () => void set.delete(own);
  }

  local(host: Partial<Omit<Host, "connect" | "local">> = {}): Client {
    return new Client({ ...this.#given, ...host, local: true });
  }

  get ready(): boolean {
    return this.#ready;
  }

  get devices(): readonly Device[] {
    return this.#devices;
  }

  may(scope: number, what: "read" | "write" | "call"): boolean {
    const s = this.#scopes.get(scope);
    return s !== undefined && (s.rights & (what === "read" ? 1 : what === "write" ? 2 : 4)) !== 0;
  }

  tag(scope: number, list: string): string {
    const s = this.#scopes.get(scope);
    if (!s) throw new Error("no such scope");
    const k = scope + "/" + codec.binary(s.key) + list;
    let tag = this.#tags.get(k);
    if (tag === undefined) {
      const name = utf8.encode(list);
      const input = new Uint8Array(32 + name.length);
      input.set(s.key);
      input.set(name, 32);
      tag = codec.u32Binary(scope) + codec.binary(sha256(input), 0, 12);
      this.#tags.set(k, tag);
    }
    return tag;
  }

  window<T extends Table>(query: Query<T>, observer: (state: State<T>) => void): Window {
    const from = query.from ?? "end";
    let shape = this.#shapes.get(query.table);
    if (shape === undefined) this.#shapes.set(query.table, (shape = ++this.#nextShape));
    const size = query.size ?? 50;
    if (!Number.isSafeInteger(size) || size < 0) throw new RangeError("a page's size is a whole number");
    whole(query.scope);
    if (typeof query.list !== "string") throw new TypeError("a list's name is a string");
    const key = `${query.scope}/${from}/${size}/${shape}/${query.bare === true}/${query.list}`;
    let window = this.#windows.get(key);
    if (!window) {
      window = {
        key,
        scope: query.scope,
        list: query.list,
        schema: query.table,
        size,
        back: from !== "start",
        pages: [],
        keys: [],
        held: [],
        at: new Map(),
        bare: query.bare === true,
        observers: new Set(),
        watching: 0,
        changed: false,
        denied: false,
      };
      this.#windows.set(key, window);
      if (this.#ready) this.#open(window);
    }
    const win = window;
    if (win.linger) {
      win.linger();
      win.linger = undefined;
    }
    const own = (state: State<any>) => observer(state);
    win.observers.add(own);
    win.watching++;
    this.#hand(own, win.bare ? (undefined as unknown as State<T>) : this.#state(win));
    let stopped = false;
    return Object.freeze({
      visible: (first: number, last: number) => void (stopped || this.#visible(win, first, last)),
      loadBefore: () => void (stopped || this.#loadBefore(win)),
      loadAfter: () => void (stopped || this.#loadAfter(win)),
      entries: () => win.keys.map((key, i) => ({ key, row: win.held[i] })),
      stop: () => {
        if (stopped) return;
        stopped = true;
        win.observers.delete(own);
        win.watching--;
        if (win.watching === 0) {
          win.linger = this.#after(this.#host.linger, () => this.#forget(win));
        }
      },
    });
  }

  #open(window: Win): void {
    if (!this.#scopes.has(window.scope)) {
      window.denied = true;
      this.#touch(window);
      return;
    }
    window.denied = false;
    const tag = this.tag(window.scope, window.list);
    const page = this.#page(window, tag + ZERO24, codec.after(tag));
    window.pages.push(page);
    this.#watch(page, window.size, window.back);
  }

  #page(window: Win, lo: string, hi: string): Page {
    const page: Page = { id: ++this.#nextPage, window, lo, hi, open: true, settled: false, before: 0, after: 0, limit: 0, back: false };
    this.#pages.set(page.id, page);
    return page;
  }

  #watch(page: Page, limit?: number, back?: boolean, adopt?: boolean): void {
    if (limit !== undefined) (page.limit = limit), (page.back = back === true);
    const w = codec.writer();
    codec.putVarint(w, page.id);
    codec.putU8(w, W_DATA + W_LIVE + W_COUNTS + (page.back ? W_BACK : 0) + (adopt ? W_ADOPT : 0));
    codec.putKey(w, page.lo);
    codec.putKey(w, page.hi);
    codec.putVarint(w, page.limit);
    if (!adopt) this.#mark(page);
    this.#frame(WATCH, w);
  }

  #mark(page: Page): void {
    const stale: Said = new Map();
    const { keys, held } = page.window;
    for (let i = 0; i < keys.length; i++) if (keys[i] >= page.lo && keys[i] < page.hi) stale.set(held[i].id, new Set());
    page.stale = stale;
    page.acked = undefined;
  }

  #dropPage(page: Page): void {
    this.#pages.delete(page.id);
    const w = codec.writer();
    codec.putVarint(w, page.id);
    this.#frame(UNWATCH, w);
  }

  #onSynced(r: codec.Reader): void {
    const page = this.#pages.get(codec.varint(r));
    if (!page) return;
    const window = page.window;
    const flags = codec.u8(r);
    if (flags & 4) {
      window.denied = true;
      this.#touch(window);
      return;
    }
    if (flags & 2) {
      this.#mark(page);
      return;
    }
    const was = [page.lo, page.hi];
    page.lo = codec.key(r);
    page.hi = codec.key(r);
    page.limit = 0;
    page.before = codec.varint(r);
    page.after = codec.varint(r);
    page.settled = (flags & 1) !== 0;
    page.open = false;
    const stale = page.stale, acked = page.acked;
    page.stale = page.acked = undefined;
    if (stale) {
      for (const [id, said] of stale) {
        const row = this.#rows.get(id);
        if (row && said.size > 0) this.#prune(row, said, acked?.get(id));
        else if (row && !this.#isPending(id)) this.#unplace(row, page.lo, page.hi, acked?.get(id));
      }
    }
    const cut = (lo: string, hi: string) => !page.keeps && lo < hi && window.keys.some((key) => key >= lo && key < hi);
    const after = page === window.pages[window.pages.length - 1] && cut(page.hi, was[1]);
    const before = page === window.pages[0] && cut(was[0], page.lo);
    this.#trim(window);
    if (after) this.#loadAfter(window, true);
    if (before) this.#loadBefore(window, true);
  }

  #unplace(row: Stored, lo: string, hi: string, acked?: Set<string>): void {
    for (const slot of slotsOf(row)) {
      if (slot > 15 || slot === 0) continue;
      const v = slotOf(row, slot)!;
      if (typeof v === "string") {
        const key = placeKey(v, row.id);
        if (key >= lo && key < hi && !acked?.has(stampOf(v))) {
          setSlot(row, slot, undefined);
          forgetAuthor(row, slot, stampOf(v));
        }
      } else {
        for (const [stamp, c] of [...v]) {
          const key = placeKey(c, row.id);
          if (key >= lo && key < hi && !acked?.has(stamp)) {
            v.delete(stamp);
            forgetAuthor(row, slot, stamp);
          }
        }
        compact(row, slot);
      }
    }
    this.#place(row);
  }

  #prune(row: Stored, said: Set<string>, acked?: Set<string>): void {
    if (this.#isPending(row.id)) return;
    const there = (stamp: string) => said.has(stamp) || acked?.has(stamp) === true;
    const gone: number[] = [];
    eachSlot(row, (slot, v) => {
      if (typeof v === "string" ? !there(stampOf(v)) : [...v.keys()].some((stamp) => !there(stamp))) gone.push(slot);
    });
    for (const slot of gone) {
      const v = slotOf(row, slot);
      if (typeof v === "string") {
        forgetAuthor(row, slot, stampOf(v));
        setSlot(row, slot, undefined);
      } else if (v !== undefined) {
        for (const stamp of [...v.keys()]) {
          if (!there(stamp)) {
            v.delete(stamp);
            forgetAuthor(row, slot, stamp);
          }
        }
        compact(row, slot);
      }
      this.#rebuild(row, slot);
    }
    if (gone.length > 0) {
      unview(row);
      this.#place(row);
    }
  }

  #isPending(id: string): boolean {
    return this.#unacked.has(id);
  }

  #loadBefore(window: Win, keeps = false): void {
    const first = window.pages[0];
    if (!first || first.open || !first.settled || first.before === 0 || !this.#ready) return;
    const tag = first.lo.slice(0, 16);
    const page = this.#page(window, tag + ZERO24, first.lo);
    page.keeps = keeps;
    window.pages.unshift(page);
    this.#watch(page, window.size, true);
    this.#touch(window);
  }

  #loadAfter(window: Win, keeps = false): void {
    const last = window.pages[window.pages.length - 1];
    if (!last || last.open || !last.settled || last.after === 0 || !this.#ready) return;
    const page = this.#page(window, last.hi, codec.after(last.lo.slice(0, 16)));
    page.keeps = keeps;
    window.pages.push(page);
    this.#watch(page, window.size, false);
    this.#touch(window);
  }

  #visible(window: Win, first: number, last: number): void {
    if (window.pages.length === 0 || !this.#ready || window.size === 0) return;
    const near = Math.floor(window.size / 2);
    if (first <= near) this.#loadBefore(window);
    if (last > window.keys.length - near) this.#loadAfter(window);
    for (let i = 0; i < window.pages.length; i++) {
      const page = window.pages[i];
      const [lo, hi] = this.#span(window, page);
      if (!page.open && hi - lo > window.size * 2) {
        const middle = window.keys[Math.floor((lo + hi) / 2) - 1];
        const upper = this.#page(window, middle, page.hi);
        upper.open = false;
        upper.settled = page.settled;
        upper.after = page.after;
        page.hi = middle;
        window.pages.splice(i + 1, 0, upper);
        this.#watch(upper, 0, false, true);
        this.#watch(page, 0, false, true);
        break;
      }
    }
    while (window.pages.length > 1) {
      const [, hi] = this.#span(window, window.pages[0]);
      if (window.pages[0].open || hi + window.size * 2 >= first) break;
      const gone = window.pages.shift()!;
      window.pages[0].before = Math.max(window.pages[0].before, gone.before + hi - 1);
      this.#dropPage(gone);
      this.#trim(window);
      first -= hi - 1;
      last -= hi - 1;
    }
    while (window.pages.length > 1) {
      const page = window.pages[window.pages.length - 1];
      const [lo] = this.#span(window, page);
      if (page.open || lo - window.size * 2 <= last) break;
      const count = window.keys.length - lo + 1;
      window.pages.pop();
      const edge = window.pages[window.pages.length - 1];
      edge.after = Math.max(edge.after, page.after + count);
      this.#dropPage(page);
      this.#trim(window);
    }
  }

  #span(window: Win, page: Page): [number, number] {
    return [this.#find(window, page.lo), this.#find(window, page.hi)];
  }

  #find(window: Win, key: string): number {
    const keys = window.keys;
    let lo = 0, hi = keys.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (keys[mid] < key) lo = mid + 1;
      else hi = mid;
    }
    return lo + 1;
  }

  #trim(window: Win): void {
    const lo = window.pages[0].lo, hi = window.pages[window.pages.length - 1].hi;
    const { keys, held } = window;
    let n = 0;
    for (let i = 0; i < keys.length; i++) {
      const key = keys[i], row = held[i];
      if (key >= lo && key < hi) {
        keys[n] = key;
        held[n++] = row;
      } else {
        window.at.delete(row);
        this.#release(row);
      }
    }
    keys.length = held.length = n;
    this.#touch(window);
  }

  #forget(window: Win): void {
    this.#windows.delete(window.key);
    for (const page of window.pages) this.#dropPage(page);
    for (const row of window.held) this.#release(row);
  }

  #release(row: Stored): void {
    row.pages--;
    if (row.pages === 0 && !row.asking && !row.dead) this.#keep(row);
    if (row.pages === 0 && !row.held && !this.#isPending(row.id)) this.#rows.delete(row.id);
  }

  #keep(row: Stored, here?: () => void): void {
    if (row.pages > 0 || !row.held) {
      here?.();
      return;
    }
    const question = { scope: codec.u32Of(row.id), table: {}, where: ask.where.ids([hexOf(row)]), limit: 1 };
    const release = () => {
      const awaited = row.awaited;
      row.awaited = undefined;
      for (const f of awaited ?? []) f();
    };
    if (here) {
      const awaited = (row.awaited ??= []);
      awaited.push(here);
      if (awaited.length === 1) void this.fetch(question).then(release, release);
    }
    if (row.asking) return;
    const hear = (answer: Answer<any>) => {
      if (answer.rows.length > 0 || answer.status === "ready" || answer.status === "denied" || answer.status === "faulty") release();
    };
    const asked = this.ask(question, hear);
    if (row.held) row.asking = asked.stop;
    else asked.stop();
  }

  #touch(window: Win): void {
    window.changed = true;
    window.state = undefined;
    this.#later();
  }

  #state(window: Win): State<any> {
    if (window.state) return window.state;
    const held = window.held;
    const rows = window.keys.map((key, i) => this.#view(held[i], window.schema, key));
    let status: Status = "ready";
    for (const page of window.pages) {
      if (page.open) {
        status = "loading";
        break;
      } else if (!page.settled) status = "stale";
    }
    if (window.pages.length === 0) status = "loading";
    if (window.denied) status = "denied";
    const first = window.pages[0], last = window.pages[window.pages.length - 1];
    const made: State<any> = Object.freeze({
      rows: Object.freeze(rows),
      status,
      before: first ? first.before : 0,
      after: last ? last.after : 0,
    });
    window.state = made;
    return made;
  }

  #publish(window: Win): void {
    window.changed = false;
    const state = window.bare ? (undefined as unknown as State<any>) : this.#state(window);
    for (const f of [...window.observers]) {
      if (window.changed) return;
      if (window.observers.has(f)) this.#hand(f, state);
    }
  }

  #view(row: Stored, schema: Table, key: string): Row<any> {
    const view = row.views?.get(schema);
    const order = codec.fromU64(key, 16);
    if (view && view.order === order) return view;
    const made: Record<string, unknown> = { id: hexOf(row), order };
    for (const name in schema) {
      const c = schema[name];
      if (c.who) {
        const v = whose(row, c.slot, c.who === "all");
        if (v !== undefined) made[name] = v;
      } else if (c.text) {
        made[name] = this.readText(row, c.slot);
      } else {
        const cell = latest(row, c.slot);
        if (cell !== undefined) {
          let value: unknown;
          try {
            value = c.decode(bodyOf(cell));
          } catch {
            value = undefined;
          }
          if (value !== undefined) made[name] = value;
        }
      }
    }
    Object.freeze(made);
    (row.views ??= new Map()).set(schema, made as Row<any>);
    return made as Row<any>;
  }

  readText(row: Stored, slot: number): string {
    const t = row.texts?.get(slot);
    if (t) return text.read(t);
    const v = slotOf(row, slot);
    if (v === undefined) return "";
    if (typeof v === "string" && v.charCodeAt(0) === VALUE) return fromUtf8.decode(bodyOf(v));
    return text.read(this.#text(row, slot));
  }

  #row(id: string): Stored {
    let row = this.#rows.get(id);
    if (!row) this.#rows.set(id, (row = newRow(id)));
    return row;
  }

  #saying(): boolean {
    for (const page of this.#pages.values()) if (page.stale) return true;
    for (const a of this.#asked.values()) if (a.said) return true;
    return false;
  }

  #onCells(r: codec.Reader): void {
    const touched = new Set<Stored>();
    try {
      this.#readCells(r, touched);
    } catch (e) {
      this.#forgetHeard();
      throw e;
    } finally {
      this.#placeAll(touched);
    }
  }

  #readCells(r: codec.Reader, touched: Set<Stored>): void {
    codec.varint(r);
    const buf = r.buf, len = r.len;
    let pos = r.pos;
    const rows = this.#rows;
    const saying = this.#saying();
    let id = "";
    let row: Stored | undefined;
    let last: Stored | undefined;
    while (pos < len) {
      const tag = buf[pos++];
      if (tag < 128) {
        if (pos + 16 > len) throw new codec.Malformed();
        id = codec.binary(buf, pos, pos + 16);
        pos += 16;
        row = rows.get(id);
      } else if (id === "") {
        throw new codec.Malformed();
      }
      if (pos + 17 > len) throw new codec.Malformed();
      const slot = buf[pos];
      const at = pos + 1;
      r.pos = at + 16;
      const size = codec.varint(r);
      pos = r.pos;
      if (pos + size > len) throw new codec.Malformed();
      const kind = tag % 64;
      if (
        kind === VALUE || kind === PIECE
          ? slot < 16
          : kind === PLACE
            ? slot < 1 || slot > 15 || size < 24
            : kind === GRAVE
              ? slot !== 0
              : kind !== BUNDLE || slot < 16 || size < 4 || 4 + (((buf[pos] << 24) | (buf[pos + 1] << 16) | (buf[pos + 2] << 8) | buf[pos + 3]) >>> 0) * 16 > size
      )
        throw new codec.Malformed();
      if (!(tag & 64) && row !== undefined && !row.dead) {
        const v = slotOf(row, slot);
        if (v !== undefined) {
          const stamp = codec.binary(buf, at, at + 16);
          const held = typeof v === "string" ? (cmp16(v, 1, stamp, 0) === 0 ? v : undefined) : v.get(stamp);
          const fine = size <= MAX_CELL && (tag % 64 !== PLACE || placeFine(buf, pos, size, id));
          if (fine && held !== undefined && held.charCodeAt(0) === tag % 64 && (tag % 64 !== BUNDLE || held.length === 17 + size)) {
            if (tag % 64 !== BUNDLE || sameBody(held, buf, pos, size)) {
              pos += size;
              if (row !== last) touched.add((last = row));
              if (saying) this.#said(id, stamp);
              continue;
            }
          }
        }
      }
      if (scratch.length < 17 + size) scratch = new Uint8Array(Math.max(scratch.length * 2, 17 + size));
      scratch[0] = tag % 64;
      scratch.set(buf.subarray(at, at + 16), 1);
      scratch.set(buf.subarray(pos, pos + size), 17);
      const c = codec.binary(scratch, 0, 17 + size);
      const from = pos;
      pos += size;
      let author: Device | undefined;
      if (tag & 64) {
        r.pos = pos;
        author = this.#authors.get(codec.varint(r));
        pos = r.pos;
      }
      if (!shaped(id, slot, c)) continue;
      if (row === undefined) rows.set(id, (row = newRow(id)));
      if (row !== last) touched.add((last = row));
      if ((tag % 64 === PIECE || tag % 64 === BUNDLE) && size > SLAB / 4 && this.#heardBytes + size <= HEARD_MOST) {
        this.#heardBodies.set(c, buf.slice(from, from + size));
        this.#heardBytes += size;
      }
      const time = u32At(c, 1) * 65536 + ((c.charCodeAt(5) << 8) | c.charCodeAt(6));
      const n = (c.charCodeAt(7) << 8) | c.charCodeAt(8);
      if (time > row.topMs || (time === row.topMs && n > row.topN)) (row.topMs = time), (row.topN = n);
      if (saying) this.#said(id, c.slice(1, 17));
      if (author === undefined && !row.dead && !row.texts && tag % 64 !== GRAVE && slotOf(row, slot) === undefined) {
        setSlot(row, slot, c);
        row.version = ++versions;
        row.views = undefined;
      } else {
        this.#accept(row, slot, c, author);
      }
    }
    r.pos = pos;
  }

  #acked(id: string, stamp: string): void {
    for (const page of this.#pages.values()) if (page.stale?.has(id)) addTo((page.acked ??= new Map()), id, stamp);
    for (const a of this.#asked.values()) if (a.said?.has(id)) addTo((a.acked ??= new Map()), id, stamp);
  }

  #said(id: string, stamp: string): void {
    for (const page of this.#pages.values()) page.stale?.get(id)?.add(stamp);
    for (const a of this.#asked.values()) a.said?.get(id)?.add(stamp);
  }

  #accept(row: Stored, slot: number, c: Held, author?: Device): boolean {
    const stamp = stampOf(c);
    const v = slotOf(row, slot);
    const held = typeof v === "string" ? (cmp16(v, 1, c, 1) === 0 ? v : undefined) : v?.get(stamp);
    if (!merge(row, slot, c, author)) {
      if (held !== undefined && author) {
        const authors = (row.authors ??= new Map());
        const was = authors.get(String.fromCharCode(slot) + stamp);
        if (!was || was.subject !== author.subject) unview(row);
        authors.set(String.fromCharCode(slot) + stamp, author);
      }
      if (held !== undefined && held.charCodeAt(0) === BUNDLE && c.charCodeAt(0) === BUNDLE && held !== c && held.slice(17) !== c.slice(17)) {
        const less = held.slice(0, 17) + c.slice(17);
        if (typeof v === "string") setSlot(row, slot, less);
        else v!.set(stamp, less);
        this.#rebuild(row, slot);
      }
      return false;
    }
    const kind = c.charCodeAt(0);
    const t = row.texts?.get(slot);
    if (held !== undefined) this.#rebuild(row, slot);
    else if (t && kind >= VALUE) {
      if (text.apply(t, kind, stamp, textBody(c, this.#heardBodies)) === "rebuild") this.#rebuild(row, slot);
    }
    unview(row);
    return true;
  }

  #text(row: Stored, slot: number): text.Text {
    let t = row.texts?.get(slot);
    if (!t) {
      t = text.create();
      (row.texts ??= new Map()).set(slot, t);
      const v = slotOf(row, slot);
      const sorted = typeof v === "string" ? [v] : v === undefined ? [] : [...v.values()].sort((a, b) => cmp16(a, 1, b, 1));
      for (const c of sorted) text.apply(t, kindOf(c), stampOf(c), textBody(c, this.#heardBodies));
    }
    return t;
  }

  #rebuild(row: Stored, slot: number): void {
    const old = row.texts?.get(slot);
    if (old && old.open !== "") this.#seal(row, slot);
    if (row.texts) {
      row.texts.delete(slot);
      if (row.texts.size === 0) row.texts = undefined;
    }
    if (row.lives) {
      row.lives.delete(slot);
      if (row.lives.size === 0) row.lives = undefined;
    }
    unview(row);
  }

  #place(row: Stored, told = false): void {
    if (!told) this.#follow(row);
    let left = false;
    for (const window of this.#windows.values()) {
      if (window.pages.length === 0) continue;
      const want = wanted(row, window.pages[0].lo, window.pages[window.pages.length - 1].hi);
      const keys = window.keys;
      const was = window.at.get(row);
      let have: number | undefined = was !== undefined ? this.#find(window, was) - 1 : undefined;
      const queued = this.#bulk?.get(window);
      if (have !== undefined && keys[have] !== was && queued) {
        if (want !== undefined) {
          window.at.set(row, want);
          continue;
        }
        queued.splice(queued.indexOf(row), 1);
        window.at.delete(row);
        row.pages--;
        left = true;
        continue;
      }
      if (have !== undefined && (want === undefined || keys[have] !== want)) {
        keys.splice(have, 1);
        window.held.splice(have, 1);
        window.at.delete(row);
        row.pages--;
        left = true;
        this.#touch(window);
        have = undefined;
      }
      if (want !== undefined && have === undefined) {
        const bulk = this.#bulk;
        if (bulk) {
          let add = bulk.get(window);
          if (!add) bulk.set(window, (add = []));
          add.push(row);
        } else {
          const at = this.#find(window, want) - 1;
          keys.splice(at, 0, want);
          window.held.splice(at, 0, row);
        }
        window.at.set(row, want);
        row.pages++;
        if (window.state || !window.changed) this.#touch(window);
      } else if (want !== undefined && (window.state || !window.changed)) {
        this.#touch(window);
      }
    }
    if (left && row.pages === 0 && !row.asking && !row.dead) this.#keep(row);
    this.#touchAsked(row);
    if (row.pages <= 0 && !row.held && (row.dead || !this.#isPending(row.id))) {
      if (this.#asked.size > 0 && !row.dead) this.#loose.add(row.id);
      else this.#rows.delete(row.id);
    }
  }

  #placeAll(rows: Set<Stored>): void {
    if (this.#bulk) {
      for (const row of rows) this.#place(row);
      return;
    }
    for (const row of rows) this.#follow(row);
    if (rows.size <= 64) {
      for (const row of rows) this.#place(row, true);
      return;
    }
    this.#bulk = new Map();
    for (const row of rows) this.#place(row, true);
    this.#mergeBulk();
  }

  #mergeBulk(): void {
    const bulk = this.#bulk!;
    this.#bulk = undefined;
    for (const [window, add] of bulk) {
      const at = window.at;
      let keys = add.map((row) => at.get(row)!);
      let placed = add;
      let sorted = true;
      for (let i = 1; i < keys.length && sorted; i++) sorted = keys[i - 1] < keys[i];
      if (!sorted) {
        const order = keys.map((_, i) => i).sort((x, y) => (keys[x] < keys[y] ? -1 : 1));
        placed = order.map((i) => add[i]);
        keys = order.map((i) => keys[i]);
      }
      const oldKeys = window.keys, oldHeld = window.held;
      const n = oldKeys.length, m = keys.length;
      if (n === 0 || (m > 0 && oldKeys[n - 1] < keys[0])) {
        for (let j = 0; j < m; j++) {
          oldKeys.push(keys[j]);
          oldHeld.push(placed[j]);
        }
      } else {
        const outKeys: string[] = new Array(n + m), outHeld: Stored[] = new Array(n + m);
        let i = 0, j = 0, k = 0;
        while (i < n || j < m) {
          if (i < n && (j >= m || oldKeys[i] < keys[j])) (outKeys[k] = oldKeys[i]), (outHeld[k++] = oldHeld[i++]);
          else (outKeys[k] = keys[j]), (outHeld[k++] = placed[j++]);
        }
        window.keys = outKeys;
        window.held = outHeld;
      }
    }
  }

  ask<T extends Table>(question: ask.Question & { table: T }, observer: (answer: Answer<T>) => void): Asking {
    ask.write(question, () => ZERO16);
    const a = this.#newAsked(question, observer as (answer: Answer<any>) => void);
    this.#asked.set(a.id, a);
    if (this.#ready) this.#ask(a);
    this.#hand(observer, this.#answer(a) as Answer<T>);
    return Object.freeze({
      move: (offset: number, limit?: number) => {
        const q = { ...a.question, offset, limit: limit ?? a.question.limit };
        if (this.#ready && !a.stopped) this.#ask(a, q);
        else ask.write(q, () => ZERO16), (a.question = q);
      },
      stop: () => {
        if (a.stopped) return;
        a.stopped = true;
        if (!this.#ready) this.#unasked(a);
        else {
          const w = codec.writer();
          codec.putVarint(w, a.id);
          this.#frame(UNASK, w);
        }
      },
    });
  }

  fetch<T extends Table>(question: ask.Question & { table: T }): Promise<Answer<T>> {
    ask.write(question, () => ZERO16);
    return new Promise((resolve) => {
      const a = this.#newAsked(question, () => {});
      a.once = resolve as (answer: Answer<any>) => void;
      this.#asked.set(a.id, a);
      if (this.#closed) this.#fetched(a);
      else if (this.#ready) this.#ask(a);
    });
  }

  #newAsked(question: ask.Question, observer: (answer: Answer<any>) => void): Asked {
    return {
      id: ++this.#nextAsk,
      question,
      schema: question.table as Table,
      totalsOf: [],
      observer,
      ids: [],
      shown: new Set(),
      stopped: false,
      status: "loading",
      progress: 0,
      total: 0,
      first: 0,
      totals: Object.freeze({}),
      changed: false,
    };
  }

  #ask(a: Asked, q = a.question, again = false): void {
    let may = this.#scopes.has(q.scope);
    let said: [Uint8Array, ask.Told[]];
    try {
      said = ask.write(q, (scope, name) => {
        if (this.#scopes.has(scope)) return this.tag(scope, name);
        may = false;
        return ZERO16;
      });
    } catch (e) {
      if (!again) throw e;
      a.status = "faulty";
      this.#show(a, []);
      this.#touchAnswer(a);
      this.#fetched(a);
      return;
    }
    a.question = q;
    const [body, totals] = said;
    if (!may) {
      a.status = "denied";
      this.#show(a, []);
      this.#touchAnswer(a);
      this.#fetched(a);
      return;
    }
    a.totalsOf = totals;
    const w = codec.writer();
    codec.putVarint(w, a.id);
    codec.put(w, body);
    this.#frame(a.once ? FETCH : ASK, w);
  }

  #onAnswer(r: codec.Reader): void {
    const a = this.#asked.get(codec.varint(r));
    if (!a) return;
    const flags = codec.u8(r);
    if (flags & 16) {
      this.#unasked(a);
      return;
    } else if (flags & 14) {
      if (flags & 8) {
        a.status = "indexing";
        a.progress = codec.u8(r) / 100;
      } else {
        a.status = flags & 2 ? "denied" : "faulty";
        this.#show(a, []);
      }
      this.#touchAnswer(a);
      if (a.status !== "indexing") this.#fetched(a);
      return;
    }
    a.status = flags & 1 ? "ready" : "stale";
    a.progress = 1;
    a.total = codec.varint(r);
    a.first = codec.varint(r);
    const ids: string[] = [];
    for (let n = codec.varint(r); n > 0; n--) ids.push(codec.takeBinary(r, 16));
    const again = a.said, acked = a.acked;
    a.said = a.acked = undefined;
    this.#show(a, ids);
    for (const id of ids) {
      const row = this.#rows.get(id);
      const said = again?.get(id);
      if (said && said.size > 0 && row) this.#prune(row, said, acked?.get(id));
    }
    this.#sweep();
    const totals: Record<string, unknown> = {};
    for (let i = 0, m = codec.varint(r); i < m; i++) {
      const some = codec.u8(r) !== 0;
      const number = codec.f64(r);
      const of = a.totalsOf[i];
      const facets: { readonly value: unknown; readonly count: number }[] = [];
      for (let k = codec.varint(r); k > 0; k--) {
        const count = codec.varint(r);
        const raw = codec.bytes(r);
        facets.push(Object.freeze({ value: of ? of.read(raw) : raw.slice(), count }));
      }
      let out: unknown = some ? number : undefined;
      if (of?.facet) out = Object.freeze(facets);
      else if (facets.length > 0) out = facets[0].value;
      if (of) totals[of.name] = out;
    }
    a.totals = Object.freeze(totals);
    this.#touchAnswer(a);
    this.#fetched(a);
  }

  #fetched(a: Asked): void {
    const once = a.once;
    if (once) {
      a.once = undefined;
      a.stopped = true;
      const answer = this.#answer(a);
      this.#unasked(a);
      once(answer);
    }
  }

  #show(a: Asked, ids: string[]): void {
    const old = a.ids;
    a.ids = ids;
    a.shown = new Set(ids);
    for (const id of ids) this.#row(id).pages++;
    for (const id of old) {
      const row = this.#rows.get(id);
      if (row) this.#release(row);
    }
  }

  #unasked(a: Asked): void {
    this.#asked.delete(a.id);
    this.#show(a, []);
    this.#sweep();
  }

  #sweep(): void {
    for (const id of this.#loose) {
      const row = this.#rows.get(id);
      if (row && row.pages <= 0 && !row.held && !this.#isPending(id)) this.#rows.delete(id);
    }
    this.#loose.clear();
  }

  #touchAnswer(a: Asked): void {
    a.changed = true;
    a.answer = undefined;
    this.#later();
  }

  #touchAsked(row: Stored): void {
    for (const a of this.#asked.values()) if (!a.changed && a.shown.has(row.id)) this.#touchAnswer(a);
  }

  #answer(a: Asked): Answer<any> {
    if (a.answer) return a.answer;
    const rows: Row<any>[] = [];
    for (const id of a.ids) {
      const row = this.#rows.get(id);
      if (row && !row.dead) {
        let key = ZERO40;
        for (let slot = 1; slot <= 15; slot++) {
          const v = slotOf(row, slot);
          const c = typeof v === "string" ? v : v?.values().next().value;
          if (c !== undefined) {
            key = placeKey(c, id);
            break;
          }
        }
        rows.push(this.#view(row, a.schema, key));
      }
    }
    const made: Answer<any> = Object.freeze({
      rows: Object.freeze(rows),
      status: a.status,
      progress: a.progress,
      total: a.total,
      first: a.first,
      totals: a.totals,
    });
    a.answer = made;
    return made;
  }

  #onLive(r: codec.Reader): void {
    const id = codec.takeBinary(r, 16);
    const slot = codec.u8(r);
    const piece = codec.takeBinary(r, 8);
    const offset = codec.varint(r);
    codec.take(r, 16);
    const row = this.#rows.get(id);
    if (!row || row.dead) return;
    const t = this.#text(row, slot);
    if (text.live(t, piece, offset, codec.rest(r).slice()) === "changed") {
      unview(row);
      this.#place(row);
      const lives = (row.lives ??= new Map());
      if (!lives.has(slot)) this.#expire(row, slot);
      lives.set(slot, this.#host.now());
    }
  }

  #expire(row: Stored, slot: number): void {
    this.#after(LIVE_MS, () => {
      const last = row.lives?.get(slot);
      const t = row.texts?.get(slot);
      if (last === undefined || !t) return;
      if (!text.provisional(t)) {
        row.lives!.delete(slot);
        if (row.lives!.size === 0) row.lives = undefined;
      }
      else if (this.#host.now() - last >= LIVE_MS) {
        this.#rebuild(row, slot);
        this.#place(row);
      } else {
        this.#expire(row, slot);
      }
    });
  }

  #sendLive(row: Stored): void {
    const dirty = row.dirty;
    row.dirty = undefined;
    for (const slot of dirty ?? []) {
      const t = row.texts?.get(slot);
      if (t && t.open !== "") {
        const [piece, offset, bytes] = text.flush(t);
        if (bytes.length > 0 && this.#ready) {
          const w = codec.writer();
          codec.putBinary(w, row.id);
          codec.putU8(w, slot);
          codec.putBinary(w, piece);
          codec.putVarint(w, offset);
          codec.putBinary(w, ZERO16);
          codec.put(w, bytes);
          this.#frame(LIVE, w);
        }
        if (t.size >= PIECE_BYTES) this.#sealShown(row, slot);
      }
    }
  }

  me(): Device | undefined {
    return this.#authors.get(0);
  }

  #mine(scope: number): Device | undefined {
    const s = this.#scopes.get(scope);
    return s && s.rights & 128 ? this.#authors.get(0) : undefined;
  }

  #sealShown(row: Stored, slot: number): void {
    if (this.#seal(row, slot)) this.#place(row);
  }

  #seal(row: Stored, slot: number): boolean {
    const t = row.texts?.get(slot);
    if (!t || t.open === "") return false;
    const stamp = this.#stamp(undefined, row);
    const body = text.close(t, stamp);
    if (body) {
      merge(row, slot, cellOf(PIECE, stamp, body), this.#mine(codec.u32Of(row.id)));
      unview(row);
      this.#sendCells([{ row: row.id, slot, kind: PIECE, stamp, body }]);
      return true;
    }
    return false;
  }

  text(id: string, col: Column<string>): Editor {
    if (!col.text) throw new Error("not a text column");
    const slot = col.slot;
    if (!Number.isInteger(slot) || slot < 16 || slot > 255) throw new RangeError("data slots are 16 to 255");
    const bin = rowId(id);
    const scope = codec.u32Of(bin);
    const was = this.#rows.get(bin);
    let early: (() => void)[] | undefined = was === undefined || was.pages === 0 || (was.awaited !== undefined && was.awaited.length > 0) ? [] : undefined;
    const row = this.#row(bin);
    const holding = (row.held ??= new Map());
    holding.set(slot, (holding.get(slot) ?? 0) + 1);
    let closed = false, ended = false;
    let sealed: Promise<void> | undefined;
    const refused = (): Promise<void> | undefined => {
      const e = this.#refusedTexts.get(bin + "/" + slot);
      return e && Promise.reject(e);
    };
    let applied: Promise<void> | undefined, apply = () => {};
    if (early) this.#early.add((applied = new Promise<void>((done) => (apply = done))));
    const fresh = () => codec.binary(this.#host.random(8));
    const edited = () => {
      (row.dirty ??= new Set()).add(slot);
      this.#typing.add(row);
      unview(row);
      this.#place(row);
      this.#later();
    };
    let timer: (() => void) | undefined;
    const schedule = () => {
      if (!timer) {
        timer = this.#after(PIECE_MS, () => {
          timer = undefined;
          this.#sealShown(row, slot);
        });
      }
    };
    const edit = (f: (t: text.Text) => void) => {
      if (closed || row.dead) throw new Error("the text is closed");
      this.#mayWrite(bin, scope);
      if (early) {
        early.push(() => f(this.#text(row, slot)));
        return;
      }
      f(this.#text(row, slot));
      edited();
      schedule();
    };
    const finish = () => {
      if (ended || early) return;
      ended = true;
      timer?.();
      timer = undefined;
      this.#seal(row, slot);
      const holding = row.held!;
      const n = holding.get(slot)! - 1;
      if (n === 0) holding.delete(slot);
      else holding.set(slot, n);
      if (holding.size === 0) row.held = undefined;
      const asking = row.asking;
      if (asking && !row.held) {
        row.asking = undefined;
        asking();
      }
      this.#place(row);
    };
    this.#keep(row, () => {
      const todo = early;
      early = undefined;
      try {
        if (todo && todo.length > 0 && !row.dead) {
          let made = false;
          for (const f of todo) {
            try {
              f();
              made = true;
            } catch (e) {
              if (!(e instanceof RangeError)) throw e;
            }
          }
          if (made) edited(), schedule();
        }
      } finally {
        if (closed) finish();
        if (applied) this.#early.delete(applied), apply();
      }
    });
    const at = (t: text.Text, index: number) => codec.utf8Offset(text.content(t), index);
    const place = (n: number) => {
      if (!Number.isSafeInteger(n) || n < 0) throw new RangeError("no such position");
    };
    const type = (t: text.Text, from: number, bytes: Uint8Array) => {
      for (let k = 0; k < bytes.length; ) {
        let n = bytes.length - k;
        const room = PIECE_MOST - INSERT_MOST - t.size;
        if (n > room) {
          n = room > 0 ? room : 0;
          for (let back = 0; back < 3 && n > 0 && (bytes[k + n] & 0xc0) === 0x80; back++) n--;
          if (n === 0) {
            this.#seal(row, slot);
            continue;
          }
        }
        text.insert(t, from + k, bytes.subarray(k, k + n), fresh);
        k += n;
      }
    };
    return Object.freeze({
      read: () => text.read(this.#text(row, slot)),
      insert: (index: number, s: string) => {
        place(index);
        edit((t) => type(t, at(t, index), utf8.encode(s)));
      },
      append: (s: string) => edit((t) => type(t, text.len(t), utf8.encode(s))),
      delete: (index: number, count: number) => {
        place(index);
        place(count);
        edit((t) => {
          const from = at(t, index);
          let left = at(t, index + count) - from;
          while ((left = text.erase(t, from, left, fresh, PIECE_MOST)) > 0) this.#seal(row, slot);
        });
      },
      commit: () => {
        if (early) return handled(applied!.then(() => (this.#sealShown(row, slot), refused() ?? this.#barrier())));
        this.#sealShown(row, slot);
        return handled(refused() ?? this.#barrier());
      },
      close: () => {
        if (!closed) {
          closed = true;
          finish();
        }
        return (sealed ??= handled(early ? applied!.then(() => refused() ?? this.#barrier()) : (refused() ?? this.#barrier())));
      },
    });
  }

  follow(f: (id: string) => void): () => void {
    return this.followRows((row) => f(hexOf(row)));
  }

  followRows(f: (row: Stored) => void): () => void {
    const own: Follower = { f, on: true };
    this.#followers = [...this.#followers, own];
    return () => {
      own.on = false;
      this.#followers = this.#followers.filter((x) => x !== own);
    };
  }

  #follow(row: Stored): void {
    for (const x of this.#followers) if (x.on && !this.#closed) this.#hand(x.f, row);
  }

  held(id: string): Stored | undefined {
    return this.#rows.get(rowId(id));
  }

  heldRow(id: string): Stored | undefined {
    return this.#rows.get(id);
  }

  takenBack(id: string, had = false): boolean {
    return had ? this.#takenBack.delete(id) : this.#takenBack.has(id);
  }

  heldText(id: string, slot: number): text.Text | undefined {
    const row = this.held(id);
    return row ? this.#text(row, slot) : undefined;
  }

  textOf(row: Stored, slot: number): text.Text {
    return this.#text(row, slot);
  }

  scopeKey(scope: number): Uint8Array | undefined {
    return this.#scopes.get(scope)?.key;
  }

  static internals(c: Client): {
    rows: ReadonlyMap<string, Stored>;
    asked: ReadonlyMap<number, unknown>;
    windows: ReadonlyMap<string, unknown>;
    pages: ReadonlyMap<number, unknown>;
    heardBytes: number;
  } {
    return { rows: c.#rows, asked: c.#asked, windows: c.#windows, pages: c.#pages, heardBytes: c.#heardBytes };
  }

  #heard(stamp: string): void {
    const [ms, n] = codec.clock(stamp);
    this.#tick(ms, n, Math.floor(this.#host.now()) + LEAD_MS);
  }

  #tick(ms: number, n: number, most: number): void {
    if (ms > most) (ms = most), (n = 0);
    if (ms > this.#clockMs || (ms === this.#clockMs && n > this.#clockN)) (this.#clockMs = ms), (this.#clockN = n);
  }

  #stamp(now?: number, row?: Stored): string {
    const ms = now ?? Math.floor(this.#host.now());
    if (ms > this.#clockMs) (this.#clockMs = ms), (this.#clockN = 0);
    else if (this.#clockN < 65535) this.#clockN++;
    else (this.#clockMs++, (this.#clockN = 0));
    let at = this.#clockMs, n = this.#clockN;
    if (row) {
      let floorMs = row.topMs, floorN = row.topN + 1;
      if (floorN > 65535) floorMs++, (floorN = 0);
      const born = codec.u32Of(row.id, 4) * 1000;
      if (born > floorMs) (floorMs = born), (floorN = 0);
      const [scopeMs, scopeN] = this.#floor(codec.u32Of(row.id), ms);
      if (scopeMs > floorMs || (scopeMs === floorMs && scopeN > floorN)) (floorMs = scopeMs), (floorN = scopeN);
      if (floorMs > at || (floorMs === at && floorN > n)) (at = floorMs), (n = floorN);
      (row.topMs = at), (row.topN = n);
    }
    return stampTime(at, n) + codec.binary(this.#host.random(8));
  }

  #floor(scope: number, now: number): [ms: number, n: number] {
    const s = this.#scopes.get(scope);
    return s && (s.floorMs || s.floorN) && s.floorMs <= now + SKEW_MS ? [s.floorMs, s.floorN] : [0, 0];
  }

  #born(scope: number, now: number): number {
    const [ms, n] = this.#floor(scope, now);
    const born = Math.floor(this.#clockMs / 1000);
    return ms || n ? Math.max(born, Math.floor((n > 0 ? ms : ms - 1) / 1000) + 1) : born;
  }

  #mayWrite(bin: string, scope: number, may = false): void {
    if (codec.u32Of(bin) !== scope) throw new RangeError("that row is of another scope");
    if (!may && this.#ready && !this.may(scope, "write")) throw new Error("this client may not write there");
    const born = codec.u32Of(bin, 4) * 1000;
    if (born > Math.floor(this.#host.now()) + LEAP_MS) throw new RangeError("that row was made later than any clock may yet say");
  }

  #sendCells(cells: Written[], done?: () => void, fail?: (e: Error) => void): void {
    const scope = codec.u32Of(cells[0].row);
    const w = codec.writer();
    let last = "";
    const rows: string[] = [];
    const texts: string[] = [];
    for (const c of cells) {
      if (c.kind === PIECE) texts.push(c.row + "/" + c.slot);
      const again = c.row === last;
      if (!again) rows.push(c.row);
      codec.putU8(w, c.kind + (again ? 128 : 0));
      if (!again) codec.putBinary(w, c.row);
      codec.putU8(w, c.slot);
      codec.putBinary(w, c.stamp);
      codec.putBytes(w, c.body);
      last = c.row;
    }
    const body = codec.written(w).slice();
    if (this.#ready && !this.may(scope, "write")) {
      const e = new Error("this client may no longer write there: what it wrote there is not delivered");
      this.#owed = worse(this.#owed, e);
      this.#neverDelivered = worse(this.#neverDelivered, e);
      for (const t of texts) this.#refusedTexts.set(t, worse(this.#refusedTexts.get(t), e));
      this.#unwrite(scope, body);
      fail?.(e);
      return;
    }
    for (const id of rows) this.#unacked.set(id, (this.#unacked.get(id) ?? 0) + 1);
    const seq = ++this.#seq;
    this.#pending.push({ seq, scope, body, rows, cells: cells.length, texts, done: done ?? (() => {}), fail: fail ?? (() => {}) });
    if (this.#ready) {
      const framed = codec.writer();
      codec.putVarint(framed, seq);
      codec.put(framed, body);
      this.#frame(CELLS, framed);
      this.#framed = seq;
    }
  }

  #onAck(r: codec.Reader): void {
    const seq = codec.varint(r);
    let refused: Set<number> | undefined;
    while (r.pos < r.len) (refused ??= new Set()).add(codec.varint(r));
    let refetching = false;
    for (const page of this.#pages.values()) refetching ||= page.stale !== undefined;
    for (const a of this.#asked.values()) refetching ||= a.said !== undefined;
    while (this.#pending.length > 0 && this.#pending[0].seq <= seq) {
      const p = this.#pending[0];
      if (refused?.has(p.seq)) {
        this.#fail(p, noLongerWrites());
        continue;
      }
      this.#pending.shift();
      if (refetching) written(p.body, (id, _kind, _slot, stamp) => this.#acked(id, stamp));
      this.#settle(p);
      p.done();
    }
    if (this.#barriers.length > 0) this.#unbar();
  }

  #unwrite(scope: number, body: Uint8Array): void {
    const touched = new Set<Stored>(), ids = new Set<string>();
    written(body, (id, kind, slot, stamp) => {
      ids.add(id);
      this.#takenBack.add(id);
      const row = this.#rows.get(id);
      if (!row) return;
      touched.add(row);
      if (kind === GRAVE) {
        row.dead = false;
        return;
      }
      const v = slotOf(row, slot);
      if (typeof v === "string") {
        if (stampOf(v) !== stamp) return;
        setSlot(row, slot, undefined);
      } else if (!v?.delete(stamp)) return;
      else compact(row, slot);
      forgetAuthor(row, slot, stamp);
      if (row.texts?.has(slot)) this.#rebuild(row, slot);
    });
    for (const q of this.#pending) {
      const mine = this.#mine(q.scope);
      written(q.body, (id, kind, slot, stamp, body) => {
        if (!ids.has(id)) return;
        const row = this.#rows.get(id) ?? this.#row(id);
        touched.add(row);
        this.#accept(row, slot, cellOf(kind, stamp, body), mine);
      });
    }
    for (const row of touched) unview(row), this.#place(row);
    this.#resync.add(scope);
    this.#later();
  }

  #resynced(): void {
    if (!this.#ready || this.#closed) return this.#resync.clear();
    for (const scope of this.#resync) {
      for (const window of this.#windows.values()) {
        if (window.scope !== scope || window.denied) continue;
        if (window.pages.length === 0) this.#open(window);
        else for (const page of window.pages) this.#watch(page);
      }
      const again = [...this.#asked.values()].filter((a) => !a.stopped && a.question.scope === scope);
      for (const a of again) {
        const said: Said = new Map();
        for (const id of a.ids) said.set(id, new Set());
        a.said = said;
        a.acked = undefined;
        const w = codec.writer();
        codec.putVarint(w, a.id);
        this.#frame(UNASK, w);
        this.#asked.delete(a.id);
      }
      for (const a of again) {
        a.id = ++this.#nextAsk;
        this.#asked.set(a.id, a);
        this.#ask(a, a.question, true);
      }
    }
    this.#resync.clear();
  }

  #settle(p: Pending): void {
    for (const id of p.rows) {
      const n = this.#unacked.get(id)! - 1;
      if (n > 0) this.#unacked.set(id, n);
      else this.#unacked.delete(id);
      const row = this.#rows.get(id);
      if (n === 0 && row && row.pages === 0 && !row.held) this.#rows.delete(id);
    }
  }

  write(scope: number, f: (change: Change) => void, options: { signal?: AbortSignal } = {}): Promise<void> {
    if (this.#closed) throw new Error("this client is closed: it writes nothing more");
    const s = this.#scopes.get(scope);
    if (!s || !(s.rights & 2)) throw new Error("this client may not write there");
    const cells: Written[] = [];
    const fresh = new Set<string>();
    const rows = new Set<string>();
    const before = new Map<
      string,
      { existed: boolean; slots: (number | Cells | undefined)[]; authors: Map<string, Device> | undefined; dead: boolean; texts: Set<number>; sealed: boolean }
    >();
    const mine = this.#mine(scope);
    const now = Math.floor(this.#host.now());
    const touch = (id: string, slot: number): Stored => {
      let was = before.get(id);
      if (!was && !fresh.has(id)) this.#mayWrite(id, scope, true);
      const existed = this.#rows.get(id);
      const row = existed ?? this.#row(id);
      if (!was) {
        let sealed = false;
        if (row.texts) for (const [s, t] of row.texts) if (t.open && this.#seal(row, s)) sealed = true;
        const slots = row.slots.map((v) => (v instanceof Map ? new Map(v) : v));
        const authors = row.authors ? new Map(row.authors) : undefined;
        before.set(id, (was = { existed: existed !== undefined, slots, authors, dead: row.dead, texts: new Set(), sealed }));
      }
      was.texts.add(slot);
      return row;
    };
    const undo = () => {
      const back = new Set<Stored>();
      for (const [id, was] of before) {
        const row = this.#rows.get(id);
        if (!row) continue;
        row.slots = was.slots;
        row.authors = was.authors;
        row.dead = was.dead;
        for (const slot of was.texts) {
          row.texts?.delete(slot);
          row.lives?.delete(slot);
        }
        if (row.texts?.size === 0) row.texts = undefined;
        if (row.lives?.size === 0) row.lives = undefined;
        unview(row);
        if (!was.existed && row.pages === 0 && !row.held && !this.#isPending(id)) this.#rows.delete(id);
        else if (was.sealed) back.add(row);
      }
      this.#placeAll(back);
    };
    const put = (row: string, slot: number, kind: number, body: Uint8Array) => {
      if (body.length > MAX_OPEN) throw new RangeError("a value may be 1 MiB at most, less 192 bytes");
      const stored = touch(row, slot);
      const stamp = this.#stamp(now, stored);
      rows.add(row);
      cells.push({ row, slot, kind, stamp, body });
      this.#accept(stored, slot, cellOf(kind, stamp, body), mine);
    };
    const set = (bin: string, schema: Table, values: Record<string, unknown>) => {
      for (const name in values) {
        const value = values[name];
        const c = schema[name];
        if (!c || c.who) throw new Error(`no column ${name} to write`);
        if (!(Number.isInteger(c.slot) && c.slot >= 16 && c.slot <= 255)) throw new RangeError(`no value goes in slot ${c.slot}`);
        if (value === undefined) continue;
        const row = this.#rows.get(bin);
        if (value !== "" || !c.text || (row && slotOf(row, c.slot) !== undefined) || !fresh.has(bin)) put(bin, c.slot, VALUE, c.encode(value));
      }
    };
    const place = (bin: string, list: string, order: number, slot?: number) => {
      if (!Number.isSafeInteger(order) || order < 0) throw new RangeError("an order is a whole number from 0 to 2^53");
      if (slot !== undefined && (!Number.isInteger(slot) || slot < 1 || slot > 15)) throw new RangeError("a row is placed in slots 1 to 15");
      const tag = this.tag(scope, list);
      put(bin, slot ?? 1, PLACE, codec.bytesOf(tag + codec.u64(order)));
    };
    const idOf = rowId;
    let resolve!: () => void, reject!: (e: Error) => void;
    const result: Promise<void> = new Promise<void>((done, failed) => ((resolve = done), (reject = (e) => (handled(result), failed(e)))));
    try {
      f({
        insert: (schema, list, order, values) => {
          if (now > this.#clockMs) (this.#clockMs = now), (this.#clockN = 0);
          const bin = codec.u32Binary(scope) + codec.u32Binary(this.#born(scope, now)) + codec.binary(this.#host.random(8));
          fresh.add(bin);
          place(bin, list, order);
          set(bin, schema, values as Record<string, unknown>);
          return codec.hex(bin);
        },
        set: (id, schema, values) => set(idOf(id), schema, values as Record<string, unknown>),
        place: (id, list, order, slot) => place(idOf(id), list, order, slot),
        delete: (id) => put(idOf(id), 0, GRAVE, new Uint8Array()),
        edit: (id, slot, f) => {
          if (!Number.isInteger(slot) || slot < 16 || slot > 255) throw new RangeError("data slots are 16 to 255");
          const bin = idOf(id);
          const row = touch(bin, slot);
          rows.add(bin);
          const t = this.#text(row, slot);
          f(t, () => codec.binary(this.#host.random(8)));
          const stamp = this.#stamp(now, row);
          const body = text.close(t, stamp);
          if (body) {
            if (body.length > MAX_OPEN) throw new RangeError("an edit may be 1 MiB at most, less 192 bytes");
            rows.add(bin);
            cells.push({ row: bin, slot, kind: PIECE, stamp, body });
            merge(row, slot, cellOf(PIECE, stamp, body), mine);
            unview(row);
          }
        },
      });
      const sealed = s.rights & 128 ? SEALED_SIGNED : SEALED;
      let size = 9;
      for (const c of cells) size += 48 + sealed + c.body.length;
      if (size > MAX_COMMIT) throw new RangeError("a change may be 4 MiB at most, as it is kept");
    } catch (e) {
      undo();
      throw e;
    }
    if (cells.length > 0) this.#sendCells(cells, resolve);
    else this.#barrier().then(resolve, reject);
    const signal = options.signal;
    if (signal) {
      const upTo = this.#seq;
      const giveUp = () => reject(this.#undelivered(false, upTo));
      if (signal.aborted) queueMicrotask(giveUp);
      else signal.addEventListener("abort", giveUp, { once: true });
      const forget = () => signal.removeEventListener("abort", giveUp);
      void result.then(forget, forget);
    }
    const placing = new Set<Stored>();
    for (const id of rows) {
      const row = this.#rows.get(id);
      if (row) placing.add(row);
    }
    this.#placeAll(placing);
    return result;
  }

  #flow(id: number, side: number, kind: number, payload?: Uint8Array): void {
    const w = codec.writer();
    codec.putVarint(w, id * 2 + side);
    codec.putU8(w, kind);
    if (payload) codec.put(w, payload);
    this.#frame(FLOW, w);
  }

  #call(id: number, side: number, device: string, method: string, subject?: string): LiveCall {
    const set = side === 0 ? this.#calls : this.#answers;
    const over = () => set.get(id) !== live;
    const call: Call = {
      device,
      method,
      subject,
      get room() {
        return over() || live.finishing ? 0 : Math.max(0, live.credit - live.queued);
      },
      send: (data) => {
        const bytes = toBytes(data);
        if (bytes.length > CALL_WINDOW) throw new RangeError("a message may be 256 KiB at most");
        if (!over() && !live.finishing) {
          live.queue.push(bytes);
          live.queued += bytes.length;
          this.#drain(id, live);
        }
      },
      finish: () => {
        if (!over() && !live.finishing) {
          live.finishing = true;
          this.#drain(id, live);
        }
      },
      cancel: () => {
        if (this.#faults.delete(live)) return;
        if (!over()) {
          set.delete(id);
          this.#flow(id, side, F_CANCEL);
        }
      },
      consumed: (n) => {
        if (!Number.isInteger(n) || n < 0) throw new RangeError("consumed takes a whole number of bytes, 0 or more");
        if (!over()) this.#consumed(id, live, n);
      },
    };
    const live: LiveCall = {
      call,
      side,
      finishing: false,
      mineEnded: false,
      theirsEnded: false,
      credit: CALL_WINDOW,
      queue: [],
      queued: 0,
      window: CALL_WINDOW,
      used: 0,
      since: this.#host.now(),
      holding: false,
      held: [],
    };
    set.set(id, live);
    return live;
  }

  #fault(live: LiveCall): void {
    const fault = this.#faults.get(live);
    if (fault === undefined) return;
    this.#faults.delete(live);
    if (live.call.onfault) this.#hand(live.call.onfault, fault, live.call);
  }

  #consumed(id: number, live: LiveCall, n: number): void {
    if (n <= 0 || live.theirsEnded) return;
    let credit = n;
    live.used += n;
    if (live.used >= live.window) {
      const now = this.#host.now();
      if (now - live.since < WINDOW_QUICK && live.window < WINDOW_MOST) {
        credit += live.window;
        live.window *= 2;
      }
      live.used = 0;
      live.since = now;
    }
    const w = codec.writer();
    codec.putVarint(w, credit);
    this.#flow(id, live.side, F_CREDIT, codec.written(w));
  }

  #drain(id: number, live: LiveCall): void {
    while (live.queue.length > 0 && live.credit >= live.queue[0].length) {
      const data = live.queue.shift()!;
      live.credit -= data.length;
      live.queued -= data.length;
      this.#flow(id, live.side, F_DATA, data);
    }
    if (live.finishing && live.queue.length === 0 && !live.mineEnded) {
      live.mineEnded = true;
      this.#flow(id, live.side, F_END);
      if (live.theirsEnded) (live.side === 0 ? this.#calls : this.#answers).delete(id);
    }
  }

  call(device: string, scope: number, method: string, data: Uint8Array | string = new Uint8Array(), options: CallOptions = {}): Call {
    if (this.#closed) throw new Error("this client is closed: it calls nothing more");
    if (!DEVICE_ID.test(device)) throw new RangeError("a device's id is 64 hex digits");
    const urgency = options.urgency ?? 3;
    if (!Number.isInteger(urgency) || urgency < 0 || urgency > 7) throw new RangeError("an urgency is a whole number from 0 to 7");
    whole(scope);
    const id = ++this.#nextCall;
    const live = this.#call(id, 0, device, method);
    const first = toBytes(data);
    if (!this.#ready || first.length > CALL_WINDOW) {
      this.#calls.delete(id);
      this.#faults.set(live, this.#ready ? "overrun" : "unreachable");
      this.#host.defer(() => this.#fault(live));
      return live.call;
    }
    live.credit -= first.length;
    const w = codec.writer();
    codec.putVarint(w, id);
    codec.put(w, codec.unhex(device));
    codec.putVarint(w, scope);
    codec.putBytes(w, utf8.encode(method));
    codec.putBytes(w, new Uint8Array());
    codec.putU8(w, urgency);
    codec.put(w, first);
    this.#frame(CALL, w);
    return live.call;
  }

  request(device: string, scope: number, method: string, data: Uint8Array | string = new Uint8Array(), options: CallOptions & { signal?: AbortSignal } = {}): Promise<Uint8Array> {
    const signal = options.signal;
    if (signal?.aborted) return Promise.reject(signal.reason);
    return new Promise((resolve, reject) => {
      const parts: Uint8Array[] = [];
      const call = this.call(device, scope, method, data, options);
      const giveUp = () => (call.cancel(), reject(signal!.reason));
      const forget = () => signal?.removeEventListener("abort", giveUp);
      signal?.addEventListener("abort", giveUp, { once: true });
      call.ondata = (d) => void parts.push(d);
      call.onend = () => (forget(), resolve(concat(parts)));
      call.onfault = (f) => (forget(), reject(new CallFault(f)));
      call.finish();
    });
  }

  serve(scope: number, method: string, handler: (call: Call, data: Uint8Array) => void): () => void {
    whole(scope);
    const n = codec.utf8Length(method);
    if (n === 0 || n > 255) throw new RangeError("a method's name is 1 to 255 bytes");
    if (this.#closed) throw new Error("this client is closed: it serves nothing more");
    const key = `${scope}/${method}`;
    if (!this.#handlers.has(key) && this.#handlers.size >= MAX_SERVED) throw new RangeError(`a client may serve ${MAX_SERVED} methods at most: stop one first`);
    this.#handlers.set(key, handler);
    if (this.#ready) this.#serve(key, true);
    return () => {
      if (this.#handlers.get(key) === handler) {
        this.#handlers.delete(key);
        if (this.#ready) this.#serve(key, false);
      }
    };
  }

  #serve(key: string, on: boolean): void {
    const slash = key.indexOf("/");
    const w = codec.writer();
    codec.putVarint(w, Number(key.slice(0, slash)));
    codec.putU8(w, on ? 1 : 0);
    codec.putBytes(w, utf8.encode(key.slice(slash + 1)));
    this.#frame(SERVE, w);
  }

  #onCall(r: codec.Reader): void {
    const id = codec.varint(r);
    const device = codec.hex(codec.take(r, 32));
    const scope = codec.varint(r);
    const method = decodeStrictUtf8(codec.bytes(r));
    const subject = fromUtf8.decode(codec.bytes(r));
    const handler = this.#handlers.get(`${scope}/${method}`);
    if (!handler || this.#closed) {
      this.#flow(id, 1, F_FAULT, Uint8Array.of(3));
      return;
    }
    const data = codec.rest(r).slice();
    const live = this.#call(id, 1, device, method, subject);
    this.#consumed(id, live, data.length);
    live.holding = true;
    const call = live.call as { ondata?: Call["ondata"]; onend?: Call["onend"] };
    let ondata: Call["ondata"], onend: Call["onend"];
    const listening = () => ondata !== undefined && onend !== undefined && this.#heldHeard(id, live);
    Object.defineProperties(call, {
      ondata: { get: () => ondata, set: (f) => ((ondata = f), listening()), enumerable: true, configurable: true },
      onend: { get: () => onend, set: (f) => ((onend = f), listening()), enumerable: true, configurable: true },
    });
    const failed = (e: unknown) => {
      if (this.#answers.get(id) === live) this.#answers.delete(id), this.#flow(id, 1, F_CANCEL);
      this.#host.defer(() => {
        throw e;
      });
    };
    let returned: unknown;
    try {
      returned = (handler as (call: Call, data: Uint8Array) => unknown)(live.call, data);
    } catch (e) {
      return failed(e);
    }
    if (returned instanceof Promise) returned.then(() => this.#heldHeard(id, live), failed);
    else this.#heldHeard(id, live);
  }

  #heldHeard(id: number, live: LiveCall): void {
    if (!live.holding) return;
    live.holding = false;
    const held = live.held;
    live.held = [];
    for (const x of held) {
      if (this.#answers.get(id) !== live) return;
      this.#callHeard(id, live, this.#answers, x.kind, x.data);
    }
  }

  #callHeard(id: number, live: LiveCall, set: Map<number, LiveCall>, kind: number, data: Uint8Array): void {
    const call = live.call;
    if (kind === F_DATA) {
      if ((!call.ondata || this.#hand(call.ondata, data, call) !== false) && set.get(id) === live) this.#consumed(id, live, data.length);
    } else {
      if (live.theirsEnded) return;
      live.theirsEnded = true;
      if (live.mineEnded) set.delete(id);
      if (call.onend) this.#hand(call.onend, undefined, call);
    }
  }

  #onFlow(r: codec.Reader): void {
    const tag = codec.varint(r);
    const kind = codec.u8(r);
    const id = Math.floor(tag / 2);
    const speaker = tag % 2;
    const set = speaker === 1 ? this.#calls : this.#answers;
    const live = set.get(id);
    if (!live) return;
    const call = live.call;
    if (kind === F_DATA || kind === F_END) {
      const data = kind === F_DATA ? codec.rest(r).slice() : new Uint8Array(0);
      if (live.holding) live.held.push({ kind, data });
      else this.#callHeard(id, live, set, kind, data);
    } else if (kind === F_CREDIT) {
      live.credit += codec.varint(r);
      this.#drain(id, live);
      if (live.queue.length === 0 && set.get(id) === live && call.onroom) this.#hand(call.onroom, undefined, call);
    } else {
      set.delete(id);
      const code = kind === F_FAULT && r.pos < r.len ? codec.u8(r) : 0;
      if (call.onfault) this.#hand(call.onfault, FAULTS[code] ?? "cancelled", call);
    }
  }
}

export class CallFault extends Error {
  readonly fault: Fault;

  constructor(fault: Fault) {
    super(`the call ended: ${fault}`);
    this.fault = fault;
  }
}
