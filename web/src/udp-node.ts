// UDP for a device in Node, for links (SPEC.md §14): a socket for each family on one port, and one that hears the local
// network's beacons, shared with whoever else on this machine hears them.

import { createSocket, type Socket } from "node:dgram";
import { lookup } from "node:dns/promises";
import { readFileSync } from "node:fs";
import { networkInterfaces } from "node:os";
import type { Datagrams, V6State } from "./node.ts";

const BEACON_PORT = 9083;

// An address as 16 bytes, IPv4 mapped.
function bytesOf(address: string): Uint8Array {
  const out = new Uint8Array(16);
  const v4 = address.startsWith("::ffff:") && address.includes(".") ? address.slice(7) : address.includes(".") ? address : undefined;
  if (v4) {
    out[10] = out[11] = 0xff;
    v4.split(".").forEach((part, i) => (out[12 + i] = Number(part)));
    return out;
  }
  const [head, tail = ""] = address.split("%")[0].split("::");
  const groups = (s: string) => (s ? s.split(":").map((g) => parseInt(g, 16)) : []);
  const h = groups(head), t = groups(tail);
  const all = [...h, ...Array(8 - h.length - t.length).fill(0), ...t];
  all.forEach((g, i) => ((out[2 * i] = g >> 8), (out[2 * i + 1] = g & 255)));
  return out;
}

const isPort = (n: number) => Number.isInteger(n) && n > 0 && n <= 65535;

function stringOf(ip: Uint8Array): { address: string; v4: boolean } {
  const v4 = ip.subarray(0, 10).every((b) => b === 0) && ip[10] === 0xff && ip[11] === 0xff;
  if (v4) return { address: `${ip[12]}.${ip[13]}.${ip[14]}.${ip[15]}`, v4 };
  const groups: string[] = [];
  for (let i = 0; i < 16; i += 2) groups.push(((ip[i] << 8) | ip[i + 1]).toString(16));
  return { address: groups.join(":"), v4 };
}

// What Linux says of each of this machine's IPv6 addresses, by address as 32 hex digits, from /proc/net/if_inet6: its
// IFA_F_* flags (temporary 0x01, dadfailed 0x08, deprecated 0x20, tentative 0x40, optimistic 0x04). Elsewhere Node is
// told none of it: so there no IPv6 address is told of, nor sent from (see Datagrams).
export function v6States(): Map<string, V6State> {
  const out = new Map<string, V6State>();
  if (process.platform !== "linux") return out;
  let table: string;
  try {
    table = readFileSync("/proc/net/if_inet6", "latin1");
  } catch {
    return out;
  }
  for (const line of table.split("\n")) {
    const [hex, , , , flagsHex] = line.trim().split(/\s+/);
    if (!hex || hex.length !== 32 || !flagsHex) continue;
    const flags = parseInt(flagsHex, 16);
    const old = out.get(hex);
    const v: V6State = {
      temporary: (flags & 0x01) !== 0,
      duplicate: (flags & 0x08) !== 0,
      deprecated: (flags & 0x20) !== 0,
      tentative: (flags & 0x44) !== 0,
    };
    // On two interfaces at once: what either says against it stands.
    out.set(hex, old ? { temporary: old.temporary && v.temporary, duplicate: old.duplicate || v.duplicate, deprecated: old.deprecated || v.deprecated, tentative: old.tentative || v.tentative } : v);
  }
  return out;
}

const hexOf = (ip: Uint8Array) => Array.from(ip, (b) => b.toString(16).padStart(2, "0")).join("");

export interface UdpOptions {
  /** The port links use; any if not said. */
  port?: number;
  /** host:port of a STUN server, by which this machine learns its outside address. */
  stun?: string;
}

