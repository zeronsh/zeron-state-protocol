import { readdirSync, readFileSync } from "node:fs";

const realSet = globalThis.setTimeout;
const realClear = globalThis.clearTimeout;

export function ticker(step = 10): { stop(): number } {
  let worst = 0;
  let stopped = false;
  let expected = performance.now() + step;
  let timer: ReturnType<typeof setTimeout> | undefined;

  const arm = () => {
    timer = realSet(() => {
      if (stopped) return;
      const now = performance.now();
      const late = now - expected;
      if (late > worst) worst = late;
      expected = now + step;
      arm();
    }, step);
    if (typeof timer === "object" && timer !== null && "unref" in timer && typeof timer.unref === "function") {
      timer.unref();
    }
  };
  arm();

  return {
    stop(): number {
      if (stopped) return worst;
      stopped = true;
      if (timer !== undefined) realClear(timer);
      const late = performance.now() - expected;
      if (late > worst) worst = late;
      return worst;
    },
  };
}

function family(pid: number): number[] {
  const all = [pid];
  for (let i = 0; i < all.length; i++) {
    try {
      for (const tid of readdirSync(`/proc/${all[i]}/task`)) {
        for (const child of readFileSync(`/proc/${all[i]}/task/${tid}/children`, "utf8").split(" ")) if (child.trim()) all.push(Number(child));
      }
    } catch {}
  }
  return all;
}

function coreWaits(pids: number[]): Map<string, number> {
  const waited = new Map<string, number>();
  for (const pid of pids.flatMap(family)) {
    try {
      for (const tid of readdirSync(`/proc/${pid}/task`)) {
        const ns = Number(readFileSync(`/proc/${pid}/task/${tid}/schedstat`, "utf8").split(" ")[1]);
        if (Number.isFinite(ns)) waited.set(tid, ns / 1e6);
      }
    } catch {}
  }
  return waited;
}

export function delays(...pids: (number | undefined)[]): { stop(): { late: number; waited: number; both: number } } {
  const ids = pids.filter((p): p is number => p !== undefined);
  const before = coreWaits(ids);
  const control = ticker();
  let done: { late: number; waited: number; both: number } | undefined;
  return {
    stop() {
      if (done) return done;
      const late = control.stop();
      let waited = 0;
      for (const [tid, ms] of coreWaits(ids)) waited = Math.max(waited, ms - (before.get(tid) ?? 0));
      return (done = { late, waited, both: late + waited });
    },
  };
}
