import { execFileSync, spawn, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createConnection, createServer as createTcpServer } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createServer } from "node:tls";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const ZSPD = resolve("./build/zspd" + (process.platform === "win32" ? ".exe" : ""));
const BUILD = resolve("./build");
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

const AES = 0x1301;
const CHACHA = 0x1303;
const P256 = 23;
const X25519 = 29;
const SUITES = { [AES]: "AES-128-GCM", [CHACHA]: "ChaCha20-Poly1305" };
const GROUPS = { [P256]: "P-256", [X25519]: "x25519", 24: "P-384" };
const ALERTS = { 10: "unexpected_message", 20: "bad_record_mac", 47: "illegal_parameter", 50: "decode_error" };
const RETRY = Buffer.from("cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c", "hex");

const GO_SERVER = `package main

import (
	"bufio"
	"crypto/tls"
	"fmt"
	"net"
	"os"
	"strings"
)

func main() {
	pair, err := tls.LoadX509KeyPair(os.Args[1], os.Args[2])
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	config := &tls.Config{Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS13}
	for _, g := range strings.Split(os.Args[3], ",") {
		switch g {
		case "p256":
			config.CurvePreferences = append(config.CurvePreferences, tls.CurveP256)
		case "x25519":
			config.CurvePreferences = append(config.CurvePreferences, tls.X25519)
		}
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	fmt.Printf("ACCEPT %d\\n", ln.Addr().(*net.TCPAddr).Port)
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go func(c net.Conn) {
			defer c.Close()
			line, err := bufio.NewReader(tls.Server(c, config)).ReadString('\\n')
			if err == nil {
				fmt.Print(line)
			}
		}(c)
	}
}
`;

const RUSTLS_TOML = `[package]
name = "tls-rustls-server"
version = "0.1.0"
edition = "2021"

[dependencies]
rustls = { version = "0.23", default-features = false, features = ["ring", "std"] }
rustls-pemfile = "2"
`;

const RUSTLS_SERVER = `#![allow(deprecated)]
use std::io::{BufReader, Read};
use std::net::TcpListener;
use std::sync::Arc;
use rustls::crypto::ring as provider;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let certs = rustls_pemfile::certs(&mut BufReader::new(std::fs::File::open(&args[1]).unwrap()))
        .collect::<Result<Vec<_>, _>>()
        .unwrap();
    let key = rustls_pemfile::private_key(&mut BufReader::new(std::fs::File::open(&args[2]).unwrap())).unwrap().unwrap();
    let mut p = provider::default_provider();
    p.cipher_suites = provider::ALL_CIPHER_SUITES
        .iter()
        .filter(|s| match args[3].as_str() {
            "aes" => s.suite() == rustls::CipherSuite::TLS13_AES_128_GCM_SHA256,
            "chacha" => s.suite() == rustls::CipherSuite::TLS13_CHACHA20_POLY1305_SHA256,
            _ => s.version() == &rustls::version::TLS13,
        })
        .cloned()
        .collect();
    p.kx_groups = args[4]
        .split(',')
        .map(|g| match g {
            "p256" => provider::kx_group::SECP256R1,
            _ => provider::kx_group::X25519,
        })
        .collect();
    let config = Arc::new(
        rustls::ServerConfig::builder_with_provider(Arc::new(p))
            .with_protocol_versions(&[&rustls::version::TLS13])
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(certs, key)
            .unwrap(),
    );
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    println!("ACCEPT {}", listener.local_addr().unwrap().port());
    for stream in listener.incoming() {
        let config = config.clone();
        std::thread::spawn(move || {
            let mut sock = stream.unwrap();
            let mut conn = rustls::ServerConnection::new(config).unwrap();
            let mut tls = rustls::Stream::new(&mut conn, &mut sock);
            let mut got = Vec::new();
            let mut buf = [0u8; 4096];
            while let Ok(n) = tls.read(&mut buf) {
                if n == 0 {
                    break;
                }
                got.extend_from_slice(&buf[..n]);
                if let Some(end) = got.windows(2).position(|w| w == b"\\r\\n") {
                    println!("{}", String::from_utf8_lossy(&got[..end]));
                    break;
                }
            }
        });
    }
}
`;

function records() {
  let buf = Buffer.alloc(0);
  return (data) => {
    buf = Buffer.concat([buf, data]);
    const out = [];
    while (buf.length >= 5) {
      const n = buf.readUInt16BE(3);
      if (buf.length < 5 + n) break;
      out.push({ type: buf[0], body: buf.subarray(5, 5 + n), raw: buf.subarray(0, 5 + n) });
      buf = buf.subarray(5 + n);
    }
    return out;
  };
}

