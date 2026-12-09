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
  dir: string;
  udp?: UdpOptions | false;
}

let compiled: Promise<WebAssembly.Module> | undefined;

export async function open(options: OpenOptions): Promise<Device & { readonly node: Node }> {
  const compiling = (compiled ??= loadModule().catch((e) => {
    compiled = undefined;
    throw e;
  }));
  const module = await compiling;
  const parent = dirname(resolve(options.dir));
  if (DEVICE_KEYS.some((name) => existsSync(join(parent, name)))) throw new Error(`${options.dir} ${NOT_A_DEVICE}`);
  const volume = new NodeVolume(options.dir);
  try {
    await notLocal(volume);
  } catch (e) {
    volume.close();
    throw e;
  }
  let datagrams;
  try {
    datagrams = options.udp === false ? undefined : await nodeDatagrams(options.udp ?? {});
  } catch (e) {
    volume.close();
    throw e;
  }
  const node = await Node.open({ ...options, volume, module, datagrams });
  let local: Promise<Node> | undefined;
  let localGone: Promise<unknown> = Promise.resolve();
  let shut = false;
  let refused: LocalRefused | undefined;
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
        if (local === opening) local = undefined;
        if (e instanceof LocalRefused && !refused) (refused = e), options.log?.("error", e.message);
      },
    );
    return opening;
  };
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
  keepLocalNode(device, localNode);
  return device;
}
