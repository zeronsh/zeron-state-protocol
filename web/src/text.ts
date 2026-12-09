import * as codec from "./codec.ts";

type Span = {
  piece: string;
  home: Piece;
  offset: number;
  len: number;
  dead: boolean;
  label: number;
  block: Block;
};

type Block = {
  spans: Span[];
  at: number;
  visible: number;
};
const BLOCK = 64;
const NOWHERE: Block = { spans: [], at: -1, visible: 0 };

type Run = {
  piece: string;
  offset: number;
  ppiece: string;
  poffset: number;
  right: boolean;
  depth: number;
  hops: number;
  up: Run | null;
  jump: Run | null;
};

type Piece = {
  count: number;
  rpiece: string;
  roffset: number;
  fed: number;
  stamp: string;
  shown: Uint8Array[];
  runs: Run[];
  spans: Span[];
  data: Uint8Array;
  owned: boolean;
};

type Waiting = { piece: string; rest: Uint8Array; at: number };

export type Text = {
  blocks: Block[];
  count: number;
  counts: number[];
  visibles: number[];
  pieces: Map<string, Piece>;
  waiting: Waiting[];
  base: string;
  near: Block;
  nearFrom: number;
  open: string;
  ops: codec.Writer;
  size: number;
  flushed: number;
  cache: string | null;
  content: Uint8Array<ArrayBuffer> | null;
  visible: number;
  version: number;
};

export type Result = "same" | "changed" | "waiting" | "rebuild";

export type Flushed = [piece: string, offset: number, bytes: Uint8Array<ArrayBuffer>];

const INSERT = 1;
const EXTEND = 2;
const DELETE = 3;
const NOBODY = "\0".repeat(8);
const ONE = "\0".repeat(7) + "\x01";
const EMPTY: Uint8Array<ArrayBuffer> = new Uint8Array(0);
const utf8 = new TextDecoder("utf-8", { ignoreBOM: true });

export function create(): Text {
  return {
    blocks: [],
    count: 0,
    counts: [0],
    visibles: [0],
    pieces: new Map(),
    waiting: [],
    base: "",
    near: NOWHERE,
    nearFrom: 0,
    open: "",
    ops: codec.writer(0),
    size: 0,
    flushed: 0,
    cache: null,
    content: null,
    visible: 0,
    version: 0,
  };
}

function touch(t: Text): void {
  t.cache = null;
  t.content = null;
  t.version++;
}

function pieceOf(t: Text, id: string): Piece {
  let p = t.pieces.get(id);
  if (p === undefined) {
    p = { count: 0, rpiece: "", roffset: 0, fed: 0, stamp: "", shown: [], runs: [], spans: [], data: EMPTY, owned: false };
    t.pieces.set(id, p);
  }
  return p;
}

function present(t: Text, piece: string, offset: number, n: number): boolean {
  if (piece === "") return true;
  const p = t.pieces.get(piece);
  return p !== undefined && offset + n <= p.count;
}

function hold(p: Piece, bytes: Uint8Array): void {
  const at = p.count;
  const n = bytes.length;
  if (at === 0) {
    p.data = bytes;
    p.owned = false;
    return;
  }
  if (!p.owned || at + n > p.data.length) {
    const grown = new Uint8Array(Math.max(2 * (at + n), 16));
    grown.set(p.data.subarray(0, at));
    p.data = grown;
    p.owned = true;
  }
  copy(p.data, at, bytes, 0, n);
}

function copy(to: Uint8Array, at: number, from: Uint8Array, start: number, n: number): void {
  if (n > 32) to.set(from.subarray(start, start + n), at);
  else for (let k = 0; k < n; k++) to[at + k] = from[start + k];
}

function seat(p: Piece, offset: number): number {
  const list = p.spans;
  let lo = 0;
  let hi = list.length - 1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    const s = list[mid];
    if (offset < s.offset) hi = mid - 1;
    else if (offset >= s.offset + s.len) lo = mid + 1;
    else return mid;
  }
  return ~lo;
}

