package find

import "base:runtime"

// A question found a little at a time, each turn doing no more than the work it is given: every part of it found once,
// as the rows it holds for, each after the parts it is made of, and each a few entries or rows at a time where it has
// many to go over. So a join is found once, of all the rows it joins, never asked again row by row of each row that
// reaches it, which through a row that many refer to, joined again and again, grows as the referrers to the power of
// the depth; and a leaf only rows' cells can say (leaf_unkeyed) is asked once of each row of its scope, with the others
// of that scope, each row's cells read once.
@(private)
Eval :: struct {
	order:  [dynamic]Eval_Node, // every part, each after those it is made of
	at:     int, // the next to be found
	done:   map[^Pred]Set, // each found, exactly
	costly: [dynamic]Eval_Costly, // leaves only rows' cells can say, by scope: found first
	// The part under way, as far as it has got.
	part:   Set,
	begun:  bool,
	it:     Set_Iterator, // over what a join is of
	key:    Key, // where a walk of a column goes on from
	sub:    u32,
	walked: bool, // something of it has been walked
	count:  u64, // referrers of key, so far
	each:   bool, // a Ref walked from each row it is of, rather than over all
}

@(private)
Eval_Node :: struct {
	p:      ^Pred,
	s:      ^Scope,
	parent: ^Pred, // nil for root
}

@(private)
Eval_Costly :: struct {
	s:       ^Scope,
	leaves:  [dynamic]^Pred,
	parents: [dynamic]^Pred,
	found:   [dynamic]Set,
	it:      Set_Iterator, // over s.all
	begun:   bool,
	scanned: bool,
	folded:  int,
}

// Whether a predicate is to be found a little at a time: one with a leaf only rows' cells can say, or a join.
@(private)
pred_hard :: proc(p: ^Pred) -> bool {
	if (p.held != nil && leaf_unkeyed(p)) || p.op == .Ref || p.op == .Back {
		return true
	}
	for &k in p.kids {
		if pred_hard(&k) {
			return true
		}
	}
	return false
}

@(private)
eval_begin :: proc(e: ^Eval, s: ^Scope, p: ^Pred) {
	walk :: proc(e: ^Eval, s: ^Scope, p, parent: ^Pred) {
		inner := s
		if p.op == .Ref || p.op == .Back {
			inner = index_scope(s.x, p.scope)
		}
		for &k in p.kids {
			walk(e, inner, &k, p)
		}
		if p.held != nil && leaf_unkeyed(p) {
			for &c in e.costly {
				if c.s == s {
					append(&c.leaves, p)
					append(&c.parents, parent)
					append(&c.found, Set{})
					return
				}
			}
			c := Eval_Costly{s = s}
			append(&c.leaves, p)
			append(&c.parents, parent)
			append(&c.found, Set{})
			append(&e.costly, c)
			return
		}
		append(&e.order, Eval_Node{p, s, parent})
	}
	walk(e, s, p, nil)
}

@(private)
eval_destroy :: proc(e: ^Eval) {
	for _, &set in e.done {
		set_destroy(&set)
	}
	delete(e.done)
	for &c in e.costly {
		for &set in c.found {
			set_destroy(&set)
		}
		delete(c.found)
		delete(c.parents)
		delete(c.leaves)
	}
	delete(e.costly)
	delete(e.order)
	set_destroy(&e.part)
	e^ = {}
}

// Folds a finished part into its And/Or parent's running accumulator so at most one Set per open level is held;
// unary parents (Not/Ref/Back) and the root keep the part directly under `p`.
@(private)
eval_fold :: proc(e: ^Eval, p, parent: ^Pred, part: Set, work: ^int) {
	part := part
	if parent != nil && (parent.op == .And || parent.op == .Or) {
		if acc, ok := &e.done[parent]; ok {
			if parent.op == .And {
				before := acc.count
				set_and(acc, &part)
				work^ -= 1 + before / 64
			} else {
				set_or(acc, &part)
				work^ -= 1 + acc.count / 64
			}
			set_destroy(&part)
		} else {
			e.done[parent] = part
			work^ -= 1
		}
		return
	}
	e.done[p] = part
}

