// The smallest consumer of the relay: it serves whoever presents ACCESS_TOKEN, or anyone if none is set.
// Yours would check an account, a subscription, a JWT.

import { relay, Space } from "./index.js";

export { Space };

export default relay({
  // With JUDGE_MS, as tests set it, a verdict that takes so long, as a policy asking an account's service may.
  authenticate: async ({ credential, env }) => {
    if (env.JUDGE_MS) await new Promise((done) => setTimeout(done, Number(env.JUDGE_MS)));
    return !env.ACCESS_TOKEN || sameSecret(credential, env.ACCESS_TOKEN);
  },
});

/**
 * Whether what was presented is the secret, in time that says nothing of how much of it was right: compared whole, as
 * bytes, by the runtime's own constant-time compare where it has one. One of another length is compared too, the secret
 * with itself, so that nothing is learnt but that its length is not the secret's.
 */
export function sameSecret(given, secret) {
  const want = new TextEncoder().encode(secret);
  const got = typeof given === "string" ? new TextEncoder().encode(given) : new Uint8Array(given);
  const same = got.length === want.length;
  return equalBytes(want, same ? got : want) && same;
}

function equalBytes(a, b) {
  if (typeof crypto.subtle.timingSafeEqual === "function") return crypto.subtle.timingSafeEqual(a, b); // Workers'
  let differ = 0;
  for (let i = 0; i < a.length; i++) differ |= a[i] ^ b[i];
  return differ === 0;
}
