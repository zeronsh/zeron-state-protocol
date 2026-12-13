const LOG_ROW = 64 << 10;
const PAGE = 4096;
const CACHE_ROW = 2 << 20;
const KEPT_PIECE = 1 << 20;
const LOG_ROWS_READ = 4;
const GET = 0, LOG = 1, HINTS = 2, PUT_PACK = 3, PUT_EXTENT = 4, DELETE = 5;
const MOST = 8;
const FULL = "this relay can keep no more of this space";

export class Full extends Error {}

const asFull = (e) => (/SQLITE_FULL|is full|exceeded|quota/i.test(String(e?.message ?? e)) ? new Full(String(e?.message ?? e)) : e);

export class Storage {
  #ctx;
  #env;
  #sql;
  #bucket;
  #prefix = "";
  #made = false;
  #named = false;
  #tail;
  #rows = [];
  #cached = [0, 0, 0];
  #budget;
  #queue = [];
  #running = 0;
  #done;
  #failures = 0;
  #waking = new Set();
  stats = { gets: 0, puts: 0, deletes: 0, got: 0, put: 0, rowsWritten: 0, rowsRead: 0, failures: 0 };

  constructor(ctx, env) {
    this.#ctx = ctx;
    this.#env = env;
    this.#sql = ctx.storage.sql;
    this.#bucket = env.STORE ?? new Here(this);
    this.#made = this.#sql.exec("SELECT name FROM sqlite_master WHERE name = 'kept'").toArray().length > 0;
    const limit = Number(env.STORAGE_LIMIT ?? 0);
    const budget = Number(env.CACHE_BYTES ?? 64 << 20);
    this.#budget = !env.STORE ? 0 : limit > 0 ? Math.min(budget, Math.floor(limit / 4)) : budget;
  }

  get made() {
    return this.#made;
  }

