import assert from "node:assert/strict";
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, readlinkSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { createRequire, syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { open } from "../src/nodejs.ts";
import { ASIDE, FLOCK, judgedByRoot, LOCK, NodeVolume } from "../src/volume-node.ts";
import { BIN, ROOT, node as zspdNode, procs, zspd } from "./procs.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const TMP = mkdtempSync(join(tmpdir(), "zsp-hold-"));
const quiet = { udp: false as const, log: () => {} };
const IN_USE = /this store is in use by another process/;

function holder(dir: string): Promise<{ p: ChildProcess; said: string }> {
  const code = `import { open } from ${JSON.stringify(pathToFileURL(join(ROOT, "web/src/nodejs.ts")).href)};
try { await open({ dir: process.argv[1], udp: false, log: () => {} }); console.log("held"); }
catch (e) { console.log("refused: " + e.message); process.exit(3); }
setInterval(() => {}, 1 << 30);`;
  const p = spawn(process.execPath, ["--input-type=module", "-e", code, dir], { stdio: ["ignore", "pipe", "inherit"] });
  procs.push(p);
  return new Promise((done) => {
    let out = "";
    p.stdout!.on("data", (d) => {
      out += d;
      if (out.includes("\n")) done({ p, said: out.trim() });
    });
  });
}

const killed = (p: ChildProcess) => new Promise<void>((done) => (p.exitCode !== null || p.signalCode !== null ? done() : (p.once("exit", () => done()), p.kill("SIGKILL"))));

{
  const dir = join(TMP, "one");
  const a = await open({ dir, ...quiet });
  await assert.rejects(open({ dir, ...quiet }), IN_USE);
  await a.create();
  assert.equal(a.space?.length, 64, "the first goes on");
  const key = a.key;
  await a.close();
  const b = await open({ dir, ...quiet });
  assert.equal(b.key, key, "the same device, as it was");
  await b.close();
  if (process.platform !== "win32") {
    assert.equal(statSync(join(dir, LOCK)).mode & 0o777, 0o600, "the lock file can be held by others, and so the store kept from its own");
  }
}

{
  const dir = join(TMP, "a-moment");
  const a = await open({ dir, ...quiet });
  const b = open({ dir, ...quiet });
  await new Promise((done) => setTimeout(done, 100));
  await a.close();
  const opened = await b;
  await opened.close();
}

{
  const dir = join(TMP, "two");
  const a = await open({ dir, ...quiet });
  const refused = await holder(dir);
  assert.match(refused.said, IN_USE);
  await a.close();
  const other = await holder(dir);
  assert.equal(other.said, "held");
  await assert.rejects(open({ dir, ...quiet }), IN_USE);
  await killed(other.p);
  const again = await open({ dir, ...quiet });
  await again.close();
}

{
  const dir = join(TMP, "zspd");
  const space = zspd("create", dir);
  const running = await zspdNode("run", dir);
  await assert.rejects(open({ dir, ...quiet }), IN_USE);
  await assert.rejects(open({ dir: join(dir, space), ...quiet }), /in a device's directory/);
  const address = readFileSync(join(dir, "address"), "utf8");
  await killed(running.p);
  const d = await open({ dir: join(TMP, "node"), ...quiet });
  const p = spawnSync(BIN, ["run", join(TMP, "node"), "--listen=127.0.0.1:0", "--no-udp"], { encoding: "utf8", timeout: 30000 });
  assert.equal(p.status, 1, p.stderr);
  assert.match(p.stderr, IN_USE);
  assert(!existsSync(join(TMP, "node", "address")), "zspd said where it listens in a directory it was refused");
  await d.close();
  assert.equal(readFileSync(join(dir, "address"), "utf8"), address);
}

{
  const dir = join(TMP, "commands");
  const space = zspd("create", dir);
  const roster = join(TMP, "commands-roster");
  copyFileSync(join(dir, space, "roster"), roster);
  const before = readFileSync(join(dir, space, "roster"));
  const d = new NodeVolume(join(dir, space));
  await d.list();
  for (const args of [["scope", dir], ["peer", dir, roster]]) {
    const p = spawnSync(BIN, args, { encoding: "utf8", timeout: 30000 });
    assert.equal(p.status, 1, `${args[0]} beside this package holding the space's directory: ${p.stdout}${p.stderr}`);
    assert.match(p.stderr, IN_USE);
  }
  assert.deepEqual(readFileSync(join(dir, space, "roster")), before, "the roster was kept beside this package holding it");
  d.close();
}

{
  const d = await open({ dir: join(TMP, "none", "..", "roundabout"), ...quiet });
  await d.close();
  assert(existsSync(join(TMP, "roundabout", LOCK)) && !existsSync(join(TMP, "none")), "a directory its path only passes through was made");
  if (process.platform !== "win32") {
    mkdirSync(join(TMP, "deep", "inner"), { recursive: true });
    symlinkSync(join(TMP, "deep", "inner"), join(TMP, "link"));
    const linked = join(TMP, "link") + "/../linked";
    zspd("create", linked);
    assert(existsSync(join(TMP, "deep", "linked", "space")), "zspd made it elsewhere");
    const e = await open({ dir: linked, ...quiet });
    const p = spawnSync(BIN, ["run", linked, "--listen=127.0.0.1:0", "--no-udp"], { encoding: "utf8", timeout: 30000 });
    await e.close();
    assert.match(p.stderr, IN_USE, "zspd and a device held the one directory, each where it took it to be");
    assert(!existsSync(join(TMP, "linked")), "held where the link is, not where it leads");
    const past = await open({ dir: join(TMP, "gone") + "/../link/../past", ...quiet });
    await past.close();
    assert(existsSync(join(TMP, "deep", "past", LOCK)) && !existsSync(join(TMP, "past")) && !existsSync(join(TMP, "gone")));
  }
}

{
  const dir = join(TMP, "linked");
  mkdirSync(dir);
  writeFileSync(join(TMP, "elsewhere"), "");
  let linked = true;
  try {
    symlinkSync(join(TMP, "elsewhere"), join(dir, LOCK));
  } catch (e) {
    if (process.platform !== "win32" || (e as NodeJS.ErrnoException).code !== "EPERM" || process.env.CI) throw e;
    linked = false;
  }
  if (linked) await assert.rejects(open({ dir, ...quiet }), /is not a file/);
  const sqlite = new (process.getBuiltinModule("node:sqlite") as typeof import("node:sqlite")).DatabaseSync(join(TMP, "a-database"));
  sqlite.exec("CREATE TABLE t(x); INSERT INTO t VALUES (1)");
  sqlite.close();
  const database = readFileSync(join(TMP, "a-database"));
  const spoiled = Buffer.from(database);
  spoiled[100] = 0x99;
  const versioned = Buffer.from(database);
  versioned[18] = 3;
  const schemed = Buffer.from(database);
  schemed[47] = 5;
  const fs = createRequire(import.meta.url)("node:fs") as typeof import("node:fs");
  const unwatched = { openSync: fs.openSync, truncateSync: fs.truncateSync };
  const contents = [
    ["a byte", Buffer.from("x")],
    ["a nul", Buffer.from([0])],
    ["filled", Buffer.from("x".repeat(4096))],
    ["begun", database.subarray(0, 512)],
    ["spoiled", spoiled],
    ["versioned", versioned],
    ["schemed", schemed],
  ] as const;
  for (const [name, bytes] of contents) {
    const filled = join(TMP, name);
    zspd("create", filled);
    writeFileSync(join(filled, LOCK), bytes);
    const opened: string[] = [];
    fs.openSync = ((path: string, ...rest: unknown[]) => (opened.push(String(path)), (unwatched.openSync as (...a: unknown[]) => number)(path, ...rest))) as typeof fs.openSync;
    fs.truncateSync = ((path: string, ...rest: unknown[]) => (opened.push(String(path)), (unwatched.truncateSync as (...a: unknown[]) => void)(path, ...rest))) as typeof fs.truncateSync;
    syncBuiltinESMExports();
    let d;
    try {
      d = await open({ dir: filled, ...quiet });
    } finally {
      Object.assign(fs, unwatched);
      syncBuiltinESMExports();
    }
    const lock = join(realpathSync.native(filled), LOCK);
    assert(opened.length > 0, `nothing was watched for ${name}`);
    if (FLOCK.has(process.platform)) assert(opened.includes(lock), `the lock file with ${name} in it was not opened to be held: ${opened.join(", ")}`);
    else assert(!opened.includes(lock), `the lock file with ${name} in it was opened here: ${opened.join(", ")}`);
    assert(!existsSync(join(filled, LOCK + "-journal")), "the journal that emptied it was left");
    const p = spawnSync(BIN, ["run", filled, "--listen=127.0.0.1:0", "--no-udp"], { encoding: "utf8", timeout: 30000 });
    assert.match(p.stderr, IN_USE, `a device on a lock file with ${name} in it holds nothing, against zspd`);
    const other = await holder(filled);
    await killed(other.p);
    assert.match(other.said, IN_USE, `a device on a lock file with ${name} in it holds nothing, against another device`);
    await d.close();
  }

  for (let round = 0; round < 4; round++) {
    const dir = join(TMP, "contended-" + round);
    mkdirSync(dir);
    writeFileSync(join(dir, LOCK), spoiled);
    const said = await Promise.all(Array.from({ length: 6 }, () => holder(dir)));
    for (const { p } of said) await killed(p);
    const held = said.filter(({ said }) => said === "held").length;
    const refused = said.filter(({ said }) => IN_USE.test(said)).length;
    assert(held === 1 && refused === 5, `of six at once: ${said.map(({ said }) => said).join("; ")}`);
  }
}

{
  const fs = createRequire(import.meta.url)("node:fs") as typeof import("node:fs");
  for (const mode of process.platform === "win32" ? [0o444] : [0o400, 0o444]) {
    for (const size of [0, 1]) {
      const dir = join(TMP, `read-only-${mode.toString(8)}-${size}`);
      zspd("create", dir);
      writeFileSync(join(dir, LOCK), Buffer.alloc(size, 0x78));
      chmodSync(join(dir, LOCK), mode);
      const d = await open({ dir, ...quiet });
      const mine = statSync(join(dir, LOCK)).mode;
      assert(process.platform === "win32" ? mine & 0o200 : (mine & 0o777) === 0o600, `the lock file is not its owner's to write: ${(mine & 0o777).toString(8)}`);
      await assert.rejects(open({ dir, ...quiet }), IN_USE, "a second device in this process held it too");
      const other = await holder(dir);
      await killed(other.p);
      assert.match(other.said, IN_USE, "a device in another process held it too");
      const p = spawnSync(BIN, ["run", dir, "--listen=127.0.0.1:0", "--no-udp"], { encoding: "utf8", timeout: 30000 });
      assert.match(p.stderr, IN_USE, "zspd held it too");
      await d.close();
    }
  }
  for (const content of process.getuid?.() !== 0 ? ["", "something"] : []) {
    const dir = join(TMP, "not-mine" + (content ? "-filled" : ""));
    zspd("create", dir);
    writeFileSync(join(dir, LOCK), content);
    chmodSync(join(dir, LOCK), 0o444);
    const unchanged = fs.chmodSync;
    for (const chmod of [
      () => {
        throw Object.assign(new Error("not permitted"), { code: "EPERM" });
      },
      () => {},
    ]) {
      fs.chmodSync = chmod as typeof fs.chmodSync;
      syncBuiltinESMExports();
      try {
        await assert.rejects(open({ dir, ...quiet }), /cannot be written by this process/);
      } finally {
        fs.chmodSync = unchanged;
        syncBuiltinESMExports();
      }
    }
    chmodSync(join(dir, LOCK), 0o600);
  }
}

{
  const here = join(TMP, "here");
  mkdirSync(here);
  const was = process.cwd();
  process.chdir(here);
  try {
    await assert.rejects(open({ dir: "", ...quiet }), /named by no path/);
    const p = spawnSync(BIN, ["key", ""], { encoding: "utf8", timeout: 30000 });
    assert.notEqual(p.status, 0, "zspd took no path for where it is");
  } finally {
    process.chdir(was);
  }
  assert.deepEqual(readdirSync(here), [], "something was made where the process happened to be");
}

assert(!judgedByRoot(0, 0) && judgedByRoot(26, 26) && !judgedByRoot(26, 27));

{
  const dir = join(TMP, "aside");
  mkdirSync(dir);
  assert(!/\.[0-9a-f]{32}\.new$/.test(".lock.0123456789abcdef0123456789abcdef.making") && ASIDE.test(".lock.0123456789abcdef0123456789abcdef.making"));
  const aside = join(dir, ".lock.0123456789abcdef0123456789abcdef.making");
  writeFileSync(aside, "");
  zspd("key", dir);
  assert(existsSync(aside), "zspd removed what a lock file is being made from");
  rmSync(aside);
  const d = await open({ dir, ...quiet });
  await d.close();
  if (process.platform !== "win32") assert.equal(statSync(join(dir, LOCK)).mode & 0o777, 0o600);
  assert.deepEqual(readdirSync(dir).filter((n) => n.startsWith(LOCK + ".")), [], "what the lock file was made from was left");
}

{
  const built = /^#\+build (.*)$/m.exec(readFileSync(join(ROOT, "host/hold_bsd.odin"), "utf8"))![1].split(",").map((s) => s.trim());
  assert.deepEqual([...FLOCK].sort(), built.sort());
}

{
  const dir = realpathSync(mkdtempSync(join(TMP, "inherit-")));
  const a = await open({ dir, ...quiet });
  await a.create();
  const child = process.platform === "win32" ? spawn("ping", ["-n", "60", "127.0.0.1"], { stdio: "ignore" }) : spawn("/bin/sleep", ["60"], { stdio: "ignore" });
  procs.push(child);
  await new Promise((done, failed) => (child.once("spawn", done), child.once("error", failed)));
  let held: string[] = [];
  if (process.platform === "linux") {
    held = readdirSync(`/proc/${child.pid}/fd`).flatMap((fd) => {
      try {
        const to = readlinkSync(`/proc/${child.pid}/fd/${fd}`);
        return to.startsWith(dir) ? [`${fd}: ${to}`] : [];
      } catch {
        return [];
      }
    });
  } else if (process.platform === "darwin") {
    const said = spawnSync("lsof", ["-n", "-P", "-p", String(child.pid), "-F", "fn"], { encoding: "utf8" });
    assert.equal(said.status, 0, `lsof: ${said.stderr}`);
    let fd = "";
    for (const line of said.stdout.split("\n")) {
      if (line.startsWith("f")) fd = line.slice(1);
      else if (line.startsWith("n") && line.includes(dir)) held.push(`${fd}: ${line.slice(1)}`);
    }
  }
  assert.deepEqual(held, [], "the child holds the store's files");
  await a.close();
  const b = await open({ dir, ...quiet });
  await b.close();
  await killed(child);
}

if (process.platform === "win32") {
  const share = `\\\\localhost\\${TMP[0]}$${TMP.slice(2)}\\shared`;
  assert(existsSync(share.slice(0, share.lastIndexOf("\\"))), `${share} cannot be reached`);
  await assert.rejects(open({ dir: share, ...quiet }), /shared with other machines \(a network share\)/);
  assert(!existsSync(share), "something was made there");
} else if (process.platform === "darwin") {
  await assert.rejects(open({ dir: "/System/Volumes/Data/home/zsp-hold", ...quiet }), /shared with other machines \(autofs\)/);
}

rmSync(TMP, { recursive: true, force: true });
for (const p of procs) p.kill();
console.log("hold: ok");
