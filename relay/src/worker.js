// The smallest consumer of the relay: it serves whoever presents ACCESS_TOKEN, or anyone if none is set.
// Yours would check an account, a subscription, a JWT.

import { relay, Space } from "./index.js";

export { Space };

export default relay({
  // With JUDGE_MS, as tests set it, a verdict that takes so long, as a policy asking an account's service may.
  authenticate: async ({ credential, env }) => {
    if (env.JUDGE_MS) await new Promise((done) => setTimeout(done, Number(env.JUDGE_MS)));
    return !env.ACCESS_TOKEN || new TextDecoder().decode(credential) === env.ACCESS_TOKEN;
  },
});
