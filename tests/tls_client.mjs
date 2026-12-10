import { execFileSync, spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createServer } from "node:tls";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const ZSPD = resolve("./build/zspd" + (process.platform === "win32" ? ".exe" : ""));
const key = `-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgoe5JfDV1RepBtCEe
L5ZQtY3djmVFay5+eqwLsahX2u2hRANCAAQ3KTRSKJJjvK7AE3p3oQMVaE0Dq5Sj
Ac5CevcrhvlI1cg4S7gpLWvYnvXjkwR5Jm7GXq3Zvcxjy8TC0pgATLJA
-----END PRIVATE KEY-----`;
const cert = `-----BEGIN CERTIFICATE-----
MIIBgTCCASegAwIBAgIUSB2Vy58HkZ5sb7FAHaFPhVMGBA4wCgYIKoZIzj0EAwIw
FTETMBEGA1UEAwwKcmVsYXkudGVzdDAgFw0yNjExMzAxMDM1MzNaGA8yMTI2MTEw
NjEwMzUzM1owFTETMBEGA1UEAwwKcmVsYXkudGVzdDBZMBMGByqGSM49AgEGCCqG
SM49AwEHA0IABDcpNFIokmO8rsATenehAxVoTQOrlKMBzkJ69yuG+UjVyDhLuCkt
a9ie9eOTBHkmbsZerdm9zGPLxMLSmABMskCjUzBRMB0GA1UdDgQWBBRfgl3iiXm5
+xQMPFX0uxNW4rbR1TAfBgNVHSMEGDAWgBRfgl3iiXm5+xQMPFX0uxNW4rbR1TAP
BgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIQD2d48iVvlcDDfhPDxg
6Z2eaV7ekbfoM8k8mDe9ZKDZJAIge9hZFvCWEXgyVQ3eKB0+Y1WBqi3v9GgGsMi0
st/u3FY=
-----END CERTIFICATE-----`;

const tmp = mkdtempSync(join(tmpdir(), "zsp-tls-"));
let failed = false;
try {
  for (const requestCert of [false, true]) {
    const what = requestCert ? "a TLS server that asks for a certificate" : "a TLS server";
    let said;
    const heard = new Promise((done) => (said = done));
    const refused = [];
    const server = createServer({ key, cert, minVersion: "TLSv1.3", requestCert, rejectUnauthorized: false }, (sock) => {
      let got = "";
      sock.on("data", (d) => {
        got += d.toString("latin1");
        if (got.includes("\r\n\r\n")) said(got.split("\r\n")[0]), sock.destroy();
      });
      sock.on("error", () => {});
    });
    const strangers = new Set(["ERR_SSL_HTTP_REQUEST", "ERR_SSL_WRONG_VERSION_NUMBER", "ERR_SSL_PACKET_LENGTH_TOO_LONG", "ECONNRESET"]);
    server.on("tlsClientError", (e) => {
      const code = e.code ?? e.message;
      refused.push(code);
      if (!strangers.has(code)) said(undefined);
    });
    await new Promise((done) => server.listen(0, "127.0.0.1", done));
    const dir = join(tmp, requestCert ? "asked" : "plain");
    execFileSync(ZSPD, ["create", dir]);
    execFileSync(ZSPD, ["relay", dir, "ab".repeat(32), `wss://127.0.0.1:${server.address().port}`]);
    const node = spawn(ZSPD, ["run", dir, "--listen=127.0.0.1:0", "--no-udp"], { stdio: "ignore" });
    let guard;
    const line = await Promise.race([heard, new Promise((done) => (guard = setTimeout(() => done(undefined), 600000)))]);
    clearTimeout(guard);
    node.kill();
    await new Promise((done) => (node.exitCode !== null ? done() : node.once("exit", done)));
    server.close();
    if (typeof line !== "string" || !line.startsWith("GET /")) {
      failed = true;
      console.log(`FAIL ${what} heard no request through zspd's TLS: refused with ${refused.join(", ") || "nothing said"}`);
    } else console.log(`ok   ${what} hears a WebSocket's request through zspd's TLS: ${line}`);
  }
} finally {
  rmSync(tmp, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
}
process.exit(failed ? 1 : 0);
