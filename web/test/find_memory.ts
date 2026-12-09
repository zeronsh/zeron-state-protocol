import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Client, columns, type Column } from "../src/client.ts";
import { where } from "../src/ask.ts";
import { Node } from "../src/node.ts";
import { MemoryVolume } from "../src/volume.ts";
import { loadModule } from "../src/wasm.ts";
import { BIN } from "./procs.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const TMP = mkdtempSync(join(tmpdir(), "zsp-find-"));
const owner = join(TMP, "owner");
const space = execFileSync(BIN, ["create", owner], { encoding: "utf8" }).trim();
const node = await Node.open({ volume: new MemoryVolume(), module: await loadModule(), log: () => {} });
execFileSync(BIN, ["admit", owner, node.key, "1"]);
node.adopt(readFileSync(join(owner, space, "roster")));
const client = new Client({ connect: node.connect });
while (!client.may(1, "write")) await new Promise((done) => setTimeout(done, 1));

const COLUMNS = 70, ROWS = 4000;
const table: Record<string, Column<number>> = {};
for (let k = 0; k < COLUMNS; k++) table["c" + k] = columns.number(16 + k);
for (let i = 0; i < ROWS; i += 500) {
  await client.write(1, (change) => {
    for (let r = i; r < i + 500; r++) {
      const values: Record<string, number> = {};
      for (let k = 0; k < COLUMNS; k++) values["c" + k] = (r * (k + 7)) % 997;
      change.insert(table, "rows", r, values);
    }
  });
}
const ask = (k: number) => client.fetch({ scope: 1, table, where: where.over("c" + k, 500), order: ["c" + k], limit: 10 });
const FIRST = 40;
for (let k = 0; k < FIRST; k++) assert.equal((await ask(k)).rows.length, 10);
const before = node.heap;
for (let k = FIRST; k < COLUMNS; k++) assert.equal((await ask(k)).rows.length, 10);
const grown = (node.heap - before) / 1024;
console.log(`${COLUMNS - FIRST} more columns made an index of: the node uses ${grown.toFixed(0)} KiB more, in ${(node.memory / 1048576).toFixed(1)} MB`);
assert(grown < 64, `${grown.toFixed(0)} KiB more: what making an index takes is not given back`);
client.close();
await node.close();
rmSync(TMP, { recursive: true, force: true });
console.log("ok");
