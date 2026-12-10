import assert from "node:assert/strict";
import { MemoryVolume } from "../src/volume.ts";
import { loadModule } from "../src/wasm.ts";
import { Node } from "../src/node.ts";
import { ticker } from "./control.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const module = await loadModule();
let failed = 0;
async function test(f: () => Promise<void>): Promise<void> {
  try {
    await f();
  } catch (e) {
    failed++;
    console.log(`FAIL ${e instanceof Error ? e.message : e}`);
  }
}
const sleep = (ms: number) => new Promise((done) => setTimeout(done, ms));

interface Seen {
  made: number;
  cutShort: number;
  dials: number[];
  ends: (number | undefined)[];
}
function sockets(how: "refused" | "silent", latency: number): { Socket: typeof WebSocket; seen: Seen } {
  const seen: Seen = { made: 0, cutShort: 0, dials: [], ends: [] };
  class Socket extends EventTarget {
    readyState = 0;
    binaryType = "arraybuffer";
    bufferedAmount = 0;
    onopen: ((e: Event) => void) | null = null;
    onclose: ((e: Event) => void) | null = null;
    onerror: ((e: Event) => void) | null = null;
    onmessage: ((e: MessageEvent) => void) | null = null;
    #at: number;
    constructor(_url: string) {
      super();
      seen.made++;
      this.#at = seen.dials.push(performance.now()) - 1;
      setTimeout(() => {
        if (this.readyState !== 0) return;
        if (how === "refused") (this.readyState = 3), (seen.ends[this.#at] = performance.now()), this.onclose?.(new Event("close"));
        else (this.readyState = 1), this.onopen?.(new Event("open"));
      }, latency);
    }
    send(): void {}
    close(): void {
      if (this.readyState === 0) seen.cutShort++;
      seen.ends[this.#at] ??= performance.now();
      this.readyState = 3;
    }
  }
  return { Socket: Socket as unknown as typeof WebSocket, seen };
}

function unspaced(seen: Seen, changed: number[], late: number): string[] {
  const wrong: string[] = [];
  for (let k = 0; k + 1 < seen.dials.length; k++) {
    const dialled = seen.dials[k], next = seen.dials[k + 1], ended = seen.ends[k];
    if (ended === undefined || ended > next) {
      wrong.push(`dial ${k + 2} made while dial ${k + 1} was still open`);
      continue;
    }
    const wait = 200 * 2 ** Math.min(k, 8);
    if (next - ended >= wait) continue;
    const given = changed.some((at) => at > dialled && at <= next);
    if (given && next - dialled + late >= 1000) continue;
    wrong.push(
      `dial ${k + 2} made ${(next - ended).toFixed(0)} ms after dial ${k + 1} ended, its wait ${wait} ms` +
        (given ? `, and ${(next - dialled).toFixed(0)} ms after dial ${k + 1} was made, for a credential given between, a timer beside it ${late.toFixed(0)} ms late at worst` : ""),
    );
  }
  return wrong;
}

async function device(Socket: typeof WebSocket): Promise<Node> {
  const node = await Node.open({ volume: new MemoryVolume(), module, WebSocket: Socket, credential: "first", log: () => {} });
  node.create();
  node.relay("11".repeat(32), "ws://relay.test");
  return node;
}

await test(async () => {
  const { Socket, seen } = sockets("refused", 0);
  const node = await device(Socket);
  for (let i = 0; i < 100 && seen.made < 3; i++) await sleep(20);
  const before = seen.made;
  for (let i = 0; i < 10; i++) node.setCredential("first"), await sleep(20);
  const dialled = seen.made - before;
  const wrong = unspaced(seen, [], 0);
  assert.deepEqual(wrong, [], `the same credential given 10 times dialled past a refusing relay's backoff`);
  await node.close();
  console.log(`ok   the same credential given 10 times in 200 ms, its relay refusing it, dials ${dialled} more times`);
});

await test(async () => {
  const { Socket, seen } = sockets("silent", 80);
  const node = await device(Socket);
  const control = ticker();
  await sleep(200);
  const before = seen.made;
  const changed: number[] = [];
  for (let i = 0; i < 25; i++) changed.push(performance.now()), node.setCredential(`changed ${i}`), await sleep(40);
  const dialled = seen.made - before;
  const wrong = unspaced(seen, changed, control.stop());
  assert.equal(seen.cutShort, 0, `${seen.cutShort} of ${seen.made} dials cut short as the credential changed`);
  assert.deepEqual(wrong, [], `a credential changed 25 times, its relay slow to answer, dialled out of turn`);
  await node.close();
  console.log(`ok   a credential changed every 40 ms, its relay slow to answer, dials ${dialled} more times and cuts short none`);
});

await test(async () => {
  const { Socket, seen } = sockets("refused", 0);
  const node = await device(Socket);
  const control = ticker();
  for (const t = performance.now(); seen.made < 3 && performance.now() - t < 20000; ) await sleep(20);
  const before = seen.made;
  const changed: number[] = [];
  for (let i = 0; i < 10; i++) changed.push(performance.now()), node.setCredential(`another ${i}`), await sleep(20);
  const dialled = seen.made - before;
  const last = changed[changed.length - 1];
  for (const t = performance.now(); !seen.dials.some((at) => at > last) && performance.now() - t < 20000; ) await sleep(20);
  const wrong = unspaced(seen, changed, control.stop());
  assert(seen.dials.some((at) => at > last), "not dialled in 20 s after the credential last changed");
  assert.deepEqual(wrong, [], `a credential changed 10 times dialled past a refusing relay's backoff and a second after the dial before`);
  await node.close();
  console.log(`ok   a credential changed 10 times in 200 ms, its relay refusing it, dials ${dialled} more times, then once ${(seen.dials[before] - seen.dials[before - 1]).toFixed(0)} ms after the dial before`);
});
await test(async () => {
  const { Socket, seen } = sockets("refused", 0);
  const node = await device(Socket);
  for (const t = performance.now(); seen.ends[4] === undefined && performance.now() - t < 20000; ) await sleep(20);
  const refused = seen.ends[4];
  assert(refused !== undefined, "not refused a fifth time in 20 s");
  while (performance.now() - refused < 1200) await sleep(20);
  for (let i = 0; i < 10; i++) node.setCredential("first"), await sleep(20);
  await sleep(500);
  const wrong = unspaced(seen, [], 0);
  assert.deepEqual(wrong, [], `the same credential given 10 times, ${(performance.now() - refused).toFixed(0)} ms into a wait of 3 s or more, dialled past it`);
  await node.close();
  console.log(`ok   the same credential given 10 times well into a long wait after refusals dials ${seen.made - 5} times, as its wait allows`);
});

await test(async () => {
  const { Socket, seen } = sockets("refused", 300);
  const node = await device(Socket);
  for (let i = 0; i < 3000 && seen.made < 5; i++) await sleep(5);
  assert.equal(seen.made, 5, "not dialled a fifth time in 15 s");
  const control = ticker();
  const dialled = performance.now();
  node.setCredential("another");
  const before = seen.made;
  for (; seen.made === before && performance.now() - dialled < 15000; ) await sleep(5);
  const took = performance.now() - dialled;
  const late = control.stop();
  assert(seen.made > before && took - late < 2000, `a credential changed as a dial was on its way, refused after, was dialled for ${seen.made > before ? `${took.toFixed(0)} ms` : "not in 15 s"} on (timer ${late.toFixed(0)} ms late)`);
  await node.close();
  console.log(`ok   a credential changed as a dial is on its way, refused after, is dialled for ${took.toFixed(0)} ms on`);
});

await test(async () => {
  const { Socket, seen } = sockets("refused", 0);
  const node = await device(Socket);
  for (let i = 0; i < 100 && seen.made < 3; i++) await sleep(20);
  const real = Date.now;
  Date.now = () => real() - 300000;
  try {
    const before = seen.made;
    node.setCredential("good");
    for (let i = 0; i < 100 && seen.made === before; i++) await sleep(20);
    assert(seen.made > before, "the clock set back, a credential given was not dialled for in 2 s");
  } finally {
    Date.now = real;
  }
  await node.close();
  console.log("ok   a credential given as the clock is set back five minutes is dialled for at once");
});
process.exit(failed ? 1 : 0);