function spanOf(p: Piece | undefined, offset: number): Span | null {
  if (p === undefined) return null;
  const at = seat(p, offset);
  return at >= 0 ? p.spans[at] : null;
}

function grow(tree: number[], at: number, n: number): void {
  for (let i = at + 1; i < tree.length; i += i & -i) tree[i] += n;
}

function sum(tree: number[], blocks: number): number {
  let n = 0;
  for (let i = blocks; i > 0; i -= i & -i) n += tree[i];
  return n;
}

let rest = 0;
function blockAt(tree: number[], n: number, reach: boolean): number {
  let b = 0;
  for (let step = tree.length > 1 ? 1 << (31 - Math.clz32(tree.length - 1)) : 0; step > 0; step >>= 1) {
    const next = b + step;
    if (next < tree.length && (reach ? tree[next] < n : tree[next] <= n)) {
      b = next;
      n -= tree[next];
    }
  }
  rest = n;
  return b;
}

function remake(t: Text): void {
  const blocks = t.blocks;
  const counts: number[] = [0], visibles: number[] = [0];
  for (let k = 0; k < blocks.length; k++) counts.push(0), visibles.push(0);
  for (let k = 0; k < blocks.length; k++) {
    const b = blocks[k];
    b.at = k;
    counts[k + 1] += b.spans.length;
    visibles[k + 1] += b.visible;
    const up = k + 1 + ((k + 1) & -(k + 1));
    if (up <= blocks.length) (counts[up] += counts[k + 1]), (visibles[up] += visibles[k + 1]);
  }
  t.counts = counts;
  t.visibles = visibles;
}

function spanAt(t: Text, i: number): Span {
  const k = i - t.nearFrom;
  const near = t.near.spans;
  if (k >= 0 && k < near.length) return near[k];
  const b = blockAt(t.counts, i, false);
  t.near = t.blocks[b];
  t.nearFrom = i - rest;
  return t.near.spans[rest];
}

function indexOf(t: Text, s: Span): number {
  const b = s.block;
  const spans = b.spans, label = s.label;
  let lo = 0;
  let hi = spans.length - 1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    const l = spans[mid].label;
    if (l < label) lo = mid + 1;
    else if (l > label) hi = mid - 1;
    else return (b.at > 0 ? sum(t.counts, b.at) : 0) + mid;
  }
  throw new Error("a span is not where its label says");
}

function shown(t: Text, s: Span, n: number): void {
  s.block.visible += n;
  grow(t.visibles, s.block.at, n);
}

const GAP = 2 ** 20;
function label(t: Text, b: Block, k: number): void {
  const spans = b.spans;
  let before: Span | undefined, after: Span | undefined;
  if (k > 0) before = spans[k - 1];
  else if (b.at > 0) {
    const prev = t.blocks[b.at - 1].spans;
    before = prev[prev.length - 1];
  }
  if (k + 1 < spans.length) after = spans[k + 1];
  else if (b.at < t.blocks.length - 1) after = t.blocks[b.at + 1].spans[0];
  const lo = before !== undefined ? before.label : 0;
  if (after === undefined) {
    spans[k].label = lo + GAP;
    return;
  }
  const l = (lo + after.label) / 2;
  if (!(l > lo && l < after.label)) {
    let n = 0;
    for (const x of t.blocks) for (const y of x.spans) y.label = ++n * GAP;
    return;
  }
  spans[k].label = l;
}

