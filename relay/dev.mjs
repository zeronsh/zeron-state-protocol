import { Miniflare } from "miniflare";
import { readFileSync } from "node:fs";
import { randomBytes } from "node:crypto";

const at = (name) => new URL(`src/${name}`, import.meta.url);
const text = (name) => readFileSync(at(name), "utf8");
const secret = process.env.RELAY_SECRET ?? randomBytes(32).toString("hex");
const r2 = !process.env.NO_R2;
const maker = randomBytes(16).toString("hex");

const relay = {
  modules: [
    { type: "ESModule", path: "worker.js", contents: text("worker.js") },
    { type: "ESModule", path: "index.js", contents: text("index.js") },
    { type: "ESModule", path: "storage.js", contents: text("storage.js") },
    { type: "CompiledWasm", path: "relay.wasm", contents: readFileSync(at("relay.wasm")) },
  ],
  compatibilityDate: "2026-01-01",
  bindings: {
    RELAY_SECRET: secret,
    ...(process.env.ACCESS_TOKEN && { ACCESS_TOKEN: process.env.ACCESS_TOKEN }),
    ...(process.env.STORAGE_LIMIT && { STORAGE_LIMIT: process.env.STORAGE_LIMIT }),
    ...(process.env.FULL_WAIT && { FULL_WAIT: process.env.FULL_WAIT }),
    ...(process.env.CACHE_BYTES && { CACHE_BYTES: process.env.CACHE_BYTES }),
    ...(process.env.PAGES_KEPT && { PAGES_KEPT: process.env.PAGES_KEPT }),
    ...(process.env.BLOCKS_KEPT && { BLOCKS_KEPT: process.env.BLOCKS_KEPT }),
    ...(process.env.QUIET_TAIL && { QUIET_TAIL: process.env.QUIET_TAIL }),
    ...(process.env.QUIET_MS && { QUIET_MS: process.env.QUIET_MS }),
    ...(process.env.HAND_BUDGET && { HAND_BUDGET: process.env.HAND_BUDGET }),
    ...(process.env.HAND_MOST && { HAND_MOST: process.env.HAND_MOST }),
    ...(process.env.JUDGE_MS && { JUDGE_MS: process.env.JUDGE_MS }),
    STATS: "1",
  },
  ...(r2 && { r2Buckets: ["STORE"] }),
  durableObjects: { SPACE: { className: "Space", useSQLite: true } },
};
const making = {
  name: "make",
  modules: [{
    type: "ESModule",
    path: "make.js",
    contents: `export default { async fetch(request, env) {
      if (request.headers.get("x-maker") !== env.MAKER) return new Response(null, { status: 404 });
      await env.STORE.put("made", "");
      await env.STORE.delete("made");
      return new Response("made");
    } };`,
  }],
  compatibilityDate: "2026-01-01",
  bindings: { MAKER: maker },
  r2Buckets: ["STORE"],
};

const mf = new Miniflare({
  port: Number(process.argv[2] ?? 0),
  host: process.argv[3] ?? "127.0.0.1",
  workers: r2 ? [relay, making] : [relay],
  ...(r2 && { r2Persist: process.env.PERSIST ?? false }),
  durableObjectsPersist: process.env.PERSIST ?? false,
});
const url = await mf.ready;
if (r2) {
  let made;
  try {
    const response = await mf.dispatchFetch("http://make/", { headers: { "MF-Route-Override": "make", "x-maker": maker } });
    made = response.ok ? null : `${response.status} ${await response.text()}`;
  } catch (e) {
    made = e?.cause ? `${e.message}: ${e.cause.message ?? e.cause}` : String(e?.message ?? e);
  }
  if (made !== null) {
    console.error(`dev.mjs: the bucket could not be made: ${made}`);
    await mf.dispose().catch(() => {});
    process.exit(1);
  }
}
const key = (await (await fetch(url)).text()).trim();
console.log(`${key} listening on ws://${url.host}`);
process.on("SIGTERM", async () => { await mf.dispose(); process.exit(0); });
