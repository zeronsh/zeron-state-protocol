// A web device's credential, given again and again, as every tab that opens the device gives its own, and changed as
// often as anyone likes: it dials a relay no more for it than a dialler's wait allows, and cuts short nothing it dialled.
// With a WebSocket of the test's own, which a relay is behind or not, as it says. `node test/credential.ts`

import assert from "node:assert/strict";
import { MemoryVolume } from "../src/volume.ts";
import { loadModule } from "../src/wasm.ts";
import { Node } from "../src/node.ts";

// `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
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

// Every socket the device opens, and what came of it: refused `latency` ms on, as by nothing listening, or open then and
// silent, as a relay that answers nothing yet; and whether the device closed it before it was open.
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

// The same credential given again and again, ten times in 200 ms, by a device whose relay refuses it: no more dials than
// its waits allow, and the first of them was 200 ms or more after the first refusal.
await test(async () => {
  const { Socket, seen } = sockets("refused", 0);
  const node = await device(Socket);
  for (let i = 0; i < 100 && seen.made < 3; i++) await sleep(20); // refused twice, and waiting longer each time
  const before = seen.made;
  for (let i = 0; i < 10; i++) node.setCredential("first"), await sleep(20);
  const dialled = seen.made - before;
  assert(dialled <= 1, `the same credential given 10 times in 200 ms dialled ${dialled} times`);
  await node.close();
  console.log(`ok   the same credential given 10 times in 200 ms, its relay refusing it, dials ${dialled} more times`);
});

// Changed every 40 ms, its relay taking 80 ms to answer a dial: nothing dialled is cut short to dial again, and it is
// dialled no more than once a second for it.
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

// Changed ten times in 200 ms, its relay refusing every dial: dialled again a second after it was last, at the soonest.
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
// The same credential given again, well into a wait longer than two seconds after refusals, and more than a second after
// the last dial: still nothing, the wait being for a credential that has not changed. (Within a second of the last dial,
// as above, a credential changed would not be dialled for either: this is what tells the same from another.)
await test(async () => {
  const { Socket, seen } = sockets("refused", 0);
  const node = await device(Socket);
  for (let i = 0; i < 300 && seen.made < 5; i++) await sleep(20); // refused five times: the wait now 3.2 s or more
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

// Changed while a dial is still on its way, its relay refusing slowly, as a machine that tries a refused connection
// again before it gives up does: that dial, refused once the credential changed, failed presenting nothing, and the
// device dials again with the new one a second after it last dialled, as it would had the change come a moment before
// or after, not once its wait after four refusals, 3.2 s or more, is up.
await test(async () => {
  const { Socket, seen } = sockets("refused", 300);
  const node = await device(Socket);
  for (let i = 0; i < 3000 && seen.made < 5; i++) await sleep(5); // refused four times, the fifth on its way
  assert.equal(seen.made, 5, "not dialled a fifth time in 15 s");
  const dialled = performance.now();
  node.setCredential("another");
  const before = seen.made;
  for (let i = 0; i < 400 && seen.made === before; i++) await sleep(5);
  const took = performance.now() - dialled;
  assert(seen.made > before && took < 2000, `a credential changed as a dial was on its way, refused after, was dialled for ${seen.made > before ? `${took.toFixed(0)} ms` : "not in 2 s"} on`);
  await node.close();
  console.log(`ok   a credential changed as a dial is on its way, refused after, is dialled for ${took.toFixed(0)} ms on`);
});

// The clock set back five minutes, as a machine's may be, while the device waits to dial a relay that refused it: another
// credential is dialled for soon all the same, by a clock that only goes forward, not five minutes on.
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
