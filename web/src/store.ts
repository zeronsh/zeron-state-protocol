import type { File, Volume } from "./volume.ts";

export const PAGE = 4096;
const AHEAD = 2;
const WRITTEN = 1, FORGOTTEN = 2, TRUNCATED = 3;
const HEAD = 13;
const EMPTY = new Uint8Array(0);

export type Kept = "device" | "space" | "keys" | "roster";
const KEPT: Kept[] = ["device", "space", "keys", "roster"];
const KEPT_MAGIC = 0x7a73706b;

interface Slot {
  file: File;
  generation: number;
  bytes?: Uint8Array;
  unsound?: boolean;
}

interface Held {
  bytes: Uint8Array;
  length: number;
  journaled: number;
  inJournal: boolean;
}

function segmentName(n: number): string {
  return n.toString(16).padStart(8, "0") + ".log";
}

function segmentNumber(name: string): number | undefined {
  const m = /^([0-9a-f]{8,})\.log$/.exec(name);
  return m ? parseInt(m[1], 16) : undefined;
}

const crcTable = (() => {
  const t = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[i] = c >>> 0;
  }
  return t;
})();

function crc32(bytes: Uint8Array): number {
  let c = 0xffffffff;
  for (let i = 0; i < bytes.length; i++) c = crcTable[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

function closing(f: File): void {
  try {
    f.close();
  } catch {
  }
}

function writeAll(file: File, bytes: Uint8Array, at: number, what: string): void {
  const put = file.write(bytes, at);
  if (put !== bytes.length) throw new Error(`${what} could not be written: ${put} of ${bytes.length} bytes`);
}

export class Store {
  readonly volume: Volume;
  readonly segment: number;
  #segments = new Map<number, File>();
  #opening = new Map<number, Promise<void>>();
  #held = new Map<number, Held>();
  #dropped = new Set<number>();
  #removing = new Map<number, number>();
  #dirty = new Set<File>();
  #tree!: File;
  #find!: File;
  #journal!: File;
  #journalEnd = 0;
  #kept = new Map<Kept, [Slot, Slot]>();
  #chain: Promise<void> = Promise.resolve();
  #closed = false;
  #abandoned = false;
  #isShut = false;
  #pagesDirty = false;
  #findDirty = false;
  static readonly counts = { held: 0, journaled: 0, replayed: 0 };
  onSettled?: () => void;
  failure?: unknown;

  private constructor(volume: Volume, segment: number) {
    this.volume = volume;
    this.segment = segment;
  }

  static async open(volume: Volume, segment: number): Promise<Store> {
    const s = new Store(volume, segment);
    const opened: File[] = [];
    const open = async (name: string, create: boolean) => {
      const f = await volume.open(name, create);
      if (f) opened.push(f);
      return f;
    };
    try {
      const names = await volume.list();
      for (const name of names) {
        const n = segmentNumber(name);
        if (n !== undefined) {
          const f = await open(name, false);
          if (f) s.#segments.set(n, f), s.#dirty.add(f);
        }
      }
      s.#tree = (await open("tree", true))!;
      s.#find = (await open("find", true))!;
      s.#journal = (await open("journal", true))!;
      await s.#replay(open);
      for (const what of KEPT) {
        const a = (await open(what + ".0", true))!;
        const b = (await open(what + ".1", true))!;
        const slots: [Slot, Slot] = [Store.#slot(a, what + ".0"), Store.#slot(b, what + ".1")];
        if (slots.every((x) => x.generation === 0) && slots.some((x) => x.unsound)) {
          throw new Error(`what is kept of the ${what} is in neither ${what}.0 nor ${what}.1 whole, though something is there: they are left as they are, and the store does not open (see README.md, on a store that will not open)`);
        }
        const latest = slots[0].generation >= slots[1].generation ? slots[0] : slots[1];
        if (latest.generation > 0) latest.file.flush();
        s.#kept.set(what, slots);
      }
    } catch (e) {
      for (const f of opened) closing(f);
      volume.close?.();
      throw e;
    }
    const last = Math.max(-1, ...s.#segments.keys());
    s.#ahead(last);
    return s;
  }

  static #slot(file: File, name: string): Slot {
    const size = file.size();
    if (size === 0) return { file, generation: 0 };
    const all = new Uint8Array(size);
    const got = file.read(all, 0);
    if (got < size) throw new Error(`${name} could not be read: ${got} of its ${size} bytes`);
    const v = new DataView(all.buffer);
    const length = size < 20 ? 0 : v.getUint32(12);
    if (size < 20 || v.getUint32(0) !== KEPT_MAGIC || 20 + length > size || v.getUint32(16 + length) !== crc32(all.subarray(4, 16 + length))) {
      return { file, generation: 0, unsound: true };
    }
    return { file, generation: v.getUint32(4) * 2 ** 32 + v.getUint32(8), bytes: all.slice(16, 16 + length) };
  }

  kept(what: Kept): { latest?: Uint8Array; before?: Uint8Array } {
    const [a, b] = this.#kept.get(what)!;
    const [hi, lo] = a.generation >= b.generation ? [a, b] : [b, a];
    return { latest: hi.bytes, before: lo.bytes };
  }

  keep(what: Kept, bytes: Uint8Array): void {
    if (this.failure !== undefined) throw new Error("storage has failed", { cause: this.failure });
    this.#failing(() => this.#keep(what, bytes));
  }

  #keep(what: Kept, bytes: Uint8Array): void {
    const [a, b] = this.#kept.get(what)!;
    const [hi, lo] = a.generation >= b.generation ? [a, b] : [b, a];
    const generation = hi.generation + 1;
    const out = new Uint8Array(16 + bytes.length + 4);
    const v = new DataView(out.buffer);
    v.setUint32(0, KEPT_MAGIC);
    v.setUint32(4, Math.floor(generation / 2 ** 32));
    v.setUint32(8, generation >>> 0);
    v.setUint32(12, bytes.length);
    out.set(bytes, 16);
    v.setUint32(16 + bytes.length, crc32(out.subarray(4, 16 + bytes.length)));
    writeAll(lo.file, out, 0, what);
    lo.file.truncate(out.length);
    lo.file.flush();
    lo.generation = generation;
    lo.bytes = bytes.slice();
  }

  #failing<T>(f: () => T): T {
    try {
      return f();
    } catch (e) {
      this.#failed(e);
      throw e;
    }
  }

  #failed(e: unknown): void {
    if (this.failure !== undefined) return;
    this.failure = e;
    this.onSettled?.();
  }

  logWrite(off: number, bytes: Uint8Array): boolean {
    if (this.failure !== undefined) return false;
    return this.#failing(() => this.#logWrite(off, bytes));
  }

  #logWrite(off: number, bytes: Uint8Array): boolean {
    const n = Math.floor(off / this.segment);
    const at = off % this.segment;
    if (n === 1) {
      const seg0 = this.#segments.get(0);
      if (seg0 && this.#dirty.has(seg0)) {
        seg0.flush();
        this.#dirty.delete(seg0);
      }
    }
    let f = this.#segments.get(n);
    if (!f && !this.#held.has(n) && this.volume.openNow && !this.#removing.has(n)) {
      f = this.volume.openNow(segmentName(n), true)!;
      this.#segments.set(n, f);
    }
    if (f) {
      const put = f.write(bytes, at);
      if (put !== bytes.length) {
        this.#failed(new Error(`${segmentName(n)} could not be written: ${put} of ${bytes.length} bytes`));
        return false;
      }
      this.#dirty.add(f);
    } else {
      this.#hold(n, at, bytes);
    }
    this.#ahead(n);
    return true;
  }

  #hold(n: number, at: number, bytes: Uint8Array): void {
    Store.counts.held++;
    let h = this.#held.get(n);
    if (!h) this.#held.set(n, (h = { bytes: new Uint8Array(Math.max(1 << 16, at + bytes.length)), length: 0, journaled: 0, inJournal: false }));
    if (at + bytes.length > h.bytes.length) {
      const grown = new Uint8Array(Math.max(at + bytes.length, h.bytes.length * 2));
      grown.set(h.bytes.subarray(0, h.length));
      h.bytes = grown;
    }
    if (at > h.length) h.bytes.fill(0, h.length, at);
    h.bytes.set(bytes, at);
    h.length = Math.max(h.length, at + bytes.length);
    h.journaled = Math.min(h.journaled, at);
    this.#openSegment(n);
  }

  #ahead(n: number): void {
    if (this.volume.openNow || this.#closed) return;
    for (let k = n + 1; k <= n + AHEAD; k++) this.#openSegment(k);
  }

  #openSegment(n: number): void {
    this.#dropped.delete(n);
    if (this.#segments.has(n) || this.#opening.has(n)) return;
    const opening = this.#after(async () => {
      if (this.failure !== undefined) return void this.#opening.delete(n);
      let f: File;
      try {
        f = (await this.volume.open(segmentName(n), true))!;
      } finally {
        this.#opening.delete(n);
      }
      if (this.#abandoned || this.failure !== undefined) {
        closing(f);
        return;
      }
      if (this.#dropped.delete(n)) {
        closing(f);
        await this.volume.remove(segmentName(n));
        return;
      }
      const h = this.#held.get(n);
      if (h) {
        try {
          writeAll(f, h.bytes.subarray(0, h.length), 0, segmentName(n));
          f.truncate(h.length);
          f.flush();
        } catch (e) {
          closing(f);
          throw e;
        }
        this.#segments.set(n, f);
        this.#forget(n, h);
        this.#held.delete(n);
        this.onSettled?.();
        return;
      }
      this.#segments.set(n, f);
    });
    this.#opening.set(n, opening);
  }

  #after(f: () => Promise<void>): Promise<void> {
    const next = this.#chain.then(() => (this.#abandoned ? undefined : f())).catch((e) => this.#failed(e));
    this.#chain = next;
    return next;
  }

  logRead(off: number, into: Uint8Array): boolean {
    return this.#failing(() => this.#logRead(off, into));
  }

  #logRead(off: number, into: Uint8Array): boolean {
    const n = Math.floor(off / this.segment);
    const at = off % this.segment;
    const h = this.#held.get(n);
    if (h) {
      if (at + into.length > h.length) return false;
      into.set(h.bytes.subarray(at, at + into.length));
      return true;
    }
    const f = this.#segments.get(n);
    return f !== undefined && f.read(into, at) === into.length;
  }

  logEnd(): number {
    return this.#failing(() => this.#logEnd());
  }

  #logEnd(): number {
    let end = 0;
    for (const [n, f] of this.#segments) {
      const size = f.size();
      if (size > 0) end = Math.max(end, n * this.segment + size);
    }
    for (const [n, h] of this.#held) if (h.length > 0) end = Math.max(end, n * this.segment + h.length);
    return end;
  }

  logDrop(n: number): void {
    if (this.failure !== undefined) return;
    this.#failing(() => this.#logDrop(n));
  }

  #logDrop(n: number): void {
    const h = this.#held.get(n);
    if (h) {
      this.#forget(n, h);
      this.#held.delete(n);
    }
    const f = this.#segments.get(n);
    if (f) {
      if (this.volume.removeNow && !this.#opening.has(n) && !this.#removing.has(n)) {
        closing(f);
        this.#dirty.delete(f);
        this.#segments.delete(n);
        this.volume.removeNow(segmentName(n));
        return;
      }
      if (f.size() > 0) {
        f.truncate(0);
        f.flush();
      }
      closing(f);
      this.#dirty.delete(f);
      this.#segments.delete(n);
      this.#removing.set(n, (this.#removing.get(n) ?? 0) + 1);
      this.#after(async () => {
        let ok = false;
        try {
          if (this.failure === undefined) await this.volume.remove(segmentName(n));
          ok = true;
        } finally {
          const k = this.#removing.get(n)! - 1;
          if (k > 0) this.#removing.set(n, k);
          else this.#removing.delete(n);
        }
        if (ok && this.#removing.size === 0 && this.#held.size === 0) this.onSettled?.();
      });
    } else if (this.#opening.has(n)) {
      this.#dropped.add(n);
    }
  }

  logTruncate(off: number): void {
    if (this.failure !== undefined) return;
    this.#failing(() => this.#logTruncate(off));
  }

  #logTruncate(off: number): void {
    const last = Math.floor(off / this.segment);
    for (const n of [...this.#segments.keys(), ...this.#held.keys()]) if (n > last) this.#logDrop(n);
    const h = this.#held.get(last);
    if (h && h.length > off % this.segment) {
      if (h.inJournal) {
        this.#record(TRUNCATED, last, off % this.segment);
        this.#journal.flush();
      }
      h.length = off % this.segment;
      h.journaled = Math.min(h.journaled, h.length);
    }
    const f = this.#segments.get(last);
    if (f && f.size() > off % this.segment) f.truncate(off % this.segment), this.#dirty.add(f);
  }

  logSync(): boolean {
    if (this.failure !== undefined) return false;
    try {
      for (const f of this.#dirty) f.flush();
      this.#dirty.clear();
      if (this.#held.size > 0) this.#journalHeld();
      return true;
    } catch (e) {
      this.#failed(e);
      return false;
    }
  }

  #record(kind: number, n: number, offset: number, part: Uint8Array = EMPTY): void {
    const entry = new Uint8Array(HEAD + part.length + 4);
    const v = new DataView(entry.buffer);
    v.setUint8(0, kind);
    v.setUint32(1, n);
    v.setUint32(5, offset);
    v.setUint32(9, part.length);
    entry.set(part, HEAD);
    v.setUint32(HEAD + part.length, crc32(entry.subarray(0, HEAD + part.length)));
    writeAll(this.#journal, entry, this.#journalEnd, "journal");
    this.#journalEnd += entry.length;
  }

  #journalHeld(): void {
    for (const [n, h] of this.#held) {
      if (h.journaled >= h.length) continue;
      this.#record(WRITTEN, n, h.journaled, h.bytes.subarray(h.journaled, h.length));
      Store.counts.journaled++;
      h.journaled = h.length;
      h.inJournal = true;
    }
    this.#journal.flush();
  }

  #forget(n: number, h: Held): void {
    if (this.#held.size === (this.#held.has(n) ? 1 : 0)) {
      if (this.#journalEnd > 0) {
        this.#journal.truncate(0);
        this.#journal.flush();
        this.#journalEnd = 0;
      }
    } else if (h.inJournal) {
      this.#record(FORGOTTEN, n, 0);
      this.#journal.flush();
    }
  }

  async #replay(open: (name: string, create: boolean) => Promise<File | undefined>): Promise<void> {
    const size = this.#journal.size();
    if (size === 0) return;
    const all = new Uint8Array(size);
    const got = this.#journal.read(all, 0);
    if (got < size) throw new Error(`journal could not be read: ${got} of its ${size} bytes`);
    const images = new Map<number, { bytes: Uint8Array; length: number }>();
    for (let at = 0; at + HEAD + 4 <= size; ) {
      const v = new DataView(all.buffer, at);
      const kind = v.getUint8(0), n = v.getUint32(1), offset = v.getUint32(5), length = v.getUint32(9);
      if (at + HEAD + length + 4 > size || v.getUint32(HEAD + length) !== crc32(all.subarray(at, at + HEAD + length))) break;
      if (kind === WRITTEN) {
        let image = images.get(n);
        if (!image) images.set(n, (image = { bytes: new Uint8Array(offset + length), length: 0 }));
        if (offset + length > image.bytes.length) {
          const grown = new Uint8Array(Math.max(offset + length, image.bytes.length * 2));
          grown.set(image.bytes.subarray(0, image.length));
          image.bytes = grown;
        }
        image.bytes.set(all.subarray(at + HEAD, at + HEAD + length), offset);
        image.length = Math.max(image.length, offset + length);
      } else if (kind === FORGOTTEN) {
        images.delete(n);
      } else if (kind === TRUNCATED) {
        const image = images.get(n);
        if (image) image.length = Math.min(image.length, offset);
      } else {
        break;
      }
      at += HEAD + length + 4;
    }
    for (const [n, image] of images) {
      let f = this.#segments.get(n);
      if (!f) this.#segments.set(n, (f = (await open(segmentName(n), true))!));
      writeAll(f, image.bytes.subarray(0, image.length), 0, segmentName(n));
      f.truncate(image.length);
      f.flush();
      Store.counts.replayed++;
    }
    this.#journal.truncate(0);
    this.#journal.flush();
  }

  pageRead(no: number, into: Uint8Array): boolean {
    return this.#failing(() => this.#tree.read(into, no * PAGE) === into.length);
  }

  pageWrite(no: number, bytes: Uint8Array): boolean {
    if (this.failure !== undefined) return false;
    const block = bytes.length === PAGE ? bytes : new Uint8Array(PAGE);
    if (block !== bytes) block.set(bytes);
    this.#pagesDirty = true;
    return this.#failing(() => {
      const put = this.#tree.write(block, no * PAGE);
      if (put !== PAGE) {
        this.#failed(new Error(`tree could not be written: ${put} of ${PAGE} bytes`));
        return false;
      }
      return true;
    });
  }

  pageSync(): boolean {
    if (this.failure !== undefined) return false;
    try {
      this.#tree.flush();
      this.#pagesDirty = false;
      return true;
    } catch (e) {
      this.#failed(e);
      return false;
    }
  }

  findRead(no: number, into: Uint8Array): boolean {
    return this.#find.read(into, no * PAGE) === into.length;
  }

  findWrite(no: number, bytes: Uint8Array): boolean {
    if (this.failure !== undefined) return false;
    this.#findDirty = true;
    return this.#find.write(bytes, no * PAGE) === bytes.length;
  }

  findSync(): boolean {
    if (this.failure !== undefined) return false;
    try {
      this.#find.flush();
      this.#findDirty = false;
      return true;
    } catch {
      return false;
    }
  }

  get settled(): boolean {
    return this.#held.size === 0 && this.#removing.size === 0;
  }

  abandon(): void {
    this.#abandoned = true;
    this.#closed = true;
  }

  letGo(): Promise<void> {
    this.#abandoned = true;
    this.#closed = true;
    this.#shut();
    return this.#chain;
  }

  closeNow(): Promise<void> {
    if (!this.#abandoned) {
      this.logSync();
      if (this.#pagesDirty) this.pageSync();
      if (this.#findDirty) this.findSync();
    }
    return this.letGo();
  }

  async close(): Promise<void> {
    this.#closed = true;
    await this.#chain;
    this.#shut();
  }

  #shut(): void {
    if (this.#isShut) return;
    this.#isShut = true;
    for (const f of this.#segments.values()) closing(f);
    this.#segments.clear();
    this.#dirty.clear();
    for (const [a, b] of this.#kept.values()) closing(a.file), closing(b.file);
    this.#kept.clear();
    closing(this.#tree);
    closing(this.#find);
    closing(this.#journal);
    this.volume.close?.();
  }
}