function put(t: Text, i: number, s: Span): void {
  const blocks = t.blocks;
  if (blocks.length === 1 && blocks[0].spans.length < BLOCK) {
    const b = blocks[0], spans = b.spans;
    if (i === spans.length) spans.push(s);
    else spans.splice(i, 0, s);
    s.block = b;
    t.count++;
    const n = s.dead ? 0 : s.len;
    b.visible += n;
    t.counts[1]++;
    t.visibles[1] += n;
    label(t, b, i);
    return;
  }
  let b: Block, k: number;
  if (blocks.length === 0) {
    blocks.push((b = { spans: [], at: 0, visible: 0 }));
    k = 0;
    (t.counts = [0, 0]), (t.visibles = [0, 0]);
    (t.near = b), (t.nearFrom = 0);
  } else if (i === t.count) {
    b = blocks[blocks.length - 1];
    k = b.spans.length;
  } else if (i < blocks[0].spans.length) {
    b = blocks[0];
    k = i;
  } else {
    b = blocks[blockAt(t.counts, i, false)];
    k = rest;
  }
  let whole = false;
  if (b.spans.length === BLOCK) {
    const keep = k === BLOCK ? BLOCK : BLOCK / 2;
    const more: Block = { spans: b.spans.splice(keep), at: b.at + 1, visible: 0 };
    for (const x of more.spans) {
      x.block = more;
      if (!x.dead) more.visible += x.len;
    }
    b.visible -= more.visible;
    blocks.splice(b.at + 1, 0, more);
    if (k >= keep) (b = more), (k -= keep);
    whole = true;
  }
  if (k === b.spans.length) b.spans.push(s);
  else b.spans.splice(k, 0, s);
  s.block = b;
  t.count++;
  const n = s.dead ? 0 : s.len;
  b.visible += n;
  if (whole) {
    remake(t);
    (t.near = blocks[0]), (t.nearFrom = 0);
  } else {
    grow(t.counts, b.at, 1);
    if (n > 0) grow(t.visibles, b.at, n);
    if (b.at < t.near.at) t.nearFrom++;
  }
  label(t, b, k);
}

let found: Span | null = null;

function find(t: Text, piece: string, offset: number): number {
  const s = spanOf(t.pieces.get(piece), offset);
  found = s;
  if (s !== null) return indexOf(t, s);
  let i = 0;
  for (const b of t.blocks) {
    for (const x of b.spans) {
      if (x.piece === piece && offset >= x.offset && offset < x.offset + x.len) {
        found = x;
        return i;
      }
      i++;
    }
  }
  throw new Error("a reference that was checked is missing");
}

function seek(t: Text, pos: number): number {
  const b = t.blocks.length > 0 && pos <= t.blocks[0].visible ? ((rest = pos), 0) : blockAt(t.visibles, pos, true);
  if (b === t.blocks.length) {
    found = null;
    return t.count;
  }
  const block = t.blocks[b], spans = block.spans;
  const start = pos - rest;
  let k: number;
  let before: number;
  if (rest <= block.visible / 2) {
    before = start;
    for (k = 0; ; k++) {
      const s = spans[k];
      const n = s.dead ? 0 : s.len;
      if (before + n >= pos) break;
      before += n;
    }
  } else {
    let after = start + block.visible;
    k = spans.length - 1;
    for (;;) {
      const s = spans[k];
      const at = after - (s.dead ? 0 : s.len);
      if (k === 0 || at < pos) {
        before = at;
        break;
      }
      after = at;
      k--;
    }
  }
  rest = before;
  found = spans[k];
  return (b > 0 ? sum(t.counts, b) : 0) + k;
}

function split(t: Text, i: number, n: number, s: Span): Span {
  if (n === 0 || n >= s.len) return s;
  const tail: Span = { piece: s.piece, home: s.home, offset: s.offset + n, len: s.len - n, dead: s.dead, label: 0, block: s.block };
  if (!s.dead) shown(t, s, -tail.len);
  s.len = n;
  put(t, i + 1, tail);
  const p = s.home;
  const at = seat(p, s.offset);
  p.spans.splice((at >= 0 ? at : ~at) + 1, 0, tail);
  return tail;
}

function leftOf(t: Text, piece: string, offset: number): number {
  if (piece === "") return -1;
  const i = find(t, piece, offset);
  const s = found!;
  split(t, i, offset - s.offset + 1, s);
  return i;
}

function rightOf(t: Text, piece: string, offset: number): number {
  if (piece === "") return t.count;
  const i = find(t, piece, offset);
  const s = found!;
  const n = offset - s.offset;
  if (n > 0) {
    found = split(t, i, n, s);
    return i + 1;
  }
  return i;
}

