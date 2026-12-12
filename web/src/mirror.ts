import { where, type Total, type Where as Condition } from "./ask.ts";
import * as codec from "./codec.ts";
import { sha256 } from "./sha256.ts";
import * as text from "./text.ts";
import { columns, hexOf, latest, whose, type Answer, type Asking, type AuthorsColumn, type Change, type Client, type Column, type Stored, type Table, type TextColumn, type Window } from "./client.ts";

const WHERE = 255;
const W = "\0where";
const ZERO = "\0".repeat(16);
const MAP = 0, ITEM = 1, ENTRY = 2, NODE = 3;
const MARK = "\0";
const NOWHERE = "\0".repeat(12);
const EMPTY = new Uint8Array(0);
const NONE: readonly never[] = Object.freeze([]);
const NOBODY: readonly string[] = Object.freeze([]);
const utf8 = new TextEncoder();
const strict = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

const same = (v: Uint8Array): Uint8Array => v;

const WHERE_COLUMN: Column<Uint8Array> = Object.freeze({ slot: WHERE, text: false, is: "string", encode: same, decode: same });
const WINDOW: Table = Object.freeze({ [W]: WHERE_COLUMN });

let plain = false;
export function _plain(on: boolean): void {
  plain = on;
}

export interface MapSchema<F extends Fields = Fields> {
  readonly kind: "map";
  readonly fields: F;
  readonly names: readonly string[];
  readonly keys: readonly string[];
  readonly at: ReadonlyMap<string, number>;
  readonly columns: readonly (Column<any> | undefined)[];
  readonly boxes: readonly (Schema | undefined)[];
  readonly slots: ReadonlySet<number>;
  readonly writing: Table;
}

export interface ListSchema<O extends Of = Of> {
  readonly kind: "list";
  readonly slot: number;
  readonly of: O;
}

export interface RecordSchema<O extends Of = Of> {
  readonly kind: "record";
  readonly of: O;
}

export interface TreeSchema<N extends MapSchema<any> = MapSchema> {
  readonly kind: "tree";
  readonly slot: number;
  readonly of: N;
}

export type Schema = MapSchema<any> | ListSchema<any> | RecordSchema<any> | TreeSchema<any>;
export type Of = Column<any> | MapSchema<any>;
export type Fields = { readonly [name: string]: Column<any> | Schema };

function isSchema(f: Column<any> | Schema): f is Schema {
  return typeof (f as Schema).kind === "string";
}

function isMap(of: Of): of is MapSchema<any> {
  return (of as MapSchema).kind === "map";
}

const raws = new Map<number, Column<Uint8Array>>();
function raw(slot: number): Column<Uint8Array> {
  let c = raws.get(slot);
  if (!c) raws.set(slot, (c = Object.freeze({ slot, text: false, is: "string", encode: same, decode: same })));
  return c;
}

export function map<F extends Fields>(fields: F): MapSchema<F> {
  const slots = new Set<number>();
  const claim = (slot: number, name: string) => {
    if (!Number.isInteger(slot) || slot < 16 || slot >= WHERE) throw new RangeError(`${name}: a mirror's slots are 16 to 254`);
    if (slots.has(slot)) throw new Error(`${name}: slot ${slot} is taken`);
    slots.add(slot);
  };
  const names = Object.keys(fields).sort();
  const writing: Record<string, Column<any>> = { [W]: WHERE_COLUMN };
  const columns: (Column<any> | undefined)[] = [];
  const boxes: (Schema | undefined)[] = [];
  for (const name of names) {
    if (name === "id" || name === "children" || name in Object.prototype) throw new Error(`${name} is not a name for a field`);
    const f = fields[name];
    if (isSchema(f)) {
      if (f.kind === "list" || f.kind === "tree") claim(f.slot, name);
      boxes.push(f);
      columns.push(undefined);
    } else {
      if (typeof f?.encode !== "function") throw new Error(`${name} is neither a column nor a schema`);
      if (!f.who) claim(f.slot, name);
      columns.push(f);
      boxes.push(undefined);
      if (!f.who) {
        writing[name] = f;
        writing["\x01" + name] = raw(f.slot);
      }
    }
  }
  return Object.freeze({
    kind: "map",
    fields,
    names: Object.freeze(names),
    keys: Object.freeze(names.map((name) => codec.binary(utf8.encode(name)))),
    at: new Map(names.map((name, i) => [name, i])),
    columns: Object.freeze(columns),
    boxes: Object.freeze(boxes),
    slots,
    writing: Object.freeze(writing),
  });
}

export function list<O extends Of>(slot: number, of: O): ListSchema<O> {
  if (typeof slot !== "number") throw new Error("a list says which slot keeps its order");
  if (!(isMap(of) || (!isSchema(of) && typeof of?.encode === "function"))) throw new Error("a list is of maps or of values");
  return Object.freeze({ kind: "list", slot, of });
}

export function record<O extends Of>(of: O): RecordSchema<O> {
  if (!(isMap(of) || (!isSchema(of) && typeof of?.encode === "function"))) throw new Error("a record is of maps or of values");
  return Object.freeze({ kind: "record", of });
}

export function tree<N extends MapSchema<any>>(slot: number, node: N): TreeSchema<N> {
  if (typeof slot !== "number" || node?.kind !== "map") throw new Error("a tree says which slot keeps its order, and is of maps");
  if (node.slots.has(slot)) throw new Error("a tree's nodes keep their children's order in that slot");
  return Object.freeze({ kind: "tree", slot, of: node });
}

type ValueOf<C> = C extends TextColumn ? string : C extends AuthorsColumn ? readonly string[] : C extends Column<infer V> ? V : never;
type Always<F> = { [K in keyof F]: F[K] extends Schema | TextColumn | AuthorsColumn ? K : never }[keyof F];
type Boxes<F> = { [K in keyof F]: F[K] extends Schema ? K : never }[keyof F];
type Flat<T> = { [K in keyof T]: T[K] } & {};

export type Doc<S> =
  S extends MapSchema<infer F>
    ? MapDoc<F>
    : S extends ListSchema<infer O>
      ? readonly ItemDoc<O>[]
      : S extends RecordSchema<infer O>
        ? Readonly<Record<string, ItemDoc<O>>>
        : S extends TreeSchema<infer N>
          ? readonly NodeDoc<N>[]
          : never;
type ItemDoc<O> = O extends MapSchema<any> ? Doc<O> : ValueOf<O>;
type FieldDoc<X> = X extends Schema ? Doc<X> : ValueOf<X>;
type MapDoc<F> = Flat<
  { readonly id: string } & { readonly [K in Always<F>]: FieldDoc<F[K]> } & { readonly [K in Exclude<keyof F, Always<F>>]?: FieldDoc<F[K]> }
>;
type NodeDoc<N> = N extends MapSchema<infer F> ? Flat<MapDoc<F> & { readonly children: readonly NodeDoc<N>[] }> : never;

export type Input<S> =
  S extends MapSchema<infer F>
    ? MapInput<F>
    : S extends ListSchema<infer O>
      ? readonly ItemInput<O>[]
      : S extends RecordSchema<infer O>
        ? { readonly [key: string]: ItemInput<O> | undefined }
        : S extends TreeSchema<infer N>
          ? readonly NodeInput<N>[]
          : never;
type ItemInput<O> = O extends MapSchema<any> ? Input<O> : ValueOf<O>;
type MapInput<F> = Flat<{ readonly id?: string } & { readonly [K in keyof F]?: F[K] extends Schema ? Input<F[K]> : ValueOf<F[K]> }>;
type NodeInput<N> = N extends MapSchema<infer F> ? Flat<MapInput<F> & { readonly children?: readonly NodeInput<N>[] }> : never;

export type Draft<S> =
  S extends MapSchema<infer F>
    ? MapDraft<F>
    : S extends ListSchema<infer O>
      ? ItemDraft<O>[]
      : S extends RecordSchema<infer O>
        ? { [key: string]: ItemDraft<O> }
        : S extends TreeSchema<infer N>
          ? NodeDraft<N>[]
          : never;
type ItemDraft<O> = O extends MapSchema<any> ? Draft<O> : ValueOf<O>;
type MapDraft<F> = Flat<{ readonly id?: string } & { [K in Boxes<F>]: Draft<F[K]> } & { [K in Exclude<keyof F, Boxes<F>>]?: ValueOf<F[K]> }>;
type NodeDraft<N> = N extends MapSchema<infer F> ? Flat<MapDraft<F> & { children: NodeDraft<N>[] }> : never;

export interface Mirror<S extends MapSchema<any>> {
  readonly state: Doc<S>;
  readonly status: "loading" | "ready";
  set(state: Input<S>): Promise<void>;
  update(f: (draft: Draft<S>) => void): Promise<void>;
  close(): void;
}

type Obj = { readonly [name: string]: any };

const built = new WeakSet<object>();
function frozen<T extends object>(v: T): T {
  built.add(v);
  return Object.freeze(v);
}

function settled<T>(v: T): T {
  if (typeof v !== "object" || v === null || ArrayBuffer.isView(v) || Object.isFrozen(v)) return v;
  for (const x of Object.values(v)) settled(x);
  return Object.freeze(v);
}

function sameValue(c: Column<any>, a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (typeof a !== "object" || a === null || typeof b !== "object" || b === null) return false;
  try {
    return sameBytes(c.encode(a), c.encode(b));
  } catch {
    return false;
  }
}

interface Where {
  owner: string;
  field: string;
  kind: number;
  marker: string;
  present: boolean;
  key: string;
  name: string | undefined;
  parent: string;
  from: string;
  back: string;
  stamp: string;
}

function whereEncode(owner: string, field: string, kind: number, extra = ""): Uint8Array {
  const w = codec.writer(16 + 3 + field.length + 1 + extra.length);
  codec.putBinary(w, owner);
  codec.putVarint(w, field.length);
  codec.putBinary(w, field);
  codec.putU8(w, kind);
  codec.putBinary(w, extra);
  return codec.written(w).slice();
}

function whereDecode(c: string): Where | undefined {
  const n = c.length;
  if (n < 17 + 18) return undefined;
  let p = 17 + 16, len = 0, scale = 1;
  for (;;) {
    if (p >= n || p - 33 >= 10) return undefined;
    const b = c.charCodeAt(p++);
    len += (b & 127) * scale;
    if (b < 128) break;
    scale *= 128;
  }
  if (len > Number.MAX_SAFE_INTEGER || p + len >= n) return undefined;
  const out: Where = {
    owner: c.slice(17, 33),
    field: c.slice(p, p + len),
    kind: c.charCodeAt(p + len),
    marker: "",
    present: false,
    key: "",
    name: undefined,
    parent: ZERO,
    from: ZERO,
    back: "",
    stamp: c.slice(1, 17),
  };
  const at = p + len + 1;
  const rest = n - at;
  if (out.kind === ITEM && rest === 12) {
    out.marker = c.slice(at);
  } else if (out.kind === ENTRY && rest >= 1) {
    out.present = c.charCodeAt(at) !== 0;
    out.key = c.slice(at + 1);
    try {
      out.name = strict.decode(codec.bytesOf(out.key));
    } catch {
      out.name = undefined;
    }
  } else if (out.kind === NODE && rest === 56) {
    out.parent = c.slice(at, at + 16);
    out.marker = c.slice(at + 16, at + 28);
    out.from = c.slice(at + 28, at + 44);
    out.back = c.slice(at + 44, at + 56);
  } else if (out.kind !== MAP || rest !== 0) {
    return undefined;
  }
  return out;
}

function sameWhere(a: Where, b: Where): boolean {
  return a.kind === b.kind && (a.kind !== NODE || a.stamp === b.stamp) && a.owner === b.owner && a.field === b.field && a.marker === b.marker && a.present === b.present && a.key === b.key && a.parent === b.parent && a.from === b.from && a.back === b.back;
}

function nextMarker(id: string, by: number): string {
  return id.slice(0, 8) + codec.u32Binary(codec.u32Of(id, 8) + by);
}

interface Frame {
  value: unknown;
  first: string;
  count: number;
  last: string;
  scattered: string[] | undefined;
}

function framesOf(c: Column<any>, t: text.Text | undefined): { values: unknown[]; frames: Frame[]; junk: string[] } {
  const values: unknown[] = [], frames: Frame[] = [], junk: string[] = [];
  if (!t) return { values, frames, junk };
  const bytes = text.content(t);
  const ids = text.ids(t);
  let at = 0;
  while (at < bytes.length) {
    let n = -1, used = 0;
    try {
      const r = codec.reader(bytes.subarray(at, Math.min(at + 10, bytes.length)));
      n = codec.varint(r);
      used = r.pos;
    } catch (e) {
      if (!(e instanceof codec.Malformed)) throw e;
    }
    if (n < 0 || at + used + n > bytes.length) {
      for (let k = at; k < bytes.length; k++) junk.push(ids[k]);
      break;
    }
    let v: unknown, fine = true;
    try {
      v = settled(c.decode(bytes.subarray(at + used, at + used + n)));
    } catch {
      fine = false;
    }
    if (fine && v !== undefined) {
      values.push(v);
      const count = used + n;
      let scattered: string[] | undefined;
      for (let k = 1; k < count; k++) {
        if (ids[at + k] !== nextMarker(ids[at], k)) {
          scattered = ids.slice(at, at + count);
          break;
        }
      }
      frames.push({ value: v, first: ids[at], count, last: ids[at + count - 1], scattered });
    } else {
      for (let k = at; k < at + used + n; k++) junk.push(ids[k]);
    }
    at += used + n;
  }
  return { values, frames, junk };
}