// Some more of it, as far as `work` lets it go. True once it is all found: the rows the whole holds for, then, are
// e.done[p], p the whole.
@(private)
eval_step :: proc(e: ^Eval, work: ^int, asked: ^int) -> bool {
	// The leaves only rows' cells say, each row of their scope asked of them all at once.
	for &c in e.costly {
		if len(c.leaves) == 0 {
			continue
		}
		if !c.begun {
			c.it = set_iterator(&c.s.all)
			c.begun = true
		}
		if !c.scanned {
			for {
				if work^ <= 0 {
					return false
				}
				runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
				row := set_next(&c.it) or_break
				work^ -= 1 + len(c.leaves)
				asked^ += 1
				r: Row
				h := Holds{work = -1}
				for leaf, i in c.leaves {
					if row_holds(c.s, leaf, row, &r, &h) {
						set_add(&c.found[i], row)
					}
				}
			}
			c.scanned = true
		}
		for c.folded < len(c.leaves) {
			if work^ <= 0 {
				return false
			}
			eval_fold(e, c.leaves[c.folded], c.parents[c.folded], c.found[c.folded], work)
			c.found[c.folded] = {}
			c.folded += 1
		}
		clear(&c.leaves)
		clear(&c.parents)
		clear(&c.found)
		c.folded = 0
	}
	for ; e.at < len(e.order); e.at += 1 {
		n := e.order[e.at]
		if !eval_part(e, n, work) {
			return false
		}
		if n.p.op == .Not || n.p.op == .Ref || n.p.op == .Back {
			// Each unary part consumes its single child, which is needed no more.
			if set, ok := &e.done[&n.p.kids[0]]; ok {
				set_destroy(set)
				delete_key(&e.done, &n.p.kids[0])
			}
		}
		eval_fold(e, n.p, n.parent, e.part, work)
		e^ = {order = e.order, at = e.at, done = e.done, costly = e.costly}
	}
	return true
}

// One part, as far as `work` lets it go: into e.part, true once it is all there.
@(private)
eval_part :: proc(e: ^Eval, n: Eval_Node, work: ^int) -> bool {
	s, p, x := n.s, n.p, n.s.x
	if work^ <= 0 {
		return false
	}
	#partial switch p.op {
	case .And:
		if len(p.kids) == 0 {
			e.part = set_clone(&s.all)
			work^ -= 1 + e.part.count / 64
		} else {
			e.part = e.done[p]
			delete_key(&e.done, p)
			work^ -= 1
		}
	case .Or:
		if len(p.kids) > 0 {
			e.part = e.done[p]
			delete_key(&e.done, p)
		}
		work^ -= 1
	case .Not:
		e.part = set_clone(&s.all)
		set_and_not(&e.part, &e.done[&p.kids[0]])
		work^ -= 1 + e.part.count / 64
	case .Ref:
		// Those that refer to a row the inner part holds for: walked from each of those, where they are few, or over
		// all that is referred to, a few entries a turn either way.
		other := index_scope(x, p.scope)
		some := &e.done[&p.kids[0]]
		if !e.begun {
			e.begun = true
			e.each = some.count * ASK_COST < tree_total(x, p.held.by_key).count
			if e.each {
				e.it = set_iterator(some)
			}
		}
		if e.each {
			for {
				if work^ <= 0 {
					return false
				}
				row := set_next(&e.it) or_break
				id, _ := row_id(other, row)
				key := Key{id[0], id[1]}
				was := e.part.count
				tree_subs(x, p.held.by_key, key, key, &e.part, through = true)
				work^ -= 1 + (e.part.count - was)
			}
			return true
		}
		c := cursor_make(x, p.held.by_key, context.allocator)
		defer cursor_destroy(&c)
		cursor_seek(&c, e.key, e.sub)
		last: Key
		holds, known := false, false
		for entry in cursor_next(&c) {
			if e.walked && entry.key == e.key && entry.sub <= e.sub {
				continue // walked already
			}
			if work^ <= 0 {
				return false
			}
			work^ -= 1
			if !known || entry.key != last {
				last, known = entry.key, true
				row, ok := row_number(other, {entry.key.hi, entry.key.lo})
				holds = ok && set_has(some, row)
			}
			if holds {
				set_add(&e.part, entry.sub)
			}
			e.key, e.sub, e.walked = entry.key, entry.sub, true
		}
	case .Back:
		// The rows referred to by between min and max of those the inner part holds for: all that refer to a row of
		// this scope walked once, a few a turn.
		some := &e.done[&p.kids[0]]
		if !e.begun {
			e.begun = true
			e.key = {u64(s.id) << 32, 0}
			if p.min == 0 {
				e.part = set_clone(&s.all)
			}
		}
		settle :: proc(s: ^Scope, p: ^Pred, out: ^Set, key: Key, count: u64) {
			if count == 0 {
				return
			}
			if row, ok := row_number(s, {key.hi, key.lo}); ok {
				if count >= p.min && count <= p.max {
					set_add(out, row)
				} else {
					set_remove(out, row)
				}
			}
		}
		c := cursor_make(x, p.held.by_key, context.allocator)
		defer cursor_destroy(&c)
		cursor_seek(&c, e.key, e.sub)
		for entry in cursor_next(&c) {
			if e.walked && entry.key == e.key && entry.sub <= e.sub {
				continue // walked already
			}
			if entry.key.hi >> 32 != u64(s.id) {
				break
			}
			if work^ <= 0 {
				return false
			}
			work^ -= 1
			if e.walked && entry.key != e.key {
				settle(s, p, &e.part, e.key, e.count)
				e.count = 0
			}
			e.count += 1 if set_has(some, entry.sub) else 0
			e.key, e.sub, e.walked = entry.key, entry.sub, true
		}
		if e.walked {
			settle(s, p, &e.part, e.key, e.count)
		}
	case:
		// What the index says at once, at the cost of what it comes to: a leaf, a word, a list, ids, or all.
		e.part = pred_rows(s, p)
		work^ -= 1 + e.part.count
	}
	return true
}
