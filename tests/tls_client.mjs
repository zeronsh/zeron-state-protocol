// zspd's own TLS client (pipe/tls.odin), dialling a relay over wss:// as a device does where only port 443 gets through,
// to Node's TLS server: as it is, and as one that asks for a certificate, as nginx's ssl_verify_client optional or an edge
// with optional mutual TLS does. The client has none, and must say so before its Finished (RFC 8446 4.4.2), or such a
// server aborts. What is said through it is the WebSocket's request. Needs build/zspd: run by ./x test.
import { execFileSync, spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createServer } from "node:tls";

const ZSPD = resolve("./build/zspd" + (process.platform === "win32" ? ".exe" : ""));
// A key and a certificate of the test's own, which the client does not judge: the Noise channel within is what is relied on.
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
    server.on("tlsClientError", (e) => refused.push(e.code ?? e.message));
    await new Promise((done) => server.listen(0, "127.0.0.1", done));
    const dir = join(tmp, requestCert ? "asked" : "plain");
    execFileSync(ZSPD, ["create", dir]);
    execFileSync(ZSPD, ["relay", dir, "ab".repeat(32), `wss://127.0.0.1:${server.address().port}`]);
    const node = spawn(ZSPD, ["run", dir, "--listen=127.0.0.1:0", "--no-udp"], { stdio: "ignore" });
    const line = await Promise.race([heard, new Promise((done) => setTimeout(() => done(undefined), 10000))]);
    node.kill();
    await new Promise((done) => (node.exitCode !== null ? done() : node.once("exit", done)));
    server.close();
    if (typeof line !== "string" || !line.startsWith("GET /")) {
      failed = true;
      console.log(`FAIL ${what} heard no request through zspd's TLS in 10 s: refused with ${refused.join(", ") || "nothing said"}`);
    } else console.log(`ok   ${what} hears a WebSocket's request through zspd's TLS: ${line}`);
  }
} finally {
  rmSync(tmp, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
}
process.exit(failed ? 1 : 0);