function staying(seq: readonly string[], before: ReadonlyMap<string, number>): Uint8Array {
  const tails: number[] = [];
  const prev = new Int32Array(seq.length);
  for (let i = 0; i < seq.length; i++) {
    const o = before.get(seq[i]);
    if (o === undefined) continue;
    let lo = 0, hi = tails.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (before.get(seq[tails[mid]])! < o) lo = mid + 1;
      else hi = mid;
    }
    tails[lo] = i;
    prev[i] = lo > 0 ? tails[lo - 1] : -1;
  }
  const keep = new Uint8Array(seq.length);
  let at = tails.length > 0 ? tails[tails.length - 1] : -1;
  while (at >= 0) {
    keep[at] = 1;
    at = prev[at];
  }
  return keep;
}

function bodyOf(c: string): Uint8Array {
  const out = new Uint8Array(c.length - 17);
  for (let i = 0; i < out.length; i++) out[i] = c.charCodeAt(17 + i);
  return out;
}

const AS_NUMBER = columns.number(16).decode;
const AS_STRING = columns.string(16).decode;
const eight = new DataView(new ArrayBuffer(8));

function sameBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

const NIBBLE = new Uint8Array(128);
for (let i = 0; i < 16; i++) NIBBLE["0123456789abcdef".charCodeAt(i)] = i;
function binaryOf(hex: string): string {
  let s = "";
  for (let i = 0; i < hex.length; i += 2) s += String.fromCharCode((NIBBLE[hex.charCodeAt(i)] << 4) | NIBBLE[hex.charCodeAt(i + 1)]);
  return s;
}

const SURROGATE = /[\uD800-\uDFFF]/;
function keyBytes(k: string): string {
  const out = codec.binary(utf8.encode(k));
  if (SURROGATE.test(k) && strict.decode(codec.bytesOf(out)) !== k) throw new Error("a record's keys are strings of whole characters");
  return out;
}

function copy<T>(a: readonly T[]): T[] {
  return [...a];
}

function sameList(a: readonly unknown[] | undefined, b: readonly unknown[]): boolean {
  if (!a || a.length !== b.length) return false;
  for (let i = 0; i < b.length; i++) if (!Object.is(a[i], b[i])) return false;
  return true;
}

function indexOf(ids: readonly string[]): Map<string, number> {
  const out = new Map<string, number>();
  for (let i = 0; i < ids.length; i++) out.set(ids[i], i);
  return out;
}

function own(o: object, k: string): any {
  return Object.hasOwn(o, k) ? (o as Obj)[k] : undefined;
}

type BoxState =
  | { kind: "map"; out: Obj }
  | {
      kind: "items";
      out: readonly Obj[];
      ids: string[];
      hidden: Set<string>;
      living: boolean;
      index: Map<string, number> | undefined;
      slot: number;
      dups: Set<string>;
    }
  | { kind: "values"; out: readonly unknown[]; frames: Frame[]; junk: string[] }
  | { kind: "record"; out: Obj; keys: Map<string, string> }
  | {
      kind: "tree";
      out: readonly Obj[];
      kids: Map<string, string[]>;
      up: Map<string, string>;
      sits: Map<string, string>;
      hid: Map<string, string[]>;
      levels: Map<string, readonly Obj[]>;
      slot: number;
    };
type Items = Extract<BoxState, { kind: "items" }>;

const sizes = new WeakMap<object, () => Record<string, number>>();
export function _sizes(mirror: Mirror<any>): Record<string, number> {
  return sizes.get(mirror)!();
}

export function open<S extends MapSchema<any>>(client: Client, options: { scope: number; name: string; schema: S }, observer?: (state: Doc<S>) => void): Mirror<S> {
  return opened(client, options, observer, false).mirror;
}

interface Opened<S extends MapSchema<any>> {
  mirror: Mirror<S>;
  refresh: () => void;
  derive: (parts: string) => string;
  mark: (id: string) => void;
  complete: (owner: string, field: string, on: boolean) => void;
  current: () => Obj;
}

