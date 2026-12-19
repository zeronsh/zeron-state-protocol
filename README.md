# Zeron State Protocol

Local-first state, live across devices, through a relay that can read none of it, or no relay at all.

The protocol is [SPEC.md](SPEC.md). This is the reference implementation, in Odin, with a query client in Luau, and the same node in a
browser, with a client in TypeScript.

```
zsp/       the protocol: store, merge, windows, reconciliation, text, keys, calls. No I/O, threads or clocks
find/      answering questions about it: an index made when first asked, kept encrypted, and never replicated
pipe/      carrying it: UDP links, WebSocket, TLS, STUN. No I/O either
host/      files, sockets, one thread, one event loop; a node to embed, and services in-process
zspd/      a device's node, or a self-hosted relay: one consumer of the above
relay/     the same relay as a Cloudflare Durable Object: zsp/ compiled to wasm, and plumbing; spaces kept in R2.
           relay/rivet/: as Rivet actors in Odin, each space kept in its actor's SQLite
luau/zsp/  the query client
web/       a device in a browser or Node: zsp/ and find/ compiled to wasm, and a client in TypeScript
clients/   a whole client in the Python standard library, to show how little one needs
vectors/   what two implementations must agree on
examples/  spaces for teams and directories, apps' own grants, a TCP-forwarding service, a relay with sign-in, an opm
           project: each run by ./x test
```

## The idea

**One kind of thing, one rule.** Everything is a *cell*, written once: a value, a move, a deletion, a run of text. Replicas unite their cells, and a cell kills
what it supersedes. The rule needs no key, so a relay that cannot read still merges.

**Everything is a range.** Rows sit in one ordered index of `(list, order, row)`. A list is a range, a page is a range, a scope is a range; a subscription is a
set of ranges. The index is a B+tree that also sums fingerprints, so any two replicas compare any range in logarithmic time. That one
operation is sync, resume, paging, scrollbars and recovery. There are no version vectors, no per-peer state and no queues.

**Questions are asked of what is there.** Filters of any shape, words, phrases, misspellings, substrings, references either way between rows, JSON, any order,
sums and facets: each answer stays true while it is open, and costs nothing once it is not. None of it is stored, replicated or seen by a relay. What answers is an
index that a device makes of its own rows, of the columns asked about, when they are first asked about; it may be deleted at any time. A device that
holds little asks one that holds everything, and says whose answer it has.

**Whose it is, is yours to say.** Where a scope is signed, every cell is known to be of the device that wrote it, and that of the user your own sign-in says: by the roster for a
device somebody has, or by the host of one that serves many, if you let it vouch. No application can say otherwise, no relay sees it, and it can be shown, searched, ordered and counted like any other column.

**Documents are tables.** Maps, lists, records and trees, nested as deep as you like, are plain Luau tables: set a new one and what
differs is written; what others write comes back with whatever did not change the very same table. Lists keep their order as text does,
so nothing interleaves and nothing runs out of room. It is rows and texts underneath, so it costs the protocol nothing, and a document
too big to hold can be asked about, as any rows can, at any depth.

**A browser tab is a device.** It has its own key, its own encrypted store and its own node, the very same Odin, and meets the others
at a relay, or links to them directly from Node. Its client speaks to it as every client speaks to its node, and is held to the same
tests. It is a partial replica: it has what it watches as soon as it is asked for, however big the space,
keeps no more than it is told to of what it no longer watches, says whether what it shows is kept up, and is what it holds when it
reaches nobody.

**The log is the database.** A sealed cell is appended once. The bytes on disk are the bytes on the wire are the bytes on the relay.

**A space has no size.** A relay on Cloudflare keeps a space in R2, with its Durable Object as its cache: what is not at hand is fetched
without anything waiting for it, and the object keeps a few megabytes whatever the space comes to.

**What was written long ago is written together.** A text typed a word at a time is a cell a second. Whoever writes the next has a hundred and more of them put into one, and those into one, so that a
text of 8,000 pieces is at most some 200 cells to fetch, check and open, in three quarters of the room they took, or less; and everything that was ever said about it still holds, whoever is still on the old ones.

**Nothing happens unless something happened.** An idle node makes no system calls. An idle link sends no packets and sets no timer.

