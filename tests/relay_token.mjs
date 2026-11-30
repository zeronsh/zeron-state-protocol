// The relay's smallest consumer, relay/src/worker.js, lets in whoever presents ACCESS_TOKEN: compared in time that says
// nothing of how much of it was right. Here what it answers, for the right one, a wrong one of its length, one longer and
// one shorter, and none. Run by ./x test.
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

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
const { sameSecret } = await import(pathToFileURL(join(REPO, "relay/src/worker.js")).href);

const bytes = (s) => new TextEncoder().encode(s);
assert.equal(sameSecret(bytes("sesame"), "sesame"), true);
assert.equal(sameSecret("sesame", "sesame"), true);
assert.equal(sameSecret(bytes("sesamf"), "sesame"), false, "one byte wrong");
assert.equal(sameSecret(bytes("sesame!"), "sesame"), false, "longer");
assert.equal(sameSecret(bytes("sesam"), "sesame"), false, "shorter");
assert.equal(sameSecret(bytes(""), "sesame"), false, "none");
assert.equal(sameSecret(new Uint8Array([0xff]), "�"), false, "not UTF-8, which a decode would have made the secret");
console.log("ok   the relay's consumer lets in only who presents its ACCESS_TOKEN, compared whole");