function opened<S extends MapSchema<any>>(
  client: Client,
  options: { scope: number; name: string; schema: S },
  observer: ((state: Doc<S>) => void) | undefined,
  heldOnly: boolean,
): Opened<S> {
  const { scope, schema } = options;
  if (schema?.kind !== "map") throw new Error("a document is a map");
  const list = "mirror/" + options.name;

  const salt = utf8.encode("zsp-mirror\0" + options.name + "\0");
  const derived = new Map<string, string>();
  let derivedFrom: Uint8Array | undefined;
  const derive = (parts: string): string => {
    const key = client.scopeKey(scope);
    if (!key) return ZERO;
    if (key !== derivedFrom) {
      if (!derivedFrom || !sameBytes(key, derivedFrom)) derived.clear();
      derivedFrom = key;
    }
    let id = derived.get(parts);
    if (id === undefined) {
      const input = new Uint8Array(key.length + salt.length + parts.length);
      input.set(key);
      input.set(salt, key.length);
      for (let i = 0; i < parts.length; i++) input[key.length + salt.length + i] = parts.charCodeAt(i);
      id = codec.u32Binary(scope) + "\0\0\0\0" + codec.binary(sha256(input), 0, 8);
      if (derived.size >= 65536) derived.clear();
      derived.set(parts, id);
    }
    return id;
  };
  const keyOf = (owner: string, field: string): string => owner + field;
  const hex = codec.hex;
  const held = (id: string): Stored | undefined => client.heldRow(id);
  const says = (row: Stored | undefined): boolean => row !== undefined && (row.dead === true || latest(row, WHERE) !== undefined);
  const heldText = (id: string, slot: number): text.Text | undefined => {
    const row = client.heldRow(id);
    return row ? client.textOf(row, slot) : undefined;
  };

  const wheres = new Map<string, Where>();
  const members = new Map<string, Set<string>>();
  const owned = new Map<string, Set<string>>();
  const schemaOf = new Map<string, MapSchema>();
  const treeUp = new Map<string, string>();
  const awaited = new Map<string, Set<string>>();
  const complete = new Set<string>();
  let confirmed = false;
  const standingIn = new Map<string, string>();
  const versions = new Map<string, Map<number, { t: text.Text | undefined; v: number }>>();
  const remade = new Map<string, Set<number>>();
  const setVersion = (id: string, slot: number, t: text.Text | undefined): void => {
    let of = versions.get(id);
    if (!of) versions.set(id, (of = new Map()));
    of.set(slot, { t, v: t ? t.version : 0 });
  };
  const wasRemade = (id: string, slot: number): boolean => {
    const of = remade.get(id);
    if (!of || !of.delete(slot)) return false;
    if (of.size === 0) remade.delete(id);
    return true;
  };
  const dirtyRows = new Set<string>();
  const movedIn = new Map<string, Map<string, string | true>>();
  const garbage = new Map<string, Set<string>>();
  const markersGone = new Set<string>();
  const deadRows = new Set<string>();
  const sure = new Set<string>();
  const noNode = new Set<string>();
  const took = new Map<string, number>();
  const dug = new Map<string, number>();
  const fresh = (id: string): boolean => {
    const n = client.takenBack(id);
    return n !== undefined && took.get(id) !== n;
  };
  const cleaning = new Set<string>();
  const stuffed = new Set<string>();
  const filled = (id: string): boolean => {
    for (const k of owned.get(id) ?? NONE) if (members.has(k)) return true;
    return false;
  };
  const dirtyNode = new Set<string>();
  const dirtyBox = new Map<string, boolean>();
  const nodes = new Map<string, Obj>();
  const seen = new Map<string, number>();
  const boxes = new Map<string, BoxState>();
  const tnodes = new Map<string, { node: Obj; out: Obj }>();
  let current: Obj = undefined as unknown as Obj;
  let stopped = false;
  let tag: string | undefined;

  const ours = (row: Stored): boolean => {
    if (wheres.has(row.id)) return true;
    if (tag === undefined) {
      if (!client.scopeKey(scope)) return false;
      tag = client.tag(scope, list);
    }
    const a = row.slots;
    for (let i = 0; i < a.length && a[i] !== undefined; i += 2) {
      if ((a[i] as number) > 15 || a[i] === 0) continue;
      const v = a[i + 1] as string | Map<string, string>;
      if (typeof v === "string") {
        if (v.startsWith(tag, 17)) return true;
      } else {
        for (const c of v.values()) if (c.startsWith(tag, 17)) return true;
      }
    }
    return false;
  };

  const changedIn = new Map<string, Set<string>>();
  const marked = new Set<string>();
  const markBox = (key: string, structural: boolean, member?: string): void => {
    const st = boxes.get(key);
    if (st) {
      if (member !== undefined && (st.kind === "items" || st.kind === "record")) {
        let set = changedIn.get(key);
        if (!set) changedIn.set(key, (set = new Set()));
        set.add(member);
      }
      if (structural) dirtyBox.set(key, true);
      else if (!dirtyBox.has(key)) dirtyBox.set(key, false);
    }
    markNode(key.slice(0, 16));
  };
  const markNode = (id: string): void => {
    if (id === ZERO || marked.has(id)) return;
    marked.add(id);
    if (nodes.has(id) || tnodes.has(id)) dirtyNode.add(id);
    const up = treeUp.get(id);
    if (up !== undefined && up !== ZERO) markNode(up);
    const w = wheres.get(id);
    const box = w ? keyOf(w.owner, w.field) : undefined;
    if (box !== undefined) markBox(box, false, id);
    const within = standingIn.get(id);
    if (within !== undefined && within !== box) markBox(within, false, id);
  };

  const whereOf = (row: Stored): Where | undefined => {
    const c = latest(row, WHERE);
    return c !== undefined ? whereDecode(c) : undefined;
  };

  const moved = (id: string, slot: number): boolean => {
    const t = heldText(id, slot);
    const was = versions.get(id)?.get(slot);
    const v = t ? t.version : 0;
    if (!was || was.t !== t || was.v !== v) {
      if (!was || was.t !== t) {
        let of = remade.get(id);
        if (!of) remade.set(id, (of = new Set()));
        of.add(slot);
      }
      setVersion(id, slot, t);
      return true;
    }
    return false;
  };

  const moving = (k: string, id: string, from: string | true): void => {
    if (boxes.get(k)?.kind !== "items") return;
    let mv = movedIn.get(k);
    if (!mv) movedIn.set(k, (mv = new Map()));
    if (!mv.has(id)) mv.set(id, from);
  };

  const forgotten = new Map<string, Where>();
  const forgetBox = (k: string): void => {
    boxes.delete(k);
    dirtyBox.delete(k);
    changedIn.delete(k);
    movedIn.delete(k);
    garbage.delete(k);
  };
  const forgetBoxes = (id: string, s: MapSchema): void => {
    for (let i = 0; i < s.names.length; i++) {
      const b = s.boxes[i];
      if (!b) continue;
      forgetBox(keyOf(id, s.keys[i]));
      if (b.kind === "map") {
        forgetMap(derive(id + "\0" + s.keys[i]), b);
      }
    }
  };
  const forgetRead = (id: string): void => {
    nodes.delete(id);
    schemaOf.delete(id);
    seen.delete(id);
    tnodes.delete(id);
    dirtyNode.delete(id);
    treeUp.delete(id);
    versions.delete(id);
    remade.delete(id);
  };
  const forgetMap = (id: string, s: MapSchema): void => {
    if (!standing.delete(id)) return;
    standingIn.delete(id);
    forgetRead(id);
    forgetBoxes(id, s);
  };
  const forget = (id: string, old: Where): void => {
    const s = schemaOf.get(id);
    forgetRead(id);
    if (s) forgetBoxes(id, s);
    for (const k of owned.get(id) ?? NONE) forgetBox(k);
  };
  const cleaned = (id: string): void => {
    let any = false;
    for (const k of owned.get(id) ?? NONE) any ||= members.has(k);
    if (!any) {
      cleaning.delete(id);
      owned.delete(id);
    }
  };

  const absorb = (): void => {
    marked.clear();
    for (const id of dirtyRows) {
      const row = held(id);
      const w = row && !row.dead ? whereOf(row) : undefined;
      const old = wheres.get(id);
      const aw = awaited.get(id);
      if (aw) {
        awaited.delete(id);
        for (const k of aw) markBox(k, true);
      }
      if (old && (!w || !sameWhere(old, w))) {
        const k = keyOf(old.owner, old.field);
        const mk = members.get(k);
        if (mk) {
          mk.delete(id);
          if (mk.size === 0) {
            members.delete(k);
            const ks = owned.get(old.owner);
            if (ks) {
              ks.delete(k);
              if (ks.size === 0) owned.delete(old.owner);
            }
          }
        }
        moving(k, id, old.kind === ITEM ? old.marker : true);
        if (old.kind === ITEM && (!w || w.marker !== old.marker)) {
          const box = boxes.get(k);
          const t = box && box.kind === "items" ? heldText(old.owner, box.slot) : undefined;
          if (t && text.standing(t, old.marker)) {
            let g = garbage.get(k);
            if (!g) garbage.set(k, (g = new Set()));
            g.add(old.marker);
          }
        }
        markBox(k, true);
      }
      if (w) wheres.set(id, w);
      else wheres.delete(id);
      if (w && w.kind === ENTRY && !w.present) {
        if (filled(id)) stuffed.add(id);
      } else stuffed.delete(id);
      if (w && (!old || !sameWhere(old, w))) {
        const k = keyOf(w.owner, w.field);
        let m = members.get(k);
        if (!m) members.set(k, (m = new Set()));
        m.add(id);
        const ow = wheres.get(w.owner);
        if (ow && ow.kind === ENTRY && !ow.present) stuffed.add(w.owner);
        if (deadRows.has(w.owner)) cleaning.add(w.owner);
        let o = owned.get(w.owner);
        if (!o) owned.set(w.owner, (o = new Set()));
        o.add(k);
        moving(k, id, true);
        markBox(k, true);
      }
      if (old !== undefined || nodes.has(id) || tnodes.has(id) || standingIn.has(id) || treeUp.has(id)) markNode(id);
      const s = schemaOf.get(id);
      if (s) {
        for (let i = 0; i < s.names.length; i++) {
          const b = s.boxes[i];
          if (b && (b.kind === "list" || b.kind === "tree") && moved(id, b.slot)) markBox(keyOf(id, s.keys[i]), true);
        }
      }
      if (w && w.kind === NODE) {
        const k = keyOf(w.owner, w.field);
        const t = boxes.get(k);
        if (t && t.kind === "tree" && moved(id, t.slot)) markBox(k, true);
      }
      const taken = row === undefined && fresh(id);
      const n = client.takenBack(id);
      if (row && n !== undefined) took.set(id, n);
      const gone = heldOnly ? row !== undefined && row.dead : !taken && (!row || row.dead);
      if (old && !w && gone) {
        deadRows.add(id);
        cleaning.add(id);
      } else if (row && !row.dead && deadRows.delete(id)) {
        cleaning.delete(id);
      }
      if ((old === undefined) !== (w === undefined)) {
        const ks = owned.get(id);
        if (ks) for (const k of ks) markBox(k, true);
      }
      if (old && !w && (!row || row.dead) && !standing.has(id)) forgotten.set(id, old);
    }
    dirtyRows.clear();
    for (const [id, old] of forgotten) forget(id, old);
    forgotten.clear();
    if (cleaning.size > 0) for (const id of [...cleaning]) cleaned(id);
    for (const id of stuffed) if (!filled(id)) stuffed.delete(id);
  };

  const decode = (c: Column<any>, row: Stored): unknown => {
    if (c.who) return whose(row, c.slot, c.who === "all");
    if (c.text) return client.readText(row, c.slot);
    const cell = latest(row, c.slot);
    if (cell === undefined || cell.length === 17) return undefined;
    const how = c.decode;
    if (how === AS_NUMBER) {
      if (cell.length < 25) return undefined;
      for (let i = 0; i < 8; i++) eight.setUint8(i, cell.charCodeAt(17 + i));
      return eight.getFloat64(0);
    }
    if (how === AS_STRING) {
      let ascii = true;
      for (let i = 17; i < cell.length && ascii; i++) ascii = cell.charCodeAt(i) < 128;
      if (ascii) return cell.slice(17);
    }
    try {
      return settled(how(bodyOf(cell)));
    } catch {
      return undefined;
    }
  };
  const absent = (c: Column<any> | undefined): unknown => (c?.text ? "" : c?.who === "all" ? NOBODY : undefined);

  const alive = (id: string): Stored | undefined => {
    const row = held(id);
    return row && !row.dead ? row : undefined;
  };

  const standing = new Set<string>();
  const holds = (owner: string): boolean => standing.has(owner) || alive(owner) !== undefined;

  const buildMap = (s: MapSchema, id: string): Obj => {
    const was = schemaOf.get(id) === s ? nodes.get(id) : undefined;
    if (was !== undefined && !dirtyNode.has(id) && !plain) return was;
    dirtyNode.delete(id);
    schemaOf.set(id, s);
    const row = alive(id);
    const again = row !== undefined && (was === undefined || plain || seen.get(id) !== row.version);
    if (row) seen.set(id, row.version);
    else seen.delete(id);
    const n = s.names.length;
    const names = s.names;
    if (was === undefined) {
      const out: Record<string, unknown> = { id: row ? hexOf(row) : hex(id) };
      for (let i = 0; i < n; i++) {
        const b = s.boxes[i];
        const v = b ? buildBox(b, id, s.keys[i]) : row ? decode(s.columns[i]!, row) : absent(s.columns[i]);
        if (v !== undefined) out[names[i]] = v;
      }
      frozen(out);
      nodes.set(id, out);
      return out;
    }
    const parts = new Array(n);
    let changed = false;
    for (let i = 0; i < n; i++) {
      const b = s.boxes[i];
      const v = b ? buildBox(b, id, s.keys[i]) : !row ? absent(s.columns[i]) : again ? decode(s.columns[i]!, row) : was[names[i]];
      parts[i] = v;
      if (!changed) changed = !Object.is(was[names[i]], v);
    }
    if (!changed) return was;
    const out: Record<string, unknown> = { id: was.id };
    for (let i = 0; i < n; i++) if (parts[i] !== undefined) out[names[i]] = parts[i];
    frozen(out);
    nodes.set(id, out);
    return out;
  };

  const sharing = (ids: readonly string[]): Set<string> => {
    const out = new Set<string>();
    for (let i = 1; i < ids.length; i++) {
      const a = wheres.get(ids[i - 1]), b = wheres.get(ids[i]);
      if (a && b && a.marker === b.marker) out.add(ids[i]);
    }
    return out;
  };

  const buildValue = (of: Of, id: string): unknown => {
    if (isMap(of)) return buildMap(of, id);
    const row = alive(id);
    return row ? decode(of, row) : undefined;
  };

  const less = (lx: number, ox: number, x: string, ly: number, oy: number, y: string): boolean =>
    lx !== ly ? lx < ly : ox !== oy ? ox < oy : x < y;

  let lastIds: readonly string[] | undefined, lastId = "", lastAt = -1;
  const findIn = (ids: readonly string[], id: string, t: text.Text | undefined): number | undefined => {
    if (ids === lastIds && id === lastId && ids[lastAt] === id) return lastAt;
    const at = seek(ids, id, t);
    if (at !== undefined) (lastIds = ids), (lastId = id), (lastAt = at);
    return at;
  };
  const seek = (ids: readonly string[], id: string, t: text.Text | undefined): number | undefined => {
    const w = wheres.get(id);
    if (!t || !w || w.kind !== ITEM) return undefined;
    const p = text.position(t, w.marker);
    if (!p) return undefined;
    let lo = 0, hi = ids.length - 1;
    while (lo <= hi) {
      const mid = (lo + hi) >> 1;
      const m = ids[mid];
      if (m === id) return mid;
      const wm = wheres.get(m);
      const q = wm && wm.kind === ITEM ? text.position(t, wm.marker) : null;
      if (!q) return undefined;
      if (less(q[0], q[1], m, p[0], p[1], id)) lo = mid + 1;
      else hi = mid - 1;
    }
    return undefined;
  };

  const orderOf = (mine: ReadonlySet<string>, t: text.Text | undefined): [string[], Set<string>, Set<string>] => {
    const ids: string[] = [], hidden = new Set<string>(), dups = new Set<string>();
    const [ordinal, total] = t ? text.ordinals(t) : [undefined, 0];
    const of: string[] = [], at: number[] = [];
    for (const id of mine) {
      const row = held(id);
      if (!row || row.dead) continue;
      const w = wheres.get(id);
      const k = ordinal && w && w.kind === ITEM ? ordinal(w.marker) : null;
      if (k === null) hidden.add(id);
      else of.push(id), at.push(k);
    }
    const n = of.length;
    const direct = total <= 4 * n + 64;
    const by: (string | string[] | undefined)[] = direct ? new Array(total + 1) : [];
    const sparse = direct ? undefined : new Map<number, string | string[]>();
    const places: number[] = [];
    for (let i = 0; i < n; i++) {
      const k = at[i];
      const x = direct ? by[k] : sparse!.get(k);
      const next = x === undefined ? of[i] : typeof x === "string" ? [x, of[i]] : (x.push(of[i]), x);
      if (direct) by[k] = next;
      else sparse!.set(k, next);
      if (x === undefined && !direct) places.push(k);
    }
    const put = (x: string | string[]) => {
      if (typeof x === "string") return void ids.push(x);
      x.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
      for (let i = 0; i < x.length; i++) {
        ids.push(x[i]);
        if (i > 0) dups.add(x[i]);
      }
    };
    if (direct) {
      for (let k = 1; k <= total; k++) {
        const x = by[k];
        if (x !== undefined) put(x);
      }
    } else {
      places.sort((a, b) => a - b);
      for (const k of places) put(sparse!.get(k)!);
    }
    return [ids, hidden, dups];
  };

  const buildBox = (b: Schema, owner: string, field: string): unknown => {
    const key = keyOf(owner, field);
    const st = boxes.get(key);
    const d = dirtyBox.get(key);
    if (st && d === undefined && !plain) return st.out;
    const structural = d === true || st === undefined || plain;
    dirtyBox.delete(key);
    if (b.kind === "map") {
      const id = derive(owner + "\0" + field);
      standing.add(id);
      standingIn.set(id, key);
      const out = buildMap(b, id);
      boxes.set(key, { kind: "map", out });
      return out;
    } else if (b.kind === "list" && isMap(b.of)) {
      const of: MapSchema = b.of;
      const prior = st as Items | undefined;
      let ids = prior ? prior.ids : [];
      let hidden = prior ? prior.hidden : new Set<string>();
      let freshDups: Set<string> | undefined;
      const living = holds(owner);
      if (structural) {
        const t = living ? heldText(owner, b.slot) : undefined;
        setVersion(owner, b.slot, t);
        const places = new Map<string, [label: number, offset: number] | null>();
        const pos = (id: string): [label: number, offset: number] | null => {
          let p = places.get(id);
          if (p === undefined) {
            const w = wheres.get(id);
            p = t && w && w.kind === ITEM && alive(id) ? text.position(t, w.marker) : null;
            places.set(id, p);
          }
          return p;
        };
        const redo = movedIn.get(key) ?? new Map<string, string | true>();
        movedIn.delete(key);
        const mine = members.get(key) ?? new Set<string>();
        const again = wasRemade(owner, b.slot);
        if (prior && prior.living === living && !again && !plain) {
          for (const id of hidden) redo.set(id, true);
          let index = prior.index;
          const atOf = (id: string, was: string | true): number | undefined => {
            if (index) return index.get(id);
            if (was === true) return undefined;
            if (typeof was === "string" && t) {
              const p = text.position(t, was);
              if (p) {
                const [lw, ow] = p;
                let lo = 0, hi = ids.length - 1;
                while (lo <= hi) {
                  const mid = (lo + hi) >> 1;
                  const m = ids[mid];
                  if (m === id) return mid;
                  const r = redo.get(m);
                  const q = typeof r === "string" ? text.position(t, r) : pos(m);
                  if (q === null) break;
                  if (less(q[0], q[1], m, lw, ow, id)) lo = mid + 1;
                  else hi = mid - 1;
                }
              }
            }
            index = indexOf(ids);
            return index.get(id);
          };
          const gone: number[] = [];
          for (const [id, was] of redo) {
            const at = atOf(id, was);
            if (at !== undefined) gone.push(at);
          }
          const count = ids.length;
          let newIds: string[] = ids, parts: Obj[];
          if (gone.length === 0) {
            parts = copy(prior.out);
          } else {
            const out = new Uint8Array(count);
            for (const at of gone) out[at] = 1;
            parts = copy(prior.out);
            let j = 0;
            for (let i = 0; i < count; i++) {
              if (out[i]) continue;
              ids[j] = ids[i];
              parts[j++] = parts[i];
            }
            ids.length = j;
            parts.length = j;
          }
          hidden = new Set();
          let put: number[] | undefined = [];
          const back: string[] = [];
          for (const id of redo.keys()) {
            if (mine.has(id) && alive(id)) {
              const p = pos(id);
              if (p && put === undefined) {
                back.push(id);
              } else if (p && put) {
                const [l, o] = p;
                let lo = 0, hi = newIds.length;
                while (lo < hi) {
                  const mid = (lo + hi) >> 1;
                  const m = newIds[mid];
                  const q = pos(m)!;
                  if (less(q[0], q[1], m, l, o, id)) lo = mid + 1;
                  else hi = mid;
                }
                newIds.splice(lo, 0, id);
                parts.splice(lo, 0, buildMap(of, id));
                if (put.length >= 64) {
                  put = undefined;
                } else {
                  for (let i = 0; i < put.length; i++) if (put[i] >= lo) put[i]++;
                  put.push(lo);
                }
              } else {
                hidden.add(id);
              }
            }
          }
          if (back.length > 0) {
            const before = (x: string, y: string): number => {
              const px = pos(x)!, py = pos(y)!;
              return x === y ? 0 : less(px[0], px[1], x, py[0], py[1], y) ? -1 : 1;
            };
            back.sort(before);
            const ids2: string[] = [], parts2: Obj[] = [];
            let i = 0;
            for (const id of back) {
              while (i < newIds.length && before(newIds[i], id) < 0) {
                ids2.push(newIds[i]);
                parts2.push(parts[i++]);
              }
              ids2.push(id);
              parts2.push(buildMap(of, id));
            }
            for (; i < newIds.length; i++) {
              ids2.push(newIds[i]);
              parts2.push(parts[i]);
            }
            newIds = ids2;
            parts = parts2;
          }
          const touched = changedIn.get(key);
          changedIn.delete(key);
          let freshIndex: Map<string, number> | undefined;
          if (touched) {
            for (const id of touched) {
              if (!redo.has(id) && !hidden.has(id)) {
                let at = findIn(newIds, id, t);
                if (at === undefined) at = (freshIndex ??= indexOf(newIds)).get(id);
                if (at !== undefined) parts[at] = buildMap(of, id);
              }
            }
          }
          const out = gone.length === 0 && newIds.length === count && sameList(prior.out, parts) ? prior.out : frozen(parts);
          const dups = new Set(prior.dups);
          for (const id of redo.keys()) dups.delete(id);
          for (const id of [...dups]) {
            const i = findIn(newIds, id, t);
            const beforeIt = i !== undefined && i > 0 ? wheres.get(newIds[i - 1]) : undefined;
            if (i !== undefined && !(beforeIt && beforeIt.marker === wheres.get(id)!.marker)) dups.delete(id);
          }
          const beside = (i: number): void => {
            for (let j = i; j <= i + 1; j++) {
              const x = newIds[j - 1], y = newIds[j];
              if (x === undefined || y === undefined) continue;
              const wx = wheres.get(x), wy = wheres.get(y);
              if (wx && wy && wx.marker === wy.marker) dups.add(y);
            }
          };
          if (put) for (const i of put) beside(i);
          else for (let i = 0; i < newIds.length; i++) if (redo.has(newIds[i])) beside(i);
          boxes.set(key, { kind: "items", out, ids: newIds, hidden, living, index: freshIndex, slot: b.slot, dups });
          return out;
        }
        [ids, hidden, freshDups] = orderOf(mine, t);
      }
      const touched = changedIn.get(key);
      changedIn.delete(key);
      if (!structural && prior) {
        let index = prior.index;
        const t = versions.get(owner)?.get(b.slot)?.t;
        let parts: Obj[] | undefined;
        if (touched) {
          for (const id of touched) {
            let i: number | undefined;
            if (index) i = index.get(id);
            else if (!hidden.has(id)) {
              i = findIn(ids, id, t);
              if (i === undefined) i = (index = indexOf(ids)).get(id);
            }
            if (i !== undefined) {
              const v = buildMap(of, id);
              if (v !== prior.out[i]) {
                parts ??= copy(prior.out);
                parts[i] = v;
              }
            }
          }
        }
        const out = parts ? frozen(parts) : prior.out;
        boxes.set(key, { kind: "items", out, ids, hidden, living, index, slot: b.slot, dups: prior.dups });
        return out;
      }
      const parts = ids.map((id) => buildMap(of, id));
      const out = prior && sameList(prior.out, parts) ? prior.out : frozen(parts);
      boxes.set(key, { kind: "items", out, ids, hidden, living, index: undefined, slot: b.slot, dups: freshDups ?? sharing(ids) });
      return out;
    } else if (b.kind === "list") {
      const prior = st as Extract<BoxState, { kind: "values" }> | undefined;
      if (!structural && prior) return prior.out;
      const { values, frames, junk } = framesOf(b.of, holds(owner) ? heldText(owner, b.slot) : undefined);
      const out = prior && sameList(prior.out, values) ? prior.out : frozen(values);
      boxes.set(key, { kind: "values", out, frames, junk });
      return out;
    } else if (b.kind === "record") {
      const prior = st as Extract<BoxState, { kind: "record" }> | undefined;
      let keys = prior ? prior.keys : new Map<string, string>();
      if (structural) {
        const found: [string, string][] = [];
        if (holds(owner)) {
          for (const id of members.get(key) ?? NONE) {
            const w = wheres.get(id);
            if (w && w.kind === ENTRY && w.present && w.name !== undefined && alive(id) && id === derive(owner + "\0" + field + "\0" + w.key)) {
              found.push([w.name, id]);
            }
          }
        }
        found.sort((x, y) => (x[0] < y[0] ? -1 : x[0] > y[0] ? 1 : 0));
        keys = new Map(found);
      }
      const touched = changedIn.get(key);
      changedIn.delete(key);
      if (!structural && prior) {
        let out: Record<string, unknown> | undefined;
        if (touched) {
          for (const id of touched) {
            const w = wheres.get(id);
            if (w && w.name !== undefined && keys.get(w.name) === id) {
              const v = buildValue(b.of, id);
              if (!Object.is(v, prior.out[w.name])) {
                out ??= Object.assign(Object.create(null), prior.out) as Record<string, unknown>;
                if (v === undefined) delete out[w.name];
                else out[w.name] = v;
              }
            }
          }
        }
        const result = out ? frozen(out) : prior.out;
        boxes.set(key, { kind: "record", out: result, keys });
        return result;
      }
      const out: Record<string, unknown> = Object.create(null);
      let changed = prior === undefined;
      let count = 0;
      for (const [k, id] of keys) {
        const v = buildValue(b.of, id);
        if (v !== undefined) {
          out[k] = v;
          count++;
          changed ||= !Object.is(prior!.out[k], v);
        }
      }
      if (!changed) changed = count !== Object.keys(prior!.out).length;
      const result = changed ? frozen(out) : prior!.out;
      boxes.set(key, { kind: "record", out: result, keys });
      return result;
    } else {
      const prior = st as Extract<BoxState, { kind: "tree" }> | undefined;
      let kids = prior ? prior.kids : new Map<string, string[]>();
      let up = prior ? prior.up : new Map<string, string>();
      let sits = prior ? prior.sits : new Map<string, string>();
      let hid = prior ? prior.hid : new Map<string, string[]>();
      if (structural) {
        const here = new Map<string, Where>();
        if (holds(owner)) {
          for (const id of members.get(key) ?? NONE) {
            const w = wheres.get(id);
            if (w && w.kind === NODE && alive(id)) here.set(id, w);
          }
        }
        const parent = new Map<string, string>();
        const marker = new Map<string, string>();
        for (const [id, w] of here) {
          parent.set(id, w.parent);
          marker.set(id, w.marker);
        }
        const ids = [...here.keys()].sort();
        const reverted = new Set<string>();
        const gone = (id: string): boolean => {
          if (id === ZERO || here.has(id)) return false;
          if (complete.has(key) || confirmed) return true;
          if (says(held(id))) return true;
          return deadRows.has(id) || noNode.has(id);
        };
        const undo = (id: string) => {
          const w = here.get(id)!;
          if (reverted.has(id) || gone(w.from)) {
            parent.set(id, ZERO);
            marker.set(id, "");
          } else {
            parent.set(id, w.from);
            marker.set(id, w.back === NOWHERE ? "" : w.back);
          }
          reverted.add(id);
        };
        for (const id of ids) if (gone(parent.get(id)!)) undo(id);
        for (;;) {
          const state = new Map<string, number>();
          let loop: string[] | undefined;
          for (const start of ids) {
            const path: string[] = [];
            let at = start;
            let final = 2;
            while (at !== ZERO) {
              const s2 = state.get(at);
              if (s2 === 2 || s2 === 3) {
                final = s2;
                break;
              } else if (s2 === 1) {
                loop = path.slice(path.indexOf(at));
                break;
              } else if (!here.has(at)) {
                final = 3;
                let aw = awaited.get(at);
                if (!aw) awaited.set(at, (aw = new Set()));
                aw.add(key);
                break;
              }
              state.set(at, 1);
              path.push(at);
              at = parent.get(at)!;
            }
            if (loop) break;
            for (const p of path) state.set(p, final);
          }
          if (!loop) {
            for (const id of ids) if (state.get(id) !== 2) here.delete(id);
            break;
          }
          let last = loop[0];
          for (const id of loop) if (here.get(id)!.stamp > here.get(last)!.stamp) last = id;
          undo(last);
        }
        const by = new Map<string, { id: string; at: number; off: number }[]>();
        hid = new Map();
        const texts = new Map<string, text.Text | null>();
        for (const id of here.keys()) {
          const p = parent.get(id)!;
          const holder = p === ZERO ? owner : p;
          let t = texts.get(holder);
          if (t === undefined) texts.set(holder, (t = heldText(holder, b.slot) ?? null));
          const m = marker.get(id)!;
          let l: number | undefined, off = 0;
          if (m === "") {
            l = Infinity;
          } else if (t) {
            const q = text.position(t, m);
            if (q) [l, off] = q;
          }
          if (l !== undefined) {
            let items = by.get(p);
            if (!items) by.set(p, (items = []));
            items.push({ id, at: l, off });
          } else {
            let h = hid.get(p);
            if (!h) hid.set(p, (h = []));
            h.push(id);
          }
        }
        for (const id of up.keys()) treeUp.delete(id);
        kids = new Map();
        up = new Map();
        sits = new Map();
        for (const [p, items] of by) {
          items.sort((x, y) => (x.at !== y.at ? (x.at < y.at ? -1 : 1) : x.off !== y.off ? x.off - y.off : x.id < y.id ? -1 : x.id > y.id ? 1 : 0));
          const order: string[] = [];
          for (const it of items) {
            order.push(it.id);
            up.set(it.id, p);
            treeUp.set(it.id, p);
            sits.set(it.id, marker.get(it.id)!);
          }
          kids.set(p, order);
        }
      }
      const levels = prior ? prior.levels : new Map<string, readonly Obj[]>();
      const freshLevels = new Map<string, readonly Obj[]>();
      const level = (under: string): readonly Obj[] => {
        const parts: Obj[] = [];
        for (const id of kids.get(under) ?? NONE) {
          const was0 = tnodes.get(id);
          if (!structural && was0 && !dirtyNode.has(id)) {
            parts.push(was0.out);
            continue;
          }
          const node = buildMap(b.of, id);
          const children = level(id);
          const was = tnodes.get(id);
          if (was && was.node === node && was.out.children === children) {
            parts.push(was.out);
          } else {
            const out = frozen({ ...node, children });
            tnodes.set(id, { node, out });
            parts.push(out);
          }
        }
        const prev = levels.get(under);
        const out = prev && sameList(prev, parts) ? prev : frozen(parts);
        freshLevels.set(under, out);
        return out;
      };
      if (!structural) for (const [under, l] of levels) freshLevels.set(under, l);
      const out = level(ZERO);
      boxes.set(key, { kind: "tree", out, kids, hid, up, sits, levels: freshLevels, slot: b.slot });
      return out;
    }
  };

  const read = (): Obj => {
    absorb();
    const root = derive("");
    standing.add(root);
    return buildMap(schema, root);
  };

  const refresh = (): void => {
    if (stopped) return;
    const was = current;
    current = read();
    if (observer && was !== current) observer(current as Doc<S>);
  };

  let watching: Window | undefined;
  const confirm = (): void => {
    if (!watching || confirmed || !watching.settled()) return;
    confirmed = true;
    for (const [k, b] of boxes) if (b.kind === "tree") markBox(k, true);
  };
  watching = heldOnly
    ? undefined
    : client.window({ scope, list, table: WINDOW, size: 0, from: "start", bare: true }, () => {
        confirm();
        refresh();
      });
  confirm();
  let soon = false;
  const taken = new Set<string>();
  const placed = (row: Stored): boolean => {
    const a = row.slots;
    for (let i = 0; i < a.length && a[i] !== undefined; i += 2) if ((a[i] as number) >= 1 && (a[i] as number) <= 15) return true;
    return false;
  };
  const unfollow = client.followRows((row) => {
    if (stopped) return;
    const id = row.id;
    const within = ((id.charCodeAt(0) << 24) | (id.charCodeAt(1) << 16) | (id.charCodeAt(2) << 8) | id.charCodeAt(3)) >>> 0 === scope;
    if ((row.dead && !client.pending(id)) || client.buried(id)) sure.add(id);
    if (within && !wheres.has(id) && (row.dead || (placed(row) && !ours(row)))) noNode.add(id);
    const back = fresh(id) && !wheres.has(id) && (deadRows.has(id) || noNode.has(id));
    if (back) taken.add(id);
    if (awaited.has(id) || ours(row)) dirtyRows.add(id);
    if ((awaited.has(id) || back) && !soon) {
      soon = true;
      client.defer(() => {
        soon = false;
        for (const t of taken) {
          const n = client.unburied(t);
          const up = n !== undefined && dug.get(t) !== n;
          if (n !== undefined) dug.set(t, n);
          if (!up || sure.has(t) || says(held(t))) continue;
          deadRows.delete(t);
          noNode.delete(t);
          cleaning.delete(t);
          for (const [k, b] of boxes) if (b.kind === "tree") markBox(k, true);
        }
        taken.clear();
        refresh();
      });
    }
  });
  for (const e of watching?.entries() ?? NONE) dirtyRows.add(e.row.id);
  refresh();

  const valueTables = new WeakMap<Column<any>, Table>();
  const valueTable = (of: Column<any>): Table => {
    let t = valueTables.get(of);
    if (!t) valueTables.set(of, (t = Object.freeze({ [W]: WHERE_COLUMN, v: of, e: raw(of.slot) })));
    return t;
  };

  const set = (state: Input<S>): Promise<void> => {
    if (heldOnly) throw new Error("what is asked about is read, not written");
    if (stopped) throw new Error("the document is closed");
    if (!client.may(scope, "write")) throw new Error("this client may not write there, or does not know yet that it may");
    refresh();
    markersGone.clear();
    const done = client.write(scope, (change) => write(change, state));
    for (const key of markersGone) garbage.delete(key);
    markersGone.clear();
    try {
      refresh();
    } catch (e) {
      queueMicrotask(() => {
        throw e;
      });
    }
    return done;
  };

  const write = (change: Change, state: Input<S>): void => {
    const deleting = new Set<string>();
    const spared = new Set<string>();
    const written = new Set<string>();
    const emptying = new Set<string>();
    const deleteRow = (id: string): void => {
      if (deleting.has(id) || spared.has(id)) return;
      deleting.add(id);
      change.delete(hex(id));
      const ks = owned.get(id);
      if (ks) for (const k of ks) for (const m of members.get(k) ?? NONE) deleteRow(m);
    };

    const writeValue = (of: Of, old: any, nv: any, id: string, made: boolean, where?: Uint8Array): void => {
      written.add(id);
      if (isMap(of)) {
        writeMap(of, old, nv, id, made, where);
        return;
      }
      const values: Record<string, unknown> = {};
      let some = false;
      if (!sameValue(of, nv, old) || made) {
        if (nv === undefined) values.e = EMPTY;
        else values.v = nv;
        some = true;
      }
      if (where) {
        values[W] = where;
        some = true;
      }
      if (some) change.set(hex(id), valueTable(of), values);
    };

    const make = (of: Of, value: any, where: Uint8Array): string => {
      if (isMap(of)) {
        const id = binaryOf(change.insert(of.writing, list, 0, { [W]: where }));
        writeMap(of, undefined, value, id, true);
        return id;
      }
      return binaryOf(change.insert(valueTable(of), list, 0, { [W]: where, v: value }));
    };

    const edit = (id: string, slot: number, nv: string): void => {
      change.edit(hex(id), slot, (t, fresh) => {
        const was = text.content(t);
        const now = utf8.encode(nv);
        let a = 0, z = 0;
        while (a < was.length && a < now.length && was[a] === now[a]) a++;
        while (a > 0 && ((a < was.length && (was[a] & 0xc0) === 0x80) || (a < now.length && (now[a] & 0xc0) === 0x80))) a--;
        while (z < was.length - a && z < now.length - a && was[was.length - 1 - z] === now[now.length - 1 - z]) z++;
        while (z > 0 && (was[was.length - z] & 0xc0) === 0x80) z--;
        if (was.length - a - z > 0) text.erase(t, a, was.length - a - z, fresh);
        if (now.length - a - z > 0) text.insert(t, a, now.subarray(a, now.length - z), fresh);
      });
    };

    const writeMap = (s: MapSchema, old: Obj | undefined, nv: Obj | undefined, id: string, made: boolean, where?: Uint8Array): void => {
      written.add(id);
      if (old === nv && !made && !where && !plain) return;
      const n: Obj = nv ?? {};
      const values: Record<string, unknown> = {};
      let some = false;
      if (where) {
        values[W] = where;
        some = true;
      }
      for (let i = 0; i < s.names.length; i++) {
        const c = s.columns[i];
        if (!c || c.who) continue;
        const name = s.names[i];
        const v = c.text && !made && n[name] === undefined ? "" : n[name], ov = old ? old[name] : undefined;
        if (c.text && made && (v === undefined || v === "") && (ov === undefined || ov === "")) continue;
        if (c.text && !made && typeof v === "string") {
          if (v !== ov && !(v === "" && ov === undefined)) edit(id, c.slot, v);
        } else if (!sameValue(c, v, ov) || made) {
          if (v !== undefined) {
            values[name] = v;
            some = true;
          } else if (ov !== undefined || (made && old !== undefined)) {
            values["\x01" + name] = EMPTY;
            some = true;
          }
        }
      }
      if (some) change.set(hex(id), s.writing, values);
      for (let i = 0; i < s.names.length; i++) {
        const b = s.boxes[i];
        if (b) writeBox(b, old ? old[s.names[i]] : undefined, n[s.names[i]], id, s.keys[i]);
      }
    };

    const writeBox = (b: Schema, old: any, nv: any, owner: string, field: string): void => {
      if (old === nv && old !== undefined && !plain) return;
      const key = keyOf(owner, field);
      const st = boxes.get(key);
      if (b.kind === "map") {
        const id = derive(owner + "\0" + field);
        const exists = alive(id) !== undefined && wheres.has(id);
        if (!exists) {
          change.set(hex(id), b.writing, { [W]: whereEncode(owner, field, MAP) });
          change.place(hex(id), list, 0);
        }
        writeMap(b, old, nv, id, !exists);
      } else if (b.kind === "list" && isMap(b.of)) {
        writeItems(b.of, b.slot, old, nv ?? NONE, owner, field, key, st && st.kind === "items" ? st : undefined);
      } else if (b.kind === "list") {
        const nw: readonly unknown[] = nv ?? NONE;
        const od: readonly unknown[] = old ?? NONE;
        const vs = st && st.kind === "values" ? st : undefined;
        const frames = vs ? vs.frames : [];
        let a = 0, z = 0;
        while (a < od.length && a < nw.length && sameValue(b.of, od[a], nw[a])) a++;
        while (z < od.length - a && z < nw.length - a && sameValue(b.of, od[od.length - 1 - z], nw[nw.length - 1 - z])) z++;
        change.edit(hex(owner), b.slot, (t, fresh) => {
          for (const id of vs ? vs.junk : NONE) text.remove(t, id, 1, fresh);
          for (let k = a; k < od.length - z; k++) {
            const f = frames[k];
            if (f.scattered) for (const id of f.scattered) text.remove(t, id, 1, fresh);
            else text.remove(t, f.first, f.count, fresh);
          }
          if (nw.length - a - z > 0) {
            const w = codec.writer();
            for (let k = a; k < nw.length - z; k++) codec.putBytes(w, b.of.encode(nw[k]));
            const prev = a > 0 ? frames[a - 1].last : "";
            text.after(t, prev, codec.written(w), fresh);
          }
        });
      } else if (b.kind === "record") {
        const nw: Obj = nv ?? {};
        const od: Obj = old ?? {};
        const keys = st && st.kind === "record" ? st.keys : new Map<string, string>();
        for (const [k, id] of keys) {
          if (own(nw, k) === undefined) {
            writeValue(b.of, own(od, k), isMap(b.of) ? {} : undefined, id, false, whereEncode(owner, field, ENTRY, "\0" + keyBytes(k)));
          }
        }
        for (const k of Object.keys(nw)) {
          const v = nw[k];
          if (v === undefined) continue;
          const id = keys.get(k);
          if (id !== undefined) {
            writeValue(b.of, own(od, k), v, id, false);
          } else {
            const kb = keyBytes(k);
            const entry = derive(owner + "\0" + field + "\0" + kb);
            const there = alive(entry) !== undefined;
            if (!there) change.place(hex(entry), list, 0);
            const stale = there ? buildValue(b.of, entry) : undefined;
            writeValue(b.of, stale, v, entry, true, whereEncode(owner, field, ENTRY, "\x01" + kb));
          }
        }
      } else {
        writeTree(b, old, nv ?? NONE, owner, field, key, st && st.kind === "tree" ? st : undefined);
      }
    };

    const writeItems = (of: MapSchema, slot: number, old: readonly Obj[] | undefined, nw: readonly any[], owner: string, field: string, key: string, st: Items | undefined): void => {
      const oldIds = st ? st.ids : NONE;
      const oldl: readonly Obj[] = old ?? NONE;
      const dups = st ? st.dups : new Set<string>();
      const shared = dups.size > 0;
      const gc = garbage.get(key);
      const dirt = gc !== undefined && gc.size > 0;
      const hexAt = (o: number): string => (oldl[o] !== undefined ? oldl[o].id : hex(oldIds[o]));
      const sameAt = (n: number, o: number): boolean => {
        const item = nw[n];
        return item === oldl[o] || (typeof item === "object" && item !== null && item.id !== undefined && item.id === hexAt(o));
      };
      const nn = nw.length, no = oldIds.length;
      const least = shared || plain ? 0 : Math.min(nn, no);
      let a = 0, z = 0;
      while (a < least && nw[a] === oldl[a]) a++;
      while (a < least && sameAt(a, a)) {
        a++;
        while (a < least && nw[a] === oldl[a]) a++;
      }
      while (z < least - a && nw[nn - 1 - z] === oldl[no - 1 - z]) z++;
      while (z < least - a && sameAt(nn - 1 - z, no - 1 - z)) {
        z++;
        while (z < least - a && nw[nn - 1 - z] === oldl[no - 1 - z]) z++;
      }
      for (let k = 0; k < a; k++) if (nw[k] !== oldl[k]) writeMap(of, oldl[k], nw[k], oldIds[k], false);
      for (let k = 0; k < z; k++) {
        const n = nn - 1 - k, o = no - 1 - k;
        if (nw[n] !== oldl[o]) writeMap(of, oldl[o], nw[n], oldIds[o], false);
      }
      const mid = no - z - a;
      if (mid === nn - z - a && mid >= 2 && !dirt && !shared && !plain) {
        let first = sameAt(a + mid - 1, a);
        let last = sameAt(a, a + mid - 1);
        for (let k = 1; k < mid && (first || last); k++) {
          first &&= sameAt(a + k - 1, a + k);
          last &&= sameAt(a + k, a + k - 1);
        }
        if (first || last) {
          const o = first ? a : a + mid - 1;
          const n = first ? a + mid - 1 : a;
          const id = oldIds[o];
          let marker = "";
          change.edit(hex(owner), slot, (t, fresh) => {
            text.remove(t, wheres.get(id)!.marker, 1, fresh);
            const after = first ? wheres.get(oldIds[a + mid - 1])!.marker : a > 0 ? wheres.get(oldIds[a - 1])!.marker : "";
            marker = text.after(t, after, MARK, fresh);
          });
          writeMap(of, oldl[o], nw[n], id, false, whereEncode(owner, field, ITEM, marker));
          for (let k = 1; k < mid; k++) {
            const nk = first ? a + k - 1 : a + k, oo = first ? a + k : a + k - 1;
            if (nw[nk] !== oldl[oo]) writeMap(of, oldl[oo], nw[nk], oldIds[oo], false);
          }
          return;
        }
      }
      const was = new Map<string, Obj>();
      const ownId = new Map<string, string>();
      const before = new Map<string, number>();
      for (let o = a; o < no - z; o++) {
        const item = oldl[o];
        if (item === undefined) continue;
        was.set(item.id, item);
        ownId.set(item.id, oldIds[o]);
        if (!dups.has(oldIds[o])) before.set(item.id, o);
      }
      const seq: string[] = [];
      const kept = new Set<string>();
      for (let n = a; n < nn - z; n++) {
        const id = nw[n]?.id;
        if (typeof id === "string" && was.has(id) && !kept.has(id)) {
          kept.add(id);
          seq.push(id);
        } else {
          seq.push("\x01" + n);
        }
      }
      if (seq.length === 0 && no - z === a && !dirt) return;
      const stay = staying(seq, before);
      const markers = new Map<string, string>();
      change.edit(hex(owner), slot, (t, fresh) => {
        if (gc) for (const m of gc) if (text.has(t, m)) text.remove(t, m, 1, fresh);
        markersGone.add(key);
        for (const h of was.keys()) if (!kept.has(h)) text.remove(t, wheres.get(ownId.get(h)!)!.marker, 1, fresh);
        for (let k = 0; k < seq.length; k++) if (!stay[k] && was.has(seq[k])) text.remove(t, wheres.get(ownId.get(seq[k])!)!.marker, 1, fresh);
        let prev = a > 0 ? wheres.get(oldIds[a - 1])!.marker : "";
        let k = 0;
        while (k < seq.length) {
          if (stay[k]) {
            prev = wheres.get(ownId.get(seq[k])!)!.marker;
            k++;
          } else {
            let j = k;
            while (j < seq.length && !stay[j]) j++;
            const first = text.after(t, prev, MARK.repeat(j - k), fresh);
            for (let m = k; m < j; m++) markers.set(seq[m], nextMarker(first, m - k));
            prev = markers.get(seq[j - 1])!;
            k = j;
          }
        }
      });
      for (const h of was.keys()) if (!kept.has(h)) deleteRow(ownId.get(h)!);
      for (let k = 0; k < seq.length; k++) {
        const h = seq[k];
        const item = nw[a + k];
        const m = markers.get(h);
        const where = m !== undefined ? whereEncode(owner, field, ITEM, m) : undefined;
        if (!was.has(h)) make(of, item, where!);
        else writeMap(of, was.get(h), item, ownId.get(h)!, false, where);
      }
    };

    const writeTree = (
      b: TreeSchema,
      old: readonly Obj[] | undefined,
      nw: readonly any[],
      owner: string,
      field: string,
      key: string,
      st: Extract<BoxState, { kind: "tree" }> | undefined,
    ): void => {
      const kids = st ? st.kids : new Map<string, string[]>();
      const hid = st ? st.hid : new Map<string, string[]>();
      const up = st ? st.up : new Map<string, string>();
      const sits = st ? st.sits : new Map<string, string>();
      const was = new Map<string, Obj>();
      const byHex = new Map<string, string>();
      const walk = (level: readonly Obj[] | undefined): void => {
        for (const n of level ?? NONE) {
          const id = binaryOf(n.id);
          byHex.set(n.id, id);
          was.set(id, n);
          walk(n.children);
        }
      };
      walk(old);
      const idOf = (n: any): string | undefined => (typeof n === "object" && n !== null && typeof n.id === "string" ? byHex.get(n.id) : undefined);
      const kept = new Set<string>();
      const mark = (level: readonly any[] | undefined): void => {
        for (const n of level ?? NONE) {
          const id = idOf(n);
          if (id !== undefined) kept.add(id);
          if (typeof n === "object" && n !== null) mark(n.children);
        }
      };
      mark(nw);
      for (const id of kept) spared.add(id);
      const gone = new Map<string, string[]>();
      const letGo = (parent: string, marker: string): void => {
        const row = parent === ZERO ? owner : parent;
        let g = gone.get(row);
        if (!g) gone.set(row, (g = []));
        g.push(marker);
      };
      const bury = (id: string): void => {
        for (const list of [kids.get(id) ?? NONE, hid.get(id) ?? NONE]) {
          for (const h of list) {
            if (!was.has(h) && !kept.has(h)) {
              deleteRow(h);
              bury(h);
            }
          }
        }
      };
      for (const id of members.get(key) ?? NONE) {
        const w = wheres.get(id);
        if (!kept.has(id) && w && was.has(id)) {
          const u = up.get(id);
          if (u !== undefined && sits.get(id) !== "" && alive(u === ZERO ? owner : u)) letGo(u, sits.get(id)!);
          deleteRow(id);
          bury(id);
        }
      }
      const target = new Map<string, string>();
      const aim = (level: readonly any[] | undefined, parent: string): void => {
        for (const n of level ?? NONE) {
          const id = idOf(n);
          const k = id !== undefined && kept.has(id);
          if (k) target.set(id, parent);
          aim(n?.children, k ? id : "\x01");
        }
      };
      aim(nw, ZERO);
      for (const [id, p] of target) {
        const u = up.get(id), s = sits.get(id);
        if (u !== undefined && u !== p && s !== undefined && s !== "") letGo(u, s);
      }
      const placed = new Set<string>();
      const place = (level: readonly any[] | undefined, parent: string): void => {
        const row = parent === ZERO ? owner : parent;
        const lv = level ?? NONE;
        const seq: string[] = [];
        const before = new Map<string, number>();
        const siblings = kids.get(parent) ?? NONE;
        for (let i = 0; i < siblings.length; i++) {
          const s = sits.get(siblings[i]);
          if (s !== "" && !(i > 0 && sits.get(siblings[i - 1]) === s)) before.set(siblings[i], i);
        }
        for (let i = 0; i < lv.length; i++) {
          const id = idOf(lv[i]);
          if (id !== undefined && kept.has(id) && !placed.has(id)) {
            placed.add(id);
            seq.push(id);
          } else {
            seq.push("\x01" + i);
          }
        }
        let same = !plain && !gone.has(row) && seq.length === siblings.length;
        for (let i = 0; same && i < seq.length; i++) same = before.get(seq[i]) === i;
        const markers = new Map<string, string>();
        if (!same) {
          const stay = staying(seq, before);
          change.edit(hex(row), b.slot, (t, fresh) => {
            for (const m of gone.get(row) ?? NONE) text.remove(t, m, 1, fresh);
            gone.delete(row);
            for (let i = 0; i < seq.length; i++) if (!stay[i] && before.has(seq[i])) text.remove(t, sits.get(seq[i])!, 1, fresh);
            let prev = "";
            let i = 0;
            while (i < seq.length) {
              if (stay[i]) {
                prev = sits.get(seq[i])!;
                i++;
              } else {
                let j = i;
                while (j < seq.length && !stay[j]) j++;
                const first = text.after(t, prev, MARK.repeat(j - i), fresh);
                for (let k = i; k < j; k++) markers.set(seq[k], nextMarker(first, k - i));
                prev = markers.get(seq[j - 1])!;
                i = j;
              }
            }
          });
        }
        for (let i = 0; i < seq.length; i++) {
          const id = seq[i];
          const n = lv[i];
          const marker = markers.get(id);
          if (!was.has(id)) {
            const made = make(b.of, n, whereEncode(owner, field, NODE, parent + marker! + ZERO + NOWHERE));
            place(n?.children, made);
          } else {
            let where: Uint8Array | undefined;
            const w = wheres.get(id);
            if (marker === undefined && w && (w.parent !== parent || w.marker !== sits.get(id))) {
              where = whereEncode(owner, field, NODE, parent + sits.get(id)! + ZERO + NOWHERE);
            }
            if (marker !== undefined) {
              const u = up.get(id), s = sits.get(id);
              const back = u !== undefined && s !== "" ? s! : NOWHERE;
              where = whereEncode(owner, field, NODE, parent + marker + (u ?? ZERO) + back);
            }
            writeMap(b.of, was.get(id), n, id, false, where);
            place(n.children, id);
          }
        }
      };
      place(nw, ZERO);
      for (const [row, markers] of gone) {
        if (alive(row)) {
          change.edit(hex(row), b.slot, (t, fresh) => {
            for (const m of markers) text.remove(t, m, 1, fresh);
          });
        }
      }
    };

    const root = derive("");
    const exists = alive(root) !== undefined && wheres.has(root);
    if (!exists) {
      change.set(hex(root), schema.writing, { [W]: whereEncode(ZERO, "", MAP) });
      change.place(hex(root), list, 0);
    }
    writeMap(schema, current, state as Obj, root, !exists);
    const empty = (id: string): void => {
      if (written.has(id) || emptying.has(id)) return;
      emptying.add(id);
      for (const k of owned.get(id) ?? NONE) {
        for (const m of members.get(k) ?? NONE) {
          if (written.has(m)) continue;
          const w = wheres.get(m);
          if (w && w.kind === MAP) empty(m);
          else if (w && w.kind === ENTRY && m === derive(w.owner + "\0" + w.field + "\0" + w.key)) {
            if (w.present) change.set(hex(m), WINDOW, { [W]: whereEncode(w.owner, w.field, ENTRY, "\0" + w.key) });
            empty(m);
          } else deleteRow(m);
        }
      }
    };
    for (const id of stuffed) empty(id);
    for (const id of cleaning) {
      for (const k of owned.get(id) ?? NONE) for (const m of members.get(k) ?? NONE) deleteRow(m);
    }
  };

  const mirror: Mirror<S> = Object.freeze({
    get state(): Doc<S> {
      return current as Doc<S>;
    },
    get status(): "loading" | "ready" {
      return client.ready ? "ready" : "loading";
    },
    set,
    update(f: (draft: Draft<S>) => void): Promise<void> {
      if (heldOnly) throw new Error("what is asked about is read, not written");
      if (stopped) throw new Error("the document is closed");
      refresh();
      const drafts = new Drafts();
      const d = drafts.map(schema, current, undefined);
      f(d as unknown as Draft<S>);
      return set(drafts.finishMap(d, schema, undefined) as Input<S>);
    },
    close(): void {
      if (stopped) return;
      stopped = true;
      unfollow();
      watching?.stop();
    },
  });
  sizes.set(mirror, () => {
    const all: Record<string, ReadonlyMap<unknown, unknown> | ReadonlySet<unknown>> = { nodes, schemaOf, seen, tnodes, boxes, changedIn, movedIn, dirtyBox, versions, dirtyNode, owned, members, cleaning, stuffed, standing, standingIn, treeUp, garbage, remade };
    let ownedKeys = 0;
    for (const ks of owned.values()) ownedKeys += ks.size;
    return { ...Object.fromEntries(Object.entries(all).map(([name, t]) => [name, t.size])), ownedKeys };
  });
  const whole = (owner: string, field: string, on: boolean): void => {
    const k = keyOf(owner, field);
    if (complete.has(k) !== on) {
      if (on) complete.add(k);
      else complete.delete(k);
      markBox(k, true);
    }
  };
  return { mirror, refresh, derive, mark: (id) => void dirtyRows.add(id), complete: whole, current: () => current };
}

