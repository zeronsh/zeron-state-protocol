/*
The behaviour every client passes (luau/tests/live.luau, and the TypeScript and Python clients' own), for the Odin client:
two clients on two devices, A's and B's, of one space, whichever way they speak to their nodes. In process, by
live_test.odin, against a World; over WebSockets, by tests/odin_client against two zspd (tests/end_to_end.py, test_odin).
*/
package live

import "core:fmt"
import "core:strings"
import "core:time"
import zc "../"

Live :: struct {
	a, b:      ^zc.Client,
	turn:      proc(data: rawptr, most: time.Duration) -> bool, // one turn of the loop both are on
	turn_data: rawptr,
	what:      string, // waited for
	since:     time.Tick,
	failed:    bool,
	took:      time.Duration, // for a streamed token to show on the other device
}

Message := zc.Table{zc.string_column("author", 16), zc.text_column("body", 17), zc.number_column("stars", 18)}

WAIT_MOST :: 20 * time.Second

// Turns the loop once, while what is waited for may still come: false, and said, once it is given up on.
waiting :: proc(x: ^Live, what: string, loc := #caller_location) -> bool {
	if what != x.what {
		x.what = what
		x.since = time.tick_now()
	}
	if time.tick_since(x.since) > WAIT_MOST {
		fmt.eprintfln("never: %s (%v)", what, loc)
		x.failed = true
		x.what = ""
		return false
	}
	if !x.turn(x.turn_data, 10 * time.Millisecond) {
		fmt.eprintfln("the loop failed, waiting for %s (%v)", what, loc)
		x.failed = true
		return false
	}
	return true
}

check :: proc(x: ^Live, ok: bool, what: string, loc := #caller_location) -> bool {
	if !ok {
		fmt.eprintfln("failed: %s (%v)", what, loc)
		x.failed = true
	}
	return ok
}

pause :: proc(x: ^Live, d: time.Duration) {
	start := time.tick_now()
	for time.tick_since(start) < d {
		x.turn(x.turn_data, min(d - time.tick_since(start), 10 * time.Millisecond))
	}
}

num :: proc(r: ^zc.Row, t: zc.Table, name: string) -> f64 {
	v, _ := zc.get(r, t, name).(f64)
	return v
}

numv :: proc(v: zc.Value) -> f64 {
	n, _ := v.(f64)
	return n
}

str :: proc(r: ^zc.Row, t: zc.Table, name: string) -> string {
	v, _ := zc.get(r, t, name).(string)
	return v
}

// What a window last showed.
Seen :: struct {
	state: ^zc.State,
	told:  int,
}

seen :: proc(data: rawptr, s: ^zc.State) {
	x := (^Seen)(data)
	x.state = s
	x.told += 1
}

Got :: struct {
	answer: ^zc.Answer,
}

got :: proc(data: rawptr, a: ^zc.Answer) {
	(^Got)(data).answer = a
}

last :: proc(s: ^zc.State) -> ^zc.Row {
	if len(s.rows) == 0 {
		return nil
	}
	return s.rows[len(s.rows) - 1]
}

Flag :: struct {
	told: bool,
	out:  zc.Outcome,
}

flag :: proc(data: rawptr, out: zc.Outcome) {
	f := (^Flag)(data)
	f.told, f.out = true, out
}

// Writes a change, made by `f` with `data`, in a scope.
change :: proc(x: ^Live, c: ^zc.Client, scope: u32, f: proc(ch: ^zc.Change, data: rawptr), data: rawptr = nil, done: ^Flag = nil, loc := #caller_location) -> bool {
	told: proc(data: rawptr, out: zc.Outcome)
	if done != nil {
		told = flag
	}
	ok, err := zc.write(c, scope, f, data, told, done)
	return check(x, ok, err, loc)
}

Insert :: struct {
	list:   string,
	order:  u64,
	values: []zc.Field,
	id:     zc.Id,
	table:  zc.Table,
}

insert :: proc(x: ^Live, c: ^zc.Client, scope: u32, t: zc.Table, list: string, order: u64, values: []zc.Field, loc := #caller_location) -> (id: zc.Id, ok: bool) {
	in_ := Insert{list, order, values, {}, t}
	ok = change(x, c, scope, proc(ch: ^zc.Change, data: rawptr) {
		in_ := (^Insert)(data)
		in_.id = zc.insert(ch, in_.table, in_.list, in_.order, in_.values)
	}, &in_, loc = loc)
	return in_.id, ok
}

