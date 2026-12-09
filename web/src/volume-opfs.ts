import { StoreLocked, type File, type Volume } from "./volume.ts";

interface SyncHandle {
  read(into: Uint8Array, options: { at: number }): number;
  write(bytes: Uint8Array, options: { at: number }): number;
  getSize(): number;
  truncate(size: number): void;
  flush(): void;
  close(): void;
}

export const HELD_WITHIN = 2000;
const LONGEST_WAIT = 250;

const HELD = new Set(["NoModificationAllowedError", "InvalidStateError"]);

export async function take<H>(name: string, open: () => Promise<H>, wait: (ms: number) => Promise<boolean>, within = HELD_WITHIN): Promise<H> {
  let since: number | undefined;
  for (let delay = 1; ; delay = Math.min(delay * 2, LONGEST_WAIT)) {
    try {
      return await open();
    } catch (e) {
      if (!HELD.has((e as { name?: unknown } | null)?.name as string)) throw e;
      const now = performance.now();
      const until = (since ??= now) + within;
      if (now >= until) {
        throw new StoreLocked(`the store's file ${name} is held by something else, and was not let go of in ${within / 1000} s: another tab of this site may hold it, or the browser, until it is restarted`, { cause: e });
      }
      if (!(await wait(Math.min(delay, until - now)))) throw e;
    }
  }
}

export function storePath(name: string): string {
  const parts = name.split("/").filter(Boolean);
  if (parts.length === 0 || parts.some((p) => p === "." || p === ".." || p.includes("\\"))) throw new RangeError(`no store is named ${JSON.stringify(name)}`);
  return parts.join("/");
}

export class OpfsVolume implements Volume {
  #dir: FileSystemDirectoryHandle;
  #closed = false;
  #waits = new Set<{ timer: ReturnType<typeof setTimeout>; done: (waited: boolean) => void }>();
  #files = new Set<OpfsFile>();
  steps = 0;
  onStep?: () => void;
  failures = 0;

  private constructor(dir: FileSystemDirectoryHandle) {
    this.#dir = dir;
  }

  static async at(path: string): Promise<OpfsVolume> {
    let dir = await navigator.storage.getDirectory();
    for (const part of path.split("/").filter(Boolean)) dir = await dir.getDirectoryHandle(part, { create: true });
    return new OpfsVolume(dir);
  }

  async list(): Promise<string[]> {
    const names: string[] = [];
    for await (const [name, handle] of (this.#dir as unknown as AsyncIterable<[string, FileSystemHandle]>)) {
      if (handle.kind === "file") names.push(name);
    }
    this.#stepped();
    return names;
  }

  async open(name: string, create: boolean): Promise<File | undefined> {
    let handle: FileSystemFileHandle;
    try {
      handle = await this.#step(this.#dir.getFileHandle(name, { create }));
    } catch (e) {
      if ((e as DOMException).name === "NotFoundError") return undefined;
      throw e;
    }
    const file = handle as unknown as { createSyncAccessHandle(): Promise<SyncHandle> };
    const h = await take(name, () => this.#step(file.createSyncAccessHandle()), (ms) => this.#wait(ms));
    if (this.#closed) {
      h.close();
      throw new Error("the store was let go of as its file " + name + " was opened");
    }
    const f = new OpfsFile(h, () => this.#files.delete(f), () => void this.failures++);
    this.#files.add(f);
    return f;
  }

  #step<T>(p: Promise<T>): Promise<T> {
    return p.finally(() => this.#stepped());
  }

  #stepped(): void {
    this.steps++;
    this.onStep?.();
  }

  #wait(ms: number): Promise<boolean> {
    if (this.#closed) return Promise.resolve(false);
    return new Promise((done) => {
      const w = { timer: setTimeout(() => (this.#waits.delete(w), done(true)), ms), done };
      this.#waits.add(w);
    });
  }

  close(): void {
    this.#closed = true;
    for (const w of this.#waits) clearTimeout(w.timer), w.done(false);
    this.#waits.clear();
    for (const f of [...this.#files]) {
      try {
        f.close();
      } catch {
      }
    }
  }

  async remove(name: string): Promise<void> {
    try {
      await take(name, () => this.#step(this.#dir.removeEntry(name)), (ms) => this.#wait(ms));
    } catch (e) {
      if ((e as DOMException).name !== "NotFoundError") throw e;
    }
  }
}

class OpfsFile implements File {
  #h: SyncHandle;
  #closed: () => void;
  #failed: () => void;

  constructor(h: SyncHandle, closed: () => void, failed: () => void) {
    this.#h = h;
    this.#closed = closed;
    this.#failed = failed;
  }

  #change<T>(f: () => T): T {
    try {
      return f();
    } catch (e) {
      this.#failed();
      throw e;
    }
  }

  read(into: Uint8Array, at: number): number {
    return this.#h.read(into, { at });
  }

  write(bytes: Uint8Array, at: number): number {
    return this.#change(() => {
      let put = 0;
      while (put < bytes.length) {
        const n = this.#h.write(bytes.subarray(put), { at: at + put });
        if (n <= 0) throw new Error("the file system would take no more");
        put += n;
      }
      return put;
    });
  }

  size(): number {
    return this.#h.getSize();
  }

  truncate(size: number): void {
    this.#change(() => this.#h.truncate(size));
  }

  flush(): void {
    this.#change(() => this.#h.flush());
  }

  close(): void {
    this.#closed();
    this.#h.close();
  }
}
