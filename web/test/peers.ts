import * as codec from "../src/codec.ts";
import { Client } from "../src/client.ts";

const ROSTER = 2, WATCH = 3, UNWATCH = 4, CELLS = 7, ACK = 8, SYNCED = 10, ASK = 32, UNASK = 33, ANSWER = 34, FETCH = 35;
export const KEY = "k".repeat(32);

export interface Peer {
  client: Client;
  receive: (data: Uint8Array) => void;
  deferred: (() => void)[];
  out: Uint8Array[];
  rows: Map<string, Map<string, Uint8Array>>;
  dead: Map<string, string>;
  asked: Map<number, Question>;
  said: Map<number, string>;
  entered: Set<string>;
  holding?: boolean;
  held: { seq: number; cells: Uint8Array }[];
  answerWatches?: boolean;
  partial?: boolean;
  settled?: boolean;
  watches: { id: number; lo: string; hi: string }[];
  standing: Map<number, { id: number; lo: string; hi: string }>;
}

export function peer(random: (n: number) => Uint8Array, now: () => number, told = true, prompt = false): Peer {
  const self: Peer = {
    client: undefined as unknown as Client,
    receive: () => {},
    deferred: [],
    out: [],
    rows: new Map(),
    dead: new Map(),
    asked: new Map(),
    said: new Map(),
    entered: new Set(),
    held: [],
    watches: [],
    standing: new Map(),
  };
  self.client = new Client({
    credential: "x",
    now,
    random,
    defer: (f) => void self.deferred.push(f),
    after: (_ms, f) => {
      if (!prompt) return () => {};
      let live = true;
      self.deferred.push(() => void (live && f()));
      return () => void (live = false);
    },
    connect: (receive) => {
      self.receive = receive;
      let partial = new Uint8Array(0);
      return {
        send: (piece) => {
          let data = piece;
          if (partial.length > 0) {
            data = new Uint8Array(partial.length + piece.length);
            data.set(partial);
            data.set(piece, partial.length);
          }
          const r = codec.reader(data);
          while (r.pos < r.len) {
            const at = r.pos;
            let body: Uint8Array;
            try {
              body = codec.bytes(r);
            } catch (e) {
              if (!(e instanceof codec.Malformed)) throw e;
              partial = data.slice(at);
              return;
            }
            const f = codec.reader(body.subarray(1));
            if (body[0] === CELLS) {
              const seq = codec.varint(f);
              const cells = codec.rest(f).slice();
              if (self.holding) self.held.push({ seq, cells });
              else take(self, cells);
            } else if (body[0] === WATCH) {
              const id = codec.varint(f);
              codec.u8(f);
              const watch = { id, lo: codec.key(f), hi: codec.key(f) };
              self.standing.set(id, watch);
              if (self.answerWatches || self.partial) self.watches.push(watch);
            } else if (body[0] === UNWATCH) {
              self.standing.delete(codec.varint(f));
            } else if (body[0] === ASK || body[0] === FETCH) {
              const id = codec.varint(f);
              self.asked.set(id, parseQuestion(codec.rest(f)));
              self.said.delete(id);
            } else if (body[0] === UNASK) {
              const id = codec.varint(f);
              self.asked.delete(id);
              self.said.delete(id);
            }
          }
          partial = new Uint8Array(0);
        },
        close: () => {},
      };
    },
  });
  if (told) admit(self);
  return self;
}

export function take(p: Peer, cells: Uint8Array): void {
  p.out.push(cells);
  for (const id of store(p, cells)) p.entered.add(id);
}

export function ack(p: Peer, seq: number, refused: number[] = []): void {
  const w = codec.writer();
  codec.putU8(w, ACK);
  codec.putVarint(w, seq);
  for (const s of refused) codec.putVarint(w, s);
  tell(p, codec.written(w));
  run(p);
}

export function admit(p: Peer): void {
  const w = codec.writer();
  codec.putU8(w, ROSTER);
  codec.putBinary(w, "\0".repeat(8) + "\x01\x07" + KEY);
  tell(p, codec.written(w));
}