  make(space) {
    if (this.#named) return;
    this.#prefix = hex(space) + "/";
    if (!this.#made) {
      this.#sql.exec("CREATE TABLE IF NOT EXISTS log (off INTEGER PRIMARY KEY, data BLOB) STRICT");
      this.#sql.exec("CREATE TABLE IF NOT EXISTS kept (name TEXT PRIMARY KEY, data BLOB) STRICT");
      this.#tables();
      this.#made = true;
    }
    if (!this.kept("space")) this.keep("space", space);
    this.#named = true;
  }

  #tables() {
    this.#sql.exec("CREATE TABLE IF NOT EXISTS manifest (id INTEGER PRIMARY KEY, data BLOB) STRICT");
    this.#sql.exec("CREATE TABLE IF NOT EXISTS cache0 (key INTEGER PRIMARY KEY, data BLOB) STRICT");
    this.#sql.exec("CREATE TABLE IF NOT EXISTS cache1 (key INTEGER PRIMARY KEY, data BLOB) STRICT");
    this.#sql.exec("CREATE TABLE IF NOT EXISTS cache2 (key INTEGER PRIMARY KEY, data BLOB) STRICT");
    if (!this.#env.STORE) this.#sql.exec("CREATE TABLE IF NOT EXISTS object (key TEXT PRIMARY KEY, data BLOB) WITHOUT ROWID");
  }

  open(space) {
    this.#prefix = hex(space) + "/";
    if (!this.#made) return;
    if (this.#sql.exec("SELECT name FROM sqlite_master WHERE name = 'page'").toArray().length > 0) this.#sql.exec("DROP TABLE page");
    this.#tables();
    for (const kind of [0, 1, 2]) {
      this.#cached[kind] = this.#sql.exec(`SELECT coalesce(sum(length(data)), 0) AS n FROM cache${kind}`).one().n;
      this.#trim(kind, 0);
    }
    const [row] = this.#sql.exec("SELECT off, data FROM log ORDER BY off DESC LIMIT 1").toArray();
    this.#tail = row && row.data.byteLength < LOG_ROW ? { off: row.off, bytes: grow(new Uint8Array(row.data), LOG_ROW), len: row.data.byteLength } : undefined;
  }

  write(query, ...args) {
    const limit = Number(this.#env.STORAGE_LIMIT ?? 0);
    if (limit > 0 && this.#sql.databaseSize > limit) throw new Full(FULL);
    try {
      const cursor = this.#sql.exec(query, ...args);
      cursor.toArray();
      this.stats.rowsWritten += cursor.rowsWritten;
      return cursor;
    } catch (e) {
      throw asFull(e);
    }
  }

  #shrink(query, ...args) {
    try {
      const cursor = this.#sql.exec(query, ...args);
      cursor.toArray();
      this.stats.rowsWritten += cursor.rowsWritten;
    } catch (e) {
      throw asFull(e);
    }
  }

  #atomic(fn) {
    if (typeof this.#ctx.storage.transactionSync === "function") {
      return this.#ctx.storage.transactionSync(fn);
    }
    try {
      this.#sql.exec("SAVEPOINT zsp_write");
    } catch (e) {
      throw asFull(e);
    }
    try {
      const out = fn();
      this.#sql.exec("RELEASE SAVEPOINT zsp_write");
      return out;
    } catch (e) {
      try {
        this.#sql.exec("ROLLBACK TO SAVEPOINT zsp_write");
        this.#sql.exec("RELEASE SAVEPOINT zsp_write");
      } catch {}
      throw asFull(e);
    }
  }

  select(query, ...args) {
    return this.#read(query, ...args);
  }
  drop(query, ...args) {
    this.#shrink(query, ...args);
  }

  #read(query, ...args) {
    const cursor = this.#sql.exec(query, ...args);
    const rows = cursor.toArray();
    this.stats.rowsRead += cursor.rowsRead;
    return rows;
  }

  kept(name) {
    if (!this.#made) return undefined;
    const rows = this.#read("SELECT data FROM kept WHERE name = ? OR (name >= ? AND name < ?) ORDER BY name", name, name + "+", name + ",");
    if (rows.length <= 1) return rows[0] && new Uint8Array(rows[0].data);
    const pieces = rows.map((r) => new Uint8Array(r.data));
    const whole = new Uint8Array(pieces.reduce((n, p) => n + p.length, 0));
    pieces.reduce((at, p) => (whole.set(p, at), at + p.length), 0);
    return whole;
  }

  keep(...named) {
    const pieces = [];
    for (let i = 0; i < named.length; i += 2) {
      const [name, data] = [named[i], named[i + 1]];
      this.write("DELETE FROM kept WHERE name >= ? AND name < ?", name + "+", name + ",");
      for (let at = 0, k = 0; k === 0 || at < data.length; at += KEPT_PIECE, k++) {
        pieces.push(k === 0 ? name : name + "+" + String(k).padStart(3, "0"), data.subarray(at, at + KEPT_PIECE));
      }
    }
    const rows = Array.from({ length: pieces.length / 2 }, () => "(?, ?)").join(", ");
    this.write(`INSERT INTO kept VALUES ${rows} ON CONFLICT (name) DO UPDATE SET data = excluded.data`, ...pieces);
  }

  #kept_if(f) {
    try {
      f();
      return 1;
    } catch (e) {
      if (!(e instanceof Full)) throw e;
      return 0;
    }
  }

  imports(view, space) {
    return {
      log_write: (off, ptr, len) => this.#kept_if(() => (this.make(space), this.#log_write(off, view(ptr, len)))),
      log_read: (off, ptr, len) => {
        try {
          return this.#made && this.#log_read(off, view(ptr, len)) ? 1 : 0;
        } catch (e) {
          console.error("zsp relay: a read of the log failed:", e);
          return -1;
        }
      },
      log_end: () => {
        try {
          if (!this.#made) return 0;
          const [row] = this.#read("SELECT off + length(data) AS end FROM log ORDER BY off DESC LIMIT 1");
          return row?.end ?? 0;
        } catch (e) {
          console.error("zsp relay: where the log ends could not be told:", e);
          return -1;
        }
      },
      log_cut: (lo, hi) => this.#made && this.#log_cut(lo, hi),
      manifest_size: () => {
        if (!this.#made) return -1;
        const [row] = this.#read("SELECT length(data) AS n FROM manifest WHERE id = 1");
        return row ? row.n : -1;
      },
      manifest_read: (ptr) => {
        const [row] = this.#read("SELECT data FROM manifest WHERE id = 1");
        view(ptr, row.data.byteLength).set(new Uint8Array(row.data));
      },
      manifest_write: (ptr, len) =>
        this.#kept_if(() => (this.make(space), this.write("INSERT INTO manifest VALUES (1, ?) ON CONFLICT (id) DO UPDATE SET data = excluded.data", view(ptr, len).slice()))),
      cache_get: (kind, key, ptr, len) => (this.#made && this.#cache_get(kind, key, view(ptr, len)) ? 1 : 0),
      cache_put: (kind, key, ptr, len) => this.#made && this.#cache_put(kind, key, view(ptr, len)),
      cache_drop: (kind, lo, hi) => this.#made && this.#cache_drop(kind, lo, hi),
      start: (id, kind, number, off, len, ptr, size) => {
        this.#queue.push({ id, kind, number, off, len, body: size > 0 ? view(ptr, size).slice() : undefined });
      },
    };
  }

  #log_write(off, bytes) {
    if (bytes.length === 0) return;
    const t = this.#tail;
    if (t && off === t.off + t.len && t.len + bytes.length <= LOG_ROW) {
      t.bytes.set(bytes, t.len);
      this.#put_log_row(t.off, t.bytes.subarray(0, t.len + bytes.length));
      t.len += bytes.length;
      return;
    }
    if (bytes.length <= LOG_ROW) {
      this.#put_log_row(off, bytes);
      this.#tail = { off, bytes: grow(bytes, LOG_ROW), len: bytes.length };
      return;
    }
    let next;
    this.#atomic(() => {
      for (let at = 0; at < bytes.length; at += LOG_ROW) {
        const part = bytes.subarray(at, Math.min(bytes.length, at + LOG_ROW));
        this.#put_log_row(off + at, part);
        next = { off: off + at, bytes: grow(part, LOG_ROW), len: part.length };
      }
    });
    this.#tail = next;
  }

  #put_log_row(off, bytes) {
    this.#rows = this.#rows.filter((r) => r.off !== off);
    this.write("INSERT INTO log VALUES (?, ?) ON CONFLICT (off) DO UPDATE SET data = excluded.data", off, bytes);
  }

  #log_read(off, into) {
    const t = this.#tail;
    if (t && off >= t.off && off + into.length <= t.off + t.len) {
      into.set(t.bytes.subarray(off - t.off, off - t.off + into.length));
      return true;
    }
    for (let got = 0; got < into.length; ) {
      const at = off + got;
      let row = this.#rows.find((r) => r.off <= at && at < r.off + r.bytes.length);
      if (!row) {
        const [r] = this.#read("SELECT off, data FROM log WHERE off <= ? ORDER BY off DESC LIMIT 1", at);
        if (!r || at - r.off >= r.data.byteLength) return false;
        row = { off: r.off, bytes: new Uint8Array(r.data) };
        this.#rows.unshift(row);
        if (this.#rows.length > LOG_ROWS_READ) this.#rows.pop();
      }
      const from = at - row.off;
      const part = row.bytes.subarray(from, Math.min(row.bytes.length, from + into.length - got));
      into.set(part, got);
      got += part.length;
    }
    return true;
  }

  #log_cut(lo, hi) {
    this.#rows = [];
    const rows = this.#read("SELECT off, length(data) AS n FROM log WHERE off < ? AND off + length(data) > ?", hi, lo);
    for (const { off, n } of rows) {
      const end = off + n;
      if (off >= lo && end > hi) {
        this.#shrink("UPDATE OR REPLACE log SET off = ?, data = substr(data, ?) WHERE off = ?", hi, hi - off + 1, off);
      } else {
        if (end > hi) {
          const [{ data }] = this.#read("SELECT data FROM log WHERE off = ?", off);
          this.#shrink("INSERT INTO log VALUES (?, ?) ON CONFLICT (off) DO UPDATE SET data = excluded.data", hi, new Uint8Array(data).subarray(hi - off));
        }
        if (off < lo) this.#shrink("UPDATE log SET data = substr(data, 1, ?) WHERE off = ?", lo - off, off);
        else this.#shrink("DELETE FROM log WHERE off = ?", off);
      }
    }
    const t = this.#tail;
    if (t && t.off + t.len > lo && t.off < hi) {
      this.#tail = undefined;
      const [row] = this.#read("SELECT off, data FROM log ORDER BY off DESC LIMIT 1");
      if (row && row.data.byteLength < LOG_ROW) this.#tail = { off: row.off, bytes: grow(new Uint8Array(row.data), LOG_ROW), len: row.data.byteLength };
    }
  }

