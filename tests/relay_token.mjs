import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const REPO = resolve(".");
registerHooks({
  resolve(spec, ctx, next) {
    if (spec === "cloudflare:workers") return { url: "mock:cf", shortCircuit: true };
    if (spec === "./relay.wasm") return { url: "mock:wasm", shortCircuit: true };
    return next(spec, ctx);
  },
  load(url, ctx, next) {
    if (url === "mock:cf") return { format: "module", shortCircuit: true, source: "export class DurableObject {}" };
    if (url === "mock:wasm") return { format: "module", shortCircuit: true, source: "export default null;" };
    return next(url, ctx);
  },
});
globalThis.WebSocketRequestResponsePair = class {};
const { sameSecret, sameBytes } = await import(pathToFileURL(join(REPO, "relay/src/worker.js")).href);

const bytes = (s) => new TextEncoder().encode(s);
const answers = () => {
  assert.equal(sameSecret(bytes("sesame"), "sesame"), true);
  assert.equal(sameSecret("sesame", "sesame"), true);
  assert.equal(sameSecret(bytes("sesamf"), "sesame"), false, "one byte wrong");
  assert.equal(sameSecret(bytes("Sesame"), "sesame"), false, "first byte wrong");
  assert.equal(sameSecret(bytes("sesame!"), "sesame"), false, "longer");
  assert.equal(sameSecret(bytes("sesam"), "sesame"), false, "shorter");
  assert.equal(sameSecret(bytes(""), "sesame"), false, "none");
  assert.equal(sameSecret(bytes("x".repeat(4096)), "sesame"), false, "far longer");
  assert.equal(sameSecret(bytes(""), ""), false, "an empty secret");
  assert.equal(sameSecret(bytes("x"), ""), false, "an empty secret");
  assert.equal(sameSecret(new Uint8Array([0xff]), "\ufffd"), false, "not UTF-8, which a decode would have made the secret");
};
const standIn = (f) => Object.defineProperty(crypto.subtle, "timingSafeEqual", { value: f, configurable: true, writable: true });
standIn(undefined);
answers();
console.log("ok   without timingSafeEqual, the relay's consumer lets in only who presents its ACCESS_TOKEN");

const secret = new Uint8Array(1 << 20).fill(0x73);
const lastWrong = secret.slice();
lastWrong[lastWrong.length - 1] ^= 1;
const firstWrong = secret.slice();
firstWrong[0] ^= 1;
const fastest = (given) => {
  let best = Infinity;
  for (let i = 0; i < 16; i++) {
    const start = performance.now();
    assert.equal(sameBytes(given, secret), false);
    best = Math.min(best, performance.now() - start);
  }
  return best;
};
fastest(lastWrong);
const last = fastest(lastWrong);
for (const [what, given] of [["wrong in its first byte", firstWrong], ["one byte long", secret.slice(0, 1)], ["empty", new Uint8Array()]]) {
  const took = fastest(given);
  assert.ok(took * 4 >= last, `a token ${what} refused in ${took} ms, one wrong in its last byte in ${last} ms`);
}
console.log("ok   without timingSafeEqual, a token is refused in the same time wherever it is wrong, whatever its length");

const compared = [];
standIn((a, b) => {
  if (a.byteLength !== b.byteLength) throw new TypeError("Input buffers must have the same byte length");
  compared.push(a.byteLength);
  let differ = 0;
  for (let i = 0; i < a.byteLength; i++) differ |= a[i] ^ b[i];
  return differ === 0;
});
answers();
assert.deepEqual(compared, [6, 6, 6, 6, 6, 6, 6, 6, 0, 0, 3]);
console.log("ok   with Workers' timingSafeEqual, every token is compared as the secret's length, whatever its own");
