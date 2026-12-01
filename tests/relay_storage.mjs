// relay/src/storage.js held to a model, seeded: node tests/relay_storage.mjs [seeds] [first]
//
// Its log is a sparse array of bytes, grown in rows rewritten as they fill and cut in stretches; its cache may
// forget anything but never answer wrongly; it says when it is full and lets go of nothing it was told to keep;
// and what it starts on R2, it finishes, through failures. A real SQLite stands in for the object's, made to
// answer as the object's does.

import { DatabaseSync } from "node:sqlite";
import assert from "node:assert";
import { Storage, Full } from "../relay/src/storage.js";

// `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const seeds = Number(process.argv[2] ?? 10);
const first = Number(process.argv[3] ?? 0);

function random(seed) {
  let s = seed >>> 0 || 1;
  return (n) => {
    s ^= s << 13, s >>>= 0, s ^= s >>> 17, s ^= s << 5, s >>>= 0;
    return n === undefined ? s / 2 ** 32 : s % n;
  };
}

// The object's SQL, as far as storage.js uses it: blobs come back as ArrayBuffers, cursors count rows.
class Sql {
  constructor() {
    this.db = new DatabaseSync(":memory:");
    this.written = 0;
    this.full = null; // which writes find no room, if any
  }
  get databaseSize() {
    return this.db.prepare("PRAGMA page_count").get().page_count * this.db.prepare("PRAGMA page_size").get().page_size;
  }
  exec(query, ...args) {
    if (this.full?.(query, args)) throw new Error("SQLITE_FULL: database or disk is full");
    const st = this.db.prepare(query);
    let rows = [], changes = 0;
    if (/^\s*(SELECT|PRAGMA)/i.test(query)) {
      rows = st.all(...args).map((r) => Object.fromEntries(Object.entries(r).map(([k, v]) => [k, v instanceof Uint8Array ? v.slice().buffer : v])));
    } else {
      changes = st.run(...args.map((a) => (a instanceof Uint8Array ? a.slice() : a))).changes;
    }
    this.written += changes;
    return { toArray: () => rows, one: () => rows[0], rowsRead: rows.length, rowsWritten: changes };
  }
}

class Bucket {
  constructor(rand, fail) {
    this.objects = new Map();
    this.rand = rand;
    this.fail = fail;
  }
  async #later() {
    await new Promise((go) => setTimeout(go, this.rand(3)));
    if (this.fail && this.rand(this.fail) === 0) throw new Error("R2 is having a bad day");
  }
  async get(key, { range }) {
    await this.#later();
    const b = this.objects.get(key);
    if (!b) return null;
    const part = b.slice(range.offset, range.offset + range.length);
    return { arrayBuffer: async () => part.buffer.slice(part.byteOffset, part.byteOffset + part.length) };
  }
  async put(key, body) {
    await this.#later();
    this.objects.set(key, new Uint8Array(body));
  }
  async delete(keys) {
    await this.#later();
    for (const k of keys) this.objects.delete(k);
  }
}

function harness(seed, env = {}) {
  const rand = random(seed * 7919 + 1);
  const sql = new Sql();
  const waits = [];
  const ctx = { storage: { sql, sync: async () => {} }, waitUntil: (p) => waits.push(p) };
  const bucket = new Bucket(rand, env.FAIL);
  const s = new Storage(ctx, { STORE: bucket, ...env });
  const space = new Uint8Array(32).fill(seed & 255);
  s.open(space);
  const memory = new Uint8Array(1 << 22);
  const view = (ptr, len) => memory.subarray(ptr, ptr + len);
  const host = s.imports(view, space);
  return { rand, sql, s, host, memory, bucket, waits, space };
}

// The log: writes at the end, now and then past a gap (a segment rolled); cuts at the end, and of stretches below.
async function log_matches(seed) {
  const { rand, host, memory } = harness(seed);
  const model = new Map(); // offset -> byte
  let end = 0;
  for (let round = 0; round < 250; round++) {
    const r = rand(100);
    if (r < 55) {
      const len = 1 + rand(rand(25) === 0 ? 150000 : 3000);
      const off = rand(20) === 0 ? end + rand(5000) : end;
      for (let i = 0; i < len; i++) memory[i] = rand(256);
      assert.equal(host.log_write(off, 0, len), 1);
      for (let i = 0; i < len; i++) model.set(off + i, memory[i]);
      end = off + len;
    } else if (r < 80 && end > 0) {
      const off = rand(end), len = 1 + rand(Math.min(70000, end - off));
      const want = Array.from({ length: len }, (_, i) => model.get(off + i));
      const got = host.log_read(off, 1 << 21, len);
      assert.equal(got, want.every((b) => b !== undefined) ? 1 : 0, `seed ${seed} round ${round}: read ${off}+${len}`);
      if (got) assert.deepEqual(Array.from(memory.subarray(1 << 21, (1 << 21) + len)), want, `seed ${seed} round ${round}: bytes at ${off}`);
    } else if (r < 88 && end > 0) {
      const at = Math.max(0, end - rand(4000)); // the torn tail, or a step undone
      for (const k of [...model.keys()]) if (k >= at) model.delete(k);
      host.log_cut(at, 2 ** 64);
      end = Math.max(0, ...[...model.keys()].slice(-1).map((k) => k + 1));
    } else if (end > 0) {
      const lo = rand(end), hi = lo + rand(end - lo + 1); // in R2 now, or a segment dropped
      for (const k of [...model.keys()]) if (k >= lo && k < hi) model.delete(k);
      host.log_cut(lo, hi);
    }
    const last = [...model.keys()].reduce((a, b) => Math.max(a, b), -1) + 1;
    assert.ok(host.log_end() >= last, `seed ${seed} round ${round}: the log ends at ${host.log_end()}, before ${last}`);
  }
}