function runOf(t: Text, piece: string, offset: number): Run {
  const runs = t.pieces.get(piece)!.runs;
  let lo = 0;
  let hi = runs.length - 1;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (runs[mid].offset <= offset) lo = mid;
    else hi = mid - 1;
  }
  return runs[lo];
}

function depthOf(t: Text, piece: string, offset: number): number {
  if (piece === "") return 0;
  const r = runOf(t, piece, offset);
  return r.depth + offset - r.offset;
}

let taken = 0;

let ancestorOffset = 0;
function ancestor(t: Text, piece: string, offset: number, depth: number): string {
  if (depth === 0) {
    ancestorOffset = 0;
    return "";
  }
  let r = runOf(t, piece, offset);
  while (r.depth > depth) {
    taken++;
    const j = r.jump;
    r = j !== null && j.depth > depth ? j : r.up!;
  }
  ancestorOffset = r.offset + depth - r.depth;
  return r.piece;
}

function below(t: Text, xp: string, xo: number, ap: string, ao: number): boolean {
  if (xp === "") return false;
  if (ap === "") return true;
  const dx = depthOf(t, xp, xo);
  const da = depthOf(t, ap, ao);
  if (dx <= da) return false;
  return ancestor(t, xp, xo, da) === ap && ancestorOffset === ao;
}

function keyLess(ap: string, ao: number, bp: string, bo: number): boolean {
  return ap < bp || (ap === bp && ao < bo);
}

type Probe = { piece: string; offset: number; depth: number; kpiece: string; koffset: number; right: boolean };

function probe(t: Text, i: number, q: Probe): boolean {
  taken++;
  const s = spanAt(t, i);
  if (!below(t, s.piece, s.offset, q.piece, q.offset)) return false;
  const cp = ancestor(t, s.piece, s.offset, q.depth + 1);
  const co = ancestorOffset;
  if (q.right) return keyLess(cp, co, q.kpiece, q.koffset);
  return keyLess(q.kpiece, q.koffset, cp, co);
}

function seekForward(t: Text, i: number, q: Probe): number {
  const n = t.count;
  if (i >= n || !probe(t, i, q)) return i;
  let lo = i;
  let step = 1;
  while (lo + step < n && probe(t, lo + step, q)) {
    lo += step;
    step *= 2;
  }
  let hi = Math.min(lo + step, n);
  while (hi - lo > 1) {
    const mid = (lo + hi) >> 1;
    if (probe(t, mid, q)) lo = mid;
    else hi = mid;
  }
  return hi;
}

function seekBack(t: Text, i: number, q: Probe): number {
  if (i < 0 || !probe(t, i, q)) return i;
  let hi = i;
  let step = 1;
  while (hi - step >= 0 && probe(t, hi - step, q)) {
    hi -= step;
    step *= 2;
  }
  let lo = Math.max(hi - step, -1);
  while (hi - lo > 1) {
    const mid = (lo + hi) >> 1;
    if (probe(t, mid, q)) hi = mid;
    else lo = mid;
  }
  return lo;
}

