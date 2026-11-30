// A WebSocket a client closes is closed cleanly, and at once: answered with a close of its own, as RFC 6455 has it
// (5.5.1), by the relay's Durable Object under workerd and by zspd, whether a peer's or a local client's. Unanswered, a
// browser holds the socket until it gives up waiting, ten seconds in Chrome, and sees it closed as broken.
// `node test/ws_close.ts`; needs build/zspd and relay/src/relay.wasm.

import { connect } from "node:net";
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

// A Close said in a raw frame, as a browser never would: with a code that may not be said, or a lone byte. What it is
// answered with, its payload. A strict client, answered with any such code, fails the connection with 1002.
async function rawClose(url: string, body: Uint8Array): Promise<Uint8Array> {
  const at = new URL(url.replace(/^ws/, "http"));
  return new Promise((done, fail) => {
    const sock = connect(Number(at.port), at.hostname);
    let got = Buffer.alloc(0), upgraded = false;
    const timer = setTimeout(() => (sock.destroy(), fail(new Error(`${url}: no Close in answer in 10 s`))), 10000);
    sock.on("connect", () =>
      sock.write(`GET ${at.pathname} HTTP/1.1\r\nHost: ${at.host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n`),
    );
    sock.on("data", (d: Buffer) => {
      got = Buffer.concat([got, d]);
      if (!upgraded) {
        const end = got.indexOf("\r\n\r\n");
        if (end < 0) return;
        if (!/^HTTP\/1\.1 101/.test(got.toString("latin1"))) return void (clearTimeout(timer), sock.destroy(), fail(new Error(`${url}: not upgraded`)));
        upgraded = true;
        got = got.subarray(end + 4);
        const mask = new Uint8Array([0x12, 0x34, 0x56, 0x78]);
        sock.write(Buffer.from([0x88, 0x80 | body.length, ...mask, ...body.map((b, i) => b ^ mask[i % 4])]));
      }
      // Frames until a Close, whatever comes before it.
      while (got.length >= 2) {
        const n = got[1] & 0x7f; // what is answered is short, and unmasked
        if (n > 125 || got.length < 2 + n) return;
        const [op, payload] = [got[0] & 15, got.subarray(2, 2 + n)];
        got = got.subarray(2 + n);
        if (op === 8) return void (clearTimeout(timer), sock.destroy(), done(new Uint8Array(payload)));
      }
    });
    sock.on("error", (e) => (clearTimeout(timer), fail(e)));
  });
}

// Answered with the code it gave only where that may be said in a Close (RFC 6455 7.4.1): else with no code.
async function checkCodes(what: string, url: string): Promise<void> {
  const code = (c: number) => new Uint8Array([c >> 8, c & 255]);
  const cases: [string, Uint8Array, boolean][] = [
    ...[1000, 1001, 1003, 1007, 1011, 1014, 3000, 4999].map((c): [string, Uint8Array, boolean] => [String(c), code(c), true]),
    ...[1005, 1006, 1015, 999, 0, 1004, 1016, 2999, 5000, 65535].map((c): [string, Uint8Array, boolean] => [String(c), code(c), false]),
    ["a lone byte", new Uint8Array([3]), false],
    ["1000 and a reason", new Uint8Array([...code(1000), ...new TextEncoder().encode("done")]), true],
  ];
  for (const [name, body, echoed] of cases) {
    const answer = await rawClose(url, body);
    const want = echoed ? body.subarray(0, 2) : new Uint8Array();
    if (answer.length !== want.length || answer.some((b, i) => b !== want[i]))
      throw new Error(`${what}, sent a Close with ${name}, answered with [${[...answer]}], not [${[...want]}]`);
  }
  console.log(`ok   ${what} gives again in its Close only a code that may be said, of ${cases.length}`);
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
  await checkCodes("a local client's WebSocket to zspd", `${device.url}/`);
  await checkCodes("a peer's WebSocket to zspd", `${device.url}/${space}`);
} catch (e) {
  failed = true;
  console.log(`FAIL ${e instanceof Error ? e.message : e}`);
} finally {
  await stopAll();
}
if (!failed) await cleanUp();
process.exit(failed ? 1 : 0);