// The cache: never a wrong answer, never more than its budget. What is put is what is at that place, which never
// changes: a page's number is never reused, nor an offset of the log.
async function cache_is_sound(seed) {
  const { rand, host, memory, sql } = harness(seed, { CACHE_BYTES: String(300000) });
  host.log_write(0, 0, 1); // made
  const at = (kind, key, i) => ((kind * 977 + key * 131 + i * 7) ^ (key >> 3)) & 255; // what lies there
  const dropped = [new Set(), new Set(), new Set()]; // places let go of, and not put since: pages, or bytes of the log
  for (let round = 0; round < 600; round++) {
    const kind = rand(3), paged = kind !== 1;
    if (rand(3) === 0) {
      const key = rand(5000), len = paged ? (1 + rand(20)) * 4096 : 1 + rand(30000);
      for (let i = 0; i < len; i++) memory[i] = paged ? at(kind, key + Math.floor(i / 4096), i % 4096) : at(1, key + i, 0);
      host.cache_put(kind, key, 0, len);
      for (const p of dropped[kind]) if (p >= key && p < key + (paged ? len / 4096 : len)) dropped[kind].delete(p);
    } else if (rand(10) === 0) {
      const lo = rand(5000), hi = lo + rand(500);
      host.cache_drop(kind, lo, hi);
      for (let p = lo; p < hi; p++) dropped[kind].add(p);
    } else {
      const key = rand(5000), len = paged ? 4048 : 1 + rand(100);
      if (host.cache_get(kind, key, 1 << 21, len)) {
        for (let i = 0; i < (paged ? 1 : len); i++) {
          assert.ok(!dropped[kind].has(key + i), `seed ${seed} round ${round}: the cache answered for ${kind}:${key + i}, let go of`);
        }
        for (let i = 0; i < len; i++) {
          const want = paged ? at(kind, key, i) : at(1, key + i, 0);
          assert.equal(memory[(1 << 21) + i], want, `seed ${seed} round ${round}: the cache answered wrongly for ${kind}:${key}+${i}`);
        }
      }
    }
  }
  const sum = (k) => sql.exec(`SELECT coalesce(sum(length(data)), 0) AS n FROM cache${k}`).one().n;
  assert.ok(sum(0) + sum(1) + sum(2) <= 300000, `seed ${seed}: the cache holds ${sum(0)} + ${sum(1)} + ${sum(2)}, past its budget`);
  // Each place in one run at most: else the run a place is in may not be the one found for it, and is paid for twice.
  for (const kind of [0, 1, 2]) {
    const rows = sql.exec(`SELECT key, length(data) AS n FROM cache${kind} ORDER BY key`).toArray();
    for (let i = 1; i < rows.length; i++) {
      const end = rows[i - 1].key + (kind === 1 ? rows[i - 1].n : rows[i - 1].n / 4096);
      assert.ok(end <= rows[i].key, `seed ${seed}: cached runs at ${rows[i - 1].key} and ${rows[i].key} of ${kind} overlap`);
    }
  }
}

// Full: what must be kept fails when it cannot be, and what may be forgotten is quietly not kept.
async function full_fails_cleanly(seed) {
  const { host, memory, sql } = harness(seed, { STORAGE_LIMIT: String(400000) });
  let kept = 0, refused = false;
  for (let i = 0; i < 200 && !refused; i++) {
    memory.fill(i, 0, 20000);
    if (host.log_write(i * 20000, 0, 20000)) kept++;
    else refused = true;
    host.cache_put(0, i * 16, 0, 4096 * 4); // never thrown
  }
  assert.ok(refused && kept > 5, `seed ${seed}: kept ${kept}, refused ${refused}`);
  for (let i = 0; i < kept; i++) {
    assert.equal(host.log_read(i * 20000, 1 << 21, 20000), 1);
    assert.ok(memory.subarray(1 << 21, (1 << 21) + 20000).every((b) => b === (i & 255)));
  }
  assert.ok(sql.databaseSize < 400000 * 1.5);
}

// R2: everything started is finished, through failures, and what was put can be read back.
async function r2_finishes(seed) {
  const { s, host, memory, bucket } = harness(seed, { FAIL: 4, R2_BACKOFF: "1" });
  memory.fill(7, 0, 9000);
  host.log_write(0, 0, 9000);
  const results = new Map();
  const finished = new Promise((all) => {
    let left = 0;
    const done = (op, ok, absent, bytes) => {
      results.set(op.id, { ok, absent, bytes });
      if (--left === 0) all();
    };
    memory.fill(9, 100, 100 + 8192);
    host.start(1, 3, 5, 0, 0, 100, 8192); // a pack
    host.start(2, 4, 0, 0, 9000, 0, 0); // an extent
    host.start(3, 0, 6, 0, 4096, 0, 0); // a page of a pack that is not there
    left = 3;
    s.run(done);
  });
  await finished;
  assert.equal(results.size, 3, "every operation started is heard of");
  assert.ok(!results.get(3).ok || results.get(3).absent, "a page of a pack that is not there is not made up");
  // What did not land is asked for again by the node; here, by hand, until it lands.
  for (let tries = 0; !bucket.objects.has(Buffer.from(new Uint8Array(32).fill(seed & 255)).toString("hex") + "/p/5"); tries++) {
    assert.ok(tries < 50);
    await new Promise((all) => {
      host.start(10 + tries, 3, 5, 0, 0, 100, 8192);
      s.run(() => all());
    });
  }
  const read = await new Promise((all) => {
    host.start(99, 0, 5, 4096, 4096, 0, 0);
    s.run((op, ok, absent, bytes) => all({ ok, absent, bytes }));
  });
  if (read.ok) assert.ok(read.bytes.length === 4096 && read.bytes.every((b) => b === 9));
  assert.ok(s.stats.puts >= 2 && s.stats.gets >= 1);
}

// An R2 that answers only when told to, to set operations of two nodes one after another.
class Held {
  constructor() {
    this.objects = new Map();
    this.pending = [];
  }
  #later(f) {
    return new Promise((resolve, reject) => this.pending.push(async () => { try { resolve(await f()); } catch (e) { reject(e); } }));
  }
  async answer() {
    while (this.pending.length > 0) {
      await this.pending.shift()();
      await new Promise((go) => setTimeout(go, 0));
    }
  }
  put(key, body) { return this.#later(() => void this.objects.set(key, new Uint8Array(body))); }
  get(key, { range }) {
    return this.#later(() => {
      const b = this.objects.get(key);
      if (!b) return null;
      const part = b.slice(range.offset, range.offset + range.length);
      return { arrayBuffer: async () => part.buffer.slice(part.byteOffset, part.byteOffset + part.length) };
    });
  }
  delete(keys) { return this.#later(() => { for (const k of keys) this.objects.delete(k); }); }
}