function tell(p: Peer, body: Uint8Array): void {
  const framed = codec.writer(body.length + 8);
  codec.putBytes(framed, body);
  p.receive(codec.written(framed).slice());
}

export function drain(p: Peer): void {
  while (p.deferred.length > 0) p.deferred.shift()!();
}

export function run(p: Peer): void {
  do drain(p);
  while (enter(p) || answer(p) || synced(p));
}

function saySynced(p: Peer, watch: { id: number; lo: string; hi: string }, flags: number): void {
  const w = codec.writer();
  codec.putU8(w, SYNCED);
  codec.putVarint(w, watch.id);
  codec.putU8(w, flags);
  codec.putKey(w, watch.lo);
  codec.putKey(w, watch.hi);
  codec.putVarint(w, 0);
  codec.putVarint(w, 0);
  tell(p, codec.written(w));
}

export function liveRows(p: Peer): Uint8Array {
  return rowsOf(p, [...p.rows.keys()].filter((id) => !p.dead.has(id)));
}

function synced(p: Peer): boolean {
  if (p.watches.length === 0) return false;
  const ws = p.watches;
  p.watches = [];
  const settled = p.answerWatches === true;
  if (settled) p.settled = true;
  for (const watch of ws) {
    const cells = liveRows(p);
    if (cells.length > 0) sendCells(p, cells);
    saySynced(p, watch, settled ? 1 : 0);
  }
  return true;
}

export function resync(p: Peer, again: boolean): void {
  if (again) for (const watch of p.standing.values()) saySynced(p, watch, 2);
  p.watches.push(...p.standing.values());
  run(p);
}

export function store(p: Peer, cells: Uint8Array): Set<string> {
  const touched = new Set<string>();
  const r = codec.reader(cells);
  let id = "";
  while (r.pos < r.len) {
    const tag = codec.u8(r);
    if (tag < 128) id = codec.takeBinary(r, 16);
    const slot = codec.u8(r);
    const stamp = codec.takeBinary(r, 16);
    const body = codec.bytes(r);
    const kind = tag % 64;
    const w = codec.writer(body.length + 40);
    codec.putU8(w, kind);
    codec.putBinary(w, id);
    codec.putU8(w, slot);
    codec.putBinary(w, stamp);
    codec.putBytes(w, body);
    const cell = codec.written(w).slice();
    const dead = p.dead.get(id);
    if (kind === 1) {
      if (dead === undefined || stamp > dead) {
        p.dead.set(id, stamp);
        p.rows.set(id, new Map([["grave", cell]]));
        touched.add(id);
      }
    } else if (dead === undefined) {
      let row = p.rows.get(id);
      if (!row) p.rows.set(id, (row = new Map()));
      row.set(String.fromCharCode(slot, kind) + stamp, cell);
      touched.add(id);
    }
  }
  return touched;
}

export function rowsOf(p: Peer, ids: Iterable<string>): Uint8Array {
  const out = codec.writer();
  for (const t of ids) {
    const row = p.rows.get(t);
    if (!row) continue;
    let placed = row.has("grave");
    for (const k of row.keys()) placed ||= k.charCodeAt(1) === 2;
    if (placed) for (const c of row.values()) codec.put(out, c);
  }
  return codec.written(out).slice();
}

export function sendCells(p: Peer, cells: Uint8Array): void {
  const w = codec.writer(cells.length + 8);
  codec.putU8(w, CELLS);
  codec.putVarint(w, 0);
  codec.put(w, cells);
  tell(p, codec.written(w));
}

function enter(p: Peer): boolean {
  if (p.entered.size === 0) return false;
  const ids = p.entered;
  p.entered = new Set();
  sendCells(p, rowsOf(p, ids));
  return true;
}

export function hear(p: Peer, cells: Uint8Array): number {
  const touched = store(p, cells);
  const t = performance.now();
  sendCells(p, rowsOf(p, touched));
  run(p);
  return performance.now() - t;
}