function messages() {
  let buf = Buffer.alloc(0);
  return (data) => {
    buf = Buffer.concat([buf, data]);
    const out = [];
    while (buf.length >= 4) {
      const n = buf.readUIntBE(1, 3);
      if (buf.length < 4 + n) break;
      out.push(buf.subarray(0, 4 + n));
      buf = buf.subarray(4 + n);
    }
    return out;
  };
}

function extensions(m, p) {
  const end = p + 2 + m.readUInt16BE(p);
  const exts = new Map();
  for (p += 2; p < end; ) {
    const n = m.readUInt16BE(p + 2);
    exts.set(m.readUInt16BE(p), m.subarray(p + 4, p + 4 + n));
    p += 4 + n;
  }
  return exts;
}

function clientHello(m) {
  let p = 38;
  const session = m.subarray(p + 1, p + 1 + m[p]);
  p += 1 + m[p];
  const suites = [];
  for (let i = 0; i < m.readUInt16BE(p); i += 2) suites.push(m.readUInt16BE(p + 2 + i));
  p += 2 + m.readUInt16BE(p);
  p += 1 + m[p];
  const exts = extensions(m, p);
  const shares = [];
  const ks = exts.get(51);
  for (let i = 2; ks && i < ks.length; i += 4 + ks.readUInt16BE(i + 2)) shares.push(ks.readUInt16BE(i));
  return { session, suites, exts, shares, cookie: exts.has(44) };
}

function serverHello(m) {
  const random = m.subarray(6, 38);
  let p = 38;
  p += 1 + m[p];
  const suite = m.readUInt16BE(p);
  const exts = extensions(m, p + 3);
  const ks = exts.get(51);
  return { retry: random.equals(RETRY), suite, group: ks ? ks.readUInt16BE(0) : 0, cookie: exts.has(44) };
}

function observe(seen, from, tamper) {
  const recs = records();
  const msgs = messages();
  let sealed = false;
  let tampered = false;
  return (data) => {
    const out = [];
    for (const r of recs(data)) {
      if (from === "client") seen.clientRecords.push({ type: r.type, length: r.body.length });
      if (r.type === 23) sealed = true;
      if (r.type === 21 && from === "client") seen.alerts.push(r.body[1]);
      if (r.type === 22 && !sealed) {
        for (const m of msgs(r.body)) {
          if (from === "client" && m[0] === 1) seen.hellos.push(clientHello(m));
          if (from === "server" && m[0] === 2) {
            const sh = serverHello(m);
            if (sh.retry) seen.retries.push(sh);
            else seen.hello = sh;
          }
        }
      }
      let raw = r.raw;
      if (from === "server" && tamper && r.type === 23 && !tampered) {
        tampered = true;
        raw = Buffer.from(raw);
        raw[raw.length - 1] ^= 1;
      }
      out.push(raw);
    }
    return Buffer.concat(out);
  };
}

async function proxy(port, tamper) {
  const seen = { hellos: [], retries: [], hello: null, alerts: [], clientRecords: [], clientEnded: false };
  let ended;
  seen.ended = new Promise((done) => (ended = done));
  let conns = 0;
  const server = createTcpServer((client) => {
    if (conns++ > 0) return client.destroy();
    const up = createConnection({ host: "127.0.0.1", port });
    const fromClient = observe(seen, "client");
    const fromServer = observe(seen, "server", tamper);
    client.on("data", (d) => up.write(fromClient(d)));
    up.on("data", (d) => client.write(fromServer(d)));
    client.on("end", () => ((seen.clientEnded = true), up.end(), ended(true)));
    client.on("close", () => (up.destroy(), ended(true)));
    up.on("close", () => client.end());
    client.on("error", () => {});
    up.on("error", () => {});
  });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  return { port: server.address().port, seen, close: () => server.close() };
}

async function child(command, args) {
  const p = spawn(command, args, { stdio: ["pipe", "pipe", "pipe"] });
  let out = "";
  let said;
  const heard = new Promise((done) => (said = done));
  let accepted;
  const port = new Promise((done) => (accepted = done));
  const look = (d) => {
    out += d.toString("latin1");
    const a = out.match(/ACCEPT (?:\S*:)?(\d+)\r?\n/);
    if (a) accepted(Number(a[1]));
    const g = out.match(/(GET \/[^\r\n]*)/);
    if (g) said(g[1]);
  };
  p.stdout.on("data", look);
  p.stderr.on("data", look);
  p.on("exit", () => (accepted(undefined), said(undefined)));
  return {
    port: await within(port, 10000),
    heard,
    close: async () => {
      if (p.exitCode === null && p.signalCode === null) {
        p.kill();
        await new Promise((done) => p.once("exit", done));
      }
    },
    output: () => out,
  };
}

