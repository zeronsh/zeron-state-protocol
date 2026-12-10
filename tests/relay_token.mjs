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

const counted = (array) => {
  const reads = new Array(array.length + 1).fill(0);
  const proxy = new Proxy(array, {
    get(target, key) {
      if (typeof key === "string" && /^\d+$/.test(key)) reads[Math.min(Number(key), array.length)]++;
      return Reflect.get(target, key);
    },
  });
  return { proxy, reads };
};
const secret = bytes("open sesame, and be quick");
const n = secret.length;
const guesses = [["right", secret.slice()], ["empty", new Uint8Array()], ["one byte", secret.slice(0, 1)], ["one short", secret.slice(0, -1)], ["one long", bytes("open sesame, and be quick!")], ["far longer", new Uint8Array(4 * n)]];
for (let at = 0; at < n; at++) {
  const wrong = secret.slice();
  wrong[at] ^= 1;
  guesses.push([`wrong at byte ${at}`, wrong]);
}
for (const [what, guess] of guesses) {
  const want = counted(secret.slice());
  const got = counted(guess);
  assert.equal(sameBytes(got.proxy, want.proxy), what === "right", what);
  const same = guess.length === n;
  assert.deepEqual(want.reads, [...new Array(n).fill(same ? 1 : 2), 0], `${what}: the secret's bytes read ${want.reads}`);
  assert.deepEqual(got.reads, [...new Array(guess.length).fill(same ? 1 : 0), 0], `${what}: the guess's bytes read ${got.reads}`);
}
console.log("ok   without timingSafeEqual, every byte of the secret is read, wherever a guess is wrong and whatever its length");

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