// A node let go of while its operations are under way, and the next: each hears of its own, and only of its own; what
// the first had not started is never started, so that one of the same number as the next's is never taken for it.
async function nodes_hear_their_own(seed) {
  const sql = new Sql(), held = new Held(), waits = [];
  const ctx = { storage: { sql, sync: async () => {} }, waitUntil: (p) => waits.push(p) };
  const s = new Storage(ctx, { STORE: held });
  const space = new Uint8Array(32).fill(seed & 255);
  s.open(space);
  const memory = new Uint8Array(1 << 16);
  const host = s.imports((ptr, len) => memory.subarray(ptr, ptr + len), space);
  host.log_write(0, 0, 1);
  const heard = [[], []];
  for (let i = 1; i <= 9; i++) host.start(i, 3, i, 0, 0, 0, 16); // more than are started at once
  s.run((op, ok) => heard[0].push([op.id, ok]));
  // Let go of: the ninth was never started, and is not.
  s.cancel();
  host.start(1, 3, 100, 0, 0, 0, 16); // the next node's first, of the same number as the first's
  s.run((op, ok) => heard[1].push([op.id, ok, op.number]));
  while (s.busy) {
    await new Promise((go) => setTimeout(go, 1));
    await held.answer();
  }
  await Promise.all(waits);
  assert.equal(heard[0].length, 8, `the first node heard of ${heard[0].length} of its 8 started`);
  assert.deepEqual(heard[1], [[1, true, 100]], `the next node heard ${JSON.stringify(heard[1])}`);
  assert.ok(held.objects.has(Buffer.from(space).toString("hex") + "/p/100"), "and what it heard of is there");
  assert.ok(!held.objects.has(Buffer.from(space).toString("hex") + "/p/9"), "what the first had not started never was");
}

// A node let go of while one of its operations is under way, and the next asking for one before it has said who
// hears of what it asks: the first's finishing does not start the next's on the first's account.
async function the_next_waits_to_say(seed) {
  const sql = new Sql(), held = new Held(), waits = [];
  const ctx = { storage: { sql, sync: async () => {} }, waitUntil: (p) => waits.push(p) };
  const s = new Storage(ctx, { STORE: held });
  const space = new Uint8Array(32).fill(seed & 255);
  s.open(space);
  const memory = new Uint8Array(64);
  const host = s.imports((ptr, len) => memory.subarray(ptr, ptr + len), space);
  host.log_write(0, 0, 1);
  const heard = [[], []];
  host.start(1, 3, 1, 0, 0, 0, 16);
  s.run((op) => heard[0].push(op.id));
  await new Promise((go) => setTimeout(go, 1));
  s.cancel(); // let go of, its put under way
  host.start(7, 5, 0, 0, 0, 0, 16); // the next asks, as it opens, before saying who hears
  await held.answer();
  await new Promise((go) => setTimeout(go, 1));
  s.run((op) => heard[1].push(op.id));
  while (s.busy) {
    await new Promise((go) => setTimeout(go, 1));
    await held.answer();
  }
  await Promise.all(waits);
  assert.deepEqual(heard, [[1], [7]], `heard ${JSON.stringify(heard)}`);
}

// With no bucket bound, objects are kept in the object's own SQLite, as R2 would keep them; and where there is no room
// for one, the node is told it is full, at once, rather than asked to try again for ever.
async function kept_here_without_a_bucket(seed) {
  const rand = random(seed * 31 + 5);
  for (const limit of [0, 1 << 20]) {
    const sql = new Sql(), waits = [];
    const ctx = { storage: { sql, sync: async () => {} }, waitUntil: (p) => waits.push(p) };
    const s = new Storage(ctx, limit ? { STORAGE_LIMIT: String(limit) } : {});
    let full = 0;
    const space = new Uint8Array(32).fill(seed & 255);
    s.open(space);
    const memory = new Uint8Array(4 << 20);
    const host = s.imports((ptr, len) => memory.subarray(ptr, ptr + len), space);
    host.log_write(0, 0, 1);
    const ask = (id, kind, number, off, len, size) =>
      new Promise((done) => {
        host.start(id, kind, number, off, len, 0, size);
        s.run((op, ok, absent, bytes, isFull) => (isFull && full++, done({ ok, absent, bytes })));
      });
    const size = (2 << 20) + 12345;
    for (let i = 0; i < size; i++) memory[i] = (i * 7 + (i >> 11)) & 255;
    const put = await Promise.race([ask(1, 3, 9, 0, 0, size), new Promise((go) => setTimeout(() => go({ full: true }), 200))]);
    if (limit) {
      assert.ok(full === 1 && !put.ok, `no room for it: told ${full} times`);
      const left = sql.exec("SELECT count(*) AS n FROM object").one().n;
      assert.equal(left, 0, `what could not be kept whole left ${left} part(s) of it`);
      assert.ok((await ask(2, 0, 9, 0, 10, 0)).absent, "and is not there");
      continue;
    }
    assert.ok(put.ok);
    for (let k = 0; k < 20; k++) {
      const off = rand(size + 100), len = 1 + rand(1 << 21);
      const got = await ask(10 + k, 0, 9, off, len, 0);
      assert.ok(got.ok && !got.absent);
      const want = Math.max(0, Math.min(len, size - off));
      assert.equal(got.bytes.length, want, `a read of ${len} at ${off}`);
      for (let i = 0; i < want; i += 997) assert.equal(got.bytes[i], ((off + i) * 7 + ((off + i) >> 11)) & 255);
    }
    memory.set(new Uint8Array(new BigUint64Array([9n, 1n]).buffer), 0); // Remote_Object{number = 9, pack = true}
    assert.ok((await ask(40, 5, 0, 0, 0, 16)).ok);
    const gone = await ask(41, 0, 9, 0, 10, 0);
    assert.ok(gone.ok && gone.absent, "deleted");
    await Promise.all(waits);
  }
}

