// Holds text.ts to text.luau: seeded writers type, delete, name elements, stream, seal, bundle and receive, here, and
// text.luau does exactly the same; every step's outcome, the bodies sealed, and where every element ends up must be the
// same byte for byte. node web/test/text.ts [seeds] [first] [long]: as many seeds again, each long enough for its texts to
// run to many blocks of spans, unless said.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { dirname, join, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";

import * as codec from "../src/codec.ts";
import * as text from "../src/text.ts";
import { random, type Random } from "./random.ts";

// `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const SEEDS = Number(process.argv[2] ?? 300);
const FIRST = Number(process.argv[3] ?? 1);
const STEPS = 250;
const LONG = Number(process.argv[4] ?? 6); // seeds of many more steps, whose texts have many blocks of spans
const LONG_STEPS = 2000;

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, "../..");

type Op =
  | { o: "insert"; w: number; pos: number; bytes: string; fresh: string; str?: 1 }
  | { o: "delete"; w: number; pos: number; count: number; fresh: string }
  | { o: "after"; w: number; name: string; bytes: string; fresh: string; str?: 1 }
  | { o: "remove"; w: number; name: string; count: number; fresh: string }
  | { o: "flush"; w: number }
  | { o: "live"; w: number; f: number; a: number; b: number }
  | { o: "close"; w: number; stamp: string }
  | { o: "apply"; w: number; c: number; cut?: number }
  | { o: "cell"; w: number; kind: number; stamp: string; body: string };

type Cell = { kind: number; stamp: string; body: Uint8Array };

// The same as text.luau's replay: one world of three writers, what each step yields, and where everything ends up.
class World {
  writers = [text.create(), text.create(), text.create()];
  had: number[][] = [[], [], []];
  cells: Cell[] = [];
  flushes: text.Flushed[] = [];
  out: string[] = [];

  apply(w: number, c: number, body?: Uint8Array): string {
    const cell = this.cells[c];
    const result = text.apply(this.writers[w], cell.kind, cell.stamp, body ?? cell.body);
    if (body === undefined) this.had[w].push(c);
    if (result === "rebuild") {
      const t = text.create();
      for (const k of this.had[w]) text.apply(t, this.cells[k].kind, this.cells[k].stamp, this.cells[k].body);
      this.writers[w] = t;
    }
    return result;
  }

  step(op: Op): void {
    const t = this.writers[op.w];
    let ret: string;
    try {
      ret = this.run(t, op);
    } catch (e) {
      if (process.env.VERBOSE) console.error(e);
      ret = "!";
    }
    if (op.o === "cell") {
      this.out.push(ret);
      return;
    }
    const now = this.writers[op.w];
    let line = `${ret}|${text.len(now)}|${now.version}|${text.provisional(now) ? 1 : 0}|${now.waiting.length}`;
    if (this.out.length % 8 === 7) line += "|" + codec.hex(text.content(now));
    assert.equal(text.read(now), new TextDecoder("utf-8", { ignoreBOM: true }).decode(text.content(now)));
    this.out.push(line);
  }

  run(t: text.Text, op: Op): string {
    switch (op.o) {
      case "insert": {
        const fresh = (): string => codec.binaryFromHex(op.fresh);
        text.insert(t, op.pos, op.str ? Buffer.from(op.bytes, "hex").toString("utf8") : codec.unhex(op.bytes), fresh);
        return "";
      }
      case "delete":
        text.erase(t, op.pos, op.count, () => codec.binaryFromHex(op.fresh));
        return "";
      case "after": {
        const bytes = op.str ? Buffer.from(op.bytes, "hex").toString("utf8") : codec.unhex(op.bytes);
        return codec.hex(text.after(t, codec.binaryFromHex(op.name), bytes, () => codec.binaryFromHex(op.fresh)));
      }
      case "remove":
        text.remove(t, codec.binaryFromHex(op.name), op.count, () => codec.binaryFromHex(op.fresh));
        return "";
      case "flush": {
        const f = text.flush(t);
        this.flushes.push(f);
        return `${codec.hex(f[0])},${f[1]},${codec.hex(f[2])}`;
      }
      case "live": {
        const [piece, offset, bytes] = this.flushes[op.f];
        return text.live(t, piece, offset + op.a, bytes.subarray(op.a, op.b));
      }
      case "close": {
        const stamp = codec.binaryFromHex(op.stamp);
        const body = text.close(t, stamp);
        if (body === null) return "nil";
        this.cells.push({ kind: 4, stamp, body });
        this.had[op.w].push(this.cells.length - 1);
        return codec.hex(body);
      }
      case "apply":
        return this.apply(op.w, op.c, op.cut !== undefined ? this.cells[op.c].body.subarray(0, op.cut) : undefined);
      case "cell":
        this.cells.push({ kind: op.kind, stamp: codec.binaryFromHex(op.stamp), body: codec.unhex(op.body) });
        return "cell";
    }
  }

