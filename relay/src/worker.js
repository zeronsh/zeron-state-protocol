import { relay, Space } from "./index.js";

export { Space };

export default relay({
  authenticate: async ({ credential, env }) => {
    if (env.JUDGE_MS) await new Promise((done) => setTimeout(done, Number(env.JUDGE_MS)));
    return !env.ACCESS_TOKEN || new TextDecoder().decode(credential) === env.ACCESS_TOKEN;
  },
});