function insertRun(t: Text, id: string, bytes: Uint8Array, lpiece: string, loffset: number, rpiece: string, roffset: number): void {
  touch(t);
  const p = pieceOf(t, id);
  const offset = p.count;
  hold(p, bytes);
  p.count += bytes.length;
  p.rpiece = rpiece;
  p.roffset = roffset;

  const under = below(t, rpiece, roffset, lpiece, loffset);
  const ppiece = under ? rpiece : lpiece;
  const poffset = under ? roffset : loffset;
  const chain = !under && ppiece === id && poffset === offset - 1;
  if (!chain) {
    const up = ppiece !== "" ? runOf(t, ppiece, poffset) : null;
    const run: Run = { piece: id, offset, ppiece, poffset, right: !under, depth: depthOf(t, ppiece, poffset) + 1, hops: 1, up, jump: up };
    if (up !== null) {
      run.hops = up.hops + 1;
      const j = up.jump;
      if (j !== null) {
        const jj = j.jump;
        if (up.hops - j.hops === j.hops - (jj !== null ? jj.hops : 0)) run.jump = jj;
      }
    }
    p.runs.push(run);
  }

  const q: Probe = { piece: ppiece, offset: poffset, depth: depthOf(t, ppiece, poffset), kpiece: id, koffset: offset, right: !under };
  const at = under ? seekBack(t, rightOf(t, ppiece, poffset) - 1, q) + 1 : seekForward(t, leftOf(t, ppiece, poffset) + 1, q);
  if (at > 0 && chain) {
    const b = spanAt(t, at - 1);
    if (b.piece === id && b.offset + b.len === offset && !b.dead) {
      b.len += bytes.length;
      t.visible += bytes.length;
      shown(t, b, bytes.length);
      return;
    }
  }
  const made: Span = { piece: id, home: p, offset, len: bytes.length, dead: false, label: 0, block: NOWHERE };
  put(t, at, made);
  t.visible += bytes.length;
  p.spans.push(made);
}

function kill(t: Text, piece: string, offset: number, count: number): void {
  touch(t);
  while (count > 0) {
    const i = rightOf(t, piece, offset);
    const s = found!;
    split(t, i, count, s);
    if (!s.dead) (t.visible -= s.len), shown(t, s, -s.len);
    s.dead = true;
    offset += s.len;
    count -= s.len;
  }
}

const MOST = 2 ** 30;

let refOffset = 0;
function readRef(r: codec.Reader, id: string): string {
  const tag = codec.u8(r);
  if (tag === 0) {
    refOffset = 0;
    return "";
  }
  let piece = id;
  if (tag === 2) piece = codec.takeBinary(r, 8);
  else if (tag !== 1) throw new codec.Malformed("bad reference");
  refOffset = codec.varint(r);
  if (piece === NOBODY || refOffset > MOST) throw new codec.Malformed("bad reference");
  return piece;
}

function own(piece: string, id: string): false {
  if (piece === id) throw new codec.Malformed("a reference to what this piece has not made");
  return false;
}

function applyOp(t: Text, id: string, r: codec.Reader): boolean {
  const op = codec.u8(r);
  if (op === INSERT) {
    const lp = readRef(r, id);
    const lo = refOffset;
    const rp = readRef(r, id);
    const ro = refOffset;
    const bytes = codec.bytes(r);
    if (!present(t, lp, lo, 1)) return own(lp, id);
    if (!present(t, rp, ro, 1)) return own(rp, id);
    if (bytes.length > 0) insertRun(t, id, bytes, lp, lo, rp, ro);
  } else if (op === EXTEND) {
    const bytes = codec.bytes(r);
    const p = pieceOf(t, id);
    if (p.count === 0) throw new codec.Malformed("nothing to extend");
    if (bytes.length > 0) insertRun(t, id, bytes, id, p.count - 1, p.rpiece, p.roffset);
  } else if (op === DELETE) {
    const fp = readRef(r, id);
    const fo = refOffset;
    const count = codec.varint(r);
    if (fp === "" || count > MOST) throw new codec.Malformed("bad deletion");
    if (!present(t, fp, fo, count)) return own(fp, id);
    kill(t, fp, fo, count);
  } else {
    throw new codec.Malformed("no such operation");
  }
  return true;
}

let malformed = false;

function applyOps(t: Text, id: string, ops: Uint8Array): number {
  const r = codec.reader(ops);
  let done = 0;
  malformed = false;
  while (r.pos < r.len) {
    let applied: boolean;
    try {
      applied = applyOp(t, id, r);
    } catch (e) {
      if (!(e instanceof codec.Malformed)) throw e;
      malformed = true;
      break;
    }
    if (!applied) break;
    const p = pieceOf(t, id);
    if (p.stamp === "" && id !== t.open) p.shown.push(ops.subarray(done, r.pos));
    p.fed += r.pos - done;
    done = r.pos;
  }
  return done;
}