// Full: what failed to be kept is not read back from memory as though it had been; what lessens what is kept is done
// whatever the limit; and a store too full to keep its first write still has its tables.
async function full_leaves_nothing_behind(seed) {
  {
    const { host, memory } = harness(seed, { STORAGE_LIMIT: String(60000) });
    let off = 0, failed = -1;
    for (let i = 0; i < 100 && failed < 0; i++) {
      memory.fill(0x5a, 0, 4096);
      if (host.log_write(off, 0, 4096) === 0) failed = off;
      else off += 4096;
    }
    assert.ok(failed >= 0);
    assert.equal(host.log_end(), failed);
    assert.equal(host.log_read(failed, 1 << 16, 4096), 0, "what was not kept is not read back");
    assert.equal(host.log_read(failed - 4096, 1 << 16, 4096), 1, "what was is");
    host.log_cut(0, 4096); // past the limit: a delete is how to get back under it
    host.log_cut(failed - 100, 2 ** 64);
    assert.equal(host.log_end(), failed - 100);
    host.cache_drop(0, 0, 2 ** 40);
  }
  {
    const { host } = harness(seed, { STORAGE_LIMIT: "1" });
    assert.equal(host.log_write(0, 0, 10), 0);
    assert.equal(host.log_end(), 0, "its tables are there");
    assert.equal(host.manifest_size(), -1);
  }
}

// A node let go of: what it asked for and was not yet started is never started.
async function cancelled_is_not_started(seed) {
  const { s, host, memory, bucket } = harness(seed);
  memory.fill(3, 0, 8192);
  host.log_write(0, 0, 1);
  host.start(1, 3, 9, 0, 0, 0, 8192); // a pack
  host.start(2, 5, 0, 0, 0, 0, 0); // a delete
  s.cancel();
  let heard = 0;
  s.run(() => heard++);
  await new Promise((go) => setTimeout(go, 20));
  assert.equal(heard, 0);
  assert.equal(bucket.objects.size, 0);
  assert.ok(!s.busy);
}

// Full, heard by the node whose operation it was, and only by it; and whatever waits behind it is started all the same.
async function full_is_heard_by_its_own(seed) {
  const sql = new Sql(), waits = [], gates = [];
  const ctx = { storage: { sql, sync: () => new Promise((go) => gates.push(go)) }, waitUntil: (p) => waits.push(p) };
  const s = new Storage(ctx, { STORAGE_LIMIT: String(1 << 20) });
  const space = new Uint8Array(32).fill(seed & 255);
  s.open(space);
  const memory = new Uint8Array(3 << 20);
  const host = s.imports((ptr, len) => memory.subarray(ptr, ptr + len), space);
  host.log_write(0, 0, 1);
  const heard = [[], []];
  for (let i = 1; i <= 8; i++) host.start(i, 3, i, 0, 0, 0, (2 << 20) + 100); // as many as are started at once, none of which fits
  s.run((op, ok, absent, bytes, full) => heard[0].push([op.id, ok, !!full]));
  s.cancel();
  host.start(9, 0, 1, 0, 10, 0, 0); // the next node's
  s.run((op, ok, absent, bytes, full) => heard[1].push([op.id, ok, !!full]));
  for (let i = 0; i < 100 && (gates.length > 0 || s.busy); i++) {
    while (gates.length > 0) gates.shift()();
    await new Promise((go) => setTimeout(go, 1));
  }
  await Promise.all(waits);
  assert.equal(heard[0].length, 8, `the first heard of ${heard[0].length} of its 8`);
  assert.ok(heard[0].every(([, ok, full]) => !ok && full), `the first heard ${JSON.stringify(heard[0])}`);
  assert.deepEqual(heard[1], [[9, true, false]], `the next heard ${JSON.stringify(heard[1])}`);
}

// With no bucket bound, objects are read a part at a time, only the parts a read wants; and probing measures what
// there is to measure, leaving nothing behind.
async function kept_here_read_as_wanted(seed) {
  const sql = new Sql(), waits = [];
  const ctx = { storage: { sql, sync: async () => {} }, waitUntil: (p) => waits.push(p) };
  const s = new Storage(ctx, {});
  const space = new Uint8Array(32).fill(seed & 255);
  s.open(space);
  assert.ok(typeof (await s.probe()) === "object", "probed before anything was kept");
  const memory = new Uint8Array(10 << 20);
  for (let i = 0; i < memory.length; i += 4093) memory[i] = (i >> 12) & 255;
  const host = s.imports((ptr, len) => memory.subarray(ptr, ptr + len), space);
  host.log_write(0, 0, 1);
  await s.probe();
  assert.equal(sql.exec("SELECT count(*) AS n FROM object").one().n, 0, "probing left something behind");
  const ask = (id, kind, number, off, len, size) =>
    new Promise((done) => {
      host.start(id, kind, number, off, len, 0, size);
      s.run((op, ok, absent, bytes) => done({ ok, absent, bytes }));
    });
  assert.ok((await ask(1, 3, 7, 0, 0, 10 << 20)).ok);
  for (const [off, len] of [[(5 << 20) + 4096, 4096], [(3 << 20) - 100, 200], [(10 << 20) - 10, 100], [(10 << 20) + 5, 10]]) {
    const before = s.stats.rowsRead;
    const got = await ask(2, 0, 7, off, len, 0);
    const want = Math.max(0, Math.min(len, (10 << 20) - off));
    assert.ok(got.ok && !got.absent && got.bytes.length === want, `a read of ${len} at ${off}: ${got.bytes?.length}`);
    for (let i = 0; i < want; i++) assert.equal(got.bytes[i], memory[off + i]);
    const parts = Math.max(1, Math.floor((off + Math.max(want, 1) - 1) / (1 << 20)) - Math.floor(off / (1 << 20)) + 1);
    assert.ok(s.stats.rowsRead - before <= parts + 1, `a read of ${len} at ${off} read ${s.stats.rowsRead - before} rows`);
  }
  assert.ok((await ask(3, 0, 8, 0, 10, 0)).absent, "what was never put is not there");
  await Promise.all(waits);
}

// A run of pages cached is not shortened by a shorter run put under the same key: what it held, it still holds.
async function cached_run_kept_longest(seed) {
  const { host, memory } = harness(seed, { CACHE_BYTES: String(1 << 22) });
  host.log_write(0, 0, 1);
  for (let i = 0; i < 8 * 4096; i++) memory[i] = (i >> 12) + 1;
  host.cache_put(0, 1000, 0, 8 * 4096);
  host.cache_put(0, 1000, 0, 2 * 4096);
  assert.equal(host.cache_get(0, 1005, 1 << 21, 4096), 1, "the page of the longer run is no longer cached");
  assert.equal(memory[1 << 21], 6);
}

