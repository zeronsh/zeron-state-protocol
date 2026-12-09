package host

import "core:testing"
import "core:time"
import "../pipe"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../zsp"

@(test)
relayed_holds_back_for_its_own_backlog :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = false))
	echo_serve(&w.hosts[2])
	p: Pump
	testing.expect(t, pump_start(&p, &w, 8 << 20))
	testing.expect(t, world_run(&w, proc(w: ^World, p: rawptr) -> bool {return (^Pump)(p).got > 256 << 10}, &p))
	a := world_space(&w, 1)
	testing.expect_value(t, len(a.relayed), 1)
	l := a.relayed[0].link

	backlog := a.node.host.backlog
	a.node.host.backlog = proc(_: rawptr, _: ^zsp.Session) -> int {return 1 << 30}
	before := l.sent_base + u64(len(l.sent) - l.sent_head)
	world_run(&w, proc(_: ^World, _: rawptr) -> bool {return false}, nil, 300 * time.Millisecond)
	numbered := l.sent_base + u64(len(l.sent) - l.sent_head) - before
	a.node.host.backlog = backlog
	testing.expectf(t, numbered == 0, "%d packets sent while its own pipe was full, and so dropped", numbered)

	testing.expect(t, world_run(&w, pump_done, &p, 60 * time.Second))
	testing.expectf(t, pump_whole(&p), "%d of %d came back, as they were: %v", p.got, p.total, !p.wrong)
}

@(test)
relayed_held_back_waits :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = false))
	echo_serve(&w.hosts[2])
	p: Pump
	testing.expect(t, pump_start(&p, &w, 8 << 20))
	testing.expect(t, world_run(&w, proc(w: ^World, p: rawptr) -> bool {return (^Pump)(p).got > 256 << 10}, &p))
	a := world_space(&w, 1)
	testing.expect_value(t, len(a.relayed), 1)
	r := a.relayed[0]

	backlog := a.node.host.backlog
	a.node.host.backlog = proc(_: rawptr, _: ^zsp.Session) -> int {return 1 << 30}
	r.used = time.tick_add(time.tick_now(), -CALL_ALIVE - time.Millisecond)
	h := &w.hosts[1]
	ticks := 0
	until := time.tick_add(time.tick_now(), 50 * time.Millisecond)
	for time.tick_diff(time.tick_now(), until) > 0 {
		r.used = time.tick_add(time.tick_now(), -CALL_ALIVE - time.Millisecond)
		host_settle(h)
		wait := nbio.NO_TIMEOUT
		if due, ok := host_deadline(h); ok {
			wait = max(time.tick_diff(time.tick_now(), due), 0)
		}
		left := time.tick_diff(time.tick_now(), until)
		if wait == nbio.NO_TIMEOUT || wait > left {
			wait = max(left, 0)
		}
		_ = nbio.tick(wait)
		ticks += 1
	}
	a.node.host.backlog = backlog
	testing.expectf(t, ticks < 500, "the host went round %d times in 50 ms, held back past CALL_ALIVE", ticks)
	testing.expect(t, world_run(&w, pump_done, &p, 60 * time.Second))
	testing.expect(t, pump_whole(&p))
}

@(test)
relayed_reach_passes_over_the_unproven :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = false))
	a := world_space(&w, 1)
	b := w.keys[2].device
	via, ok := relay_with(a, b)
	testing.expect(t, ok)
	r := new(Relayed)
	r.space, r.device, r.via = a, b, via
	r.link = new(pipe.Link)
	r.link.state = .Waiting
	relayed_wire(r)
	r.used = time.tick_now()
	append(&a.relayed, r)
	s := relayed_reach(a, b)
	testing.expect(t, s != nil && s != r.session)
}

