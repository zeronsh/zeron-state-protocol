import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { where as q, type Where } from "../src/ask.ts";
import * as codec from "../src/codec.ts";
import * as text from "../src/text.ts";
import { cells, columns, slotsHeld, type Client, type Column, type Stored } from "../src/client.ts";
import * as m from "../src/mirror.ts";
import { board, derive, document, hostile, latest, mutate, rows, words } from "./mirror_cases.ts";
import { ack, admit, drain, evaluate, hear, liveRows, peer as makePeer, resync, rowsOf, run, sendCells, store, take, type Peer } from "./peers.ts";
import { random, type Random } from "./random.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const SEEDS = Number(process.argv[2] ?? 40);
const MODE = process.argv[3] ?? "both";
const FIRST = Number(process.argv[4] ?? 1);
if (!["quick", "plain", "both"].includes(MODE)) throw new Error("the mode is quick, plain or both");
if (MODE === "plain") m._plain(true);

let rng: Random = random(1);
const R = (n: number) => rng.int(1, n);
const RR = (lo: number, hi: number) => rng.int(lo, hi);
const bytes = (n: number) => Uint8Array.from({ length: n }, () => rng.int(0, 255));
let clock = 0;

const utf8 = new TextEncoder();
const strict = new TextDecoder("utf-8", { fatal: true });
const ZERO = "\0".repeat(16);
const hex = codec.hex;

const name = (s: string) => codec.binary(utf8.encode(s));


interface Said {
  owner: string;
  field: string;
  kind: number;
  stamp: string;
  marker: string;
  present: boolean;
  key: string;
  parent: string;
  from: string;
  back: string;
  size: number;
}

function wheres(client: Client): Map<string, Said> {
  const out = new Map<string, Said>();
  for (const [id, row] of rows(client)) {
    if (row.dead) continue;
    const cell = latest(row, 255);
    if (!cell) continue;
    try {
      const r = codec.reader(cell.body);
      const w: Said = { owner: codec.takeBinary(r, 16), field: codec.binary(codec.bytes(r)), kind: codec.u8(r), stamp: cell.stamp, marker: "", present: false, key: "", parent: "", from: "", back: "", size: 0 };
      const rest = codec.binary(codec.rest(r));
      if (w.kind === 1) {
        w.marker = rest;
      } else if (w.kind === 2) {
        w.present = rest.length > 0 && rest.charCodeAt(0) !== 0;
        w.key = rest.slice(1);
      } else if (w.kind === 3) {
        [w.parent, w.marker, w.from, w.back, w.size] = [rest.slice(0, 16), rest.slice(16, 28), rest.slice(28, 44), rest.slice(44, 56), rest.length];
      }
      out.set(id, w);
    } catch (e) {
      if (!(e instanceof codec.Malformed)) throw e;
    }
  }
  return out;
}

type Any = any;

const resolvedOf = new WeakMap<Client, Map<string, string>>();
const peerOf = new WeakMap<Client, Peer>();
const peer: typeof makePeer = (...args) => {
  const p = makePeer(...args);
  peerOf.set(p.client, p);
  return p;
};

function heardOf(client: Client, id: string): boolean {
  const p = peerOf.get(client);
  const row = p?.rows.get(id);
  if (!p || !row) return false;
  if (p.dead.has(id)) return true;
  for (const k of row.keys()) if (k.charCodeAt(1) === 2) return true;
  return false;
}

function grounded(client: Client, ws: Map<string, Said>, id: string): boolean {
  const seen = new Set([id]);
  const tree = ws.get(id)!;
  for (let at = id; ; ) {
    const w = ws.get(at);
    if (!w || w.kind !== 3 || w.size !== 56 || w.owner !== tree.owner || w.field !== tree.field) return true;
    const p = w.parent;
    if (p === ZERO || seen.has(p)) return true;
    seen.add(p);
    if (!ws.has(p)) return rows(client).has(p) || heardOf(client, p) || peerOf.get(client)?.settled === true;
    at = p;
  }
}

function model(client: Client, schema: m.MapSchema, whole = false): Any {
  const complete = whole || peerOf.get(client)?.settled === true;
  const ws = wheres(client);
  const row = (id: string): Stored | undefined => {
    const r = rows(client).get(id);
    return r && !r.dead ? r : undefined;
  };
  const value = (col: Column<any>, r: Stored): unknown => {
    if (col.text) {
      let t = r.texts?.get(col.slot);
      if (!t) {
        t = text.create();
        const sorted = cells(r, col.slot).sort((a, b) => (a.stamp < b.stamp ? -1 : a.stamp > b.stamp ? 1 : 0));
        for (const cell of sorted) text.apply(t, cell.kind, cell.stamp, cell.body);
      }
      return text.read(t);
    }
    const cell = latest(r, col.slot);
    if (!cell || cell.body.length === 0) return undefined;
    try {
      return col.decode(cell.body);
    } catch {
      return undefined;
    }
  };
  const seq = (id: string, slot: number): text.Text | undefined => (row(id) ? client.heldText(hex(id), slot) : undefined);
  const standing = new Set([derive("")]);
  const box = (b: m.Schema, owner: string, field: string): Any => {
    if (b.kind === "map") {
      standing.add(derive(owner, name(field)));
      return map(b, derive(owner, name(field)));
    }
    if (!row(owner) && !standing.has(owner)) return b.kind === "record" ? {} : [];
    if (b.kind === "list" && !("kind" in b.of)) {
      const t = seq(owner, b.slot);
      const out: unknown[] = [];
      if (t) {
        const all = text.content(t);
        let at = 0;
        while (at < all.length) {
          const r = codec.reader(all.subarray(at));
          let n: number;
          try {
            n = codec.varint(r);
          } catch {
            break;
          }
          if (at + r.pos + n > all.length) break;
          try {
            const v = b.of.decode(all.subarray(at + r.pos, at + r.pos + n));
            if (v !== undefined) out.push(v);
          } catch {}
          at += r.pos + n;
        }
      }
      return out;
    } else if (b.kind === "list") {
      const t = seq(owner, b.slot);
      const order = t ? text.order(t) : new Map<string, number>();
      const items: { id: string; at: number }[] = [];
      for (const [id, w] of ws) if (w.owner === owner && w.field === name(field) && w.kind === 1 && order.has(w.marker)) items.push({ id, at: order.get(w.marker)! });
      items.sort((x, y) => x.at - y.at || (x.id < y.id ? -1 : 1));
      return items.map((it) => map(b.of, it.id));
    } else if (b.kind === "record") {
      const out: Record<string, unknown> = {};
      for (const [id, w] of ws) {
        if (w.owner === owner && w.field === name(field) && w.kind === 2 && w.present && id === derive(owner, name(field), w.key)) {
          let key: string;
          try {
            key = strict.decode(codec.bytesOf(w.key));
          } catch {
            continue;
          }
          if ("kind" in b.of) out[key] = map(b.of, id);
          else {
            const v = value(b.of, row(id)!);
            if (v !== undefined) out[key] = v;
          }
        }
      }
      return out;
    } else {
      const nodes = new Map<string, Said>(), parent = new Map<string, string>(), marker = new Map<string, string>();
      for (const [id, w] of ws) {
        if (w.owner === owner && w.field === name(field) && w.kind === 3 && w.size === 56) {
          nodes.set(id, w);
          parent.set(id, w.parent);
          marker.set(id, w.marker);
        }
      }
      const undone = new Set<string>();
      const gone = (id: string): boolean => {
        if (id === ZERO || nodes.has(id)) return false;
        const r = rows(client).get(id);
        if (r && (r.dead === true || latest(r, 255) !== undefined)) return true;
        return complete || heardOf(client, id);
      };
      const undo = (id: string) => {
        const w = nodes.get(id)!;
        if (undone.has(id) || gone(w.from)) {
          parent.set(id, ZERO);
          marker.set(id, "");
        } else {
          parent.set(id, w.from);
          marker.set(id, w.back === "\0".repeat(12) ? "" : w.back);
        }
        undone.add(id);
      };
      for (const id of nodes.keys()) if (gone(parent.get(id)!)) undo(id);
      const loop = (): string[] | undefined => {
        for (const start of [...nodes.keys()].sort()) {
          const seen = new Map<string, number>(), path: string[] = [];
          let at = start;
          while (at !== ZERO && nodes.has(at) && !seen.has(at)) {
            seen.set(at, path.length);
            path.push(at);
            at = parent.get(at)!;
          }
          if (at !== ZERO && nodes.has(at) && seen.has(at)) return path.slice(seen.get(at));
        }
        return undefined;
      };
      for (let l = loop(); l; l = loop()) {
        let last = l[0];
        for (const id of l) if (nodes.get(id)!.stamp > nodes.get(last)!.stamp) last = id;
        undo(last);
      }
      resolvedOf.set(client, new Map([...parent].map(([k, v]) => [hex(k), hex(v)])));
      const reaches = (id: string): boolean => {
        for (let n = 0; id !== ZERO; n++) {
          if (!nodes.has(id) || n > 10000) return false;
          id = parent.get(id)!;
        }
        return true;
      };
      const level = (under: string): Any[] => {
        const t = seq(under === ZERO ? owner : under, b.slot);
        const order = t ? text.order(t) : new Map<string, number>();
        const items: { id: string; at: number }[] = [];
        for (const id of nodes.keys()) {
          const at = order.get(marker.get(id)!) ?? (marker.get(id) === "" ? Infinity : undefined);
          if (parent.get(id) === under && reaches(id) && at !== undefined) items.push({ id, at });
        }
        items.sort((x, y) => (x.at !== y.at ? (x.at < y.at ? -1 : 1) : x.id < y.id ? -1 : 1));
        return items.map((it) => ({ ...map(b.of, it.id), children: level(it.id) }));
      };
      return level(ZERO);
    }
  };
  const map = (s: m.MapSchema, id: string): Any => {
    const r = row(id);
    const out: Record<string, unknown> = { id: hex(id) };
    for (const [field, f] of Object.entries(s.fields)) {
      if ("kind" in f) out[field] = box(f, id, field);
      else if (r) out[field] = value(f, r);
    }
    return out;
  };
  return map(schema, derive(""));
}