export type Path<S extends MapSchema<any>> = S extends MapSchema<infer F> ? PathIn<F> : never;
type PathIn<F> = {
  [K in keyof F & string]: F[K] extends MapSchema<infer G>
    ? readonly [K, ...PathIn<G>]
    : F[K] extends { readonly kind: "list" | "record" | "tree"; readonly of: MapSchema<infer G> }
      ? readonly [K] | readonly [K, string, ...PathIn<G>]
      : F[K] extends RecordSchema<any>
        ? readonly [K]
        : never;
}[keyof F & string];

export type At<S extends MapSchema<any>, P> = S extends MapSchema<infer F> ? BoxAt<F, P> : never;
type BoxAt<F, P> = P extends readonly [infer K extends keyof F, ...infer R]
  ? R extends readonly []
    ? F[K]
    : F[K] extends MapSchema<infer G>
      ? BoxAt<G, R>
      : R extends readonly [string, ...infer R2]
        ? F[K] extends { readonly of: MapSchema<infer G> }
          ? BoxAt<G, R2>
          : never
        : never
  : never;

type OfRows<F> = { [K in keyof F]: F[K] extends RecordSchema<any> | TreeSchema<any> | ListSchema<MapSchema<any>> ? K : never }[keyof F];
type GivenField<X> = X extends MapSchema<infer G> ? GivenMap<G> : FieldDoc<X>;
type GivenMap<F> = Flat<
  { readonly id: string } & { readonly [K in Exclude<Always<F>, OfRows<F>>]: GivenField<F[K]> } & {
    readonly [K in Exclude<keyof F, Always<F>>]?: FieldDoc<F[K]>;
  }
