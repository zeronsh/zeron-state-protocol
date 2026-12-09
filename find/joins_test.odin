#+build !js
package find

import "core:fmt"
import "core:testing"
import "../zsp"

@(test)
joins_through_a_hub_are_found_a_little_at_a_time :: proc(t: ^testing.T) {
	w: World
	world_make(t, &w)
	defer world_destroy(&w)
	f: Finder
	pages: Memory_Disk
	finder_open(&f, &w.node, memory_disk(&pages), w.secret)
	f.settled, f.pace = true, true
	c := client_open(&w, &f)
	defer {
		zsp.session_close(c.session)
		finder_close(&f)
		client_free(&c)
		memory_disk_destroy(&pages)
	}
	ROWS :: 200
	hub: zsp.Id
	for i in 0 ..< ROWS {
		id := zsp.node_id(&w.node, 1)
		if i == 0 {
			hub = id
		}
		place := make([]byte, 24, context.temp_allocator)
		l := list_of(1, 0)
		zsp.put_u64(place, l[0])
		zsp.put_u64(place[8:], l[1])
		zsp.put_u64(place[16:], u64(i))
		ref := make([]byte, 16, context.temp_allocator)
		zsp.put_u64(ref, hub[0])
		zsp.put_u64(ref[8:], hub[1])
		cells := make([dynamic]zsp.Cell, context.temp_allocator)
		append(&cells, zsp.Cell{row = id, slot = 1, kind = .Place, stamp = zsp.node_stamp(&w.node), body = place})
		append(&cells, zsp.Cell{row = id, slot = 19, kind = .Value, stamp = zsp.node_stamp(&w.node), body = ref})
		if i % 3 != 0 || i == 0 {
			text := fmt.tprintf("a text longer than a key, number %d%s", i, ", zz" if i % 7 == 0 else "")
			append(&cells, zsp.Cell{row = id, slot = 16, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)text})
		}
		testing.expect(t, zsp.node_write(&w.node, cells[:]))
	}
	ask :: proc(depth: int, ids: bool, hub: zsp.Id, last: proc(q: ^[dynamic]byte)) -> []byte {
		q := make([dynamic]byte, context.temp_allocator)
		zsp.write_varint(&q, 1)
		if ids {
			append(&q, u8(Op.And), 2, u8(Op.Ids))
			zsp.write_varint(&q, 1)
			zsp.write_u64(&q, hub[0])
			zsp.write_u64(&q, hub[1])
		}
		for _ in 0 ..< depth {
			append(&q, u8(Op.Back), u8(Kind.Id), 19, 0)
			zsp.write_varint(&q, 1)
			zsp.write_varint(&q, 1)
			zsp.write_varint(&q, 1 << 40)
			append(&q, u8(Op.Ref), u8(Kind.Id), 19, 0)
			zsp.write_varint(&q, 1)
		}
		last(&q)
		append(&q, 0, 0, 0)
		zsp.write_varint(&q, 10)
		append(&q, 0)
		return q[:]
	}
	has :: proc(q: ^[dynamic]byte) {
		append(q, u8(Op.Has), u8(Kind.Bytes), 16, 0)
		zsp.write_bytes(q, transmute([]byte)string(", zz"))
	}
	none :: proc(q: ^[dynamic]byte) {
		append(q, u8(Op.Not), u8(Op.Exists), u8(Kind.Bytes), 18, 0)
	}
	client_ask(t, &c, 1, ask(1, false, hub, has))
	for !finder_run(&f, 1 << 16) {
	}
	client_hear(t, &c)
	id := u64(1)
	for depth in 3 ..= 4 {
		for kind in 0 ..< 2 {
			id += 1
			q := ask(depth, kind == 1, hub, has if kind == 0 else none)
			client_ask(t, &c, id, q)
			most, turns := 0, 0
			for {
				before := f.worked
				done := finder_run(&f, 1 << 16)
				most = max(most, f.worked - before)
				turns += 1
				client_hear(t, &c)
				if done || turns > 10_000 {
					break
				}
			}
			l: ^Live
			for x in f.live {
				if x.id == id {
					l = x
				}
			}
			testing.expect(t, l != nil)
			if l == nil {
				continue
			}
			want := pred_rows(index_scope(&f.x, 1), &l.q.where_)
			defer set_destroy(&want)
			a := c.answers[id]
			testing.expectf(t, a.flags & 4 == 0 && a.total == want.count, "depth %d, kind %d: answered %d (flags %x), not %d", depth, kind, a.total, a.flags, want.count)
			testing.expectf(t, want.count > 0, "depth %d, kind %d: a question that holds for nothing shows little", depth, kind)
			testing.expectf(t, most <= EVAL_STEP + ROWS + 1, "depth %d, kind %d: %d work in one turn", depth, kind, most)
			fmt.printfln("depth %d, kind %d: %d turns, at most %d work in one", depth, kind, turns, most)
			text := fmt.tprintf("a text longer than a key, the hub, changed %d, zz", id)
			testing.expect(t, zsp.node_write(&w.node, {{row = hub, slot = 16, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)text}}))
			most, turns = 0, 0
			for {
				before := f.worked
				done := finder_run(&f, 1 << 16)
				most = max(most, f.worked - before)
				turns += 1
				client_hear(t, &c)
				if done || turns > 10_000 {
					break
				}
			}
			again := pred_rows(index_scope(&f.x, 1), &l.q.where_)
			defer set_destroy(&again)
			testing.expectf(t, c.answers[id].total == again.count, "depth %d, kind %d: answered %d once the hub changed, not %d", depth, kind, c.answers[id].total, again.count)
			testing.expectf(t, most <= EVAL_STEP + CHANGED_STEP + ROWS + 1, "depth %d, kind %d: %d work in one turn once the hub changed", depth, kind, most)
		}
	}
}