function equal(a: unknown, b: unknown, ids = true): boolean {
  if (a === "") a = undefined;
  if (b === "") b = undefined;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return Object.is(a, b);
  const x = a as Record<string, unknown>, y = b as Record<string, unknown>;
  for (const k of Object.keys(x)) if ((ids || k !== "id") && !equal(x[k], y[k], ids)) return false;
  for (const k of Object.keys(y)) if ((ids || k !== "id") && !equal(x[k], y[k], ids)) return false;
  return true;
}

function differ(a: unknown, b: unknown, path: string): string | undefined {
  if (equal(a, b)) return undefined;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return `${path}: ${String(a)} / ${String(b)}`;
  const x = a as Record<string, unknown>, y = b as Record<string, unknown>;
  for (const k of new Set([...Object.keys(x), ...Object.keys(y)])) {
    const d = differ(x[k], y[k], `${path}.${k}`);
    if (d) return d;
  }
  return path;
}

function show(v: unknown): string {
  if (typeof v !== "object" || v === null) return String(v);
  const parts = Object.keys(v)
    .filter((k) => k !== "id")
    .map((k) => `${k}=${show((v as Record<string, unknown>)[k])}`)
    .sort();
  return "{" + parts.join(", ") + "}";
}

function plain(v: unknown): unknown {
  if (typeof v !== "object" || v === null) return v;
  if (Array.isArray(v)) return v.map(plain);
  const out: Record<string, unknown> = {};
  for (const k of Object.keys(v)) out[k] = plain((v as Record<string, unknown>)[k]);
  return out;
}

class Failed extends Error {}

const Board = board();
let hostileClock = 0;
let asks = 0, given = 0;

async function both(): Promise<void> {
  const self = fileURLToPath(import.meta.url);
  const results = await Promise.all(
    ["quick", "plain"].map(
      (mode) =>
        new Promise<{ code: number | null; out: string }>((done) => {
          const p = spawn(process.execPath, [self, String(SEEDS), mode, String(FIRST)], { stdio: ["ignore", "pipe", "pipe"] });
          let out = "";
          p.stdout.on("data", (d) => (out += d));
          p.stderr.on("data", (d) => (out += d));
          p.on("close", (code) => done({ code, out }));
        }),
    ),
  );
  for (const r of results) process.stdout.write(r.out.replace(/^ok\n/m, ""));
  if (results.some((r) => r.code !== 0)) process.exit(1);
  console.log("ok");
}

function must(ok: unknown, what: string): asserts ok {
  if (!ok) throw new Failed(what);
}