**Services are yours to build.** A call is a stream each way between two devices the roster lets call, with credit, so that a
slow end slows the other and nothing piles up between; it takes a stream of its own over the link, direct or through a relay, at the
urgency its caller says, and moves to another relay should its own go. Files, terminals, ports: whatever a device offers is built on that, outside
the protocol, and in-process where the host is embedded, as [examples/forward](examples/forward/main.odin) forwards TCP in some 430
lines.

## Measured

`./x bench`, on one core of a Ryzen 9 9950X and a virtual disk, a million sealed 200-byte rows:

| | |
|---|---|
| memory, writing a million rows | 3.5 MB private |
| memory, holding them open | 2.0 MB private, the rest being file cache the system may take back |
| a running daemon | 0.4 MB private, one thread |
| an idle daemon | 0 wakeups, on Linux, macOS and Windows alike; one ping per relay per 45 s |
| written to disk | 560 bytes a row, 1.8 × the row itself, indexes and all |
| one small durable write | 0.26 ms; 4 KB, the one block it lies in |
| opening the store | 4 to 5 ms |
| a page of 50 rows found, read, decrypted | 0.14 ms |
| fingerprint of any range of the million | 0.2 µs |
| two level replicas of 20,000 rows reconnecting | under 400 bytes |
| one difference among 20,000 | under 6 KB |
| a streamed token, device to relay to device's screen | 1 ms |
| a call to another device through a relay | 0.07 ms on one machine, node to node, and 0.09 ms from a local client (`./x bench calls`, below); between continents, the ping |
| a link | 400 MB/s, one core doing both ends |
| checking all six platforms | 1 s |
| building the daemon | 1 s, or 10 s optimised; on an M5 Max, 0.3 s and 4.9 s |
| building and running the core's tests | 5 s; everything, 9 s |

`./x bench find`, the same machine, a million rows with a name, a number, a flag and twenty words of text, encrypted on disk. Every answer is the first 50 in order, and the exact count:

| | |
|---|---|
| memory, holding the rows and an index of all of it | 5.5 MB private, of which the rows take 3.9 |
| on disk | 255 bytes a row, for five columns, one of them every word |
| making it, when first asked | 1 s, and 2 s for each column; 11 s for the words; never more than a few tens of ms at a time |
| everything, newest first | 3 µs |
| everything, by a number | 32 to 40 µs |
| a name | 55 µs |
| a name, a range and a flag, by number | 0.3 ms |
| a wide range: 600,000 rows | 8 ms |
| a rare word; a word in 400,000 rows; a phrase | 20 µs; 5 ms; 8 to 11 ms |
| a word begun; misspelt; part of one | 2 ms; 5 ms; 3 ms |
| the sum of every number | 2 µs |
| the ten commonest names among 333,000 rows | 14 ms |
| one more row, known to all of it | 0.12 to 0.17 ms |
| opening it again | 11 to 19 ms |
| a text in 8,000 pieces, opened and put together: unmerged, and as it is kept | 8 ms; 2 ms |
| one word more in a text that is being written, of 200 words or 100,000 | 0.015 to 0.03 ms |

`./x bench calls`, on a Ryzen 9 5900X that other work shares, each process pinned to an idle core of its own: a call's
whole round trip, the median of 10,000 after 1,000 to warm, of 16 bytes and of 4 KiB each way. Where the machine was
busier, every figure, the floors too, was up to twice as long:

| | 16 B | 4 KiB |
|---|---|---|
| between two local clients of one embedded host | 3.4 µs | 5.5 µs |
| from a local client to its host | 2.1 µs | 3.2 µs |
| from a client in another process to zspd, over its local socket | 27 µs | 31 µs |
| from that client to another local client of the same zspd | 43 µs | 51 µs |
| from one node to another through a relay on the same machine, zspd serve | 68 µs | 104 µs |
| the same, from a local client of the first node | 91 µs | 140 µs |
| a bare round trip over a Unix socket; over TCP on loopback | 7.5 µs; 16 µs | 12.5 µs; 17 µs |

A call over a socket is mostly the kernel's: a call to zspd is one TCP round trip, and to another of its clients two.
Through a relay, a call is sealed and opened three times each way, end to end and on each of the two sessions it
crosses, which at 4 KiB is most of what it adds. With 32 calls under way at once, two local clients make 700,000 a
second, and a client and its host 1.2 million. The wasm relay under workerd, as the tests run it, takes 2 to 2.5
times as long as zspd serve.

