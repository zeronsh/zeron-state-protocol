import { relay, Space } from "./index.js";

export { Space };

export default relay({
  authenticate: async ({ credential, env }) => {
    if (env.JUDGE_MS) await new Promise((done) => setTimeout(done, Number(env.JUDGE_MS)));
    return !env.ACCESS_TOKEN || sameSecret(credential, env.ACCESS_TOKEN);
  },
});

export function sameSecret(given, secret) {
  const want = new TextEncoder().encode(secret);
  const got = typeof given === "string" ? new TextEncoder().encode(given) : new Uint8Array(given);
  return sameBytes(got, want);
}

export function sameBytes(got, want) {
  const same = got.length === want.length;
  return (equalBytes(want, same ? got : want) & same & (want.length > 0)) === 1;
}

function equalBytes(a, b) {
  if (typeof crypto.subtle.timingSafeEqual === "function") return crypto.subtle.timingSafeEqual(a, b);
  let differ = 0;
  for (let i = 0; i < a.length; i++) differ |= a[i] ^ b[i];
  return differ === 0;
}
