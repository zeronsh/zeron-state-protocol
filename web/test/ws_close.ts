import { connect, createServer, type AddressInfo, type Socket } from "node:net";
import { join } from "node:path";
import { delays } from "./control.ts";
import { cleanUp, cloud, node, procs, stopAll, TMP, zspd } from "./procs.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

async function closing(url: string, pid: number | undefined, code?: number): Promise<{ code: number; clean: boolean; ms: number; late: number; waited: number }> {
  const ws = new WebSocket(url);
  await new Promise<void>((done, fail) => {
    ws.onopen = () => done();
    ws.onerror = () => fail(new Error(`${url} could not be opened`));
  });
  const control = delays(pid);
  const t = performance.now();
  const closed = new Promise<{ code: number; clean: boolean; ms: number; late: number; waited: number }>((done) => {
    ws.onclose = (e) => done({ code: e.code, clean: e.wasClean, ms: performance.now() - t, ...control.stop() });
  });
  if (code === undefined) ws.close();
  else ws.close(code, "done");
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<never>((_, fail) => (timer = setTimeout(() => fail(new Error(`${url}: not closed in 30 s`)), 30000)));
  try {
    return await Promise.race([closed, late]);
  } finally {
    clearTimeout(timer);
    control.stop();
  }
}

async function check(what: string, url: string, pid: number | undefined): Promise<void> {
  for (const code of [1000, 4001, undefined]) {
    const r = await closing(url, pid, code);
    const want = code ?? 1005;
    if (!r.clean || r.code !== want || r.ms - r.late - r.waited > 2000)
      throw new Error(`${what}, closed with ${code ?? "no code"}: ${r.clean ? "cleanly" : "not cleanly"}, with ${r.code}, ${r.ms.toFixed(0)} ms on, a timer beside it ${r.late.toFixed(0)} ms late at worst and a thread answering ${r.waited.toFixed(0)} ms waiting for a core`);
    console.log(`ok   ${what}, closed with ${code ?? "no code"}, is answered with ${r.code} in ${r.ms.toFixed(1)} ms`);
  }
}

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
      while (got.length >= 2) {
        const n = got[1] & 0x7f;
        if (n > 125 || got.length < 2 + n) return;
        const [op, payload] = [got[0] & 15, got.subarray(2, 2 + n)];
        got = got.subarray(2 + n);
        if (op === 8) return void (clearTimeout(timer), sock.destroy(), done(new Uint8Array(payload)));
      }
    });
    sock.on("error", (e) => (clearTimeout(timer), fail(e)));
  });
}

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

async function failing(url: string, frame: Uint8Array): Promise<{ code: number | undefined; ended: boolean }> {
  const at = new URL(url.replace(/^ws/, "http"));
  return new Promise((done, fail) => {
    const sock = connect(Number(at.port), at.hostname);
    let got = Buffer.alloc(0), upgraded = false, code: number | undefined;
    const timer = setTimeout(() => (sock.destroy(), done({ code, ended: false })), 10000);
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
        sock.write(frame);
      }
      while (code === undefined && got.length >= 2) {
        const n = got[1] & 0x7f;
        if (n > 125 || got.length < 2 + n) return;
        if ((got[0] & 15) === 8) code = n >= 2 ? got.readUInt16BE(2) : 1005;
        got = got.subarray(2 + n);
      }
    });
    sock.on("end", () => (clearTimeout(timer), sock.destroy(), done({ code, ended: true })));
    sock.on("error", (e) => (clearTimeout(timer), fail(e)));
  });
}

function frame(head: number, payload: Uint8Array, length?: number): Uint8Array {
  const n = length ?? payload.length;
  const len = n < 126 ? [0x80 | n] : n < 65536 ? [0x80 | 126, n >> 8, n & 255] : [0x80 | 127, 0, 0, 0, 0, (n >>> 24) & 255, (n >>> 16) & 255, (n >>> 8) & 255, n & 255];
  const mask = [0x12, 0x34, 0x56, 0x78];
  return new Uint8Array([head, ...len, ...mask, ...payload.map((b, i) => b ^ mask[i % 4])]);
}

async function checkFailing(what: string, url: string, open: boolean): Promise<void> {
  const text = (s: string) => new TextEncoder().encode(s);
  const cases: [string, Uint8Array, number][] = [
    ["an opcode never negotiated", frame(0x83, new Uint8Array()), 1002],
    ["a reserved bit", frame(0xc2, new Uint8Array(4)), 1002],
    ["a ping in pieces", frame(0x09, new Uint8Array(1)), 1002],
    ["a ping too long for a control frame", frame(0x89, new Uint8Array(126)), 1002],
    ["a continuation of nothing", frame(0x80, new Uint8Array(4)), 1002],
    ["text in pieces", frame(0x01, text("pi")), 1002],
    ["text that is not UTF-8", frame(0x81, new Uint8Array([0x70, 0xff, 0x6e])), 1007],
    ["text that is not a ping", frame(0x81, text("hello")), 1003],
    ["a Close whose reason is not UTF-8", frame(0x88, new Uint8Array([0x03, 0xe8, 0x6f, 0xff, 0x6b])), 1007],
    ["a frame not masked", new Uint8Array([0x82, 0x03, 1, 2, 3]), 1002],
    open ? ["a message too big, by its head", frame(0x82, new Uint8Array(), 9 << 20), 1009] : ["a handshake too big", frame(0x82, new Uint8Array(200)), 1009],
    ["a message too big, with a reserved bit", frame(0xc2, new Uint8Array(), open ? 9 << 20 : 200), 1002],
    ["a message too big, not masked", new Uint8Array([0x82, 127, 0, 0, 0, 0, 0, 0x90, 0, 0]), 1002],
    ["a length with its most significant bit set", new Uint8Array([0x82, 0x80 | 127, 0x80, 0, 0, 0, 0, 0, 0, 1, 1, 2, 3, 4]), 1002],
  ];
  for (const [name, f, want] of cases) {
    const r = await failing(url, f);
    if (r.code !== want || !r.ended) throw new Error(`${what}, sent ${name}: answered with ${r.code ?? "no Close"}, not ${want}, and ${r.ended ? "ended" : "not ended in 10 s"}`);
  }
  console.log(`ok   ${what} fails each of ${cases.length} frames it cannot take with a Close that says why, then ends`);
}

