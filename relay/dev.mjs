// Runs the relay under workerd on this machine: node dev.mjs [port] [address]
import { Miniflare } from "miniflare";
import { readFileSync } from "node:fs";
import { randomBytes } from "node:crypto";

const at = (name) => new URL(`src/${name}`, import.meta.url);
const text = (name) => readFileSync(at(name), "utf8");
const secret = process.env.RELAY_SECRET ?? randomBytes(32).toString("hex");
const r2 = !process.env.NO_R2;
// Who may ask the bucket to be made: only this process, though the request comes in where anyone's might.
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
    ...(process.env.JUDGE_MS && { JUDGE_MS: process.env.JUDGE_MS }),
    STATS: "1",
  },
  // A bucket for what the objects' own storage does not keep, unless NO_R2 says to see what happens without one.
  ...(r2 && { r2Buckets: ["STORE"] }),
  durableObjects: { SPACE: { className: "Space", useSQLite: true } },
};
// The bucket's maker: a second worker beside the relay, bound to the same bucket. The relay is first, so whatever does
// not name the maker reaches the relay.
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
// The bucket is made before anyone is let in: workerd makes it, as it keeps all it keeps, with fsyncs on the one thread
// everything here runs on, and on a slow disk making it held up for seconds whoever reached the relay as the first
// space was first checkpointed. Its first put and delete are its making; nothing of them is left.
// It is made by a request, not through Miniflare's bindings for Node: those ask workerd synchronously, this process
// asleep in Atomics.wait the while, its event loop and so workerd's output unread; when workerd closed on the making,
// as it did at times on Windows CI's slow disks, all that was told was "fetch failed: other side closed", thrown where
// nothing caught it. Now what went wrong is said, beside what workerd and Miniflare said of it, and dev.mjs ends.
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