function cases(): void {
  rng = random(0);
  clock = 1800000000;
  const unread = (p: Peer, cells: Uint8Array) => sendCells(p, rowsOf(p, store(p, cells)));
  const pass = (from: Peer, to: Peer, since: number, read: boolean) => {
    for (let k = since; k < from.out.length; k++) {
      if (read) hear(to, from.out[k]);
      else unread(to, from.out[k]);
    }
  };
  const a = peer(bytes, () => clock * 1000), b = peer(bytes, () => clock * 1000);
  const doc = { scope: 1, name: document, schema: Board };
  const da = m.open(a.client, doc), db = m.open(b.client, doc);
  const A = (): m.Doc<typeof Board> => da.state, B = (): m.Doc<typeof Board> => db.state;
  run(a);
  run(b);
  void da.set({ title: "board", tasks: [{ title: "first", tags: [], steps: [{ name: "one" }], plan: {} }] });
  run(a);
  pass(a, b, 0, true);
  must(B().tasks[0]?.title === "first" && B().tasks[0].steps.length === 1, "b has what a set");

  let since = a.out.length;
  void da.update((d) => void (d.tasks[0].title = "second"));
  run(a);
  pass(a, b, since, false);
  let mine = b.out.length;
  void db.update((d) => void (d.title = "renamed"));
  run(b);
  pass(b, a, mine, true);
  must(B().tasks[0].title === "second", `b wrote back what it had not read: ${B().tasks[0].title}`);
  must(A().tasks[0].title === "second" && A().title === "renamed", "and a has both");

  const task = A().tasks[0].id;
  since = a.out.length;
  void a.client.write(1, (change) => change.place(task, "elsewhere", 0));
  run(a);
  pass(a, b, since, true);
  must(B().tasks.length === 0, "away");
  since = a.out.length;
  void a.client.write(1, (change) => change.place(task, "mirror/" + document, 0));
  run(a);
  pass(a, b, since, true);
  must(B().tasks.length === 1, "and back");
  mine = b.out.length;
  void db.update((d) => void (d.title = "again"));
  run(b);
  pass(b, a, mine, true);
  must(B().tasks[0].steps.length === 1, "b let go of what is in a row that came back");
  must(A().tasks[0].steps.length === 1, "and so a has lost it");

  void da.update((d) => void (d.count = NaN));
  run(a);
  since = a.out.length;
  void da.set(structuredClone(A()) as m.Input<typeof Board>);
  run(a);
  must(a.out.length === since, "NaN as it was is written again");
  da.close();
  db.close();

  {
    const w = peer(bytes, () => clock * 1000);
    const dw = m.open(w.client, doc);
    run(w);
    void dw.set({ tasks: ["a", "b", "c"].map((title) => ({ title, tags: [], steps: [], plan: {} })) });
    run(w);
    const r = peer(bytes, () => clock * 1000, false);
    let got!: m.Found<m.At<typeof Board, readonly ["tasks"]>>;
    const asked = m.ask(r.client, doc, ["tasks"], { order: ["title"], limit: 1 }, (x) => (got = x));
    asked.move(1, 1);
    admit(r);
    for (const c of w.out) hear(r, c);
    run(r);
    must(got.status === "ready" && got.first === 1 && got.rows.length === 1 && got.rows[0].title === "b", `the second: ${got.rows[0]?.title}`);
    asked.stop();
    dw.close();
  }

  {
    const p = peer(bytes, () => clock * 1000), q2 = peer(bytes, () => clock * 1000);
    const dp = m.open(p.client, doc), dq = m.open(q2.client, doc);
    run(p);
    run(q2);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    void dp.update((d) => {
      d.outline.push(node("n"), node("m"));
      d.outline[0].children.push(node("x"));
    });
    run(p);
    pass(p, q2, 0, true);
    const sp = p.out.length, sq = q2.out.length;
    clock += 1;
    void dp.update((d) => {
      const mm = d.outline.splice(1, 1)[0];
      d.outline[0].children[0].children.push(mm);
    });
    run(p);
    clock += 1;
    void dq.update((d) => {
      const x = d.outline[0].children.splice(0, 1)[0];
      d.outline[1].children.push(x);
    });
    run(q2);
    const moved = q2.out.length;
    clock += 1;
    void dq.update((d) => {
      const n = d.outline.splice(0, 1)[0];
      d.outline[0].children.push(n);
    });
    run(q2);
    for (let k = sq; k < moved; k++) hear(p, q2.out[k]);
    clock += 1;
    const before = p.out.length;
    void dp.update((d) => {
      const n = d.outline[0];
      must(n.name === "n" && n.children[0].name === "x" && n.children[0].children[0].name === "m", `p sees ${show(plain(d.outline))}`);
      n.children[0].children[0].name = "m2";
    });
    run(p);
    must(p.out.length > before, "nothing was written");
    pass(p, q2, sp, true);
    pass(q2, p, moved, true);
    for (const [who, d] of [[p, dp], [q2, dq]] as const) {
      let count = 0;
      const walk = (level: readonly Any[]) => {
        for (const n of level) {
          count++;
          walk(n.children);
        }
      };
      walk(d.state.outline as readonly Any[]);
      must(equal(d.state, model(who.client, Board)), "the mirror is not the model");
      must(count === 3, `${count} of 3 nodes are shown after a move made in a loop is undone: ${show(d.state.outline)}`);
    }
    must(equal(dp.state, dq.state), "the two differ");
    dp.close();
    dq.close();
  }

  {
    const p = peer(bytes, () => clock * 1000), q2 = peer(bytes, () => clock * 1000);
    const dp = m.open(p.client, doc), dq = m.open(q2.client, doc);
    run(p);
    run(q2);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    void dp.update((d) => {
      d.outline.push(node("p"), node("z"));
      d.outline[0].children.push(node("x"));
      d.outline[1].children.push(node("y"));
    });
    run(p);
    pass(p, q2, 0, true);
    const sp = p.out.length, sq = q2.out.length;
    clock += 1;
    void dq.update((d) => {
      const z = d.outline.splice(1, 1)[0];
      d.outline[0].children[0].children.push(z);
    });
    run(q2);
    clock += 1;
    void dp.update((d) => {
      const x = d.outline[0].children.splice(0, 1)[0];
      d.outline[1].children[0].children.push(x);
    });
    run(p);
    clock += 1;
    void dp.update((d) => {
      must(d.outline[0].name === "p" && d.outline[0].children.length === 0, `p sees ${show(plain(d.outline))}`);
      d.outline.splice(0, 1);
    });
    run(p);
    pass(p, q2, sp, true);
    pass(q2, p, sq, true);
    const names = (level: readonly Any[], into: string[]): string[] => {
      for (const x of level) {
        into.push(x.name);
        names(x.children, into);
      }
      return into;
    };
    for (let round = 1; round <= 2; round++) {
      for (const [who, d] of [[p, dp], [q2, dq]] as const) {
        const shown = names(d.state.outline as readonly Any[], []).join(" ");
        must(equal(d.state, model(who.client, Board)), "the mirror is not the model");
        must(shown === "x z y", `${shown} is shown, not x z y, after a loop undone back to a node deleted: round ${round}`);
      }
      const before = p.out.length;
      void dp.update(() => {});
      run(p);
      pass(p, q2, before, true);
    }
    dp.close();
    dq.close();
  }

  for (const kind of ["delete", "rename"]) {
    const p = peer(bytes, () => clock * 1000), q2 = peer(bytes, () => clock * 1000);
    const dp = m.open(p.client, doc), dq = m.open(q2.client, doc);
    run(p);
    run(q2);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    void dp.update((d) => {
      d.outline.push(node("q"));
      if (kind === "delete") d.outline[0].children.push(node("x"));
      else d.outline.unshift(node("x"));
    });
    run(p);
    pass(p, q2, 0, true);
    const sp = p.out.length, sq = q2.out.length;
    clock += 1;
    void dp.update((d) => void d.outline.push(node("p")));
    run(p);
    const made = p.out.length;
    clock += 1;
    void dp.update((d) => {
      const x = kind === "delete" ? d.outline[0].children.splice(0, 1)[0] : d.outline.splice(0, 1)[0];
      d.outline[d.outline.length - 1].children.push(x);
    });
    run(p);
    pass(p, q2, made, true);
    clock += 1;
    void dq.update((d) => {
      must(d.outline.map((n) => n.name).join(" ") === "q" && d.outline[0].children.length === 0, `q2 sees ${show(plain(d.outline))} while p is on its way`);
      const k = d.outline.findIndex((n) => n.name === "q");
      if (kind === "delete") d.outline.splice(k, 1);
      else d.outline[k].name = "q2";
    });
    run(q2);
    for (let k = sp; k < made; k++) hear(q2, p.out[k]);
    pass(q2, p, sq, true);
    const names = (level: readonly Any[], into: string[]): string[] => {
      for (const x of level) {
        into.push(x.name);
        names(x.children, into);
      }
      return into;
    };
    const want = kind === "delete" ? "p x" : "q2 p x";
    for (const [who, d] of [[p, dp], [q2, dq]] as const) {
      const shown = names(d.state.outline as readonly Any[], []).join(" ");
      must(equal(d.state, model(who.client, Board)), "the mirror is not the model");
      must(shown === want, `${shown} is shown, not ${want}, after a move into a node on its way, then a ${kind}`);
    }
    dp.close();
    dq.close();
  }

  {
    const w = peer(bytes, () => clock * 1000);
    const dw = m.open(w.client, doc);
    run(w);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    void dw.update((d) => {
      d.outline.push(node("q"));
      d.outline[0].children.push(node("x"));
    });
    run(w);
    const first = w.out.length;
    clock += 1;
    void dw.update((d) => void d.outline.push(node("p")));
    run(w);
    const made = w.out.length;
    clock += 1;
    void dw.update((d) => void d.outline[1].children.push(d.outline[0].children.splice(0, 1)[0]));
    run(w);
    const r = peer(bytes, () => clock * 1000, false);
    let got!: m.Found<m.At<typeof Board, readonly ["outline"]>>;
    const asked = m.ask(r.client, doc, ["outline"], { order: ["name"], limit: 1000 }, (x) => (got = x));
    admit(r);
    for (let k = 0; k < first; k++) hear(r, w.out[k]);
    for (let k = made; k < w.out.length; k++) hear(r, w.out[k]);
    run(r);
    const names = () => got.rows.map((x) => `${x.name}(${x.children.length})`).join(" ");
    must(got.status === "ready" && names() === "q(1) x(0)", `one asking sees ${names()} while p is on its way to what it asks: ${got.status}`);
    for (let k = first; k < made; k++) hear(r, w.out[k]);
    run(r);
    must(names() === "p(1) q(0) x(0)", `one asking sees ${names()} once p has come`);
    asked.stop();
    dw.close();
  }

  for (const watching of [true, false]) {
    const a = peer(bytes, () => clock * 1000), r = peer(bytes, () => clock * 1000);
    const another = { scope: 1, name: "another", schema: Board };
    const da = m.open(a.client, doc), dz = m.open(a.client, another);
    run(a);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    void da.update((d) => void d.outline.push(node("x")));
    run(a);
    const mine = a.out.length;
    void dz.update((d) => void d.outline.push(node("z")));
    run(a);
    let x = "", z = "", at = "";
    for (const [id, w] of wheres(a.client)) {
      if (w.kind === 3 && w.owner === derive("")) [x, at] = [id, w.marker];
      else if (w.kind === 3) z = id;
    }
    for (let k = 0; k < mine; k++) hear(r, a.out[k]);
    const dr = m.open(r.client, doc), dy = watching ? m.open(r.client, another) : undefined;
    run(r);
    clock += 1;
    const where = codec.writer();
    codec.putBinary(where, derive(""));
    codec.putBytes(where, utf8.encode("outline"));
    codec.putU8(where, 3);
    codec.putBinary(where, z + at + ZERO + "\0".repeat(12));
    const ms = Math.floor(clock * 1000);
    const w = codec.writer();
    codec.putU8(w, 3);
    codec.putBinary(w, x);
    codec.putU8(w, 255);
    codec.putBinary(w, codec.u32Binary(Math.floor(ms / 65536)) + String.fromCharCode((ms % 65536) >> 8, ms % 256, 0, 1) + "\x01".repeat(8));
    codec.putBytes(w, codec.written(where).slice());
    hear(r, codec.written(w).slice());
    run(r);
    const shown = () => dr.state.outline.map((n) => n.name).join(" ");
    must(shown() === "", "x waits for z");
    for (let k = mine; k < a.out.length; k++) hear(r, a.out[k]);
    run(r);
    must(equal(dr.state, model(r.client, Board)), "the mirror is not the model");
    must(shown() === "x", `x is back once z turns out to be in another document, watching it: ${watching}`);
    dy?.close();
    run(r);
    void dr.update((d) => void (d.outline[0].name = "y"));
    run(r);
    must(equal(dr.state, model(r.client, Board)), `the mirror is not the model once z's document is closed: ${show(plain(dr.state.outline))}`);
    must(shown() === "y", "x stays once z's document is closed");
    da.close();
    dz.close();
    dr.close();
  }

  {
    const a = peer(bytes, () => clock * 1000), r = peer(bytes, () => clock * 1000, true, true);
    r.partial = true;
    const another = { scope: 1, name: "another", schema: Board };
    const da = m.open(a.client, doc), dz = m.open(a.client, another);
    run(a);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    void da.update((d) => void d.outline.push(node("x")));
    run(a);
    void dz.update((d) => void d.outline.push(node("z")));
    run(a);
    let x = "", z = "", at = "";
    for (const [id, w] of wheres(a.client)) {
      if (w.kind === 3 && w.owner === derive("")) [x, at] = [id, w.marker];
      else if (w.kind === 3) z = id;
    }
    const dr = m.open(r.client, doc), dy = m.open(r.client, another);
    run(r);
    for (const cells of a.out) hear(r, cells);
    clock += 1;
    const where = codec.writer();
    codec.putBinary(where, derive(""));
    codec.putBytes(where, utf8.encode("outline"));
    codec.putU8(where, 3);
    codec.putBinary(where, z + at + ZERO + "\0".repeat(12));
    const ms = Math.floor(clock * 1000);
    const w = codec.writer();
    codec.putU8(w, 3);
    codec.putBinary(w, x);
    codec.putU8(w, 255);
    codec.putBinary(w, codec.u32Binary(Math.floor(ms / 65536)) + String.fromCharCode((ms % 65536) >> 8, ms % 256, 0, 1) + "\x01".repeat(8));
    codec.putBytes(w, codec.written(where).slice());
    hear(r, codec.written(w).slice());
    run(r);
    const shown = () => dr.state.outline.map((n) => n.name).join(" ");
    must(shown() === "x", `x is back, z being in another document: ${shown()}`);
    r.holding = true;
    void dy.update((d) => void d.outline.splice(0, 1));
    run(r);
    r.holding = false;
    const held = r.held.splice(0);
    must(held.length > 0 && dy.state.outline.length === 0, "r deletes z");
    ack(r, held[held.length - 1].seq, held.map((h) => h.seq));
    must(equal(dr.state, model(r.client, Board)), `the mirror is not the model once r's delete of z is refused: ${show(plain(dr.state.outline))}`);
    must(shown() === "x", `x stays back once r's delete of z is refused: ${shown()}`);
    dy.close();
    run(r);
    must(!rows(r.client).has(z), "z is let go of once its document is closed");
    const since = a.out.length;
    void da.update((d) => void d.outline.push(node("y")));
    run(a);
    for (let k = since; k < a.out.length; k++) hear(r, a.out[k]);
    run(r);
    must(equal(dr.state, model(r.client, Board)), `the mirror is not the model once z is let go of: ${show(plain(dr.state.outline))}`);
    must(shown() === "y x", `x stays back once z is let go of: ${shown()}`);
    da.close();
    dz.close();
    dr.close();
  }

  {
    const a = peer(bytes, () => clock * 1000), b = peer(bytes, () => clock * 1000, false);
    const da = m.open(a.client, doc), db = m.open(b.client, doc);
    run(a);
    run(b);
    admit(b);
    run(b);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    void da.update((d) => void d.outline.push(node("q"), node("x")));
    run(a);
    const made = a.out.length;
    void da.update((d) => void d.outline.push(node("p")));
    run(a);
    const skip = a.out.length;
    void da.update((d) => void d.outline[2].children.push(d.outline.splice(1, 1)[0]));
    run(a);
    for (let k = 0; k < a.out.length; k++) if (k < made || k >= skip) hear(b, a.out[k]);
    const shown = db.state.outline.map((n) => n.name).join(" ");
    must(equal(db.state, model(b.client, Board)), `the mirror is not the model on a device that opened the document before it was connected: ${show(plain(db.state.outline))}`);
    must(shown === "q", `x waits for p on a device that opened the document before it was connected: ${shown}`);
    da.close();
    db.close();
  }

  for (const [confirmed, split] of [[false, false], [true, false], [false, true], [true, true]]) {
    const a = peer(bytes, () => clock * 1000), b = peer(bytes, () => clock * 1000);
    a.answerWatches = b.answerWatches = confirmed;
    const da = m.open(a.client, doc), db = m.open(b.client, doc);
    const da2 = m.open(a.client, doc);
    run(a);
    run(b);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    const names = () => da.state.outline.map((n) => n.name + "(" + n.children.map((k) => k.name).join(" ") + ")").join(" ");
    a.holding = true;
    void da.update((d) => void d.outline.push(node("q"), node("x")));
    run(a);
    const w0 = a.held.splice(0)[0];
    take(a, w0.cells);
    ack(a, w0.seq);
    hear(b, w0.cells);
    run(b);
    void da.update((d) => void d.outline.push(node("p")));
    run(a);
    const p = codec.binary(codec.unhex(da.state.outline[2].id));
    void da.update((d) => void d.outline[2].children.push(d.outline.splice(1, 1)[0]));
    run(a);
    void da.update((d) => void d.outline.splice(1, 1));
    run(a);
    a.holding = false;
    const [w1, w2, w3] = a.held.splice(0);
    must(w1 && w2 && w3 && names() === "q()", "three writes");
    let first: number | undefined;
    if (split) {
      ack(a, w1.seq, [w1.seq]);
      run(a);
      first = a.client.takenBack(p);
      must(first !== undefined, "p is taken back with its making");
    }
    take(a, w2.cells);
    ack(a, w3.seq, split ? [w3.seq] : [w1.seq, w3.seq]);
    run(a);
    must(!split || a.client.takenBack(p) !== first, "a row taken back twice is marked with each take-back's own number");
    must(equal(da.state, model(a.client, Board)), `the mirror is not the model once p's making and deleting are refused: ${show(plain(da.state.outline))}`);
    must(equal(da2.state, da.state), `a second mirror of the document is not the first once p's making and deleting are refused: ${show(plain(da2.state.outline))}`);
    must(names() === (confirmed ? "q() x()" : "q()"), `x is back once p turns out never to have been made, or waits for p while it may yet come: ${names()}`);
    const da3 = m.open(a.client, doc);
    run(a);
    must(equal(da3.state, da.state), `a mirror opened once p's making and deleting are refused is not the first: ${show(plain(da3.state.outline))}`);
    da3.close();
    a.holding = true;
    void da2.update((d) => void d.outline.push(node("y")));
    run(a);
    a.holding = false;
    const w4 = a.held.splice(0)[0];
    take(a, w4.cells);
    ack(a, w4.seq);
    must(equal(da.state, model(a.client, Board)), `the mirror is not the model once a write follows: ${show(plain(da.state.outline))}`);
    must(equal(da2.state, da.state), `a second mirror of the document is not the first once a write follows: ${show(plain(da2.state.outline))}`);
    must(names() === (confirmed ? "q() x() y()" : "q() y()"), `x stays where it was after a write through the second mirror: ${names()}`);
    clock += 1;
    b.holding = true;
    void db.update((d) => {
      const q = d.outline.find((n) => n.name === "q"), x = d.outline.findIndex((n) => n.name === "x");
      must(q && x >= 0 && d.outline.length === 2, "b sees q and x");
      q.children.push(d.outline.splice(x, 1)[0]);
    });
    run(b);
    b.holding = false;
    const v = b.held.splice(0)[0];
    take(b, v.cells);
    ack(b, v.seq);
    hear(a, v.cells);
    run(a);
    must(equal(da.state, model(a.client, Board)), `the mirror is not the model once x is moved again: ${show(plain(da.state.outline))}`);
    must(equal(da2.state, da.state), `a second mirror of the document is not the first once x is moved again: ${show(plain(da2.state.outline))}`);
    must(names() === "q(x) y()", `x shows once moved into q: ${names()}`);
    da.close();
    da2.close();
    db.close();
  }

  {
    const [a, b, c] = [0, 1, 2].map(() => peer(bytes, () => clock * 1000));
    const [da, db, dc] = [a, b, c].map((x) => m.open(x.client, doc));
    for (const x of [a, b, c]) run(x);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    const own = (x: Peer, d: m.Mirror<typeof Board>, f: (d: m.Draft<typeof Board>) => void) => {
      x.holding = true;
      void d.update(f);
      run(x);
      x.holding = false;
      const w = x.held.splice(0);
      for (const h of w) take(x, h.cells);
      ack(x, w[w.length - 1].seq);
    };
    own(a, da, (d) => void d.outline.push(node("p"), node("x")));
    for (const cells of a.out) hear(b, cells), hear(c, cells);
    own(c, dc, (d) => void d.outline[0].children.push(d.outline.splice(1, 1)[0]));
    own(b, db, (d) => void d.outline.splice(0, 1));
    a.holding = true;
    void da.update((d) => void (d.outline[0].name = "q"));
    run(a);
    void da.update((d) => void (d.outline[0].name = "r"));
    run(a);
    a.holding = false;
    const [w1, w2] = a.held.splice(0);
    must(w1 && w2, "two writes");
    for (const cells of b.out) hear(a, cells);
    ack(a, w1.seq, [w1.seq]);
    for (const cells of c.out) hear(a, cells);
    run(a);
    take(a, w2.cells);
    ack(a, w2.seq);
    must(equal(da.state, model(a.client, Board)), `the mirror is not the model once p's renaming is refused and its deleting is not: ${show(plain(da.state.outline))}`);
    must(da.state.outline.map((n) => n.name).join(" ") === "x", `x is back from p, which was deleted: ${show(plain(da.state.outline))}`);
    for (const d of [da, db, dc]) d.close();
  }

  for (const [confirmed, early, hold, quiet] of [
    [false, false, false, false],
    [true, false, false, false],
    [false, true, false, false],
    [true, true, false, false],
    [false, false, true, false],
    [true, false, true, false],
    [false, false, false, true],
    [true, false, false, true],
  ]) {
    const [a, b, c] = [0, 1, 2].map(() => peer(bytes, () => clock * 1000));
    for (const x of [a, b, c]) [x.answerWatches, x.partial] = [confirmed, true];
    const [da, db, dc] = [a, b, c].map((x) => m.open(x.client, doc));
    for (const x of [a, b, c]) run(x);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    const own = (x: Peer, d: m.Mirror<typeof Board>, f: (d: m.Draft<typeof Board>) => void) => {
      x.holding = true;
      void d.update(f);
      run(x);
      x.holding = false;
      const w = x.held.splice(0);
      for (const h of w) take(x, h.cells);
      ack(x, w[w.length - 1].seq);
    };
    own(a, da, (d) => void d.outline.push(node("p"), node("x")));
    const p = da.state.outline[0].id;
    const editor = hold ? a.client.text(p, columns.text(17)) : undefined;
    for (const cells of a.out) hear(b, cells), hear(c, cells);
    const sb = b.out.length;
    let sc = c.out.length;
    clock += 1;
    own(c, dc, (d) => void d.outline[0].children.push(d.outline.splice(1, 1)[0]));
    if (early) {
      for (let k = sc; k < c.out.length; k++) hear(a, c.out[k]);
      sc = c.out.length;
      run(a);
      must(da.state.outline.length === 1 && da.state.outline[0].children.length === 1, `a sees x in p: ${show(plain(da.state.outline))}`);
    }
    a.holding = !quiet;
    if (early) {
      void da.update((d) => void d.outline.push(node("p2")));
      run(a);
      void da.update((d) => void d.outline[1].children.push(d.outline.splice(0, 1)[0]));
      run(a);
    }
    if (!quiet) {
      void da.update((d) => void d.outline.splice(0, 1));
      run(a);
    }
    a.holding = false;
    const held = a.held.splice(0);
    must(held.length === (early ? 3 : quiet ? 0 : 1), "the writes held");
    clock += 1;
    own(b, db, (d) => void d.outline.splice(0, 1));
    for (let k = sb; k < b.out.length; k++) hear(a, b.out[k]);
    if (!quiet) ack(a, held[held.length - 1].seq, held.map((h) => h.seq));
    for (let k = sc; k < c.out.length; k++) hear(a, c.out[k]);
    run(a);
    must(equal(da.state, model(a.client, Board)), `the mirror is not the model once a's delete of p is refused and b's is not: ${show(plain(da.state.outline))}`);
    must(da.state.outline.map((n) => n.name).join(" ") === "x", `x is back from p, which b deleted: ${show(plain(da.state.outline))}`);
    a.holding = true;
    void a.client.write(1, (change) => change.delete(p)).catch(() => {});
    run(a);
    a.holding = false;
    const again = a.held.splice(0);
    must(again.length === 1, "a deletes p by its id once p is dead");
    ack(a, again[0].seq, [again[0].seq]);
    run(a);
    must(equal(da.state, model(a.client, Board)), `the mirror is not the model once a's delete of p, already dead, is refused: ${show(plain(da.state.outline))}`);
    must(da.state.outline.map((n) => n.name).join(" ") === "x", `x stays back once a's delete of p, already dead, is refused: ${show(plain(da.state.outline))}`);
    if (editor) {
      must(a.client.held(p)?.dead === true, "p, held, stays dead once a's delete of it is refused");
      editor.close();
    }
    for (const d of [da, db, dc]) d.close();
  }

  {
    const a = peer(bytes, () => clock * 1000), b = peer(bytes, () => clock * 1000);
    const da = m.open(a.client, doc), db = m.open(b.client, doc);
    run(a);
    run(b);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    const own = (x: Peer, d: m.Mirror<typeof Board>, f: (d: m.Draft<typeof Board>) => void) => {
      x.holding = true;
      void d.update(f);
      run(x);
      x.holding = false;
      const w = x.held.splice(0);
      for (const h of w) take(x, h.cells);
      ack(x, w[w.length - 1].seq);
    };
    const names = (d: m.Mirror<typeof Board>) => d.state.outline.map((n) => n.name + "(" + n.children.map((k) => k.name).join(" ") + ")").join(" ");
    own(a, da, (d) => void d.outline.push(node("q"), node("p"), node("x")));
    for (const cells of a.out) hear(b, cells);
    const sa = a.out.length, sb = b.out.length;
    clock += 1;
    own(b, db, (d) => void d.outline[1].children.push(d.outline.splice(2, 1)[0]));
    own(a, da, (d) => void d.outline.splice(1, 1));
    for (let k = sb; k < b.out.length; k++) hear(a, b.out[k]);
    for (let k = sa; k < a.out.length; k++) hear(b, a.out[k]);
    must(names(da) === "q() x()" && names(db) === "q() x()", `both show x back at the top: ${names(da)}, ${names(db)}`);
    const c = peer(bytes, () => clock * 1000);
    c.answerWatches = true;
    store(c, liveRows(a));
    const dc = m.open(c.client, doc);
    run(c);
    must(equal(dc.state, model(c.client, Board)), `the mirror is not the model on a device that came late: ${show(plain(dc.state.outline))}`);
    must(names(dc) === "q() x()", `a device that came after p was deleted shows x: ${names(dc)}`);
    own(c, dc, (d) => void d.outline.push(node("y")));
    must(names(dc) === "q() x() y()", `x stays after the late device writes: ${names(dc)}`);
    for (const d of [da, db, dc]) d.close();
  }

  for (let attempt = 1; attempt <= 8; attempt++) {
    rng = random(attempt);
    const a = peer(bytes, () => clock * 1000), b = peer(bytes, () => clock * 1000);
    const da = m.open(a.client, doc), db = m.open(b.client, doc);
    run(a);
    run(b);
    const node = (name: string) => ({ name, children: [], marks: [], look: {} });
    type N = { name: string; children: N[] };
    type Seen = { readonly name?: string; readonly children: readonly Seen[] };
    const walk = (level: readonly Seen[]): string => level.map((n) => n.name + "(" + walk(n.children) + ")").join(" ");
    const names = () => walk(da.state.outline);
    const find = (level: N[], name: string): [N, number, N[]] | undefined => {
      for (let k = 0; k < level.length; k++) {
        if (level[k].name === name) return [level[k], k, level];
        const f = find(level[k].children, name);
        if (f) return f;
      }
      return undefined;
    };
    const move = (d: m.Draft<typeof Board>, what: string, into: string) => {
      const [, k, level] = find(d.outline as N[], what)!;
      find(d.outline as N[], into)![0].children.push(level.splice(k, 1)[0]);
    };
    a.holding = true;
    void da.update((d) => void d.outline.push(node("q"), node("x"), node("y")));
    run(a);
    const w0 = a.held.splice(0)[0];
    take(a, w0.cells);
    ack(a, w0.seq);
    hear(b, w0.cells);
    const sb = b.out.length;
    clock += 1;
    b.holding = true;
    void db.update((d) => move(d, "x", "y"));
    run(b);
    b.holding = false;
    const v = b.held.splice(0)[0];
    take(b, v.cells);
    ack(b, v.seq);
    clock += 1;
    void da.update((d) => void d.outline.push(node("t")));
    run(a);
    void da.update((d) => move(d, "y", "t"));
    run(a);
    void da.update((d) => move(d, "y", "x"));
    run(a);
    void da.update((d) => {
      const [, k, level] = find(d.outline as N[], "t")!;
      level.splice(k, 1);
    });
    run(a);
    a.holding = false;
    const [w1, w2, w3, w4] = a.held.splice(0);
    must(w1 && w2 && w3 && w4 && names() === "q() x(y())", `four writes: ${names()}`);
    for (let k = sb; k < b.out.length; k++) hear(a, b.out[k]);
    must(names() === "q() y(x())", `the loop is undone back to t, which a deleted: ${names()}`);
    take(a, w2.cells);
    take(a, w3.cells);
    ack(a, w4.seq, [w1.seq, w4.seq]);
    must(equal(da.state, model(a.client, Board)), `the mirror is not the model once t's making and deleting are refused: ${show(plain(da.state.outline))}`);
    must(names() === "q()", `y waits for t, which was never made, and x with it: ${names()}`);
    for (const d of [da, db]) d.close();
  }

  const t = text.create();
  must(text.after(t, "", new Uint8Array(0), () => "\x01\x02\x03\x04\x05\x06\x07\x08") === "", "nothing is named");
  must(text.close(t, "\x01".repeat(16)) === null, "and nothing is written");
}

