package live

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import zc "../"
import "../../host"
import "../../tests/testlog"
import "../../zsp"

@(private)
open :: proc(w: ^World, i: int, credential: string, local := false) -> ^zc.Client {
	c := zc.open_in_process(&w.hosts[i], credential, local)
	zc.turn_with(c, world_turn, w)
	return c
}

@(private)
shut :: proc(x: ^Live, c: ^zc.Client) {
	zc.close(c)
	ok, why := zc.flushed(c, WAIT_MOST)
	check(x, ok, why)
	zc.destroy(c)
}

// The behaviour every client passes, in process: two clients of two hosts, over the hosts' in-memory pipes.
@(test)
in_process_live :: proc(t: ^testing.T) {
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
	ok := run(&x)
	shut(&x, x.a)
	shut(&x, x.b)
	testing.expect(t, ok && !x.failed)
	fmt.printfln("     in process, a streamed token shows on the other device in %.1f ms", f64(x.took) / f64(time.Millisecond))
}

// What a host's authenticator grants a local client in process is all it may do: a client granted scope 1 alone neither
// reads nor writes scope 2, as the session's grants say, not anything of the client's own.
@(test)
in_process_rights :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	w := new(World)
	defer free(w)
	testing.expect(t, world_init(w))
	defer world_destroy(w)
	x := Live{turn = world_turn, turn_data = w}
	full := open(w, 1, ALL)
	one := open(w, 1, ONE_SCOPE)
	for !(full.ready && one.ready) {
		if !waiting(&x, "both connect") {
			break
		}
	}
	testing.expect(t, zc.may(one, 1, .Read) && zc.may(one, 1, .Write))
	testing.expect(t, !zc.may(one, 2, .Read) && !zc.may(one, 2, .Write) && !zc.may(one, 2, .Call))
	// What another wrote in scope 2 is not shown, and the window says it is denied.
	_, wrote := insert(&x, full, 2, Message, "secret", 1, {{"author", "ann"}, {"stars", f64(7)}})
	testing.expect(t, wrote)
	durable: Flag
	zc.on_flushed(full, flag, &durable) // all before it durable
	for !durable.told {
		if !waiting(&x, "the secret is durable") {
			break
		}
	}
	denied: Seen
	o := zc.window(one, {scope = 2, list = "secret", table = Message}, seen, &denied)
	for denied.state.status != .Denied {
		if !waiting(&x, "the window is denied") {
			break
		}
	}
	testing.expect(t, len(denied.state.rows) == 0)
	zc.window_stop(o)
	asked, err := zc.fetch(one, {scope = 2, table = Message}, WAIT_MOST)
	testing.expect(t, asked != nil && asked.status == .Denied && len(asked.rows) == 0, err)
	// Nor is anything written there: refused here, as the rights the node said are what the client knows.
	ok, why := zc.write(one, 2, proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Message, "secret", 2, {{"author", "intruder"}})
	})
	testing.expect(t, !ok && why != "")
	// And should a client say it anyway, as one that took no notice would, the node refuses it: the session holds it to
	// its grants. A row made by hand, said straight to a pipe of the same credential, in scope 2; and, to show the forging
	// is sound, in scope 1, where it is taken.
	raw := new(Raw)
	defer free(raw)
	pipe := host.inproc_open(&w.hosts[1], hello(false, ONE_SCOPE), raw, proc(data: rawptr, bytes: []byte) {
		append(&(^Raw)(data).heard, ..bytes)
	}, proc(data: rawptr, _: bool) {(^Raw)(data).ended = true})
	testing.expect(t, pipe != nil)
	for !heard_kind(raw.heard[:], 2) { // its roster: it is let in
		if !waiting(&x, "the raw pipe is let in") {
			break
		}
	}
	allowed_frame, allowed_id := forged(1, 1, "allowed", full.scopes[1].key)
	intruder_frame, intruder_id := forged(2, 2, "intruder", full.scopes[2].key)
	host.inproc_input(pipe, allowed_frame)
	host.inproc_input(pipe, intruder_frame)
	for !heard_kind(raw.heard[:], 8) && !raw.ended {
		if !waiting(&x, "both are answered") {
			break
		}
	}
	for {
		allowed, _ := zc.fetch(full, {scope = 1, table = Message, filter = zc.ids(allowed_id)}, WAIT_MOST)
		if allowed != nil && allowed.total == 1 {
			break
		}
		if !waiting(&x, "what was forged in scope 1 is taken") {
			break
		}
	}
	shown, e := zc.fetch(full, {scope = 2, table = Message, filter = zc.ids(intruder_id)}, WAIT_MOST)
	testing.expect(t, shown != nil && shown.status == .Ready && shown.total == 0, e)
	// The Ack named the frame in scope 2 as refused, and not the other.
	testing.expect(t, acked_refused(raw.heard[:]) == 2, "the frame in scope 2 is refused, and it alone")
	if !raw.ended {
		host.inproc_close(pipe)
	}
	delete(raw.heard)
	// And scope 1 is as any other client's.
	_, mine := insert(&x, one, 1, Message, "chat", 1, {{"author", "one"}})
	testing.expect(t, mine)
	shut(&x, full)
	shut(&x, one)
	testing.expect(t, !x.failed)
}

