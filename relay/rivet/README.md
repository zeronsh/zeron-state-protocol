# The relay as Rivet actors

The same relay as [../](../) on Durable Objects, as [Rivet](https://rivet.dev) actors in Odin, through
[zeronsh/rivet](https://github.com/zeronsh/rivet): one actor for each space, keyed by the space's id, that keeps the space in
its own SQLite. It has no object storage and no tiers, since an actor's SQLite has no 10 GB limit: the whole space is in the
database, and read from it as the relay needs it.

It is natively Odin, not WebAssembly. What happens on a connection (the handshake, sessions, sealing what is sent in
pieces, keeping a connection across sleeps) is [../conn](../conn), which the relay on Durable Objects
([../wasm](../wasm)) uses too. What is here is the rest:

```
src/      the program: reads its environment, serves the actors
relay/    the actor: who may connect, when to settle, checkpoint and sleep; sql.odin, the SQL it keeps the space with
disk/     zsp.Disk over a database a round trip away, with a fake one its tests use
test.py   devices through it, against a real engine; web.ts, web devices through it
```

This is an [opm](https://github.com/zeronsh/opm) project of its own. It depends on ZSP by path and on zeronsh/rivet by
version, so ZSP itself never depends on Rivet. rivet v0.4.0 pins odinlibs v0.2.0, and ZSP pins v0.2.3:
`[overrides]` in odin.toml makes it v0.2.3 for both, which rivet's own tests pass on. When ZSP's odin.toml moves to a new
odinlibs, the override has to move with it.

## Running it

```sh
cd relay/rivet && opm build src -out:build/zsp-relay-rivet
RIVET_ENDPOINT=http://127.0.0.1:6420 RIVET_TOKEN=dev RELAY_SECRET=$(openssl rand -hex 32) build/zsp-relay-rivet
```

It needs libcurl's headers to build (`libcurl4-openssl-dev` on Debian and Ubuntu), which rivet links. It runs on POSIX
systems only, as rivet does. Its first line is the relay's key, which devices pin. A local engine:
`.opm/pkg/github.com/zeronsh/rivet/scripts/engine.sh` (docker; rivetdev/engine on :6420, token `dev`).

| Variable | |
| --- | --- |
| `RELAY_SECRET` | 64 hex digits, required: the relay's secret key, from which its public key comes |
| `ACCESS_TOKEN` | the credential a device must present (`zspd ... --credential=`, `open({credential})`); unset, anyone may use the relay, as relay/src/worker.js has it |
| `RIVET_ENDPOINT`, `RIVET_TOKEN`, `RIVET_NAMESPACE`, `RIVET_POOL` | the engine, as rivet's `config_from_env` reads them |
| `SLEEP_MS` | how long an actor waits, with nobody connected and nothing due, before it sleeps (rivet's default if unset) |
| `QUIET_MS`, `QUIET_TAIL` | after that long with nothing arriving, a checkpoint, if the log has grown that much since the last (1000 ms, `zsp.QUIET_TAIL`) |
| `HANDSHAKE_MS`, `UNREADY_MOST`, `SOCKETS_MOST` | as the relay on Durable Objects has them: 15000 ms to have a session, 32 connections without one, 256 in all |
| `PAGES_KEPT`, `LOG_KEPT` | pages kept in memory (65536) and bytes of the log (32 MiB), for each space |
| `LOG_DEBUG` | set, rivet's and the relay's debug lines too |

Who may use it is an `Authenticate` proc in `relay.Config`, as `authenticate` is for the relay on Durable Objects: it runs
on a task of its own and may wait, on an HTTP request say, while other devices' traffic goes on. src/main.odin's checks
`ACCESS_TOKEN`.

## Addresses

Rivet's gateway routes a WebSocket to an actor by its name and key, which it reads from the query. A space's relay address
names the space's actor:

```
wss://<engine>/gateway/zsp-relay?rvt-namespace=<ns>&rvt-method=getOrCreate&rvt-key=<space id, hex>&rvt-runner=<pool>&rvt-token=<token>
```

Give it as is to `zspd relay`, `zspd join`, or a web device's `join(space, { key, url })`. As with any relay, each device
adds `/<space id>` to the path before the query. The gateway passes that path to the actor, which closes with 1008 any
connection whose path names a space other than its own. `rvt-runner` is the pool the relay serves (`RIVET_POOL`,
`default` unless set), which the engine needs to create the actor the first time. `rvt-namespace` can be left out for the
default namespace.

The gateway turns away a connection with no token (1008, `auth.invalid_token`). The address is in the space's roster, so
every member of the space can read it, along with the token in it. Use a token that is only good for connecting to
actors, never an admin token like the local engine's `dev`.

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
engine. Nothing is acknowledged before the transaction that holds it has committed. Pages stay in memory once read.
Opening reads every branch page, 512 at a time; the log is read in 64 KiB blocks, up to 4 MiB in one request, so a replay
is a few requests. The roster is saved with the one before it in one transaction, as `roster` and `roster.old`, as the
relay on Durable Objects keeps them.

## Sleeping

An actor stays awake while any device is connected: rivet counts raw WebSockets as connections. With none, and nothing
due, it sleeps after `SLEEP_MS`. Before it sleeps it checkpoints, so waking replays nothing. It opens the space when the
first connection after waking arrives, not in `on_wake`, so a large space never runs into rivet's 30 s wake deadline.

Hibernating WebSockets (keeping a device's connection open at the gateway while the actor sleeps) is not available: this
port of rivet opens every raw WebSocket with `can_hibernate = false`. It would also be worth little for a relay. A
connected device keeps its actor awake anyway, since it pings and syncs, and a session's state (`rc.save`/`rc.load`) would
have to go through SQLite on every sleep and wake.

## What was measured

All against rivetdev/engine 3.1.2 in docker, on one machine (test.py prints the first two each run):

- A small write from one device's client to another's, through the engine's gateway and the actor: median 3.5 to 4.8 ms,
  90th percentile 5 to 7.5 ms.
- Waking: an actor holding 200 rows opened its space in 11 to 17 ms. One holding 22 MB in 42 branches opened in 40 ms. A
  new device had all 200 rows 140 to 200 ms after starting.
- After the relay's process was killed (`kill -9`), the engine gave its actors to the restarted process only once it held
  the old one lost, about 46 s later. rivet's envoy tells the engine to wait 40 s (`envoy_lost_threshold`) and connects
  under a new random envoy key each time it starts. Devices meanwhile retry, and catch up once it is back. Reopening after
  the kill replayed 299 KB in one request and opened in 205 ms.
- 20,000 rows of 1000 bytes, acknowledged through the relay, in 4.0 s.

## Tests

`./x test` runs it, on Linux (the step `relay-rivet`):

- `opm test disk` and `opm test disk -define:ZSP_SEGMENT=65536`: the disk against `zsp.Memory_Disk` under random writes,
  truncations, drops and crashes; a `zsp.Store` on it losing nothing it synced, through crashes at random points, against
  one on memory; how many round trips opening, syncing and reading take; a failed commit failing the disk; the roster kept
  beside what was written.
- `python3 relay/rivet/test.py`, against an engine. That is `RIVET_ENDPOINT`'s if one answers, otherwise one the engine
  script starts in docker and removes at the end. With neither, it skips. It checks two zspd devices syncing, a call
  between them, and a new device catching up from the relay alone, with a device without the credential told nothing; a
  device away and back; the relay's process killed mid-write three times, with everything another device was given through
  it kept; the actor sleeping (and not while devices are connected) and waking with all it had, having replayed nothing;
  latency; "ping" answered, other text and a wrong space's path closed, and a stranger let go of; and web devices with a
  zspd device, held to web/test/live.ts as through the other relays (web.ts).

One difference from the relay on Durable Objects: when a device closes its WebSocket, the gateway closes the TCP
connection without sending a close frame back, even when the actor answers the close, so the device sees 1006 rather
than its own code. Devices treat both the same way.