Set :: struct {
	id:     zc.Id,
	table:  zc.Table,
	values: []zc.Field,
}

set :: proc(x: ^Live, c: ^zc.Client, scope: u32, id: zc.Id, t: zc.Table, values: []zc.Field, done: ^Flag = nil, loc := #caller_location) -> bool {
	s := Set{id, t, values}
	return change(x, c, scope, proc(ch: ^zc.Change, data: rawptr) {
		s := (^Set)(data)
		zc.set(ch, s.id, s.table, s.values)
	}, &s, done, loc)
}

run :: proc(x: ^Live) -> bool {
	a, b := x.a, x.b
	for !(a.ready && b.ready) {
		waiting(x, "both connect") or_return
	}

	// A window opens at the end, follows it, and knows what lies before.
	ids: [301]zc.Id
	for i in 1 ..= 300 {
		ids[i] = insert(x, a, 1, Message, "chat", u64(i), {{"author", "wing"}, {"stars", f64(i)}}) or_return
	}
	durable: Flag
	set(x, a, 1, ids[300], Message, {{"stars", f64(1000)}}, (^Flag)(rawptr(&durable))) or_return
	for !durable.told {
		waiting(x, "writes are durable") or_return
	}
	check(x, durable.out.ok, durable.out.why) or_return

	everything: Seen
	all := zc.window(b, {scope = 1, list = "chat", table = Message, size = 400, from_start = true}, seen, &everything)
	for len(everything.state.rows) != 300 {
		waiting(x, "everything reaches b") or_return
	}
	zc.window_stop(all)
	pause(x, 300 * time.Millisecond)
	tail: Seen
	window := zc.window(b, {scope = 1, list = "chat", table = Message, size = 50}, seen, &tail)
	tail.told = 0
	for {
		s := tail.state
		if s.status == .Ready && len(s.rows) == 50 && s.before == 250 {
			break
		}
		waiting(x, "the tail arrives") or_return
	}
	s := tail.state
	check(x, num(last(s), Message, "stars") == 1000 && num(s.rows[0], Message, "stars") == 251 && s.after == 0, "the tail is the tail") or_return
	check(x, tail.told < 20, fmt.tprintf("one turn, one telling, not %d", tail.told)) or_return

	// Scrolling up loads before; far enough, and the bottom is let go.
	stars_seen: [301]bool
	top := 1
	for _ in 1 ..= 40 {
		zc.window_visible(window, top, top + 20)
		pause(x, 20 * time.Millisecond)
		for r in tail.state.rows {
			n := int(num(r, Message, "stars"))
			if n >= 0 && n <= 300 {
				stars_seen[n] = true
			}
		}
		if tail.state.before == 0 && tail.state.status == .Ready {
			break
		}
	}
	s = tail.state
	check(x, s.before == 0 && num(s.rows[0], Message, "stars") == 1, fmt.tprintf("reached %v with %d before", num(s.rows[0], Message, "stars"), s.before)) or_return
	check(x, len(s.rows) <= 250, fmt.tprintf("holds %d", len(s.rows))) or_return
	check(x, s.after == 300 - len(s.rows), fmt.tprintf("%d after %d", s.after, len(s.rows))) or_return
	for i in 1 ..= 299 {
		check(x, stars_seen[i], fmt.tprintf("row %d never seen", i)) or_return
	}
	for i in 1 ..< len(s.rows) {
		check(x, s.rows[i].order > s.rows[i - 1].order, "out of order") or_return
	}
	// What lies beyond is kept true, though none of it is here.
	beyond := s.after
	insert(x, a, 1, Message, "chat", 250, {{"author", "far"}, {"stars", 0.5}}) or_return
	for tail.state.after != beyond + 1 {
		waiting(x, "a row out of sight is counted") or_return
	}
	// And back down again.
	for _ in 1 ..= 40 {
		n := len(tail.state.rows)
		zc.window_visible(window, n - 20, n)
		pause(x, 20 * time.Millisecond)
		if tail.state.after == 0 && tail.state.status == .Ready {
			break
		}
	}
	s = tail.state
	check(x, s.after == 0 && num(last(s), Message, "stars") == 1000, "the bottom came back") or_return
	check(x, s.before == 301 - len(s.rows), "all before it is counted") or_return

	// Rows that have not changed are the same rows.
	before := s.rows[len(s.rows) - 2]
	set(x, a, 1, ids[300], Message, {{"author", "edited"}}) or_return
	for str(last(tail.state), Message, "author") != "edited" {
		waiting(x, "an edit arrives") or_return
	}
	check(x, tail.state.rows[len(tail.state.rows) - 2] == before, "identity is kept") or_return

	// Text streams live, before any of it is durable, and ends up the same on both sides.
	id := insert(x, a, 1, Message, "chat", 301, {{"author", "model"}}) or_return
	for str(last(tail.state), Message, "author") != "model" {
		waiting(x, "the row arrives") or_return
	}
	body, _ := zc.column(Message, "body")
	editor, err := zc.text(a, id, body)
	check(x, editor != nil, err) or_return
	said := strings.builder_make()
	defer strings.builder_destroy(&said)
	for i in 1 ..= 100 {
		token := fmt.tprintf("token%d ", i)
		strings.write_string(&said, token)
		zc.editor_append(editor, token)
		if i == 10 {
			// By live frames, before the piece is sealed, a second after it began: what is first shown of them is live yet.
			want := strings.clone(strings.to_string(said)) // not the temporary allocator's, which each turn lets go of
			defer delete(want)
			start := time.tick_now()
			live: Maybe(bool)
			for live == nil && time.tick_since(start) < 5 * time.Second {
				if str(last(tail.state), Message, "body") == want {
					live = zc.text_provisional(b, id, body.slot)
					break
				}
				x.turn(x.turn_data, time.Millisecond)
			}
			x.took = time.tick_since(start)
			check(x, live != nil, "tokens are never seen") or_return
			check(x, live.? or_else false, "tokens are seen once sealed, not as they are typed") or_return
		}
		if i % 10 == 0 {
			pause(x, 5 * time.Millisecond)
		}
	}
	whole := strings.to_string(said)
	for str(last(tail.state), Message, "body") != whole {
		waiting(x, "the whole text arrives") or_return
	}
	zc.editor_close(editor)

	// Both edit at once, each watching.
	theirs := zc.window(a, {scope = 1, list = "chat", table = Message, size = 10}, proc(_: rawptr, _: ^zc.State) {})
	pause(x, 100 * time.Millisecond)
	ea, _ := zc.text(a, id, body)
	eb, _ := zc.text(b, id, body)
	zc.editor_insert(ea, 0, "[a]")
	zc.editor_insert(eb, 0, "[b]")
	zc.editor_delete(eb, 10, 5)
	pause(x, 300 * time.Millisecond)
	zc.editor_close(ea)
	zc.editor_close(eb)
	pause(x, 300 * time.Millisecond)
	ea2, _ := zc.text(a, id, body)
	eb2, _ := zc.text(b, id, body)
	for zc.editor_read(ea2) != zc.editor_read(eb2) {
		waiting(x, "the edits meet") or_return
	}
	met := zc.editor_read(eb2)
	check(x, strings.contains(met, "[a]") && strings.contains(met, "[b]"), met) or_return
	zc.editor_close(ea2)
	zc.editor_close(eb2)

	// Moves and deletions.
	Moved :: struct {
		moved, gone: zc.Id,
	}
	moved := Moved{ids[250], ids[299]}
	change(x, a, 1, proc(ch: ^zc.Change, data: rawptr) {
		m := (^Moved)(data)
		zc.place(ch, m.moved, "chat", 999)
		zc.delete_row(ch, m.gone)
	}, &moved) or_return
	for {
		gone := true
		for r in tail.state.rows {
			gone &&= r.id != ids[299]
		}
		if gone && last(tail.state).id == ids[250] {
			break
		}
		waiting(x, "a move and a deletion arrive") or_return
	}

	calls(x) or_return

	// The pipe breaks; nothing is lost and nothing needs saying again.
	zc.drop_pipe(a)
	zc.drop_pipe(b)
	insert(x, a, 1, Message, "chat", 2000, {{"author", "offline"}}) or_return
	for !(a.ready && b.ready && tail.state.status == .Ready && str(last(tail.state), Message, "author") == "offline") {
		waiting(x, "what was written while away arrives") or_return
	}
	answer, _, called := zc.request(b, b.devices[0].id, 1, "shout", transmute([]byte)string("again"), WAIT_MOST)
	check(x, called && string(answer) == "AGAIN", "calls are made again") or_return
	delete(answer)

	questions(x) or_return
	authors(x) or_return

	// A window nobody observes is let go: what it showed, once what was written there is durable, and then its linger.
	gone := Flag{}
	ok: bool
	ok, err = zc.write(b, 1, proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Message, "chat", 999, {{"author", "bob"}, {"stars", f64(1)}})
	}, nil, flag, rawptr(&gone))
	check(x, ok, err) or_return
	zc.window_stop(theirs)
	zc.window_stop(window)
	check(x, len(b.windows) > 0, "a window lingers") or_return
	for !gone.told {
		waiting(x, "what b wrote is durable") or_return
	}
	x.what = ""
	for len(b.windows) > 0 || len(b.pages) > 0 {
		waiting(x, "and then is let go") or_return
	}
	check(x, len(b.rows) <= 1, fmt.tprintf("%d rows linger", len(b.rows))) or_return
	return !x.failed
}