// The trees' tops are kept apart: however much else is read and let go of, they stay, and a cache let go of as one
// turned over lets go of everything but them.
async function tops_outlast_the_rest(seed) {
  const { s, host, memory } = harness(seed, { CACHE_BYTES: String(1 << 20) });
  host.log_write(0, 0, 1);
  for (let i = 0; i < 4 * 4096; i++) memory[i] = 7;
  host.cache_put(2, 1 << 20, 0, 4 * 4096); // the tops of a pack
  for (let k = 0; k < 400; k++) {
    for (let i = 0; i < 8 * 4096; i++) memory[i] = k & 255;
    host.cache_put(0, (2 << 20) + k * 8, 0, 8 * 4096); // far more pages than there is room for
  }
  assert.equal(host.cache_get(2, (1 << 20) + 3, 1 << 21, 4096), 1, "the tops were let go of to make room for pages");
  assert.equal(host.cache_get(0, (1 << 20) + 3, 1 << 21, 4096), 0, "tops are not pages");
  s.forget(false);
  assert.equal(host.cache_get(2, (1 << 20) + 3, 1 << 21, 4096), 1, "a cache turned over still has its tops");
  assert.equal(host.cache_get(0, (2 << 20) + 399 * 8, 1 << 21, 4096), 0);
  s.forget(true);
  assert.equal(host.cache_get(2, (1 << 20) + 3, 1 << 21, 4096), 0);
  host.cache_put(2, 5 << 20, 0, 4096);
  host.cache_drop(2, 5 << 20, 6 << 20);
  assert.equal(host.cache_get(2, 5 << 20, 1 << 21, 4096), 0, "dropped with its pack");
}

// Read back a little at a time, as replay reads each place it meets, the log costs a row of SQLite read a row of it, not
// a row a read; and what is cut and written again is read as it now is.
async function log_read_a_row_once(seed) {
  const { s, host, memory } = harness(seed);
  for (let i = 0; i < 200; i++) {
    memory.fill(i, 0, 1000);
    assert.equal(host.log_write(i * 1000, 0, 1000), 1); // the first rows whole, the last at hand
  }
  const before = s.stats.rowsRead;
  for (let off = 0; off + 100 <= 64000; off += 100) {
    assert.equal(host.log_read(off, 1 << 21, 100), 1);
    assert.equal(memory[1 << 21], Math.floor(off / 1000));
  }
  assert.ok(s.stats.rowsRead - before <= 4, `${s.stats.rowsRead - before} rows read for one row of log`);
  host.log_cut(30000, 2 ** 64);
  memory.fill(200, 0, 1000);
  assert.equal(host.log_write(30000, 0, 1000), 1);
  assert.equal(host.log_read(30500, 1 << 21, 10), 1);
  assert.equal(memory[1 << 21], 200, "read as it was before it was cut");
  assert.equal(host.log_read(29000, 1 << 21, 10), 1);
  assert.equal(memory[1 << 21], 29);
}

// A run larger than there is room for, as a big checkpoint's on a host with little, is kept as far as it fits, not
// dropped whole.
async function long_run_kept_in_part(seed) {
  const { host, memory } = harness(seed, { CACHE_BYTES: String(1 << 20) }); // room for 64 pages
  host.log_write(0, 0, 1);
  for (let i = 0; i < 512 * 4096; i++) memory[i] = (i >> 12) & 255;
  host.cache_put(0, 3 << 20, 0, 512 * 4096);
  assert.equal(host.cache_get(0, (3 << 20) + 5, 3 << 20, 4096), 1, "none of a long run kept");
  assert.equal(memory[3 << 20], 5);
}

// A cache filled by a relay that shared its room otherwise is brought within this one's shares once the space opens.
async function cache_trimmed_on_opening(seed) {
  const sql = new Sql(), waits = [];
  const ctx = { storage: { sql, sync: async () => {} }, waitUntil: (p) => waits.push(p) };
  const env = { STORE: new Bucket(random(seed), 0), CACHE_BYTES: String(1 << 20) };
  const space = new Uint8Array(32).fill(seed & 255);
  const first = new Storage(ctx, env);
  first.open(space);
  first.make(space);
  for (let k = 0; k < 48; k++) sql.exec("INSERT INTO cache0 VALUES (?, ?)", k * 16, new Uint8Array(16 * 1024)); // 3/4 MiB of pages
  const s = new Storage(ctx, env);
  s.open(space);
  const n = sql.exec("SELECT coalesce(sum(length(data)), 0) AS n FROM cache0").one().n;
  assert.ok(n <= 1 << 19, `${n} bytes of pages kept, past their share`);
}

// Bug hunt. A node let go of while all it started is backing off from failing: what the next starts is started at once,
// not once those backoffs are over, which nobody waits for; and nothing of them is left waiting.
async function the_next_waits_for_no_backoff(seed) {
  const sql = new Sql(), waits = [];
  let failing = true;
  const bucket = {
    get: async () => { if (failing) throw new Error("R2 is having a bad day"); return null; },
    put: async () => {},
    delete: async () => {},
  };
  const ctx = { storage: { sql, sync: async () => {} }, waitUntil: (p) => waits.push(p) };
  const s = new Storage(ctx, { STORE: bucket, R2_BACKOFF: "1000" }); // seconds, then minutes
  const space = new Uint8Array(32).fill(seed & 255);
  s.open(space);
  const memory = new Uint8Array(4096);
  const host = s.imports((ptr, len) => memory.subarray(ptr, ptr + len), space);
  host.log_write(0, 0, 1);
  for (let i = 1; i <= 8; i++) host.start(i, 0, i, 0, 4096, 0, 0); // as many as are started at once
  s.run(() => {});
  for (const until = performance.now() + 5000; s.stats.failures < 8 && performance.now() < until; ) await new Promise((go) => setTimeout(go, 1));
  assert.equal(s.stats.failures, 8, "all of them failed");
  s.cancel();
  failing = false;
  let worstLate = 0, expected = performance.now() + 10;
  const tick = setInterval(() => { const now = performance.now(); worstLate = Math.max(worstLate, now - expected); expected = now + 10; }, 10);
  tick.unref?.();
  const t0 = performance.now();
  const heard = await Promise.race([
    new Promise((done) => {
      host.start(9, 0, 9, 0, 4096, 0, 0);
      s.run((op) => done(op.id));
    }),
    new Promise((go) => setTimeout(() => go("nothing"), 5000)),
  ]);
  const took1 = performance.now() - t0;
  const t1 = performance.now();
  const left = await Promise.race([Promise.all(waits).then(() => 0), new Promise((go) => setTimeout(() => go(waits.length), 5000))]);
  const took2 = performance.now() - t1;
  clearInterval(tick);
  worstLate = Math.max(worstLate, performance.now() - expected);
  assert.equal(heard, 9, "the next node's waited for the backoffs of the one let go of");
  assert(took1 - worstLate < 200, `the next node's took ${took1.toFixed(0)} ms (timer ${worstLate.toFixed(0)} ms late at worst)`);
  assert.equal(left, 0, "and they are left waiting");
  assert(took2 - worstLate < 200, `cancelled backoffs settled after ${took2.toFixed(0)} ms (timer ${worstLate.toFixed(0)} ms late at worst)`);
}