type Col = { kind: number; slot: number; path: string; list: string };
type Cond =
  | { op: 0 }
  | { op: 1 | 2; of: Cond[] }
  | { op: 3; of: Cond }
  | { op: 4; column: Col; flags: number; lo: string | undefined; hi: string | undefined }
  | { op: 5; column: Col; set: string[] }
  | { op: 6 | 7; column: Col; bytes: string }
  | { op: 8; column: Col }
  | { op: 9; list: string }
  | { op: 11; ids: Set<string> };
export interface Question {
  scope: number;
  where: Cond;
  order: { how: number; desc: boolean; column: Col | undefined }[];
  fromEnd: boolean;
  offset: number;
  limit: number;
}

function parseQuestion(body: Uint8Array): Question {
  const r = codec.reader(body);
  const column = (): Col => {
    const kind = codec.u8(r);
    if (kind === 7 || kind === 8) return { kind, slot: 0, path: "", list: "" };
    if (kind === 9) return { kind, slot: 0, path: "", list: codec.takeBinary(r, 16) };
    if (kind === 10) return { kind, slot: codec.u8(r), path: "", list: "" };
    return { kind, slot: codec.u8(r), path: codec.binary(codec.bytes(r)), list: "" };
  };
  const condition = (): Cond => {
    const op = codec.u8(r);
    if (op === 0) return { op };
    if (op === 1 || op === 2) {
      const of: Cond[] = [];
      for (let n = codec.varint(r); n > 0; n--) of.push(condition());
      return { op, of };
    }
    if (op === 3) return { op, of: condition() };
    if (op === 4) {
      const c = column();
      const flags = codec.u8(r);
      const lo = flags & 1 ? codec.binary(codec.bytes(r)) : undefined;
      const hi = flags & 2 ? codec.binary(codec.bytes(r)) : undefined;
      return { op, column: c, flags, lo, hi };
    }
    if (op === 5) {
      const c = column();
      const set: string[] = [];
      for (let n = codec.varint(r); n > 0; n--) set.push(codec.binary(codec.bytes(r)));
      return { op, column: c, set };
    }
    if (op === 6 || op === 7) return { op, column: column(), bytes: codec.binary(codec.bytes(r)) };
    if (op === 8) return { op, column: column() };
    if (op === 9) return { op, list: codec.takeBinary(r, 16) };
    if (op === 11) {
      const ids = new Set<string>();
      for (let n = codec.varint(r); n > 0; n--) ids.add(codec.takeBinary(r, 16));
      return { op, ids };
    }
    throw new Error(`the harness's node does not know condition ${op}`);
  };
  const scope = codec.varint(r);
  const where = condition();
  const order: Question["order"] = [];
  for (let n = codec.varint(r); n > 0; n--) {
    const how = codec.u8(r);
    const desc = codec.u8(r) === 1;
    order.push({ how, desc, column: how === 0 ? column() : undefined });
  }
  const fromEnd = codec.u8(r) === 1;
  const offset = codec.varint(r);
  const limit = Math.min(codec.varint(r), 1000);
  if (codec.varint(r) !== 0) throw new Error("the harness's node gives no totals");
  return { scope, where, order, fromEnd, offset, limit };
}

type Held = { kind: number; slot: number; stamp: string; body: string };

function cellsOf(row: Map<string, Uint8Array>): Held[] {
  const out: Held[] = [];
  for (const c of row.values()) {
    const r = codec.reader(c);
    const kind = codec.u8(r);
    codec.take(r, 16);
    out.push({ kind, slot: codec.u8(r), stamp: codec.takeBinary(r, 16), body: codec.binary(codec.bytes(r)) });
  }
  return out;
}

const fold = (s: string): string => s.replace(/[A-Z]/g, (c) => c.toLowerCase());

function number(body: string): number {
  return codec.f64(codec.reader(codec.bytesOf(body)));
}

function valueOf(cells: Held[], c: Col): string | number | undefined {
  if (c.kind === 7 || c.kind === 8) return undefined;
  let best: Held | undefined;
  for (const cell of cells) if (cell.kind === 3 && cell.slot === c.slot && (!best || cell.stamp > best.stamp)) best = cell;
  if (!best || best.body === "") return undefined;
  const body = best.body;
  if (c.kind === 1) return body;
  if (c.kind === 2) return fold(body);
  if (c.kind === 3) return body.length === 8 ? number(body) : undefined;
  if (c.kind === 4) return body.length === 1 ? body.charCodeAt(0) : undefined;
  if (c.kind === 5) return body.length >= 16 ? body.slice(0, 16) : undefined;
  return undefined;
}

