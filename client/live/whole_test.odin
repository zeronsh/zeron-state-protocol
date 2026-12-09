package live

import "core:fmt"
import "core:testing"
import "core:time"
import zc "../"
import "../../tests/testlog"

@(private = "file")
Wide := zc.Table {
	zc.bytes_column("a", 16),
	zc.bytes_column("b", 17),
	zc.bytes_column("c", 18),
	zc.bytes_column("d", 19),
	zc.bytes_column("e", 20),
	zc.bytes_column("f", 21),
}

@(private = "file")
ROWS :: 6

@(private = "file")
ROUNDS :: 30

@(private = "file")
Shown :: struct {
	told:  int,
	torn:  int,
	rows:  int,
	last:  int,
	state: ^zc.State,
}

@(private = "file")
shown :: proc(data: rawptr, s: ^zc.State) {
	x := (^Shown)(data)
	x.state = s
	x.told += 1
	x.rows = len(s.rows)
	round := -1
	for r in s.rows {
		for col in Wide {
			v, _ := zc.get(r, Wide, col.name).([]byte)
			at := int(v[0]) if len(v) > 0 else -2
			if round == -1 {
				round = at
			} else if at != round {
				x.torn += 1
				return
			}
		}
	}
	if len(s.rows) > 0 && len(s.rows) != ROWS {
		x.torn += 1
	}
	x.last = round
}

@(private = "file")
Round :: struct {
	ids:   ^[ROWS]zc.Id,
	round: int,
	fresh: bool,
}

@(private = "file")
fields :: proc(round: int) -> []zc.Field {
	out := make([]zc.Field, len(Wide), context.temp_allocator)
	for col, i in Wide {
		body := make([]byte, 4 << 10, context.temp_allocator)
		for &b, j in body {
			b = byte(round) if j == 0 else byte(j)
		}
		out[i] = {col.name, body}
	}
	return out
}

@(test)
a_window_never_shows_part_of_a_commit :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	w := new(World)
	defer free(w)
	testing.expect(t, world_init(w))
	defer world_destroy(w)
	x := Live{turn = world_turn, turn_data = w}
	x.a = open(w, 1, ALL)
	x.b = open(w, 2, ALL)
	defer {
		shut(&x, x.a)
		shut(&x, x.b)
	}
	for !(x.a.ready && x.b.ready) {
		if !waiting(&x, "both connect") {
			testing.fail(t)
			return
		}
	}
	marker: Seen
	ready := zc.window(x.b, {scope = 1, list = "marker", table = Message, size = 10}, seen, &marker)
	defer zc.window_stop(ready)
	insert(&x, x.a, 1, Message, "marker", 1, {{"author", "a"}})
	for marker.state == nil || len(marker.state.rows) != 1 {
		if !waiting(&x, "b hears from a") {
			testing.fail(t)
			return
		}
	}
	pause(&x, 300 * time.Millisecond)
	seen: Shown
	window := zc.window(x.b, {scope = 1, list = "wide", table = Wide, size = 100, from_start = true}, shown, &seen)
	defer zc.window_stop(window)
	for seen.state == nil || seen.state.status != .Ready {
		if !waiting(&x, "b's window is ready") {
			testing.fail(t)
			return
		}
	}
	ids: [ROWS]zc.Id
	for round in 0 ..< ROUNDS {
		r := Round{&ids, round, round == 0}
		change(&x, x.a, 1, proc(ch: ^zc.Change, data: rawptr) {
			r := (^Round)(data)
			for i in 0 ..< ROWS {
				if r.fresh {
					r.ids[i] = zc.insert(ch, Wide, "wide", u64(i), fields(r.round))
				} else {
					zc.set(ch, r.ids[i], Wide, fields(r.round))
				}
			}
		}, &r)
		if round % 3 == 0 {
			x.turn(x.turn_data, time.Millisecond)
		}
	}
	for seen.last != ROUNDS - 1 {
		if !waiting(&x, "the last commit reaches b") {
			break
		}
	}
	testing.expectf(t, !x.failed && seen.torn == 0 && seen.last == ROUNDS - 1, "b's window was told %d times, %d of them of part of a commit, and last of round %d", seen.told, seen.torn, seen.last)
	fmt.printfln("     b's window was told %d times of %d commits, each of %d rows of %d KiB, and never of part of one", seen.told, ROUNDS, ROWS, len(Wide) * 4)
}