// ---------------------------------------------------------------- calls

@(private)
shout :: proc(_: rawptr, call: ^zc.Call, first: []byte) {
	loud := strings.to_upper(string(first), context.temp_allocator)
	zc.call_send(call, transmute([]byte)loud)
	zc.call_finish(call)
}

@(private)
count :: proc(_: rawptr, call: ^zc.Call, first: []byte) {
	n := 0
	for c in first {
		n = n * 10 + int(c - '0')
	}
	// As much as there is room for, and the rest as room is made.
	Counting :: struct {
		i, n: int,
	}
	k := new(Counting)
	k^ = {1, n}
	call.data = k
	more :: proc(data: rawptr, call: ^zc.Call) {
		k := (^Counting)(data)
		chunk: [1000]byte
		for k.i <= k.n && zc.call_room(call) >= len(chunk) {
			for &c in chunk {
				c = '0' + u8(k.i % 10)
			}
			zc.call_send(call, chunk[:])
			k.i += 1
		}
		if k.i > k.n {
			zc.call_finish(call)
			call.data, call.on_room = nil, nil
			free(k) // the caller's End, which comes as it is sent, says nothing of this side's
		}
	}
	call.on_room = more
	call.on_fault = proc(data: rawptr, _: ^zc.Call, _: zc.Fault) {free(data)}
	more(k, call)
}