function refusedWorld(seed: number): void {
  rng = random(seed);
  clock = 1800000000;
  hostileClock = 0;
  const peers = [0, 1].map(() => peer(bytes, () => clock * 1000));
  const docs = peers.map((p) => m.open(p.client, { scope: 1, name: "board", schema: Board }));
  const twins = peers.map((p) => m.open(p.client, { scope: 1, name: "board", schema: Board }));
  for (const p of peers) {
    p.answerWatches = R(2) === 1;
    p.partial = true;
    resync(p, false);
  }
  const check = (i: number, what: string) => {
    const want = model(peers[i].client, Board);
    if (!equal(docs[i].state, want)) throw new Failed(`seed ${seed} (refused), client ${i + 1}, ${what}: ${differ(docs[i].state, want, "")}`);
    if (!equal(twins[i].state, docs[i].state)) throw new Failed(`seed ${seed} (refused), client ${i + 1}, ${what}: the second mirror differs: ${differ(twins[i].state, docs[i].state, "")}`);
  };
  const delivered = [0, 0];
  for (let step = 1; step <= 30; step++) {
    clock += 1;
    const i = R(2) - 1;
    const p = peers[i], d = R(2) === 1 ? docs[i] : twins[i];
    if (R(3) === 1) {
      p.holding = true;
      const writes: ((x: m.Draft<typeof Board>) => void)[] = [];
      if (R(3) === 1 && d.state.outline.length > 0) {
        const name = `p${step}`;
        const at = (x: m.Draft<typeof Board>) => x.outline.findIndex((n) => n.name === name);
        writes.push(
          (x) => void x.outline.push({ name, children: [], marks: [], look: {} }),
          (x) => {
            const k = at(x);
            if (k >= 0 && x.outline.length > 1) x.outline[k].children.push(x.outline.splice(k === 0 ? 1 : 0, 1)[0]);
          },
          (x) => {
            const k = at(x);
            if (k >= 0) x.outline.splice(k, 1);
          },
        );
      } else for (let k = RR(1, 3); k > 0; k--) writes.push((x) => mutate(x, rng));
      for (const write of writes) {
        void d.update(write);
        run(p);
        if (R(2) === 1) {
          const out = peers[1 - i].out;
          const upto = RR(delivered[i], out.length);
          p.holding = false;
          for (let j = delivered[i]; j < upto; j++) hear(p, out[j]);
          p.holding = true;
          delivered[i] = upto;
          check(i, `step ${step}, heard while some were on their way`);
        }
      }
      p.holding = false;
      const held = p.held.splice(0);
      const refused: number[] = [];
      for (const h of held) {
        if (R(2) === 1) refused.push(h.seq);
        else take(p, h.cells);
      }
      if (held.length > 0) ack(p, held[held.length - 1].seq, refused);
      check(i, `step ${step}, some refused`);
    } else {
      p.holding = true;
      void d.update((x) => mutate(x, rng));
      run(p);
      p.holding = false;
      const held = p.held.splice(0);
      for (const h of held) take(p, h.cells);
      if (held.length > 0) ack(p, held[held.length - 1].seq);
      check(i, `step ${step}, written`);
    }
    for (let j = 0; j < 2; j++) {
      const out = peers[1 - j].out;
      const upto = RR(delivered[j], out.length);
      for (let k = delivered[j]; k < upto; k++) hear(peers[j], out[k]);
      delivered[j] = upto;
      check(j, `step ${step}, after hearing`);
    }
  }
  for (let j = 0; j < 2; j++) {
    const out = peers[1 - j].out;
    for (let k = delivered[j]; k < out.length; k++) hear(peers[j], out[k]);
    check(j, "at the end");
    if (!peers[j].answerWatches) {
      peers[j].answerWatches = true;
      resync(peers[j], false);
      check(j, "at the end, once the relay has confirmed it");
    }
  }
  if (!equal(docs[0].state, docs[1].state)) throw new Failed(`seed ${seed} (refused): the two differ: ${differ(docs[0].state, docs[1].state, "")}`);
  for (const d of [...docs, ...twins]) d.close();
}

