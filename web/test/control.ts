// What a test times is timed beside this: a timer set again and again, `step` ms at a time, keeping how much later than
// asked it went off at worst. A machine busy with much else, as CI's runners are, makes this late as it makes what is
// timed late; what that takes beyond this worst lateness is its own.
//
// Captured at module load so tests that replace globalThis.setTimeout do not disturb the control.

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