@(test)
relayed_probing_waits :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = false))
	echo_serve(&w.hosts[2])
	p: Pump
	testing.expect(t, pump_start(&p, &w, 8 << 20))
	testing.expect(t, world_run(&w, proc(w: ^World, p: rawptr) -> bool {return (^Pump)(p).got > 256 << 10}, &p))
	a := world_space(&w, 1)
	testing.expect_value(t, len(a.relayed), 1)
	r := a.relayed[0]

	relay := world_space(&w, 0)
	backlog := relay.node.host.backlog
	relay.node.host.backlog = proc(_: rawptr, _: ^zsp.Session) -> int {return 1 << 30}
	h := &w.hosts[1]
	ticks := 0
	until := time.tick_add(time.tick_now(), 300 * time.Millisecond)
	for time.tick_diff(time.tick_now(), until) > 0 {
		r.used = time.tick_add(time.tick_now(), -CALL_ALIVE - time.Millisecond)
		host_settle(h)
		wait := nbio.NO_TIMEOUT
		if due, ok := host_deadline(h); ok {
			wait = max(time.tick_diff(time.tick_now(), due), 0)
		}
		left := time.tick_diff(time.tick_now(), until)
		if wait == nbio.NO_TIMEOUT || wait > left {
			wait = max(left, 0)
		}
		_ = nbio.tick(wait)
		ticks += 1
	}
	relay.node.host.backlog = backlog
	testing.expectf(t, r.link.in_flight > 0, "nothing in flight: %d", r.link.in_flight)
	testing.expectf(t, ticks < 1000, "the host went round %d times in 300 ms, probing past CALL_ALIVE", ticks)
	testing.expect(t, world_run(&w, pump_done, &p, 60 * time.Second))
	testing.expect(t, pump_whole(&p))
}

@(test)
closed_links_let_go_at_once :: proc(t: ^testing.T) {
	for direct in ([]bool{false, true}) {
		w: World
		testing.expect(t, world_init(t, &w, udp = direct))
		defer world_destroy(&w)
		testing.expect(t, world_ready(&w, direct = direct))
		echo_serve(&w.hosts[2])
		p: Pump
		testing.expect(t, pump_start(&p, &w, 64 << 10))
		testing.expect(t, world_run(&w, pump_done, &p))
		testing.expect(t, pump_whole(&p))
		a := world_space(&w, 1)
		session: ^zsp.Session
		if direct {
			for p in w.hosts[1].udp.links {
				if p.session != nil {
					session = p.session
					pipe.link_close(p.link)
				}
			}
		} else {
			testing.expect_value(t, len(a.relayed), 1)
			session = a.relayed[0].session
			pipe.link_close(a.relayed[0].link)
		}
		testing.expect(t, session != nil)
		id := session.id if session != nil else 0
		host_settle(&w.hosts[1])
		testing.expectf(t, zsp.node_session(&a.node, id) == nil, "direct %v: its session still there once the host has settled", direct)
	}
}

@(test)
relayed_closed_by_the_peer_let_go_at_once :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = false))
	echo_serve(&w.hosts[2])
	p: Pump
	testing.expect(t, pump_start(&p, &w, 4096))
	testing.expect(t, world_run(&w, pump_done, &p))
	testing.expect(t, pump_whole(&p))
	a, b := world_space(&w, 1), world_space(&w, 2)
	testing.expect(t, len(a.relayed) == 1 && len(b.relayed) == 1)
	if len(a.relayed) != 1 || len(b.relayed) != 1 {
		return
	}
	id := a.relayed[0].session.id
	pipe.link_close(b.relayed[0].link)
	host_settle(&w.hosts[2])
	heard := false
	for until := time.tick_add(time.tick_now(), 5 * time.Second); !heard && time.tick_diff(time.tick_now(), until) > 0; {
		host_settle(&w.hosts[0])
		host_settle(&w.hosts[2])
		_ = nbio.tick(time.Millisecond)
		heard = len(a.relayed) == 0 || a.relayed[0].link.state == .Closed
	}
	testing.expect(t, heard)
	testing.expectf(t, zsp.node_session(&a.node, id) == nil && len(a.relayed) == 0, "its session still there, told it was closed")
}

@(test)
failed_sessions_end :: proc(t: ^testing.T) {
	for direct in ([]bool{false, true}) {
		w: World
		testing.expect(t, world_init(t, &w, udp = direct))
		defer world_destroy(&w)
		testing.expect(t, world_ready(&w, direct = direct))
		echo_serve(&w.hosts[2])
		p: Pump
		testing.expect(t, pump_start(&p, &w, 1 << 30))
		testing.expect(t, world_run(&w, proc(w: ^World, data: rawptr) -> bool {return (^Pump)(data).got > 0}, &p))
		a := world_space(&w, 1)
		session: ^zsp.Session
		if direct {
			for x in w.hosts[1].udp.links {
				session = x.session if x.session != nil else session
			}
		} else if len(a.relayed) == 1 {
			session = a.relayed[0].session
		}
		testing.expect(t, session != nil)
		if session == nil {
			continue
		}
		id := session.id
		zsp.session_refuse(session)
		ended := world_run(&w, proc(w: ^World, data: rawptr) -> bool {return (^Pump)(data).faulted}, &p, 5 * time.Second)
		testing.expectf(t, ended && zsp.node_session(&a.node, id) == nil, "direct %v: the call faulted %v, its session there %v", direct, p.faulted, zsp.node_session(&a.node, id) != nil)
	}
}