function retry(t: Text): void {
  let i = 0;
  while (i < t.waiting.length) {
    const w = t.waiting[i];
    const n = applyOps(t, w.piece, w.rest.subarray(w.at));
    w.at += n;
    if (w.at === w.rest.length || malformed) t.waiting.splice(i, 1);
    else if (n === 0) i++;
    if (n > 0) i = 0;
  }
}

function shownIs(p: Piece, ops: Uint8Array): boolean {
  let at = 0;
  for (const part of p.shown) {
    for (let k = 0; k < part.length; k++) if (part[k] !== ops[at + k]) return false;
    at += part.length;
  }
  return at === p.fed;
}

function applyPiece(t: Text, name: string, stamp: string, ops: Uint8Array): Result {
  let id = name;
  if (id === NOBODY) return "same";
  if (id === t.open) return "rebuild";
  const p = t.pieces.get(id);
  if (p !== undefined && p.stamp === stamp) return "same";
  if (p !== undefined && p.stamp !== "") {
    if (stamp < p.stamp) return "rebuild";
    id = stamp.slice(8);
    if (id === NOBODY) return "same";
    if (id === t.open) return "rebuild";
    if (t.pieces.has(id)) return "same";
  }
  const piece = pieceOf(t, id);
  if (piece.fed > ops.length || !shownIs(piece, ops)) return "rebuild";
  piece.shown = [];
  piece.stamp = stamp;
  const at = piece.fed + applyOps(t, id, ops.subarray(piece.fed));
  if (at < ops.length && !malformed) t.waiting.push({ piece: id, rest: ops.subarray(at), at: 0 });
  retry(t);
  for (const w of t.waiting) if (w.piece === id) return "waiting";
  return "changed";
}

export function apply(t: Text, kind: number, stamp: string, body: Uint8Array): Result {
  if (stamp <= t.base) return "same";
  if (kind === 3) {
    if (t.pieces.size > 0) return "rebuild";
    t.base = stamp;
    let id = stamp.slice(8);
    if (id === NOBODY) id = ONE;
    pieceOf(t, id).stamp = stamp;
    if (body.length > 0) insertRun(t, id, body, "", 0, "", 0);
    return "changed";
  } else if (kind === 4) {
    if (body.length < 8) return "same";
    return applyPiece(t, codec.binary(body, 0, 8), stamp, body.subarray(8));
  } else if (kind === 5) {
    if (body.length < 4) return "same";
    const r = codec.reader(body);
    const n = codec.u32(r);
    if (n === 0 || 4 + n * 16 > body.length) return "same";
    const last = codec.binary(body, 4 + (n - 1) * 16, 4 + n * 16);
    r.pos = 4 + n * 16;
    let out: Result = "same";
    while (r.pos < r.len) {
      let inner: string, id: string, ops: Uint8Array;
      try {
        inner = codec.takeBinary(r, 16);
        id = codec.takeBinary(r, 8);
        ops = codec.bytes(r);
      } catch (e) {
        if (e instanceof codec.Malformed) break;
        throw e;
      }
      if (inner > t.base && inner <= last) {
        const result = applyPiece(t, id, inner, ops);
        if (result === "rebuild") return "rebuild";
        else if (result === "changed" || (result === "waiting" && out === "same")) out = result;
      }
    }
    return out;
  }
  return "same";
}

export function live(t: Text, piece: string, offset: number, bytes: Uint8Array): Result {
  const p = t.pieces.get(piece);
  const fed = p !== undefined ? p.fed : 0;
  if ((p !== undefined && p.stamp !== "") || piece === t.open || piece === NOBODY || offset > fed || offset + bytes.length <= fed) return "same";
  if (applyOps(t, piece, bytes.subarray(fed - offset)) === 0) return "same";
  retry(t);
  return "changed";
}

export function provisional(t: Text): boolean {
  for (const [id, p] of t.pieces) if (p.stamp === "" && id !== t.open && p.fed > 0) return true;
  return false;
}

