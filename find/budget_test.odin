#+build !js
package find

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "../zsp"

// A question of what only rows' cells can say, as a Has of a long text is, asked of all the rows of a scope, is found a
// few rows a turn: no turn asks more than EVAL_STEP's worth of them, however many rows there are and however much the
// question asks, and it is answered all the same, as it would have been at once. One asking more than MAX_SCANS such
// is refused. Before, one call of finder_run asked every row of an Or of k of them k times over: 16.8 s at 10,000 rows
// and k = 1000, from one message, and nothing else on the node ran meanwhile.
@(test)
a_question_of_every_rows_cells_is_found_a_few_rows_a_turn :: proc(t: ^testing.T) {
	for rows in ([]int{1000, #config(ZSP_FIND_BUDGET_ROWS, 10_000)}) {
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
		// Each row one text, longer than a key: what it holds past its first 16 bytes only its cells say.
		want := 0
		for i in 0 ..< rows {
			text := fmt.tprintf("a text longer than a key, %c%c%d", 'a' + rune(i % 26), 'a' + rune(i / 26 % 26), i)
			want += 1 if strings.contains(text, ", aa") || strings.contains(text, ", ba") else 0 // as asked below
			id := zsp.node_id(&w.node, 1)
			place := make([]byte, 24, context.temp_allocator) // in a list, as a row of a scope is
			l := list_of(1, 0)
			zsp.put_u64(place, l[0])
			zsp.put_u64(place[8:], l[1])
			zsp.put_u64(place[16:], u64(i))
			testing.expect(t, zsp.node_write(&w.node, {
				{row = id, slot = 1, kind = .Place, stamp = zsp.node_stamp(&w.node), body = place},
				{row = id, slot = 16, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)text},
			}))
		}
		// An Or of k Has of slot 16, with a limit of 10: k = MAX_SCANS, the most there may be.
		ask :: proc(k: int, last: u8) -> []byte {
			q := make([dynamic]byte, context.temp_allocator)
			zsp.write_varint(&q, 1)
			append(&q, u8(Op.Or))
			zsp.write_varint(&q, u64(k))
			for i in 0 ..< k {
				append(&q, u8(Op.Has), u8(Kind.Bytes), 16, 0)
				needle := fmt.tprintf(", %c%c", 'a' + rune(i % 2), rune(last) if i >= 2 else 'a') // ", aa", ", ba", and none
				zsp.write_bytes(&q, transmute([]byte)needle)
			}
			append(&q, 0, 0, 0)
			zsp.write_varint(&q, 10)
			append(&q, 0)
			return q[:]
		}
		// The column made first, by a question of one.
		client_ask(t, &c, 1, ask(1, 'a'))
		for !finder_run(&f, 1 << 16) {
		}
		client_hear(t, &c)
		client_ask(t, &c, 2, ask(MAX_SCANS, '!'))
		most, turns, slowest := 0, 0, time.Duration(0)
		for {
			before := f.asked
			start := time.tick_now()
			done := finder_run(&f, 1 << 16)
			slowest = max(slowest, time.tick_since(start))
			most = max(most, f.asked - before)
			turns += 1
			client_hear(t, &c)
			if done || turns > 100_000 {
				break
			}
		}
		testing.expectf(t, most <= EVAL_STEP / (1 + MAX_SCANS) + 1, "%d rows: %d rows asked in one turn, of at most %d", rows, most, EVAL_STEP / (1 + MAX_SCANS) + 1)
		testing.expectf(t, turns >= rows / (EVAL_STEP / (1 + MAX_SCANS) + 1), "%d rows: found in %d turns", rows, turns)
		a := c.answers[2]
		testing.expectf(t, a.flags & 4 == 0 && a.total == want, "%d rows: answered %d (flags %x), not %d", rows, a.total, a.flags, want)
		fmt.printfln("%d rows: %d turns, the slowest %v", rows, turns, slowest)
		// Two asked at once each have their turns: neither waits for the other to be found whole.
		client_ask(t, &c, 4, ask(MAX_SCANS, '%'))
		client_ask(t, &c, 5, ask(MAX_SCANS, '&'))
		finder_run(&f, 1 << 16)
		finder_run(&f, 1 << 16)
		begun := 0
		for l in f.live {
			if l.id == 4 || l.id == 5 {
				begun += 1 if l.job != nil && l.job.asked > 0 else 0
			}
		}
		testing.expectf(t, begun == 2, "%d rows: of two questions asked at once, %d were begun on in two turns", rows, begun)
		for !finder_run(&f, 1 << 16) {
		}
		client_hear(t, &c)
		testing.expectf(t, c.answers[4].total == want && c.answers[5].total == want, "%d rows: answered %d and %d, not %d", rows, c.answers[4].total, c.answers[5].total, want)
		// One more such, and it is refused.
		client_ask(t, &c, 3, ask(MAX_SCANS + 1, '?'))
		finder_run(&f, 1 << 16)
		client_hear(t, &c)
		testing.expectf(t, c.answers[3].flags & 4 != 0, "%d rows: an Or of %d Has, more than MAX_SCANS, is not refused (flags %x)", rows, MAX_SCANS + 1, c.answers[3].flags)
	}
}

