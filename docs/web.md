# In a browser, or Node

A browser tab is a device: it has its own key, its own encrypted store, its own node, and it meets the space's other devices at
a relay, as zspd does. The node is the very same Odin, `zsp` and `find` compiled to WebAssembly (`web/wasm`); what it is lent is
files, a clock, entropy and WebSockets. Applications speak to it with a client in TypeScript (`web/src`) that does what the Luau
client does, in the same words, and is held to the same tests.

```ts
import { open, columns as c, where as w, mirror as m } from "zsp";

const device = await open({ name: "notes" });     // a browser's own; in Node, open({ dir: "/var/lib/notes" })
if (!device.space) {
  await device.join(space, { key: relayKey, url: "wss://relay.example" });   // once admitted: give an admin device.key
  // or make one's own: await device.create(); await device.relay(relayKey, url); await device.admit(other, 1)
}
const client = device.client();

const Message = { author: c.string(16), body: c.text(17), stars: c.number(18) };
const window = client.window({ scope: 1, list: "chat/42", table: Message }, (state) => {
  render(state.rows, state.before, state.after); // at most once a turn; rows that did not change are the same objects
});
window.visible(first, last);

let id = "";
await client.write(1, (change) => (id = change.insert(Message, "chat/42", Date.now(), { author: "model" }))); // durable here
const found = client.ask({ scope: 1, table: Message, where: w.matches("body", "quick fox", { prefix: true }), order: ["best"] }, (answer) =>
  render(answer.rows, answer.total),
);
const text = client.text(id, Message.body);
text.append(token); // seen everywhere at once; durable a piece at a time
client.serve(1, "run", (call, data) => call.send(work(data)));
const answer = await client.request(deviceId, 1, "run", data);
const copy = client.call(deviceId, 1, "copy", "", { urgency: 6 }); // both ways: copy.send, copy.ondata, copy.finish
```

What a column holds is typed: `Row<typeof Message>` is `{ id, order, author?: string, body: string, stars?: number }`. Ids are hex.
Positions in a text count UTF-16 code units, as a string's indices do, and never fall inside a character. A write's promise
resolves once the write is durable on this device. Structured state is `mirror`, as in [mirror.md](mirror.md): documents are plain,
frozen objects and arrays, and `update` hands out a draft that copies only what it changes. What is in one is asked about, without
opening it, as a question is: `m.ask(client, { scope, name, schema }, ["tasks", id, "steps"], { where, order, limit }, (found) =>
render(found.rows))`, typed by the schema and the path, which names items and nodes by their ids in hex.

A call has an urgency, from 0, the most urgent, to 7, the least: 3 unless `call` or `request` is given `{ urgency }`, and any
other is a `RangeError`. It is the urgency of the stream between devices that carries the call, so what is interactive, such as
keystrokes at 1, goes ahead of what is bulk, such as a copy at 6. A call made to this client has none of its own to say.

What comes in a call is credited only as it is taken: told to `ondata` that returns nothing, or that returns false and says
`consumed` once it is done. So a reader that does not keep up holds up whoever sends, with no more than a call's window between.
What is sent goes only as there is room: `room` says how much may go at once, and `onroom` when more may; `finish` goes after
whatever waits.

## Partial and full

**A browser's device is a partial replica; one in Node is a full one, as zspd is; either can be told otherwise.** A full replica
holds the whole of every scope it can read. A partial one holds what its clients watch and ask about, fetched through a relay
as it is wanted, and so has the end of a list of a million rows as soon as it has the end of a list of ten, and never needs room
for the whole space: what a browser can store, and how fast its network is, are no longer what a space is bounded by.

```ts
const device = await open({ name: "notes" });                      // in a browser: partial
const whole = await open({ name: "notes", full: true });           // or a full replica, which holds everything
const kept = await open({ name: "notes", keep: { days: 7, bytes: 64 << 20 } }); // what is kept of what is no longer watched
```

**A window is served at once from what is held, and then as a full replica says.** A partial device answers a window from what
it holds straight away, with the status `"stale"`; once a full replica (a relay is one, and pages a list as any is) has said what
the window spans and how much lies beyond it, `"ready"`. A window that a full replica says ends sooner than it was first shown
to, as one answered from a cache with gaps does, asks for what lay beyond again, as scrolling there would. `"ready"` means kept
up by a full replica now: when the last one goes, the window is `"stale"` again, and `"ready"` once one is back. A full
device's windows are bounded the same way where it reaches another full replica, as it may hold only some of the space yet,
while it is being brought level: a window of the last 50 rows is 50 rows, not every row that came before the last did, and
`"ready"` once that one has said so, which it says before it sends the rest. A full device that reaches no other is all
there is, and its windows are `"ready"` at once.

**A question is answered by a full replica that can read, when one is reachable**: a zspd device, or a browser's opened with
`full: true`. The partial device holds the rows of the answer, and keeps them up. When none can read, but a relay holds the
space, the list a question names (`where.inList`, as every question of `mirror.ask` does) is fetched whole from the relay,
and the question is answered as a full replica would answer it, `"ready"` once the relay has confirmed it all. A question
that names no list, or that joins rows of others (`refers`, `referred`), is about more than one list, and is answered from
what is held, `"stale"`, for that is all it can be: in a space with nobody who can read but partial devices, such a question
stays `"stale"` for as long as nobody who can read is reachable, however long that is, and is `"ready"` only once one is.
Answering it whole would mean fetching whole scopes, which is what a partial device is not.