@(test)
changing_hub_is_brought_up_to_date :: proc(t: ^testing.T) {
	w: World
	world_make(t, &w)
	defer world_destroy(&w)
	f: Finder
	pages: Memory_Disk
	finder_open(&f, &w.node, memory_disk(&pages), w.secret)
	f.settled, f.pace = true, false
	c := client_open(&w, &f)
	defer {
		zsp.session_close(c.session)
		finder_close(&f)
		client_free(&c)
		memory_disk_destroy(&pages)
	}
	ROWS :: 1000
	hub: zsp.Id
	for i in 0 ..< ROWS {
		id := zsp.node_id(&w.node, 1)
		if i == 0 {
			hub = id
		}
		place := make([]byte, 24, context.temp_allocator)
		l := list_of(1, 0)
		zsp.put_u64(place, l[0])
		zsp.put_u64(place[8:], l[1])
		zsp.put_u64(place[16:], u64(i))
		ref := make([]byte, 16, context.temp_allocator)
		zsp.put_u64(ref, hub[0])
		zsp.put_u64(ref[8:], hub[1])
		text := fmt.tprintf("a text longer than a key, row %d", i)
		testing.expect(t, zsp.node_write(&w.node, {
			{row = id, slot = 1, kind = .Place, stamp = zsp.node_stamp(&w.node), body = place},
			{row = id, slot = 19, kind = .Value, stamp = zsp.node_stamp(&w.node), body = ref},
			{row = id, slot = 16, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)text},
		}))
	}
	q := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&q, 1)
	for _ in 0 ..< 3 {
		append(&q, u8(Op.Back), u8(Kind.Id), 19, 0)
		zsp.write_varint(&q, 1)
		zsp.write_varint(&q, 1)
		zsp.write_varint(&q, 1 << 40)
		append(&q, u8(Op.Ref), u8(Kind.Id), 19, 0)
		zsp.write_varint(&q, 1)
	}
	append(&q, u8(Op.Has), u8(Kind.Bytes), 16, 0)
	zsp.write_bytes(&q, transmute([]byte)string(", zz"))
	append(&q, 0, 0, 0)
	zsp.write_varint(&q, 10)
	append(&q, 0)

	client_ask(t, &c, 1, q[:])
	for !finder_run(&f, 1 << 16) {
	}
	client_hear(t, &c)
	testing.expectf(t, c.answers[1].total == 0, "initially answered %d, not 0", c.answers[1].total)

	hit := "a text longer than a key, hub now matches, zz"
	testing.expect(t, zsp.node_write(&w.node, {{row = hub, slot = 16, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)hit}}))
	most, turns := 0, 0
	for turns < 64 {
		other := fmt.tprintf("unrelated write %d", turns)
		testing.expect(t, zsp.node_write(&w.node, {{row = hub, slot = 17, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)other}}))
		before := f.worked
		finder_run(&f, 1 << 16)
		most = max(most, f.worked - before)
		client_hear(t, &c)
		turns += 1
		if c.answers[1].total == 1 {
			break
		}
	}
	testing.expectf(t, c.answers[1].total == 1, "unrelated writes on hub: answered %d after %d turns, not 1", c.answers[1].total, turns)
	testing.expectf(t, most <= EVAL_STEP + CHANGED_STEP + ROWS + 1, "unrelated writes on hub: %d work in one turn", most)
	worked_before := f.worked
	for i in 0 ..< 10 {
		other := fmt.tprintf("still unrelated %d", i)
		testing.expect(t, zsp.node_write(&w.node, {{row = hub, slot = 17, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)other}}))
		testing.expect(t, finder_run(&f, 1 << 16))
	}
	testing.expectf(t, f.worked == worked_before, "unused slot writes did %d work", f.worked - worked_before)

	turns = 0
	for turns < 64 {
		miss := fmt.tprintf("a text longer than a key, hub misses %d", turns)
		testing.expect(t, zsp.node_write(&w.node, {{row = hub, slot = 16, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)miss}}))
		finder_run(&f, 1 << 16)
		client_hear(t, &c)
		turns += 1
		if c.answers[1].total == 0 {
			break
		}
	}
	testing.expectf(t, c.answers[1].total == 0, "continuous relevant writes (miss): answered %d after %d turns, not 0", c.answers[1].total, turns)

	turns = 0
	for turns < 64 {
		again := fmt.tprintf("a text longer than a key, hub hits %d, zz", turns)
		testing.expect(t, zsp.node_write(&w.node, {{row = hub, slot = 16, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)again}}))
		finder_run(&f, 1 << 16)
		client_hear(t, &c)
		turns += 1
		if c.answers[1].total == 1 {
			break
		}
	}
	testing.expectf(t, c.answers[1].total == 1, "continuous relevant writes (hit): answered %d after %d turns, not 1", c.answers[1].total, turns)

	want := pred_rows(index_scope(&f.x, 1), &f.live[0].q.where_)
	defer set_destroy(&want)
	testing.expectf(t, c.answers[1].total == want.count, "answered %d, pred_rows says %d", c.answers[1].total, want.count)
}