@(test)
turned_away_backs_off :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	w.hosts[0].authenticate = proc(_: rawptr, s: ^zsp.Session, _: []byte) {zsp.session_refuse(s)}
	world_run(&w, proc(w: ^World, _: rawptr) -> bool {
		return w.hosts[1].dialers[0].failures >= 3 && w.hosts[2].dialers[0].failures >= 3
	})
	for i in 1 ..= 2 {
		d := w.hosts[i].dialers[0]
		testing.expectf(t, d.failures >= 3, "host %d: %d failures counted of being turned away", i, d.failures)
	}
}

@(test)
waiting_for_a_roster_is_no_failure :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false, bare_b = true))
	defer world_destroy(&w)
	world_kill(&w, 1)
	waiting :: proc(w: ^World, _: rawptr) -> bool {
		d := w.hosts[2].dialers[0]
		return d.stream != nil && d.stream.session != nil && zsp.session_waited(d.stream.session) && len(w.hosts[0].streams) == 1 && w.hosts[0].streams[0].session != nil && zsp.session_waited(w.hosts[0].streams[0].session)
	}
	testing.expect(t, world_run(&w, waiting, nil, 5 * time.Second), "b and the relay never came to wait for a roster")
	d := w.hosts[2].dialers[0]
	if d.stream == nil || len(w.hosts[0].streams) != 1 {
		return
	}
	testing.expect(t, !d.stream.session.ready && d.stream.session.fault == .None, "b took itself for admitted with no roster")
	testing.expect(t, !w.hosts[0].streams[0].session.ready, "the relay took b for a member with no roster")
	d.failures = 5
	w.hosts[0].streams[0].due = time.tick_now()
	gone :: proc(w: ^World, _: rawptr) -> bool {return w.hosts[2].dialers[0].stream == nil}
	testing.expect(t, world_run(&w, gone, nil, 5 * time.Second), "the relay never let b go")
	testing.expectf(t, d.failures == 5, "waiting was counted a failure, or a success: %d failures, from 5", d.failures)
	wait := time.tick_diff(time.tick_now(), d.due)
	testing.expectf(t, wait <= WAITED_REDIAL * 3 / 2, "b dials again in %v, not soon", wait)
}

@(test)
revoked_relayed_peer_drops_at_once :: proc(t: ^testing.T) {
	{
		w: World
		testing.expect(t, world_init(t, &w, udp = false))
		defer world_destroy(&w)
		testing.expect(t, world_ready(&w, direct = false))
		echo_serve(&w.hosts[2])
		p: Pump
		testing.expect(t, pump_start(&p, &w, 4096))
		testing.expect(t, world_run(&w, pump_done, &p))
		testing.expect(t, pump_whole(&p))
		a := world_space(&w, 1)
		testing.expect_value(t, len(a.relayed), 1)
		if len(a.relayed) != 1 {
			return
		}
		d := zsp.draft_from(&a.node.roster, max(a.node.clock, a.node.now << 16))
		zsp.draft_revoke(&d, w.keys[2].device, 0)
		revoked, signed := zsp.roster_sign(a.node.keys, a.node.keys.root, &d, context.temp_allocator)
		testing.expect(t, signed && zsp.node_adopt(&a.node, revoked))
		dropped := world_run(&w, proc(w: ^World, _: rawptr) -> bool {
			return len(world_space(w, 1).relayed) == 0
		}, nil, 1 * time.Second)
		testing.expectf(t, dropped, "open relayed link lingered after revocation: %d left", len(a.relayed))
	}
	{
		w: World
		testing.expect(t, world_init(t, &w, udp = false))
		defer world_destroy(&w)
		testing.expect(t, world_ready(&w, direct = false))
		a := world_space(&w, 1)
		s := relayed_reach(a, w.keys[2].device)
		testing.expect(t, s != nil && len(a.relayed) == 1 && a.relayed[0].link.state == .Dialling)
		d := zsp.draft_from(&a.node.roster, max(a.node.clock, a.node.now << 16))
		zsp.draft_revoke(&d, w.keys[2].device, 0)
		revoked, signed := zsp.roster_sign(a.node.keys, a.node.keys.root, &d, context.temp_allocator)
		testing.expect(t, signed && zsp.node_adopt(&a.node, revoked))
		host_settle(&w.hosts[1])
		testing.expectf(t, len(a.relayed) == 0, "dialling relayed link lingered after revocation: %d left", len(a.relayed))
	}
}