function bound(c: Col, b: string): string | number {
  if (c.kind === 2) return fold(b);
  if (c.kind === 3) return number(b);
  if (c.kind === 4) return b.charCodeAt(0);
  return b;
}

function holds(cond: Cond, id: string, cells: Held[]): boolean {
  switch (cond.op) {
    case 0:
      return true;
    case 1:
      return cond.of.every((x) => holds(x, id, cells));
    case 2:
      return cond.of.some((x) => holds(x, id, cells));
    case 3:
      return !holds(cond.of, id, cells);
    case 4: {
      const v = valueOf(cells, cond.column);
      if (v === undefined) return false;
      if (cond.lo !== undefined) {
        const lo = bound(cond.column, cond.lo);
        if (v < lo || (v === lo && !(cond.flags & 4))) return false;
      }
      if (cond.hi !== undefined) {
        const hi = bound(cond.column, cond.hi);
        if (v > hi || (v === hi && !(cond.flags & 8))) return false;
      }
      return true;
    }
    case 5: {
      const v = valueOf(cells, cond.column);
      return v !== undefined && cond.set.some((b) => v === bound(cond.column, b));
    }
    case 6:
    case 7: {
      const v = valueOf(cells, cond.column);
      const b = cond.column.kind === 2 ? fold(cond.bytes) : cond.bytes;
      if (typeof v !== "string") return false;
      return cond.op === 6 ? v.startsWith(b) : v.includes(b);
    }
    case 8:
      return valueOf(cells, cond.column) !== undefined;
    case 9:
      return cells.some((cell) => cell.kind === 2 && cell.body.slice(0, 16) === cond.list);
    case 11:
      return cond.ids.has(id);
  }
}

export function evaluate(p: Peer, q: Question): [ids: string[], total: number] {
  const found: { id: string; cells: Held[] }[] = [];
  for (const [id, row] of p.rows) {
    if (row.has("grave")) continue;
    const cells = cellsOf(row);
    if (cells.some((c) => c.kind === 2) && holds(q.where, id, cells)) found.push({ id, cells });
  }
  found.sort((x, y) => {
    for (const o of q.order) {
      let a: string | number | undefined, b: string | number | undefined;
      if (o.how === 0) [a, b] = [valueOf(x.cells, o.column!), valueOf(y.cells, o.column!)];
      else if (o.how === 2) [a, b] = [x.id, y.id];
      if (a !== b) {
        if (a === undefined) return 1;
        if (b === undefined) return -1;
        return (o.desc ? a > b : a < b) ? -1 : 1;
      }
    }
    return x.id < y.id ? -1 : x.id > y.id ? 1 : 0;
  });
  const ids: string[] = [];
  for (let k = q.offset; k < Math.min(found.length, q.offset + q.limit); k++) ids.push(found[q.fromEnd ? found.length - 1 - k : k].id);
  return [ids, found.length];
}

function answer(p: Peer): boolean {
  let said = false;
  for (const [id, q] of p.asked) {
    const [ids, total] = evaluate(p, q);
    const rows = rowsOf(p, ids);
    const w = codec.writer();
    codec.putVarint(w, total);
    codec.putVarint(w, q.offset);
    codec.putVarint(w, ids.length);
    for (const rid of ids) codec.putBinary(w, rid);
    codec.putVarint(w, 0);
    const head = codec.written(w).slice();
    const now = codec.binary(head) + codec.binary(rows);
    if (p.said.get(id) === now) continue;
    p.said.set(id, now);
    said = true;
    sendCells(p, rows);
    const a = codec.writer();
    codec.putU8(a, ANSWER);
    codec.putVarint(a, id);
    codec.putU8(a, 1);
    codec.put(a, head);
    tell(p, codec.written(a));
  }
  return said;
}
