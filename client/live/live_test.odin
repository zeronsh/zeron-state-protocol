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
	_, wrote := insert(&x, full, 2, Message, "secret", 1, {{"author", "ann"}, {"stars", f64(7)}})
	testing.expect(t, wrote)
	durable: Flag
	zc.on_flushed(full, flag, &durable)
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
	ok, why := zc.write(one, 2, proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Message, "secret", 2, {{"author", "intruder"}})
	})
	testing.expect(t, !ok && why != "")
	raw := new(Raw)
	defer free(raw)
	pipe := host.inproc_open(&w.hosts[1], hello(false, ONE_SCOPE), raw, proc(data: rawptr, bytes: []byte) {
		append(&(^Raw)(data).heard, ..bytes)
	}, proc(data: rawptr, _: bool) {(^Raw)(data).ended = true})
	testing.expect(t, pipe != nil)
	for !heard_kind(raw.heard[:], 2) {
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
	testing.expect(t, acked_refused(raw.heard[:]) == 2, "the frame in scope 2 is refused, and it alone")
	if !raw.ended {
		host.inproc_close(pipe)
	}
	delete(raw.heard)
	_, mine := insert(&x, one, 1, Message, "chat", 1, {{"author", "one"}})
	testing.expect(t, mine)
	shut(&x, full)
	shut(&x, one)
	testing.expect(t, !x.failed)
}

@(test)
a_stamp_ahead_moves_only_its_own_row :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	w := new(World)
	defer free(w)
	testing.expect(t, world_init(w))
	defer world_destroy(w)
	x := Live{turn = world_turn, turn_data = w}
	c := open(w, 1, ALL)
	for !c.ready {
		if !waiting(&x, "the client connects") {
			break
		}
	}
	raw := new(Raw)
	defer free(raw)
	pipe := host.inproc_open(&w.hosts[1], hello(false, ALL), raw, proc(data: rawptr, bytes: []byte) {
		append(&(^Raw)(data).heard, ..bytes)
	}, proc(data: rawptr, _: bool) {(^Raw)(data).ended = true})
	testing.expect(t, pipe != nil)
	for !heard_kind(raw.heard[:], 2) {
		if !waiting(&x, "the raw pipe is let in") {
			break
		}
	}
	AHEAD :: 10 * 60 * 1000
	shown: Seen
	o := zc.window(c, {scope = 1, list = "forged", table = Message}, seen, &shown)
	forging := host.now_ms()
	frame, ahead := forged(1, 1, "ahead", c.scopes[1].key, AHEAD)
	host.inproc_input(pipe, frame)
	for !heard_kind(raw.heard[:], 8) && !raw.ended {
		if !waiting(&x, "the cells ahead are answered") {
			break
		}
	}
	testing.expect(t, acked_refused(raw.heard[:]) == 0)
	if !raw.ended {
		host.inproc_close(pipe)
	}
	delete(raw.heard)
	for shown.state == nil || len(shown.state.rows) != 1 {
		if !waiting(&x, "the client holds the row ahead") {
			break
		}
	}
	began := host.now_ms()
	other, wrote := insert(&x, c, 1, Message, "chat", 1, {{"author", "ann"}})
	testing.expect(t, wrote)
	testing.expect(t, set(&x, c, 1, ahead, Message, {{"author", "after"}}))
	durable: Flag
	zc.on_flushed(c, flag, &durable)
	for !durable.told {
		if !waiting(&x, "both writes are durable") {
			break
		}
	}
	ended := host.now_ms()
	n := &w.hosts[1].spaces[0].node
	top := zsp.row_top(&n.store, node_id(ahead)).time
	scan := zsp.row_scan(&n.store, node_id(other))
	cells := 0
	for leaf in zsp.tree_next(&scan) {
		cells += 1
		testing.expectf(t, leaf.key[3] >> 16 >= began && leaf.key[3] >> 16 <= ended, "a cell of another row is stamped %d ms after it was written", i64(leaf.key[3] >> 16) - i64(ended))
	}
	testing.expect(t, cells > 0)
	testing.expect(t, top >> 16 >= forging + AHEAD)
	after, e := zc.fetch(c, {scope = 1, table = Message, filter = zc.ids(ahead)}, WAIT_MOST)
	testing.expect(t, after != nil && after.total == 1 && len(after.rows) == 1, e)
	if after != nil && len(after.rows) == 1 {
		testing.expect_value(t, after.rows[0].values[0].(string), "after")
	}
	zc.window_stop(o)
	shut(&x, c)
	testing.expect(t, !x.failed)
}