  end(): void {
    const f64 = (v: number): string => {
      const w = codec.writer(8);
      codec.putF64(w, v);
      return codec.hex(codec.written(w));
    };
    for (const [i, t] of this.writers.entries()) {
      const parts: string[] = [];
      for (const name of text.order(t).keys()) {
        const [label, offset] = text.position(t, name)!;
        parts.push(`${codec.hex(name)}:${f64(label)}:${offset}:${text.standing(t, name) ? 1 : 0}`);
      }
      this.out.push(`writer ${i + 1}: ${codec.hex(text.content(t))} ${parts.join(",")} ${text.ids(t).length}`);
    }
    this.out.push(`steps ${text.steps()}`);
  }
}

// ---------------------------------------------------------------- what is done

const utf8 = new TextEncoder();
const LETTERS = ["a", "b", "c", "d", "e", "x", "y", "z", "é", "ß", "中", "😀", "﻿"];

function generate(r: Random, steps = STEPS): { ops: Op[]; world: World } {
  const world = new World();
  const ops: Op[] = [];
  const used: string[] = [];
  let clock = 0;
  const salt = (): string => codec.u32Binary(r.int(0, 0xffffffff)) + codec.u32Binary(r.int(0, 0xffffffff));
  const fresh = (): string => {
    // Now and then an id already used, as by two writers that were once one virtual machine.
    const id = used.length > 0 && r.int(1, 40) === 1 ? used[r.int(0, used.length - 1)] : salt();
    used.push(id);
    return codec.hex(id);
  };
  const stamp = (): string => codec.u64(++clock * 65536) + (r.int(1, 30) === 1 ? "\0".repeat(8) : salt());
  const typed = (most: number): { bytes: string; str?: 1 } => {
    let s = "";
    for (let n = r.int(1, most); n > 0; n--) s += LETTERS[r.int(0, r.int(1, 3) === 1 ? LETTERS.length - 1 : 5)];
    const bytes = codec.hex(utf8.encode(s));
    return r.int(1, 2) === 1 ? { bytes, str: 1 } : { bytes };
  };
  const pieceCount = (t: text.Text, piece: string): number => t.pieces.get(piece)?.count ?? 0;

  for (let k = 0; k < steps; k++) {
    const w = r.int(0, 2);
    const t = world.writers[w];
    const n = text.len(t);
    const pick = r.int(1, 100);
    let op: Op | null = null;
    if (pick <= 30) {
      op = { o: "insert", w, pos: r.int(1, 25) === 1 ? n + r.int(1, 3) : r.int(0, n), ...typed(4), fresh: fresh() };
    } else if (pick <= 38) {
      if (n > 0) op = { o: "delete", w, pos: r.int(0, n - 1), count: r.int(1, 6), fresh: fresh() };
    } else if (pick <= 46) {
      const names = [...text.order(t).keys()];
      const name = names.length === 0 || r.int(1, 6) === 1 ? "" : codec.hex(names[r.int(0, names.length - 1)]);
      const what = r.int(1, 60) === 1 ? { bytes: "" } : typed(3);
      op = { o: "after", w, name, ...what, fresh: fresh() };
    } else if (pick <= 52) {
      const names = [...text.order(t).keys()];
      if (names.length > 0) {
        const name = names[r.int(0, names.length - 1)];
        const left = pieceCount(t, name.slice(0, 8)) - codec.u32Of(name, 8);
        op = { o: "remove", w, name: codec.hex(name), count: r.int(1, Math.min(left, 4)), fresh: fresh() };
      }
    } else if (pick <= 60) {
      op = { o: "flush", w };
    } else if (pick <= 70) {
      if (world.flushes.length > 0) {
        const f = r.int(1, 3) === 1 ? r.int(0, world.flushes.length - 1) : world.flushes.length - 1;
        const size = world.flushes[f][2].length;
        const whole = r.int(1, 4) > 1;
        const a = whole ? 0 : r.int(0, size);
        op = { o: "live", w, f, a, b: whole ? size : r.int(a, size) };
      }
    } else if (pick <= 77) {
      op = { o: "close", w, stamp: codec.hex(stamp()) };
    } else if (pick <= 94) {
      if (world.cells.length > 0) {
        const c = r.int(0, world.cells.length - 1);
        op = r.int(1, 50) === 1 ? { o: "apply", w, c, cut: r.int(0, world.cells[c].body.length) } : { o: "apply", w, c };
      }
    } else if (pick <= 98) {
      // A bundle of pieces, as whoever wrote them may make at any time.
      const pieces = world.cells.filter((c) => c.kind === 4);
      if (pieces.length > 0) {
        const chosen = new Map<string, Cell>();
        for (let m = r.int(1, 5); m > 0; m--) {
          const c = pieces[r.int(0, pieces.length - 1)];
          chosen.set(c.stamp, c);
        }
        const inner = [...chosen.values()].sort((x, y) => (x.stamp < y.stamp ? -1 : 1));
        const b = codec.writer();
        codec.putU32(b, inner.length);
        for (const c of inner) codec.putBinary(b, c.stamp);
        for (const c of inner) {
          codec.putBinary(b, c.stamp);
          codec.put(b, c.body.subarray(0, 8));
          codec.putBytes(b, c.body.subarray(8));
        }
        op = { o: "cell", w, kind: 5, stamp: codec.hex(stamp()), body: codec.hex(codec.written(b)) };
      }
    } else if (pick === 99) {
      // A piece as no writer makes one, as a forger may: more after its operations, or one of their bytes changed.
      const pieces = world.cells.filter((c) => c.kind === 4 && c.body.length > 8);
      if (pieces.length > 0) {
        const body = pieces[r.int(0, pieces.length - 1)].body.slice();
        let bad = body;
        if (r.int(1, 2) === 1) {
          bad = new Uint8Array(body.length + r.int(1, 6));
          bad.set(body);
          for (let k = body.length; k < bad.length; k++) bad[k] = r.int(0, 255);
        } else {
          body[r.int(8, body.length - 1)] = r.int(0, 255);
        }
        op = { o: "cell", w, kind: 4, stamp: codec.hex(stamp()), body: codec.hex(bad) };
      }
    } else {
      op = { o: "cell", w, kind: 3, stamp: codec.hex(stamp()), body: typed(8).bytes };
    }
    if (op === null) continue;
    ops.push(op);
    world.step(op);
  }
  // Everyone seals, and has everything.
  for (let w = 0; w < 3; w++) {
    const op: Op = { o: "close", w, stamp: codec.hex(stamp()) };
    ops.push(op);
    world.step(op);
  }
  const count = world.cells.length;
  for (let w = 0; w < 3; w++) {
    const order = Array.from({ length: count }, (_, c) => c);
    r.shuffle(order);
    for (const c of order) {
      const op: Op = { o: "apply", w, c };
      ops.push(op);
      world.step(op);
    }
  }
  world.end();
  return { ops, world };
}

