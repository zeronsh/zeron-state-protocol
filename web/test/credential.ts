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
}
function sockets(how: "refused" | "silent", latency: number): { Socket: typeof WebSocket; seen: Seen } {
  const seen: Seen = { made: 0, cutShort: 0 };
  class Socket extends EventTarget {
    readyState = 0;
    binaryType = "arraybuffer";
    bufferedAmount = 0;
    onopen: ((e: Event) => void) | null = null;
    onclose: ((e: Event) => void) | null = null;
    onerror: ((e: Event) => void) | null = null;
    onmessage: ((e: MessageEvent) => void) | null = null;
    constructor(_url: string) {
      super();
      seen.made++;
      setTimeout(() => {
        if (this.readyState !== 0) return;
        if (how === "refused") (this.readyState = 3), this.onclose?.(new Event("close"));
        else (this.readyState = 1), this.onopen?.(new Event("open"));
      }, latency);
    }
    send(): void {}
    close(): void {
      if (this.readyState === 0) seen.cutShort++;
      this.readyState = 3;
    }
  }
  return { Socket: Socket as unknown as typeof WebSocket, seen };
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
  assert(dialled <= 1, `the same credential given 10 times in 200 ms dialled ${dialled} times`);
  await node.close();
  console.log(`ok   the same credential given 10 times in 200 ms, its relay refusing it, dials ${dialled} more times`);
});

await test(async () => {
  const { Socket, seen } = sockets("silent", 80);
  const node = await device(Socket);
  await sleep(200);
  const before = seen.made;
  for (let i = 0; i < 25; i++) node.setCredential(`changed ${i}`), await sleep(40);
  const dialled = seen.made - before;
  assert.equal(seen.cutShort, 0, `${seen.cutShort} of ${seen.made} dials cut short as the credential changed`);
  assert(dialled <= 1, `a credential changed 25 times in a second dialled ${dialled} times`);
  await node.close();
  console.log(`ok   a credential changed every 40 ms, its relay slow to answer, dials ${dialled} more times and cuts short none`);
});

await test(async () => {
  const { Socket, seen } = sockets("refused", 0);
  const node = await device(Socket);
  for (let i = 0; i < 100 && seen.made < 3; i++) await sleep(20);
  const before = seen.made;
  for (let i = 0; i < 10; i++) node.setCredential(`another ${i}`), await sleep(20);
  const dialled = seen.made - before;
  assert(dialled <= 1, `a credential changed 10 times in 200 ms dialled ${dialled} times`);
  await node.close();
  console.log(`ok   a credential changed 10 times in 200 ms, its relay refusing it, dials ${dialled} more times`);
});
await test(async () => {
  const { Socket, seen } = sockets("refused", 0);
  const node = await device(Socket);
  for (let i = 0; i < 300 && seen.made < 5; i++) await sleep(20);
  const last = performance.now();
  const before = seen.made;
  await sleep(1200);
  for (let i = 0; i < 10; i++) node.setCredential("first"), await sleep(20);
  await sleep(500);
  const dialled = seen.made - before;
  assert.equal(dialled, 0, `the same credential given 10 times, ${(performance.now() - last).toFixed(0)} ms into a wait of 3 s or more, dialled ${dialled} times`);
  await node.close();
  console.log("ok   the same credential given 10 times well into a long wait after refusals dials nothing");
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
