import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { Client, columns } from "../src/client.ts";
import { Node } from "../src/node.ts";
import { Store } from "../src/store.ts";
import { MemoryVolume } from "../src/volume.ts";
import { loadModule } from "../src/wasm.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const ROOT = fileURLToPath(new URL("../../", import.meta.url));
const BIN = process.env.ZSPD ?? join(ROOT, "build", process.platform === "win32" ? "zspd.exe" : "zspd");
const module = await loadModule(pathToFileURL(resolve(process.argv[2])));
const SEEDS = Number(process.argv[3] ?? 8);
const FIRST = Number(process.argv[4] ?? 1);
const TMP = mkdtempSync(join(tmpdir(), "zsp-store-"));
const owner = join(TMP, "owner");
const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();

const Row = { v: columns.bytes(16) };

function prng(seed: number) {
  let x = seed * 2654435761 + 1;
  return () => {
    x ^= x << 13;
    x ^= x >>> 17;
    x ^= x << 5;
    return (x >>> 0) / 4294967296;
  };
}

async function opened(volume: MemoryVolume): Promise<Node> {
  const settling = setInterval(() => volume.settle(), 1);
  try {
    const node = await Node.open({ volume, module, log: (level, text) => level === "error" && console.error(text) });
    node.onFailure = (e) => {
      throw e;
    };
    return node;
  } finally {
    clearInterval(settling);
  }
}

const sleep = (ms: number) => new Promise((done) => setTimeout(done, ms));
const same = (a: Uint8Array, b: Uint8Array) => a.length === b.length && a.every((x, i) => x === b[i]);

interface Written {
  value: Uint8Array;
  durable: boolean;
  lost?: boolean;
}

async function world(seed: number): Promise<{ steps: number; crashes: number; bytes: number }> {
  const random = prng(seed);
  const slow = seed % 3 !== 0;
  const patience = seed % 3 === 2 ? 0.01 : 0.5;
  const volume = new MemoryVolume({ slow });
  let node = await opened(volume);
  execFileSync(BIN, ["admit", owner, node.key, "1"]);
  if (!node.adopt(readFileSync(join(owner, space, "roster")))) throw new Error("the roster was not taken");
  let client = new Client({ connect: node.connect });
  const rows = new Map<string, Written[]>();
  let order = 0, crashes = 0, bytes = 0, steps = 0;

  const until = async (f: () => boolean) => {
    for (let i = 0; i < 2000 && !f(); i++) {
      if (slow && random() < patience) volume.settle();
      await sleep(1);
    }
    if (!f()) throw new Error(`seed ${seed}${slow ? " (slow)" : ""}: never, at step ${steps}, with ${[...rows.values()].flat().filter((x) => !x.durable && !x.lost).length} writes outstanding`);
  };
  await until(() => client.may(1, "write"));

  const check = async (when: string) => {
    let state: { rows: readonly { id: string; v?: Uint8Array }[]; status: string } | undefined;
    const w = client.window({ scope: 1, list: "l", table: Row, size: 0, from: "start" }, (s) => (state = s));
    await until(() => state !== undefined && state.status !== "loading");
    const seen = new Map(state!.rows.map((r) => [r.id, r.v]));
    for (const [id, written] of rows) {
      let last = -1;
      written.forEach((x, i) => x.durable && (last = i));
      const got = seen.get(id);
      if (last < 0 || !written[0].durable) continue;
      if (!got || !written.slice(last).some((x) => same(x.value, got))) {
        throw new Error(`seed ${seed}${slow ? " (slow)" : ""}, ${when}: row ${id} lost what was durable (${written.length} writes, the last durable ${last}, ${got ? "an older value" : "gone"})`);
      }
    }
    w.stop();
  };

  for (; steps < 150; steps++) {
    const r = random();
    if (r < 0.45) {
      const burst: [string, Written][] = [];
      const ids = [...rows.keys()];
      let room = 96 << 10;
      void client
        .write(1, (change) => {
          for (let n = 1 + Math.floor(random() * 6); n > 0 && room > 400; n--) {
            const size = Math.min(room - 400, random() < 0.3 ? 20000 + Math.floor(random() * 40000) : 1 + Math.floor(random() * 300));
            room -= size + 100;
            const value = Uint8Array.from({ length: size }, () => Math.floor(random() * 256));
            bytes += size;
            const id = ids.length > 0 && random() < 0.5 ? ids[Math.floor(random() * ids.length)] : change.insert(Row, "l", ++order, {});
            change.set(id, Row, { v: value });
            burst.push([id, { value, durable: false }]);
          }
        })
        .then(() => burst.forEach(([, x]) => !x.lost && (x.durable = true)));
      for (const [id, x] of burst) rows.set(id, [...(rows.get(id) ?? []), x]);
    } else if (r < 0.75) {
      await sleep(random() < 0.8 ? 0 : 1 + Math.floor(random() * 120));
    } else if (r < 0.9 && slow) {
      if (random() < patience) volume.settle();
    } else if (r < 0.93) {
      crashes++;
      for (const w of rows.values()) for (const x of w) if (!x.durable) x.lost = true;
      client.close();
      node.abandon();
      volume.crash();
      node = await opened(volume);
      client = new Client({ connect: node.connect });
      await until(() => client.may(1, "write"));
      await check("after a crash");
    }
  }
  await until(() => [...rows.values()].every((w) => w.every((x) => x.durable || x.lost)));
  await check("at the end");
  client.close();
  const settling = setInterval(() => volume.settle(), 1);
  await node.close();
  clearInterval(settling);
  return { steps, crashes, bytes };
}

let crashes = 0, bytes = 0;
const start = performance.now();
for (let seed = FIRST; seed < FIRST + SEEDS; seed++) {
  const w = await world(seed);
  crashes += w.crashes;
  bytes += w.bytes;
}
const { held, journaled, replayed } = Store.counts;
console.log(
  `${SEEDS} worlds, ${crashes} crashes, ${(bytes / 1048576).toFixed(0)} MB written, ${held} writes held for a file, ${journaled} journaled, ${replayed} replayed, in ${((performance.now() - start) / 1000).toFixed(1)} s`,
);
if (SEEDS >= 8 && (held === 0 || journaled === 0 || replayed === 0)) throw new Error("the ways round a file not yet open were not all taken");
rmSync(TMP, { recursive: true, force: true });
console.log("ok");