function quick(): void {
  const began = performance.now();
  cases();
  for (let seed = FIRST; seed < FIRST + SEEDS; seed++) {
    rng = random(seed);
    clock = 1800000000;
    hostileClock = 0;
    let n = 2 + (seed % 2);
    const linked = new Map<number, number>();
    const join = RR(1, 40);
    const peers: Peer[] = [], docs: m.Mirror<typeof Board>[] = [], others: m.Mirror<typeof Board>[] = [];
    for (let i = 0; i < n; i++) {
      peers[i] = peer(bytes, () => clock * 1000);
      docs[i] = m.open(peers[i].client, { scope: 1, name: "board", schema: Board });
      others[i] = m.open(peers[i].client, { scope: 1, name: "another", schema: Board });
    }
    const log: Uint8Array[] = [];
    const shownNodes = new Set<string>(), deleted = new Set<string>();
    const nodeIds = (level: readonly Any[] | undefined, into: Set<string>): Set<string> => {
      for (const x of level ?? []) {
        if (typeof x === "object" && x !== null) {
          if (typeof x.id === "string") into.add(x.id);
          nodeIds(x.children, into);
        }
      }
      return into;
    };
    const kept = (what: string) => {
      for (let j = 0; j < n; j++) nodeIds(docs[j].state.outline as readonly Any[], shownNodes);
      for (let j = 0; j < n; j++) {
        for (const [id, row] of rows(peers[j].client)) {
          const h = hex(id);
          if (row.dead && shownNodes.has(h) && !deleted.has(h)) throw new Failed(`seed ${seed}, client ${j + 1}, ${what}: a node nobody deleted is deleted`);
        }
      }
    };
    const check = (i: number, what: string) => {
      kept(what);
      const want = model(peers[i].client, Board);
      if (!equal(docs[i].state, want)) {
        const ids = (list: readonly Any[]) => list.map((t) => t.id.slice(-4) + ":" + t.title).join(" ");
        throw new Failed(`seed ${seed}, client ${i + 1}, ${what}: ${differ(docs[i].state, want, "")}\n  mirror ${ids(docs[i].state.tasks)}\n  model  ${ids(want.tasks)}`);
      }
    };
    const checkAsk = (i: number, what: string, asker?: Peer) => {
      const want = model(peers[i].client, Board, true);
      const by = asker ?? peers[i];
      const root = derive("");
      const word = () => words[R(words.length) - 1];
      let path: string[] = ["tasks"], cond: Where | undefined, kind: "list" | "record" | "tree" = "list";
      let byTitle = R(2) === 1;
      const some = (t: Any): string | undefined => {
        const ks = Object.keys(t ?? {});
        return ks.length > 0 ? ks[R(ks.length) - 1] : undefined;
      };
      const r = R(6);
      if (r === 1) {
        const c = R(3);
        if (c === 1) cond = q.is("done", R(2) === 1);
        else if (c === 2) cond = q.is("title", word());
      } else if (r === 2) {
        const lo = RR(0, 60), hi = RR(40, 100);
        [path, kind, byTitle] = [["scores"], "record", false];
        cond = q.between("value", lo, hi);
      } else if (r === 3) {
        const w = word();
        [path, kind] = [["people"], "record"];
        cond = q.is("role", w);
      } else if (r === 4) {
        const w = word();
        [path, kind] = [["outline"], "tree"];
        if (R(2) === 1) cond = q.is("name", w);
      } else if (r === 5) {
        path = ["people", some(want.people) ?? word(), "pets"];
      } else {
        const t = want.tasks[R(Math.max(1, want.tasks.length)) - 1];
        path = ["tasks", t ? t.id : "01".repeat(16), "steps"];
        if (R(2) === 1) cond = q.is("name", word());
      }
      let box: Any = want;
      let s: m.MapSchema = Board;
      for (let k = 0; box !== undefined && k < path.length; k += 2) {
        const b = s.boxes[s.at.get(path[k])!]!;
        box = box[path[k]];
        if (k === path.length - 1) break;
        const key = path[k + 1];
        if (b.kind === "record") box = box?.[key];
        else box = ((box ?? []) as Any[]).find((x) => x.id === key);
        s = (b as m.ListSchema<m.MapSchema>).of;
      }
      const strip = (v: unknown): unknown => {
        if (typeof v !== "object" || v === null) return v;
        const out: Record<string, unknown> = {};
        for (const [f, x] of Object.entries(v)) {
          if (f === "children") out.children = (x as unknown[]).map(strip);
          else if (f !== "steps" && f !== "pets") out[f] = x;
        }
        return out;
      };
      const members: { id: string; key?: string; v: unknown }[] = [];
      if (kind === "record") {
        for (const [key, v] of Object.entries(box ?? {})) members.push({ id: hex(derive(root, name(path[path.length - 1]), name(key))), key, v });
      } else {
        const walk = (level: Any[] | undefined) => {
          for (const n of level ?? []) {
            members.push({ id: n.id, v: n });
            walk(n.children);
          }
        };
        walk(box);
      }
      const last = path[path.length - 1];
      const orderBy = last === "tasks" ? "title" : last === "people" ? "role" : "name";
      let got: Any;
      const asking = { where: cond, order: byTitle ? [orderBy] : undefined, limit: 1000 };
      const asked = m.ask(by.client, { scope: 1, name: document, schema: Board }, path as unknown as m.Path<typeof Board>, asking, (a) => (got = a));
      run(by);
      const first = Math.min(...by.asked.keys());
      const byId = new Map(members.map((x) => [x.id, x]));
      const expected = evaluate(by, by.asked.get(first)!)[0].flatMap((rid) => byId.get(hex(rid)) ?? []);
      const fail = (why: string) => {
        throw new Failed(
          `seed ${seed}, client ${i + 1}, ${what}, asking about ${path.join("/")} (${byTitle ? orderBy : "newest"}): ${why}` +
            `\n  want ${expected.map((x) => show(strip(x.v))).join(" ")}\n  got  ${got.rows.map(show).join(" ")}`,
        );
      };
      if (got.status !== "ready") fail(`it is ${got.status}`);
      if (got.rows.length !== expected.length) fail(`${got.rows.length} rows, not ${expected.length}`);
      expected.forEach((x, j) => {
        if (!equal(got.rows[j], strip(x.v))) fail(`row ${j + 1} differs: ${differ(got.rows[j], strip(x.v), "") ?? "?"}`);
        if (kind === "record" && got.keys[j] !== x.key) fail(`key ${j + 1} is ${got.keys[j]}, not ${x.key}`);
      });
      asks++;
      given += got.rows.length;
      asked.stop();
      run(by);
    };
    for (let step = 1; step <= 30; step++) {
      clock += (rng.int(0, 2 ** 30) / 2 ** 30) * 3;
      if (step === join) {
        const relay = makePeer(bytes, () => clock * 1000, false);
        for (const cells of log) store(relay, cells);
        const p = peer(bytes, () => clock * 1000);
        p.answerWatches = true;
        store(p, liveRows(relay));
        peers[n] = p;
        docs[n] = m.open(p.client, { scope: 1, name: "board", schema: Board });
        others[n] = m.open(p.client, { scope: 1, name: "another", schema: Board });
        linked.set(n, log.length);
        n++;
        run(p);
        check(n - 1, `step ${step}, joining late`);
      }
      for (let i = 0; i < n; i++) {
        if (R(3) === 1) continue;
        const before = peers[i].out.length;
        if (R(3) === 1) {
          void others[i].update((d) => mutate(d, rng));
          run(peers[i]);
        }
        let draft: unknown;
        const had = nodeIds(docs[i].state.outline as readonly Any[], new Set());
        model(peers[i].client, Board);
        const under = resolvedOf.get(peers[i].client) ?? new Map<string, string>();
        const ws0 = wheres(peers[i].client);
        const blind = new Map<string, string>(), unseen = new Set<string>();
        for (const [id, w] of ws0) {
          if (w.kind !== 3 || w.field !== name("outline") || w.owner !== derive("")) continue;
          if (!grounded(peers[i].client, ws0, id)) blind.set(id, w.stamp);
          if (!had.has(hex(id)) && (!ws0.has(w.parent) || !ws0.has(w.from))) unseen.add(id);
        }
        const without = (level: readonly Any[]): Any[] => level.filter((x) => !unseen.has(x.id)).map((x) => ({ ...x, children: without(x.children) }));
        const made = (ws1: Map<string, Said>, id: string) => !ws0.has(id) && ws1.has(id);
        void docs[i].update((d) => {
          mutate(d, rng);
          draft = plain(d);
        });
        const has = nodeIds((draft as Any).outline, new Set());
        for (const id of under.keys()) {
          for (let at: string | undefined = id, k = 0; at !== undefined && at !== hex(ZERO) && k <= 10000; at = under.get(at), k++) {
            if (had.has(at) && !has.has(at) && (at === id || !has.has(id))) {
              deleted.add(id);
              break;
            }
          }
        }
        drain(peers[i]);
        const wsAfter = wheres(peers[i].client);
        for (const id of [...unseen]) {
          const w = ws0.get(id)!;
          unseen.delete(id);
          if (made(wsAfter, w.parent) || made(wsAfter, w.from)) unseen.add(hex(id));
        }
        const read = { ...(docs[i].state as Any), outline: without(docs[i].state.outline as readonly Any[]) };
        if (!equal(read, draft, false)) {
          throw new Failed(`seed ${seed} step ${step}, client ${i + 1}: what was set is not what is read: ${differ(draft, docs[i].state, "")}\n  set  ${show(draft)}\n  read ${show(docs[i].state)}`);
        }
        run(peers[i]);
        const ws1 = wheres(peers[i].client);
        for (const [id, stamp] of blind) {
          if (ws1.get(id)?.stamp !== stamp) throw new Failed(`seed ${seed} step ${step}, client ${i + 1}: a write moved or deleted a node whose parent it did not hold`);
        }
        check(i, `step ${step}, after writing`);
        if (R(3) === 1) checkAsk(i, `step ${step}, after writing`);
        for (let k = before; k < peers[i].out.length; k++) log.push(peers[i].out[k]);
      }
      if (seed % 3 === 0 && R(3) === 1) log.push(hostile(peers[0].client, rng, clock, ++hostileClock));
      for (let i = 0; i < n; i++) {
        const upto = linked.get(i);
        if (upto !== undefined) {
          for (let k = upto; k < log.length; k++) hear(peers[i], log[k]);
          linked.set(i, log.length);
          if (R(6) === 1) resync(peers[i], true);
          check(i, `step ${step}, after hearing through the relay`);
          continue;
        }
        for (let times = RR(0, 4); times > 0; times--) {
          if (log.length === 0) continue;
          hear(peers[i], log[R(log.length) - 1]);
          check(i, `step ${step}, after hearing`);
        }
      }
    }
    for (let i = 0; i < n; i++) {
      const order = log.map((_, k) => k);
      rng.shuffle(order);
      for (const k of order) hear(peers[i], log[k]);
      check(i, "at the end");
      checkAsk(i, "at the end");
      if (!linked.has(i)) {
        peers[i].answerWatches = true;
        resync(peers[i], false);
        check(i, "at the end, once the relay has confirmed it");
      }
    }
    if (seed % 3 !== 0) {
      const before = peers.map((p) => p.out.length);
      for (let i = 0; i < n; i++) {
        void docs[i].update(() => {});
        run(peers[i]);
      }
      for (let i = 0; i < n; i++) for (let k = before[i]; k < peers[i].out.length; k++) for (let j = 0; j < n; j++) hear(peers[j], peers[i].out[k]);
      for (let i = 0; i < n; i++) {
        check(i, "after letting go");
        const shown = new Map<string, Any>();
        const walk = (v: unknown) => {
          if (typeof v !== "object" || v === null) return;
          if (typeof (v as Any).id === "string") shown.set((v as Any).id, v);
          for (const x of Object.values(v)) walk(x);
        };
        walk(docs[i].state);
        const tag = peers[i].client.tag(1, "mirror/" + document);
        for (const [id, w] of wheres(peers[i].client)) {
          const row = rows(peers[i].client).get(id)!;
          let here = false;
          for (const cell of cells(row, 1)) here ||= codec.binary(cell.body, 0, 16) === tag;
          let empty = true;
          for (const slot of slotsHeld(row)) {
            if (slot >= 16 && slot < 255) {
              const cell = latest(row, slot);
              empty &&= cell === undefined || cell.body.length === 0;
            }
          }
          const owner = shown.get(hex(w.owner));
          let key: string | undefined;
          try {
            key = strict.decode(codec.bytesOf(w.key));
          } catch {}
          const holder = owner?.[w.field];
          const held = w.kind === 2 && typeof holder === "object" && holder !== null && key !== undefined && holder[key] !== undefined;
          const fine = !here || shown.has(hex(id)) || held || (w.kind === 2 && (!w.present || empty)) || w.kind === 0;
          if (!fine) throw new Failed(`seed ${seed}, client ${i + 1}: a row is kept that nothing shows (kind ${w.kind})`);
        }
      }
    }
    {
      const reader = peer(bytes, () => clock * 1000);
      for (const cells of log) hear(reader, cells);
      for (const p of peers) for (const cells of p.out) hear(reader, cells);
      for (let k = 0; k < 6; k++) checkAsk(0, "by one that opened nothing", reader);
    }
    for (let i = 1; i < n; i++) {
      if (!equal(docs[i].state, docs[0].state)) throw new Failed(`seed ${seed}: clients 1 and ${i + 1} differ: ${differ(docs[0].state, docs[i].state, "")}`);
    }
    const seen = new Set<string>();
    const walk = (level: readonly Any[]) => {
      for (const node of level) {
        if (seen.has(node.id)) throw new Failed(`seed ${seed}: a node twice`);
        seen.add(node.id);
        walk(node.children);
      }
    };
    walk(docs[0].state.outline);
  }
  for (let seed = FIRST; seed < FIRST + SEEDS; seed++) refusedWorld(seed);
  const how = MODE === "plain" ? ", every shortcut off" : ", with the shortcuts";
  const took = ((performance.now() - began) / 1000).toFixed(2);
  console.log(`${SEEDS} seeds from ${FIRST}${how}, ${asks} questions asked, ${given} rows given: ${took} s`);
  console.log("ok");
}

if (MODE === "both") await both();
else quick();