@(test)
finished_job_carries_changed_rows_across_turns :: proc(t: ^testing.T) {
	w: World
	world_make(t, &w)
	defer world_destroy(&w)
	f: Finder
	pages: Memory_Disk
	finder_open(&f, &w.node, memory_disk(&pages), w.secret)
	f.settled, f.pace = true, false
	c := client_open(&w, &f)
	defer {
		zsp.session_close(c.session)
		finder_close(&f)
		client_free(&c)
		memory_disk_destroy(&pages)
	}
	ROWS :: 1000
	ids := make([]zsp.Id, ROWS, context.temp_allocator)
	for i in 0 ..< ROWS {
		id := zsp.node_id(&w.node, 1)
		ids[i] = id
		place := make([]byte, 24, context.temp_allocator)
		l := list_of(1, 0)
		zsp.put_u64(place, l[0])
		zsp.put_u64(place[8:], l[1])
		zsp.put_u64(place[16:], u64(i))
		text := fmt.tprintf("a text longer than a key, row %d", i)
		testing.expect(t, zsp.node_write(&w.node, {
			{row = id, slot = 1, kind = .Place, stamp = zsp.node_stamp(&w.node), body = place},
			{row = id, slot = 16, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)text},
		}))
	}
	q := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&q, 1)
	append(&q, u8(Op.Or))
	zsp.write_varint(&q, 16)
	for i in 0 ..< 16 {
		append(&q, u8(Op.Has), u8(Kind.Bytes), 16, 0)
		needle := fmt.tprintf(", z%c", 'a' + rune(i))
		zsp.write_bytes(&q, transmute([]byte)needle)
	}
	append(&q, 0, 0, 0)
	zsp.write_varint(&q, 10)
	append(&q, 0)

	warm := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&warm, 1)
	append(&warm, u8(Op.Exists), u8(Kind.Bytes), 16, 0, 0, 0, 0)
	zsp.write_varint(&warm, 1)
	append(&warm, 0)
	client_ask(t, &c, 1, warm[:])
	for !finder_run(&f, 1 << 16) {
	}
	client_hear(t, &c)

	asked_before := f.asked
	client_ask(t, &c, 2, q[:])
	testing.expect(t, !finder_run(&f, 1 << 16))
	for i in 0 ..< 200 {
		text := fmt.tprintf("a text longer than a key, edited %d%s", i, ", za" if i < 50 else "")
		testing.expect(t, zsp.node_write(&w.node, {{row = ids[i], slot = 16, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)text}}))
	}
	most, turns := 0, 0
	for {
		before := f.worked
		done := finder_run(&f, 1 << 16)
		most = max(most, f.worked - before)
		turns += 1
		client_hear(t, &c)
		if done || turns > 1000 {
			break
		}
	}
	testing.expectf(t, c.answers[2].total == 50, "answered %d, not 50", c.answers[2].total)
	testing.expectf(t, f.asked - asked_before == ROWS, "asked %d rows, expected %d (job was dropped)", f.asked - asked_before, ROWS)
	testing.expectf(t, most <= EVAL_STEP + CHANGED_STEP + ROWS + 1, "%d work in one turn", most)
}
