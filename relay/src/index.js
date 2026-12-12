import { DurableObject } from "cloudflare:workers";
import module from "./relay.wasm";
import { Storage, Full, hex } from "./storage.js";
const FULL = "this relay can keep no more of this space";

const KEEP_AFTER = 100;

const UNREADY_MOST = 32;
const SOCKETS_MOST = 256;
const DRAIN_TURN = 128 << 10;

const unhex = (s) => Uint8Array.from(s.match(/../g) ?? [], (b) => parseInt(b, 16));

function instantiate(host) {
  let memory;
  const view = (ptr, len) => new Uint8Array(memory.buffer, ptr, len);
  const instance = new WebAssembly.Instance(module, {
    host: host(view),
    odin_env: {
      rand_bytes: (ptr, len) => crypto.getRandomValues(view(ptr, len)),
      write: (_fd, ptr, len) => console.log(new TextDecoder().decode(view(ptr, len))),
      trap: () => { throw new Error("trap"); },
      abort: () => { throw new Error("abort"); },
      alert: () => {}, evaluate: () => {}, open: () => {},
      time_now: () => BigInt(Date.now()) * 1000000n,
      tick_now: () => performance.now(),
      time_sleep: () => {},
      sqrt: Math.sqrt, sin: Math.sin, cos: Math.cos, pow: Math.pow, fmuladd: (x, y, z) => x * y + z, ln: Math.log, exp: Math.exp, ldexp: (x, e) => x * 2 ** e,
    },
  });
  memory = instance.exports.memory;
  instance.exports._start?.();
  return { exports: instance.exports, view };
}

const publicKeys = new Map();

export function publicKey(secret) {
  if (!publicKeys.has(secret)) publicKeys.set(secret, derivePublicKey(secret));
  return publicKeys.get(secret);
}

function derivePublicKey(secret) {
  const { exports, view } = instantiate(() => new Proxy({}, { get: () => () => 0 }));
  const ptr = exports.buffer(64);
  view(ptr, 32).set(unhex(secret));
  exports.public(ptr, ptr + 32);
  return hex(view(ptr + 32, 32));
}

export class Space extends DurableObject {
  #storage;
  #wasm;
  #view;
  #sockets = new Map();
  #closed = new WeakSet();
  #next = 1;
  #space;
  #sent = 0;
  #epoch = 0;
  #soon = false;
  #full = 0;
  #broken = false;
  #quiet;
  #ending = new Set();
  #kept = new Set();
  #keeping = 0;
  #unready = new Map();
  #handshake;
  #handshakeAt = 0;

  constructor(ctx, env) {
    super(ctx, env);
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
    this.#storage = new Storage(ctx, env);
    const sockets = ctx.getWebSockets();
    for (const ws of sockets) this.#space ??= ws.deserializeAttachment()?.space;
    this.#space ??= this.#storage.kept("space");
    if (this.#space) console.log("woke with", sockets.length, "sockets"), this.#begin() && this.#settle();
  }

  #begin() {
    try {
      this.#wake(this.#space);
    } catch (e) {
      if (!(e instanceof Full)) throw e;
      this.#fail();
      return false;
    }
    return true;
  }