`./x bench web`, a web device, on 8 cores of an EPYC 9455 under a virtual disk, Node 24 and headless Chrome 151; each figure the median of
many, and where runs differed, both:

| | |
|---|---|
| what a browser loads | zsp.js 30 KB gzipped, its worker 7 KB, the node 415 KB |
| opening a device made from nothing | 4 ms in Node; 48 to 50 ms in a browser: worker, node and store |
| opening it again, holding 100,000 rows | 27 ms |
| one small durable write | 1.5 ms on disk in Node, 0.7 to 0.8 ms in a browser's file system; 84 µs in memory |
| 100,000 rows, a thousand to a write | 4.3 s on disk; in a browser, 21,000 to 25,000 rows a second |
| a page of 50 rows of 100,000, to a client that holds none | 0.6 to 1.1 ms; in a browser, of 20,000, 1.2 to 2.6 ms |
| a question of 100,000 rows: the first 50 of 1,000, by a number | 2.5 ms |
| a streamed token, client to client of one device | 20 to 40 µs; in a browser, tab to worker to tab, 0.1 ms |
| a streamed token, web device to relay to web device's screen | 0.1 ms in Node, 0.2 ms between browsers; the first tokens of a new text, 1 ms, and 4 to 5 ms in a browser |
| memory, holding 100,000 rows and a page | 30 to 36 MB of the node's, 15 MB of the client's |
| `./x test` | 2.5 s longer than without any of it: 55 s |

## Using it

```sh
./x build                                   # build/zspd
zspd serve /var/zsp                         # a relay; prints its key
zspd create ~/.zsp                          # a space; prints its name
zspd relay ~/.zsp <relay key> ws://host:8787
zspd run ~/.zsp                             # this device's node

zspd key ~/.zsp                             # on another device,
zspd admit ~/.zsp <that> 1                  # on this one, at once, running or not,
zspd join ~/.zsp <space> <relay key> ws://host:8787 && zspd run ~/.zsp     # and there
zspd admin ~/.zsp <that>                    # let it admit others; `off` to take that back
```

A directory is one node's at a time: a second `zspd run` or `serve` there, or a Node device (`open({ dir })`), is told the store is
in use and touches nothing, and a node killed lets go of it with its process. The commands that change a space's roster speak to the
node running there, or with none keep the roster for it to read when it starts; `create`, `join` and `peer`, which change what a
node there keeps, fail while one runs. Keep the directory on a disk of the machine's own: a lock on a file system other machines share may not hold, and
zspd and Node refuse one they can tell is (NFS, SMB, AFS, 9p, cluster file systems, shared folders of virtual machines, network
drives on Windows, and on macOS whatever the system does not call local). See host/hold.odin.

A store that will not open: a node, or a zspd command, that cannot read what it keeps does not go on without it. That is the
device's key (`device.key`), a space's `keys`, `roster` or `roster.old`, the `token` or `relay` file, or a store's log or
pages. It says which file, and leaves it as it is. None is made anew in its place: the device's key is the device, which every
space's roster names, and a space's keys are all that open what was sealed under them. Make the file readable again (its
owner and mode, the disk, on Windows whatever holds it open) and start again. Only to abandon the device for good, remove
`device.key`, and the spaces' directories with it: the next start makes a new device, a stranger to every space, to be
admitted again as any other is. The same holds of a Node device's directory; in a browser, abandoning the device is
clearing the site's data.

On Linux, a node asks for a 2 MiB receive buffer for its direct links' UDP socket. Unprivileged, the kernel holds it
to `net.core.rmem_max` (212992 by default, granted as twice that), and everything works as it is: what a full buffer
drops is sent again. Optionally, so that a fast link loses less while the node is busy, let it have the whole 2 MiB,
either way:

- run zspd with `CAP_NET_ADMIN`, which lets it use `SO_RCVBUFFORCE`: in a systemd unit,
  `AmbientCapabilities=CAP_NET_ADMIN` (with `User=` someone other than root), and nothing else changes;
- or raise the limit for every program on the machine, which lets the plain request have it:
  `sysctl -w net.core.rmem_max=2097152`, kept across restarts by a line `net.core.rmem_max = 2097152` in a file of
  `/etc/sysctl.d/`.