export function content(t: Text): Uint8Array<ArrayBuffer> {
  if (t.content !== null) return t.content;
  const out = new Uint8Array(len(t));
  let at = 0;
  for (const b of t.blocks) {
    if (b.visible === 0) continue;
    for (const s of b.spans) {
      if (s.dead) continue;
      const data = s.home.data;
      const n = s.len;
      if (n > 32) out.set(data.subarray(s.offset, s.offset + n), at);
      else for (let k = 0, o = s.offset; k < n; k++) out[at + k] = data[o + k];
      at += n;
    }
  }
  t.content = out;
  return out;
}

export function read(t: Text): string {
  if (t.cache !== null) return t.cache;
  const s = utf8.decode(content(t));
  t.cache = s;
  return s;
}

export function len(t: Text): number {
  return t.visible;
}

function begin(t: Text, fresh: () => string): void {
  if (t.open === "") {
    const id = fresh();
    if (id.length !== 8) throw new Error("a piece's id is eight bytes");
    t.open = id;
    pieceOf(t, id);
    t.ops = codec.writer(64);
    codec.putBinary(t.ops, id);
  }
}

function putRef(w: codec.Writer, id: string, piece: string, offset: number): void {
  if (piece === "") {
    codec.putU8(w, 0);
  } else if (piece === id) {
    codec.putU8(w, 1);
    codec.putVarint(w, offset);
  } else {
    codec.putU8(w, 2);
    codec.putBinary(w, piece);
    codec.putVarint(w, offset);
  }
}

function recordInsert(t: Text, bytes: Uint8Array | string, lp: string, lo: number, rp: string, ro: number): Uint8Array {
  const id = t.open;
  const p = pieceOf(t, id);
  const w = t.ops;
  const from = w.pos;
  if (p.count > 0 && lp === id && lo === p.count - 1 && rp === p.rpiece && ro === p.roffset) {
    codec.putU8(w, EXTEND);
  } else {
    codec.putU8(w, INSERT);
    putRef(w, id, lp, lo);
    putRef(w, id, rp, ro);
  }
  let n = bytes.length;
  if (typeof bytes === "string") n = codec.putUtf8(w, bytes);
  else codec.putBytes(w, bytes);
  t.size += w.pos - from;
  return w.buf.subarray(w.pos - n, w.pos);
}

const DELETE_MOST = 1 + 1 + 8 + 5 + 5;

function recordDelete(t: Text, s: Span): void {
  const w = t.ops;
  const from = w.pos;
  codec.putU8(w, DELETE);
  putRef(w, t.open, s.piece, s.offset);
  codec.putVarint(w, s.len);
  t.size += w.pos - from;
}

export function insert(t: Text, pos: number, bytes: Uint8Array | string, fresh: () => string): void {
  if (bytes.length === 0) return;
  begin(t, fresh);
  let lp = "";
  let lo = 0;
  let rp = "";
  let ro = 0;
  let i = 0;
  if (pos > 0) {
    i = seek(t, pos);
    const s = found;
    if (s !== null) {
      split(t, i, pos - rest, s);
      lp = s.piece;
      lo = s.offset + s.len - 1;
      i++;
    }
  }
  if (i < t.count) {
    const s = spanAt(t, i);
    rp = s.piece;
    ro = s.offset;
  }
  const held = recordInsert(t, bytes, lp, lo, rp, ro);
  insertRun(t, t.open, held, lp, lo, rp, ro);
}

export function erase(t: Text, pos: number, count: number, fresh: () => string, most = Infinity): number {
  if (count <= 0) return 0;
  begin(t, fresh);
  touch(t);
  let i = seek(t, pos + 1);
  let next = found;
  if (next !== null) pos -= rest;
  while (i < t.count && count > 0) {
    let s = next ?? spanAt(t, i);
    next = null;
    if (s.dead) {
      i++;
    } else if (pos >= s.len) {
      pos -= s.len;
      i++;
    } else if (pos > 0) {
      next = split(t, i, pos, s);
      pos = 0;
      i++;
    } else {
      if (t.size + DELETE_MOST > most) return count;
      split(t, i, count, s);
      s.dead = true;
      t.visible -= s.len;
      shown(t, s, -s.len);
      recordDelete(t, s);
      count -= s.len;
      i++;
    }
  }
  return 0;
}

