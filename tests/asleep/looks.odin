package asleep

import "core:fmt"
import "core:log"
import "core:sync"
import "core:thread"
import "core:time"

Looks :: struct {
	loop:     Thread_Of,
	since:    time.Tick,
	after:    time.Duration,
	waited:   time.Duration,
	awaited:  bool,
	round:    int,
	over:     bool,
	looks:    int,
	asleep:   int,
	unsaid:   int,
	first_at: time.Duration,
	napping:  i64,
	held:     time.Duration,
	looking:  i64,
	slowest:  time.Duration,
	looker:   ^thread.Thread,
}

LOOK_EVERY :: time.Millisecond

looks_begin :: proc(lk: ^Looks) {
	lk.loop = this_thread()
	lk.looker = thread.create_and_start_with_poly_data(lk, proc(lk: ^Looks) {
		look_first()
		n := nap_begin()
		defer nap_end(&n)
		for !sync.atomic_load(&lk.over) {
			napped := time.tick_now()
			round_napped := sync.atomic_load(&lk.round)
			sync.atomic_store(&lk.napping, napped._nsec)
			nap(&n, LOOK_EVERY)
			sync.atomic_store(&lk.napping, 0)
			round := sync.atomic_load(&lk.round)
			if !sync.atomic_load(&lk.awaited) {
				continue
			}
			if round == round_napped {
				sync.atomic_store(&lk.held, max(sync.atomic_load(&lk.held), overran(lk, napped, time.tick_now())))
			}
			if time.tick_since(time.Tick{sync.atomic_load(&lk.since._nsec)}) < sync.atomic_load(&lk.after) {
				continue
			}
			asked := time.tick_now()
			sync.atomic_store(&lk.looking, asked._nsec)
			is_asleep, said := thread_asleep(lk.loop)
			sync.atomic_store(&lk.looking, 0)
			if !sync.atomic_load(&lk.awaited) || sync.atomic_load(&lk.round) != round {
				continue
			}
			sync.atomic_store(&lk.slowest, max(sync.atomic_load(&lk.slowest), time.tick_since(asked)))
			if !said {
				sync.atomic_add(&lk.unsaid, 1)
				continue
			}
			sync.atomic_add(&lk.looks, 1)
			if is_asleep && sync.atomic_add(&lk.asleep, 1) == 0 {
				sync.atomic_store(&lk.first_at, time.tick_since(time.Tick{sync.atomic_load(&lk.since._nsec)}))
			}
		}
	}, init_context = context, priority = BEGUN_RAISED)
}

@(private = "file")
overran :: proc(lk: ^Looks, napped, now: time.Tick) -> time.Duration {
	from := time.tick_add(napped, LOOK_EVERY)
	if due := time.tick_add(time.Tick{sync.atomic_load(&lk.since._nsec)}, sync.atomic_load(&lk.after)); time.tick_diff(from, due) > 0 {
		from = due
	}
	return max(time.tick_diff(from, now), 0)
}

looks_end :: proc(lk: ^Looks) {
	if lk.looker == nil {
		return
	}
	sync.atomic_store(&lk.over, true)
	thread.join(lk.looker)
	thread.destroy(lk.looker)
	lk.looker = nil
}

awaiting :: proc(lk: ^Looks, after: time.Duration = 0) {
	sync.atomic_store(&lk.awaited, false)
	sync.atomic_add(&lk.round, 1)
	sync.atomic_store(&lk.looks, 0)
	sync.atomic_store(&lk.asleep, 0)
	sync.atomic_store(&lk.unsaid, 0)
	sync.atomic_store(&lk.held, 0)
	sync.atomic_store(&lk.slowest, 0)
	sync.atomic_store(&lk.after, after)
	waited, _ := waited_for_a_core(lk.loop)
	sync.atomic_store(&lk.waited, waited)
	sync.atomic_store(&lk.since._nsec, time.tick_now()._nsec)
	sync.atomic_store(&lk.awaited, true)
}

Had :: struct {
	took, waited: time.Duration,
	counted:      bool,
	looks, slept: int,
	unsaid:       int,
	first_at:     time.Duration,
	held:         time.Duration,
	looking:      time.Duration,
	slowest:      time.Duration,
}

awaited :: proc(lk: ^Looks) -> (h: Had) {
	since := time.Tick{sync.atomic_load(&lk.since._nsec)}
	h.took = time.tick_since(since)
	sync.atomic_store(&lk.awaited, false)
	h.held = sync.atomic_load(&lk.held)
	if napping := sync.atomic_load(&lk.napping); napping != 0 {
		h.held = max(h.held, overran(lk, time.Tick{napping}, time.tick_now()))
	}
	if looking := sync.atomic_load(&lk.looking); looking != 0 {
		h.looking = time.tick_since(time.Tick{looking})
	}
	h.slowest = sync.atomic_load(&lk.slowest)
	waited, counted := waited_for_a_core(lk.loop)
	h.waited, h.counted = waited - sync.atomic_load(&lk.waited), counted
	h.looks, h.slept, h.unsaid = sync.atomic_load(&lk.looks), sync.atomic_load(&lk.asleep), sync.atomic_load(&lk.unsaid)
	h.first_at = sync.atomic_load(&lk.first_at)
	return
}

within :: proc(h: Had, bound: time.Duration, what: string) -> (ok: bool, why: string) {
	if h.took < bound {
		return true, ""
	}
	if h.counted {
		if h.took - h.waited < bound {
			log.infof("%s in %v, past %v: the thread waited %v of it for a core", what, h.took, bound, h.waited)
			return true, ""
		}
		return false, fmt.tprintf("%s in %v, of which the thread waited %v for a core, and the rest, %v, ran or slept (asleep at %d of %d looks): past %v, waiting for what it should not, a wake that never came or something it was blocked on", what, h.took, h.waited, h.took - h.waited, h.slept, h.looks, bound)
	}
	when !ASKS {
		return false, fmt.tprintf("%s in %v, past %v: and nothing here can say whether the thread slept meanwhile", what, h.took, bound)
	}
	if h.slept > 0 {
		return false, fmt.tprintf("%s in %v, past %v: the thread was found asleep %v on, by %d of %d looks: waiting for what it should not, a wake that never came or something it was blocked on", what, h.took, bound, h.first_at, h.slept, h.looks)
	}
	if h.looks == 0 {
		if h.unsaid == 0 && h.took - h.held < bound {
			log.infof("%s in %v, past %v: the thread looking at it every %v, above it, was itself kept from running %v of it, as the machine kept the process", what, h.took, bound, LOOK_EVERY, h.held)
			return true, ""
		}
		return false, fmt.tprintf("%s in %v, past %v: and the system said nothing of the thread meanwhile (asked %d times, the thread asking kept from running %v at most, an ask under way for %v, the slowest answered in %v), to say whether it slept", what, h.took, bound, h.unsaid, h.held, h.looking, h.slowest)
	}
	log.infof("%s in %v, past %v: the thread was found awake by each of %d looks, woken and kept from a core", what, h.took, bound, h.looks)
	return true, ""
}

unexplained :: proc(h: Had, due: time.Duration) -> time.Duration {
	late := max(h.took - due, 0)
	if h.counted {
		return max(late - h.waited, 0)
	}
	when ASKS {
		if h.looks > 0 && h.slept == 0 {
			return 0
		}
		if h.looks == 0 && h.unsaid == 0 {
			return max(late - h.held, 0)
		}
	}
	return late
}

awaited_within :: proc(lk: ^Looks, bound: time.Duration, what: string) -> (ok: bool, why: string) {
	return within(awaited(lk), bound, what)
}
