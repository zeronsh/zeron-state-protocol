// What a node keeps, laid out in a volume: the log in segments, the trees' pages, the questions' index, and a few small
// things kept whole. The node reads and writes all of it synchronously; a browser opens files only in its own time.
//
// So segments are opened ahead of need. Should the log outrun that, what is written to a segment not yet open is held
// here; and should it have to be durable before the segment is open, it is put in the journal, which is always open, and
// written where it belongs when the segment is. The journal says only what is held: when a segment's file has what was
// held of it, or it is dropped or cut short, the journal says so before anything more is done to it, and is emptied when
// nothing is held. At the next start it is played first, into the files of what was still held, and nothing else.
// Nothing said to be durable ever is not, and nothing let go of comes back.

import type { File, Volume } from "./volume.ts";

export const PAGE = 4096; // as zsp.PAGE_SIZE and find.PAGE_SIZE
const AHEAD = 2; // segments opened before they are needed
const WRITTEN = 1, FORGOTTEN = 2, TRUNCATED = 3; // what an entry of the journal says
const HEAD = 13; // of an entry
const EMPTY = new Uint8Array(0);

/** Small things, each kept whole: written to whichever of two files does not hold the latest, so a torn write loses nothing. */
export type Kept = "device" | "space" | "keys" | "roster";
const KEPT: Kept[] = ["device", "space", "keys", "roster"];
const KEPT_MAGIC = 0x7a73706b; // "zspk"

interface Slot {
  file: File;
  generation: number;
  bytes?: Uint8Array;
  unsound?: boolean; // something is there, and it is not a thing kept whole: torn, or the disk's damage
}

// A segment written to before its file was open.
interface Held {
  bytes: Uint8Array;
  length: number;
  journaled: number; // how much of it the journal has, from the start: what is written there next is journaled from here
  inJournal: boolean; // whether the journal says anything of it, so must say when it is held no longer
}

