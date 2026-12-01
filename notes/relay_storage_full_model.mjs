// storage.js's log under SQLITE_FULL thrown at random statements: a failed write changes nothing; a failed cut loses
// nothing outside what it cut, and whatever it read back is what was written. With transactionSync and without.
//
// By Claude reviewer 3 (bda6db37), reviewing #169. Usage:
//   node notes/relay_storage_full_model.mjs <absolute path to relay/src/storage.js> [seeds=50]
// TRACE=1 prints every operation; ANYERR=1 accepts any error from a failed cut (to run it against pre-#169 storage.js,
// which fails at seed 7, transactionSync mode, round 193: "wrong byte at 1400325"). #169: 100 seeds clean.
// Backlog: fold into tests/relay_storage.mjs.
import { DatabaseSync } from "node:sqlite";
import assert from "node:assert";
const { Storage, Full } = await import(process.argv[2]);
const seeds = Number(process.argv[3] ?? 50);
function random(seed) { let s = seed >>> 0 || 1; return (n) => { s ^= s << 13, s >>>= 0, s ^= s >>> 17, s ^= s << 5, s >>>= 0; return n === undefined ? s / 2 ** 32 : s % n; }; }
class Sql {
  constructor() { this.db = new DatabaseSync(":memory:"); this.full = null; }
  get databaseSize() { return this.db.prepare("PRAGMA page_count").get().page_count * this.db.prepare("PRAGMA page_size").get().page_size; }
  exec(query, ...args) {
    if (this.full?.(query, args)) throw new Error("SQLITE_FULL: database or disk is full");
    const st = this.db.prepare(query);
    let rows = [], changes = 0;
    if (/^\s*(SELECT|PRAGMA)/i.test(query)) rows = st.all(...args).map((r) => Object.fromEntries(Object.entries(r).map(([k, v]) => [k, v instanceof Uint8Array ? v.slice().buffer : v])));
    else changes = st.run(...args.map((a) => (a instanceof Uint8Array ? a.slice() : a))).changes;
    return { toArray: () => rows, one: () => rows[0], rowsRead: rows.length, rowsWritten: changes };
  }
}
let failedWrites = 0, failedCuts = 0;
for (let seed = 0; seed < seeds; seed++) for (const withTx of [true, false]) {
  const rand = random(seed * 104729 + (withTx ? 7 : 3));
  const sql = new Sql();
  const storage = { sql, sync: async () => {} };
  if (withTx) {
    let depth = 0;
    storage.transactionSync = (fn) => {
      const sp = `sp_${++depth}`;
      sql.db.exec(`SAVEPOINT ${sp}`);
      try { const out = fn(); sql.db.exec(`RELEASE SAVEPOINT ${sp}`); return out; }
      catch (e) { sql.db.exec(`ROLLBACK TO SAVEPOINT ${sp}`); sql.db.exec(`RELEASE SAVEPOINT ${sp}`); throw e; }
      finally { depth--; }
    };
  }
  const s = new Storage({ storage, waitUntil() {} }, { STORE: { get: async () => null, put: async () => {}, delete: async () => {} } });
  const space = new Uint8Array(32).fill(seed & 255);
  s.open(space);
  const memory = new Uint8Array(1 << 22);
  const host = s.imports((p, l) => memory.subarray(p, p + l), space);
  const model = new Map(); // offset -> [byte, sure]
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
      if (process.env.TRACE) console.log(round, 'write', off, len, ok ? 'ok' : 'FAILED');
      if (ok) { for (let i = 0; i < len; i++) model.set(off + i, [memory[i], true]); end = off + len; }
      else failedWrites++;
    } else if (r < 80 && end > 0) {
      sql.full = null;
      const off = rand(end), len = 1 + rand(Math.min(70000, end - off));
      const want = Array.from({ length: len }, (_, i) => model.get(off + i));
      const got = host.log_read(off, 1 << 21, len);
      if (process.env.TRACE) console.log(round, 'read', off, len, got);
      if (want.every((b) => b !== undefined && b[1])) assert.equal(got, 1, `seed ${seed} tx ${withTx} round ${round}: lost ${off}+${len}`);
      if (got) for (let i = 0; i < len; i++) {
        assert.ok(want[i] !== undefined, `seed ${seed} tx ${withTx} round ${round}: read back ${off + i}, never written or cut`);
        assert.equal(memory[(1 << 21) + i], want[i][0], `seed ${seed} tx ${withTx} round ${round}: wrong byte at ${off + i}`);
      }
    } else if (end > 0) {
      const tailcut = r < 88;
      const lo = tailcut ? Math.max(0, end - rand(4000)) : rand(end);
      const hi = tailcut ? 2 ** 53 : lo + rand(end - lo + 1);
      try {
        if (process.env.TRACE) console.log(round, 'cut', lo, hi);
        host.log_cut(lo, hi);
        for (const k of [...model.keys()]) if (k >= lo && k < hi) model.delete(k);
      } catch (e) {
        assert.ok(process.env.ANYERR || e instanceof Full, `seed ${seed} tx ${withTx} round ${round}: a cut threw ${e}`);
        failedCuts++;
        if (process.env.TRACE) console.log(round, '  cut FAILED');
        // What is outside the cut is all still there, and reads as written, before anything else is done.
        sql.full = null;
        for (const [k, v] of model) if (k < lo || k >= hi) { assert.equal(host.log_read(k, 1 << 21, 1), 1, `seed ${seed} tx ${withTx} round ${round}: a failed cut lost ${k}`); assert.equal(memory[1 << 21], v[0], `seed ${seed} tx ${withTx} round ${round}: a failed cut changed ${k}`); }
        // And the node, woken again, cuts it again: as one with room.
        host.log_cut(lo, hi);
        for (const k of [...model.keys()]) if (k >= lo && k < hi) model.delete(k);
      }
      if (tailcut) end = Math.min(end, lo);
    }
    sql.full = null;
  }
}
console.log(`ok over ${seeds} seeds; ${failedWrites} writes and ${failedCuts} cuts failed along the way`);
