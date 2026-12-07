// Web devices against a zspd device through the relay as Rivet actors, held to web/test/live.ts as they are through
// zspd's relay and the Durable Object (web/test/end_to_end.ts): a web device first, then a zspd device first. test.py
// runs this, with the relay it started: `RELAY_KEY=… RELAY_URL=… node relay/rivet/web.ts`. RELAY_URL is a space's
// address with its key left empty (rvt-key=), which is each space's id: test.py's Rivet.url("").

import { join } from "node:path";
import { Client } from "../../web/src/client.ts";
import type { Connect, Wire } from "../../web/src/node.ts";
import { open } from "../../web/src/nodejs.ts";
import { live } from "../../web/test/live.ts";
import { cleanUp, eventually, exists, node, stopAll, TMP, token, zspd, zspdConnect } from "../../web/test/procs.ts";

const key = process.env.RELAY_KEY ?? "", url = process.env.RELAY_URL ?? "";
if (!/^[0-9a-f]{64}$/.test(key) || !url.includes("rvt-key=&")) throw new Error("say the relay: RELAY_KEY, and RELAY_URL with rvt-key= empty");

// Pipes that can be broken, as a crash of the pipe breaks them: as web/test/end_to_end.ts has them.
class Pipes {
  #open = new Set<{ wire: Wire; closed: () => void }>();

  wrap(connect: Connect): Connect {
    return (receive, closed) => {
      const wire = connect(receive, closed);
      if (!wire) return undefined;
      const entry = { wire, closed };
      this.#open.add(entry);
      return {
        send: (data) => wire.send(data),
        close: () => {
          this.#open.delete(entry);
          wire.close();
        },
      };
    };
  }

  break(): void {
    for (const e of [...this.#open]) {
      this.#open.delete(e);
      e.wire.close();
      e.closed();
    }
  }
}

// A space as live.ts wants it, of a zspd device and a web device, `first` being a's: scope 1, and scope 2 signed, in
// which b may vouch; a goes by "ann" and b by "bob". As web/test/end_to_end.ts's space() makes it: the owner is zspd's,
// and is a when zspd's is first, and else runs only to tell the others who belongs.
async function space(name: string, first: "web" | "zspd") {
  const owner = join(TMP, name + "-owner");
  const sid = zspd("create", owner);
  const relay = { key, url: url.replace("rvt-key=&", `rvt-key=${sid}&`) }; // the space's actor
  zspd("relay", owner, relay.key, relay.url);
  zspd("scope", owner, "signed");
  const pipes = new Pipes();
  const clients: Client[] = [];
  const closers: (() => Promise<void>)[] = [];
  if (first === "web") {
    const n = await node("run", owner);
    closers.push(async () => void n.p.kill());
  }
  for (const [i, kind] of (first === "web" ? ["web", "zspd"] : ["zspd", "web"]).entries()) {
    let key: string, connect: Connect, credential = "";
    if (kind === "zspd") {
      const dir = i === 0 ? owner : join(TMP, `${name}-${i}`);
      if (i > 0) {
        key = zspd("key", dir);
        zspd("admit", owner, key, "1");
        zspd("join", dir, sid, relay.key, relay.url);
      } else key = zspd("key", owner);
      const n = await node("run", dir);
      closers.push(async () => void n.p.kill());
      await eventually("it hears who belongs", () => exists(join(dir, sid, "roster")), 30000);
      connect = zspdConnect(n.address);
      credential = token(dir);
    } else {
      const d = await open({ dir: join(TMP, `${name}-${i}`), log: (l, t) => l !== "debug" && console.error(`[web] ${l}: ${t}`) });
      key = d.key;
      zspd("admit", owner, key, "1");
      await d.join(sid, relay);
      connect = d.connect;
      closers.push(() => d.close());
    }
    if (i === 1) zspd("admit", owner, key, "2", "vouch");
    else if (kind !== "zspd") zspd("admit", owner, key, "2");
    zspd("subject", owner, key, i === 0 ? "ann" : "bob");
    clients.push(new Client({ connect: pipes.wrap(connect), credential, linger: 200 }));
  }
  return {
    a: clients[0],
    b: clients[1],
    breakPipes: () => pipes.break(),
    close: async () => {
      await Promise.all(clients.map((c) => c.close()));
      await Promise.all(closers.map((f) => f()));
    },
  };
}

try {
  for (const first of ["web", "zspd"] as const) {
    const began = performance.now();
    const s = await space("rv-" + first, first);
    await live({ ...s, say: (line) => console.log("     " + line) });
    await s.close();
    await stopAll();
    console.log(`ok   live.ts through the relay as Rivet actors, ${first} device first, ${((performance.now() - began) / 1000).toFixed(2)}s`);
  }
} finally {
  await stopAll();
  await cleanUp();
}