function segmentName(n: number): string {
  // Eight hex digits, and more when there are more, as host/ names them.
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

// Closes a file, whatever it throws: one that cannot be closed is let go of all the same, and keeps no other open.
function closing(f: File): void {
  try {
    f.close();
  } catch {
    // nothing more can be done with it
  }
}

function writeAll(file: File, bytes: Uint8Array, at: number, what: string): void {
  const put = file.write(bytes, at);
  if (put !== bytes.length) throw new Error(`${what} could not be written: ${put} of ${bytes.length} bytes`);
}

export class Store {
  readonly volume: Volume;
  /** How long a segment is, as the node says. */
  readonly segment: number;
  #segments = new Map<number, File>();
  #opening = new Map<number, Promise<void>>();
  #held = new Map<number, Held>();
  #dropped = new Set<number>(); // while being opened
  #removing = new Map<number, number>(); // segments whose files are to be removed, and how many times, not yet done
  #dirty = new Set<File>();
  #tree!: File;
  #find!: File;
  #journal!: File;
  #journalEnd = 0;
  #kept = new Map<Kept, [Slot, Slot]>();
  #chain: Promise<void> = Promise.resolve(); // removals and openings, in the order they were asked for
  #closed = false;
  #abandoned = false;
  #isShut = false; // its files closed
  #pagesDirty = false; // written since they were last made durable
  #findDirty = false;
  /** How often the ways round a file not yet open were taken: for tests, which must see that they were. */
  static readonly counts = { held: 0, journaled: 0, replayed: 0 };
  /** Called when something that was waiting for a file is done, should anyone want to know. */
  onSettled?: () => void;
  /**
   * What went wrong, in the background or as the node asked for something: from then on nothing more is written, dropped,
   * cut short or made durable, and the node, told by `onSettled`, stops. Set by `#failed`, once.
   */
  failure?: unknown;

  private constructor(volume: Volume, segment: number) {
    this.volume = volume;
    this.segment = segment;
  }

  static async open(volume: Volume, segment: number): Promise<Store> {
    const s = new Store(volume, segment);
    // Whatever it opened is closed should opening fail: each file holds itself until closed, as a browser's do, and would
    // keep the next to open the store from it.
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
          // What was written to it before a process was killed may be in the system's keeping rather than the disk's, and
          // what the node finds there it counts as durable once a sync says so: so the next sync makes it so.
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
        // Kept in neither soundly, yet something is there: not nothing kept. Taken for nothing, as it was, a device's
        // secret was made anew in its place, the device lost for good to every space it was in, and keys or a roster
        // kept anew would be written over what is there. So the store does not open, and leaves both as they are.
        if (slots.every((x) => x.generation === 0) && slots.some((x) => x.unsound)) {
          throw new Error(`what is kept of the ${what} is in neither ${what}.0 nor ${what}.1 whole, though something is there: they are left as they are, and the store does not open (see docs/web.md, on a store that will not open)`);
        }
        // The latest may be in the system's keeping, rather than the disk's, should a process have been killed as it kept it:
        // made durable before the next is kept over the one before it, which may be the only one the disk has.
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

  // ---------------------------------------------------------------- kept

  // A kept file: magic (4) ‖ generation (8) ‖ length (4) ‖ bytes ‖ crc (4) of all after the magic.
  // Nothing there is nothing kept; a read that gives less than the file holds fails, as one that throws does: it says
  // nothing of what is there.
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

  /** The latest of a kind kept, and the one before it. */
  kept(what: Kept): { latest?: Uint8Array; before?: Uint8Array } {
    const [a, b] = this.#kept.get(what)!;
    const [hi, lo] = a.generation >= b.generation ? [a, b] : [b, a];
    return { latest: hi.bytes, before: lo.bytes };
  }

  /** Keeps something whole, durably, the one it replaces becoming the one before. */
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

  // ---------------------------------------------------------------- the log

  // Storage has failed should f throw, and what it threw is thrown on.
  #failing<T>(f: () => T): T {
    try {
      return f();
    } catch (e) {
      this.#failed(e);
      throw e;
    }
  }

  // Nothing more is done, once anything has failed, and the node is told so, to stop: a store left as it was is one that
  // its next start finds as a crash would have left it.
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
      // Make segment 0 durable before segment 1 receives any bytes (on Node POSIX openNow already synced the directory
      // when segment 0 was made; on Windows flush persists both file and NTFS entry; on OPFS it flushes segment 0's
      // handle before segment 1 is written). Otherwise a crash before the first checkpoint can leave segment 0 empty or
      // absent while segment 1 has bytes, which store_header cannot distinguish from a damaged store whose tree and
      // earliest segment were lost. Only 0 -> 1 needs this: once segment 0 is durable, any later roll either still has
      // segment 0 on disk or has a checkpoint header past it.
      const seg0 = this.#segments.get(0);
      if (seg0 && this.#dirty.has(seg0)) {
        seg0.flush();
        this.#dirty.delete(seg0);
      }
    }
    let f = this.#segments.get(n);
    // Opened at once where it can be, unless its file is yet to be removed: then held, and opened after, in order.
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
    if (at > h.length) h.bytes.fill(0, h.length, at); // as a file reads where nothing was written since it was cut short
    h.bytes.set(bytes, at);
    h.length = Math.max(h.length, at + bytes.length);
    h.journaled = Math.min(h.journaled, at); // the log only grows, but should anything be written over, it is journaled again
    this.#openSegment(n);
  }

  // Opens segments before they are needed, where opening is not immediate.
  #ahead(n: number): void {
    if (this.volume.openNow || this.#closed) return;
    for (let k = n + 1; k <= n + AHEAD; k++) this.#openSegment(k);
  }

  #openSegment(n: number): void {
    // Wanted again: what was dropped while being opened is not, now, and what is opened is for this.
    this.#dropped.delete(n);
    if (this.#segments.has(n) || this.#opening.has(n)) return;
    const opening = this.#after(async () => {
      // Nothing more is opened, made or written once storage has failed, as it may have before this one's turn came: as a
      // crash would have left it.
      if (this.failure !== undefined) return void this.#opening.delete(n);
      let f: File;
      try {
        f = (await this.volume.open(segmentName(n), true))!;
      } finally {
        this.#opening.delete(n); // opened or not: should it be wanted again, it is opened again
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
        // What was held is written where it belongs; once that is durable the journal need not say it, and must not,
        // before anything else is written to the file, or a replay would write it over what came after. Should that fail,
        // the file is closed, for nothing else would close it, and what was held is held still.
        try {
          writeAll(f, h.bytes.subarray(0, h.length), 0, segmentName(n));
          f.truncate(h.length);
          f.flush();
        } catch (e) {
          closing(f);
          throw e;
        }
        // The file has it all: it is the store's from now on, to be closed with it, whatever the journal can be told. Held
        // until the journal is told it is not, so that what is in memory is as the next start would find it.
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

  // Runs file operations one after another, so that a removal and a making of one name are done in the order asked; and
  // none at all once the store is let go of, for the files may be another's by then.
  #after(f: () => Promise<void>): Promise<void> {
    const next = this.#chain.then(() => (this.#abandoned ? undefined : f())).catch((e) => this.#failed(e));
    this.#chain = next;
    return next;
  }

  // Whether all of it is there; a read that fails throws, and fails the store, as a write that fails does: it is never
  // taken for one of nothing there, which would have the store open short and cut the log where it began.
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

  // Where the log ends. Should a file not say how long it is, storage has failed, and nothing more is written; and it
  // throws, so that where the log ends is said to be unknown (-1 to the node): never taken for a log that ends sooner.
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
    if (this.failure !== undefined) return; // as it was, as a crash before this would have left it
    this.#failing(() => this.#logDrop(n));
  }

  #logDrop(n: number): void {
    const h = this.#held.get(n);
    if (h) {
      // Dropped once the journal says so: should it not, it is held still, as the next start would find it.
      this.#forget(n, h);
      this.#held.delete(n);
    }
    const f = this.#segments.get(n);
    if (f) {
      // Removed at once where the platform can, so it is gone and its directory synced before logSync returns. Where
      // removal is asynchronous, empty and flush the file before closing it so a crash before volume.remove completes
      // cannot resurrect the dropped segment's bytes.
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
          if (this.failure === undefined) await this.volume.remove(segmentName(n)); // else left, as a crash would leave it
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
      // Cut short once the journal says so: should it not, it is as long as the next start would find it.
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

  // Entries of the journal: kind (1) ‖ segment (4) ‖ offset (4) ‖ length (4) ‖ bytes ‖ crc (4) of all before it. Bytes
  // written at an offset of a held segment; a segment no longer held, whose file has all of it or which is dropped; or a
  // held segment cut short at an offset, and no bytes.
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

  // A segment is to be held no longer, and is let go of once this is done. With nothing else held the journal says nothing;
  // else it says that this one is not, durably, if it ever said it was.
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

  // Puts what the journal holds where it belongs: at the start, before anything reads the log. What it says is played in
  // memory, and only what was still held at the end is written, to its segment, whole.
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
      if (at + HEAD + length + 4 > size || v.getUint32(HEAD + length) !== crc32(all.subarray(at, at + HEAD + length))) break; // torn: never said to be durable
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
        break; // what this does not know it did not write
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

  // ---------------------------------------------------------------- pages

  // Whether the page is there, whole; a read that fails throws, and fails the store, as a write that fails does: never
  // taken for a page that is not there, which the node would take for a store never written down.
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

  // A checkpoint, which counts on the log being durable as far as it says: never once anything has failed, as a sync of
  // the log is not, for what failed may have been some of that.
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

  // The questions' index can always be made again, so its own failures fail nothing else; but nothing more is written to
  // a store that has failed.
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
      return false; // it can always be made again
    }
  }

  /** Whether everything written is where it belongs, rather than held or journaled. */
  get settled(): boolean {
    return this.#held.size === 0 && this.#removing.size === 0;
  }

  /** Writes nothing more, ever, as a machine that has lost its power does not. For tests. */
  abandon(): void {
    this.#abandoned = true;
    this.#closed = true;
  }

  /**
   * Closes every file it has open now, making nothing more durable, for storage has failed: what is being opened is closed
   * as it comes, and nothing more is opened or removed. Resolves once nothing is being opened or removed either, and so no
   * file of the store is held: only then may another open it, though whoever is to be told it failed may be told at once.
   */
  letGo(): Promise<void> {
    this.#abandoned = true;
    this.#closed = true;
    this.#shut();
    return this.#chain;
  }

  /**
   * Makes durable what was written, and closes every file at once, as a worker about to be stopped must, for it cannot
   * wait: what is being opened is closed as it comes, and nothing more is opened or removed. Resolves as `letGo` does.
   */
  closeNow(): Promise<void> {
    if (!this.#abandoned) {
      // What fails here fails as it would at the next sync: nothing said to be durable depends on it, and every file is
      // closed whatever it does.
      this.logSync();
      if (this.#pagesDirty) this.pageSync();
      if (this.#findDirty) this.findSync();
    }
    return this.letGo();
  }

  /** Closes every file, once whatever was being opened or removed is done. */
  async close(): Promise<void> {
    this.#closed = true;
    await this.#chain;
    this.#shut();
  }

  // Closes every file it has, once, whichever way it is let go of; and lets go of the volume, which gives up waiting for
  // any file being opened.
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