@(private)
echo :: proc(_: rawptr, call: ^zc.Call, first: []byte) {
	zc.call_send(call, first)
	zc.call_finish(call)
}

calls :: proc(x: ^Live) -> bool {
	a, b := x.a, x.b
	_, e1 := zc.serve(b, 1, "shout", shout)
	_, e2 := zc.serve(b, 1, "count", count)
	check(x, e1 == "" && e2 == "", "served") or_return
	// Served once b's node has answered what was asked after the offer: it takes a client's frames in order.
	heard, err := zc.fetch(b, {scope = 1, table = Message, limit = 1}, WAIT_MOST)
	check(x, heard != nil && (heard.status == .Ready || heard.status == .Stale), fmt.tprintf("b's node did not answer: %s", err)) or_return
	for !(len(a.devices) == 2 && len(b.devices) == 2) {
		waiting(x, "b is reachable") or_return
	}
	to_b := a.devices[1].id
	answer, fault, ok := zc.request(a, to_b, 1, "shout", transmute([]byte)string("hello"), WAIT_MOST)
	check(x, ok && string(answer) == "HELLO", fmt.tprintf("%s %v", answer, fault)) or_return
	delete(answer)
	_, fault, ok = zc.request(a, to_b, 1, "whisper", nil, WAIT_MOST)
	check(x, !ok && fault == .Unserved, fmt.tprint(fault)) or_return
	long: []byte
	long, fault, ok = zc.request(a, to_b, 1, "count", transmute([]byte)string("2000"), WAIT_MOST)
	check(x, ok && len(long) == 2_000_000, "two megabytes flow through a window of a quarter") or_return
	delete(long)
	answer, fault, ok = zc.request(b, b.devices[0].id, 1, "shout", transmute([]byte)string("me"), WAIT_MOST)
	check(x, ok && string(answer) == "ME", "b calls itself") or_return
	delete(answer)

	// As many methods as a node lets one client serve, 256: all taken, and the last answers; the 257th is refused here.
	servings: [dynamic]^zc.Serving
	defer delete(servings)
	for i in 1 ..= 256 {
		s, e := zc.serve(a, 1, fmt.tprintf("echo%d", i), echo)
		check(x, s != nil, e) or_return
		append(&servings, s)
	}
	s, _ := zc.serve(a, 1, "echo257", echo)
	check(x, s == nil, "a 257th method was served") or_return
	insert(x, a, 1, Message, "chat", 1999, {{"author", "serving"}}) or_return
	for len(a.pending) > 0 {
		waiting(x, "what a client serving 256 methods writes is durable") or_return
	}
	answer, fault, ok = zc.request(a, a.devices[0].id, 1, "echo256", transmute([]byte)string("echoed"), WAIT_MOST)
	check(x, ok && string(answer) == "echoed", "the 256th method did not answer") or_return
	delete(answer)
	for x in servings {
		zc.serve_stop(a, x)
	}

	return true
}