async function nodeServer(options) {
  let said;
  const heard = new Promise((done) => (said = done));
  const server = createServer({ key, cert, minVersion: "TLSv1.3", rejectUnauthorized: false, ...options }, (sock) => {
    let got = "";
    sock.on("data", (d) => {
      got += d.toString("latin1");
      if (got.includes("\r\n\r\n")) said(got.split("\r\n")[0]), sock.destroy();
    });
    sock.on("error", () => {});
  });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  return { port: server.address().port, heard, close: async () => server.close() };
}

function shExtension(type, body) {
  const e = Buffer.alloc(4 + body.length);
  e.writeUInt16BE(type, 0);
  e.writeUInt16BE(body.length, 2);
  body.copy(e, 4);
  return e;
}

function plainRecord(type, body) {
  const r = Buffer.alloc(5 + body.length);
  r[0] = type;
  r.writeUInt16BE(0x0303, 1);
  r.writeUInt16BE(body.length, 3);
  body.copy(r, 5);
  return r;
}

function retryRequest(session, suite, group) {
  const exts = Buffer.concat([shExtension(43, Buffer.from([3, 4])), shExtension(51, Buffer.from([group >> 8, group & 255]))]);
  const body = Buffer.concat([
    Buffer.from([3, 3]),
    RETRY,
    Buffer.from([session.length]),
    session,
    Buffer.from([suite >> 8, suite & 255, 0, exts.length >> 8, exts.length & 255]),
    exts,
  ]);
  return plainRecord(22, Buffer.concat([Buffer.from([2, 0, body.length >> 8, body.length & 255]), body]));
}

async function rawServer(answer) {
  const seen = { hellos: [], alerts: [], after: 0 };
  let ended;
  seen.ended = new Promise((done) => (ended = done));
  let conns = 0;
  const server = createTcpServer((sock) => {
    if (conns++ > 0) return sock.destroy();
    const recs = records();
    const msgs = messages();
    sock.on("data", (d) => {
      for (const r of recs(d)) {
        if (seen.alerts.length) seen.after++;
        if (r.type === 21) seen.alerts.push(r.body.length === 2 && r.body[0] === 2 ? r.body[1] : `not fatal: ${r.body.toString("hex")}`);
        if (r.type !== 22) continue;
        for (const m of msgs(r.body)) {
          if (m[0] !== 1) continue;
          const h = clientHello(m);
          seen.hellos.push(h);
          const reply = answer(h, seen.hellos.length);
          if (reply) sock.write(reply);
        }
      }
    });
    sock.on("end", () => (sock.end(), ended(true)));
    sock.on("close", () => ended(true));
    sock.on("error", () => {});
  });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  return { port: server.address().port, seen, close: () => server.close() };
}

const tmp = mkdtempSync(join(tmpdir(), "zsp-tls-"));
const keyFile = join(tmp, "key.pem");
const certFile = join(tmp, "cert.pem");
writeFileSync(keyFile, key + "\n");
writeFileSync(certFile, cert + "\n");
let failed = false;
let made = 0;
const crashed = [];
const matrix = [];

async function dial(port) {
  const dir = join(tmp, `node-${made++}`);
  execFileSync(ZSPD, ["create", dir]);
  execFileSync(ZSPD, ["relay", dir, "ab".repeat(32), `wss://127.0.0.1:${port}`]);
  const node = spawn(ZSPD, ["run", dir, "--listen=127.0.0.1:0", "--no-udp"], { stdio: "ignore" });
  return async () => {
    node.kill();
    await new Promise((done) => (node.exitCode !== null || node.signalCode !== null ? done() : node.once("exit", done)));
    if (node.signalCode && node.signalCode !== "SIGTERM") crashed.push(node.signalCode);
  };
}

function within(promise, ms) {
  return Promise.race([promise, new Promise((done) => setTimeout(() => done(undefined), ms))]);
}

function report(ok, what, detail) {
  if (!ok) failed = true;
  console.log(`${ok ? "ok  " : "FAIL"} ${what}: ${detail}`);
}

