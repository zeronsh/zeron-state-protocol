// A device in Node: its store is a directory, and its node runs in this very thread, as everything in Node does.

import { join } from "node:path";
import { Client, localPipes } from "./client.ts";
import type { Device, Relay } from "./index.ts";
import { LOCAL, Node, notLocal, openLocal, pipeLater, type Connect, type NodeOptions, type Rights } from "./node.ts";
import { nodeDatagrams, type UdpOptions } from "./udp-node.ts";
import { NodeVolume } from "./volume-node.ts";
import { loadModule } from "./wasm.ts";

export * from "./index.ts";
export { Node } from "./node.ts";
export { NodeVolume } from "./volume-node.ts";
export { MemoryVolume } from "./volume.ts";

export interface OpenOptions extends Partial<Omit<NodeOptions, "module" | "volume" | "datagrams">> {
  /** The directory it keeps what it holds in. */
  dir: string;
  /** Links straight to other devices, over UDP, on this port or any; or none, and everything through relays. */
  udp?: UdpOptions | false;
}

let compiled: Promise<WebAssembly.Module> | undefined;

/** Opens the device kept in a directory, making it if there is none. */
export async function open(options: OpenOptions): Promise<Device & { readonly node: Node; readonly localNode: () => Promise<Node>; readonly localConnect: Connect }> {
  // Compiled once; and should that fail, tried again next time rather than failing for ever.
  const compiling = (compiled ??= loadModule().catch((e) => {
    compiled = undefined;
    throw e;
  }));
  const module = await compiling;
  const volume = new NodeVolume(options.dir);
  try {
    await notLocal(volume);
  } catch (e) {
    volume.close();
    throw e;
  }
  // Bound only once all else it needs is had: the node owns it from then on, and lets go of it however opening goes.
  let datagrams;
  try {
    datagrams = options.udp === false ? undefined : await nodeDatagrams(options.udp ?? {});
  } catch (e) {
    volume.close();
    throw e;
  }
  const node = await Node.open({ ...options, volume, module, datagrams });
  // The local space: opened as its first client dials, for a node costs some megabytes, whether anything is written in it
  // or not; and opened anew as one dials next, should it stop of itself, once its files are let go of.
  let local: Promise<Node> | undefined;
  let localGone: Promise<unknown> = Promise.resolve();
  let shut = false; // the device is closed: its local space is opened no more
  const localNode = (): Promise<Node> => {
    if (shut) return Promise.reject(new Error("the device is closed"));
    if (local) return local;
    const opening = (local = localGone.then(() => openLocal(node, { volume: new NodeVolume(join(options.dir, LOCAL)), module, log: options.log })));
    opening.then(
      (n) => {
        n.onFailure = () => {
          if (local === opening) local = undefined;
          localGone = n.close().catch(() => {});
        };
      },
      () => local === opening && (local = undefined), // tried again as a client dials again
    );
    return opening;
  };
  const localConnect: Connect & { [localPipes]?: Connect } = (receive, closed) => pipeLater(localNode(), false, receive, closed);
  localConnect[localPipes] = localConnect;
  // The node's pipes, which lead a client's `local()` to these.
  const connect: Connect & { [localPipes]?: Connect } = (receive, closed) => node.connect(receive, closed);
  connect[localPipes] = localConnect;
  return {
    node,
    localNode,
    localConnect,
    id: node.id,
    key: node.key,
    get space() {
      return node.space;
    },
    join: async (space: string, relay: Relay) => node.join(space, relay),
    adopt: async (roster: Uint8Array) => node.adopt(roster),
    member: async () => node.member,
    create: async () => node.create(),
    scope: async (signed?: boolean) => node.scope(signed),
    admit: async (key: string, scope: number, rights?: Rights) => node.admit(key, scope, rights),
    revoke: async (key: string, scope?: number) => node.revoke(key, scope),
    subject: async (key: string, subject: string) => node.subject(key, subject),
    admin: async (key: string, on?: boolean) => node.admin(key, on),
    owner: async (key: string) => node.owner(key),
    relay: async (key: string, url: string) => node.relay(key, url),
    members: async () => node.members(),
    usage: async () => ({ held: node.held, memory: node.memory }),
    setCredential: async (credential: string | Uint8Array) => node.setCredential(credential),
    connect,
    client: (host = {}) => new Client({ ...host, connect }),
    local: (host = {}) => new Client({ ...host, connect: localConnect }),
    close: async () => {
      shut = true;
      const l = local;
      local = undefined;
      await Promise.all([node.close(), l?.then((n) => n.close(), () => {}), localGone]);
    },
  };
}