async function checkDialled(): Promise<void> {
  let answered: (r: { code: number | undefined; ended: boolean }) => void = () => {};
  const result = new Promise<{ code: number | undefined; ended: boolean }>((done) => (answered = done));
  let again: () => void = () => {};
  const dialledAgain = new Promise<void>((done) => (again = done));
  const held: Socket[] = [];
  let connections = 0, failedAt = 0;
  const server = createServer({ allowHalfOpen: true }, (sock) => {
    held.push(sock);
    sock.on("error", () => {});
    if (++connections > 1) return void again();
    let got = Buffer.alloc(0), upgraded = false, code: number | undefined;
    const timer = setTimeout(() => answered({ code, ended: false }), 10000);
    sock.on("data", (d: Buffer) => {
      got = Buffer.concat([got, d]);
      if (!upgraded) {
        const end = got.indexOf("\r\n\r\n");
        if (end < 0) return;
        upgraded = true;
        got = got.subarray(end + 4);
        const mask = [9, 8, 7, 6];
        sock.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n");
        sock.write(Buffer.from([0x82, 0x80 | 3, ...mask, 1 ^ 9, 2 ^ 8, 3 ^ 7]));
      }
      while (code === undefined && got.length >= 6) {
        let n = got[1] & 0x7f, at = 2;
        if (n === 126) (n = got.readUInt16BE(2)), (at = 4);
        if (got.length < at + 4 + n) return;
        const mask = got.subarray(at, at + 4), payload = Buffer.from(got.subarray(at + 4, at + 4 + n).map((b, i) => b ^ mask[i % 4]));
        if ((got[0] & 15) === 8) (code = n >= 2 ? payload.readUInt16BE(0) : 1005), (failedAt = performance.now());
        got = got.subarray(at + 4 + n);
      }
    });
    sock.on("end", () => (clearTimeout(timer), answered({ code, ended: true })));
  });
  await new Promise<void>((done) => server.listen(0, "127.0.0.1", done));
  const port = (server.address() as AddressInfo).port;
  const dir = join(TMP, "ws-dialled");
  zspd("create", dir);
  zspd("relay", dir, "ab".repeat(32), `ws://127.0.0.1:${port}`);
  const starting = node("run", dir);
  const control = delays(procs.at(-1)?.pid);
  await starting;
  const r = await result;
  const soon = await Promise.race([dialledAgain.then(() => performance.now() - failedAt), new Promise<number>((done) => setTimeout(() => done(-1), 10000))]);
  const { late, waited } = control.stop();
  for (const sock of held) sock.destroy();
  server.close();
  if (r.code !== 1002 || !r.ended) throw new Error(`zspd, sent a masked frame by the relay it dialled: answered with ${r.code ?? "no Close"}, not 1002, and ${r.ended ? "ended" : "not ended in 10 s"}`);
  if (soon < 0 || soon - late - waited > 1500) throw new Error(`zspd dialled the relay again ${soon < 0 ? "not in 10 s" : `${soon.toFixed(0)} ms`} after it failed the connection, a timer beside it ${late.toFixed(0)} ms late at worst and a thread of zspd ${waited.toFixed(0)} ms waiting for a core, the relay not having hung up: not at once`);
  console.log(`ok   zspd fails a connection it dialled whose relay masks what it says with a Close of 1002, ends it, and dials again ${soon.toFixed(0)} ms on`);
}

let failed = false;
try {
  const relay = await cloud();
  await check("a WebSocket to the relay", `${relay.url}/${"ab".repeat(32)}`, relay.p.pid);
  const dir = join(TMP, "ws-close");
  const space = zspd("create", dir);
  const device = await node("run", dir);
  await check("a local client's WebSocket to zspd", `${device.url}/`, device.p.pid);
  await check("a peer's WebSocket to zspd", `${device.url}/${space}`, device.p.pid);
  await checkCodes("a local client's WebSocket to zspd", `${device.url}/`);
  await checkCodes("a peer's WebSocket to zspd", `${device.url}/${space}`);
  await checkFailing("a local client's WebSocket to zspd", `${device.url}/`, true);
  await checkFailing("a peer's WebSocket to zspd", `${device.url}/${space}`, false);
  await checkDialled();
} catch (e) {
  failed = true;
  console.log(`FAIL ${e instanceof Error ? e.message : e}`);
} finally {
  await stopAll();
}
if (!failed) await cleanUp();
process.exit(failed ? 1 : 0);