// Bug hunt. Runs of pages put across one another, as reads of a pack may be, in either order: each page is found in
// whichever run it was put with, and paid for once; and a run let go of in part, from within, is let go of there.
async function cached_runs_overlap_once(seed) {
  const runs = (puts) => {
    const { host, memory, sql } = harness(seed, { CACHE_BYTES: String(16 << 20) });
    host.log_write(0, 0, 1);
    for (const [first, n] of puts) {
      for (let i = 0; i < n * 4096; i++) memory[i] = (first + (i >> 12)) & 255;
      host.cache_put(0, first, 0, n * 4096);
    }
    const hit = (no) => host.cache_get(0, no, 1 << 21, 4096) === 1 && memory[1 << 21] === (no & 255);
    return { host, memory, hit, bytes: sql.exec("SELECT coalesce(sum(length(data)), 0) AS n FROM cache0").one().n };
  };
  // Runs put, each its first page and how many: then every page from lo to hi is found, and no more paid for.
  for (const [puts, lo, hi] of [
    [[[16, 16], [0, 64]], 0, 64],
    [[[0, 64], [16, 16]], 0, 64],
    [[[0, 32], [16, 32]], 0, 48],
    [[[40, 40], [16, 32]], 16, 80],
    [[[8, 8], [24, 8], [0, 40]], 0, 40],
  ]) {
    const { hit, bytes } = runs(puts);
    for (let no = lo; no < hi; no++) assert.ok(hit(no), `after ${JSON.stringify(puts)}, page ${no} is not found`);
    assert.equal(bytes, (hi - lo) * 4096, `after ${JSON.stringify(puts)}, ${bytes / 4096} pages paid for, of ${hi - lo}`);
  }
  const { host, memory, hit } = runs([[0, 64]]);
  host.cache_drop(0, 16, 32);
  assert.ok(!hit(20), "a page let go of is found");
  assert.ok(hit(15), "and what lies before it is not");
  memory.fill(0xab, 0, 16384);
  host.cache_put(1, 0, 0, 16384); // of the log, by the byte
  host.cache_drop(1, 4096, 16384);
  assert.equal(host.cache_get(1, 4096, 1 << 21, 4096), 0, "bytes of the log let go of are found");
  assert.equal(host.cache_get(1, 0, 1 << 21, 4096), 1);
}

// Bug hunt. Whose space it is is kept before anything else is: where there was no room for it, nothing else is kept
// either, and the first write that finds room keeps it first, whether by the same storage or by storage opened again.
async function space_kept_first(seed) {
  for (const reopened of [false, true]) {
    const { sql, host, space } = harness(seed);
    sql.full = (query, args) => /INSERT INTO kept/.test(query) && args[0] === "space";
    assert.equal(host.log_write(0, 0, 10), 0, "kept with no room for whose space it is");
    assert.equal(host.log_end(), 0);
    sql.full = null;
    const open = () => new Storage({ storage: { sql, sync: async () => {} }, waitUntil() {} }, { STORE: new Bucket(random(seed), 0) });
    let writer = host;
    if (reopened) {
      const s = open(), memory = new Uint8Array(16);
      s.open(space);
      writer = s.imports((ptr, len) => memory.subarray(ptr, ptr + len), space);
    }
    assert.equal(writer.log_write(0, 0, 10), 1);
    assert.deepEqual(open().kept("space"), space, `whose space it is not kept with what was${reopened ? ", opened again" : ""}`);
  }
}

// Relay #6: #log_cut shrinks tail-only slices in place without INSERT and converts SQLITE_FULL to Full;
// multi-row #log_write rolls back completely on Full (both with ctx.storage.transactionSync and without).
async function log_cut_full_and_log_write_atomic(seed) {
  // 1. Prefix cut on a 64 KiB row shrinks in place without INSERT; middle-row split and failing UPDATE convert SQLITE_FULL to Full.
  {
    const { sql, host, memory } = harness(seed);
    for (let i = 0; i < 65536; i++) memory[i] = (i * 13 + 7) & 255;
    assert.equal(host.log_write(0, 0, 65536), 1);

    sql.full = (query) => /^\s*INSERT/i.test(query);
    host.log_cut(0, 1000);
    assert.equal(host.log_end(), 65536);
    assert.equal(host.log_read(0, 1 << 20, 1000), 0);
    assert.equal(host.log_read(1000, 1 << 20, 64536), 1);
    for (let i = 0; i < 64536; i += 257) assert.equal(memory[(1 << 20) + i], ((1000 + i) * 13 + 7) & 255);

    // Middle cut requires splitting into two rows (INSERT), which hits SQLITE_FULL and must throw Full.
    assert.throws(() => host.log_cut(2000, 3000), (e) => e instanceof Full, "middle cut INSERT SQLITE_FULL did not throw Full");

    // Failing UPDATE during cut must also convert SQLITE_FULL to Full.
    sql.full = (query) => /^\s*UPDATE/i.test(query);
    assert.throws(() => host.log_cut(1000, 1500), (e) => e instanceof Full, "tail cut UPDATE SQLITE_FULL did not throw Full");
  }

  // 2. Multi-row #log_write failing on row 2 rolls back row 1 cleanly, both via transactionSync and via SQLite SAVEPOINT fallback.
  for (const withTx of [true, false]) {
    const sql = new Sql();
    const storage = { sql, sync: async () => {} };
    if (withTx) {
      let depth = 0;
      storage.transactionSync = (fn) => {
        const sp = `sp_${++depth}`;
        sql.db.exec(`SAVEPOINT ${sp}`);
        try {
          const out = fn();
          sql.db.exec(`RELEASE SAVEPOINT ${sp}`);
          return out;
        } catch (e) {
          sql.db.exec(`ROLLBACK TO SAVEPOINT ${sp}`);
          sql.db.exec(`RELEASE SAVEPOINT ${sp}`);
          throw e;
        } finally {
          depth--;
        }
      };
    }
    const ctx = { storage, waitUntil() {} };
    const s = new Storage(ctx, { STORE: new Bucket(random(seed), 0) });
    const space = new Uint8Array(32).fill((seed + 1) & 255);
    s.open(space);
    const memory = new Uint8Array(1 << 20);
    for (let i = 0; i < 100000; i++) memory[i] = (i * 3 + 1) & 255;
    const host = s.imports((ptr, len) => memory.subarray(ptr, ptr + len), space);

    // Commit an initial 1000-byte tail first.
    assert.equal(host.log_write(0, 0, 1000), 1);
    assert.equal(host.log_end(), 1000);

    // Fail the 2nd INSERT into log (off = 1000 + 65536).
    let inserts = 0;
    sql.full = (query) => /INSERT INTO log/i.test(query) && ++inserts === 2;
    assert.equal(host.log_write(1000, 0, 100000), 0, `withTx=${withTx}: expected log_write failure`);
    assert.equal(host.log_end(), 1000, `withTx=${withTx}: partial first row remained committed`);
    assert.equal(host.log_read(1000, 1 << 19, 65536), 0, `withTx=${withTx}: rolled-back row still readable`);

    // Subsequent write at 1000 succeeds and reads back intact.
    sql.full = null;
    assert.equal(host.log_write(1000, 0, 500), 1);
    assert.equal(host.log_end(), 1500);
    assert.equal(host.log_read(0, 1 << 19, 1500), 1);
    for (let i = 0; i < 1000; i += 73) assert.equal(memory[(1 << 19) + i], (i * 3 + 1) & 255);
    for (let i = 0; i < 500; i += 73) assert.equal(memory[(1 << 19) + 1000 + i], (i * 3 + 1) & 255);
  }
}

