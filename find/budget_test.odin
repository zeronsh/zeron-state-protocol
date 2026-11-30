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
