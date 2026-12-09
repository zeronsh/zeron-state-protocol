package host

@(require) import "core:fmt"
@(require) import "core:strings"
import "core:time"
@(require) import "pkg:github.com/zeronsh/odinlibs/nbio"

TICKS :: #config(ZSP_TICKS, false)
TICK_LONG :: time.Duration(#config(ZSP_TICK_LONG_US, 2000)) * time.Microsecond
TICK_WORST :: 24
TICK_ROSTERS :: 256

Tick_Phase :: enum u8 {
	Events,
	Free,
	Sync,
	Dialers,
	Links,
	Retain,
	Found,
	Relayed,
	Links_Flush,
	Relayed_Flush,
	Streams,
	Spaces,
	Store_Flush,
}

Tick_Disk :: enum u8 {
	Log_Sync,
	Roll_Sync,
	Page_Sync,
	Log_Write,
	Page_Write,
	Log_Sync_Start,
	Page_Sync_Start,
	Dir_Sync,
	Keys_Save,
	Roster_Save,
}

Tick_Record :: struct {
	took:   time.Duration,
	at:     time.Duration,
	phases: [Tick_Phase]time.Duration,
	disk:   [Tick_Disk]time.Duration,
	asked:  [Tick_Disk]u32,
	roster: bool,
}

Ticks :: struct {
	first, mark: time.Tick,
	began:       bool,
	cur:         Tick_Record,
	count:       u64,
	busy:        time.Duration,
	long:        [4]u64,
	long_time:   [Tick_Phase]time.Duration,
	long_disk:   [Tick_Disk]time.Duration,
	disk:        [Tick_Disk]time.Duration,
	asked:       [Tick_Disk]u64,
	longest:     [Tick_Disk]time.Duration,
	worst:       [TICK_WORST]Tick_Record,
	worst_n:     int,
	rosters:     u64,
	roster_busy: time.Duration,
	roster_most: time.Duration,
	roster_long: [4]u64,
	roster_each: [TICK_ROSTERS][2]time.Duration,
}

@(private, thread_local)
ticks: Ticks

@(private)
ticks_woke :: #force_inline proc() {
	when TICKS {
		now := tick_now()
		if !ticks.began {
			ticks.began, ticks.first = true, now
		}
		ticks.cur.phases[.Events] = max(time.since(nbio.now()), 0)
		ticks.mark = now
	}
}

@(private)
ticks_mark :: #force_inline proc(phase: Tick_Phase) {
	when TICKS {
		now := tick_now()
		ticks.cur.phases[phase] += time.tick_diff(ticks.mark, now)
		ticks.mark = now
	}
}

@(private)
ticks_roster :: #force_inline proc() {
	when TICKS {
		ticks.cur.roster = true
	}
}

@(private)
ticks_end :: proc() {
	when TICKS {
		if !ticks.began {
			return
		}
		defer ticks.cur = {}
		r := &ticks.cur
		for d in r.phases {
			r.took += d
		}
		r.at = time.tick_diff(ticks.first, ticks.mark)
		ticks.count += 1
		ticks.busy += r.took
		if r.roster {
			ticks.rosters += 1
			ticks.roster_busy += r.took
			ticks.roster_most = max(ticks.roster_most, r.took)
			if ticks.rosters <= TICK_ROSTERS {
				ticks.roster_each[ticks.rosters - 1] = {r.at, r.took}
			}
			for limit, i in ([4]time.Duration{2, 5, 10, 20}) {
				if r.took > limit * time.Millisecond {
					ticks.roster_long[i] += 1
				}
			}
		}
		if r.took <= TICK_LONG {
			return
		}
		for limit, i in ([4]time.Duration{2, 5, 10, 20}) {
			if r.took > limit * time.Millisecond {
				ticks.long[i] += 1
			}
		}
		for d, p in r.phases {
			ticks.long_time[p] += d
		}
		for d, k in r.disk {
			ticks.long_disk[k] += d
		}
		at := ticks.worst_n
		for at > 0 && ticks.worst[at - 1].took < r.took {
			at -= 1
		}
		if at < TICK_WORST {
			copy(ticks.worst[at + 1:], ticks.worst[at:TICK_WORST - 1])
			ticks.worst[at] = r^
			ticks.worst_n = min(ticks.worst_n + 1, TICK_WORST)
		}
	}
}