// Seeded atomicity model under SQLITE_FULL thrown at random statements (both with ctx.storage.transactionSync and
// without): a failed write changes nothing; a failed cut throws Full and loses or alters no byte outside [lo, hi);
// and every readable stretch matches what was written.
async function log_atomic_under_full(seed) {
  // Sparse byte model stored as sorted disjoint runs { off, data: Uint8Array } so full-log verification is fast.
  const runsCut = (runs, lo, hi) => {
    const out = [];
    for (const r of runs) {
      const rEnd = r.off + r.data.length;
      if (rEnd <= lo || r.off >= hi) {
        out.push(r);
        continue;
      }
      if (r.off < lo) out.push({ off: r.off, data: r.data.subarray(0, lo - r.off) });
      if (rEnd > hi) out.push({ off: hi, data: r.data.subarray(hi - r.off) });
    }
    return out;
  };
  const runsCovered = (runs, off, len) => {
    let at = off;
    const stop = off + len;
    for (const r of runs) {
      const rEnd = r.off + r.data.length;
      if (rEnd <= at) continue;
      if (r.off > at) return false;
      at = Math.min(stop, rEnd);
      if (at === stop) return true;
    }
    return false;
  };
  const runsCheckBytes = (runs, off, len, buf, label) => {
    let at = off;
    const stop = off + len;
    for (const r of runs) {
      const rEnd = r.off + r.data.length;
      if (rEnd <= at) continue;
      assert.ok(r.off <= at, `${label}: read back ${at}, never written or cut`);
      const upto = Math.min(stop, rEnd);
      const srcOff = at - r.off;
      const dstOff = at - off;
      const n = upto - at;
      for (let i = 0; i < n; i++) {
        assert.equal(buf[dstOff + i], r.data[srcOff + i], `${label}: wrong byte at ${at + i}`);
      }
      at = upto;
      if (at === stop) return;
    }
    assert.fail(`${label}: read back ${at}, never written or cut`);
  };

  for (const withTx of [true, false]) {
    const rand = random(seed * 104729 + (withTx ? 7 : 3));
    const sql = new Sql();
    const storage = { sql, sync: async () => {} };
    if (withTx) {
      let depth = 0;
      storage.transactionSync = (fn) => {
        const sp = `sp_${++depth}`;
        sql.db.exec(`SAVEPOINT ${sp}`);
        try {
          const out = fn();
          sql.db.exec(`RELEASE SAVEPOINT ${sp}`);
          return out;
        } catch (e) {
          sql.db.exec(`ROLLBACK TO SAVEPOINT ${sp}`);
          sql.db.exec(`RELEASE SAVEPOINT ${sp}`);
          throw e;
        } finally {
          depth--;
        }
      };
    }
    const s = new Storage(
      { storage, waitUntil() {} },
      { STORE: { get: async () => null, put: async () => {}, delete: async () => {} } },
    );
    const space = new Uint8Array(32).fill(seed & 255);
    s.open(space);
    const memory = new Uint8Array(1 << 22);
    const host = s.imports((p, l) => memory.subarray(p, p + l), space);
    let runs = [];
    let end = 0;
    const failing = (p) => (q) => !/^\s*(SELECT|PRAGMA|SAVEPOINT|RELEASE|ROLLBACK|CREATE)/i.test(q) && rand(p) === 0;

    for (let round = 0; round < 300; round++) {
      const r = rand(100);
      sql.full = rand(4) === 0 ? failing(1 + rand(4)) : null;
      if (r < 55) {
        const len = 1 + rand(rand(6) === 0 ? 200000 : 3000);
        const off = rand(20) === 0 ? end + rand(5000) : end;
        for (let i = 0; i < len; i++) memory[i] = rand(256);
        const ok = host.log_write(off, 0, len);
        if (ok) {
          runs.push({ off, data: memory.slice(0, len) });
          end = off + len;
        }
      } else if (r < 80 && end > 0) {
        sql.full = null;
        const off = rand(end), len = 1 + rand(Math.min(70000, end - off));
        const covered = runsCovered(runs, off, len);
        const got = host.log_read(off, 1 << 21, len);
        const label = `seed ${seed} tx ${withTx} round ${round}`;
        if (covered) assert.equal(got, 1, `${label}: lost ${off}+${len}`);
        if (got) runsCheckBytes(runs, off, len, memory.subarray(1 << 21, (1 << 21) + len), label);
      } else if (end > 0) {
        const tailcut = r < 88;
        const lo = tailcut ? Math.max(0, end - rand(4000)) : rand(end);
        const hi = tailcut ? 2 ** 53 : lo + rand(end - lo + 1);
        const label = `seed ${seed} tx ${withTx} round ${round}`;
        try {
          host.log_cut(lo, hi);
          runs = runsCut(runs, lo, hi);
        } catch (e) {
          assert.ok(e instanceof Full, `${label}: a cut threw ${e}`);
          // Everything outside [lo, hi) must still be readable and unchanged before retrying the cut.
          sql.full = null;
          for (const keep of runsCut(runs, lo, hi)) {
            for (let at = 0; at < keep.data.length; ) {
              const n = Math.min(1 << 20, keep.data.length - at);
              const got = host.log_read(keep.off + at, 1 << 21, n);
              assert.equal(got, 1, `${label}: a failed cut lost ${keep.off + at}+${n}`);
              for (let i = 0; i < n; i++) {
                assert.equal(memory[(1 << 21) + i], keep.data[at + i], `${label}: a failed cut changed ${keep.off + at + i}`);
              }
              at += n;
            }
          }
          // Retry with room, as a woken node does.
          host.log_cut(lo, hi);
          runs = runsCut(runs, lo, hi);
        }
        if (tailcut) end = Math.min(end, lo);
      }
      sql.full = null;
    }
  }
}