**What a partial device keeps, and for how long.** Whatever is watched or asked about, and whatever it wrote that no full
replica is yet known to hold, it keeps, however long; after a crash too, for its log says which of what it replays its own
clients wrote, and what others did it may let go of as ever. Of the rest it keeps a list for 30 days after it was last watched or
written in, and no more than about 256 MiB of everything, letting go of the lists watched least lately first, and of what lies
outside watched ranges last of all; `keep: { days, bytes }` says otherwise, and `keep: false` keeps everything. It looks once
it has opened, when a checkpoint leaves it holding much more than it may, and when a list comes of age, and does so a step
at a time; what it lets go of comes again, through a relay, when it is next watched. `device.usage()` says what it holds and
the memory its node has.

**Offline, a partial device is what it holds.** It shows every window and answers every question from what it has, saying
`"stale"`; it writes as ever, durably, and what it writes reaches the others once it reaches a relay again; and texts are typed
in as ever. After a restart it is the same. What it never watched it does not have until it is back: open what you will want
on a plane before you board.

**A device may be either, from one start to the next, and loses nothing.** One that was partial and is now full fetches the
rest. One that was full, and so has said it holds what others then forgot, goes on as a full replica, though opened partial,
until it is level with another full replica, which then holds all it held that it lacked; and it is partial from its next
start. So is a store kept before there were partial browsers: a browser that held a full replica before it updated is a full
replica for its first session after, as every one of its sessions was before, fetching what it lacks, until it is level, and
partial from its next start. That is deliberate: it is what makes the switch lose nothing. The tabs of an origin share one device, and whichever runs it opens it as
it says: give them all the same options.

## Local space

**Every device has a local space, for what is never to leave it**: panels, widths, drafts, what was last open. It is a space
of its own, whatever space the device is of, or none: this device, by its own key, is its only member and owner, scope 1 its only
scope, and it is never joined to a relay, dialled, admitted to or announced. A client of it is a client like any other: writes
are shown at once, and their promises resolve once they are durable on this device.

```ts
const ui = device.local();                    // or device.client().local(): the same space
await ui.write(1, (change) => change.insert(Panel, "panels", 1, { side: "left", width: 320 }));
```

**It is kept with the device, under the device's lock.** In Node it is `dir/local/`, held by the same lock file as a device
opened there would be, so that only one of them ever has it. In a browser it is `zsp-local/<name>` in the origin's file system,
apart from `zsp/`, where every store a device can be named is, and only the tab running the device opens it: two tabs never open
it twice, and it passes to the next tab with the device. A file `local-space`, saying the device's id, marks it as one: a local
space is never opened as a device, which could then be joined to a space and sent to its relays; nor does zspd open
`<dir>/local` of a device's directory as a device of its own.

**Nobody governs it.** Its node takes no relay, admits nobody, and is joined to nothing: asked to, it refuses; and it dials no
relay, whatever its roster says.

**A local space that will not open is refused, never fatal**, as zspd's is: one made by another key (the device's store made
anew, its key with it, and `local/` kept), or a store there that is not one. The error, said once, names the directory to remove
to have a new one made; nothing in it is changed, removed or made again; it is not tried again while the device is open; and
the device's own space goes on. A client of it is turned away, as by a node with no local space.

**It costs nothing until it is used.** It is a node of its own beside the device's, in the same thread and sharing the compiled
module: about 4.6 MiB of memory once its first client dials, and none before. Idle, it sets no timers and runs nothing. Should it
fail, it is opened again as its clients dial again; the device's own node goes on regardless.

**A client asks for it in its Hello, wherever its node is.** `client.local()`, or `new Client({ connect, local: true })`, says flag
32 in its Hello, and the device, here as in zspd, takes the pipe to its local space for it. The client reads the node's Hello
before it writes anything, and lets go of a node that does not say its session is of the local space, as an older one would not:
it fails with "the node has no local space". A client of the space a device is of lets go of a node that says it is.

## How it is put together

**The client speaks to the node as every client does.** `Client` is the local client of SPEC.md §8, over a pipe: to the node in
this process, or in a worker, by messages; or to zspd on the same machine, by a WebSocket, which works in Node, where nothing sends
an `Origin`. So it is exactly as correct as the other clients, whatever it is connected to; the tests that hold the Luau client hold
it, and the same suite runs against zspd, against a node of its own, and in a browser.