// The device's local space, through local_space: what is written there is held on the device alone. Rows written there
// and in the space beside it, both durable, and the space's reaching B; and nothing written in the local space is in any
// file of the relay's or B's, nor of A's space's, as end_to_end.py's test_local_space looks.
@(test)
local_space_never_leaves :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	w := new(World)
	defer free(w)
	testing.expect(t, world_init(w))
	defer world_destroy(w)
	x := Live{turn = world_turn, turn_data = w}
	a := open(w, 1, ALL)
	b := open(w, 2, ALL)
	mine := zc.local_space(a)
	zc.turn_with(mine, world_turn, w)
	for !(a.ready && b.ready && mine.ready) {
		if !waiting(&x, "all connect") {
			break
		}
	}
	testing.expect(t, zc.may(mine, 1, .Write) && !zc.may(mine, 2, .Read))
	MARK :: "kept-on-this-device-alone-7f3a9c"
	SHARED :: "said-to-everyone-4b1e"
	durable, shared: Flag
	ok, err := zc.write(mine, 1, proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Message, "notes", 1, {{"author", MARK}})
	}, nil, flag, &durable)
	testing.expect(t, ok, err)
	ok, err = zc.write(a, 1, proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Message, "chat", 1, {{"author", SHARED}})
	}, nil, flag, &shared)
	testing.expect(t, ok, err)
	for !(durable.told && shared.told) {
		if !waiting(&x, "both are durable") {
			break
		}
	}
	testing.expect(t, durable.out.ok && shared.out.ok)
	// B has what was shared: so it, and the relay, have had all A says.
	for {
		got, _ := zc.fetch(b, {scope = 1, table = Message, filter = zc.is("author", SHARED)}, WAIT_MOST)
		if got != nil && got.total == 1 {
			break
		}
		if !waiting(&x, "b has what was shared") {
			break
		}
	}
	// The local space's own is there, and is not in the device's space.
	there, _ := zc.fetch(mine, {scope = 1, table = Message, filter = zc.is("author", MARK)}, WAIT_MOST)
	testing.expect(t, there != nil && there.total == 1)
	not_there, _ := zc.fetch(a, {scope = 1, table = Message, filter = zc.is("author", MARK)}, WAIT_MOST)
	testing.expect(t, not_there != nil && not_there.status == .Ready && not_there.total == 0)
	shut(&x, mine)
	shut(&x, a)
	shut(&x, b)
	// The local space is A's alone: no space of its id is kept by the relay or by B, which keep the space's alone, as
	// end_to_end.py's test_local_space_never_leaves looks.
	local_id := strings.clone(string(hex.encode(w.hosts[1].local.node.space[:], context.temp_allocator)), context.temp_allocator)
	space_id := strings.clone(string(hex.encode(w.space[:], context.temp_allocator)), context.temp_allocator)
	testing.expect(t, local_id != space_id)
	for i := 2; i >= 0; i -= 1 {
		host.host_destroy(&w.hosts[i])
		w.up[i] = false
	}
	for d, i in w.dirs {
		entries, _ := os.read_all_directory_by_path(d, context.temp_allocator)
		kept := make([dynamic]string, context.temp_allocator)
		for e in entries {
			if len(e.name) == 64 {
				append(&kept, e.name)
			}
		}
		testing.expectf(t, len(kept) == 1 && kept[0] == space_id, "host %d keeps %v", i, kept[:])
	}
	// And A's local space holds what was written there, under local/.
	files := make(map[string]string, context.temp_allocator)
	local_dir, _ := filepath.join({w.dirs[1], host.LOCAL_DIR}, context.temp_allocator)
	files_under(local_dir, &files)
	testing.expect(t, len(files) > 0)
	testing.expect(t, !x.failed)
}

@(private)
files_under :: proc(dir: string, into: ^map[string]string) {
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for e in entries {
		if e.type == .Directory {
			files_under(e.fullpath, into)
		} else {
			data, _ := os.read_entire_file(e.fullpath, context.temp_allocator)
			into[strings.clone(e.fullpath, context.temp_allocator)] = string(data)
		}
	}
}