@(private)
ticks_disk :: #force_inline proc(kind: Tick_Disk, since: time.Tick) {
	when TICKS {
		d := tick_since(since)
		ticks.cur.disk[kind] += d
		ticks.cur.asked[kind] += 1
		ticks.disk[kind] += d
		ticks.asked[kind] += 1
		ticks.longest[kind] = max(ticks.longest[kind], d)
	}
}

@(private)
ticks_now :: #force_inline proc() -> (t: time.Tick) {
	when TICKS {
		t = tick_now()
	}
	return
}

host_ticks_json :: proc(allocator := context.allocator) -> string {
	when !TICKS {
		return ""
	} else {
		ms :: proc(d: time.Duration) -> f64 {return f64(d) / f64(time.Millisecond)}
		b := strings.builder_make(allocator)
		fmt.sbprintf(&b, `{{"ticks":%d,"busy_ms":%.3f,"long":[%d,%d,%d,%d],"span_ms":%.3f`, ticks.count, ms(ticks.busy), ticks.long[0], ticks.long[1], ticks.long[2], ticks.long[3], ms(time.tick_diff(ticks.first, ticks.mark)))
		phases :: proc(b: ^strings.Builder, name: string, of: [Tick_Phase]time.Duration) {
			fmt.sbprintf(b, `,"%s":{{`, name)
			first := true
			for d, p in of {
				if d > 0 {
					fmt.sbprintf(b, `%s"%v":%.3f`, "" if first else ",", p, ms(d))
					first = false
				}
			}
			strings.write_byte(b, '}')
		}
		disks :: proc(b: ^strings.Builder, name: string, of: [Tick_Disk]time.Duration) {
			fmt.sbprintf(b, `,"%s":{{`, name)
			first := true
			for d, k in of {
				if d > 0 {
					fmt.sbprintf(b, `%s"%v":%.3f`, "" if first else ",", k, ms(d))
					first = false
				}
			}
			strings.write_byte(b, '}')
		}
		phases(&b, "long_phases", ticks.long_time)
		disks(&b, "long_disk", ticks.long_disk)
		disks(&b, "disk", ticks.disk)
		disks(&b, "longest_ask", ticks.longest)
		fmt.sbprintf(&b, `,"rosters":{{"ticks":%d,"busy_ms":%.3f,"most_ms":%.3f,"long":[%d,%d,%d,%d],"each":[`, ticks.rosters, ms(ticks.roster_busy), ms(ticks.roster_most), ticks.roster_long[0], ticks.roster_long[1], ticks.roster_long[2], ticks.roster_long[3])
		for e, i in ticks.roster_each[:min(ticks.rosters, TICK_ROSTERS)] {
			fmt.sbprintf(&b, `%s[%.3f,%.3f]`, "" if i == 0 else ",", time.duration_seconds(e[0]), ms(e[1]))
		}
		strings.write_string(&b, "]}")
		fmt.sbprintf(&b, `,"asked":{{`)
		for n, k in ticks.asked {
			fmt.sbprintf(&b, `%s"%v":%d`, "" if k == min(Tick_Disk) else ",", k, n)
		}
		strings.write_string(&b, `},"worst":[`)
		for &r, i in ticks.worst[:ticks.worst_n] {
			fmt.sbprintf(&b, `%s{{"ms":%.3f,"at_s":%.3f,"roster":%v`, "" if i == 0 else ",", ms(r.took), time.duration_seconds(r.at), r.roster)
			phases(&b, "phases", r.phases)
			disks(&b, "disk", r.disk)
			strings.write_byte(&b, '}')
		}
		strings.write_string(&b, "]}")
		return strings.to_string(b)
	}
}
