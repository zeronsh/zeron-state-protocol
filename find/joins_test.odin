#+build !js
package find

import "core:fmt"
import "core:testing"
import "../zsp"

// Joins nested through a row that every row refers to, itself among them: asked row by row, each level asks again of
// every referrer of the hub, and a question of 64 bytes took 32 s in one finder_run at depth 3, and one of 82 bytes,
// joins under an And with no costly leaf, 12.8 s (Claude reviewer 3's HIGH-A and HIGH-B). Found a part at a time, each
// join once, no turn does more than EVAL_STEP's work, but for one part of what the index says at once, and the answer
// is the one found all at once, set by set.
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
	// depth × [Back(Id 19 of scope 1, at least one), Ref(Id 19 to scope 1)], ending in `last`: under an And with the
	// hub's id, where `ids`.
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
		append(q, u8(Op.Not), u8(Op.Exists), u8(Kind.Bytes), 18, 0) // which no row has: what the index says alone
	}
	// The columns made first.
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
			// What it holds for, found all at once and set by set, as a check.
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
			// A turn's work is EVAL_STEP's, but for the one part of what the index says at once that may follow, which
			// is no more than the rows of the scope.
			testing.expectf(t, most <= EVAL_STEP + ROWS + 1, "depth %d, kind %d: %d work in one turn", depth, kind, most)
			fmt.printfln("depth %d, kind %d: %d turns, at most %d work in one", depth, kind, turns, most)
			// And the hub changed, which every row reaches: asked again, or found afresh, still within a turn's work.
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