// ---------------------------------------------------------------- questions

Track := zc.Table {
	zc.string_column("name", 16),
	zc.text_column("words", 17),
	zc.number_column("length", 18),
	zc.boolean_column("liked", 19),
	zc.row_column("album", 20),
}
Album := zc.Table{zc.string_column("title", 24), zc.number_column("year", 25)}

Record :: struct {
	name:   string,
	words:  string,
	length: f64,
	liked:  Maybe(bool),
	album:  int, // 0 for none
}

Catalogue :: struct {
	albums:  [4]zc.Id,
	tracks:  [61]zc.Id,
	records: [61]Record,
}

NAMES := [5]string{"alpha", "Beta", "gamma", "Delta", "ALPHA"}

questions :: proc(x: ^Live) -> bool {
	a, b := x.a, x.b
	k := new(Catalogue)
	defer free(k)
	for i in 1 ..= 60 {
		r := &k.records[i]
		r.name = NAMES[i % 5]
		r.words = "The quick brown foxes" if i % 7 == 0 else "a lazy dog, quick to sleep" if i % 3 == 0 else ""
		r.length = f64(i * 10)
		if i % 2 == 0 {
			r.liked = true
		} else if i % 5 != 0 {
			r.liked = false
		}
		r.album = i % 4
	}
	change(x, a, 1, proc(ch: ^zc.Change, data: rawptr) {
		k := (^Catalogue)(data)
		titles := [3]string{"Blue", "Red", "Green"}
		for title, i in titles {
			k.albums[i + 1] = zc.insert(ch, Album, "albums", u64(i + 1), {{"title", title}, {"year", f64(1991 + i)}})
		}
		for i in 1 ..= 60 {
			r := k.records[i]
			fields := make([dynamic]zc.Field, context.temp_allocator)
			append(&fields, zc.Field{"name", r.name}, zc.Field{"length", r.length})
			if r.words != "" {
				append(&fields, zc.Field{"words", r.words})
			}
			if liked, has := r.liked.?; has {
				append(&fields, zc.Field{"liked", liked})
			}
			if r.album != 0 {
				append(&fields, zc.Field{"album", k.albums[r.album]})
			}
			k.tracks[i] = zc.insert(ch, Track, "tracks", u64(i), fields[:])
		}
	}, k) or_return

	// Each made as it is asked: a condition is in temporary memory, which each turn lets go of.
	Check :: struct {
		filter: proc(k: ^Catalogue) -> zc.Where,
		want:  proc(k: ^Catalogue, r: Record) -> bool,
	}
	lower :: proc(s: string) -> string {return strings.to_lower(s, context.temp_allocator)}
	checks := []Check {
		{proc(k: ^Catalogue) -> zc.Where {return zc.is("name", "Alpha")}, proc(_: ^Catalogue, r: Record) -> bool {return lower(r.name) == "alpha"}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.exactly("name", "ALPHA")}, proc(_: ^Catalogue, r: Record) -> bool {return r.name == "ALPHA"}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.among("length", f64(10), f64(20), f64(30), f64(5))}, proc(_: ^Catalogue, r: Record) -> bool {return r.length <= 30}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.among("name", "beta", "DELTA")}, proc(_: ^Catalogue, r: Record) -> bool {return r.name == "Beta" || r.name == "Delta"}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.between("length", f64(100), f64(200))}, proc(_: ^Catalogue, r: Record) -> bool {return r.length >= 100 && r.length <= 200}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.over("length", f64(500))}, proc(_: ^Catalogue, r: Record) -> bool {return r.length > 500}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.under("length", f64(50))}, proc(_: ^Catalogue, r: Record) -> bool {return r.length < 50}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.between("length", zc.Value(nil), f64(50))}, proc(_: ^Catalogue, r: Record) -> bool {return r.length <= 50}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.is("liked", true)}, proc(_: ^Catalogue, r: Record) -> bool {return r.liked == true}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.is("liked", false)}, proc(_: ^Catalogue, r: Record) -> bool {return r.liked == false}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.has("liked")}, proc(_: ^Catalogue, r: Record) -> bool {return r.liked != nil}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.none(zc.has("album"))}, proc(_: ^Catalogue, r: Record) -> bool {return r.album == 0}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.is("album", k.albums[2])}, proc(_: ^Catalogue, r: Record) -> bool {return r.album == 2}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.begins("name", "AL")}, proc(_: ^Catalogue, r: Record) -> bool {return lower(r.name) == "alpha"}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.contains("name", "ELT")}, proc(_: ^Catalogue, r: Record) -> bool {return r.name == "Delta"}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.matches("words", "quick")}, proc(_: ^Catalogue, r: Record) -> bool {return strings.contains(lower(r.words), "quick")}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.matches("words", "lazy fox", {any = true, prefix = true})}, proc(_: ^Catalogue, r: Record) -> bool {return r.words != ""}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.matches("words", "brown quick")}, proc(_: ^Catalogue, r: Record) -> bool {return strings.contains(lower(r.words), "brown")}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.matches("words", "brown quick", {phrase = true})}, proc(_: ^Catalogue, r: Record) -> bool {return false}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.matches("words", "quick brown", {phrase = true})}, proc(_: ^Catalogue, r: Record) -> bool {return strings.contains(lower(r.words), "brown")}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.matches("words", "qiuck", {typos = 2})}, proc(_: ^Catalogue, r: Record) -> bool {return r.words != ""}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.matches("words", "oxe", {inside = true})}, proc(_: ^Catalogue, r: Record) -> bool {return strings.contains(lower(r.words), "foxes")}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.in_list("tracks")}, proc(_: ^Catalogue, r: Record) -> bool {return true}},
		{proc(k: ^Catalogue) -> zc.Where {return zc.refers("album", 1, zc.over("year", f64(1991)), Album)}, proc(_: ^Catalogue, r: Record) -> bool {return r.album == 2 || r.album == 3}},
		{
			proc(k: ^Catalogue) -> zc.Where {return zc.any_of(zc.under("length", f64(20)), zc.all(zc.is("liked", true), zc.over("length", f64(580))))},
			proc(_: ^Catalogue, r: Record) -> bool {return r.length < 20 || (r.liked == true && r.length > 580)},
		},
		{proc(k: ^Catalogue) -> zc.Where {return zc.all()}, proc(_: ^Catalogue, r: Record) -> bool {return true}},
	}
	for c, i in checks {
		want := make([dynamic]int) // not the temporary allocator's, which each turn lets go of
		defer delete(want)
		for j := 60; j >= 1; j -= 1 {
			if c.want(k, k.records[j]) {
				append(&want, j)
			}
		}
		g: Got
		asked, err := zc.ask(b, {scope = 1, table = Track, filter = zc.all(zc.in_list("tracks"), c.filter(k)), order = {"-length"}, limit = 100}, got, &g)
		check(x, asked != nil, err) or_return
		what := fmt.aprintf("question %d", i + 1)
		defer delete(what)
		for {
			ans := g.answer
			right := ans.status == .Ready && ans.total == len(want) && len(ans.rows) == len(want)
			for r, j in ans.rows[:len(ans.rows) if right else 0] {
				right &&= r.id == k.tracks[want[j]] && num(r, Track, "length") == k.records[want[j]].length
			}
			if right {
				break
			}
			waiting(x, what) or_return
		}
		zc.ask_stop(asked)
	}
	// Each id named, as many as are tracks.
	{
		g: Got
		asked, _ := zc.ask(b, {scope = 1, table = Track, filter = zc.all(zc.in_list("tracks"), zc.ids(k.tracks[3], k.tracks[9], k.albums[1])), order = {"-length"}}, got, &g)
		for !(g.answer.status == .Ready && len(g.answer.rows) == 2 && g.answer.rows[0].id == k.tracks[9]) {
			waiting(x, "ids") or_return
		}
		zc.ask_stop(asked)
	}

	// Totals, and another stretch of what was asked.
	g: Got
	totals := []zc.Total {
		{"whole", .Sum, "length", 0},
		{"least", .Min, "length", 0},
		{"most", .Max, "name", 0},
		{"liked", .Facet, "liked", 0},
		{"by_name", .Facet, "name", 2},
		{"known", .Count, "album", 0},
	}
	asked, err := zc.ask(b, {scope = 1, table = Track, filter = zc.in_list("tracks"), order = {"name", "-length"}, limit = 3, offset = 2, totals = totals}, got, &g)
	check(x, asked != nil, err) or_return
	for !(g.answer.status == .Ready && g.answer.total == 60) {
		waiting(x, "totals") or_return
	}
	ans := g.answer
	check(x, ans.first == 2 && len(ans.rows) == 3, "the stretch asked for") or_return
	total :: proc(a: ^zc.Answer, name: string) -> zc.Total_Value {
		for t in a.totals {
			if t.name == name {
				return t
			}
		}
		return {}
	}
	check(x, numv(total(ans, "whole").value) == 18300 && numv(total(ans, "least").value) == 10 && numv(total(ans, "known").value) == 45, fmt.tprint(ans.totals)) or_return
	most, _ := total(ans, "most").value.(string)
	check(x, strings.to_lower(most, context.temp_allocator) == "gamma", most) or_return
	by_name := total(ans, "by_name").facets
	check(x, len(by_name) == 2 && by_name[0].count == 24 && by_name[1].count == 12, fmt.tprint(by_name)) or_return
	liked := total(ans, "liked").facets
	check(x, len(liked) == 2 && (liked[0].value.(bool) or_else false) && liked[0].count == 30 && liked[1].count == 24, fmt.tprint(liked)) or_return
	zc.ask_move(asked, 0, 1)
	for !(g.answer.status == .Ready && g.answer.first == 0 && len(g.answer.rows) == 1) {
		waiting(x, "another stretch") or_return
	}
	first := g.answer.rows[0].id
	// And it stays true.
	set(x, a, 1, first, Track, {{"name", "zeta"}}) or_return
	for {
		m, _ := total(g.answer, "most").value.(string)
		if len(g.answer.rows) == 1 && g.answer.rows[0].id != first && m == "zeta" {
			break
		}
		waiting(x, "what is written is answered") or_return
	}
	zc.ask_stop(asked)

	// Once, with what was written just before, and no more than once.
	insert(x, a, 1, Track, "tracks", 61, {{"name", "just now"}, {"length", f64(7000)}}) or_return
	once, e := zc.fetch(a, {scope = 1, table = Track, filter = zc.is("name", "just now"), totals = {{"most", .Max, "length", 0}}}, WAIT_MOST)
	check(x, once != nil && once.status == .Ready && len(once.rows) == 1 && num(once.rows[0], Track, "length") == 7000, e) or_return
	check(x, numv(total(once, "most").value) == 7000, "a total, fetched") or_return
	for {
		there, _ := zc.fetch(b, {scope = 1, table = Track, filter = zc.over("length", f64(6000)), limit = 1}, WAIT_MOST)
		if there != nil && there.total == 1 {
			break
		}
		waiting(x, "it is known there too") or_return
	}

	// An editor of a row that is not here: what it types waits for the row.
	best: Got
	searched, _ := zc.ask(b, {scope = 1, table = Track, filter = zc.matches("words", "quick foxes", {any = true}), order = {"best"}, limit = 20}, got, &best)
	for !(best.answer.status == .Ready && len(best.answer.rows) == 20 && str(best.answer.rows[0], Track, "words") == "The quick brown foxes") {
		waiting(x, "the best come first") or_return
	}
	typed := best.answer.rows[0].id
	words, _ := zc.column(Track, "words")
	for len(a.pending) > 0 {
		waiting(x, "what a wrote is durable") or_return // held until then, as it must be
	}
	check(x, !(typed in a.rows), "a holds what it does not show") or_return
	editor, _ := zc.text(a, typed, words)
	zc.editor_append(editor, " ju") // before it is here
	for zc.editor_read(editor) != "The quick brown foxes ju" {
		waiting(x, "what is being edited is had") or_return
	}
	zc.editor_append(editor, "mp")
	for {
		shown := false
		for r in best.answer.rows {
			shown ||= r.id == typed && str(r, Track, "words") == "The quick brown foxes jump"
		}
		if shown {
			break
		}
		waiting(x, "live text shows in an answer") or_return
	}
	other, _ := zc.text(b, typed, words)
	zc.editor_append(other, "!")
	for zc.editor_read(editor) != "The quick brown foxes jump!" {
		waiting(x, "and what others write there is heard") or_return
	}
	zc.editor_close(other)
	zc.editor_close(editor)
	brief, _ := zc.text(a, k.tracks[1], words)
	zc.editor_append(brief, "typed and gone")
	zc.editor_close(brief)
	shows: Got
	asked, _ = zc.ask(b, {scope = 1, table = Track, filter = zc.matches("words", "typed and gone", {phrase = true})}, got, &shows)
	for !(len(shows.answer.rows) == 1 && shows.answer.rows[0].id == k.tracks[1]) {
		waiting(x, "even if closed at once") or_return
	}
	zc.ask_stop(asked)
	zc.ask_stop(searched)
	for len(a.asked) > 0 {
		waiting(x, "nothing is held for those who edit no more") or_return
	}
	for len(b.asked) > 0 {
		waiting(x, "nothing is asked") or_return
	}
	return true
}

