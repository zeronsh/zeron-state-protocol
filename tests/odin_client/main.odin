/*
The Odin client against real nodes, for tests/end_to_end.py:

	odin-client live <address> <token> <address> <token>    the behaviour every client passes (client/live), over WebSockets
	                                                         to two zspd of one space, as live.luau is run: "ok" at the end
	odin-client write <dir> <rows>                           an embedded host's local space, in process: rows written, and
	                                                         "durable" said once they are; then it waits to be killed
	odin-client read <dir>                                   the same host, started anew: "read <n>", the rows it holds
*/
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"
import zc "../../client"
import "../../client/live"
import "../../host"
import "../../zsp"

main :: proc() {
	args := os.args[1:]
	if len(args) == 5 && args[0] == "live" {
		os.exit(run_live(args[1:]))
	}
	if len(args) == 3 && args[0] == "write" {
		n, ok := strconv.parse_int(args[2])
		if ok {
			os.exit(write(args[1], n))
		}
	}
	if len(args) == 2 && args[0] == "read" {
		os.exit(read(args[1]))
	}
	fmt.eprintln("usage: odin-client live <address> <token> <address> <token> | write <dir> <rows> | read <dir>")
	os.exit(2)
}

run_live :: proc(args: []string) -> int {
	a := zc.open_websocket(args[0], args[1])
	b := zc.open_websocket(args[2], args[3])
	x := live.Live{a = a, b = b, turn_data = a}
	x.turn = proc(data: rawptr, most: time.Duration) -> bool {return zc.turn((^zc.Client)(data), most)}
	ok := live.run(&x)
	for c in ([]^zc.Client{a, b}) {
		zc.close(c)
		if done, why := zc.flushed(c, live.WAIT_MOST); !done {
			fmt.eprintln("not flushed:", why)
			ok = false
		}
		zc.destroy(c)
	}
	if !ok || x.failed {
		return 1
	}
	fmt.printfln("     over a WebSocket, a streamed token shows on the other device in %.1f ms", f64(x.took) / f64(time.Millisecond))
	fmt.println("ok")
	return 0
}

CREDENTIAL :: "this process"

// This process's own: whatever it embeds says it is, and it may do anything.
authenticate :: proc(_: rawptr, s: ^zsp.Session, credential: []byte) {
	if s.role == .Open && string(credential) == CREDENTIAL {
		zsp.session_accept(s, {{scope = 0, rights = {.Read, .Write, .Call}}})
	} else {
		zsp.session_refuse(s)
	}
}

Notes := zc.Table{zc.string_column("note", 16), zc.number_column("n", 17)}

write :: proc(dir: string, n: int) -> int {
	h: host.Host
	if !host.host_init(&h, {dir = dir, authenticate = authenticate}) {
		fmt.eprintln("no host in", dir)
		return 1
	}
	c := zc.local_space(&h, CREDENTIAL)
	if !zc.wait_ready(c, 30 * time.Second) {
		fmt.eprintln("the local space never let this client in")
		return 1
	}
	Done :: struct {
		told: bool,
		out:  zc.Outcome,
	}
	done: Done
	N :: struct {
		n: int,
	}
	count := N{n}
	ok, err := zc.write(c, 1, proc(ch: ^zc.Change, data: rawptr) {
		for i in 0 ..< (^N)(data).n {
			zc.insert(ch, Notes, "notes", u64(i), {{"note", "kept through a kill"}, {"n", f64(i)}})
		}
	}, &count, proc(data: rawptr, out: zc.Outcome) {
		d := (^Done)(data)
		d.told, d.out = true, out
	}, &done)
	if !ok {
		fmt.eprintln("not written:", err)
		return 1
	}
	start := time.tick_now()
	for !done.told && time.tick_since(start) < 30 * time.Second {
		if !zc.turn(c, 50 * time.Millisecond) {
			break // no loop to wait on: the host stopped
		}
	}
	if !done.out.ok {
		fmt.eprintln("not durable:", done.out.why)
		return 1
	}
	fmt.println("durable")
	// Killed while it goes on: nothing more is said, nor checkpointed.
	for zc.turn(c, time.Second) {
	}
	fmt.eprintln("the host stopped before it was killed")
	return 1
}

read :: proc(dir: string) -> int {
	h: host.Host
	if !host.host_init(&h, {dir = dir, authenticate = authenticate}) {
		fmt.eprintln("no host in", dir)
		return 1
	}
	defer host.host_destroy(&h)
	c := zc.local_space(&h, CREDENTIAL)
	defer zc.destroy(c)
	got, err := zc.fetch(c, {scope = 1, table = Notes, filter = zc.in_list("notes"), limit = 100_000}, 30 * time.Second)
	if got == nil || got.status != .Ready {
		fmt.eprintln("not read:", err, got.status if got != nil else nil)
		return 1
	}
	fmt.println("read", got.total)
	return 0
}
