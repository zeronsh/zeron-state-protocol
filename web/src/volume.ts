export class StoreLocked extends Error {
  override name = "StoreLocked";
}

export class Uncertain extends Error {
  override name = "Uncertain";
}

export interface File {
  read(into: Uint8Array, at: number): number;
  write(bytes: Uint8Array, at: number): number;
  size(): number;
  truncate(size: number): void;
  flush(): void;
  close(): void;
}

export interface Volume {
  list(): Promise<string[]>;
  open(name: string, create: boolean): Promise<File | undefined>;
  openNow?(name: string, create: boolean): File | undefined;
  remove(name: string): Promise<void>;
  removeNow?(name: string): void;
  close?(): void;
}

export class MemoryVolume implements Volume {
  #files = new Map<string, MemoryFile>();
  #waiting: (() => void)[] = [];
  slow = false;

  constructor({ slow = false } = {}) {
    this.slow = slow;
    if (!slow) this.openNow = (name, create) => this.#open(name, create);
  }

  openNow?: (name: string, create: boolean) => File | undefined;

  async list(): Promise<string[]> {
    return [...this.#files.keys()];
  }

  async open(name: string, create: boolean): Promise<File | undefined> {
    if (this.slow) await new Promise<void>((done) => this.#waiting.push(done));
    return this.#open(name, create);
  }

  #open(name: string, create: boolean): File | undefined {
    let f = this.#files.get(name);
    if (!f && create) this.#files.set(name, (f = new MemoryFile()));
    return f && new MemoryHandle(f);
  }

  async remove(name: string): Promise<void> {
    if (this.slow) await new Promise<void>((done) => this.#waiting.push(done));
    this.#files.delete(name);
  }

  get waiting(): number {
    return this.#waiting.length;
  }

  settle(): void {
    for (const done of this.#waiting.splice(0)) done();
  }

  crash(): void {
    for (const f of this.#files.values()) f.bytes = f.durable.slice(), (f.size = f.durable.length);
  }
}

class MemoryFile {
  bytes = new Uint8Array(0);
  size = 0;
  durable = new Uint8Array(0);
}

class MemoryHandle implements File {
  #f: MemoryFile;
  #open = true;

  constructor(f: MemoryFile) {
    this.#f = f;
  }

  #check(): MemoryFile {
    if (!this.#open) throw new Error("the file is closed");
    return this.#f;
  }

  read(into: Uint8Array, at: number): number {
    const f = this.#check();
    const n = Math.max(0, Math.min(into.length, f.size - at));
    into.set(f.bytes.subarray(at, at + n));
    return n;
  }

  write(bytes: Uint8Array, at: number): number {
    const f = this.#check();
    const end = at + bytes.length;
    if (end > f.bytes.length) {
      const grown = new Uint8Array(Math.max(end, f.bytes.length * 2));
      grown.set(f.bytes.subarray(0, f.size));
      f.bytes = grown;
    }
    if (at > f.size) f.bytes.fill(0, f.size, at);
    f.bytes.set(bytes, at);
    f.size = Math.max(f.size, end);
    return bytes.length;
  }

  size(): number {
    return this.#check().size;
  }

  truncate(size: number): void {
    const f = this.#check();
    if (size > f.size) this.write(new Uint8Array(size - f.size), f.size);
    f.size = size;
  }

  flush(): void {
    const f = this.#check();
    f.durable = f.bytes.slice(0, f.size);
  }

  close(): void {
    this.#open = false;
  }
}