>;
type GivenNode<N> = N extends MapSchema<infer F> ? Flat<GivenMap<F> & { readonly children: readonly GivenNode<N>[] }> : never;

export type Given<B> =
  B extends ListSchema<infer O>
    ? O extends MapSchema<infer F>
      ? GivenMap<F>
      : never
    : B extends RecordSchema<infer O>
      ? O extends MapSchema<infer F>
        ? GivenMap<F>
        : ValueOf<O>
      : B extends TreeSchema<infer N>
        ? GivenNode<N>
        : never;

export interface Asked {
  readonly where?: Condition;
  readonly order?: readonly string[];
  readonly offset?: number;
  readonly limit?: number;
  readonly fromEnd?: boolean;
  readonly totals?: { readonly [name: string]: Total };
}

export interface Found<B = Schema> {
  readonly rows: readonly Given<B>[];
  readonly keys: B extends RecordSchema<any> ? readonly string[] : undefined;
  readonly status: Answer["status"];
  readonly total: number;
  readonly first: number;
  readonly totals: Answer["totals"];
}

interface Place {
  owner: string;
  field: string;
  box: ListSchema | RecordSchema | TreeSchema;
  chain: string[];
  trees: { owner: string; field: string }[];
}

const ID = /^[0-9a-f]{32}$/;