@(test)
a_client_writes_after_what_its_scope_closed :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	AHEAD :: 5 * 60 * 1000
	w := new(World)
	defer free(w)
	testing.expect(t, world_init(w))
	defer world_destroy(w)
	x := Live{turn = world_turn, turn_data = w}
	n := &w.hosts[1].spaces[0].node
	d := zsp.draft_from(&n.roster, (host.now_ms() + AHEAD) << 16)
	zsp.draft_revoke(&d, w.keys[2].device, 1)
	bytes, signed := zsp.roster_sign(n.keys, w.seed, &d, context.temp_allocator)
	testing.expect(t, signed && zsp.node_adopt(n, bytes))
	closed := zsp.scope_floor(&n.roster, 1)
	testing.expect(t, closed >> 16 > host.now_ms() + AHEAD / 2)
	c := open(w, 1, ALL)
	for !c.ready {
		if !waiting(&x, "the client connects") {
			break
		}
	}
	id, wrote := insert(&x, c, 1, Message, "chat", 1, {{"author", "ann"}})
	testing.expect(t, wrote)
	durable: Flag
	zc.on_flushed(c, flag, &durable)
	for !durable.told {
		if !waiting(&x, "the write is durable") {
			break
		}
	}
	row := node_id(id)
	testing.expectf(t, zsp.row_born(row) >> 16 > (closed - 1) >> 16, "a row was made %d ms before its scope's last epoch closed", i64(closed >> 16) - i64(zsp.row_born(row) >> 16))
	scan := zsp.row_scan(&n.store, row)
	cells := 0
	for leaf in zsp.tree_next(&scan) {
		cells += 1
		testing.expectf(t, leaf.key[3] >= closed, "a cell was stamped %d ms before its scope's last epoch closed", i64(closed >> 16) - i64(leaf.key[3] >> 16))
	}
	testing.expect(t, cells > 0)
	shut(&x, c)
	testing.expect(t, !x.failed)
}

@(private)
node_id :: proc(id: zc.Id) -> zsp.Id {
	id := id
	return {zsp.get_u64(id[:8]), zsp.get_u64(id[8:])}
}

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
	for {
		got, _ := zc.fetch(b, {scope = 1, table = Message, filter = zc.is("author", SHARED)}, WAIT_MOST)
		if got != nil && got.total == 1 {
			break
		}
		if !waiting(&x, "b has what was shared") {
			break
		}
	}
	there, _ := zc.fetch(mine, {scope = 1, table = Message, filter = zc.is("author", MARK)}, WAIT_MOST)
	testing.expect(t, there != nil && there.total == 1)
	not_there, _ := zc.fetch(a, {scope = 1, table = Message, filter = zc.is("author", MARK)}, WAIT_MOST)
	testing.expect(t, not_there != nil && not_there.status == .Ready && not_there.total == 0)
	shut(&x, mine)
	shut(&x, a)
	shut(&x, b)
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

@(private)
forged :: proc(seq: u64, scope: u32, author: string, key: [32]byte, ahead := u64(0)) -> ([]byte, zc.Id) {
	key := key
	body := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&body, seq)
	id: [16]byte
	zsp.put_u32(id[:], scope)
	zsp.put_u32(id[4:], u32(host.now_ms() / 1000))
	crypto.rand_bytes(id[8:])
	stamp: [16]byte
	zsp.put_u64(stamp[:], (host.now_ms() + ahead) << 16)
	crypto.rand_bytes(stamp[8:])
	append(&body, 3)
	append(&body, ..id[:])
	append(&body, 16)
	append(&body, ..stamp[:])
	zsp.write_bytes(&body, transmute([]byte)author)
	place: [24]byte
	h := zsp.sha256(key[:], transmute([]byte)string("forged"))
	zsp.put_u32(place[:], scope)
	copy(place[4:], h[:12])
	zsp.put_u64(place[16:], 1)
	zsp.put_u64(stamp[:], (host.now_ms() + ahead) << 16 | 1)
	append(&body, 2 | 0x80, 1)
	append(&body, ..stamp[:])
	zsp.write_bytes(&body, place[:])
	framed := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&framed, u64(len(body) + 1))
	append(&framed, 7)
	append(&framed, ..body[:])
	return framed[:], id
}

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