// ---------------------------------------------------------------- side by side

const began = performance.now();
const seeds: { seed: number; ops: Op[]; out: string[] }[] = [];
for (let seed = FIRST; seed < FIRST + SEEDS; seed++) {
  const { ops, world } = generate(random(seed));
  seeds.push({ seed, ops, out: world.out });
}
for (let seed = FIRST; seed < FIRST + LONG; seed++) {
  const { ops, world } = generate(random(1_000_000 + seed), LONG_STEPS);
  seeds.push({ seed: 1_000_000 + seed, ops, out: world.out });
}
// What does not read as operations is nothing, and waits for nothing, since nothing that comes could make it read: an
// operation there is none of, a reference of no kind, a deletion from the start, an extension of nothing, a reference
// to what its own piece has yet to make. What refers to what is not here waits for it, and once that has come is done as
// far as it reads. And a bundle is only what it names: nothing in it later than the last of those, nor anything at all
// if it names none. Held to text.luau as every seed is.
{
  const world = new World();
  const ops: Op[] = [];
  const waits: number[] = [];
  const ref = (piece: string, offset = 0) => "\x02" + piece + String.fromCharCode(offset);
  const insert = (left: string, bytes: string) => "\x01" + left + "\0" + String.fromCharCode(bytes.length) + bytes;
  const stamp = (k: number) => codec.u64((k + 1) * 65536) + "salt" + String.fromCharCode(k) + "...";
  const entry = (k: number, body: string) => stamp(k) + body.slice(0, 8) + String.fromCharCode(body.length - 8) + body.slice(8);
  const cells: [kind: number, body: string][] = [
    [4, "a".repeat(8) + "\x07"],
    [4, "b".repeat(8) + insert("\0", "ab") + "\x01\x05"],
    [4, "c".repeat(8) + insert(ref("d".repeat(8)), "x")],
    [4, "e".repeat(8) + insert(ref("d".repeat(8)), "y") + "\x03\0\x01"],
    [4, "f".repeat(8) + "\x02\x01z"],
    [4, "d".repeat(8) + insert("\0", "d")],
    [4, "g".repeat(8) + insert("\x01\x05", "b")], // after what this piece has not made
    [4, "h".repeat(8) + insert(ref("h".repeat(8), 3), "b")], // and so, named
    [4, "i".repeat(8) + insert("\0", "q") + "\x03\x01\x03\x01"], // the deletion of it
    [5, "\0\0\0\x01" + stamp(9) + entry(9, "j".repeat(8) + insert("\0", "J")) + entry(10, "k".repeat(8) + insert("\0", "K"))],
    [5, "\0\0\0\0" + entry(11, "l".repeat(8) + insert("\0", "L"))],
  ];
  cells.forEach(([kind, body], k) => {
    for (const op of [
      { o: "cell", w: 0, kind, stamp: codec.hex(stamp(k + 20)), body: codec.hex(codec.bytesOf(body)) },
      { o: "apply", w: 0, c: k },
    ] as Op[]) {
      ops.push(op);
      world.step(op);
    }
    waits.push(world.writers[0].waiting.length);
  });
  world.end();
  assert.deepEqual(waits, [0, 0, 1, 2, 2, 0, 0, 0, 0, 0, 0], "what waits");
  const read = text.read(world.writers[0]);
  assert(read.length === 7 && read.includes("q") && read.includes("J") && !read.includes("K") && !read.includes("L"), `the text is ${read}`);
  seeds.push({ seed: 0, ops, out: world.out });
}
// A sealed piece whose id (or re-keyed salt on collision) names the piece still open here asks for a rebuild rather
// than taking over the open piece or being dropped. Held to text.luau as every seed is.
{
  const world = new World();
  const ops: Op[] = [];
  const run = (op: Op) => {
    ops.push(op);
    world.step(op);
  };
  const insert = (bytes: string) => "\x01\0\0" + String.fromCharCode(bytes.length) + bytes;
  const openId = "O".repeat(8);
  const baseId = "B".repeat(8);
  const s1 = codec.u64(1 * 65536) + "1".repeat(8);
  const s2 = codec.u64(2 * 65536) + "2".repeat(8);
  const s3 = codec.u64(3 * 65536) + openId;
  // Writer 0 opens openId; incoming piece with id === openId must rebuild.
  run({ o: "insert", w: 0, pos: 0, bytes: codec.hex(utf8.encode("alice")), fresh: codec.hex(openId) });
  run({ o: "cell", w: 0, kind: 4, stamp: codec.hex(s2), body: codec.hex(codec.bytesOf(openId + insert("evil"))) });
  const direct = text.apply(world.writers[0], 4, s2, codec.bytesOf(openId + insert("evil")));
  assert.equal(direct, "rebuild", "direct id === t.open collision did not rebuild");
  assert.equal(world.writers[0].open, openId, "open piece was cleared");
  assert.equal(world.writers[0].pieces.get(openId)?.stamp, "", "open piece was stamped by incoming cell");
  assert.equal(text.read(world.writers[0]), "alice", "open piece was corrupted by incoming cell");
  run({ o: "apply", w: 0, c: 0 });
  // Writer 1 has sealed baseId and open openId; incoming piece with id === baseId and salt === openId must rebuild.
  run({ o: "cell", w: 1, kind: 4, stamp: codec.hex(s1), body: codec.hex(codec.bytesOf(baseId + insert("base"))) });
  run({ o: "apply", w: 1, c: 1 });
  run({ o: "insert", w: 1, pos: 4, bytes: codec.hex(utf8.encode("alice")), fresh: codec.hex(openId) });
  run({ o: "cell", w: 1, kind: 4, stamp: codec.hex(s3), body: codec.hex(codec.bytesOf(baseId + insert("evil2"))) });
  const rekeyed = text.apply(world.writers[1], 4, s3, codec.bytesOf(baseId + insert("evil2")));
  assert.equal(rekeyed, "rebuild", "re-keyed salt === t.open collision did not rebuild");
  assert.equal(world.writers[1].pieces.get(openId)?.stamp, "", "open piece was stamped on re-keyed collision");
  run({ o: "apply", w: 1, c: 2 });
  world.end();
  seeds.push({ seed: -1, ops, out: world.out });
}
const ran = performance.now();