/** Sockets for links, in Node. */
export async function nodeDatagrams(options: UdpOptions = {}): Promise<Datagrams> {
  // What it is told is looked at before anything is bound, so that nothing is left bound when it is refused.
  let stunAt: { host: string; port: number } | undefined;
  if (options.stun !== undefined) {
    const at = options.stun.lastIndexOf(":");
    const port = Number(options.stun.slice(at + 1));
    if (at <= 0 || !isPort(port)) throw new RangeError(`a STUN server is host:port, its port of 1 to 65535: not ${options.stun}`);
    stunAt = { host: options.stun.slice(0, at), port };
  }
  if (options.port !== undefined && !(Number.isInteger(options.port) && options.port >= 0 && options.port <= 65535)) {
    throw new RangeError(`a UDP port is of 0 to 65535: not ${options.port}`);
  }
  let receive: (ip: Uint8Array, port: number, data: Uint8Array, local?: Uint8Array) => void = () => {};
  const hear = (msg: Buffer, from: { address: string; port: number }) => receive(bytesOf(from.address), from.port, new Uint8Array(msg));
  // What comes to a socket bound to one IPv6 address, said to have come to it.
  const hearAt = (local: Uint8Array) => (msg: Buffer, from: { address: string; port: number }) => receive(bytesOf(from.address), from.port, new Uint8Array(msg), local);
  // A socket's error is a packet that did not go, or a network that went: links notice what that means, and the process
  // goes on.
  const bind = (s: Socket, port: number, address?: string) =>
    new Promise<boolean>((done) => {
      s.on("error", () => {});
      s.once("error", () => done(false));
      s.bind({ port, address, exclusive: false }, () => done(true));
    });
  const v4 = createSocket({ type: "udp4" });
  if (!(await bind(v4, options.port ?? 0))) {
    v4.close();
    throw new Error("could not bind a UDP port");
  }
  v4.on("message", hear);
  const port = v4.address().port;
  // IPv6 by sockets each bound to one address, and so sending from no other (SPEC.md §14): ::1's, to this machine, and
  // those the node asks for (bind6), each bound as it asks, by address as 32 hex digits. Where the machine has no IPv6
  // ::1's bind fails, harmlessly.
  const loopback6 = bytesOf("::1");
  let loop6: Socket | undefined = createSocket({ type: "udp6", ipv6Only: true });
  if (await bind(loop6, port, "::1")) loop6.on("message", hearAt(loopback6));
  else loop6.close(), (loop6 = undefined);
  // Only sockets seen bound where they were asked to be, listening, are sent by: one still binding, or that failed to,
  // which Node would bind to :: and an ephemeral port as it sent, so that the system picked the source, is not.
  const bound6 = new Map<string, Socket>();
  const binding6 = new Map<string, Socket>();
  const boundAt = (s: Socket, ip: Uint8Array) => {
    try {
      const at = s.address();
      return at.port === port && hexOf(bytesOf(at.address)) === hexOf(ip);
    } catch {
      return false; // not bound
    }
  };
  // Beacons go out by a socket of their own, the only one that may broadcast: so that nothing sent where a peer says
  // reaches everyone on a network, as its own broadcast address would, which only the system knows to refuse. It hears
  // those nearby, at BEACON_PORT, which others here share; or where it cannot, it has a port of its own, and only says.
  let beacon: Socket | undefined = createSocket({ type: "udp4", reuseAddr: true });
  if (!(await bind(beacon, BEACON_PORT))) {
    beacon.close();
    beacon = createSocket({ type: "udp4" });
    if (!(await bind(beacon, 0))) beacon.close(), (beacon = undefined);
  }
  beacon?.setBroadcast(true);
  beacon?.on("message", hear);
  let stun: { ip: Uint8Array; port: number } | undefined;
  if (stunAt) {
    try {
      // Resolved once, up front; a host without a name server still has its local addresses.
      const { address } = await lookup(stunAt.host, { family: 4 });
      stun = { ip: bytesOf(address), port: stunAt.port };
    } catch {
      stun = undefined;
    }
  }
  return {
    port,
    stun,
    listen: (f) => (receive = f),
    send: (ip, to, data, from) => {
      // Nowhere, as a peer may say it is, is not sent to: a packet that cannot go is the link's to notice, as one lost is.
      if (!isPort(to)) return;
      const { address, v4: four } = stringOf(ip);
      // By IPv6 only from where the node says, by a socket seen bound there; to ::1, from ::1.
      const s = four ? v4 : address === "0:0:0:0:0:0:0:1" ? loop6 : from && bound6.get(hexOf(from));
      if (!s) return;
      try {
        s?.send(data, to, address, () => {}); // an unreachable peer is the link's to notice
      } catch {
        // as unreachable
      }
    },
    bind6: (sources) => {
      const want = new Set(sources.map(hexOf));
      for (const map of [bound6, binding6]) for (const [hex, s] of map) if (!want.has(hex)) map.delete(hex), s.close();
      for (const ip of sources) {
        const hex = hexOf(ip);
        if (bound6.has(hex) || binding6.has(hex)) continue;
        // Sent by only once seen bound there; let go of at once where it cannot be. Nothing sent meanwhile goes.
        const s = createSocket({ type: "udp6", ipv6Only: true });
        binding6.set(hex, s);
        s.on("error", () => {
          if (binding6.get(hex) !== s) return;
          binding6.delete(hex);
          try {
            s.close();
          } catch {
            // closed already
          }
        });
        s.bind({ port, address: stringOf(ip).address, exclusive: false }, () => {
          if (binding6.get(hex) !== s) return;
          binding6.delete(hex);
          if (!boundAt(s, ip)) return void s.close();
          s.on("message", hearAt(ip));
          bound6.set(hex, s);
        });
      }
    },
    announce: (ip, to, data) => {
      try {
        beacon?.send(data, to, stringOf(ip).address, () => {});
      } catch {
        // as lost
      }
    },
    interfaces: () => {
      const out: { ip: Uint8Array; broadcast?: Uint8Array; v6?: V6State }[] = [];
      let states: Map<string, V6State> | undefined;
      for (const list of Object.values(networkInterfaces())) {
        for (const i of list ?? []) {
          const ip = bytesOf(i.address);
          if (i.family === "IPv4") {
            const mask = bytesOf(i.netmask).subarray(12);
            out.push({ ip, broadcast: Uint8Array.from(ip.subarray(12), (b, k) => b | (~mask[k] & 255)) });
          } else {
            states ??= v6States();
            const v6 = states.get(hexOf(ip));
            out.push(v6 ? { ip, v6 } : { ip });
          }
        }
      }
      return out;
    },
    close: () => {
      v4.close();
      loop6?.close();
      for (const map of [bound6, binding6]) {
        for (const s of map.values()) s.close();
        map.clear();
      }
      beacon?.close();
    },
  };
}