**A browser's node runs in a dedicated worker**, for only there may a page's files be read and written synchronously, which the
store needs: the origin private file system, through handles each of which holds its file until closed. Tabs of an origin share one
device. Each has a worker; whichever holds the store's lock (Web Locks) runs the node, and the others carry their tabs' pipes to it
over a BroadcastChannel of their own. When the tab running it goes, its lock goes with it; the next worker in line opens the store
and says so, every pipe carried to the one before breaks, and every client dials again, as it does whenever a pipe breaks, losing
nothing: what was not acknowledged is sent again, and what was watched is watched again. Should storage fail, the node stops
rather than go on with what may be lost, every tab is told, and what was asked of it and not done is said to have failed, while
what was being done as storage failed, which may or may not be durable, is said to be `Uncertain`; a worker
whose node stopped, or could not start, breaks the pipes it carried, and gets in line for the store again when its tab next wants
the device, as its clients dialling again do: so the device runs again once it can, and is tried no more often than they dial.
A store is named by a path of the origin's file system, under `zsp/`, whose empty parts are none: `"notes"`, `"notes/"` and
`"/notes"` are one store, with one lock; a name of no parts, or with `.`, `..` or a backslash, is a `RangeError`.
What is durable is what a file's flush made so. In Node, a store's directory, and each above it made with it, is also synced
into the one it was made in as it is made, on Linux, the BSDs and macOS; Windows flushes no directory, and NTFS keeps one made
with the first file flushed in it, which comes before anything there is said to be durable. The origin private file system
gives no way to sync a directory, and the File System standard promises nothing of when one made by `getDirectoryHandle` is
kept, nor any file's name in it: only what `flush()` of a sync access handle writes is said to be written. A store there is as
sure of its directory, and of its files being found, as its browser makes the origin's file system across a loss of power.

**The store's lock is let go of only once none of its files is open, or being opened.** Each file is held by its handle until
it is closed, and the next to have the lock would find it held. So a worker whose node fails, whether as it opens or after,
tells every tab at once, closes what it has open, and lets go of the lock once whatever was being opened has been had, and
closed, whatever stopping the node throws; one closed, or put away, as it opens the store gives up opening it, closes at once
what it has of it, tells nobody it failed, and only then says it is closed; one in line gives up its place. Closed or put
away, a worker waits on nobody, and tells nobody anything more, its tab nor any other, but that it is there while it still
holds the store: what it asked of whoever holds the store, the pipes it carried there, and the times its tab asked for are
let go of, and the tab, closing its device, tells its clients of no time as up. A tab frozen or left as its device closes stops its worker, as ever.
Chromium lets go of the lock as soon as the worker that held it is gone, which may be before it has let go of
that worker's files, and a worker given the lock may find a file held still: it tries again a millisecond later, then two,
then four, up to a quarter of a second apart, holding the lock throughout. Measured in Chrome 151 it was never needed, the
files let go of before the lock every time, whether the worker was stopped mid-task or not, its tab closed, reloaded, frozen or
left, or its renderer crashed; but Chromium has been seen to hold a file for more than a second, and for ever, until it is
restarted. Held for two seconds on end, counted afresh for each file found held, and each time it is, the store is said to be locked: `open` rejects with `StoreLocked`, exported, whose message says
so, and `onFailure` is told it, as every tab is; nothing was opened and nothing is lost, and the next `open`, or the next time a
tab wants the device, tries again; a segment of the log found held so as it is opened later stops the node as `StoreLocked`
too. So it is, too, when whatever holds the store's lock answers nothing: a live holder answers what it is asked at once, or
once it has opened the store, and says it is there when asked while it gets on with opening it, or letting it go (one stuck,
waiting on a file or a fetch that never ends, is not there for anything that waits on it). What has waited on it for three
seconds, an ask, or a pipe sent something and answered nothing, has it asked whether it is there, unless another worker has
just asked, for what it says every worker hears, which it says once a second at most; and silent for as long again it is
taken to be hung, as a tab whose worker hangs is, or a crashed renderer the browser has not let go of (Chrome on Linux has been
seen to keep one, and its lock, until it is restarted). What was asked of it fails with `StoreLocked`, every pipe carried to
it is broken, and the tab is told; the worker stays in line, and runs the device should the store ever be let go of. A worker that has the store's lock says so at once, however the one before it went, and whatever waited on that one is
waited on it no more: the next is waited on afresh, and asked whether it is there before it is given up on. With
nothing waiting, nothing is asked, and no timer is set. An application may tell its user that another tab, or the browser, holds the store, and to close
the one or restart the other.

```ts
import { open, StoreLocked } from "zsp";
try {
  device = await open({ name: "notes" });
} catch (e) {
  if (e instanceof StoreLocked) showRestartHint(); // and try again when they say
  else throw e;
}
```

**Nothing written is dropped as a client ends.** `client.close()` seals what its editors have typed, whether or not its pipe is
up, and lets go of the pipe only once everything it wrote is acknowledged, durable on the node it speaks to; closed while its pipe is
down, as while a tab hands the device on, zspd starts again or a relay blinks, it dials again to deliver it, and does nothing else.
It returns a promise that resolves then, at once if nothing waits, and rejects only should what it wrote never be durable: no node
to dial, one that refuses the client for good, or a scope it may no longer write in. `editor.commit()` and `editor.close()` resolve
once what the editor sealed, and all the client wrote before it, is acknowledged; and a change of nothing, `client.write(scope, () =>
{})`, is a barrier, resolving once everything written before it is. Whoever does not wait for any of these loses nothing by it; and
a write's own promise never rejects, as it never did, but for a signal it is given. The contract is this: **a promise that has not
settled is the client still trying, and nothing is ever dropped unsaid.** A node that will not come back cannot be told from one
that will, so it is the application's to give up: `close({ signal })` and `write(scope, f, { signal })` take an AbortSignal, and
given up on they reject with `Undelivered`, which says how many rows, cells and bytes were not acknowledged; a client closed and
given up on, or refused for good by its node, dials no more, and what it held, or seals after, is never delivered, and said not
to be. What is sealed in a scope the client may no longer write in, its right taken away as an editor typed there, is never
delivered either, and never said to be: whatever waits on it, a commit, the editor closed, a barrier, the client closed, is told
so, and its editor says so for as long as it is asked; and so the client's close says, should anything it wrote never be
delivered, once all else it wrote is acknowledged, for what is refused in one scope never cuts short the delivery of what was
written in another. **What may have been delivered is never said not to be.** What was said to a pipe that went before the node
acknowledged it, and is then never acknowledged (the next pipe says the client may no longer write there, or refuses the client, or
there is no node to dial), the node may have taken and made durable: whatever waits on it is told `Uncertain` (exported), never that it
failed, and a close or barrier that covers it and what plainly failed says `Uncertain`. Look before writing it again. A node names
what it refused in its Ack, which then plainly failed; what was never said to a pipe plainly failed too. A signal given up on already
gives up before anything is sealed, sent or dialled for. The Luau client's `close()` and `commit()` never yield, and never
drop anything either; `client:flushed(timeout)` and `editor:sealed(timeout)` yield until the same is so, returning `true`, or
`false` and why, how much was not delivered should `timeout` seconds pass first, after which a client closed dials no more. A why
that `zsp.uncertain(why)` says is Uncertain, beginning `"Uncertain: "`, is what may or may not have been delivered.