const input = JSON.stringify({ seeds: seeds.map((s) => ({ ops: s.ops.map((op) => ({ ...op, w: op.w + 1, ...(op.o === "apply" || op.o === "live" ? lua(op) : {}) })) })) });
const luau = relative(here, join(root, "luau/zsp/text")).split(sep).join("/"); // as require takes it, on Windows too
const theirs = execFileSync("lune", ["run", join(here, "text.luau"), luau], { input, maxBuffer: 1 << 30 }).toString().replace(/\n$/, "").split("\n");
const replayed = performance.now();

// Luau counts from one.
function lua(op: Op): object {
  if (op.o === "apply") return { c: op.c + 1 };
  if (op.o === "live") return { f: op.f + 1 };
  return {};
}

let at = 0;
let ops = 0;
let steps = 0;
let threw = 0;
for (const s of seeds) {
  for (const [k, ours] of s.out.entries()) {
    const other = theirs[at++];
    if (ours !== other) {
      const op = k < s.ops.length ? JSON.stringify(s.ops[k]) : "the end";
      assert.fail(`seed ${s.seed}, step ${k + 1} (${op}):\n  text.ts   ${ours}\n  text.luau ${other}`);
    }
  }
  ops += s.ops.length;
  threw += s.out.filter((line) => line.startsWith("!")).length;
  steps = Number(s.out[s.out.length - 1].slice(6));
}
assert.equal(at, theirs.length);
console.log(
  `${SEEDS} seeds and ${LONG} long ones, ${ops} steps (${threw} throwing in both), ${steps} steps in finding places: text.ts ${(ran - began).toFixed(0)} ms, ` +
    `text.luau ${(replayed - ran).toFixed(0)} ms`,
);
// Typing in a long text, anywhere in it, looks at a few of its spans, however many it has: where a place is, is found by
// way of blocks of them, not by counting them all. What is counted is how often whether a span is dead is asked.
{
  const r = random(7);
  let n = 0;
  const fresh = () => codec.u32Binary(0) + codec.u32Binary(++n);
  const t = text.create();
  for (let k = 0; k < 64000; k++) {
    text.insert(t, r.int(0, text.len(t)), "a", fresh);
    text.close(t, codec.u64(k * 65536) + "stamp" + codec.u32Binary(k) + "...");
  }
  let asked = 0;
  const held = t as unknown as { spans?: { dead: boolean }[]; blocks?: { spans: { dead: boolean }[] }[] };
  for (const s of held.spans ?? held.blocks!.flatMap((b) => b.spans)) {
    let dead = s.dead;
    Object.defineProperty(s, "dead", {
      get: () => (asked++, dead),
      set: (v: boolean) => void (dead = v),
    });
  }
  for (let k = 0; k < 2000; k++) text.insert(t, text.len(t), "x", fresh);
  const at = Math.floor(text.len(t) / 2);
  for (let k = 0; k < 2000; k++) text.insert(t, at + k, "y", fresh);
  for (let k = 0; k < 1000; k++) text.erase(t, at + 1000, 1, fresh);
  for (let k = 0; k < 2000; k++) text.insert(t, r.int(0, text.len(t)), "z", fresh), text.erase(t, r.int(0, text.len(t) - 1), 1, fresh);
  assert(asked / 9000 < 100, `${asked / 9000} spans looked at for each of 9,000 edits of a text of ${text.len(t)} bytes`);
}

console.log("ok");