async function against(what, server, want) {
  if (server.port === undefined) {
    report(false, what, `the server did not start${server.output ? ": " + server.output() : ""}`);
    matrix.push({ what, suite: "-", group: "-", retry: "-", ok: false });
    await server.close();
    return;
  }
  const p = await proxy(server.port);
  const stop = await dial(p.port);
  const line = await within(server.heard, 10000);
  await stop();
  await server.close();
  p.close();
  const s = p.seen;
  const suite = s.hello?.suite;
  const group = s.hello?.group;
  const retried = s.retries.length > 0;
  const cookie = s.retries.some((r) => r.cookie);
  const first = s.hellos[0];
  const problems = [];
  if (typeof line !== "string" || !line.startsWith("GET /")) problems.push("no request heard through zspd's TLS in 10 s");
  if (want.suite && suite !== want.suite) problems.push(`suite ${SUITES[suite] ?? suite}, not ${SUITES[want.suite]}`);
  if (want.group && group !== want.group) problems.push(`group ${GROUPS[group] ?? group}, not ${GROUPS[want.group]}`);
  if (want.retry !== undefined && retried !== want.retry) problems.push(want.retry ? "no HelloRetryRequest" : "a HelloRetryRequest");
  if (want.cookie && !cookie) problems.push("no cookie in the HelloRetryRequest");
  if (retried) {
    const second = s.hellos[1];
    if (!second) problems.push("no second ClientHello");
    else {
      if (!second.session.equals(first.session)) problems.push("the second hello's session differs");
      if (cookie && !second.cookie) problems.push("the cookie not echoed");
      const asked = s.retries[0].group || first.shares[0];
      if (second.shares.length !== 1 || second.shares[0] !== asked) problems.push(`the second hello shares ${second.shares}, not ${asked}`);
    }
  }
  if (!first) problems.push("no ClientHello seen");
  else {
    if (first.exts.has(45)) problems.push("psk_key_exchange_modes offered");
    if (String(first.suites) !== String([CHACHA, AES])) problems.push(`suites ${first.suites} offered`);
  }
  if (s.alerts.length) problems.push(`alerts ${s.alerts}`);
  const retry = retried ? (cookie ? "HRR with cookie" : "HRR") : "none";
  matrix.push({ what, suite: SUITES[suite] ?? "-", group: GROUPS[group] ?? "-", retry, ok: !problems.length });
  report(!problems.length, what, problems.join("; ") || `${SUITES[suite]}, ${GROUPS[group]}, retry ${retry}: ${line}`);
}

async function refused(what, server, wantAlert) {
  const stop = await dial(server.port);
  const closed = await within(server.seen.ended, 10000);
  await stop();
  server.close();
  const a = server.seen.alerts;
  const problems = [];
  if (!closed) problems.push("the connection not closed");
  if (a.length !== 1 || a[0] !== wantAlert) problems.push(`alerts ${a.map((x) => ALERTS[x] ?? x)}, not ${ALERTS[wantAlert]}`);
  if (server.seen.after) problems.push(`${server.seen.after} records after the alert`);
  matrix.push({ what, suite: "-", group: "-", retry: "-", ok: !problems.length, alert: a.map((x) => ALERTS[x] ?? x).join(",") || "none" });
  report(!problems.length, what, problems.join("; ") || `${ALERTS[wantAlert]} said in the clear, then closed`);
}

function have(command, args) {
  const r = spawnSync(command, args, { stdio: "ignore" });
  return !r.error && r.status === 0;
}