A client is told what it wrote is durable only by an Ack from the node that made it so: so a write acknowledged to a tab that
does not run the device is durable at the node of the tab that does, and the first tab going, right after, takes none of it with
it; what was not yet acknowledged was not promised. A pipe carried to another tab's worker is closed behind all its client sent,
and only once that worker has heard the close. Every client made on a device's `connect`, by `device.client()` or not, is the
device's to see to. As the tab is hidden, which a browser makes sure of before it freezes a page or throws one away, and gives it
time to run, what their editors typed is sealed and sent, and the node makes it durable then; frozen or left, they are sealed and
sent again, and should anything sent not yet be acknowledged, the worker is not stopped with it on its way: every pipe is closed
behind what it carried, and the worker goes itself once it has had all of it, durable, which it then is though the tab never
comes back. What could still be lost is only what was typed after the tab was hidden, which nobody types while it is. Made durable
as the tab is hidden, it takes a few milliseconds (1.5 to 8 ms in headless Chrome, `test/tabs.ts`), long before a browser freezes a
hidden page, which Chrome does only once it has been hidden for minutes, and which its own rules keep it from doing to one holding
a Web Lock that others wait on (Chromium's freezing policy, `kHoldingWebLock`); so what is left to do as it freezes is nothing, but
what was typed since, and a worker told to go then is done with it in milliseconds, unless frozen with its tab first, as Chrome
on macOS has been seen to freeze it, where on Linux it has not. One caught holding the store so, frozen or paused in a debugger as the
tests catch one, is to every other tab what any holder that answers nothing is: what they ask is said to
fail, the store being locked, within three silences at most, what they write waits, dropped by nothing, and the store is had
again once the tab is thawed or thrown away. And
`device.close()` closes every client, what it wrote delivered and durable, before it stops the node. It always settles, and always stops its worker: resolved once all is delivered, or rejected
with `Undelivered`, how much its clients never delivered, should it be closed while its tab is away, be put away or fail as it
closes, have failed before, or be of no space, when they give up on it at once. A worker put away as it drains takes no new pipe,
and one whose leader never says it has closed what was carried to it gives up on that leader as on any that answers nothing.

**A tab that is frozen, or put away in the back/forward cache, lets go of the device.** A browser freezes a tab hidden for long,
and keeps one left for another page to go back to, and a frozen worker answers nothing while it holds the store's lock and its
files: every other tab of the origin would wait for it to come back, which it may never do. It cannot let go of them in its own
time, for a worker is frozen the moment its tab is, in the midst of whatever it was doing; so as its tab freezes, or is left,
or is closed or loaded again, the tab tells it to go, and stops it. Chrome runs what was sent a worker before it stops it, busy
or not, as it did every time this was measured, though a worker merely told is frozen before it is done: so it stops the node,
makes what it holds durable, closes every file and lets go of the lock, all at once (6 to 25 ms for a store of up to 20,000
rows, which is then quicker to open again), and then is stopped, as a closed tab's is, losing nothing; the tab's pipes break; and the tab starts another worker once it is back, which
its clients dial again. A question asked of the device as it went, if it may have been done, is said to be `Uncertain`,
rather than done twice. That is the contract: **a question said to have failed was not done**, and may be asked again; one said
to be `Uncertain` (exported) may or may not have been, as when the tab doing it went, its storage failed as it did it (what was
written of it may be read back, though its flush failed), or it said it was doing it and then answered nothing, or it
may have been doing it as the next had the store, before what it said of it came, the channel and the lock keeping no order; look before
asking it again. One that may be asked again as well as not, as asking who the device is, is never `Uncertain`. Each time a
worker comes to hold the store is a leadership of its own, and a question is said only to the one running the node, and done
only by that one, once, whatever is said again as messages cross: never by one after it. So what was never said to a leader,
as one was opening the store, or what a leader closed or put away says it never began, is done once by whoever runs the node
next, and is not `Uncertain`; nor is what a single tab asks of its own worker, a store's storage having failed and come back.
What was said to a holder given up on as it answers nothing, as a frozen one, is `Uncertain`, for it may yet do it once thawed.
What holders say comes to each worker in no order between one holder and the next, so a worker that hears another may hold
the store, or hears nothing from the one it has, asks whether the holder is there, saying nothing more to the one it had
until it is answered: the holder answers all it is asked within a second, saying who it is and whether it runs the node,
and the worker has that one from then; asked as it gets nowhere opening the store, since it last said so, it says nothing
then, as it is not there for anything waiting on it, but answers as soon as it gets on; asked by more within the second
than it keeps, it answers them at once. A worker doubting which holds the store waits on the answer to its own asking alone:
unanswered for a silence, it asks again, and gives up after another, whatever else the holder it had says meanwhile. Only an answer to its own asking
is the holder there is, or one after it; what a
holder gone says late moves no worker off the holder there is. And a worker that throws is gone: one
that had started may have been doing what it was asked, which is then `Uncertain` too, unless it may be asked again of the
worker started in its place; its pipes break, and its clients dial that one. Whatever a worker that threw had said, what it
was asked may have been passed on, as a follower passes it to the leader: so it is `Uncertain` too. What may be asked again is
asked of the next once: should that one throw too, it fails. The next is started at once the first time, and then 2, 4, 8 and
16 s after each throws in turn, none having answered anything, and 30 s after each from then on: never none for good. What is
asked while there is none waits for it, 30 s at most, and is asked of it as it starts; so nothing asked waits on workers that
throw one after another for longer than two of those waits and the lives of the two it was asked of. One that throws before
its module has run did nothing, and until another is started, a second after the first time, what is asked, or dialled,
fails rather than wait.
And what a tab is told of a question comes before it is told the node has failed. In Node, a device's node says the same of a
change to its space as its storage fails, whether it makes, joins or adopts a space or changes one, but not of a change refused
because its storage failed before, which is plainly not done. And a pipe carried to the leader that hears nothing from it in three seconds is broken off, and its
client dials again, so that nothing is waited for for ever, whatever went astray.

**Timers are kept by the worker.** A browser holds back a hidden tab's timers, to the second, and when it has used up its
wake-ups to the minute; a worker's it does not. So the clients `device.client()` makes keep time by their device's worker: a
hidden tab seals what it types when it should, and dials again when it should. (When readers have the piece is up to the
machine: one that reaches a reader later than it shows live text unconfirmed, ten seconds, as when storage is slow to say it,
is not shown meanwhile, as live text whose writer went quiet is not, and is shown again once it comes. Nothing typed is lost to
it.) A client an application makes itself on a device's connect, `new Client({ connect: device.connect })`, given no `after`
of its own, keeps time by the device's worker, as `device.client()`'s do: the connect says so (`keepsTime`), and nothing more
is started for it. One on a connect of the application's own, which leads to no device, keeps time in a page by a worker the
page shares among all such clients (`src/timers.ts`): one made with the first timer asked of it, asleep but for the timers it
keeps, and let go of once the last of them closes. It costs a thread, and memory: 2.6 MB more resident in the renderer for
the first made in it, as measured on Linux in headless Chrome, and 0.3 to 1.1 MB for each made again after, though 5.1 MB has
been measured too. In Node, Deno or a worker, whose timers nothing holds back so, or in a page that can start no worker of its
own, as one whose policy forbids it, it keeps time by `setTimeout`. The node itself waits for nothing by a timer
but what it has to wait for: a pipe waiting for room is given its turn by a message, never by a timer, and nothing waits behind it.

**A credential can be changed as it expires.** `device.setCredential(credential)` presents another to relays from now on, as an
application does when the one it opened the device with, a JWT of hours, is about to expire; a tab that opens the device with a
credential gives it too. The same as it has changes nothing, however often it is given; another is presented by whatever is
dialled from then on, and by what was dialled already once its handshake ends, nothing dialled being cut short for it. A relay
that refused the one before, or is yet to say, is dialled again with the new one soon after, a second after it was last
dialled at the soonest, however often the credential changes. A session already let in is asked at once whether it is still
there, and its relay dialled again with the new one meanwhile, as soon, standing by: carrying nothing, never ready, reading
nothing past the relay's hello. One that answers goes on, and presents the new one when it is next dialled, and what stood
by is let go of, rather than being let go of for a session the relay may yet refuse (a dialler is told only when it is
refused); one the relay refuses is let go of, and the session goes on. Should the relay let what stands by in first (it says
anything more only once it has), as when its relay has gone without a word, a machine or a network gone, that takes the
session's place in the same step, the session let go of: in a round trip or so, rather than once the session is given up on,
three seconds on, or a minute. So a relay is reached by one session at a time, which carries all. Every
worker hears of every credential given, and one that begins asks the others for the newest they know, so whichever runs the
node next presents the newest any tab gave. Newest by a clock of the machine's own and of what was given: what is given anew is
counted later than anything its worker has heard of, though the machine's clock was set back since; what a tab gave before,
given again as it starts another worker, is counted as it was. It is kept in memory
only, never written down, and said to no tab: only to the workers of the origin, which may open the device and do as they like
with it anyway, as anything of the origin may.

**Files open in their own time in a browser, but the store writes when it writes.** So segments of the log are opened two ahead of
need. Should writing outrun that, what is written to a segment not yet open is held in memory; should it have to be durable before
its file is open, it goes into the journal, a file always open, and is written where it belongs when its file is; the journal is
played first at the next start. Small things kept whole (the device's key, its space, the keys it has learnt, the roster) are
written to whichever of two files does not hold the latest, each with a checksum, so a torn write loses nothing.

**A store that will not open says so, and touches nothing.** Should neither of a thing's two files hold it whole though one holds
something (`device.0` and `device.1`, `keys.*`, `roster.*`, `space.*`), or a read of the store fail, the device does not start, and
the error names the files. Nothing is made anew in their place: the device's key is the device, which every roster of its spaces
names, and the keys it learnt are all that open what was sealed under them. So nothing but abandoning the device for good starts
it again: in a browser, clearing the site's data; in Node, removing the store's directory. Either makes a new device at the next
start, a stranger to every space, to be admitted again as any other is.

**Nothing happens unless something happened.** The node is told of whatever happens, and once a burst of it is over it does what
follows, once, and says when it next has something to do, for which one timer is set. A commit is synced at once, unless syncing
would then be busy more than half the time, so one writer waits for one sync and many share them. What a client says at once is
handed to the node a piece at a time, and its trees checkpointed as they would be between bursts, so that the node holds no more of
a burst than a piece of it. What it sends a pipe counts against that pipe until the far end says it has dealt with it.

**A browser cannot ping a WebSocket**, and a quiet connection must be heard from, so a web device says `ping` in text, which zspd
answers with `pong`, and the Durable Object answers without waking (SPEC.md §7).

**A device governs its space as zspd does.** `create`, `scope`, `admit`, `revoke`, `subject`, `admin`, `owner` and `relay` sign a new
roster, adopt it and say it to everyone.

**In Node, a device's directory is its own.** As a browser's store is held by its Web Lock, a Node device holds its directory
from its first use until it is closed, against every other process and every other device of its own process, by the very lock zspd
takes on its own (host/hold.odin): so a second device there, or a zspd, is told the store is in use and touches nothing, as zspd is
by it. The kernel lets go of the lock when the process ends, however it ends. Node has no file lock of its own to take: on Linux and
Windows it is taken through the SQLite Node is built with (`node:sqlite`, which says nothing of itself from Node 24.15 on), on the
bytes where SQLite keeps its locks, and elsewhere by opening the file with `O_EXLOCK`. A directory on a file system shared with other
machines, where a lock may not hold, is refused, as zspd refuses it. The lock file is only ever a file, never a link, readable by its
owner alone, and what is in it is nothing.

**On Linux, nothing else in a device's process may open its lock file while it runs.** SQLite's lock there is a POSIX record lock,
which the kernel holds for the process, not for the file opened: should anything else in the process open `<dir>/.lock` and close it
again, as `fs.cp` of the device's directory would, or anything that reads every file in it, the kernel lets go of the lock while
the device runs, another process may then open the store beside it, and nothing says so. Nothing in zsp opens it but SQLite, which
keeps its own files open while it holds locks for just this reason, and another device of the same process on the directory goes
through SQLite too, and is refused. The file is hidden, `.lock`, so that what reads a directory's files but not its hidden ones
leaves it alone. Copy a device's directory only once it is closed. On Windows the lock is the handle's, and on macOS the open file's,
and they hold whatever else is opened.

**A store held is waited for a while before it is said to be in use,** as a browser's store waits for its files: tried again a
millisecond later, then two, then four, and so on, for up to two seconds. On macOS and the BSDs a process another thread of a
device's process starts shares the opening of every file of its parent's until it has replaced itself with its program, and
the lock taken with `O_EXLOCK` is the opening's: closing the file lets go of it only once that child has too. zspd lets go of
its lock itself before it closes the file (host/hold.odin), which Node cannot, having no `flock`. Measured on home-laptop (Node
26.13, libuv 1.52.1, macOS), with a worker thread spawning children without pause, about 1 in 2,700 reopens made at once after a
close found it held still (202 of 528,015), whatever `spawn` was asked (`cwd`, `detached`); with nothing spawning, none did, nor
beside `lsof -p` reading the process's files without pause, as macOS's `close` waits for whoever is looking at the file. The
wait absorbs it: such a hold lasts only until the child has exec'd. A store another holds for good is said to be in use once the
wait is up. On Linux and Windows the lock is SQLite's, which SQLite lets go of itself, and a child has no share of a record
lock.

Node 24 offers no other lock: `node:fs` has no `flock` nor `fcntl`, the SQLite it is built with has no `unix-flock` file system, and
`node:wasi` is WASI preview1, which has no locks. Node 26.1 has `node:ffi`, through which `fcntl(F_OFD_SETLK)` takes the very lock zspd
takes, and holds it whatever else of the process opens the file; but it is experimental, says so on every start, cannot call a
function of variable arguments as `fcntl` is (called as one of three, it works on x86-64 and arm64 Linux, and is undefined elsewhere),
is refused under the permission model without `--allow-ffi`, and is missing from builds without libffi and from every Node before
26.1. A native addon would take it anywhere, at the cost of a build or prebuilt binaries for each platform, an install step, and
native code in what is now a package of TypeScript and WebAssembly alone; and a process held beside the device to hold the lock would
need a program that takes zspd's lock, which only zspd is, and Node does not ship. So it is as it is, until `node:ffi` is stable and
can call `fcntl` as it is declared.

## Links

In Node, a device links straight to others over UDP, as zspd does (SPEC.md §14): those that share a relay swap addresses through
it and knock on each other's doors at once; those on one network hear each other's beacons and need no relay at all. `open({ dir,
udp: false })` makes none, and `udp: { port, stun }` says where. Of its IPv6 addresses it tells others only those SPEC.md §14 allows,
which needs what the system says of each: Node on Linux reads it from /proc/net/if_inet6, and elsewhere is told none of it, so there
a device sends nothing by IPv6 but to itself, and links by IPv4. It sends by IPv6 only from the addresses it tells of, each by a
socket bound to it (`Datagrams.bind6`); a `Datagrams` without `bind6` sends nothing by IPv6 but to ::1. A browser has no UDP, so everything a browser's device says goes
through a relay. Browsers could link to each other by WebRTC, but that would need a kind of signal and of link the protocol does not
have, and zspd devices could not take part.

## Working on it

`./x check` type-checks the node for `js_wasm32` and all the TypeScript; `./x test` runs everything below beside the rest; `./x web`
builds `web/dist` (zsp.js, worker.js and node.wasm, side by side: each finds the next by its own URL); `./x bench web` measures.

| test | holds |
|---|---|
| `test/client.ts` | the client to `luau/tests/client.luau`: what it says and makes of what it is told, by a node made of nothing; what it wrote, and its editors typed, delivered as it is closed, its pipe up or down, or said never to be; a change of nothing, a commit and an editor closed waiting for all before them; and one closed whose node never comes back trying till it is given up on, then saying how much it never delivered, and dialling no more |
| `test/vectors.ts`, `text.ts`, `ask.ts` | to `vectors.json`, the frames of a call and of credit among it; text to `text.luau` step by step over random edits; questions to `ask.luau` byte for byte |
| `test/streams.ts` | calls' credit both ways, their urgency, the order of what is sent and of its end, faults and cancelling, by a node made of nothing |
| `test/mirror_model.ts` | structured state to its model, and what is asked about to what a node finds, as `luau/tests/mirror_model.luau` |
| `test/store.ts` | what is said to be durable, through crashes at any moment, small segments, and files that open late |
| `test/node.ts` | a device on its own |
| `test/node_given.ts` | a node given what it should not be: sizes past its buffer, a relay that says more at once than one says, a socket or UDP that calls back from within what the node called, what it calls throwing, a relay that answers pings and never lets it in, and a link heard after a quarter of an hour with nothing to do |
| `test/hold.ts` | a device's directory held against another device in this process and in another, and against zspd and zspd against it; let go of when its holder is killed; and refused on a file system other machines share |
| `test/ws_close.ts` | a WebSocket a client closes, to the relay's Durable Object under workerd and to zspd, as a local client's and a peer's, answered with a close of the code it was closed with, or none, at once, and closed cleanly |
| `test/credential.ts` | a device's credential given again and again, as every tab gives its own, and changed every 40 ms or 20, its relay refusing it or slow to answer: dialled no more than a dialler's waits allow, and nothing dialled cut short |
| `test/renew.ts` | a device given a credential while its relay session is let in, with zspd and the relay under workerd: what it dials stands by, taking over in milliseconds from a session gone without a word, let go of for one that answers, however late, and refused while the session goes on; one session ready at every turn, and one dial for ten changes |
| `test/end_to_end.ts` | `test/live.ts`, which is `luau/tests/live.luau`, over every way devices meet: the client of zspd; partial and full web devices with zspd devices through zspd's relay and the Durable Object; two partial web devices; structured state, with and without a full replica that can read; a space a web device governs; keepalive; direct links, and beacons with no relay; and a partial device's windows, offline life, keeping and letting go, and questions with nobody to ask |
| `test/browsers.ts` | headless Chrome: the live suite against a zspd device and between browser devices through the Durable Object, partial as browsers' are; tabs sharing a device and handing it on; a device the same after a restart, with no relay; a partial device's first window, offline life and restart, and its store opened full and partial again |
| `test/worker.ts` | `src/worker.ts` and the store in Node, with the origin's file system, Web Locks and BroadcastChannel as a browser has them: a file held by another waited for, two seconds on end and afresh each time, and the store said to be locked, as it is when whatever holds its lock answers nothing, or is stuck, to asks and pipes alike, asked once by many, one at a time as what each says is heard in time, and twice at most each however late, and one that holds it again saying it is there when first asked; the lock let go of, and nothing more said there, whatever stopping a node, or closing it, throws; the lock let go of only once no file is open or being opened, whether the node fails as it opens or in its first turn, or is closed as it opens; a file that cannot be closed keeping none other open; one store however its name is written; a place in line given up; every file closed at once as the worker is put away; a worker closed or put away waiting on nobody, and telling nobody anything, though it held the store as a pipe it carried went unanswered, waited on a holder that answers nothing, had timers set, or was put away before its node's first turn, which then failed; a tab closing its device telling no client a time is up; a pipe carried as a failed node lets go waited on as asks are; a pipe broken off unanswered waited on only until the holder is heard from after; every way the holder changes (the one before saying nothing, or that it failed, and the next another worker or the one waiting) ending all of waiting on the one before, and the next asked whether it is there afresh; a new leader that then answers nothing given up on as soon as any holder is, though what the one before may have done is said to have failed as it is heard of; and a credential refused, and a pipe broken, by a worker whose store's name names none; a pipe its client closed at once closing behind what it sent, heard of by the leader or not yet; and a device whose tab is frozen sealing what its editors typed before its worker is stopped, one whose tab is hidden, its application closing a client after the device put the tab away, losing nothing, and one closed making what its editors typed durable first, of a client made on its connect too; what is typed before the tab is hidden durable while it is, and what is not yet acknowledged as it freezes durable though it never comes back, its worker not stopped with that on its way; a write acknowledged to a follower durable at the leader, the follower gone right after; a pipe its client let go of waited on till the leader says it has closed its end, whatever else it says, and given up on should it then answer nothing; a device whose worker failed, or threw, and has come back, or been started anew, closing as one that never did; what may or may not have been done said to be Uncertain, never to have failed, as a leader goes, fails or goes quiet once it has said it is doing it, or its storage fails as it does it, whichever file fails, and never done twice, though the next to hold the store has it before it hears what the one before did; what may be asked again never Uncertain; a question said again done once, and heard by a leadership after the one it was said to done by none; what a leader closing never began done by the next, once; what a tab asked told before the node failed, on the leader's tab and another's, and a single tab's next question, its storage come back, done by its own worker as it holds the store in a turn of its own; a question said to a holder only once it runs the node, whatever a leadership gone says late; what was said to a holder given up on, frozen, Uncertain, and done once it is thawed; a follower that hears what holders said out of order, one before the next coming late, or one gone answering it first, coming to the holder there is as it asks, and every question answered however what holders say is shuffled between them, what may not be done again done once and never Uncertain; a holder answering all it is asked within a second, saying it is there once a second at most; a gone holder's late word moving no follower off the holder there is; a worker throwing once started gone, what it was asked Uncertain unless asked again of the next it starts, its clients' pipes broken and dialled again, what they wrote delivered, and what is asked after answered; and one throwing as it starts failing what is asked, and dialled, rather than leave it waiting; a worker told whether its tab is visible as it is opened and as it changes, and the holder saying so of its tab in what it says of itself, and as it changes while it runs the node, none stuck opening the store, nor a follower; a holder asked by a crowd within the second answering every one; a worker doubting which holds the store asking again as its asking goes unanswered, though the holder it had is heard answering others; what a leadership was asked within its last second answered by none after it on the same worker; a holder asked whether it is there as it gets nowhere answering once it gets on, and a follower that asked it then, and heard others ask after, coming to it rather than giving up on it; a worker closed asking nothing of a holder it hears of after; a device whose workers throw one after another starting the next at once and then 2, 4, 8, 16 and 30 s after each, what is asked as it has none waiting for the next, and what may be asked again asked again once; a client dialling again as a worker that threw before its module ran broke its pipe told there is no node to dial, and the next worker started though the application threw as it was told; devices of one store in many tabs, more opened as some go, whose holders and others throw, once or again and again, crash, are frozen a while or fail storage, what each says shuffled, every timer and clock the test's own: everything asked answered by three silences after the last worker was started, each as it may come to (done, with nothing going wrong; told the store is locked only as a holder or the asker was frozen; Uncertain only what may not be asked again), what may not be done again done once at most, what is said to be done done and what is said to have failed not; and a device's questions as its tab is put away or closed Uncertain unless they may be asked again, and adopting a roster asking nothing more |
| `test/tabs.ts` | headless Chrome, with tabs as browsers treat them: the tab running the device frozen, put in the back/forward cache, or next in line while frozen; a tab loaded again and again, left and gone back to, and its worker killed, with files held after the lock is had as Chromium has held them, and for ever; a node that fails as it opens; the tab running the device frozen as it closes it, hung, or its renderer crashed; a pipe the leader never heard of; credentials changed by any tab, through a hand-over and after, and as the relay goes without a word, presented at once to the one come in its place, or is there and answers, its session going on; a tab whose timers are held back sealing what it types, by a client of the device's or one of its own, and what is sealed later than a reader shows live text unconfirmed shown again once it is; clients of their own keeping time by the device's worker on its connect, and otherwise letting go of the page's timer worker as they close, whatever their pipe or host throws, and making it again as they need it, keeping time by it from when they ask, at no cost while nothing is due, and by the page's timers where no worker can start or there is none; and a node in a hidden page answering at once, and a client of its own there sealing what it types though the page's timers are held back to the minute; text typed before a tab is hidden durable before it can be frozen, there for the next tab once it is thrown away; a tab frozen as its worker drains answering every other, its worker done in milliseconds; one caught holding the store as it drains, every other tab told the store is locked in time, and having it once that tab is thrown away; a worker that throws once started told to go before it is stopped, closing every file of the store itself, the device starting another; the tab running the device frozen, its worker letting go of the store itself and the next tab writing within a silence; and closed, the next tab served only once the browser has let go of the closed tab's lock, however long that takes (seconds on a busy machine), told the store is locked meanwhile, never left waiting, nothing lost; with every wait on a tab gone counted from when its lock is seen let go of, not a fixed time; and a Chrome profile the tests left held removed as the next Chrome is launched; and, measured rather than tested (MEASURE=1), what handing the store to another tab costs by store size |

Chrome is found where the platform keeps it, or at `$CHROME`; without it, `test/browsers.ts` and `test/tabs.ts` say so and pass, but in CI they fail.
