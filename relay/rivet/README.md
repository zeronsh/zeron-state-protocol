# The relay as Rivet actors

The same relay as [../](../) on Durable Objects, as [Rivet](https://rivet.dev) actors in Odin, through
[zeronsh/rivet](https://github.com/zeronsh/rivet): one actor for each space, keyed by the space's id, that keeps the space in
its own SQLite. It has no object storage and no tiers, since an actor's SQLite has no 10 GB limit: the whole space is in the
database, and read from it as the relay needs it.

It is natively Odin, not WebAssembly. What happens on a connection (the handshake, sessions, sealing what is sent in
pieces, keeping a connection across sleeps) is [../conn](../conn), which the relay on Durable Objects
([../wasm](../wasm)) uses too. What is here is the rest:

```
src/      the program: reads its environment, serves the actors, and the front
front/    the front as a program of its own, in front of actors served elsewhere
relay/    the actor: who may connect, when to settle, checkpoint and sleep; sql.odin, the SQL it keeps the space with;
          front.odin, the address devices are given
disk/     zsp.Disk over a database a round trip away, with a fake one its tests use
test.py   devices through it, against a real engine; web.ts, web devices through it
```

This is an [opm](https://github.com/zeronsh/opm) project of its own. It depends on ZSP by path and on zeronsh/rivet by
version, so ZSP itself never depends on Rivet. rivet v0.4.1 pins odinlibs v0.2.5, and ZSP pins v0.2.3: `[overrides]` in
odin.toml makes it v0.2.5 for both, the later, which this relay's tests pass on. When either moves to a new odinlibs, the
override moves to the later of the two. Its `[toolchain]` is ZSP's too (odinlibs v0.2.5 needs that Odin), so opm builds
it with that Odin whichever `odin` is on the PATH.

## Running it

```sh
cd relay/rivet && opm build src -out:build/zsp-relay-rivet
RIVET_ENDPOINT=http://127.0.0.1:6420 RIVET_TOKEN=dev RELAY_SECRET=$(openssl rand -hex 32) FRONT=0.0.0.0:8787 build/zsp-relay-rivet
```

It needs libcurl's headers to build (`libcurl4-openssl-dev` on Debian and Ubuntu), which rivet links. It runs on POSIX
systems only, as rivet does. Its first line is the relay's key, which devices pin. A local engine:
`.opm/pkg/github.com/zeronsh/rivet/scripts/engine.sh` (docker; rivetdev/engine on :6420, token `dev`).

| Variable | |
| --- | --- |
| `RELAY_SECRET` | 64 hex digits, required: the relay's secret key, from which its public key comes |
| `ACCESS_TOKEN` | the credential a device must present (`zspd ... --credential=`, `open({credential})`); unset, anyone may use the relay, as relay/src/worker.js has it |
| `RIVET_ENDPOINT`, `RIVET_TOKEN`, `RIVET_NAMESPACE`, `RIVET_POOL` | the engine, as rivet's `config_from_env` reads them |
| `FRONT` | `host:port` where devices connect, at `ws://<front>/<space id>` (see Addresses); unset, there is no front |
| `FRONT_TRUSTED` | addresses or CIDR blocks of proxies before the front that send the PROXY protocol's header, comma separated (`10.0.0.0/8,::1`): their connections are counted by the client the header names (see Addresses). Written strictly, or the relay will not start: an IPv4 address as four decimal parts with no zero leading one, an IPv6 one in hex and colons, a block's length decimal with no sign or leading zero, no port or brackets. An IPv4 block may be written as IPv6 (`::ffff:10.0.0.0/104`), no shorter than /96; an IPv6 block holds no IPv4 address |
| `FRONT_MOST`, `FRONT_PER_CLIENT` | connections the front holds at once, in all (4096) and from one client (128: an IPv4 address, an IPv6 /64, or behind a trusted proxy the client it names), and from an IPv6 /48 eight times a client's; one over any is closed as it is accepted. Each connection passed on takes two descriptors, so `FRONT_MOST` is held to (the descriptor limit - 256) / 2, the 256 kept for the engine's connection, rivet's requests and the rest; the relay raises its soft limit (`ulimit -n`, systemd's `LimitNOFILE=`) to its hard limit as it starts, and says what it holds to. 4096 needs 8448 descriptors |
| `FRONT_SPACES_PER_MINUTE` | distinct spaces one client may connect to within a minute (256; 0 for any number), and an IPv6 /48, whose 65,536 /64s are each a client, eight times that: one more is answered 429 with `Retry-After: 60`, and a space a client connected to within the minute counts once however often it connects again. IPv4 is held per address alone: a /24 is as often a carrier's NAT as one site |
| `FRONT_ALL_SPACES_PER_MINUTE` | distinct spaces all devices may connect to within a minute (60000; 0 for any number): one more is answered 503 with `Retry-After: 60`. The front remembers at most 131,072 clients' first connections to spaces within a minute, 55 MiB at most (as measured), and answers others 503 until older ones are a minute old |
| `SLEEP_MS` | how long an actor waits, with nobody connected and nothing due, before it sleeps (rivet's default if unset) |
| `QUIET_MS`, `QUIET_TAIL` | after that long with nothing arriving, a checkpoint, if the log has grown that much since the last (1000 ms, `zsp.QUIET_TAIL`) |
| `HANDSHAKE_MS`, `UNREADY_MOST`, `SOCKETS_MOST` | as the relay on Durable Objects has them: 15000 ms to have a session, 32 connections without one, 256 in all |
| `PAGES_KEPT`, `LOG_KEPT` | 4 KiB pages (65536, 256 MiB) and bytes of the log (64 MiB) kept in memory by the whole process, shared evenly among the spaces open in it that hold anything (a roster, the log or a branch; one opened by a stranger, holding nothing, takes no share until it does), with no least for each: a space lets go of what it used least lately past its share as it syncs, and as soon as its share shrinks when another opens. Besides them: the two header pages each space keeps, and what a space has written since its last sync, which it holds until the database has it |
| `RIVET_ENVOY_STATE` | a file where rivet's envoy keeps its key and the actors this process hosts, so that the process started after one that was killed (or crashed) is given those actors back at once, not once the engine holds the killed one lost (40 s, `node_lost_threshold`). One file per host, on its local disk, for one process at a time (a second given it refuses to start): never copied, nor on a network file system, and neither it nor `<file>.lock` ever deleted. One from another host or boot, or another engine, namespace or pool, is not taken back. Unset, every start takes a new key, and a crash costs those 40 s |
| `LOG_DEBUG` | set, rivet's and the relay's debug lines too |

Who may use it is an `Authenticate` proc in `relay.Config`, as `authenticate` is for the relay on Durable Objects: it runs
on a task of its own and may wait, on an HTTP request say, while other devices' traffic goes on. src/main.odin's checks
`ACCESS_TOKEN`.

### The front on its own

The front can run as a program of its own, beside actors that another program serves: zsp-relay-rivet, or an app's own
that registers the relay (`relay.register`) among its actors. It is to the relay on Rivet what the Worker is to the relay
on Durable Objects, and deploys as one would: a public service in front of the engine's pool, which itself takes no
connection from devices.

```sh
cd relay/rivet && opm build front -out:build/zsp-relay-front
RIVET_ENDPOINT=http://127.0.0.1:6420 RIVET_TOKEN=dev RELAY_KEY=<the relay's key> FRONT=0.0.0.0:8787 build/zsp-relay-front
```

`RELAY_KEY` is the relay's public key (64 hex digits, as the relay says it on its first line), which `GET /` answers:
the front never needs the secret. It reads `RIVET_*`, `FRONT` and the `FRONT_*` settings below as zsp-relay-rivet does,
from the same code (`relay.front_from_env`), and stops taking connections as it is told to stop (SIGTERM, SIGINT).

## Addresses

A space's relay address is the front's:

```
ws://<front>/
```

Give it as is to `zspd relay`, `zspd join`, or a web device's `join(space, { key, url })`; `GET /` there answers the
relay's key. As with any relay, each device adds `/<space id>` to it. The front ([relay/front.odin](relay/front.odin))
takes the connection, and passes it to the engine's gateway as a request of its own, naming the space's actor in the relay's
namespace and pool, with `RIVET_TOKEN`, which never leaves the process; then it passes on what either end says. A path that
names no space (64 lowercase hex digits) is answered 404 and never reaches the engine. Put TLS before it for browsers on
https pages, as for zspd's relay.

A TLS proxy before the front makes every device's connection one from the proxy's address, which `FRONT_PER_CLIENT`
would count as one client. Have the proxy send the PROXY protocol's header (haproxy's `send-proxy` or `send-proxy-v2`,
nginx's `proxy_protocol on` in a `stream` block, Caddy's `proxy_protocol` listener wrapper on the upstream) and name it
in `FRONT_TRUSTED`: connections from there must begin with a header of version 1 or 2, over TCP, and are counted by the
client it names (by the proxy itself for a health check's: version 1's `UNKNOWN`, version 2's `LOCAL`, or a UNIX
socket's). A header from anywhere else is refused as a request. A client is an IPv4 address, or an IPv6 address's /64.

The front takes only what the engine will read as that one WebSocket upgrade: `GET /<space id>` over HTTP/1.1, with one
`Host`, `Upgrade: websocket`, a `Connection` naming `upgrade`, a 16-byte `Sec-WebSocket-Key` and `Sec-WebSocket-Version:
13`, no body, no control characters, and nothing sent after the head before it is answered. Anything else is answered
(400, 404, 405, 426, 431, 505) and closed without reaching the engine. The engine is sent a request of the front's own,
carrying only the upgrade's headers and the device's protocol, extensions, origin and user agent, and what it answers is
read: only a 101 opens the way through. Interim answers (1xx) before the final one are let go of; any other final answer
is passed back with its body, as its `Content-Length` says (up to 64 KiB, none for 204 and 304), and the connection
closed, and one the front cannot pass whole and alone (chunked, or ending only with the connection) is answered 502 of
the front's own instead. A head must come within 5 s. The engine's name is looked up as connections want it, and what
was found kept 5 s; its IPv4 address is tried first, and its IPv6 one should that fail, or there be none. Either end
saying it is done (a TCP half-close) is passed on, and both connections are kept alive by TCP keepalive, so that a peer that vanished is let go of. Out of descriptors, the front waits before accepting again, up to a
second. On SIGTERM or SIGINT it closes its listener first, and rivet drains the actors after; connections it holds go
on until the program ends.

`HANDSHAKE_MS`, `UNREADY_MOST` and `SOCKETS_MOST` hold for one actor, and anyone can name as many spaces as they like
(any 64 hex digits is one), each its own actor with its own bounds. What holds everything at once is `FRONT_MOST` and
`FRONT_PER_CLIENT`, and what holds how fast actors are made is `FRONT_SPACES_PER_MINUTE`, per client and per IPv6 /48,
and `FRONT_ALL_SPACES_PER_MINUTE`, in all. Every actor made leaves a record in the engine once destroyed (see below):
the front holds how fast they are made, not how many there come to be, and against many clients over days that is the
operator's job, with limits of the network's before the front (a rate of new connections per address, say).

That is so because a relay address is in the space's roster, which every member of the space holds, and keeps after it
leaves, while Rivet's gateway lets nobody in without a token (1008, `auth.invalid_token`). On a self-hosted engine
(rivetdev/engine 3.1.2) no token is fit to be there:

- The admin token (`auth.admin_token`; the local engine's `dev`) is good for everything: `GET /actors` lists every space's
  actor with its key, the space id, and `DELETE /actors/<id>` destroys one with its SQLite, the space with it.
- The JWTs the engine mints (`POST /auth/tokens`, with the admin token) can be held to one namespace and to creating and
  connecting to actors (grants `actor` `create`, `actor_gateway` `read` and `create`; with them `GET /actors` is 403), but
  last a day at most (`auth.jwt.max_duration` cannot be more than 86400 s). The gateway needs `create` for `getOrCreate`.
- `auth.insecure_allow_unauthenticated` lets in anyone with no token, for everything the admin token can do but manage
  namespaces and tokens: listing and destroying actors too.

Without a front, a device can connect to the gateway directly:

```
wss://<engine>/gateway/zsp-relay?rvt-namespace=<ns>&rvt-method=getOrCreate&rvt-key=<space id, hex>&rvt-runner=<pool>&rvt-token=<token>
```

The gateway passes the path, with the `/<space id>` the device adds before the query, to the actor, which closes with
1008 any connection whose path names a space other than its own. `rvt-runner` is the pool the relay serves (`RIVET_POOL`,
`default` unless set), which the engine needs to create the actor the first time; `rvt-namespace` can be left out for the
default namespace. Only ever put a token there that is good for the gateway alone. On a self-hosted engine that is such a
JWT, and the address stops working the day after; Rivet Cloud's documentation has publishable `pk_` tokens for
resolving, creating and connecting to actors (its `ck_` tokens cannot create one, which `getOrCreate` needs), not tried
here. Never put the admin token in an address.

An actor made for a key that is not a space's (anything else, through the gateway) destroys itself as it starts, keeping
nothing. One for a space with no roster and nothing in its log destroys itself once nobody is connected; and one woken by
anything but a device of its space (a plain HTTP request through the gateway, say), which keeps nothing at all, once
`HANDSHAKE_MS` has passed with none: it is kept awake that long each time it wakes, to see. So a key nobody made a space
for keeps no SQLite and no actor, however it was reached, and a space that keeps anything is never destroyed so. The
engine still keeps a record of every actor it destroyed (`GET /actors?include_destroyed=true` lists them), which nothing
here clears: `FRONT_SPACES_PER_MINUTE` and `FRONT_ALL_SPACES_PER_MINUTE` hold how fast they are made, and the rest is the
operator's (see the front's bounds above).

## What it keeps

Each actor's SQLite has three tables:

```sql
log   (off INTEGER PRIMARY KEY, data BLOB NOT NULL)                       -- the store's log: one row per sync's appends, at most 1 MiB each
pages (no INTEGER PRIMARY KEY, level INTEGER NOT NULL, data BLOB NOT NULL) -- the store's 4 KiB pages; an index on those with level > 0
kept  (name TEXT PRIMARY KEY, data BLOB NOT NULL)                         -- "roster" and "roster.old", and "format"
```

Every statement is a round trip to the engine, so the disk ([disk/disk.odin](disk/disk.odin)) holds what is written in
memory until the store syncs. Then everything goes in one `sql_batch`, which the engine runs as one transaction. A sync of
more than 4 MiB goes as several transactions in order, because an envoy message over 16 MiB ends its connection to the
engine. Nothing is acknowledged before the transaction that holds it has committed, and a checkpoint commits the store's
header in a transaction of its own, after its pages, so a crash between any two leaves the store as the last header said.
Pages stay in memory as `PAGES_KEPT` allows.
Opening reads every branch page, 512 at a time; the log is read in 64 KiB blocks, up to 4 MiB in one request, so a replay
is a few requests. The roster is saved with the one before it in one transaction of their own, as `roster` and `roster.old`,
as the relay on Durable Objects keeps them: two rosters, each at most 4 MiB, are 8 MiB at most, one message to the engine
under the 16 MiB that ends the envoy's connection. rivetdev/engine 3.1.2 kept 8 MiB, and 12 MiB, in one transaction so.

## Sleeping

An actor stays awake while any device is connected: rivet counts raw WebSockets as connections. With none, and nothing
due, it sleeps after `SLEEP_MS`, as it does once the relay itself has let go of the last one (a stranger that never
finished its handshake, say). Before it sleeps it checkpoints, so waking replays nothing. It opens the space when the
first connection after waking arrives, not in `on_wake`, so a large space never runs into rivet's 30 s wake deadline.

Hibernating WebSockets (keeping a device's connection open at the gateway while the actor sleeps) is not available: this
port of rivet opens every raw WebSocket with `can_hibernate = false`. It would also be worth little for a relay. A
connected device keeps its actor awake anyway, since it pings and syncs, and a session's state (`rc.save`/`rc.load`) would
have to go through SQLite on every sleep and wake.

## What was measured

All against rivetdev/engine 3.1.2 in docker, on one machine (test.py prints the first two each run):

- A small write from one device's client to another's, through the front, the engine's gateway and the actor: median 4.0 to
  5.6 ms, 90th percentile 5.7 to 7.9 ms; directly through the gateway, median 3.5 to 4.8 ms. The front sets TCP_NODELAY on
  both its connections: without it the median was 46 ms, each small message waiting on the other end's delayed ACK.
- Waking: an actor holding 200 rows opened its space in 11 to 17 ms. One holding 22 MB in 42 branches opened in 40 ms. A
  new device had all 200 rows 140 to 200 ms after starting.
- After the relay's process was killed (`kill -9`) and started again with its `RIVET_ENVOY_STATE`, the engine gave its
  actors back 0.1 to 0.2 s after it started. Devices meanwhile retry, and catch up once it is back. Reopening after the kill
  replayed 299 KB in one request and opened in 205 ms.
- 20,000 rows of 1000 bytes, acknowledged through the relay, in 4.0 s.

## Tests

`./x test` runs it, on Linux (the step `relay-rivet`):

- `opm test disk` and `opm test disk -define:ZSP_SEGMENT=65536`: the disk against `zsp.Memory_Disk` under random writes,
  truncations (at segments' first bytes too), drops and crashes; a `zsp.Store` on it losing nothing it synced, through
  crashes at random points, against one on memory; the same with cells up to 200 KB, so that syncs and checkpoints go as
  several transactions and the database fails between them, a checkpoint's header among them (at full size: some 170 syncs
  split, 60 killed partway, 14 of them at the header), with nothing acknowledged lost and the store reopening every time;
  how many round trips opening, syncing and reading take; a failed commit failing the disk; the roster kept all or none, and
  one too large refused; memory shared among the disks open, pages least used let go of first, and a disk counted later
  shrinking no share until it is.
- `opm test relay`: the front's judging of requests and of the engine's answers (interim ones let go of, one it cannot
  pass whole answered 502), half-closes, keepalive, PROXY headers (and their TLVs, to the longest), `FRONT_TRUSTED`
  read strictly, clients by address and /64, how many spaces a client, a /48 and all connect to in a minute and how
  many are remembered, the engine dialled at IPv4 then IPv6 with its name's addresses kept, and its acceptor and itself
  stopping, letting go of everything.
- `python3 relay/rivet/test.py`, against an engine. That is `RIVET_ENDPOINT`'s (token `RIVET_TOKEN`, else `dev`) if set,
  otherwise one of its own in docker, from the image the engine script names, on a free port, removed at the end; each
  test removes the actors and pools it made. With neither, it skips. Devices connect through the front, but in one test
  through the gateway with a JWT held to it, which `GET /actors` refuses. It checks two zspd devices syncing, a call
  between them, and a new device catching up from the relay alone, with a device without the credential told nothing; a
  device away and back; the relay's process killed mid-write three times, with everything another device was given
  through it kept, and its actor back on the process started again within 10 s (its `RIVET_ENVOY_STATE`); the actor
  sleeping (and not while devices are connected), and after letting go of a stranger, and waking with all it had, having
  replayed nothing; latency; "ping" answered, other text and a wrong space's path closed, and a stranger let go of; one
  address held to so many spaces a minute, and all to so many; keys that are no space's never reaching the engine
  through the front, and destroyed through the gateway, as a space nobody gave a roster or anything else is; and web
  devices with a zspd device, held to web/test/live.ts as through the other relays (web.ts).

One difference from the relay on Durable Objects: when a device closes its WebSocket, the gateway closes the TCP
connection without sending a close frame back, even when the actor answers the close, so the device sees 1006 rather
than its own code. Devices treat both the same way.