function placeOf(schema: MapSchema, path: readonly string[], derive: (parts: string) => string): Place {
  if (!Array.isArray(path) || path.length === 0) throw new Error("a path names what is asked about");
  let s = schema;
  let owner = derive("");
  const chain = [owner], trees: Place["trees"] = [];
  for (let i = 0; ; ) {
    const name = path[i];
    const at = typeof name === "string" ? s.at.get(name) : undefined;
    const b = at !== undefined ? s.boxes[at] : undefined;
    if (at === undefined || !b) throw new Error(`there is no ${String(name)} to ask about`);
    const field = s.keys[at];
    if (b.kind === "map") {
      if (i === path.length - 1) throw new Error("a map is not asked about, but what is in it");
      owner = derive(owner + "\0" + field);
      chain.push(owner);
      s = b;
      i++;
    } else if (i === path.length - 1) {
      if (b.kind === "list" && !isMap(b.of)) throw new Error("a list of values is in one row: it is read, not asked about");
      if (b.kind === "tree") trees.push({ owner, field });
      return { owner, field, box: b, chain, trees };
    } else {
      if (!isMap(b.of)) throw new Error(`what is in ${name} holds nothing`);
      const k = path[i + 1];
      if (typeof k !== "string") throw new Error(`${name} is followed by a key or an id`);
      if (b.kind !== "record" && !ID.test(k)) throw new Error(`${k} is no id of what is in ${name}`);
      const id = b.kind === "record" ? derive(owner + "\0" + field + "\0" + keyBytes(k)) : binaryOf(k);
      if (b.kind === "tree") trees.push({ owner, field });
      chain.push(id);
      owner = id;
      s = b.of;
      i += 2;
    }
  }
}

function atPath(schema: MapSchema, state: Obj, path: readonly string[]): unknown {
  const find = (level: readonly Obj[] | undefined, id: string): Obj | undefined => {
    for (const n of level ?? NONE) {
      if (n.id === id) return n;
      const inside = n.children ? find(n.children, id) : undefined;
      if (inside) return inside;
    }
    return undefined;
  };
  let s = schema;
  let v: any = state;
  let i = 0;
  while (v !== undefined && i < path.length) {
    const name = path[i];
    const b = s.boxes[s.at.get(name)!]!;
    v = v[name];
    if (b.kind === "map") {
      s = b;
      i++;
    } else if (i === path.length - 1) {
      return v;
    } else {
      const k = path[i + 1];
      v = v === undefined ? undefined : b.kind === "record" ? own(v, k) : find(v, k);
      s = b.of as MapSchema;
      i += 2;
    }
  }
  return v;
}

const BYTES_COLUMN: Column<Uint8Array> = Object.freeze({ slot: WHERE, text: false, is: "bytes", encode: same, decode: same });
const BY_WHERE: Table = Object.freeze({ [W]: BYTES_COLUMN });

function ofRows(b: Schema): boolean {
  return b.kind === "record" || b.kind === "tree" || (b.kind === "list" && isMap(b.of));
}

function mapsWithin(s: MapSchema, id: string, derive: (parts: string) => string, into: string[]): void {
  for (let i = 0; i < s.names.length; i++) {
    const b = s.boxes[i];
    if (b && b.kind === "map") {
      const inner = derive(id + "\0" + s.keys[i]);
      into.push(inner);
      mapsWithin(b, inner, derive, into);
    }
  }
}

const KIND_OF = { list: ITEM, record: ENTRY, tree: NODE } as const;
const LOADING: Found<any> = Object.freeze({ rows: NONE, keys: undefined, status: "loading", total: 0, first: 0, totals: Object.freeze({}) });

