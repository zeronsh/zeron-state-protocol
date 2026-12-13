package asleep

import "core:sync"
import "core:thread"
import "core:time"

Look :: struct {
	began, ended: time.Time,
	asleep:       bool,
}

Watch :: struct {
	loop:    Thread_Of,
	over:    bool,
	mutex:   sync.Mutex,
	looks:   [dynamic]Look,
	tries:   int,
	unsaid:  int,
	slowest: time.Duration,
	looker:  ^thread.Thread,
}

watch_begin :: proc(w: ^Watch) {
	w.loop = this_thread()
	w.looks = make([dynamic]Look, 0, 4096)
	w.looker = thread.create_and_start_with_poly_data(w, proc(w: ^Watch) {
		look_first()
		n := nap_begin()
		defer nap_end(&n)
		for !sync.atomic_load(&w.over) {
			nap(&n, LOOK_EVERY)
			began := time.now()
			is_asleep, said := thread_asleep(w.loop)
			ended := time.now()
			sync.mutex_lock(&w.mutex)
			w.tries += 1
			w.slowest = max(w.slowest, time.diff(began, ended))
			if said {
				append(&w.looks, Look{began, ended, is_asleep})
			} else {
				w.unsaid += 1
			}
			sync.mutex_unlock(&w.mutex)
		}
	}, init_context = context)
}

watch_end :: proc(w: ^Watch) {
	if w.looker == nil {
		return
	}
	sync.atomic_store(&w.over, true)
	thread.join(w.looker)
	thread.destroy(w.looker)
	w.looker = nil
}

watch_destroy :: proc(w: ^Watch) {
	watch_end(w)
	delete(w.looks)
}

Seen :: struct {
	looks, asleep: int,
	first_asleep:  time.Time,
}

seen_within :: proc(w: ^Watch, from, to: time.Time) -> (s: Seen) {
	lo, hi := 0, len(w.looks)
	for lo < hi {
		mid := (lo + hi) / 2
		if time.diff(from, w.looks[mid].began) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for i := lo; i < len(w.looks) && time.diff(w.looks[i].ended, to) >= 0; i += 1 {
		s.looks += 1
		if w.looks[i].asleep {
			if s.asleep == 0 {
				s.first_asleep = w.looks[i].began
			}
			s.asleep += 1
		}
	}
	return
}