Neither is needed for anything to work. Measured on one machine, a bulk call between two nodes over a path of 10 ms
round trip lost and sent again 1 to 3% of its packets with the buffer as granted unprivileged, and
0.02 to 0.1% with the whole 2 MiB. `./x bench stalls --delay 5` and `./x bench stalls --delay 5 --forced` measure it on
yours (see bench/stalls.py).

```luau
local zsp = require("zsp")

local Message = { author = zsp.string(16), body = zsp.text(17), stars = zsp.number(18) }
local client = zsp.connect(host) -- a socket, a clock, a scheduler: see Host

local window = client:window({ scope = 1, list = "chat/42", table = Message }, function(state)
    render(state.rows, state.before, state.after) -- at most once a turn; unchanged rows are the same tables
end)
window.visible(first, last) -- as the user scrolls, either way, for ever

client:write(1, function(change) -- one commit, which every window is shown whole (SPEC.md §8, Commits)
    id = change.insert(Message, "chat/42", os.time(), { author = "model" })
end)
local w = zsp.where
local found = client:ask({
    scope = 1, table = Message,
    where = w.all(w.matches("body", "quick fox", { prefix = true }), w.any(w.is("author", "ann"), w.over("stars", 3))),
    order = { "best" }, limit = 50, totals = { authors = { "facet", "author", 10 } },
}, function(answer)
    render(answer.rows, answer.total, answer.totals.authors) -- again whenever it is no longer so
end)
found.move(50) -- another stretch of it
local now = client:fetch({ scope = 1, table = Message, where = w.is("author", "ann") }) -- once, and no more

local text = client:text(id, Message.body)
text.append(token) -- seen everywhere at once; durable a piece at a time
text.sealed() -- durable now, as far as typed: yields until it is acknowledged

client:serve(1, "run", function(call, data) ... end)
local answer = client:request(device, 1, "run", data)
local copy = client:call(device, 1, "copy", first, { urgency = 6 }) -- a stream each way, behind what is urgent

client:close() -- drops nothing, pipe or none; client:flushed(timeout) yields until all it wrote is durable, or says what was not
```

In a browser or Node, the device is the node, and the client is the Luau one, in TypeScript:

```ts
import { open, columns as c } from "zsp";

const device = await open({ name: "chat" });     // in Node: open({ dir })
await device.join(space, { key: relayKey, url: "wss://relay.example" }); // or device.create(), and govern it
const client = device.client();
const window = client.window({ scope: 1, list: "chat/42", table: Message }, (state) => render(state.rows));
await client.write(1, (change) => change.insert(Message, "chat/42", Date.now(), { author: "model" })); // durable here
client.text(id, Message.body).append(token);
await client.close(); // once all it wrote, and typed, is durable: nothing is dropped, its pipe up or not
```

`web/` is the package `zsp`, for Node 24.15 or later and browsers. `./x web` builds what a browser loads into `web/dist`:
`zsp.js`, `worker.js` and `node.wasm`, to be served side by side, as each finds the next by its own URL. `open` takes:

| option | |
|---|---|
| `name` | in a browser, the store, under `zsp/` in the origin's private file system; the tabs of an origin share one device |
| `dir` | in Node, the directory the device is kept in, held as zspd holds its own |
| `full` | replicate everything (Node's default), not only what clients watch and ask about (a browser's default) |
| `keep` | what a partial device keeps of what it no longer watches: `{ days, bytes }`, 30 days and 256 MiB unless said; `false` keeps all |
| `credential` | presented to relays |
| `udp` | in Node, direct links: `{ port, stun }`, or `false` for none; a browser goes through relays alone |
| `worker`, `wasm` | in a browser, where `worker.js` is, if not beside `zsp.js`, and `node.wasm`, if not beside the worker's script |
| `onFailure` | told if the node stops of itself, as when storage fails |

`open` rejects with `StoreLocked` (exported) when another tab, or the browser, holds the store. `device.local()` is the
device's local space, which never leaves it, for panels, drafts and the like; zspd keeps the same in `<dir>/local`.

