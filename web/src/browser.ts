import { Client, dialNow, keepsTime, madeOn, sealNow, unacknowledged, Undelivered } from "./client.ts";

const handledClose = (f: () => Promise<void>): Promise<void> => {
  const p = f();
  p.catch(() => {});
  return p;
};
import type { Device, Relay } from "./index.ts";
import type { Connect, Member, Rights } from "./node.ts";
import { storePath } from "./volume-opfs.ts";
import { StoreLocked, Uncertain } from "./volume.ts";
import type { Command, Op, Report, Say } from "./worker.ts";

export * from "./index.ts";

const errorOf = (message: string, name?: string): Error =>
  name === "StoreLocked" ? new StoreLocked(message) : name === "Uncertain" ? new Uncertain(message) : new Error(message);

export interface OpenOptions {
  name?: string;
  full?: boolean;
  keep?: { days?: number; bytes?: number } | false;
  credential?: string | Uint8Array;
  worker?: string | URL;
  wasm?: string | URL;
  onFailure?: (error: Error) => void;
}

export async function open(options: OpenOptions = {}): Promise<Device> {
  const name = storePath(options.name ?? "default");
  let credential = options.credential;
  let credentialAt = Date.now();
  let taken = false;
  let worker: Worker | undefined;
  let state: "running" | "away" | "closed" = "running";
  let asked = 0;
  const answers = new Map<number, { op: Op; args: unknown[]; resolve: (v: unknown) => void; reject: (e: Error) => void; again?: true }>();
  const pipes = new Map<() => void, () => void>();
  const ports: MessagePort[] = [];
  let ticks = 0;
  let leads = 0;
  const timers = new Map<number, { f: () => void; due: number }>();
  let space: string | undefined;
  let closing: Promise<void> | undefined;
  let stopping = false;
  const clients = new Set<WeakRef<Client>>();
  const each = (f: (c: Client) => void) => {
    for (const ref of [...clients]) {
      const c = ref.deref();
      if (c) f(c);
      else clients.delete(ref);
    }
  };

  let failed = false;
  let unstarted: Error | undefined;
  let quitting: AbortController | undefined;
  const fail = (error: Error) => {
    failed = true;
    quitting?.abort();
    told(() => options.onFailure?.(error));
  };
  const told = (f: () => void) => {
    try {
      f();
    } catch (e) {
      queueMicrotask(() => {
        throw e;
      });
    }
  };
  let restarts = 0;
  let restart: ReturnType<typeof setTimeout> | undefined;
  const threw = (w: Worker, error: Error, ran: boolean) => {
    if (w !== worker) return;
    stop(w);
    const uncertain = new Uncertain(`${error.message}, as this was asked: it may or may not have been done`);
    for (const [id, a] of answers) {
      if (ran && again.has(a.op) && !a.again) {
        a.again = true;
        continue;
      }
      answers.delete(id);
      if (a.op === "close" || (ran && a.op === "credential")) a.resolve(undefined);
      else a.reject(again.has(a.op) ? error : uncertain);
    }
    if (!ran) {
      unstarted = error;
      for (const port of ports.splice(0)) port.close();
    }
    if (state === "running") {
      const wait = restarts === 0 && ran ? 0 : Math.min(1000 * 2 ** restarts, 30000);
      restarts++;
      clearTimeout(restart);
      restart = setTimeout(() => ((restart = undefined), state === "running" && !worker && start()), wait);
    }
    for (const breakOff of [...pipes.keys()]) told(breakOff);
    fail(error);
  };
  const start = () => {
    const w = (worker = new Worker(options.worker ?? new URL("./worker.js", import.meta.url), { type: "module", name: "zsp" }));
    failed = false;
    unstarted = undefined;
    let ran = false;
    w.onerror = (e) => {
      console.error("zsp: the device's worker threw:", e.message || "(nothing said)", `at ${e.filename}:${e.lineno}:${e.colno}`, ran ? "once its module ran" : "before its module ran");
      threw(w, new Error(e.message || "the worker could not be started"), ran);
    };
    const giving = credential;
    let heard = false;
    w.onmessage = (e: MessageEvent<Report>) => {
      if (w !== worker) return;
      if ("started" in e.data) return void (ran = true);
      if (!heard) (heard = true), giving !== undefined && credential === giving && (taken = true);
      const r = e.data;
      if ("failed" in r) return fail(errorOf(r.failed, r.name));
      if ("space" in r) return void (space = r.space);
      if ("credentialAt" in r) return void (taken && (credentialAt = r.credentialAt));
      if ("leading" in r) {
        leads++;
        return void each((c) => c[dialNow]());
      }
      if ("due" in r) {
        const t = timers.get(r.due);
        timers.delete(r.due);
        return t?.f();
      }
      const a = answers.get(r.answer);
      answers.delete(r.answer);
      if (r.error !== undefined) a?.reject(errorOf(r.error, r.name));
      else {
        if (a && a.op !== "credential") (failed = false), (restarts = 0);
        a?.resolve(r.value);
      }
    };
    const visible = typeof document === "undefined" || document.visibilityState !== "hidden";
    w.postMessage({ open: { name, full: options.full, keep: options.keep, credential, credentialAt, credentialAgain: taken, wasm: options.wasm?.toString(), visible } } satisfies Command);
    for (const [id, a] of answers) w.postMessage({ ask: id, op: a.op, args: a.args } satisfies Command);
    for (const port of ports.splice(0)) w.postMessage({ connect: port } satisfies Command, [port]);
    for (const [id, t] of timers) w.postMessage({ after: id, ms: Math.max(0, t.due - Date.now()) } satisfies Command);
  };
  const ask = <T>(op: Op, ...args: unknown[]): Promise<T> =>
    new Promise((resolve, reject) => {
      if (state === "closed") return reject(new Error("the device is closed"));
      if (unstarted) return reject(unstarted);
      answers.set(++asked, { op, args, resolve: resolve as (v: unknown) => void, reject });
      worker?.postMessage({ ask: asked, op, args } satisfies Command);
    });
  const again = new Set<Op>(["identity", "member", "members", "usage"]);
  const stop = (w = worker, drain = false) => {
    if (w === worker) worker = undefined;
    w?.postMessage({ away: true, ...(drain ? { drain: true as const } : {}) } satisfies Command);
    if (!drain) w?.terminate();
  };
  const away = () => {
    if (state !== "running") return;
    state = "away";
    clearTimeout(restart);
    quitting?.abort();
    const w = worker;
    worker = undefined;
    each((c) => c[sealNow]());
    let owed = false;
    each((c) => (owed ||= c[unacknowledged]()));
    if (owed) for (const close of [...pipes.values()]) close();
    stop(w, owed);
    for (const [id, a] of answers) {
      if (a.op === "close") answers.delete(id), a.resolve(undefined);
      else if (a.op === "credential") answers.delete(id), a.resolve(undefined);
      else if (!again.has(a.op)) answers.delete(id), a.reject(new Uncertain("the tab was put away as this was asked, which may or may not have been done"));
    }
    for (const breakOff of [...pipes.keys()]) breakOff();
  };
  const back = () => {
    if (state !== "away") return;
    state = "running";
    start();
    void ask<{ space?: string }>("identity").then((i) => (space = i.space), () => {});
  };
  const hidden = () => away();
  const shown = (e: PageTransitionEvent) => e.persisted && back();
  const unseen = () => {
    worker?.postMessage({ visible: document.visibilityState !== "hidden" } satisfies Command);
    if (document.visibilityState === "hidden") each((c) => c[sealNow]());
  };
  const listening = typeof document !== "undefined" && typeof addEventListener === "function";
  const unlisten = () => {
    if (!listening) return;
    document.removeEventListener("freeze", hidden);
    document.removeEventListener("visibilitychange", unseen);
    document.removeEventListener("resume", back);
    removeEventListener("pagehide", hidden);
    removeEventListener("pageshow", shown);
  };
  if (listening) {
    document.addEventListener("freeze", hidden);
    document.addEventListener("visibilitychange", unseen);
    document.addEventListener("resume", back);
    addEventListener("pagehide", hidden);
    addEventListener("pageshow", shown);
  }
  start();
  let identity: { id: string; key: string; space?: string };
  try {
    identity = await ask("identity");
  } catch (e) {
    unlisten();
    state = "closed";
    clearTimeout(restart);
    stop();
    throw e;
  }
  space ??= identity.space;

  const after = (ms: number, f: () => void): (() => void) => {
    if (stopping) return () => {};
    const id = ++ticks;
    timers.set(id, { f, due: Date.now() + ms });
    worker?.postMessage({ after: id, ms } satisfies Command);
    return () => {
      if (timers.delete(id)) worker?.postMessage({ cancel: id } satisfies Command);
    };
  };

  const dial: Connect = (receive, closed) => {
    if (state === "closed" || unstarted) return undefined;
    const { port1, port2 } = new MessageChannel();
    let open = true;
    const end = () => {
      open = false;
      pipes.delete(breakOff);
      port1.close();
    };
    const dialledAt = leads;
    const breakOff = () => {
      if (!open) return;
      end();
      closed(leads !== dialledAt);
    };
    const closeSaying = () => {
      if (!open) return;
      port1.postMessage({ close: true } satisfies Say);
      breakOff();
    };
    pipes.set(breakOff, closeSaying);
    port1.onmessage = (e: MessageEvent<Say>) => {
      const say = e.data;
      if (!open) return;
      if ("close" in say) breakOff();
      else if ("data" in say) {
        try {
          receive(say.data);
        } finally {
          port1.postMessage({ credit: say.data.length } satisfies Say);
        }
      }
    };
    if (worker) worker.postMessage({ connect: port2 } satisfies Command, [port2]);
    else ports.push(port2);
    return {
      send: (data) => {
        if (!open) return;
        const own = data.slice();
        port1.postMessage({ data: own } satisfies Say, [own.buffer]);
      },
      close: () => {
        if (!open) return;
        port1.postMessage({ close: true } satisfies Say);
        end();
      },
    };
  };

  const localClients = new WeakSet<Client>();
  const connect: Connect & { [madeOn]?: (c: Client, local: boolean) => void; [keepsTime]?: typeof after } = dial;
  connect[madeOn] = (c, local) => void (clients.add(new WeakRef(c)), local && localClients.add(c));
  connect[keepsTime] = after;

  return {
    id: identity.id,
    key: identity.key,
    get space() {
      return space;
    },
    join: async (s: string, relay: Relay) => {
      space = await ask<string>("join", s, relay);
    },
    adopt: async (roster: Uint8Array) => {
      const adopted = await ask<{ taken: boolean; space?: string }>("adopt", roster);
      space = adopted.space;
      return adopted.taken;
    },
    member: () => ask<boolean>("member"),
    create: async () => (space = await ask<string>("create")),
    scope: (signed?: boolean) => ask<number>("scope", signed),
    admit: (key: string, scope: number, rights?: Rights) => ask<void>("admit", key, scope, rights),
    revoke: (key: string, scope?: number) => ask<void>("revoke", key, scope),
    subject: (key: string, subject: string) => ask<void>("subject", key, subject),
    admin: (key: string, on?: boolean) => ask<void>("admin", key, on),
    owner: (key: string) => ask<void>("owner", key),
    relay: (key: string, url: string) => ask<void>("relay", key, url),
    members: () => ask<Member[]>("members"),
    usage: () => ask<{ held: number; memory: number }>("usage"),
    setCredential: async (c: string | Uint8Array) => {
      credential = c;
      credentialAt = Date.now();
      taken = false;
      const at = await ask<number | undefined>("credential", c, credentialAt);
      if (at !== undefined && credential === c) (credentialAt = at), (taken = true);
    },
    connect,
    client: (host = {}) => new Client({ after, ...host, connect }),
    local: (host = {}) => new Client({ after, ...host, connect, local: true }),
    close: () =>
      (closing ??= handledClose(async () => {
        const quit = (quitting = new AbortController());
        if (state !== "running" || !worker || failed) quit.abort();
        const spaceless = AbortSignal.abort();
        const delivered: Promise<void>[] = [];
        each((c) => delivered.push(c.close({ signal: space === undefined && !localClients.has(c) ? spaceless : quit.signal })));
        const settled = await Promise.allSettled(delivered);
        stopping = true;
        timers.clear();
        const w = worker;
        if (w && state === "running") await ask<void>("close").catch(() => {});
        unlisten();
        state = "closed";
        clearTimeout(restart);
        w?.terminate();
        worker = undefined;
        for (const breakOff of [...pipes.keys()]) breakOff();
        for (const port of ports.splice(0)) port.close();
        for (const a of answers.values()) a.reject(again.has(a.op) ? new Error("the device is closed") : new Uncertain("the device was closed as this was asked, which may or may not have been done"));
        answers.clear();
        const lost = settled.flatMap((r) => (r.status === "rejected" ? [r.reason as Error] : []));
        if (lost.length === 0) return;
        if (lost.every((e) => e instanceof Undelivered)) {
          const all = lost as Undelivered[];
          throw new Undelivered(all.reduce((n, e) => n + e.rows, 0), all.reduce((n, e) => n + e.cells, 0), all.reduce((n, e) => n + e.bytes, 0), true);
        }
        throw lost.find((e) => !(e instanceof Undelivered)) ?? lost[0];
      })),
  };
}
