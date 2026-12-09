import assert from "node:assert/strict";
import { Store } from "../src/store.ts";
import fs, { mkdtempSync, rmSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { MemoryVolume, type File, type Volume } from "../src/volume.ts";
import { NodeVolume } from "../src/volume-node.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const SEGMENT = 1000;
const bytes = (ch: string, n: number) => new TextEncoder().encode(ch.repeat(n));
const turn = () => new Promise((done) => setTimeout(done, 0));

async function opened(volume: Volume): Promise<Store> {
  const settling = setInterval(() => (volume as MemoryVolume).settle?.(), 1);
  try {
    return await Store.open(volume, SEGMENT);
  } finally {
    clearInterval(settling);
  }
}

function read(s: Store, n: number): string {
  let length = 0;
  const end = s.logEnd();
  if (end <= n * SEGMENT) return "";
  length = Math.min(SEGMENT, end - n * SEGMENT);
  for (let k = length; k > 0; k--) {
    const into = new Uint8Array(k);
    if (s.logRead(n * SEGMENT, into)) return new TextDecoder().decode(into);
  }
  return "";
}

async function crashed(volume: MemoryVolume, s: Store): Promise<Store> {
  s.abandon();
  volume.crash();
  return opened(volume);
}

{
  const volume = new MemoryVolume({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(0, bytes("a", 100)));
  assert(s.logWrite(SEGMENT, bytes("b", 100)));
  assert(s.logSync());
  s.logDrop(1);
  s = await crashed(volume, s);
  assert.equal(s.logEnd(), 100, "the dropped segment came back");
  assert.equal(read(s, 0), "a".repeat(100));
}

{
  const volume = new MemoryVolume({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(0, bytes("a", 100)));
  assert(s.logWrite(SEGMENT, bytes("b", 50)));
  assert(s.logSync());
  volume.settle();
  for (let i = 0; i < 5; i++) await turn();
  assert.equal(s.settled, false, "the second is still held");
  s.logTruncate(40);
  assert(s.logWrite(40, bytes("c", 30)));
  assert(s.logSync());
  s = await crashed(volume, s);
  assert.equal(read(s, 0), "a".repeat(40) + "c".repeat(30));
  assert.equal(s.logEnd(), 70, "what was cut short came back");
}

{
  const volume = new MemoryVolume({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(0, bytes("a", 100)));
  assert(s.logSync());
  s.logTruncate(30);
  assert(s.logWrite(30, bytes("d", 20)));
  assert(s.logSync());
  s = await crashed(volume, s);
  assert.equal(read(s, 0), "a".repeat(30) + "d".repeat(20));
}

{
  const volume = new MemoryVolume({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(0, bytes("a", 10)));
  assert(s.logSync());
  for (let i = 0; i < 20 && !s.settled; i++) volume.settle(), await turn();
  assert(s.settled);
  const replayed = Store.counts.replayed;
  s = await crashed(volume, s);
  assert.equal(Store.counts.replayed, replayed, "a settled journal was played again");
  assert.equal(read(s, 0), "a".repeat(10));
}

async function settleOnce(volume: MemoryVolume, s: Store): Promise<void> {
  let settled = false;
  s.onSettled = () => (settled = true);
  for (let i = 0; i < 50 && !settled; i++) volume.settle(), await turn();
  assert(settled, "a segment settled");
  s.onSettled = undefined;
}

{
  const volume = new MemoryVolume({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(5 * SEGMENT, bytes("x", 100)));
  assert(s.logWrite(4 * SEGMENT, bytes("w", 50)));
  assert(s.logSync());
  s.logTruncate(5 * SEGMENT);
  await settleOnce(volume, s);
  assert(s.logWrite(5 * SEGMENT, bytes("n", 500)));
  assert(s.logSync());
  s = await crashed(volume, s);
  assert.equal(read(s, 5), "n".repeat(500), "what was written after was wiped");
}

{
  const volume = new MemoryVolume({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(5 * SEGMENT, bytes("x", 100)));
  assert(s.logWrite(4 * SEGMENT, bytes("w", 50)));
  assert(s.logSync());
  assert(s.logWrite(5 * SEGMENT, bytes("y", 20)));
  await settleOnce(volume, s);
  assert(s.logWrite(5 * SEGMENT + 100, bytes("z", 10)));
  assert(s.logSync());
  s = await crashed(volume, s);
  assert.equal(read(s, 5), "y".repeat(20) + "x".repeat(80) + "z".repeat(10), "old bytes came back");
}

{
  const volume = new MemoryVolume({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(9 * SEGMENT, bytes("a", 30)));
  s.logDrop(9);
  assert(s.logWrite(9 * SEGMENT, bytes("b", 40)));
  assert(s.logSync());
  for (let i = 0; i < 50 && !s.settled; i++) volume.settle(), await turn();
  assert(s.settled, "what was held never found its file");
  assert.equal(read(s, 9), "b".repeat(40));
  const settling = setInterval(() => volume.settle(), 1);
  await s.close();
  clearInterval(settling);
  s = await opened(volume);
  assert.equal(read(s, 9), "b".repeat(40), "and it was lost when the store closed");
}

for (const volume of [new MemoryVolume(), new NodeVolume(mkdtempSync(join(tmpdir(), "zsp-store-")))]) {
  let s = await opened(volume);
  assert(s.logWrite(1 * SEGMENT, bytes("a", 30)));
  assert(s.logSync());
  s.logTruncate(100);
  assert(s.logWrite(1 * SEGMENT, bytes("b", 40)));
  assert(s.logSync());
  await new Promise((done) => setTimeout(done, 20));
  assert((await volume.list()).includes("00000001.log"), "the file written to was removed");
  await s.close();
  s = await opened(volume);
  assert.equal(read(s, 1), "b".repeat(40), "and what was written to it lost");
  await s.close();
  if (volume instanceof NodeVolume) rmSync(volume.path, { recursive: true, force: true });
}

{
  class Gated extends MemoryVolume {
    gate?: Promise<void>;
    override async open(name: string, create: boolean) {
      if (name === "00000004.log" && this.gate) await this.gate;
      return super.open(name, create);
    }
  }
  const volume = new Gated();
  volume.openNow = undefined;
  const a = await Store.open(volume, SEGMENT);
  assert(a.logWrite(1 * SEGMENT, bytes("a", 30)));
  assert(a.logSync());
  for (let i = 0; i < 50 && !a.settled; i++) await turn();
  let release!: () => void;
  volume.gate = new Promise((done) => (release = done));
  assert(a.logWrite(4 * SEGMENT, bytes("x", 10)));
  a.logDrop(1);
  a.letGo();
  const b = await Store.open(volume, SEGMENT);
  assert(b.logWrite(1 * SEGMENT, bytes("b", 40)));
  assert(b.logSync());
  for (let i = 0; i < 50 && !b.settled; i++) await turn();
  release();
  for (let i = 0; i < 20; i++) await turn();
  const names = await volume.list();
  assert(names.includes("00000001.log"), "what another store wrote was removed by the one let go of");
  assert(!names.includes("00000006.log"), "and files were opened by it after");
  await b.close();
  const c = await Store.open(volume, SEGMENT);
  assert.equal(read(c, 1), "b".repeat(40));
  await c.close();
}

{
  const name = (n: number) => n.toString(16).padStart(8, "0") + ".log";
  class Failing extends MemoryVolume {
    failed = false;
    after: string[] = [];
    override async open(n: string, create: boolean): Promise<File | undefined> {
      if (this.failed) this.after.push(`open ${n}`);
      const f = await super.open(n, create);
      if (n === name(50) && !this.failed) {
        this.failed = true;
        throw Object.assign(new Error("EIO: i/o error"), { code: "EIO" });
      }
      if (!f) return f;
      for (const op of ["write", "truncate", "flush"] as const) {
        const was = f[op].bind(f) as (...a: unknown[]) => unknown;
        (f as unknown as Record<string, unknown>)[op] = (...a: unknown[]) => (this.failed && this.after.push(`${op} ${n}`), was(...a));
      }
      return f;
    }
    override async remove(n: string): Promise<void> {
      if (this.failed) this.after.push(`remove ${n}`);
      return super.remove(n);
    }
  }
  const volume = new Failing({ slow: true });
  const s = await opened(volume);
  assert(s.logWrite(1 * SEGMENT, bytes("a", 30)));
  assert(s.logSync());
  for (let i = 0; i < 50 && !s.settled; i++) volume.settle(), await turn();
  assert(s.settled);
  assert(s.logWrite(50 * SEGMENT, bytes("x", 100)));
  assert(s.logWrite(51 * SEGMENT, bytes("y", 100)));
  assert(s.logSync(), "what is held is durable in the journal");
  s.logDrop(1);
  for (let i = 0; i < 50 && volume.waiting + (volume.failed ? 0 : 1) > 0; i++) volume.settle(), await turn();
  for (let i = 0; i < 20; i++) volume.settle(), await turn();
  assert(volume.failed && s.failure !== undefined, "storage did not fail");
  assert.deepEqual(volume.after, [], "the store went on after storage failed");
  const settling = setInterval(() => volume.settle(), 1);
  await s.close();
  clearInterval(settling);
}

{
  const volume = new MemoryVolume({ slow: true });
  const s = await opened(volume);
  const at = 50 * SEGMENT;
  assert(s.logWrite(at, bytes("a", 64)));
  s.logTruncate(at + 8);
  assert(s.logWrite(at + 32, bytes("b", 8)));
  assert.equal(s.settled, false, "it was not held");
  const between = new Uint8Array(24);
  assert(s.logRead(at + 8, between));
  assert.deepEqual([...between], new Array(24).fill(0), "what was cut short came back");
  assert(s.logSync());
  for (let i = 0; i < 50 && !s.settled; i++) volume.settle(), await turn();
  assert(s.settled);
  assert(s.logRead(at + 8, between));
  assert.deepEqual([...between], new Array(24).fill(0), "what was cut short came back, written");
  const settling = setInterval(() => volume.settle(), 1);
  await s.close();
  clearInterval(settling);
}

{
  class Counting extends MemoryVolume {
    open_ = 0;
    closed_ = 0;
    failOn?: string;
    failFlush = false;
    override async open(name: string, create: boolean): Promise<File | undefined> {
      if (name === this.failOn) throw new Error("no room to make it");
      const f = await super.open(name, create);
      if (!f) return f;
      this.open_++;
      const close = f.close.bind(f), flush = f.flush.bind(f);
      f.close = () => (this.closed_++, close());
      f.flush = () => {
        if (this.failFlush && /\.log$/.test(name)) throw new Error("the disk is full");
        flush();
      };
      return f;
    }
  }
  const failing = new Counting();
  failing.failOn = "roster.1";
  await assert.rejects(Store.open(failing, SEGMENT), /no room/);
  assert(failing.open_ > 3);
  assert.equal(failing.closed_, failing.open_, "files opened before it failed were left open");

  const volume = new Counting({ slow: true });
  const s = await opened(volume);
  assert(s.logWrite(50 * SEGMENT, bytes("a", 10)));
  volume.failFlush = true;
  for (let i = 0; i < 50 && !s.failure; i++) volume.settle(), await turn();
  assert(s.failure, "it says that storage failed");
  s.letGo();
  assert.equal(volume.closed_, volume.open_, "a segment's file that could not be given what was held was left open");
}

{
  class Journal extends MemoryVolume {
    open_ = 0;
    closed_ = 0;
    failing = false;
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (!f) return f;
      this.open_++;
      const close = f.close.bind(f), truncate = f.truncate.bind(f);
      f.close = () => (this.closed_++, close());
      if (name === "journal") f.truncate = (size) => (this.failing ? (() => { throw new Error("the disk is full"); })() : truncate(size));
      return f;
    }
  }
  const volume = new Journal({ slow: true });
  const s = await opened(volume);
  assert(s.logWrite(50 * SEGMENT, bytes("a", 10)));
  assert(s.logSync());
  volume.failing = true;
  for (let i = 0; i < 50 && !s.failure; i++) volume.settle(), await turn();
  assert(s.failure, "it says that storage failed");
  s.letGo();
  assert.equal(volume.closed_, volume.open_, "a segment's file whose journal could not be told was left open");
}

class Unjournaled extends MemoryVolume {
  failing = false;
  override async open(name: string, create: boolean): Promise<File | undefined> {
    const f = await super.open(name, create);
    if (!f || name !== "journal") return f;
    const write = f.write.bind(f), truncate = f.truncate.bind(f), flush = f.flush.bind(f);
    const fail = () => {
      if (this.failing) throw new Error("the disk cannot be written");
    };
    f.write = (b, at) => (fail(), write(b, at));
    f.truncate = (size) => (fail(), truncate(size));
    f.flush = () => (fail(), flush());
    return f;
  }
}

{
  const volume = new Unjournaled({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(50 * SEGMENT, bytes("a", 10)));
  assert(s.logWrite(51 * SEGMENT, bytes("b", 10)));
  assert(s.logSync());
  volume.failing = true;
  assert.throws(() => s.logDrop(50), /cannot be written/);
  assert(s.failure, "it did not say that storage failed");
  assert.equal(read(s, 50), "a".repeat(10), "it let go of what the journal still says it holds");
  assert(!s.logSync() && !s.pageSync(), "it made something durable after");
  volume.failing = false;
  s = await crashed(volume, s);
  assert.equal(read(s, 50), "a".repeat(10), "as the next start finds it");
}

{
  const volume = new Unjournaled({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(50 * SEGMENT, bytes("a", 100)));
  assert(s.logSync());
  volume.failing = true;
  assert.throws(() => s.logTruncate(50 * SEGMENT + 30), /cannot be written/);
  assert(s.failure, "it did not say that storage failed");
  assert.equal(read(s, 50), "a".repeat(100), "it was cut short though the journal does not say so");
  assert(!s.logWrite(50 * SEGMENT + 30, bytes("c", 5)), "it was written to after");
  volume.failing = false;
  s = await crashed(volume, s);
  assert.equal(read(s, 50), "a".repeat(100));
}

{
  const volume = new MemoryVolume({ slow: true });
  const s = await opened(volume);
  assert(s.logWrite(0, bytes("a", 10)));
  assert(s.logWrite(50 * SEGMENT, bytes("b", 10)));
  let told = 0;
  s.onSettled = () => told++;
  const open = volume.open.bind(volume);
  volume.open = async (name, create) => {
    if (name.endsWith(".log")) throw new Error("too many files open");
    return open(name, create);
  };
  for (let i = 0; i < 50 && !s.failure; i++) volume.settle(), await turn();
  assert(s.failure, "it says that storage failed");
  assert(told > 0, "whoever was to be told was not");
  assert(s.pageWrite(0, new Uint8Array(4096)) === false, "a page was written after");
  assert(!s.pageSync(), "a checkpoint was made durable after");
  assert(!s.logSync() && !s.logWrite(10, bytes("c", 5)) && !s.findWrite(0, new Uint8Array(4096)));
  s.logDrop(0);
  s.logTruncate(5);
  assert.equal(read(s, 0), "a".repeat(10), "it was dropped or cut short after");
  assert.throws(() => s.keep("roster", bytes("r", 4)), /storage has failed/);
  s.letGo();
}

{
  const dir = mkdtempSync(join(tmpdir(), "zsp-store-"));
  let s = await opened(new NodeVolume(dir));
  assert(s.logWrite(0, bytes("a", 10)));
  assert(s.logSync());
  await s.close();
  const readdir = fs.readdirSync;
  for (const code of ["EMFILE", "EACCES", "EIO"]) {
    fs.readdirSync = ((path: fs.PathLike, ...rest: unknown[]) => {
      if (String(path).includes("zsp-store-")) throw Object.assign(new Error(`${code}: cannot list ${path}`), { code });
      return (readdir as (...a: unknown[]) => unknown)(path, ...rest);
    }) as typeof fs.readdirSync;
    syncBuiltinESMExports();
    try {
      await assert.rejects(Store.open(new NodeVolume(dir), SEGMENT), new RegExp(code), `${code}: opened as empty`);
    } finally {
      fs.readdirSync = readdir;
      syncBuiltinESMExports();
    }
  }
  s = await opened(new NodeVolume(dir));
  assert.equal(read(s, 0), "a".repeat(10), "and it opens as it was once it can be listed");
  await s.close();
  s = await opened(new NodeVolume(join(dir, "new")));
  assert.equal(s.logEnd(), 0);
  await s.close();
  rmSync(dir, { recursive: true, force: true });
}

class Tearing extends MemoryVolume {
  killFlush?: RegExp;
  #unflushed = new Set<string>();
  constructor() {
    super();
    const now = this.openNow!;
    this.openNow = (name, create) => this.#watched(name, now(name, create));
  }
  override async open(name: string, create: boolean): Promise<File | undefined> {
    return this.#watched(name, await super.open(name, create));
  }
  #watched(name: string, f: File | undefined): File | undefined {
    if (!f) return f;
    const write = f.write.bind(f), truncate = f.truncate.bind(f), flush = f.flush.bind(f);
    f.write = (b, at) => (this.#unflushed.add(name), write(b, at));
    f.truncate = (size) => (this.#unflushed.add(name), truncate(size));
    f.flush = () => {
      if (this.killFlush?.test(name)) throw new Error("killed");
      this.#unflushed.delete(name);
      flush();
    };
    return f;
  }
  async cut(): Promise<void> {
    for (const name of this.#unflushed) {
      const f = (await super.open(name, false))!;
      f.write(new Uint8Array(Math.max(1, f.size())).fill(0xee), 0);
      f.flush();
      f.close();
    }
    this.#unflushed.clear();
    this.crash();
  }
}

{
  const volume = new Tearing();
  let s = await opened(volume);
  s.keep("roster", bytes("A", 8));
  volume.killFlush = /^roster\./;
  assert.throws(() => s.keep("roster", bytes("B", 8)), /killed/);
  s.abandon();
  volume.killFlush = undefined;
  s = await opened(volume);
  assert.deepEqual(s.kept("roster").latest, bytes("B", 8));
  volume.killFlush = /^roster\./;
  assert.throws(() => s.keep("roster", bytes("C", 8)), /killed/);
  s.abandon();
  volume.killFlush = undefined;
  await volume.cut();
  s = await opened(volume);
  assert(s.kept("roster").latest !== undefined, "a roster kept was lost, both its files");
  s.letGo();
}

{
  const volume = new Tearing();
  let s = await opened(volume);
  assert(s.logWrite(0, bytes("a", 10)));
  s.abandon();
  s = await opened(volume);
  assert.equal(read(s, 0), "a".repeat(10));
  assert(s.logSync());
  s.abandon();
  await volume.cut();
  s = await opened(volume);
  assert.equal(read(s, 0), "a".repeat(10), "what a sync said was durable was lost");
  s.letGo();
}

{
  const dir = mkdtempSync(join(tmpdir(), "zsp-store-"));
  let s = await opened(new NodeVolume(dir));
  for (const what of ["device", "space", "keys", "roster"] as const) s.keep(what, bytes("k", 4)), s.keep(what, bytes("l", 4));
  assert(s.logWrite(0, bytes("a", 10)));
  assert(s.logSync());
  await s.close();
  const fsync = fs.fsyncSync;
  let synced = 0;
  fs.fsyncSync = (fd: number) => (synced++, fsync(fd));
  syncBuiltinESMExports();
  try {
    const began = performance.now();
    s = await opened(new NodeVolume(dir));
    const took = performance.now() - began;
    assert.equal(synced, 4, "the latest of each thing kept was not made durable as the store opened");
    console.log(`     a store opened, the latest of each of four things kept made durable, in ${took.toFixed(1)} ms`);
    synced = 0;
    assert(s.logSync());
    assert(synced >= 1, "a sync of the log made nothing it found durable");
  } finally {
    fs.fsyncSync = fsync;
    syncBuiltinESMExports();
  }
  await s.close();
  rmSync(dir, { recursive: true, force: true });
}

{
  class Short extends MemoryVolume {
    short = false;
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (f && /^device\./.test(name)) {
        const read = f.read.bind(f);
        f.read = (into, at) => (this.short ? Math.max(0, read(into, at) - 1) : read(into, at));
      }
      return f;
    }
  }
  const volume = new Short();
  let s = await opened(volume);
  s.keep("device", bytes("k", 32));
  await s.close();
  volume.short = true;
  await assert.rejects(opened(volume), /could not be read/);
  volume.short = false;
  s = await opened(volume);
  assert.deepEqual(s.kept("device").latest, bytes("k", 32), "what was kept of the device was lost");
  await s.close();
}

if (process.platform !== "win32") {
  for (const how of ["mode", "directory"]) {
    if (how === "mode" && process.getuid?.() === 0) continue;
    const dir = mkdtempSync(join(tmpdir(), "zsp-kept-"));
    let s = await opened(new NodeVolume(dir));
    s.keep("device", bytes("k", 32));
    await s.close();
    const path = join(dir, "device.0");
    const was = fs.readFileSync(path);
    if (how === "mode") fs.chmodSync(path, 0);
    else fs.renameSync(path, path + ".aside"), fs.mkdirSync(path);
    await assert.rejects(opened(new NodeVolume(dir)), `the store opened, what was kept of the device unreadable (${how})`);
    if (how === "mode") fs.chmodSync(path, 0o600);
    else fs.rmdirSync(path), fs.renameSync(path + ".aside", path);
    assert.deepEqual(fs.readFileSync(path), was, `what was kept of the device was replaced (${how})`);
    s = await opened(new NodeVolume(dir));
    assert.deepEqual(s.kept("device").latest, bytes("k", 32));
    await s.close();
    rmSync(dir, { recursive: true, force: true });
  }
}

if (process.platform !== "win32") {
  const base = mkdtempSync(join(tmpdir(), "zsp-store-"));
  const dir = join(base, "a", "b", "c");
  const open = fs.openSync, fsync = fs.fsyncSync;
  const paths = new Map<number, string>();
  const synced: string[] = [];
  fs.openSync = ((path: fs.PathLike, ...rest: unknown[]) => {
    const fd = (open as (...a: unknown[]) => number)(path, ...rest);
    paths.set(fd, String(path));
    return fd;
  }) as typeof fs.openSync;
  fs.fsyncSync = (fd: number) => (synced.push(paths.get(fd) ?? "?"), fsync(fd));
  syncBuiltinESMExports();
  let s: Store;
  try {
    s = await opened(new NodeVolume(dir));
  } finally {
    fs.openSync = open;
    fs.fsyncSync = fsync;
    syncBuiltinESMExports();
  }
  const real = fs.realpathSync.native(base);
  const want = [join(real, "a", "b", "c"), join(real, "a", "b"), join(real, "a"), real];
  const made = synced.filter((p) => want.includes(p));
  assert.deepEqual(made.slice(0, 4), want, `the directories made were not each kept, deepest first: ${synced}`);
  await s.close();
  rmSync(base, { recursive: true, force: true });
}

{
  class ShortWrite extends MemoryVolume {
    shortOn?: RegExp;
    open_ = 0;
    closed_ = 0;
    override async open(name: string, create: boolean): Promise<File | undefined> {
      return this.#wrap(name, await super.open(name, create));
    }
    #wrap(name: string, f: File | undefined): File | undefined {
      if (!f) return f;
      this.open_++;
      const write = f.write.bind(f), close = f.close.bind(f);
      f.close = () => (this.closed_++, close());
      f.write = (b, at) => {
        if (this.shortOn?.test(name)) {
          const part = Math.max(0, b.length - 1);
          if (part > 0) write(b.subarray(0, part), at);
          return part;
        }
        return write(b, at);
      };
      return f;
    }
  }

  {
    const volume = new ShortWrite();
    volume.openNow = undefined;
    const s = await opened(volume);
    assert(s.logWrite(0, bytes("a", 16)));
    assert(s.logSync());
    for (let i = 0; i < 50 && !s.settled; i++) await turn();
    assert(s.settled);
    volume.shortOn = /^00000000\.log$/;
    assert.equal(s.logWrite(16, bytes("b", 16)), false, "short logWrite returned true");
    assert(s.failure !== undefined, "short logWrite did not record failure");
    assert.equal(s.logSync(), false, "logSync succeeded after short logWrite");
    assert.equal(s.pageSync(), false, "pageSync succeeded after short logWrite");
    await s.letGo();
  }

  {
    const volume = new ShortWrite();
    volume.openNow = undefined;
    const s = await opened(volume);
    volume.shortOn = /^tree$/;
    assert.equal(s.pageWrite(0, new Uint8Array(4096)), false, "short pageWrite returned true");
    assert(s.failure !== undefined, "short pageWrite did not record failure");
    assert.equal(s.pageSync(), false, "pageSync succeeded after short pageWrite");
    assert.equal(s.logSync(), false, "logSync succeeded after short pageWrite");
    await s.letGo();
  }

  {
    const volume = new ShortWrite();
    volume.openNow = undefined;
    const s = await opened(volume);
    s.keep("roster", bytes("A", 16));
    volume.shortOn = /^roster\./;
    assert.throws(() => s.keep("roster", bytes("B", 16)), /could not be written/);
    assert(s.failure !== undefined, "short keep did not record failure");
    assert.deepEqual(s.kept("roster").latest, bytes("A", 16), "short keep replaced latest");
    await s.letGo();
  }

  {
    const volume = new ShortWrite({ slow: true });
    const s = await opened(volume);
    assert(s.logWrite(50 * SEGMENT, bytes("x", 32)));
    volume.shortOn = /^journal$/;
    assert.equal(s.logSync(), false, "logSync succeeded despite short journal write");
    assert(s.failure !== undefined, "short journal write did not record failure");
    const settling = setInterval(() => volume.settle(), 1);
    await s.letGo();
    clearInterval(settling);
  }

  {
    const volume = new ShortWrite({ slow: true });
    const s = await opened(volume);
    assert(s.logWrite(50 * SEGMENT, bytes("x", 32)));
    assert(s.logSync());
    volume.shortOn = /^00000032\.log$/;
    for (let i = 0; i < 50 && !s.failure; i++) volume.settle(), await turn();
    assert(s.failure !== undefined, "short write while settling held segment did not record failure");
    const settling = setInterval(() => volume.settle(), 1);
    await s.letGo();
    clearInterval(settling);
    assert.equal(volume.closed_, volume.open_, "file leaked after short write while settling");
  }

  {
    const volume = new ShortWrite({ slow: true });
    let s = await opened(volume);
    assert(s.logWrite(50 * SEGMENT, bytes("z", 40)));
    assert(s.logSync());
    s.abandon();
    volume.crash();
    volume.shortOn = /^00000032\.log$/;
    await assert.rejects(opened(volume), /could not be written/);
    volume.shortOn = undefined;
    s = await opened(volume);
    assert.equal(read(s, 50), "z".repeat(40), "journal lost after short write in #replay");
    const settling = setInterval(() => volume.settle(), 1);
    await s.letGo();
    clearInterval(settling);
  }
}

{
  class ShortJournalRead extends MemoryVolume {
    short = false;
    override async open(name: string, create: boolean): Promise<File | undefined> {
      const f = await super.open(name, create);
      if (f && name === "journal") {
        const read = f.read.bind(f);
        f.read = (into, at) => (this.short ? Math.max(0, read(into, at) - 1) : read(into, at));
      }
      return f;
    }
  }
  const volume = new ShortJournalRead({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(50 * SEGMENT, bytes("j", 64)));
  assert(s.logSync());
  s.abandon();
  volume.crash();
  volume.short = true;
  await assert.rejects(opened(volume), /could not be read/);
  volume.short = false;
  s = await opened(volume);
  assert.equal(read(s, 50), "j".repeat(64), "journal was truncated after a short read");
  const settling = setInterval(() => volume.settle(), 1);
  await s.letGo();
  clearInterval(settling);
}

{
  const volume = new MemoryVolume({ slow: true });
  let s = await opened(volume);
  assert(s.logWrite(0, bytes("a", 100)));
  assert(s.logWrite(SEGMENT, bytes("b", 100)));
  assert(s.logSync());
  for (let i = 0; i < 50 && !s.settled; i++) volume.settle(), await turn();
  assert(s.settled);
  s.logTruncate(50);
  assert(s.logSync());
  s = await crashed(volume, s);
  assert.equal(s.logEnd(), 50, "truncated segment came back after crash before async remove finished");
  assert.equal(read(s, 1), "", "truncated segment bytes survived crash");
  assert.equal(read(s, 0), "a".repeat(50));
  const settling = setInterval(() => volume.settle(), 1);
  await s.letGo();
  clearInterval(settling);
}

{
  const SEG = 4096;
  const volume = new MemoryVolume({ slow: true });
  const openAt = async () => {
    const settling = setInterval(() => volume.settle(), 1);
    try {
      return await Store.open(volume, SEG);
    } finally {
      clearInterval(settling);
    }
  };
  const s = await openAt();
  const data = new Uint8Array(6000).map((_, i) => (i * 7 + 1) & 255);
  assert(s.logWrite(0, data.subarray(0, SEG)));
  assert(s.logWrite(SEG, data.subarray(SEG)));
  for (let i = 0; i < 50 && !s.settled; i++) volume.settle(), await turn();
  assert(s.settled);
  assert(s.logSync());
  const remove = volume.remove.bind(volume);
  volume.remove = () => new Promise<void>(() => {});
  s.logTruncate(1000);
  assert(s.logSync());
  volume.crash();
  s.abandon();
  volume.remove = remove;
  const t = await openAt();
  assert.equal(t.logEnd(), 1000, "segment 1's cut bytes resurrected after crash before async remove completed");
  assert.equal(t.logRead(SEG, new Uint8Array(16)), false, "logRead past the cut succeeded after crash");
  const settling = setInterval(() => volume.settle(), 1);
  await t.letGo();
  clearInterval(settling);
}

if (process.platform !== "win32") {
  const dir = mkdtempSync(join(tmpdir(), "zsp-remove-"));
  const volume = new NodeVolume(dir);
  const s = await opened(volume);
  assert(s.logWrite(0, bytes("a", 100)));
  assert(s.logWrite(SEGMENT, bytes("b", 100)));
  assert(s.logSync());
  const real = fs.realpathSync.native(dir);
  const open = fs.openSync, fsync = fs.fsyncSync, close = fs.closeSync;
  const paths = new Map<number, string>();
  const synced: string[] = [];
  fs.openSync = ((path: fs.PathLike, ...rest: unknown[]) => {
    const fd = (open as (...a: unknown[]) => number)(path, ...rest);
    paths.set(fd, String(path));
    return fd;
  }) as typeof fs.openSync;
  fs.fsyncSync = (fd: number) => (synced.push(paths.get(fd) ?? "?"), fsync(fd));
  syncBuiltinESMExports();
  try {
    s.logTruncate(50);
    assert(s.logSync());
    assert(!fs.existsSync(join(dir, "00000001.log")), "00000001.log still exists when logSync returned");
    assert(synced.includes(real), `directory was not fsynced on segment removal: ${synced}`);
    fs.writeFileSync(join(dir, "extra.tmp"), "x");
    synced.length = 0;
    await volume.remove("extra.tmp");
    assert(synced.includes(real), `directory was not fsynced on volume.remove: ${synced}`);
  } finally {
    fs.openSync = open;
    fs.fsyncSync = fsync;
    syncBuiltinESMExports();
  }
  await s.close();

  for (const failAt of ["dirOpen", "dirFsync"] as const) {
    const v2 = new NodeVolume(dir);
    await v2.list();
    const openedFds = new Set<number>();
    const closedFds = new Set<number>();
    let dirFd: number | undefined;
    fs.openSync = ((path: fs.PathLike, ...rest: unknown[]) => {
      const p = String(path);
      if (failAt === "dirOpen" && p === real) throw new Error("EMFILE: dir open");
      const fd = (open as (...a: unknown[]) => number)(path, ...rest);
      openedFds.add(fd);
      if (p === real) dirFd = fd;
      return fd;
    }) as typeof fs.openSync;
    fs.fsyncSync = (fd: number) => {
      if (failAt === "dirFsync" && fd === dirFd) throw new Error("EIO: dir fsync");
      return fsync(fd);
    };
    fs.closeSync = (fd: number) => (closedFds.add(fd), close(fd));
    syncBuiltinESMExports();
    try {
      assert.throws(() => v2.openNow(`leak-${failAt}.bin`, true), /EMFILE|EIO/);
      for (const fd of openedFds) assert(closedFds.has(fd), `fd ${fd} leaked in openNow on ${failAt}`);
    } finally {
      fs.openSync = open;
      fs.fsyncSync = fsync;
      fs.closeSync = close;
      syncBuiltinESMExports();
    }
    v2.close();
  }
  rmSync(dir, { recursive: true, force: true });
}

{
  const events: string[] = [];
  const wrap = (name: string, f: File | undefined) => {
    if (!f || !/\.log$/.test(name)) return f;
    const write = f.write.bind(f), flush = f.flush.bind(f);
    f.write = (b: Uint8Array, at: number) => (events.push(`write ${name}`), write(b, at));
    f.flush = () => (events.push(`flush ${name}`), flush());
    return f;
  };
  const volume = new MemoryVolume();
  const baseOpenNow = volume.openNow!.bind(volume);
  volume.openNow = (name: string, create: boolean) => wrap(name, baseOpenNow(name, create));
  const s = await opened(volume);
  assert(s.logWrite(0, bytes("a", 32)));
  assert(s.logWrite(SEGMENT, bytes("b", 32)));
  assert.deepEqual(events, ["write 00000000.log", "flush 00000000.log", "write 00000001.log"]);
  events.length = 0;
  assert(s.logWrite(2 * SEGMENT, bytes("c", 32)));
  assert.deepEqual(events, ["write 00000002.log"]);
  await s.close();

  events.length = 0;
  const opfs = new MemoryVolume();
  opfs.openNow = undefined;
  const baseOpen = opfs.open.bind(opfs);
  opfs.open = async (name: string, create: boolean) => wrap(name, await baseOpen(name, create));
  const s2 = await opened(opfs);
  await turn();
  assert(s2.logWrite(0, bytes("a", 32)));
  assert(s2.logWrite(SEGMENT, bytes("b", 32)));
  assert.deepEqual(events, ["write 00000000.log", "flush 00000000.log", "write 00000001.log"]);
  await turn();
  events.length = 0;
  assert(s2.logWrite(2 * SEGMENT, bytes("c", 32)));
  assert.deepEqual(events, ["write 00000002.log"]);
  await s2.close();
}

console.log("ok");
