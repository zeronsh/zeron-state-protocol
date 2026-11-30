// A WebSocket a client closes is closed cleanly, and at once: answered with a close of its own, as RFC 6455 has it
// (5.5.1), by the relay's Durable Object under workerd and by zspd, whether a peer's or a local client's. Unanswered, a
// browser holds the socket until it gives up waiting, ten seconds in Chrome, and sees it closed as broken.
// `node test/ws_close.ts`; needs build/zspd and relay/src/relay.wasm.

import { join } from "node:path";
import { cleanUp, cloud, node, stopAll, TMP, zspd } from "./procs.ts";

// `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

// Opens a WebSocket to `url` and closes it with `code`, or with none: how it was closed, and how long after.
async function closing(url: string, code?: number): Promise<{ code: number; clean: boolean; ms: number }> {
  const ws = new WebSocket(url);
  await new Promise<void>((done, fail) => {
    ws.onopen = () => done();
    ws.onerror = () => fail(new Error(`${url} could not be opened`));
  });
  const t = performance.now();
  const closed = new Promise<{ code: number; clean: boolean; ms: number }>((done) => {
    ws.onclose = (e) => done({ code: e.code, clean: e.wasClean, ms: performance.now() - t });
  });
  if (code === undefined) ws.close();
  else ws.close(code, "done");
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<never>((_, fail) => (timer = setTimeout(() => fail(new Error(`${url}: not closed in 30 s`)), 30000)));
  try {
    return await Promise.race([closed, late]);
  } finally {
    clearTimeout(timer);
  }
}

// Closed cleanly, with the code it was closed with, or none (1005), and in less time than any waiting for a close
// unanswered, which is seconds: a round trip here is a millisecond or so.
async function check(what: string, url: string): Promise<void> {
  for (const code of [1000, 4001, undefined]) {
    const r = await closing(url, code);
    const want = code ?? 1005;
    if (!r.clean || r.code !== want || r.ms > 2000)
      throw new Error(`${what}, closed with ${code ?? "no code"}: ${r.clean ? "cleanly" : "not cleanly"}, with ${r.code}, ${r.ms.toFixed(0)} ms on`);
    console.log(`ok   ${what}, closed with ${code ?? "no code"}, is answered with ${r.code} in ${r.ms.toFixed(1)} ms`);
  }
}

let failed = false;
try {
  const relay = await cloud();
  await check("a WebSocket to the relay", `${relay.url}/${"ab".repeat(32)}`);
  const dir = join(TMP, "ws-close");
  const space = zspd("create", dir);
  const device = await node("run", dir);
  await check("a local client's WebSocket to zspd", `${device.url}/`);
  await check("a peer's WebSocket to zspd", `${device.url}/${space}`);
} catch (e) {
  failed = true;
  console.log(`FAIL ${e instanceof Error ? e.message : e}`);
} finally {
  await stopAll();
}
if (!failed) await cleanUp();
process.exit(failed ? 1 : 0);