function eid(piece: string, offset: number): string {
  return piece + codec.u32Binary(offset);
}

export function ids(t: Text): string[] {
  const out: string[] = [];
  for (const b of t.blocks) {
    for (const s of b.spans) {
      if (s.dead) continue;
      for (let k = 0; k < s.len; k++) out.push(eid(s.piece, s.offset + k));
    }
  }
  return out;
}

export function order(t: Text): Map<string, number> {
  const out = new Map<string, number>();
  let n = 0;
  for (const b of t.blocks) {
    for (const s of b.spans) {
      for (let k = 0; k < s.len; k++) out.set(eid(s.piece, s.offset + k), ++n);
    }
  }
  return out;
}

export function after(t: Text, after: string, bytes: Uint8Array | string, fresh: () => string): string {
  if (bytes.length === 0) return "";
  begin(t, fresh);
  let lp = "";
  let lo = 0;
  let i = 0;
  if (after !== "") {
    lp = after.slice(0, 8);
    lo = codec.u32Of(after, 8);
    i = leftOf(t, lp, lo) + 1;
  }
  let rp = "";
  let ro = 0;
  if (i < t.count) {
    const s = spanAt(t, i);
    rp = s.piece;
    ro = s.offset;
  }
  const id = t.open;
  const first = pieceOf(t, id).count;
  const held = recordInsert(t, bytes, lp, lo, rp, ro);
  insertRun(t, id, held, lp, lo, rp, ro);
  return eid(id, first);
}

export function remove(t: Text, id: string, count: number, fresh: () => string): void {
  begin(t, fresh);
  touch(t);
  const piece = id.slice(0, 8);
  let offset = codec.u32Of(id, 8);
  while (count > 0) {
    const i = rightOf(t, piece, offset);
    const s = found!;
    split(t, i, count, s);
    if (!s.dead) {
      s.dead = true;
      t.visible -= s.len;
      shown(t, s, -s.len);
      recordDelete(t, s);
    }
    offset += s.len;
    count -= s.len;
  }
}

export function position(t: Text, id: string): [label: number, offset: number] | null {
  const p = t.pieces.get(id.slice(0, 8));
  if (p === undefined) return null;
  const offset = codec.u32Of(id, 8);
  const s = spanOf(p, offset);
  if (s === null) return null;
  return [s.label, offset];
}

export function ordinals(t: Text): [ordinal: (id: string) => number | null, total: number] {
  const start = new Map<Span, number>();
  let n = 0;
  for (const b of t.blocks) {
    for (const s of b.spans) {
      start.set(s, n - s.offset);
      n += s.len;
    }
  }
  const ordinal = (id: string): number | null => {
    const offset = codec.u32Of(id, 8);
    const s = spanOf(t.pieces.get(id.slice(0, 8)), offset);
    return s === null ? null : start.get(s)! + offset + 1;
  };
  return [ordinal, n];
}

export function standing(t: Text, id: string): boolean {
  const p = t.pieces.get(id.slice(0, 8));
  const s = spanOf(p, codec.u32Of(id, 8));
  return s !== null && !s.dead;
}

export function has(t: Text, id: string): boolean {
  return present(t, id.slice(0, 8), codec.u32Of(id, 8), 1);
}

export function flush(t: Text): Flushed {
  if (t.open === "") return ["", 0, EMPTY];
  const from = t.flushed;
  t.flushed = t.size;
  return [t.open, from, t.ops.buf.subarray(8 + from, 8 + t.size)];
}

export function close(t: Text, stamp: string): Uint8Array<ArrayBuffer> | null {
  if (t.open === "") return null;
  const p = pieceOf(t, t.open);
  p.stamp = stamp;
  p.fed = t.size;
  const out = codec.written(t.ops);
  t.open = "";
  t.ops = codec.writer(0);
  t.size = 0;
  t.flushed = 0;
  return out;
}

export function steps(): number {
  return taken;
}