export function ask<S extends MapSchema<any>, const P extends Path<S>>(
  client: Client,
  options: { scope: number; name: string; schema: S },
  path: P,
  asking: Asked,
  observer: (found: Found<At<S, P>>) => void,
): Asking {
  const { scope, schema } = options;
  if (schema?.kind !== "map") throw new Error("a document is a map");
  const steps: readonly string[] = path;
  const kind = placeOf(schema, steps, () => ZERO).box.kind;
  const list = "mirror/" + options.name;
  const doc = opened(client, options, undefined, true);
  const say = observer as (found: Found<any>) => void;
  let stopped = false;
  const given = new WeakMap<Obj, Obj>();
  const give = (s: MapSchema, v: Obj, tree: TreeSchema | undefined): Obj => {
    let out = given.get(v);
    if (out) return out;
    const made: Record<string, unknown> = {};
    for (const k of Object.keys(v)) {
      const at = s.at.get(k);
      const b = at !== undefined ? s.boxes[at] : undefined;
      if (k === "children" && tree) made.children = Object.freeze((v.children as readonly Obj[]).map((n) => give(tree.of, n, tree)));
      else if (b && b.kind === "map") made[k] = give(b, v[k], undefined);
      else if (!(b && ofRows(b))) made[k] = v[k];
    }
    out = Object.freeze(made);
    given.set(v, out);
    return out;
  };
  const questions: Asking[] = [];
  const answers = new Map<string, Answer<any>>();
  let place: Place | undefined;
  let last: Found<any> = kind === "record" ? Object.freeze({ ...LOADING, keys: NOBODY }) : LOADING;
  let wasNamed = new Set<string>();

  const tell = (): void => {
    if (stopped || !place) return;
    const p = place;
    const named = new Set<string>();
    for (const a of answers.values()) {
      for (const r of a.rows) {
        const id = binaryOf(r.id);
        named.add(id);
        doc.mark(id);
      }
    }
    for (const id of wasNamed) if (!named.has(id)) doc.mark(id);
    wasNamed = named;
    p.trees.forEach((t, i) => {
      const first = answers.get(`tree ${i} 0`);
      let full = first !== undefined && first.status === "ready";
      for (let k = 1; full && k * 1000 < first!.total; k++) full = answers.get(`tree ${i} ${k}`)?.status === "ready";
      doc.complete(t.owner, t.field, full);
    });
    doc.refresh();
    const found = answers.get("found");
    let status: Found["status"] = found ? found.status : "loading";
    for (const a of answers.values()) {
      if (a.status !== "ready" && status === "ready") status = a.status === "denied" || a.status === "faulty" ? a.status : "loading";
    }
    const shown = new Map<string, unknown>();
    const keyOf = new Map<string, string>();
    const box = atPath(schema, doc.current(), steps);
    if (p.box.kind === "record") {
      for (const k of Object.keys((box as Obj | undefined) ?? {})) {
        const id = codec.hex(doc.derive(p.owner + "\0" + p.field + "\0" + keyBytes(k)));
        shown.set(id, (box as Obj)[k]);
        keyOf.set(id, k);
      }
    } else {
      const walk = (level: readonly Obj[] | undefined): void => {
        for (const n of level ?? NONE) {
          shown.set(n.id, n);
          if (n.children) walk(n.children);
        }
      };
      walk(box as readonly Obj[] | undefined);
    }
    const rows: unknown[] = [], keys: string[] = [];
    const of = p.box.of;
    const tree = p.box.kind === "tree" ? p.box : undefined;
    for (const r of found ? found.rows : NONE) {
      const v = shown.get(r.id);
      if (v !== undefined) {
        rows.push(isMap(of) ? give(of, v as Obj, tree) : v);
        const k = keyOf.get(r.id);
        if (k !== undefined) keys.push(k);
      }
    }
    const answer: Found<any> = Object.freeze({
      rows: Object.freeze(rows),
      keys: p.box.kind === "record" ? Object.freeze(keys) : undefined,
      status,
      total: found ? found.total : 0,
      first: found ? found.first : 0,
      totals: found ? found.totals : LOADING.totals,
    });
    if (
      last.status === answer.status &&
      last.total === answer.total &&
      last.first === answer.first &&
      (last.totals === answer.totals || (Object.keys(last.totals).length === 0 && Object.keys(answer.totals).length === 0)) &&
      sameList(last.rows, answer.rows) &&
      (last.keys === answer.keys || sameList(last.keys, answer.keys!))
    ) {
      return;
    }
    last = answer;
    say(answer);
  };

  const kept = (into: Asking[], q: Asking): Asking => {
    if (stopped) q.stop();
    else into.push(q);
    return q;
  };

  let byId: Asking[] = [];
  let byIdOf = "";
  const withinMaps = (ids: string[]): void => {
    ids.sort();
    const now = ids.join("");
    if (now === byIdOf) return;
    byIdOf = now;
    for (const q of byId) q.stop();
    byId = [];
    for (const k of [...answers.keys()]) if (k.startsWith("maps ")) answers.delete(k);
    for (let n = 0; n * 1000 < ids.length; n++) {
      const part = ids.slice(n * 1000, (n + 1) * 1000).map((id) => codec.hex(id));
      kept(
        byId,
        client.ask({ scope, table: BY_WHERE, where: where.all(where.inList(list), where.ids(part)), limit: 1000 }, (a) => {
          answers.set(`maps ${n}`, a);
          tell();
        }),
      );
      if (stopped) return;
    }
  };

  const mapsOfGiven = (): void => {
    const p = place;
    if (!p || !isMap(p.box.of)) return;
    const ids: string[] = [];
    for (const r of answers.get("found")?.rows ?? NONE) mapsWithin(p.box.of, binaryOf(r.id), doc.derive, ids);
    if (p.box.kind === "tree") {
      const mine = `tree ${p.trees.length - 1} `;
      for (const [name, a] of answers) if (name.startsWith(mine)) for (const r of a.rows) mapsWithin(p.box.of, binaryOf(r.id), doc.derive, ids);
    }
    withinMaps(ids);
  };

  let found: Asking | undefined;
  let moved: { offset: number; limit: number | undefined } | undefined;
  const start = (): boolean => {
    if (place || stopped) return true;
    if (!client.scopeKey(scope)) return false;
    const p = placeOf(schema, steps, doc.derive);
    place = p;
    const b = p.box;
    const columns: Record<string, Column<any>> = { [W]: BYTES_COLUMN };
    if (isMap(b.of)) {
      for (let i = 0; i < b.of.names.length; i++) {
        const c = b.of.columns[i];
        if (c) columns[b.of.names[i]] = c;
      }
    } else {
      columns.value = b.of;
    }
    const within = whereEncode(p.owner, p.field, KIND_OF[b.kind], b.kind === "record" ? "\x01" : "");
    found = kept(
      questions,
      client.ask(
        {
          scope,
          table: columns,
          where: where.all(where.inList(list), where.begins(W, within), asking.where ?? where.all()),
          order: asking.order,
          offset: asking.offset,
          limit: asking.limit,
          fromEnd: asking.fromEnd,
          totals: asking.totals,
        },
        (a) => {
          answers.set("found", a);
          mapsOfGiven();
          tell();
        },
      ),
    );
    if (stopped) return true;
    if (moved) found.move(moved.offset, moved.limit);
    kept(
      questions,
      client.ask({ scope, table: BY_WHERE, where: where.all(where.inList(list), where.ids(p.chain.map((id) => codec.hex(id)))), limit: 1000 }, (a) => {
        answers.set("chain", a);
        tell();
      }),
    );
    if (stopped) return true;
    p.trees.forEach((t, i) => {
      const pages = new Set<number>();
      const page = (n: number): void => {
        if (stopped) return;
        pages.add(n);
        kept(
          questions,
          client.ask(
            {
              scope,
              table: BY_WHERE,
              where: where.all(where.inList(list), where.begins(W, whereEncode(t.owner, t.field, NODE))),
              offset: n * 1000,
              limit: 1000,
            },
            (a) => {
              answers.set(`tree ${i} ${n}`, a);
              for (let k = n + 1; k * 1000 < a.total; k++) if (!pages.has(k)) page(k);
              mapsOfGiven();
              tell();
            },
          ),
        );
      };
      page(0);
    });
    return true;
  };

  const loading = last;
  const refused = Object.freeze({ ...loading, status: "denied" as const });
  const denied = () => client.ready && !client.scopeKey(scope);
  let saidDenied = denied();
  say((last = saidDenied ? refused : loading));
  let unwait: (() => void) | undefined;
  if (!start()) {
    let started = false;
    const off = client.on("status", () => {
      if (started || stopped) return;
      if (!start()) {
        if (denied() !== saidDenied) say((last = (saidDenied = !saidDenied) ? refused : loading));
        return;
      }
      started = true;
      unwait?.();
      unwait = undefined;
    });
    if (!started) unwait = off;
    else off();
  }

  return Object.freeze({
    move(offset: number, limit?: number): void {
      if (found) found.move(offset, limit);
      else moved = { offset, limit };
    },
    stop(): void {
      if (stopped) return;
      stopped = true;
      unwait?.();
      unwait = undefined;
      for (const q of questions) q.stop();
      for (const q of byId) q.stop();
      doc.mirror.close();
    },
  });
}

const STATE = Symbol("draft");
const DELETED: unique symbol = Symbol("deleted");

interface MapDraftState {
  kind: "map";
  drafts: Drafts;
  orig: Obj;
  schema: MapSchema;
  tree: TreeSchema | undefined;
  writes: Map<string, unknown> | undefined;
  kids: Map<string, object> | undefined;
  done: Obj | undefined;
}

interface ListDraftState {
  kind: "list";
  drafts: Drafts;
  orig: readonly unknown[];
  elem: MapSchema | undefined;
  tree: TreeSchema | undefined;
  target: unknown[];
  copied: boolean;
  touched: Set<number> | undefined;
  was?: Set<unknown>;
}

interface RecordDraftState {
  kind: "record";
  drafts: Drafts;
  orig: Obj;
  of: Of;
  writes: Map<string, unknown> | undefined;
  touched: Set<string> | undefined;
}

type DraftState = MapDraftState | ListDraftState | RecordDraftState;

function stateOf(v: unknown): DraftState | undefined {
  return typeof v === "object" && v !== null ? ((v as { [STATE]?: DraftState })[STATE] ?? undefined) : undefined;
}

function indexOfKey(key: string): number {
  const n = key.length;
  if (n === 0 || n > 10) return -1;
  const c = key.charCodeAt(0);
  if (c < 48 || c > 57 || (c === 48 && n > 1)) return -1;
  let v = 0;
  for (let i = 0; i < n; i++) {
    const d = key.charCodeAt(i) - 48;
    if (d < 0 || d > 9) return -1;
    v = v * 10 + d;
  }
  return v < 4294967295 ? v : -1;
}

const field = (value: unknown): PropertyDescriptor => ({ value, writable: true, enumerable: true, configurable: true });

const mapHandler: ProxyHandler<{ [STATE]: MapDraftState }> = {
  get(target, key, receiver) {
    const st = target[STATE];
    if (typeof key !== "string") return key === STATE ? st : Reflect.get(target, key, receiver);
    return st.drafts.mapGet(st, key);
  },
  set(target, key, value) {
    if (typeof key !== "string") return Reflect.set(target, key, value);
    const st = target[STATE];
    (st.writes ??= new Map()).set(key, value);
    return true;
  },
  defineProperty(target, key, desc) {
    if (typeof key !== "string" || !("value" in desc)) return Reflect.defineProperty(target, key, desc);
    const st = target[STATE];
    (st.writes ??= new Map()).set(key, desc.value);
    return true;
  },
  deleteProperty(target, key) {
    if (typeof key !== "string") return Reflect.deleteProperty(target, key);
    const st = target[STATE];
    (st.writes ??= new Map()).set(key, DELETED);
    return true;
  },
  has(target, key) {
    if (typeof key !== "string") return key !== STATE && Reflect.has(target, key);
    const st = target[STATE];
    const w = st.writes?.get(key);
    return w !== undefined ? w !== DELETED : st.writes?.has(key) ? false : key in st.orig;
  },
  ownKeys(target) {
    const st = target[STATE];
    const keys = new Set(Object.keys(st.orig));
    if (st.writes) for (const [k, w] of st.writes) w === DELETED || w === undefined ? keys.delete(k) : keys.add(k);
    return [...keys];
  },
  getOwnPropertyDescriptor(target, key) {
    if (typeof key !== "string") return key === STATE ? undefined : Reflect.getOwnPropertyDescriptor(target, key);
    const st = target[STATE];
    const v = st.drafts.mapGet(st, key);
    return v !== undefined || Object.hasOwn(st.orig, key) || st.writes?.has(key) ? field(v) : undefined;
  },
};