// An error that merely happens to mention "range" (such as a JS RangeError or a transient proxy failure) is a
// retryable failure ({ ok: false }), not a read past the end of the object; only a real range-not-satisfiable error
// returns empty bytes.
async function range_error_not_taken_for_past_end(seed) {
  const ask = async (err) => {
    const sql = new Sql(), waits = [];
    const ctx = { storage: { sql, sync: async () => {} }, waitUntil: (p) => waits.push(p) };
    const bucket = {
      async get() { throw err; },
      async put() {},
      async delete() {},
    };
    const s = new Storage(ctx, { STORE: bucket, R2_BACKOFF: "1" });
    const space = new Uint8Array(32).fill(seed & 255);
    s.open(space);
    const memory = new Uint8Array(64);
    const host = s.imports((ptr, len) => memory.subarray(ptr, ptr + len), space);
    host.log_write(0, 0, 1);
    const res = await new Promise((done) => {
      host.start(1, 1, 0, 16384, 16384, 0, 0); // LOG get
      s.run((op, ok, absent, bytes) => done({ ok, absent, bytes }));
    });
    await Promise.all(waits);
    return res;
  };
  for (const err of [
    new RangeError("Maximum call stack size exceeded"),
    new RangeError("The requested range is not satisfiable"),
    new Error("R2 internal range proxy failure"),
    new Error("timestamp out of range"),
  ]) {
    const r = await ask(err);
    assert.equal(r.ok, false, `must fail retryably for ${err}, got ok=${r.ok} bytes=${r.bytes?.length}`);
  }
  for (const err of [
    new Error("The requested range is not satisfiable"),
    new Error("R2Error: The requested range is not satisfiable (10039)"),
    new Error("416 Range Not Satisfiable"),
    Object.assign(new Error("R2 error"), { code: 10039 }),
    Object.assign(new Error("HTTP error"), { status: 416 }),
  ]) {
    const r = await ask(err);
    assert.equal(r.ok, true, `real range-not-satisfiable must succeed with empty bytes for ${err.message}`);
    assert.equal(r.absent, false);
    assert.equal(r.bytes.length, 0);
  }
}

// A read of the log that fails, as SQLite's may, is said to have failed: never taken for nothing there, nor the log's end
// for an empty log, which would have the store open short and cut the log where the failure began.
async function log_read_failure_is_said(seed) {
  const { sql, host, memory, space } = harness(seed);
  const size = (64 << 10) + 8192; // more than a row of the log holds, so that its first is not the tail kept at hand
  memory.fill(0x5a, 0, size);
  assert.equal(host.log_write(0, 0, size), 1);
  // Opened again, as a relay opens a space it let go of: nothing of the log at hand but what it reads.
  const s = new Storage({ storage: { sql, sync: async () => {} }, waitUntil() {} }, { STORE: new Bucket(random(seed), 0) });
  s.open(space);
  const again = s.imports((ptr, len) => memory.subarray(ptr, ptr + len), space);
  sql.full = (query) => /^\s*SELECT/i.test(query) && /FROM log/.test(query); // as SQLITE_IOERR would
  assert.equal(again.log_read(0, 1 << 16, 4096), -1, "a read that failed is said to have");
  assert.equal(again.log_end(), -1, "where the log ends, when it could not be told, is said to be unknown");
  sql.full = null;
  assert.equal(again.log_read(0, 1 << 16, 4096), 1);
  assert.equal(again.log_end(), size);
}

for (let seed = first; seed < first + seeds; seed++) {
  await log_matches(seed);
  await cache_is_sound(seed);
  if (seed % 8 === 0) await full_fails_cleanly(seed);
  if (seed % 10 === 0) await r2_finishes(seed);
  if (seed === first) await cancelled_is_not_started(seed);
  if (seed === first) await nodes_hear_their_own(seed);
  if (seed === first) await the_next_waits_to_say(seed);
  if (seed % 5 === 0) await kept_here_without_a_bucket(seed);
  if (seed % 5 === 0) await full_leaves_nothing_behind(seed);
  if (seed === first) await full_is_heard_by_its_own(seed);
  if (seed % 5 === 0) await kept_here_read_as_wanted(seed);
  if (seed === first) await cached_run_kept_longest(seed);
  if (seed === first) await tops_outlast_the_rest(seed);
  if (seed === first) await log_read_a_row_once(seed);
  if (seed === first) await long_run_kept_in_part(seed);
  if (seed === first) await cache_trimmed_on_opening(seed);
  if (seed === first) await space_kept_first(seed);
  if (seed === first) await cached_runs_overlap_once(seed);
  if (seed === first) await the_next_waits_for_no_backoff(seed);
  if (seed === first) await log_cut_full_and_log_write_atomic(seed);
  for (const sub of [seed, seed + seeds]) await log_atomic_under_full(sub);
  if (seed === first) await range_error_not_taken_for_past_end(seed);
  if (seed === first) await log_read_failure_is_said(seed);
}
console.log(`ok   relay storage held to its model over ${seeds} seeds`);