// Each child of an And or Or is folded into its parent's running accumulator as soon as it is found, so Eval holds
// about one Set per level of the question rather than one per part (before: Or(Has, Exists x 4094) held 4095 sets).
@(test)
eval_holds_one_set_per_level :: proc(t: ^testing.T) {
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
		text := fmt.tprintf("a text longer than a key, row %d%s", i, ", zz" if i % 10 == 0 else "")
		testing.expect(t, zsp.node_write(&w.node, {
			{row = id, slot = 1, kind = .Place, stamp = zsp.node_stamp(&w.node), body = place},
			{row = id, slot = 16, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)text},
			{row = id, slot = 19, kind = .Value, stamp = zsp.node_stamp(&w.node), body = ref},
		}))
	}
	// Warm the scope and columns first.
	warm := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&warm, 1)
	append(&warm, u8(Op.And), 2, u8(Op.Exists), u8(Kind.Bytes), 16, 0, u8(Op.Exists), u8(Kind.Id), 19, 0, 0, 0, 0)
	zsp.write_varint(&warm, 1)
	append(&warm, 0)
	client_ask(t, &c, 1, warm[:])
	for !finder_run(&f, 1 << 16) {
	}
	client_hear(t, &c)

	run_eval :: proc(t: ^testing.T, f: ^Finder, src: []byte, name: string, max_sets: int) {
		arena: Arena
		defer arena_destroy(&arena)
		q, ok := query_parse(src, arena_allocator(&arena))
		testing.expectf(t, ok, "%s: query_parse failed", name)
		if !ok {
			return
		}
		query_prepare(&f.x, &q)
		query_uses(&q, 1)
		defer query_uses(&q, -1)
		for !index_step(&f.x, 1 << 16) {
		}
		s := index_scope(&f.x, q.scope)
		e: Eval
		eval_begin(&e, s, &q.where_)
		defer eval_destroy(&e)
		peak, asked := 0, 0
		for {
			work := 64
			done := eval_step(&e, &work, &asked)
			peak = max(peak, len(e.done))
			if done {
				break
			}
		}
		want := pred_rows(s, &q.where_)
		defer set_destroy(&want)
		got := &e.done[&q.where_]
		testing.expectf(t, got.count == want.count, "%s: eval gave %d rows, pred_rows gave %d", name, got.count, want.count)
		it := set_iterator(&want)
		for row in set_next(&it) {
			testing.expectf(t, set_has(got, row), "%s: missing row %d", name, row)
		}
		testing.expectf(t, peak <= max_sets, "%s: held %d sets in e.done at once, want <= %d", name, peak, max_sets)
	}

	// 1) The exact repro shape: Or(Has(", zz"), Exists(slot 16) x 4094) — 4096 preds total, depth 2.
	{
		q := make([dynamic]byte, context.temp_allocator)
		zsp.write_varint(&q, 1)
		append(&q, u8(Op.Or))
		zsp.write_varint(&q, 4095)
		append(&q, u8(Op.Has), u8(Kind.Bytes), 16, 0)
		zsp.write_bytes(&q, transmute([]byte)string(", zz"))
		for _ in 0 ..< 4094 {
			append(&q, u8(Op.Exists), u8(Kind.Bytes), 16, 0)
		}
		append(&q, 0, 0, 0)
		zsp.write_varint(&q, 10)
		append(&q, 0)
		run_eval(t, &f, q[:], "Or(Has, Exists x 4094)", 2)
	}

	// 2) And(Has(", zz"), Exists(slot 16) x 200) — depth 2.
	{
		q := make([dynamic]byte, context.temp_allocator)
		zsp.write_varint(&q, 1)
		append(&q, u8(Op.And))
		zsp.write_varint(&q, 201)
		append(&q, u8(Op.Has), u8(Kind.Bytes), 16, 0)
		zsp.write_bytes(&q, transmute([]byte)string(", zz"))
		for _ in 0 ..< 200 {
			append(&q, u8(Op.Exists), u8(Kind.Bytes), 16, 0)
		}
		append(&q, 0, 0, 0)
		zsp.write_varint(&q, 10)
		append(&q, 0)
		run_eval(t, &f, q[:], "And(Has, Exists x 200)", 2)
	}

	// 3) Nested multi-level tree with wide Or/And, Not, Ref, Back, and costly leaf.
	{
		q := make([dynamic]byte, context.temp_allocator)
		zsp.write_varint(&q, 1)
		append(&q, u8(Op.Or))
		zsp.write_varint(&q, 21)
		for _ in 0 ..< 20 {
			append(&q, u8(Op.Exists), u8(Kind.Bytes), 18, 0) // empty
		}
		append(&q, u8(Op.And))
		zsp.write_varint(&q, 21)
		for _ in 0 ..< 20 {
			append(&q, u8(Op.Exists), u8(Kind.Bytes), 16, 0)
		}
		append(&q, u8(Op.Not), u8(Op.Back), u8(Kind.Id), 19, 0)
		zsp.write_varint(&q, 1)
		zsp.write_varint(&q, 1)
		zsp.write_varint(&q, 1 << 40)
		append(&q, u8(Op.Ref), u8(Kind.Id), 19, 0)
		zsp.write_varint(&q, 1)
		append(&q, u8(Op.Has), u8(Kind.Bytes), 16, 0)
		zsp.write_bytes(&q, transmute([]byte)string(", zz"))
		append(&q, 0, 0, 0)
		zsp.write_varint(&q, 10)
		append(&q, 0)
		run_eval(t, &f, q[:], "nested Or/And/Not/Back/Ref/Has", 6)
	}

	// 4) Costly leaf directly at root.
	{
		q := make([dynamic]byte, context.temp_allocator)
		zsp.write_varint(&q, 1)
		append(&q, u8(Op.Has), u8(Kind.Bytes), 16, 0)
		zsp.write_bytes(&q, transmute([]byte)string(", zz"))
		append(&q, 0, 0, 0)
		zsp.write_varint(&q, 10)
		append(&q, 0)
		run_eval(t, &f, q[:], "root Has", 1)
	}
}