// A pipe whose Hello is not whole, or asks for what the host has not, is never opened; one refused by the authenticator
// ends, and its client is told so, and dials no more.
@(test)
in_process_hello :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	w := new(World)
	defer free(w)
	testing.expect(t, world_init(w))
	defer world_destroy(w)
	x := Live{turn = world_turn, turn_data = w}
	said :: proc(_: rawptr, _: []byte) {}
	ended :: proc(_: rawptr, _: bool) {}
	testing.expect(t, host.inproc_open(&w.hosts[1], nil, nil, said, ended) == nil, "no Hello")
	testing.expect(t, host.inproc_open(&w.hosts[1], {9, 1, 1, 4}, nil, said, ended) == nil, "half a Hello")
	testing.expect(t, host.inproc_open(&w.hosts[0], hello(false), nil, said, ended) == nil, "a relay's")
	refused := open(w, 1, "nobody")
	for refused.error != 2 {
		if !waiting(&x, "refused") {
			break
		}
	}
	ok, why := zc.flushed(refused, time.Second)
	testing.expect(t, !ok && why != "" && refused.done, why)
	zc.destroy(refused)
	// One that asks for no local space, of a host with none: as zspd would refuse it.
	h: host.Host
	dir, _ := filepath.join({w.root, "bare"})
	testing.expect(t, host.host_init(&h, {dir = dir, full = true, authenticate = credential, no_local = true}))
	testing.expect(t, host.inproc_open(&h, hello(true), nil, said, ended) == nil, "a local space there is none of")
	host.host_destroy(&h)
	delete(dir)
	testing.expect(t, !x.failed)
}

@(private)
Raw :: struct {
	heard: [dynamic]byte,
	ended: bool,
}

// Whether frames of a kind were heard, so many of them.
@(private)
heard_kind :: proc(b: []byte, kind: u8, times := 1) -> bool {
	n := 0
	r := zsp.Reader{buf = b}
	for r.pos < len(b) {
		size := int(zsp.read_varint(&r))
		if r.bad || size == 0 || r.pos + size > len(b) {
			break
		}
		if b[r.pos] == kind {
			n += 1
		}
		r.pos += size
	}
	return n >= times
}

// A CELLS frame, made by hand: a row of one value, its author, in a scope.
@(private)
forged :: proc(seq: u64, scope: u32, author: string, key: [32]byte) -> ([]byte, zc.Id) {
	key := key
	body := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&body, seq)
	id: [16]byte
	zsp.put_u32(id[:], scope)
	zsp.put_u32(id[4:], u32(host.now_ms() / 1000))
	crypto.rand_bytes(id[8:])
	stamp: [16]byte
	zsp.put_u64(stamp[:], host.now_ms() << 16)
	crypto.rand_bytes(stamp[8:])
	append(&body, 3) // a value
	append(&body, ..id[:])
	append(&body, 16)
	append(&body, ..stamp[:])
	zsp.write_bytes(&body, transmute([]byte)author)
	// And its place in the list "forged", as the client's insert says: the list's tag, by the scope's key, and an order.
	place: [24]byte
	h := zsp.sha256(key[:], transmute([]byte)string("forged"))
	zsp.put_u32(place[:], scope)
	copy(place[4:], h[:12])
	zsp.put_u64(place[16:], 1)
	zsp.put_u64(stamp[:], host.now_ms() << 16 | 1)
	append(&body, 2 | 0x80, 1) // a place, of the same row, in slot 1
	append(&body, ..stamp[:])
	zsp.write_bytes(&body, place[:])
	framed := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&framed, u64(len(body) + 1))
	append(&framed, 7) // CELLS
	append(&framed, ..body[:])
	return framed[:], id
}

// What the last Ack heard said was refused: the frames' sequences, of which this says the first, or 0 if none.
@(private)
acked_refused :: proc(b: []byte) -> (refused: u64) {
	r := zsp.Reader{buf = b}
	for r.pos < len(b) {
		size := int(zsp.read_varint(&r))
		if r.bad || size == 0 || r.pos + size > len(b) {
			break
		}
		if b[r.pos] == 8 {
			a := zsp.Reader{buf = b[r.pos + 1:][:size - 1]}
			_ = zsp.read_varint(&a)
			refused = zsp.read_varint(&a) if a.pos < len(a.buf) else 0
		}
		r.pos += size
	}
	return
}

@(private)
hello :: proc(local: bool, credential := ALL) -> []byte {
	body := make([dynamic]byte, context.temp_allocator)
	append(&body, 1, 1, 36 if local else 4)
	append(&body, ..make([]byte, 32, context.temp_allocator))
	zsp.write_varint(&body, 0)
	zsp.write_bytes(&body, transmute([]byte)credential)
	framed := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&framed, u64(len(body)))
	append(&framed, ..body[:])
	return framed[:]
}