  #cache_get(kind, key, into) {
    const [row] = this.#read(`SELECT key, data FROM cache${kind} WHERE key <= ? ORDER BY key DESC LIMIT 1`, key);
    if (!row) return false;
    const at = kind !== 1 ? (key - row.key) * PAGE : key - row.key;
    if (at + into.length > row.data.byteLength) return false;
    into.set(new Uint8Array(row.data, at, into.length));
    return true;
  }

  #share(kind) {
    return Math.floor((this.#budget * [2, 1, 1][kind]) / 4);
  }

  #trim(kind, room) {
    while (this.#cached[kind] + room > this.#share(kind)) {
      const old = this.#read(`SELECT key, length(data) AS n FROM cache${kind} ORDER BY key LIMIT 16`);
      if (old.length === 0) break;
      for (const { key: k, n } of old) {
        this.#shrink(`DELETE FROM cache${kind} WHERE key = ?`, k);
        this.#cached[kind] -= n;
      }
    }
  }

  #cache_put(kind, key, bytes) {
    const budget = this.#share(kind), unit = kind === 1 ? 1 : PAGE;
    const most = Math.min(CACHE_ROW, budget);
    if (bytes.length > most) bytes = bytes.subarray(0, kind === 1 ? most : most - (most % PAGE));
    if (bytes.length === 0) return;
    let end = key + bytes.length / unit;
    const rows = this.#read(
      `SELECT key, length(data) AS n FROM cache${kind} WHERE key >= coalesce((SELECT max(key) FROM cache${kind} WHERE key < ?), ?) AND key < ? AND key + length(data) / ${unit} > ? ORDER BY key`,
      key, key, end, key,
    );
    const held = [];
    for (const r of rows) {
      const to = r.key + r.n / unit;
      if (r.key < key) {
        if (to >= end) return;
        bytes = bytes.subarray((to - key) * unit);
        key = to;
      } else if (to > end) {
        end = r.key;
        break;
      } else {
        held.push(r);
      }
    }
    if (end <= key) return;
    bytes = bytes.subarray(0, (end - key) * unit);
    try {
      for (const r of held) {
        this.#shrink(`DELETE FROM cache${kind} WHERE key = ?`, r.key);
        this.#cached[kind] -= r.n;
      }
      this.#trim(kind, bytes.length);
      this.write(`INSERT INTO cache${kind} VALUES (?, ?)`, key, bytes.slice());
      this.#cached[kind] += bytes.length;
    } catch (e) {
      if (!(e instanceof Full)) throw e;
    }
  }

  #cache_drop(kind, lo, hi) {
    const unit = kind === 1 ? 1 : PAGE;
    const [before] = this.#read(`SELECT key, length(data) AS n FROM cache${kind} WHERE key < ? ORDER BY key DESC LIMIT 1`, lo);
    if (before && before.key + before.n / unit > lo) {
      const n = (lo - before.key) * unit;
      this.#shrink(`UPDATE cache${kind} SET data = substr(data, 1, ?) WHERE key = ?`, n, before.key);
      this.#cached[kind] -= before.n - n;
    }
    const [row] = this.#read(`SELECT coalesce(sum(length(data)), 0) AS n FROM cache${kind} WHERE key >= ? AND key < ?`, lo, hi);
    if (row.n === 0) return;
    this.#shrink(`DELETE FROM cache${kind} WHERE key >= ? AND key < ?`, lo, hi);
    this.#cached[kind] -= row.n;
  }

  run(done) {
    this.#done = done;
    this.#start();
  }

  #start() {
    while (this.#done && this.#queue.length > 0 && this.#running < MOST) {
      const op = this.#queue.shift();
      const done = this.#done;
      this.#running++;
      const finished = this.#do(op).then(
        (r) => r,
        (e) => (e instanceof Full ? { ok: false, full: true } : (console.log("R2", e?.message ?? e), { ok: false })),
      ).then(async (r) => {
        if (r.full) {
          this.#running--;
          done(op, false, false, undefined, true);
          this.#start();
          return;
        }
        if (!r.ok) {
          this.stats.failures++;
          this.#failures++;
          const base = Number(this.#env.R2_BACKOFF ?? 100);
          if (done === this.#done) await this.#backoff(Math.min(600 * base, base * 2 ** Math.min(this.#failures, 10)));
        } else {
          this.#failures = 0;
        }
        this.#running--;
        done(op, r.ok, r.absent ?? false, r.bytes);
        this.#start();

      });
      this.#ctx.waitUntil(finished);
    }
  }

  #backoff(ms) {
    return new Promise((woken) => {
      const wake = () => (clearTimeout(timer), this.#waking.delete(wake), woken());
      const timer = setTimeout(wake, ms);
      this.#waking.add(wake);
    });
  }

  cancel() {
    this.#queue = [];
    this.#done = undefined;
    for (const wake of this.#waking) wake();
  }

  forget(all) {
    this.cancel();
    if (!this.#made) return;
    for (const kind of all ? [0, 1, 2] : [0, 1]) {
      this.#shrink(`DELETE FROM cache${kind}`);
      this.#cached[kind] = 0;
    }
  }

  async probe() {
    const key = this.#prefix + "probe", times = {};
    const median = (a) => a.sort((x, y) => x - y)[a.length >> 1];
    const time = async (what, n, f) => {
      const each = [];
      for (let i = 0; i < n; i++) {
        const began = Date.now();
        await f();
        each.push(Date.now() - began);
      }
      times[what] = median(each);
    };
    if (this.#bucket instanceof Here) {
      await time("sqlite sync", 5, () => (this.#sql.exec("SELECT 1"), this.#ctx.storage.sync()));
      return times;
    }
    await time("put 1 MiB", 3, () => this.#bucket.put(key, new Uint8Array(1 << 20)));
    await time("get 4 KiB", 7, async () => (await this.#bucket.get(key, { range: { offset: 4096, length: 4096 } })).arrayBuffer());
    await time("get 64 KiB", 5, async () => (await this.#bucket.get(key, { range: { offset: 65536, length: 65536 } })).arrayBuffer());
    await time("get 1 MiB", 3, async () => (await this.#bucket.get(key)).arrayBuffer());
    await time("delete", 1, () => this.#bucket.delete(key));
    await time("sqlite sync", 5, () => (this.#sql.exec("SELECT 1"), this.#ctx.storage.sync()));
    return times;
  }

  get busy() {
    return this.#running > 0 || this.#queue.length > 0;
  }

  async #do(op) {
    await this.#ctx.storage.sync();
    const key = this.#prefix + (op.kind === GET || op.kind === HINTS || op.kind === PUT_PACK ? "p/" : "l/") + op.number;
    switch (op.kind) {
      case GET:
      case LOG:
      case HINTS: {
        this.stats.gets++;
        let object;
        try {
          object = await this.#bucket.get(key, { range: { offset: op.off, length: op.len } });
        } catch (e) {
          if (rangePastEnd(e)) return { ok: true, bytes: new Uint8Array() };
          throw e;
        }
        if (object === null) return { ok: true, absent: true };
        const bytes = new Uint8Array(await object.arrayBuffer());
        this.stats.got += bytes.length;
        return { ok: true, bytes };
      }
      case PUT_PACK:
        this.stats.puts++;
        this.stats.put += op.body.length;
        await this.#bucket.put(key, op.body);
        return { ok: true };
      case PUT_EXTENT: {
        const bytes = new Uint8Array(op.len);
        if (!this.#log_read(op.off, bytes)) return { ok: false };
        this.stats.puts++;
        this.stats.put += bytes.length;
        await this.#bucket.put(key, bytes);
        return { ok: true };
      }
      case DELETE: {
        const d = new DataView(op.body.buffer, op.body.byteOffset, op.body.byteLength);
        const keys = [];
        for (let at = 0; at + 16 <= d.byteLength; at += 16) {
          const number = Number(d.getBigUint64(at, true));
          keys.push(this.#prefix + (d.getBigUint64(at + 8, true) ? "p/" : "l/") + number);
        }
        this.stats.deletes++;
        await this.#bucket.delete(keys);
        return { ok: true };
      }
    }
    return { ok: false };
  }
}

function rangePastEnd(e) {
  if (e instanceof RangeError) return false;
  if (e?.code === 10039 || e?.status === 416) return true;
  return /\b10039\b|range\s+(?:is\s+)?not\s+satisfiable|unsatisfiable\s+range/i.test(String(e?.message ?? e));
}

const PART = 1 << 20;
class Here {
  #s;
  constructor(storage) {
    this.#s = storage;
  }
  #key = (key, part) => `${key}#${String(part).padStart(6, "0")}`;
  async get(key, { range } = {}) {
    const offset = range?.offset ?? 0, length = range?.length ?? Infinity;
    const first = Math.floor(offset / PART), last = length === Infinity ? Infinity : Math.floor((offset + Math.max(length, 1) - 1) / PART);
    const rows = this.#s.select(
      "SELECT key, data FROM object WHERE key >= ? AND key < ? ORDER BY key",
      this.#key(key, first),
      last === Infinity ? key + "$" : this.#key(key, last + 1),
    );
    if (rows.length === 0 && this.#s.select("SELECT 1 AS x FROM object WHERE key >= ? AND key < ? LIMIT 1", key + "#", key + "$").length === 0) {
      return null;
    }
    const size = rows.reduce((n, r) => n + r.data.byteLength, 0);
    const out = new Uint8Array(Math.max(0, Math.min(length, first * PART + size - offset)));
    for (let at = 0; at < out.length; ) {
      const off = offset + at, part = new Uint8Array(rows[Math.floor(off / PART) - first].data);
      const n = Math.min(out.length - at, part.length - (off % PART));
      out.set(part.subarray(off % PART, off % PART + n), at);
      at += n;
    }
    return { arrayBuffer: async () => out.buffer };
  }
  async put(key, body) {
    const bytes = body instanceof Uint8Array ? body : new Uint8Array(body);
    this.#s.drop("DELETE FROM object WHERE key >= ? AND key < ?", key + "#", key + "$");
    try {
      for (let at = 0, part = 0; at < bytes.length || part === 0; at += PART, part++) {
        this.#s.write("INSERT INTO object VALUES (?, ?)", this.#key(key, part), bytes.subarray(at, Math.min(bytes.length, at + PART)));
      }
    } catch (e) {
      this.#s.drop("DELETE FROM object WHERE key >= ? AND key < ?", key + "#", key + "$");
      throw e;
    }
  }
  async delete(keys) {
    for (const key of Array.isArray(keys) ? keys : [keys]) this.#s.drop("DELETE FROM object WHERE key >= ? AND key < ?", key + "#", key + "$");
  }
}

export const hex = (bytes) => Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");

function grow(bytes, size) {
  const b = new Uint8Array(Math.max(size, bytes.length));
  b.set(bytes);
  return b;
}