  #fail() {
    for (const ws of this.ctx.getWebSockets()) {
      try {
        this.#close(ws, 1011, FULL);
      } catch {}
    }
    this.#sockets.clear();
    this.#ending.clear();
    this.#unready.clear();
    this.#unhandshake();
    this.#unquiet();
    this.#kept.clear();
    this.#wasm = undefined;
    this.#epoch++;
    this.#storage.cancel();
    this.#broken = false;
    this.#full = Date.now();
    console.log(FULL);
  }

  #wake(space) {
    const storage = this.#storage;
    storage.open(space);
    const epoch = ++this.#epoch;
    const { exports, view } = instantiate((view) => ({
      ...storage.imports(view, space),
      save_roster: (ptr, len) => {
        try {
          const old = storage.kept("roster");
          storage.make(space);
          storage.keep(...(old ? ["roster.old", old] : []), "roster", view(ptr, len).slice());
        } catch (e) {
          if (!(e instanceof Full)) throw e;
          this.#broken = true;
        }
      },
      authenticate: (id, device, ptr, len) => this.#judge(id, hex(view(device, 32)), view(ptr, len).slice()),
      now: () => Date.now(),
    }));
    this.#done = (op, ok, absent, bytes, full) => {
      if (epoch !== this.#epoch || !this.#wasm) return;
      if (full) return void this.#fail();
      this.#unkeep();
      const n = bytes?.length ?? 0;
      if (n > 0) this.#view(this.#wasm.buffer(n), n).set(bytes);
      this.#wasm.done(op.id, ok, absent, n);
      this.#settle();
    };
    this.#wasm = exports;
    this.#view = view;
    const old = storage.kept("roster.old") ?? new Uint8Array();
    const roster = storage.kept("roster") ?? new Uint8Array();
    const ptr = exports.buffer(64 + old.length + roster.length);
    view(ptr, 32).set(space);
    view(ptr + 32, 32).set(unhex(this.env.RELAY_SECRET));
    view(ptr + 64, old.length).set(old);
    view(ptr + 64 + old.length, roster.length).set(roster);
    const pages = Number(this.env.PAGES_KEPT ?? 2048), blocks = Number(this.env.BLOCKS_KEPT ?? 64);
    const limit = Number(this.env.STORAGE_LIMIT ?? 0), keep = limit > 0 ? Math.min(4 << 20, Math.floor(limit / 4)) : 4 << 20;
    const most = limit > 0 ? Math.min(64 << 20, Math.floor(limit / 2)) : 64 << 20;
    if (!exports.init(ptr, ptr + 32, ptr + 64, old.length, ptr + 64 + old.length, roster.length, pages, blocks, keep, most, Number(this.env.QUIET_TAIL ?? 0))) {
      throw exports.failed() ? new Full(FULL) : new Error("storage is damaged");
    }
    exports.limits(Number(this.env.HAND_BUDGET ?? 0), Number(this.env.HAND_MOST ?? 0), this.env.STATS === "1");
    let lost = false;
    for (const ws of this.ctx.getWebSockets()) {
      const { id, state } = ws.deserializeAttachment() ?? {};
      if (id >= this.#next) this.#next = id + 1;
      if (!state || !this.#put(state, (n) => exports.load(id, n))) {
        try {
          this.#close(ws, 1012, "resume by reconnecting");
        } catch {}
        lost = true;
        continue;
      }
      this.#sockets.set(id, ws);
      this.#kept.add(id);
    }
    if (lost) this.#unkeep(), exports.present(), this.#settle();
  }

  #put(bytes, then) {
    this.#view(this.#wasm.buffer(bytes.length), bytes.length).set(bytes);
    return then(bytes.length);
  }

  #judge(id, device, credential) {
    const space = hex(this.#space);
    const answer = new Promise((given) => given(policy?.({ space, device, credential, env: this.env }) ?? true));
    this.ctx.waitUntil(
      answer.then(Boolean, () => false).then((yes) => {
        if (!this.#sockets.has(id)) return;
        this.#unkeep();
        this.#wasm.verdict(id, yes);
        this.#settle();
      }),
    );
  }

  fetch(request) {
    const url = new URL(request.url);
    this.#space ??= unhex(url.pathname.slice(1));
    const wait = Number(this.env.FULL_WAIT ?? 60000);
    if (this.env.STATS === "1" && url.searchParams.has("stats")) return this.#stats();
    if (this.env.STATS === "1" && url.searchParams.has("evict")) return this.#evict(url.searchParams.get("evict"));
    if (this.env.STATS === "1" && url.searchParams.has("probe")) return this.#storage.probe().then((t) => new Response(JSON.stringify(t) + "\n"));
    if (this.#full && Date.now() - this.#full < wait) return new Response(FULL + "\n", { status: 507 });
    if (!this.#wasm && (!this.#begin() || (this.#settle(), !this.#wasm))) return new Response(FULL + "\n", { status: 507 });
    const unreadyMost = Number(this.env.UNREADY_MOST ?? UNREADY_MOST), socketsMost = Number(this.env.SOCKETS_MOST ?? SOCKETS_MOST);
    if (this.#unready.size >= unreadyMost || this.#sockets.size >= socketsMost) {
      let oldest;
      for (const [id, due] of this.#unready) if (oldest === undefined || due < this.#unready.get(oldest)) oldest = id;
      if (oldest === undefined) return new Response("this relay has no room for another connection\n", { status: 503 });
      this.#drop(oldest, this.#sockets.get(oldest));
    }
    const { 0: client, 1: server } = new WebSocketPair();
    const id = this.#next++;
    this.ctx.acceptWebSocket(server);
    server.serializeAttachment({ id, space: this.#space });
    this.#sockets.set(id, server);
    this.#unready.set(id, Date.now() + Number(this.env.HANDSHAKE_MS ?? 15000));
    this.#wasm.opened(id);
    this.#overdue(false);
    return new Response(null, { status: 101, webSocket: client });
  }

  webSocketMessage(ws, message) {
    if (!this.#wasm) {
      try {
        this.#close(ws, 1011, FULL);
      } catch {}
      return;
    }
    const id = this.#own(ws);
    if (id === undefined) return;
    this.#unkeep();
    const fits = typeof message !== "string" && message.byteLength <= this.#wasm.most(id);
    if (!fits || !this.#put(new Uint8Array(message), (n) => this.#wasm.received(id, n))) this.#ending.add(id);
    this.#settle();
  }

  webSocketClose(ws, code, reason) {
    if (!this.#closed.has(ws)) {
      try {
        ws.close(code, reason);
      } catch {
        try {
          ws.close();
        } catch {}
      }
    }
    this.#gone(ws);
  }

  #close(ws, code, reason) {
    this.#closed.add(ws);
    ws.close(code, reason);
  }

  webSocketError(ws) {
    this.#gone(ws);
  }

  #own(ws) {
    const id = ws.deserializeAttachment()?.id;
    return this.#sockets.get(id) === ws ? id : undefined;
  }

  #gone(ws) {
    const id = this.#own(ws);
    if (id === undefined) return;
    this.#sockets.delete(id);
    this.#kept.delete(id);
    this.#ready(id);
    this.#unkeep();
    this.#wasm.closed(id);
    this.#settle();
  }

  #drop(id, ws) {
    if (!this.#sockets.delete(id)) return;
    this.#kept.delete(id);
    this.#ready(id);
    this.#wasm.closed(id);
    try {
      this.#close(ws, 1008, "");
    } catch {}
  }

  #drain(id, ws, room) {
    let n, given = 0;
    while (given < room && (n = this.#wasm.take(id)) > 0) this.#sent++, (given += n), ws.send(this.#view(this.#wasm.data(), n).slice());
    return n < 0 ? -1 : given;
  }

  #done;

  #unquiet() {
    clearTimeout(this.#quiet);
    this.#quiet = undefined;
  }

  #settle() {
    if (!this.#wasm) return;
    this.#unkeep();
    if (this.#broken) return void this.#fail();
    const more = this.#wasm.settle();
    if (this.#broken || this.#wasm.failed()) return void this.#fail();
    this.#overdue();
    const given = new Map();
    let left = false;
    for (let said = true; said; ) {
      said = false;
      for (const [id, ws] of this.#sockets) {
        const room = DRAIN_TURN - (given.get(id) ?? 0);
        if (room <= 0) {
          left = true;
          continue;
        }
        try {
          const n = this.#drain(id, ws, room);
          if (n < 0) this.#drop(id, ws), (said = true);
          else if (n > 0) given.set(id, (given.get(id) ?? 0) + n), (said = true);
        } catch {
          this.#drop(id, ws);
          said = true;
        }
      }
      for (const id of this.#ending) {
        const ws = this.#sockets.get(id);
        if (ws) this.#drop(id, ws), (said = true);
      }
      this.#ending.clear();
    }
    this.#overdue(false);
    this.#wasm.ops();
    this.#wasm.rest();
    if (this.#broken || this.#wasm.failed()) return void this.#fail();
    this.#storage.run(this.#done);
    this.#unquiet();
    if (this.#wasm.quiet_due()) {
      const epoch = this.#epoch;
      this.#quiet = setTimeout(() => {
        this.#quiet = undefined;
        if (epoch !== this.#epoch || !this.#wasm) return;
        this.#unkeep();
        this.#wasm.quiet();
        this.#settle();
      }, Number(this.env.QUIET_MS ?? 1000));
    }
    if ((more || left) && !this.#soon) {
      this.#soon = true;
      this.ctx.waitUntil(new Promise((go) => setTimeout(() => (this.#soon = false, this.#settle(), go()), 0)));
    }
  }

  #ready(id) {
    if (this.#unready.delete(id) && this.#unready.size === 0) this.#unhandshake();
  }

  #unhandshake() {
    clearTimeout(this.#handshake);
    this.#handshake = undefined;
    this.#handshakeAt = 0;
  }

  #overdue(drop = true) {
    const now = Date.now();
    let soonest = 0;
    for (const [id, due] of this.#unready) {
      if (this.#wasm.ready(id)) this.#ready(id);
      else if (drop && due <= now) this.#drop(id, this.#sockets.get(id));
      else if (!soonest || due < soonest) soonest = due;
    }
    for (const id of this.#sockets.keys()) {
      const due = this.#wasm.due(id);
      if (due && (!soonest || due < soonest)) soonest = Math.max(due, now + 1);
    }
    if (soonest === this.#handshakeAt) return;
    this.#unhandshake();
    this.#handshakeAt = soonest;
    if (!soonest) return;
    const epoch = this.#epoch;
    this.#handshake = setTimeout(() => {
      this.#handshake = undefined;
      this.#handshakeAt = 0;
      if (epoch !== this.#epoch || !this.#wasm) return;
      this.#unkeep();
      this.#settle();
    }, Math.max(0, soonest - now));
  }

  #unkeep() {
    let dropped = false;
    for (const [id, ws] of this.#sockets) {
      if (!this.#kept.delete(id)) continue;
      try {
        ws.serializeAttachment({ id, space: this.#space });
      } catch {
        this.#drop(id, ws);
        dropped = true;
      }
    }
    if (this.#keeping === this.#epoch) return dropped;
    const epoch = (this.#keeping = this.#epoch);
    this.ctx.waitUntil(new Promise((go) => setTimeout(() => {
      if (this.#keeping === epoch) this.#keeping = 0;
      if (epoch === this.#epoch) this.#keep();
      go();
    }, KEEP_AFTER)));
    return dropped;
  }

  #keep() {
    if (!this.#wasm) return;
    for (const [id, ws] of this.#sockets) {
      const n = this.#wasm.save(id);
      const state = n > 0 ? this.#view(this.#wasm.data(), n).slice() : undefined;
      try {
        ws.serializeAttachment({ id, space: this.#space, state });
        if (state) this.#kept.add(id);
      } catch {
        try {
          ws.serializeAttachment({ id, space: this.#space });
        } catch {}
      }
    }
  }

  #evict(how) {
    if (this.#wasm) {
      this.#unquiet();
      this.#keep();
      this.#wasm = undefined;
      this.#epoch++;
      this.#sockets.clear();
      this.#kept.clear();
      this.#ending.clear();
      this.#unready.clear();
      this.#unhandshake();
      this.#storage.cancel();
      if (how === "cold" || how === "empty") this.#storage.forget(how === "empty");
      this.#begin() && this.#settle();
    }
    return new Response("evicted\n");
  }

  #stats() {
    const out = { storage: this.#storage.stats, made: this.#storage.made, sqlite: this.ctx.storage.sql.databaseSize };
    if (this.#wasm) {
      const n = this.#wasm.stats();
      const d = new DataView(this.#view(this.#wasm.data(), n).slice().buffer);
      const names = ["gets", "puts", "deletes", "got", "put", "checkpoints", "extents", "fetched_pages", "local_hits", "relocated", "dirty", "log_gets", "uploaded", "local_from", "tail", "checkpoint", "roster"];
      out.node = Object.fromEntries(names.map((k, i) => [k, Number(d.getBigUint64(i * 8, false))]));
      out.memory = this.#wasm.memory.buffer.byteLength;
      out.sockets = [...this.#sockets.keys()].map((id) => ({ most_handed: this.#wasm.most_handed(id), most_waiting: this.#wasm.most_waiting(id), most_allowed: this.#wasm.most_allowed(id), due: this.#wasm.due(id) }));
      out.most_held = this.#wasm.most_held();
      out.most_allowed = this.#wasm.most_allowed_all();
      out.most_handed = this.#wasm.most_handed_all();
    }
    return new Response(JSON.stringify(out) + "\n", { headers: { "content-type": "application/json" } });
  }
}

let policy;

const WEBSOCKET = /(?:^|,)\s*websocket\s*(?:,|$)/i;

export function relay({ authenticate, admit } = {}) {
  policy = authenticate;
  return {
    async fetch(request, env) {
      const { pathname } = new URL(request.url);
      if (pathname === "/") return new Response(publicKey(env.RELAY_SECRET) + "\n");
      if (!/^\/[0-9a-f]{64}$/.test(pathname)) return new Response("no such space\n", { status: 404 });
      if (env.STATS === "1" && /[?&](stats|evict|probe)\b/.test(request.url)) return env.SPACE.get(env.SPACE.idFromName(pathname.slice(1))).fetch(request);
      if (!WEBSOCKET.test(request.headers.get("Upgrade") ?? "")) return new Response("expected a WebSocket\n", { status: 426 });
      if (admit && !(await admit({ request, space: pathname.slice(1), env }))) return new Response("not here\n", { status: 403 });
      return env.SPACE.get(env.SPACE.idFromName(pathname.slice(1))).fetch(request);
    },
  };
}
