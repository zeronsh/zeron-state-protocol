export type After = (ms: number, f: () => void) => () => void;

const SCRIPT = "const t=new Map();onmessage=(e)=>{const[i,m]=e.data;if(e.data.length<2){clearTimeout(t.get(i));t.delete(i)}else t.set(i,setTimeout(()=>{t.delete(i);postMessage(i)},m))};postMessage(0)";

function delay(ms: number): number {
  return Math.max(0, Number(ms) | 0);
}

interface Pending {
  f: () => void;
  due: number;
  page?: ReturnType<typeof setTimeout>;
}

let worker: Worker | undefined;
let started = false;
let url = "";
let broken = false;
let users = 0;
let next = 0;
const pending = new Map<number, Pending>();

function inPage(): boolean {
  return (
    typeof window !== "undefined" &&
    typeof document !== "undefined" &&
    typeof Worker === "function" &&
    typeof Blob === "function" &&
    typeof URL !== "undefined" &&
    typeof URL.createObjectURL === "function"
  );
}

export function pageTimers(): { after: After; release: () => void } | undefined {
  if (!inPage()) return undefined;
  users++;
  let released = false;
  return {
    after,
    release: () => {
      if (released) return;
      released = true;
      users--;
      stopIfIdle();
    },
  };
}

function after(given: number, f: () => void): () => void {
  const ms = delay(given);
  const id = ++next;
  const p: Pending = { f, due: performance.now() + ms };
  pending.set(id, p);
  const w = start();
  if (!w) p.page = setTimeout(() => fire(id), ms);
  else if (started) w.postMessage([id, ms]);
  return () => {
    const was = pending.get(id);
    if (!was) return;
    pending.delete(id);
    if (was.page !== undefined) clearTimeout(was.page);
    else if (started) worker?.postMessage([id]);
    stopIfIdle();
  };
}

function fire(id: number): void {
  const p = pending.get(id);
  if (!p) return;
  pending.delete(id);
  stopIfIdle();
  p.f();
}

function start(): Worker | undefined {
  if (worker || broken) return worker;
  try {
    url = URL.createObjectURL(new Blob([SCRIPT], { type: "text/javascript" }));
    const w = new Worker(url, { name: "zsp timers" });
    w.onmessage = (e: MessageEvent<number>) => {
      if (w !== worker) return;
      if (e.data !== 0) return fire(e.data);
      started = true;
      const now = performance.now();
      for (const [id, p] of unkept()) w.postMessage([id, Math.max(0, Math.ceil(p.due - now))]);
    };
    w.onerror = (e) => {
      e.preventDefault();
      if (w === worker) fallBack();
    };
    worker = w;
  } catch {
    if (url) URL.revokeObjectURL(url);
    url = "";
    broken = true;
  }
  return worker;
}

function fallBack(): void {
  broken = true;
  stop();
  const now = performance.now();
  for (const [id, p] of unkept()) p.page = setTimeout(() => fire(id), Math.max(0, Math.ceil(p.due - now)));
}

function unkept(): [number, Pending][] {
  return [...pending].filter(([, p]) => p.page === undefined).sort((a, b) => a[1].due - b[1].due);
}

function stopIfIdle(): void {
  if (users === 0 && pending.size === 0) stop();
}

function stop(): void {
  worker?.terminate();
  worker = undefined;
  started = false;
  if (url) URL.revokeObjectURL(url);
  url = "";
}

export function timerInternals(): { worker: boolean; broken: boolean; users: number; pending: number } {
  return { worker: worker !== undefined, broken, users, pending: pending.size };
}