try {
  for (const requestCert of [false, true]) {
    await against(requestCert ? "node, asking for a certificate" : "node", await nodeServer({ requestCert }), {});
  }
  await against("node, AES-128-GCM only", await nodeServer({ ciphers: "TLS_AES_128_GCM_SHA256" }), { suite: AES });
  await against("node, ChaCha20-Poly1305 only", await nodeServer({ ciphers: "TLS_CHACHA20_POLY1305_SHA256" }), { suite: CHACHA });
  await against("node, P-256 only", await nodeServer({ ecdhCurve: "P-256" }), { group: P256, retry: true });
  await against("node, x25519 only", await nodeServer({ ecdhCurve: "X25519" }), { group: X25519, retry: false });
  await against("node, AES-128-GCM and P-256 only", await nodeServer({ ciphers: "TLS_AES_128_GCM_SHA256", ecdhCurve: "P-256" }), {
    suite: AES,
    group: P256,
    retry: true,
  });

  if (have("openssl", ["version"])) {
    const ossl = (...args) =>
      child("openssl", ["s_server", "-accept", "127.0.0.1:0", "-cert", certFile, "-key", keyFile, "-tls1_3", "-ign_eof", ...args]);
    await against("openssl s_server, AES-128-GCM only", await ossl("-ciphersuites", "TLS_AES_128_GCM_SHA256"), { suite: AES });
    await against("openssl s_server, ChaCha20-Poly1305 only", await ossl("-ciphersuites", "TLS_CHACHA20_POLY1305_SHA256"), { suite: CHACHA });
    await against("openssl s_server, P-256 only", await ossl("-groups", "P-256"), { group: P256, retry: true });
    await against("openssl s_server, x25519 only", await ossl("-groups", "X25519"), { group: X25519, retry: false });
    await against("openssl s_server, P-256 then x25519", await ossl("-groups", "P-256:X25519"), {});
    await against("openssl s_server, stateless", await ossl("-stateless"), { retry: true, cookie: true });
    await against(
      "openssl s_server, stateless, AES-128-GCM and P-256 only",
      await ossl("-stateless", "-groups", "P-256", "-ciphersuites", "TLS_AES_128_GCM_SHA256"),
      { suite: AES, group: P256, retry: true, cookie: true },
    );
  } else console.log("skip openssl s_server: no openssl");

  if (have("go", ["version"])) {
    const dir = join(BUILD, "tls-go");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "main.go"), GO_SERVER);
    const built = spawnSync("go", ["build", "-o", join(dir, "server"), join(dir, "main.go")], { stdio: "inherit" });
    if (built.status !== 0) report(false, "go", "its TLS server did not build");
    else {
      const go = (groups) => child(join(dir, "server"), [certFile, keyFile, groups]);
      await against("go crypto/tls", await go(""), {});
      await against("go crypto/tls, P-256 only", await go("p256"), { group: P256, retry: true });
      await against("go crypto/tls, x25519 only", await go("x25519"), { group: X25519, retry: false });
      await against("go crypto/tls, P-256 then x25519", await go("p256,x25519"), {});
    }
  } else console.log("skip go: no go");

  if (have("cargo", ["--version"])) {
    const dir = join(BUILD, "tls-rustls");
    mkdirSync(join(dir, "src"), { recursive: true });
    writeFileSync(join(dir, "Cargo.toml"), RUSTLS_TOML);
    writeFileSync(join(dir, "src", "main.rs"), RUSTLS_SERVER);
    const built = spawnSync("cargo", ["build", "-q", "--release", "--manifest-path", join(dir, "Cargo.toml")], { stdio: "inherit" });
    if (built.status !== 0) report(false, "rustls", "its TLS server did not build");
    else {
      const bin = join(dir, "target", "release", "tls-rustls-server");
      const rustls = (suites, groups) => child(bin, [certFile, keyFile, suites, groups]);
      await against("rustls, AES-128-GCM only", await rustls("aes", "x25519,p256"), { suite: AES });
      await against("rustls, ChaCha20-Poly1305 only", await rustls("chacha", "x25519,p256"), { suite: CHACHA });
      await against("rustls, P-256 only", await rustls("all", "p256"), { group: P256, retry: true });
      await against("rustls, x25519 only", await rustls("all", "x25519"), { group: X25519, retry: false });
      await against("rustls, P-256 then x25519", await rustls("all", "p256,x25519"), {});
    }
  } else console.log("skip rustls: no cargo");

  await refused("a ServerHello with nothing in it", await rawServer(() => plainRecord(22, Buffer.from([2, 0, 0, 0]))), 50);
  await refused("a HelloRetryRequest for P-384, never offered", await rawServer((h) => retryRequest(h.session, AES, 24)), 47);
  await refused("a HelloRetryRequest for x25519, already shared", await rawServer((h) => retryRequest(h.session, AES, X25519)), 47);
  await refused("a second HelloRetryRequest", await rawServer((h) => retryRequest(h.session, AES, P256)), 10);

  {
    const what = "a server's sealed record tampered with";
    const server = await nodeServer({});
    const p = await proxy(server.port, true);
    const stop = await dial(p.port);
    await within(p.seen.ended, 10000);
    await stop();
    await server.close();
    p.close();
    const after = p.seen.clientRecords.filter((r) => r.type !== 22);
    const ok = after.length === 1 && after[0].type === 23 && after[0].length === 2 + 1 + 16 && p.seen.clientEnded;
    matrix.push({ what, suite: "-", group: "-", retry: "-", ok, alert: ok ? "sealed, bad_record_mac's size" : "?" });
    report(ok, what, ok ? "one sealed record the size of an alert, then closed" : `the client said ${JSON.stringify(after)}, then ${p.seen.clientEnded ? "closed" : "did not close"}`);
  }
} finally {
  rmSync(tmp, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
}
if (crashed.length) report(false, "zspd", `ended by ${crashed.join(", ")}`);
console.log("\nserver | suite | group | retry | result");
for (const m of matrix) console.log(`${m.what} | ${m.suite} | ${m.group} | ${m.retry} | ${m.ok ? "ok" : "FAIL"}${m.alert ? " (" + m.alert + ")" : ""}`);
process.exit(failed ? 1 : 0);