In Odin, the client is the Luau one too, as package `client` ([client/types.odin](client/types.odin)). It speaks to a
`host.Host` in the same process over an in-memory pipe, as any local client of that host, held to what the host's
authenticator grants its credential; or to a zspd beside it over a WebSocket, with its token. Callbacks are a procedure
and a pointer, told on the loop's thread at most once a turn; what waits (`flushed`, `fetch`, `request`,
`editor_sealed`) turns the loop itself, and so gives up at once within a callback, which the loop is in the midst of,
and once the host has stopped or been let go of:

```odin
import zc "libs:zsp/client"

Message := zc.Table{zc.string_column("author", 16), zc.text_column("body", 17), zc.number_column("stars", 18)}
c := zc.open_in_process(&h, credential)        // or zc.open_websocket("127.0.0.1:4000", token); zc.local_space(c)
w := zc.window(c, {scope = 1, list = "chat/42", table = Message}, proc(data: rawptr, s: ^zc.State) {
    render(s.rows, s.before, s.after)             // valid until it is told again
}, app)
zc.window_visible(w, first, last)
zc.write(c, 1, proc(ch: ^zc.Change, _: rawptr) {
    zc.insert(ch, Message, "chat/42", u64(time.now()._nsec), {{"author", "model"}})
}, nil, proc(data: rawptr, out: zc.Outcome) {/* durable, or why not: zc.uncertain(out.why) */})
asked, _ := zc.ask(c, {scope = 1, table = Message, filter = zc.over("stars", f64(3)), order = {"best"}}, show, app)
e, _ := zc.text(c, id, body); zc.editor_append(e, token); zc.editor_close(e)
zc.serve(c, 1, "run", handler); answer, fault, ok := zc.request(c, device, 1, "run", data, time.Second)
zc.close(c); ok, why := zc.flushed(c, 10 * time.Second); zc.destroy(c)
```

Where neither is at hand, as in wasm (`wasi_wasm64p32`, `js_wasm32`), which has no sockets, threads or host, the embedder carries
the session's bytes, as a WebSocket's binary messages would, with `zc.open_pipe(transport, credential)`. The transport opens,
sends and closes; it may set and cancel timers and say the time, and must in wasm, where the client is built without the
host and nbio. The embedder says what happened with `zc.pipe_opened(c)`, `zc.pipe_received(c, bytes)` and `zc.pipe_lost(c)`,
and opens again when asked. A timer the client sets fires once or is cancelled, never both, and none is left set once
it is let go of; then the transport's `released`, if given, is told once, after anything else asked of it, whether `destroy`
was called within a callback, and so later, or not. Nothing turns such a client's loop but the embedder's, so what would
wait (`fetch`, `flushed`, `editor_sealed`) gives up at once, saying `zc.CANNOT_WAIT`, and `request` faults `.Cannot_Wait`,
unless `turn_with` gives it a loop; `zc.can_wait(c)` says which.

A relay asks whether a device may use it for a space: for accounts, quotas and billing, and no more, as a device let in by
mistake is in no roster and has no key. A device presents its credential with `zspd run --credential=<token>`,
`host.Config.credential` or `open({ credential })`; `zspd serve --allow=<space>,...` serves those spaces and no others.

### A relay on Cloudflare

The relay is a Durable Object per space, each kept in an R2 bucket with its object's SQLite as a cache. Authentication is
a function ([relay/src/worker.js](relay/src/worker.js) serves whoever presents `ACCESS_TOKEN`; [examples/relay](examples/relay)
checks a JWT):

```js
import { relay, Space } from "./index.js";
export { Space };
export default relay({ authenticate: async ({ space, device, credential, env }) => isCustomer(credential, env) });
```

```sh
cd relay
wrangler r2 bucket create zsp-relay --location weur   # near the objects: R2 is far slower from far away
wrangler secret put RELAY_SECRET                      # 64 hex digits: openssl rand -hex 32
wrangler deploy                                       # builds relay/src/relay.wasm with ../x wasm
```

`GET /` then answers with the key devices pin: fetch it once, with something that checks certificates, as a browser or
curl does. `wrangler.toml` binds the bucket as `STORE`; without it, a space is kept in its object's SQLite alone, until
that is full. To run it on this machine under workerd: `./x wasm && cd relay && npm ci && node dev.mjs [port] [address]`,
which prints its key and address, reads the settings below from its environment, and with `NO_R2` set has no bucket.
Settings, all optional but `RELAY_SECRET`:

| variable | |
|---|---|
| `RELAY_SECRET` | 64 hex digits, required: the relay's secret key, from which the key devices pin comes |
| `ACCESS_TOKEN` | with relay/src/worker.js, the credential a device must present; unset, anyone may use the relay |
| `STORAGE_LIMIT` | bytes of SQLite a space may use (none of the relay's own unless set) |
| `FULL_WAIT` | ms a space that filled its SQLite answers `507` to new connections, 60000 |
| `CACHE_BYTES` | with a bucket, the object's cache of pages and log, 64 MiB, at most a quarter of `STORAGE_LIMIT` |
| `PAGES_KEPT`, `BLOCKS_KEPT` | pages and 64 KiB stretches of log kept in memory, 2048 and 64 |
| `QUIET_MS`, `QUIET_TAIL` | after so long with nothing happening, 1000 ms, a checkpoint if there is that much log to replay, 256 KiB |
| `HANDSHAKE_MS` | ms a connection may go without a session before it is let go of, 15000 |
| `UNREADY_MOST`, `SOCKETS_MOST` | connections a space holds without a session, 32, and in all, 256 |
| `STATS` | `1` to answer `/<space>?stats`, `?probe` and `?evict=warm\|cold\|empty`, and to count the most the object holds for its devices, for measuring |

### A relay on Rivet

On [Rivet](https://rivet.dev), the relay is Rivet actors in Odin, one per space, each space kept whole in its actor's
SQLite, with no object storage. `relay/rivet` is an opm project of its own, which needs libcurl's headers to build
(`libcurl4-openssl-dev` on Debian and Ubuntu) and runs on POSIX systems only:

```sh
cd relay/rivet && opm build src -out:build/zsp-relay-rivet
RIVET_ENDPOINT=http://127.0.0.1:6420 RIVET_TOKEN=dev RELAY_SECRET=$(openssl rand -hex 32) FRONT=0.0.0.0:8787 \
    RIVET_ENVOY_STATE=/var/lib/zsp-relay/envoy build/zsp-relay-rivet
```

Its first line is the relay's key, which devices pin. A local engine (docker, on :6420, token `dev`):
`relay/rivet/.opm/pkg/github.com/zeronsh/rivet/scripts/engine.sh`, once opm has fetched rivet. A space's relay address
is `ws://<front>/`, where the front takes devices' connections and passes them to the engine's gateway with its own
token; put TLS before it for browsers on https pages. Never give devices an address with a token in it unless the token
is good for the gateway alone: a roster holds its relay address, every member of the space keeps the roster, and the
engine's admin token (`dev` locally) lists every space's actor and destroys it with its SQLite. Authentication is
`ACCESS_TOKEN`, or an `Authenticate` proc in `relay.Config` in a program of your own that registers the relay
(`relay.register`). The front can run on its own, before actors another program serves:
`opm build front -out:build/zsp-relay-front`, run with `RELAY_KEY` (the relay's public key) in place of `RELAY_SECRET`,
and the same `RIVET_*`, `FRONT` and `FRONT_*` settings.

| variable | |
|---|---|
| `RELAY_SECRET` | 64 hex digits, required: the relay's secret key |
| `ACCESS_TOKEN` | the credential a device must present; unset, anyone may use the relay |
| `RIVET_ENDPOINT`, `RIVET_TOKEN`, `RIVET_NAMESPACE`, `RIVET_POOL` | the engine, as rivet's `config_from_env` reads them |
| `RIVET_ENVOY_STATE` | a file on local disk, one per host and process, never copied or deleted, so that a process started after one was killed has its actors back at once rather than after 40 s |
| `FRONT` | `host:port` where devices connect; unset, there is no front |
| `FRONT_TRUSTED` | comma-separated addresses or CIDR blocks of proxies before the front that send the PROXY protocol's header (v1 or v2); their connections count as the client it names |
| `FRONT_MOST`, `FRONT_PER_CLIENT` | connections the front holds in all, 4096 (held to (descriptor limit - 256) / 2, and to a quarter of its memory / what it counts for each, 80 KiB with 4 KiB pages and 116 KiB with 16 KiB), and from one client, 128 (an IPv4 address or IPv6 /64), held to a 32nd of all unless set, and an IPv6 /48 to 8 times that and a quarter of all |
| `FRONT_SPACES_PER_MINUTE` | distinct spaces one client may connect to in a minute, 256 (0 for any): one more is answered 429 |
| `FRONT_ALL_SPACES_PER_MINUTE` | distinct spaces all devices may connect to in a minute, 60000 (0 for any): one more is answered 503 |
| `SLEEP_MS` | how long an actor with nobody connected and nothing due waits before it sleeps (rivet's default if unset) |
| `QUIET_MS`, `QUIET_TAIL` | as on Cloudflare |
| `HANDSHAKE_MS`, `UNREADY_MOST`, `SOCKETS_MOST` | as on Cloudflare, per actor |
| `PAGES_KEPT`, `LOG_KEPT` | 4 KiB pages, 65536, and bytes of log, 64 MiB, kept in memory by the whole process, shared among its spaces |
| `LOG_DEBUG` | set, debug lines too, among them the most each actor holds for its devices |

### Embedding

Embedding in Odin is the same question asked of `host.Config.authenticate`, or of `zsp.Host.authenticate` if you bring
your own I/O; and an embedding host serves calls in-process, by `host.host_serve` and `host.host_call`
([examples/forward](examples/forward/main.odin)).

### Using ZSP from another Odin project (opm)

ZSP is an [opm](https://github.com/zeronsh/opm) package (`odin.toml`). In your project's `odin.toml`:

```toml
[dependencies]
zsp = { git = "https://github.com/zeronsh/zeron-state-protocol", version = "v0.1.0" }   # or branch = "main", or { path = "../zeron-state-protocol" }

[build]
flags = ["-define:ODIN_NBIO_QUEUE_SIZE=256"] # as ZSP builds: a dependency's flags are not passed for it
```

ZSP's event loop is [odinlibs](https://github.com/zeronsh/odinlibs)' `nbio`, which opm fetches with it, at the commit
ZSP's `odin.lock` pins. A program has one odinlibs: if yours uses it too (`async`, `http`), its nbio is ZSP's, one
package with one event loop to a thread. Depend on the same odinlibs ZSP does, or choose one for both with
`[overrides]`, as opm refuses two different pins of one module.

The repository is one module of several packages, so import the ones you use by their directory. Plain `libs:zsp` names
the repository, which is no package:

```odin
import "libs:zsp/client" // or "pkg:github.com/zeronsh/zeron-state-protocol/client"
import "libs:zsp/host"

h: host.Host
host.host_init(&h, {dir = dir, authenticate = authenticate}) or_return // the device's key made in dir, if it has none
defer host.host_destroy(&h)
c := client.local_space(&h, "my app")       // the device's own space, never synced, through the Odin client
client.wait_ready(c, time.Second)
client.write(c, 1, proc(ch: ^client.Change, _: rawptr) {
    client.insert(ch, Layout, "layout", 1, {{"panel", "left, 240 wide"}})
})
```

To keep a node running beside your program, as an app keeps one in the background, call `host_init`, `host_run` and
`host_destroy` on a thread of their own, whose event loop the host takes; `host_stop`, from any thread, has `host_run`
return. While it runs, the node is the host thread's alone: reach it as a client does, over WebSockets (`listen`), or
by calls served in-process. `host.space_open` opens a space to sync.
[examples/opm](examples/opm) is such a project, which uses nbio itself, built and run by `./x test`.

### Pairing a user's devices from an embedded Odin app

Everything zspd's commands do to a space's roster, an embedding app does in its own code ([host/govern.odin](host/govern.odin)):
`host.space_govern` on a space its running host has open, signed as that device, taken by its node and said to every peer at
once; `host.dir_govern` on a device's directory with no node of the process running there, as zspd does. Errors are values:
`host.Govern_Error`. There is no pairing flow in ZSP, and no invite: the user's device that is in the space admits the new one
by its key, which the app carries between them however it likes (a QR code, its own account service, a typed code). The app's
backend need never be an admin.

```odin
// On the new device: its key, to carry to the other.
key := host.device_key(&h)                       // host.Device_Key: 64 bytes, its key and its signer's

// On the user's device already in the space, an owner or admin of it:
_, err := host.space_govern(h.spaces[0], host.Admit{key = key, scope = 1, rights = {.Read, .Write, .Call}})
id: zsp.Key32
copy(id[:], key[:32])                            // which device it is: its key's first half
host.space_govern(h.spaces[0], host.Set_Subject{device = id, subject = "ann's phone"})   // whose it is
host.space_govern(h.spaces[0], host.Set_Admin{key = key, on = true})   // so that it may pair the next, if you like

// On the new device, told the space's id and its relay as well: it joins, and syncs once the roster reaches it.
s := host.space_open(&h, space)
host.dial(&h, s, relay_key, relay_url)           // where the relay keeps the space: host.space_url(url, hex of space)

// Later, a lost phone: cut off, and the scopes' keys changed so that it reads nothing written after.
host.space_govern(h.spaces[0], host.Revoke{device = id, scope = 0})
```

`host.space_create` makes a space the host's device owns; `Add_Scope`, `Add_Owner` and `Add_Relay` do what `zspd scope`,
`owner` and `relay` do. Who is in it is the space's `node.roster`, as `zspd members` lists it. Here, `opm build
zspd -out:build/zspd` builds the daemon with the Odin release `odin.toml` pins, which is the one CI and `./x` use; only
your own project's `[toolchain]` chooses yours.

## Users, teams and organizations

`zspd` with no arguments lists its commands: `scope`, `admit`, `revoke`, `subject`, `members`, `admin`, `owner` and the
rest govern a space's roster. [examples/directory.py](examples/directory.py) keeps a space the same as your own directory
of people and teams, run on an admin device whenever it changes; [examples/organization.py](examples/organization.py)
lays out an organization; [examples/apps](examples/apps/main.odin) gives each application on a machine its own scopes
through `authenticate`; [examples/luau/workspace.luau](examples/luau/workspace.luau) names scopes in rows. They are run
with the tests.

## Working on it

`./x check` type-checks every platform, `./x test` runs everything, `./x sim 10000` runs ten thousand seeded networks that fragment, partition, crash, lose
unsynced disk, disagree on the time, have rights given and taken away, and conflict, `./x crash <first> <seeds> [-define:ZSP_SEGMENT=65536 ...]` runs every sim that kills, cuts power or fails a disk at the sizes given, as the nightly sweep does, saying each seed that fails as the one command that runs it alone, `./x nat` punches through real NATs in network namespaces, `./x slow` watches a Durable Object sleep, `./x web` builds what a browser loads. Needs [`opm`](https://github.com/zeronsh/opm), which `./x` has install what `odin.toml` depends on (odinlibs' nbio, in
`.opm/`), `odin` (the release `odin.toml` pins: `./x odin-release`, or the one opm installs, `opm env`), `wasm-ld`, `lune`, `luau-analyze` and `luau-ast` (both in Luau's release), `node` (24), `python3` with pip (`./x lint` fetches its
tree-sitter tokenizers into `build/` with it), and Chrome for the browser tests (found where the platform keeps it, or at `$CHROME`).

The Odin release is pinned in one place, `[toolchain]` in `odin.toml`, which opm installs, checked against `odin.lock`,
for `opm build`, `./x` and CI. Move it in a pull request that does nothing else: that line, and `odin.lock` as `opm sync`
rewrites it, once `./x check`, `./x test` and `./x selftest` pass on Linux, macOS and Windows and `./x bench streams` is
no worse. `.github/workflows/upstream.yml` runs `./x check` and `./x test` each night with the newest release and nightly,
so what a move would meet is known first. nbio, the event loop, is ZSP's own, in
[odinlibs](https://github.com/zeronsh/odinlibs): a change to it is made and released there, and taken here by moving the
dependency in `odin.toml` (`opm update odinlibs`). To work on both at once, `opm link odinlibs ../odinlibs` builds against
your checkout, and `opm unlink odinlibs` goes back to the lock's.

The repository has no comments, and no prose but this README, [SPEC.md](SPEC.md) and [LICENSE](LICENSE): `./x lint`
holds it to that (ZSP001, no comments; ZSP002, no prose), and `./x check` runs it. Open work is tracked as GitHub issues.
`git config core.hooksPath .githooks` enables the pre-push hook, which runs `./x pre-push` to lint the commits being pushed.

## License

[MIT](LICENSE)
