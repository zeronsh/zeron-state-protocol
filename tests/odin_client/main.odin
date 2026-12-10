package main

import "core:encoding/hex"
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
	if (len(args) == 4 || len(args) == 5) && args[0] == "flood" {
		n, ok := strconv.parse_int(args[3])
		seconds := 0
		if len(args) == 5 {
			seconds, ok = strconv.parse_int(args[4])
		}
		if ok {
			os.exit(flood(args[1], args[2], n, seconds))
		}
	}
	if len(args) == 4 && args[0] == "big" {
		n, ok := strconv.parse_int(args[3])
		if ok {
			os.exit(big(args[1], args[2], n))
		}
	}
	if len(args) == 2 && args[0] == "read" {
		os.exit(read(args[1]))
	}
	fmt.eprintln("usage: odin-client live <address> <token> <address> <token> | write <dir> <rows> | read <dir> | flood <dir> <device> <bytes> [seconds] | big <dir> <place> <bytes>")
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

authenticate :: proc(_: rawptr, s: ^zsp.Session, credential: []byte) {
	if s.role == .Open && zsp.same_secret(credential, transmute([]byte)string(CREDENTIAL)) {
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
			break
		}
	}
	if !done.out.ok {
		fmt.eprintln("not durable:", done.out.why)
		return 1
	}
	fmt.println("durable")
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

flood :: proc(dir, device: string, total: int, seconds: int) -> int {
	h: host.Host
	if !host.host_init(&h, {dir = dir, no_local = true}) {
		fmt.eprintln("no host in", dir)
		return 1
	}
	defer host.host_destroy(&h)
	space, _, err := host.dir_space(dir)
	sp := host.space_open(&h, space) if err == .None else nil
	relay, url, have, relay_err := host.dir_relay(dir)
	if sp == nil || !have || relay_err != .None {
		fmt.eprintln("no space joined by way of a relay in", dir)
		return 1
	}
	host.dial(&h, sp, relay, url)
	key, decoded := hex.decode(transmute([]byte)device, context.temp_allocator)
	if !decoded || len(key) < 32 {
		fmt.eprintln("not a device's key:", device)
		return 2
	}
	to: zsp.Key32
	copy(to[:], key[:32])
	packet := make([]byte, 8 << 10)
	defer delete(packet)
	posted := 0
	began := time.tick_now()
	for posted < total {
		if seconds > 0 && time.tick_since(began) > time.Duration(seconds) * time.Second {
			break
		}
		if seconds == 0 && time.tick_since(began) > 60 * time.Second {
			fmt.eprintln("posted only", posted, "of", total)
			return 1
		}
		if !host.host_turn(&h, time.Millisecond) {
			fmt.eprintln("the host stopped")
			return 1
		}
		for s in sp.node.sessions {
			if !s.ready || !s.peer_relay {
				continue
			}
			for i := 0; i < 64 && posted < total; i += 1 {
				packet[0] = byte(posted)
				if !zsp.node_post_link(&sp.node, s.id, to, packet) {
					break
				}
				posted += len(packet)
			}
		}
	}
	for at := time.tick_now(); time.tick_since(at) < 2 * time.Second; {
		host.host_turn(&h, 10 * time.Millisecond)
	}
	fmt.println("posted", posted)
	return 0
}

big :: proc(dir, place: string, size: int) -> int {
	h: host.Host
	if !host.host_init(&h, {dir = dir, no_local = true}) {
		fmt.eprintln("no host in", dir)
		return 1
	}
	defer host.host_destroy(&h)
	space, _, err := host.dir_space(dir)
	sp := host.space_open(&h, space) if err == .None else nil
	relay, url, have, relay_err := host.dir_relay(dir)
	if sp == nil || !have || relay_err != .None {
		fmt.eprintln("no space joined by way of a relay in", dir)
		return 1
	}
	host.dial(&h, sp, relay, url)
	at_place, decoded := hex.decode(transmute([]byte)place, context.temp_allocator)
	if !decoded {
		fmt.eprintln("not a place:", place)
		return 2
	}
	began := time.tick_now()
	for {
		if time.tick_since(began) > 60 * time.Second {
			fmt.eprintln("never let in by the relay")
			return 1
		}
		if !host.host_turn(&h, 10 * time.Millisecond) {
			fmt.eprintln("the host stopped")
			return 1
		}
		ready := false
		for s in sp.node.sessions {
			ready ||= s.ready && s.peer_relay
		}
		if ready {
			break
		}
	}
	value := make([]byte, size)
	defer delete(value)
	for &b, i in value {
		b = byte(i * 7)
	}
	id := zsp.node_id(&sp.node, 1)
	if !zsp.node_write(&sp.node, {{id, zsp.PLACE, .Place, zsp.node_stamp(&sp.node), at_place}, {id, zsp.DATA, .Value, zsp.node_stamp(&sp.node), value}}) {
		fmt.eprintln("not written")
		return 1
	}
	for at := time.tick_now(); time.tick_since(at) < 10 * time.Second; {
		host.host_turn(&h, 10 * time.Millisecond)
	}
	fmt.println("wrote", size)
	return 0
}
