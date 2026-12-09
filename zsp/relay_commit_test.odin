#+build !js
package zsp

import "core:fmt"
import "core:math/rand"
import "core:testing"

@(private = "file")
Seen :: struct {
	frames: int,
	torn:   int,
	stored: int,
}

@(private = "file")
pass_all :: proc(from, to: ^Session) {
	out := session_output(from)
	if len(out) == 0 {
		return
	}
	copied := make([]byte, len(out))
	defer delete(copied)
	copy(copied, out)
	session_sent(from, len(out))
	assert(session_input(to, copied))
}

@(private = "file")
frames_of :: proc(out: []byte) -> (frames: [dynamic][]byte) {
	for at := 0; at < len(out); {
		r := Reader{buf = out[at:]}
		n := int(read_varint(&r))
		assert(!r.bad)
		append(&frames, out[at:][:r.pos + n])
		at += r.pos + n
	}
	return
}

@(private = "file")
count_in :: proc(frame: []byte, row: Id, stamps: []Stamp) -> (n: int) {
	r := Reader{buf = frame}
	_ = read_varint(&r)
	if Message(read_u8(&r)) != .Cells {
		return 0
	}
	_ = read_varint(&r)
	prev: Id
	for r.pos < len(r.buf) {
		c, ok := read_cell(&r, prev)
		if !ok {
			break
		}
		prev = c.row
		for st in stamps {
			if c.row == row && c.stamp == st {
				n += 1
			}
		}
	}
	return
}

@(private = "file")
held_of :: proc(st: ^Store, row: Id, slots: []Slot, kinds: []Kind, stamps: []Stamp) -> (n: int) {
	for i in 0 ..< len(slots) {
		if _, ok := store_cell(st, row, slots[i], kinds[i], stamps[i]); ok {
			n += 1
		}
	}
	return
}

@(private = "file")
relay_commit :: proc(t: ^testing.T, lazy: Sim_Storage, place_last: bool) -> Seen {
	state := seeded(7)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = lazy
	sim_init(t, &s, 2, 0, 1, 256)
	defer sim_destroy(&s)
	a, b, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)

	list: List = {1 << 32 | 3, 77}
	ui := sim_client(&s, b)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	row := node_id(&a.node, 1)
	place: [24]byte
	put_u64(place[:], 1 << 32 | 3)
	put_u64(place[8:], 77)
	put_u64(place[16:], 5)
	write :: proc(a: ^Sim_Node, row: Id, place: []byte, seq: byte, place_last: bool) -> (slots: [4]Slot, kinds: [4]Kind, stamps: [4]Stamp) {
		cells: [4]Cell
		at := [3]Slot{DATA, DATA + 1, DATA + 3}
		bodies: [3][2]byte
		for i in 0 ..< 3 {
			bodies[i] = {seq, byte(i)}
			cells[i] = {row, at[i], .Value, {}, bodies[i][:]}
		}
		cells[3] = {row, PLACE, .Place, {}, place}
		if !place_last {
			cells[0], cells[3] = cells[3], cells[0]
		}
		for &c, i in cells {
			c.stamp = node_stamp(&a.node)
			slots[i], kinds[i], stamps[i] = c.slot, c.kind, c.stamp
		}
		assert(node_write(&a.node, cells[:]))
		return
	}
	write(a, row, place[:], 1, place_last)
	sim_settle(&s)
	session_sent(ui, len(session_output(ui)))

	s.now += 50_000
	a.node.now = sim_now(&s, a)
	slots, kinds, stamps := write(a, row, place[:], 2, place_last)
	ab, rb := s.links[0], s.links[1]
	pass_all(ab.a, ab.b)
	for round := 0; round < 1000; round += 1 {
		if relay.slow != nil {
			slow_fetch(relay.slow, all = true)
		}
		if !node_retry(&relay.node) && (relay.slow == nil || len(relay.slow.want_pages) + len(relay.slow.want_blocks) == 0) {
			break
		}
	}
	testing.expect_value(t, held_of(&relay.node.store, row, slots[:], kinds[:], stamps[:]), 4)

	seen: Seen
	out := session_output(rb.b)
	copied := make([]byte, len(out))
	defer delete(copied)
	copy(copied, out)
	session_sent(rb.b, len(out))
	frames := frames_of(copied)
	defer delete(frames)
	for f in frames {
		assert(session_input(rb.a, f))
		if h := held_of(&b.node.store, row, slots[:], kinds[:], stamps[:]); h > 0 && h < 4 {
			seen.stored += 1
		}
		shown := session_output(ui)
		shown_frames := frames_of(shown)
		for sf in shown_frames {
			if n := count_in(sf, row, stamps[:]); n > 0 {
				seen.frames += 1
				seen.torn += int(n < 4)
			}
		}
		delete(shown_frames)
		session_sent(ui, len(shown))
	}
	sim_settle(&s)
	testing.expect_value(t, held_of(&b.node.store, row, slots[:], kinds[:], stamps[:]), 4)
	return seen
}

@(test)
a_commit_relayed_is_shown_whole :: proc(t: ^testing.T) {
	for lazy in ([]Sim_Storage{.Quick, .Slow}) {
		for place_last in ([]bool{true, false}) {
			seen := relay_commit(t, lazy, place_last)
			fmt.printfln("relay %v, place %s: the client was sent the commit in %d Cells, %d of them part of it; b's store held part of it after %d frames",
				lazy, "last" if place_last else "first", seen.frames, seen.torn, seen.stored)
			testing.expectf(t, seen.torn == 0 && seen.stored == 0, "relay %v, place %s: a commit of four cells was shown in part (%v)",
				lazy, "last" if place_last else "first", seen)
		}
	}
}
