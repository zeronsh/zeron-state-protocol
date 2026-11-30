// Builds what a browser loads: dist/zsp.js, the worker it starts, and the node, side by side, as each finds the next by
// its own URL. `node build.ts [--test]`: with --test, the browser tests too, unminified.

import { build } from "esbuild";
import { copyFileSync, mkdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";

const here = fileURLToPath(new URL(".", import.meta.url));
const test = process.argv.includes("--test");
// Into dist, or with --out, wherever it says: as the browser tests each build their own, so that one run's build never
// cuts short what another's browser is loading.
const at = process.argv.indexOf("--out");
const out = at >= 0 ? process.argv[at + 1] : join(here, "dist");
mkdirSync(out, { recursive: true });

await build({
  absWorkingDir: here,
  entryPoints: { zsp: "src/browser.ts", worker: "src/worker.ts", ...(test ? { test: "test/browser.ts" } : {}) },
  outdir: out,
  bundle: true,
  format: "esm",
  platform: "browser",
  target: "es2022",
  minify: !test,
  sourcemap: test ? "inline" : false,
  external: ["node:*"],
  logLevel: "warning",
});
copyFileSync(join(here, "src", "node.wasm"), join(out, "node.wasm"));

if (!test) {
  for (const name of ["zsp.js", "worker.js", "node.wasm"]) {
    const bytes = readFileSync(join(out, name));
    console.log(`${name.padEnd(10)} ${(statSync(join(out, name)).size / 1024).toFixed(0).padStart(5)} KB, ${(gzipSync(bytes, { level: 9 }).length / 1024).toFixed(0).padStart(4)} KB gzipped`);
  }
}
