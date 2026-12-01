// By Claude reviewer 3 (bda6db37), reviewing #174. Run: node resurrect.ts <absolute path to a checkout root>.
// Before #174: "reopened: logEnd 6000 RESURRECTED…" (bytes at 4096: [1, 8, 15, 22]); on #174: "logEnd 1000 nothing past the cut".
// Backlog: fold into web/test/store_cases.ts, asserting t.logEnd() === 1000 and logRead(4096) false.
//
// A browser's volume (removal in its own time): the log cut back into segment 0, segment 1 dropped, synced; power lost
// before the removal is done. Does segment 1's cut tail come back as log?
const root = process.argv[2];
const { Store } = await import(root + "/web/src/store.ts");
const { MemoryVolume } = await import(root + "/web/src/volume.ts");
const SEG = 4096;
const v = new MemoryVolume({ slow: true });
const pump = async <T>(p: Promise<T>): Promise<T> => {
  let done = false, out: T;
  p.then((x) => ((out = x), (done = true)));
  while (!done) { v.settle(); await new Promise((r) => setTimeout(r, 1)); }
  return out!;
};
const s = await pump(Store.open(v, SEG));
const bytes = new Uint8Array(6000).map((_, i) => (i * 7 + 1) & 255);
s.logWrite(0, bytes.subarray(0, SEG));
s.logWrite(SEG, bytes.subarray(SEG));
await pump((async () => { while (!s.settled) await new Promise((r) => setTimeout(r, 1)); })());
s.logSync();
console.log("before cut: logEnd", s.logEnd());
for (const name of await v.list()) { const f = await pump(v.open(name, false)); console.log("  before cut:", name, f?.size()); f?.close?.(); }
const remove = v.remove.bind(v);
v.remove = () => new Promise<void>(() => {}); // power goes before any removal is done
s.logTruncate(1000); // a step undone: segment 1 dropped, segment 0 cut short
s.logSync();
console.log("after cut, synced: logEnd", s.logEnd(), "removals waiting", v.waiting);
v.crash(); // power lost before the removal was let through
for (const name of await v.list()) { const f = v.openNow ? v.openNow(name, false) : await pump(v.open(name, false)); console.log("  after crash:", name, f?.size()); }
s.abandon?.();
v.remove = remove;
const t = await pump(Store.open(v, SEG));
const end = t.logEnd();
const back = new Uint8Array(16);
console.log("reopened: logEnd", end, end > 1000 ? "RESURRECTED: segment 1's cut bytes are log again" : "nothing past the cut");
if (end > 1000) console.log("  reads at 4096:", t.logRead(4096, back), back.slice(0, 4));
