// A device in Node: its store is a directory, and its node runs in this very thread, as everything in Node does.

import { existsSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { Client } from "./client.ts";
import type { Device, Relay } from "./index.ts";
import { byHello, DEVICE_KEYS, keepLocalNode, LOCAL, LocalRefused, Node, NOT_A_DEVICE, notLocal, openLocal, pipeLater, type Connect, type FarWire, type NodeOptions, type Rights } from "./node.ts";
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
export async function open(options: OpenOptions): Promise<Device & { readonly node: Node }> {
  // Compiled once; and should that fail, tried again next time rather than failing for ever.
  const compiling = (compiled ??= loadModule().catch((e) => {
    compiled = undefined;
    throw e;
  }));
  const module = await compiling;
  // A device's local space, zspd's or this package's, is never opened as a device: marked as one (notLocal), or in a
  // device's directory, as every local space is, marked or made before there was a mark (as host/local.odin's local_dir).
  const parent = dirname(resolve(options.dir));
  if (DEVICE_KEYS.some((name) => existsSync(join(parent, name)))) throw new Error(`${options.dir} ${NOT_A_DEVICE}`);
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
  let refused: LocalRefused | undefined; // said once, and not tried again
  const where = join(options.dir, LOCAL);
  const localNode = (): Promise<Node> => {
    if (shut) return Promise.reject(new Error("the device is closed"));
    if (refused) return Promise.reject(refused);
    if (local) return local;
    const opening = (local = localGone.then(() => openLocal(node, { volume: new NodeVolume(where), module, log: options.log, where })));
    opening.then(
      (n) => {
        n.onFailure = () => {
          if (local === opening) local = undefined;
          localGone = n.close().catch(() => {});
        };
      },
      (e) => {
        if (local === opening) local = undefined; // else tried again as a client dials again
        if (e instanceof LocalRefused && !refused) (refused = e), options.log?.("error", e.message);
      },
    );
    return opening;
  };
  // A client's pipe, to the node or to the local space, as its Hello says.
  const connect: Connect = (receive, closed) =>
    shut ? undefined : byHello((local, receive, end) => (local ? pipeLater(localNode(), false, receive, end) : node.connect(receive, end)) as FarWire | undefined, receive, closed);
  const device = {
    node,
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
    local: (host = {}) => new Client({ ...host, connect, local: true }),
    close: async () => {
      shut = true;
      const l = local;
      local = undefined;
      await Promise.all([node.close(), l?.then((n) => n.close(), () => {}), localGone]);
    },
  };
  keepLocalNode(device, localNode); // for tests: its users are never given it
  return device;
}