// ---------------------------------------------------------------- whose a row is

News := zc.Table{zc.string_column("title", 16), zc.author_column("by", 16), zc.text_column("body", 17), zc.authors_column("writers", 17)}

authors :: proc(x: ^Live) -> bool {
	a, b := x.a, x.b
	for !(zc.may(a, 2, .Write) && zc.may(b, 2, .Write)) {
		waiting(x, "both may write there") or_return
	}
	id := insert(x, a, 2, News, "news", 1, {{"title", "from ann"}}) or_return
	there: Seen
	w := zc.window(b, {scope = 2, list = "news", table = News}, seen, &there)
	for !(len(there.state.rows) == 1 && str(there.state.rows[0], News, "by") == "ann") {
		waiting(x, "it says whose it is") or_return
	}
	body, _ := zc.column(News, "body")
	editor, _ := zc.text(b, id, body)
	zc.editor_append(editor, "and bob")
	zc.editor_close(editor)
	more, _ := zc.text(a, id, body)
	zc.editor_append(more, "and ann")
	zc.editor_close(more)
	for {
		if len(there.state.rows) == 1 {
			writers, _ := zc.get(there.state.rows[0], News, "writers").([]string)
			if strings.join(writers, " ", context.temp_allocator) == "ann bob" {
				break
			}
		}
		waiting(x, "and who wrote in a text") or_return
	}
	of: Got
	asked, _ := zc.ask(b, {scope = 2, table = News, filter = zc.is("by", "ann"), totals = {{"whose", .Facet, "writers", 0}}}, got, &of)
	for {
		ans := of.answer
		if ans.status == .Ready && len(ans.rows) == 1 && len(ans.totals) == 1 && len(ans.totals[0].facets) == 2 {
			break
		}
		waiting(x, "it can be asked for") or_return
	}
	zc.ask_stop(asked)
	asked, _ = zc.ask(b, {scope = 2, table = News, filter = zc.is("by", "bob")}, got, &of)
	for !(of.answer.status == .Ready && len(of.answer.rows) == 0) {
		waiting(x, "and is nobody else's") or_return
	}
	zc.ask_stop(asked)
	zc.window_stop(w)
	return true
}