const recordHandler: ProxyHandler<{ [STATE]: RecordDraftState }> = {
  get(target, key) {
    const st = target[STATE];
    if (typeof key !== "string") return key === STATE ? st : undefined;
    return st.drafts.recordGet(st, key);
  },
  set(target, key, value) {
    if (typeof key !== "string") return false;
    const st = target[STATE];
    (st.writes ??= new Map()).set(key, value);
    return true;
  },
  defineProperty(target, key, desc) {
    if (typeof key !== "string" || !("value" in desc)) return false;
    const st = target[STATE];
    (st.writes ??= new Map()).set(key, desc.value);
    return true;
  },
  deleteProperty(target, key) {
    if (typeof key !== "string") return true;
    const st = target[STATE];
    (st.writes ??= new Map()).set(key, DELETED);
    return true;
  },
  has(target, key) {
    if (typeof key !== "string") return false;
    return target[STATE].drafts.recordGet(target[STATE], key) !== undefined;
  },
  ownKeys(target) {
    const st = target[STATE];
    const keys = new Set(Object.keys(st.orig));
    if (st.writes) for (const [k, w] of st.writes) w === DELETED || w === undefined ? keys.delete(k) : keys.add(k);
    return [...keys];
  },
  getOwnPropertyDescriptor(target, key) {
    if (typeof key !== "string") return undefined;
    const v = target[STATE].drafts.recordGet(target[STATE], key);
    return v !== undefined ? field(v) : undefined;
  },
};

type Listy = { [STATE]: ListDraftState };
function changed(self: Listy): unknown[] {
  const st = self[STATE];
  if (!st.copied) {
    st.copied = true;
    st.touched = undefined;
    for (const x of st.orig) st.target.push(x);
  }
  return st.target;
}
const LIST_METHODS: { readonly [name: string]: Function } = Object.assign(Object.create(null), {
  push(this: Listy, ...items: unknown[]) {
    return changed(this).push(...items);
  },
  pop(this: Listy) {
    const st = this[STATE];
    return st.drafts.taken(st, changed(this).pop());
  },
  shift(this: Listy) {
    const st = this[STATE];
    return st.drafts.taken(st, changed(this).shift());
  },
  unshift(this: Listy, ...items: unknown[]) {
    return changed(this).unshift(...items);
  },
  splice(this: Listy, ...args: [number, number, ...unknown[]]) {
    const st = this[STATE];
    return changed(this)
      .splice(...args)
      .map((x) => st.drafts.taken(st, x));
  },
  sort(this: Listy, compare?: (x: unknown, y: unknown) => number) {
    const st = this[STATE];
    const t = changed(this);
    if (compare) t.sort((x, y) => compare(st.drafts.item(st, x), st.drafts.item(st, y)));
    else t.sort();
    return this;
  },
  reverse(this: Listy) {
    changed(this).reverse();
    return this;
  },
  fill(this: Listy, value: unknown, start?: number, end?: number) {
    changed(this).fill(value, start, end);
    return this;
  },
  copyWithin(this: Listy, at: number, start: number, end?: number) {
    changed(this).copyWithin(at, start, end);
    return this;
  },
});

const listHandler: ProxyHandler<unknown[] & Listy> = {
  get(target, key, receiver) {
    const st = target[STATE];
    if (typeof key === "string") {
      const i = indexOfKey(key);
      if (i >= 0) return st.drafts.listGet(st, i);
      if (key === "length") return st.copied ? target.length : st.orig.length;
      const m = LIST_METHODS[key];
      if (m) return m;
    } else if (key === STATE) {
      return st;
    }
    return Reflect.get(target, key, receiver);
  },
  set(target, key, value) {
    if (typeof key === "string") changed(target);
    return Reflect.set(target, key, value);
  },
  defineProperty(target, key, desc) {
    if (typeof key === "string") changed(target);
    return Reflect.defineProperty(target, key, desc);
  },
  deleteProperty(target, key) {
    if (typeof key === "string") changed(target);
    return Reflect.deleteProperty(target, key);
  },
  has(target, key) {
    const st = target[STATE];
    if (typeof key === "string" && !st.copied) {
      const i = indexOfKey(key);
      if (i >= 0) return i < st.orig.length;
    }
    return key !== STATE && Reflect.has(target, key);
  },
  ownKeys(target) {
    const st = target[STATE];
    if (st.copied) return Reflect.ownKeys(target).filter((k) => k !== STATE);
    const keys: string[] = [];
    for (let i = 0; i < st.orig.length; i++) keys.push(String(i));
    keys.push("length");
    return keys;
  },
  getOwnPropertyDescriptor(target, key) {
    const st = target[STATE];
    if (key === STATE) return undefined;
    if (typeof key === "string" && !st.copied) {
      const i = indexOfKey(key);
      if (i >= 0) return i < st.orig.length ? field(st.drafts.listGet(st, i)) : undefined;
      if (key === "length") return { value: st.orig.length, writable: true, enumerable: false, configurable: false };
    }
    const d = Reflect.getOwnPropertyDescriptor(target, key);
    if (d && typeof key === "string" && indexOfKey(key) >= 0) d.value = st.drafts.listGet(st, indexOfKey(key));
    return d;
  },
};

class Drafts {
  #of = new Map<object, object>();

  map(s: MapSchema, orig: Obj, tree: TreeSchema | undefined): object {
    const st: MapDraftState = { kind: "map", drafts: this, orig, schema: s, tree, writes: undefined, kids: undefined, done: undefined };
    return new Proxy({ [STATE]: st }, mapHandler);
  }

  #box(b: Schema, v: object): object {
    if (b.kind === "map") return this.map(b, v as Obj, undefined);
    if (b.kind === "record") {
      const st: RecordDraftState = { kind: "record", drafts: this, orig: v as Obj, of: b.of, writes: undefined, touched: undefined };
      return new Proxy({ [STATE]: st }, recordHandler);
    }
    const elem = b.kind === "tree" ? b.of : isMap(b.of) ? b.of : undefined;
    const target = [] as unknown as unknown[] & Listy;
    target[STATE] = { kind: "list", drafts: this, orig: v as unknown[], elem, tree: b.kind === "tree" ? b : undefined, target, copied: false, touched: undefined };
    return new Proxy(target, listHandler);
  }

  item(st: ListDraftState, x: unknown): unknown {
    if (!st.elem || typeof x !== "object" || x === null || !built.has(x)) return x;
    let d = this.#of.get(x);
    if (!d) this.#of.set(x, (d = this.map(st.elem, x as Obj, st.tree)));
    return d;
  }

  taken(st: ListDraftState, x: unknown): unknown {
    if (!st.elem && typeof x === "object" && x !== null && this.#was(st).has(x)) return structuredClone(x);
    return this.item(st, x);
  }

  mapGet(st: MapDraftState, key: string): unknown {
    const w = st.writes?.get(key);
    if (w !== undefined || st.writes?.has(key)) return w === DELETED ? undefined : w;
    const v = st.orig[key];
    const i = st.schema.at.get(key);
    const b = i !== undefined ? st.schema.boxes[i] : key === "children" ? st.tree : undefined;
    if (!b && i !== undefined && typeof v === "object" && v !== null && st.schema.columns[i]) {
      const copy = structuredClone(v);
      (st.writes ??= new Map()).set(key, copy);
      return copy;
    }
    if (!b || typeof v !== "object" || v === null || !built.has(v)) return v;
    let d = st.kids?.get(key);
    if (!d) (st.kids ??= new Map()).set(key, (d = this.#box(b, v)));
    return d;
  }

  listGet(st: ListDraftState, i: number): unknown {
    if (!st.elem) {
      const x = st.copied ? st.target[i] : st.orig[i];
      if (typeof x !== "object" || x === null || !this.#was(st).has(x)) return x;
      const copy = structuredClone(x);
      changed(st.target as unknown as Listy)[i] = copy;
      return copy;
    }
    if (st.copied) return this.item(st, st.target[i]);
    const x = st.orig[i];
    if (typeof x === "object" && x !== null) (st.touched ??= new Set()).add(i);
    return this.item(st, x);
  }

  #was(st: ListDraftState): Set<unknown> {
    return (st.was ??= new Set(st.orig.filter((x) => typeof x === "object" && x !== null)));
  }

  recordGet(st: RecordDraftState, key: string): unknown {
    const w = st.writes?.get(key);
    if (w !== undefined || st.writes?.has(key)) return w === DELETED ? undefined : w;
    const v = own(st.orig, key);
    if (!isMap(st.of) && typeof v === "object" && v !== null) {
      const copy = structuredClone(v);
      (st.writes ??= new Map()).set(key, copy);
      return copy;
    }
    if (!isMap(st.of) || typeof v !== "object" || v === null || !built.has(v)) return v;
    (st.touched ??= new Set()).add(key);
    let d = this.#of.get(v);
    if (!d) this.#of.set(v, (d = this.map(st.of, v, undefined)));
    return d;
  }

  #finishDraft(st: MapDraftState): Obj {
    if (st.done) return st.done;
    const { orig, schema: s, tree, writes, kids } = st;
    if (!writes && !kids) return orig;
    const value = (name: string, b: Schema | undefined): unknown => {
      if (writes?.has(name)) {
        const w = writes.get(name);
        return w === DELETED ? undefined : b ? this.finish(w, b) : w;
      }
      const k = kids?.get(name);
      return k !== undefined ? this.finish(k, b!) : orig[name];
    };
    const n = s.names.length;
    const parts = new Array(n);
    let whole = true;
    for (let i = 0; i < n; i++) {
      parts[i] = value(s.names[i], s.boxes[i]);
      whole &&= Object.is(parts[i], orig[s.names[i]]);
    }
    const children = tree ? value("children", tree) : undefined;
    if (tree) whole &&= children === orig.children;
    if (whole) return (st.done = orig);
    const out: Record<string, unknown> = { id: orig.id };
    for (let i = 0; i < n; i++) if (parts[i] !== undefined) out[s.names[i]] = parts[i];
    if (children !== undefined) out.children = children;
    return (st.done = out);
  }

  finishMap(v: unknown, s: MapSchema, tree: TreeSchema | undefined): unknown {
    if (typeof v !== "object" || v === null) return v;
    const st = stateOf(v);
    if (st) return st.kind === "map" ? this.#finishDraft(st) : st.kind === "list" ? this.#finishList(st) : this.#finishRecord(st);
    const d = this.#of.get(v);
    if (d) return this.#finishDraft(stateOf(d) as MapDraftState);
    if (built.has(v)) return v;
    let out: Record<string, unknown> | undefined;
    const o = v as Obj;
    for (let i = 0; i < s.names.length; i++) {
      const b = s.boxes[i];
      const x = b ? o[s.names[i]] : undefined;
      if (x === undefined) continue;
      const y = this.finish(x, b!);
      if (y !== x) (out ??= { ...o })[s.names[i]] = y;
    }
    if (tree && o.children !== undefined) {
      const y = this.finish(o.children, tree);
      if (y !== o.children) (out ??= { ...o }).children = y;
    }
    return out ?? v;
  }

  finish(v: unknown, b: Schema): unknown {
    if (b.kind === "map") return this.finishMap(v, b, undefined);
    if (typeof v !== "object" || v === null) return v;
    const st = stateOf(v);
    if (st?.kind === "list") return this.#finishList(st);
    if (st?.kind === "record") return this.#finishRecord(st);
    if (st?.kind === "map" || built.has(v)) return st ? this.#finishDraft(st) : v;
    if (b.kind === "record") {
      if (!isMap(b.of)) return v;
      let out: Record<string, unknown> | undefined;
      const o = v as Obj;
      for (const k of Object.keys(o)) {
        const y = this.finishMap(o[k], b.of, undefined);
        if (y !== o[k]) (out ??= Object.assign(Object.create(null), o) as Record<string, unknown>)[k] = y;
      }
      return out ?? v;
    }
    const elem = b.kind === "tree" ? b.of : isMap(b.of) ? b.of : undefined;
    if (!elem) return v;
    const tree = b.kind === "tree" ? b : undefined;
    const a = v as readonly unknown[];
    let out: unknown[] | undefined;
    for (let i = 0; i < a.length; i++) {
      const y = this.finishMap(a[i], elem, tree);
      if (y !== a[i]) (out ??= copy(a))[i] = y;
    }
    return out ?? v;
  }

  #finishList(st: ListDraftState): readonly unknown[] {
    const { orig, elem, tree } = st;
    if (!st.copied) {
      let out: unknown[] | undefined;
      for (const i of st.touched ?? NONE) {
        const y = this.finishMap(orig[i], elem!, tree);
        if (y !== orig[i]) (out ??= copy(orig))[i] = y;
      }
      return out ?? orig;
    }
    const work = st.target;
    const out = new Array(work.length);
    let whole = work.length === orig.length;
    for (let i = 0; i < work.length; i++) {
      const y = elem ? this.finishMap(work[i], elem, tree) : work[i];
      out[i] = y;
      whole &&= Object.is(y, orig[i]);
    }
    return whole ? orig : out;
  }

  #finishRecord(st: RecordDraftState): Obj {
    const { orig, of, writes, touched } = st;
    const ofMap = isMap(of) ? of : undefined;
    if (!writes) {
      let out: Record<string, unknown> | undefined;
      if (ofMap) {
        for (const k of touched ?? NONE) {
          const y = this.finishMap(orig[k], ofMap, undefined);
          if (y !== orig[k]) (out ??= Object.assign(Object.create(null), orig) as Record<string, unknown>)[k] = y;
        }
      }
      return out ?? orig;
    }
    const out: Record<string, unknown> = Object.create(null);
    let whole = true;
    for (const k of Object.keys(orig)) {
      if (writes.has(k)) continue;
      const y = ofMap ? this.finishMap(orig[k], ofMap, undefined) : orig[k];
      out[k] = y;
      whole &&= Object.is(y, orig[k]);
    }
    for (const [k, w] of writes) {
      if (w === DELETED || w === undefined) {
        whole &&= orig[k] === undefined;
        continue;
      }
      const y = ofMap ? this.finishMap(w, ofMap, undefined) : w;
      out[k] = y;
      whole &&= Object.is(y, orig[k]);
    }
    return whole ? orig : out;
  }
}
