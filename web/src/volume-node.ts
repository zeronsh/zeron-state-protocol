import { accessSync, chmodSync, closeSync, constants, existsSync, fstatSync, fsyncSync, ftruncateSync, lstatSync, mkdirSync, openSync, readdirSync, readSync, realpathSync, renameSync, rmSync, statfsSync, statSync, writeSync } from "node:fs";
import { dirname, isAbsolute, join, resolve, sep } from "node:path";
import { pathToFileURL } from "node:url";
import type { File, Volume } from "./volume.ts";
import { HELD_WITHIN } from "./volume-opfs.ts";

export class NodeVolume implements Volume {
  readonly path: string;
  #at: string;
  #release?: () => void;
  #closed = false;
  #closes = 0;

  constructor(path: string) {
    this.path = this.#at = path;
  }

  #hold(opening = false): void {
    if (this.#release) return;
    if (this.#closed && !opening) throw new Error(`the store's directory was let go of: ${this.path}`);
    [this.#at, this.#release] = holdDirectory(this.path);
    this.#closed = false;
  }

  async #holdWaiting(): Promise<void> {
    if (this.#release) return;
    const closes = this.#closes;
    let since: number | undefined;
    for (let delay = 1; ; delay = Math.min(delay * 2, LONGEST_WAIT)) {
      try {
        this.#hold(true);
        return;
      } catch (e) {
        if (!(e instanceof InUse)) throw e;
        const now = performance.now();
        const until = (since ??= now) + HELD_WITHIN;
        if (now >= until) throw e;
        await new Promise((done) => setTimeout(done, Math.min(delay, until - now)));
        if (this.#closes !== closes) throw e;
      }
    }
  }

  async list(): Promise<string[]> {
    await this.#holdWaiting();
    let names: string[];
    try {
      names = readdirSync(this.#at);
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code === "ENOENT") return [];
      throw e;
    }
    for (const name of names) {
      if (!ASIDE.test(name)) continue;
      const path = join(this.#at, name);
      try {
        if (Date.now() - statSync(path).mtimeMs > 60_000) rmSync(path, { force: true });
      } catch {}
    }
    return names;
  }

  async open(name: string, create: boolean): Promise<File | undefined> {
    return this.openNow(name, create);
  }

  openNow(name: string, create: boolean): File | undefined {
    this.#hold();
    const path = join(this.#at, name);
    const made = create && !existsSync(path);
    let fd: number;
    try {
      fd = openSync(path, constants.O_RDWR | (create ? constants.O_CREAT : 0), 0o600);
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code === "ENOENT" && !create) return undefined;
      throw e;
    }
    if (made && process.platform !== "win32") {
      try {
        syncDirectory(this.#at);
      } catch (e) {
        try {
          closeSync(fd);
        } catch {}
        throw e;
      }
    }
    return new NodeFile(fd);
  }

  removeNow(name: string): void {
    this.#hold();
    rmSync(join(this.#at, name), { force: true });
    if (process.platform !== "win32") syncDirectory(this.#at);
  }

  async remove(name: string): Promise<void> {
    this.removeNow(name);
  }

  close(): void {
    const release = this.#release;
    this.#release = undefined;
    this.#closed = true;
    this.#closes++;
    release?.();
  }
}

const LONGEST_WAIT = 250;

class InUse extends Error {}

export const FLOCK = new Set<string>(["darwin", "freebsd", "openbsd", "netbsd"]);

export const ASIDE = /^\.lock\.[0-9a-f]{32}\.making$/;

export const LOCK = ".lock";

function holdDirectory(dir: string): [string, () => void] {
  if (dir === "") throw new Error("a store's directory is named by no path");
  const there = existsSync(dir);
  const at = there ? realpathSync.native(dir) : resolved(dir);
  let judged = at;
  while (!existsSync(judged) && dirname(judged) !== judged) judged = dirname(judged);
  const kind = shared(judged);
  if (kind) throw new Error(`${dir} is on a file system shared with other machines (${kind}), where its lock may not hold: keep the store on a disk of this machine's own`);
  if (!there) makeDirectory(at, judged);
  const path = join(at, LOCK);
  const inUse = () => new InUse(`this store is in use by another process: ${dir}`);
  const notFile = () => new Error(`${path} is not a file: a store's lock file is never a link, nor anything but a file`);
  const unwritable = () => new Error(`${path} cannot be written by this process, and so not held: it is to be its owner's to read and write, and nobody else's`);
  const st = lstatSync(path, { throwIfNoEntry: false });
  if (st && !st.isFile()) throw notFile();
  if (st && (process.platform === "win32" ? !(st.mode & 0o200) : (st.mode & 0o777) !== 0o600)) {
    try {
      chmodSync(path, process.platform === "win32" ? 0o666 : 0o600);
    } catch {
      try {
        accessSync(path, constants.W_OK);
      } catch {
        throw unwritable();
      }
    }
  }
  if (FLOCK.has(process.platform)) {
    const O_EXLOCK = 0x20;
    let fd: number;
    try {
      fd = openSync(path, constants.O_RDWR | constants.O_CREAT | constants.O_NONBLOCK | constants.O_NOFOLLOW | O_EXLOCK, 0o600);
    } catch (e) {
      const code = (e as NodeJS.ErrnoException).code;
      if (code === "EAGAIN" || code === "EWOULDBLOCK") throw inUse();
      if (code === "ELOOP") throw notFile();
      if (code === "EACCES" || code === "EPERM" || code === "EROFS") throw unwritable();
      throw e;
    }
    if (!fstatSync(fd).isFile()) {
      closeSync(fd);
      throw notFile();
    }
    return [at, () => closeSync(fd)];
  }
  const { DatabaseSync } = process.getBuiltinModule("node:sqlite") as typeof import("node:sqlite");
  const take = (): (() => void) => {
    let aside: string | undefined;
    let name: string | URL = path;
    if (process.platform !== "win32" && !existsSync(path)) {
      aside = madeAside(at, new Uint8Array(0));
      name = pathToFileURL(path);
      name.searchParams.set("modeof", aside);
    }
    let db: InstanceType<typeof DatabaseSync> | undefined;
    try {
      db = new DatabaseSync(name, { timeout: 0 });
      db.exec("PRAGMA journal_mode = MEMORY; BEGIN IMMEDIATE; SAVEPOINT held; PRAGMA user_version = 0; ROLLBACK TO held; RELEASE held");
      const held = db;
      return () => held.close();
    } catch (e) {
      db?.close();
      throw e;
    } finally {
      if (aside) rmSync(aside, { force: true });
    }
  };
  const code = (e: unknown) => ((e as { errcode?: number }).errcode ?? 0) & 0xff;
  const filled = () => (lstatSync(path, { throwIfNoEntry: false })?.size ?? 0) > (process.platform === "win32" ? 0 : 1);
  for (let tries = 0; ; tries++) {
    if (filled()) journalToEmpty(at, path);
    let release: () => void;
    try {
      release = take();
    } catch (e) {
      if (code(e) === 5 || code(e) === 6) throw inUse();
      if (code(e) === 8 && (tries === 4 || !filled())) throw unwritable();
      if (tries === 4 || !filled()) throw e;
      continue;
    }
    if (!filled()) return [at, release];
    release();
    if (tries === 4) throw new Error(`${path} has something in it that is not let go of: nothing writes it, so it may be removed once no node runs here`);
  }
}

function journalToEmpty(at: string, path: string): void {
  const journal = new Uint8Array(512);
  const header = new DataView(journal.buffer);
  journal.set([0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7]);
  header.setUint32(20, 512);
  header.setUint32(24, 4096);
  const aside = madeAside(at, journal);
  try {
    renameSync(aside, path + "-journal");
  } catch (e) {
    rmSync(aside, { force: true });
    const busy = ["EPERM", "EBUSY", "EACCES"].includes((e as NodeJS.ErrnoException).code ?? "");
    if (!(process.platform === "win32" && busy)) throw e;
  }
}

function madeAside(dir: string, bytes: Uint8Array): string {
  for (;;) {
    const aside = join(dir, `${LOCK}.${Array.from({ length: 4 }, () => ((Math.random() * 2 ** 32) >>> 0).toString(16).padStart(8, "0")).join("")}.making`);
    let fd: number;
    try {
      fd = openSync(aside, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL, 0o600);
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code === "EEXIST") continue;
      throw e;
    }
    try {
      if (bytes.length > 0) {
        let put = 0;
        while (put < bytes.length) {
          const n = writeSync(fd, bytes, put, bytes.length - put, put);
          if (n <= 0) throw new Error(`aside could not be written: ${put} of ${bytes.length} bytes`);
          put += n;
        }
        fsyncSync(fd);
      }
    } finally {
      closeSync(fd);
    }
    return aside;
  }
}

function syncDirectory(at: string): void {
  const dir = openSync(at, "r");
  try {
    fsyncSync(dir);
  } finally {
    closeSync(dir);
  }
}

function makeDirectory(at: string, was: string): void {
  mkdirSync(at, { recursive: true, mode: 0o700 });
  if (process.platform === "win32") return;
  for (let d = at; ; d = dirname(d)) {
    syncDirectory(d);
    if (d === was || dirname(d) === d) return;
  }
}

function resolved(dir: string): string {
  if (process.platform === "win32") return resolve(dir);
  const real = (path: string): string | undefined => {
    try {
      return realpathSync.native(path);
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code === "ENOENT") return undefined;
      throw e;
    }
  };
  let at = real(isAbsolute(dir) ? "/" : ".")!;
  const made: string[] = [];
  for (const part of dir.split("/")) {
    if (part === "" || part === ".") continue;
    if (part === "..") {
      if (made.length > 0) made.pop();
      else at = dirname(at);
      continue;
    }
    const next = made.length === 0 ? real(join(at, part)) : undefined;
    if (next !== undefined) at = next;
    else made.push(part);
  }
  return join(at, ...made);
}

function shared(dir: string): string | undefined {
  if (process.platform === "win32") {
    return /^\\\\(?![?.]\\)/.test(realpathSync.native(dir)) ? "a network share" : undefined;
  }
  if (FLOCK.has(process.platform)) return notLocal(dir);
  return REMOTE_MAGIC.get(Number(BigInt.asUintN(32, statfsSync(dir, { bigint: true }).type)));
}

const REMOTE_MAGIC = new Map<number, string>([
  [0x6969, "nfs"],
  [0x517b, "smb"],
  [0xff534d42, "cifs"],
  [0xfe534d42, "smb2"],
  [0x5346414f, "afs"],
  [0x6b414653, "afs"],
  [0x73757245, "coda"],
  [0x564c, "ncp"],
  [0x01021997, "9p"],
  [0x00c36400, "ceph"],
  [0x0bd00bd0, "lustre"],
  [0x47504653, "gpfs"],
  [0x01161970, "gfs2"],
  [0x7461636f, "ocfs2"],
  [0xaad7aaea, "panfs"],
  [0x19830326, "beegfs"],
  [0x20030528, "orangefs"],
  [0xbeefdead, "snfs"],
  [0x013111a8, "ibrix"],
  [0x786f4256, "vboxsf"],
  [0xbacbacbc, "vmhgfs"],
  [0x7c7c6673, "prl_fs"],
]);

function notLocal(dir: string): string | undefined {
  if (judgedByRoot(statfsSync(dir).type, statfsSync("/").type)) return (rootKind ??= [mountKind("/")])[0];
  return mountKind(dir);
}

export function judgedByRoot(type: number, root: number): boolean {
  return type !== 0 && type === root;
}

let rootKind: [string | undefined] | undefined;

function mountKind(dir: string): string | undefined {
  const dev = statSync(dir).dev;
  const real = realpathSync(dir);
  const { execFileSync } = process.getBuiltinModule("node:child_process") as typeof import("node:child_process");
  for (const line of execFileSync("/sbin/mount", { encoding: "utf8" }).split("\n")) {
    for (let at = line.indexOf(" on "); at >= 0; at = line.indexOf(" on ", at + 1)) {
      const m = /^(\/.*?)(?: type (\S+))? \(([^()]*)\)$/.exec(line.slice(at + 4));
      if (!m) continue;
      const [, where, typed, options] = m;
      if (real !== where && !real.startsWith(where.endsWith(sep) ? where : where + sep)) continue;
      let same = false;
      try {
        same = statSync(where).dev === dev;
      } catch {}
      if (!same) continue;
      const said = options.split(",").map((o) => o.trim());
      return said.includes("local") ? undefined : (typed ?? said[0]);
    }
  }
  return undefined;
}

class NodeFile implements File {
  #fd: number;

  constructor(fd: number) {
    this.#fd = fd;
  }

  read(into: Uint8Array, at: number): number {
    let got = 0;
    while (got < into.length) {
      const n = readSync(this.#fd, into, got, into.length - got, at + got);
      if (n === 0) break;
      got += n;
    }
    return got;
  }

  write(bytes: Uint8Array, at: number): number {
    let put = 0;
    while (put < bytes.length) {
      const n = writeSync(this.#fd, bytes, put, bytes.length - put, at + put);
      if (n <= 0) break;
      put += n;
    }
    return put;
  }

  size(): number {
    return fstatSync(this.#fd).size;
  }

  truncate(size: number): void {
    ftruncateSync(this.#fd, size);
  }

  flush(): void {
    fsyncSync(this.#fd);
  }

  close(): void {
    closeSync(this.#fd);
  }
}
