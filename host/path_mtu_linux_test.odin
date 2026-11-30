#+build linux
package host

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "../pipe"

// Links over a path narrower than their largest packets, as by WireGuard (1420) or PPPoE: a megabyte called back and
// forth between A and B, in a network namespace of the test's own, whose loopback carries no more than is asked. A link
// once took a probe of PACKET_MAX that the kernel cut into fragments for the path as proof the path carried it, and sent
// its bulk by GSO in segments of that size, which cannot be cut: the kernel refused every batch (EMSGSIZE), dropped,
// and only what was sent again one packet at a time got through. A megabyte by IPv4 at 1420 took 241 ms, not 20, losing
// 331 packets; by IPv6 at 1470, 457 ms and 353.
//
// Each test runs itself again in a namespace (unshare), and there sets loopback up (ip): where that cannot be done, it
// says so, and passes. They start processes, so they run only in a test binary of their own (NARROW_TESTS).
// pipe/path_test.odin tests what a link does when told a packet is too large, everywhere.

@(private = "file")
NARROW :: "ZSP_NARROW_PATH" // set, in the namespace, to which test runs there

// Whether this is the binary these run in, which runs nothing else (./x test builds it so): each starts a process, and
// a process started by fork shares every descriptor of this one until it execs, the store locks of tests beside it
// among them, which one that closes its store and opens it again then finds held.
@(private = "file")
NARROW_TESTS :: #config(ZSP_NARROW_TESTS, false)

// A path of 1420 by IPv4: no link takes a size the path does not carry, and nothing is lost for it.
@(test)
links_keep_to_a_narrow_ipv4_path :: proc(t: ^testing.T) {
	narrow_run(t, "host.links_keep_to_a_narrow_ipv4_path", "ipv4", proc(t: ^testing.T) {
		ip(t, "link", "set", "lo", "up", "mtu", "1420")
		ip(t, "addr", "add", "10.77.0.1/24", "dev", "lo") // loopback's own are no candidates for a link
		narrow_call(t, 1420, false)
	})
}

// A path of 1470 by IPv6, as 6rd over PPPoE.
@(test)
links_keep_to_a_narrow_ipv6_path :: proc(t: ^testing.T) {
	narrow_run(t, "host.links_keep_to_a_narrow_ipv6_path", "ipv6", proc(t: ^testing.T) {
		// So that a host's IPv6 socket may share its IPv4 one's port, whatever the host asks of it.
		if err := os.write_entire_file("/proc/sys/net/ipv6/bindv6only", transmute([]byte)string("1")); err != nil {
			log.warnf("skipped: no IPv6 in this namespace (%v)", err)
			return
		}
		ip(t, "link", "set", "lo", "up", "mtu", "1470")
		ip(t, "-6", "addr", "add", "fd77::1/128", "dev", "lo", "nodad") // the only candidate: by IPv6 or not at all
		narrow_call(t, 1470, true)
	})
}

// The path narrows under a link that has proved it wider, as when a VPN comes up: it falls back, and loses nothing.
@(test)
links_narrow_with_their_path :: proc(t: ^testing.T) {
	narrow_run(t, "host.links_narrow_with_their_path", "narrows", proc(t: ^testing.T) {
		ip(t, "link", "set", "lo", "up")
		ip(t, "addr", "add", "10.77.0.1/24", "dev", "lo")
		w: World
		testing.expect(t, world_init(t, &w))
		defer world_destroy(&w)
		testing.expect(t, world_ready(&w, direct = true))
		// Once a probe has proved the wide path, at either end, of the links that carry the session: however late its
		// answer, as on a busy machine whose loop is late (loopback's is some 6 ms), later than its timeout.
		proven := world_run(&w, proc(w: ^World, _: rawptr) -> bool {
			links := session_links(w)
			all := len(links) == 2
			for l in links {
				all &&= l.mtu == pipe.PACKET_MAX
			}
			return all
		})
		if !proven {
			for l in direct_links(&w) {
				log.errorf("a link at %d, %d probes of the path, acked any %v, %d in flight", l.mtu, l.path_probes, l.acked_any, l.in_flight)
			}
		}
		testing.expect(t, proven, "a probe proves the path carries PACKET_MAX")
		ip(t, "link", "set", "lo", "mtu", "1420")
		most, sent, lost, whole := narrow_pump(t, &w)
		testing.expect(t, whole)
		for l in direct_links(&w) {
			testing.expectf(t, l.mtu == pipe.PACKET, "a link's packets are %d, by a path of 1420", l.mtu)
		}
		testing.expectf(t, lost * 50 <= sent, "%d of %d packets lost, by loopback (largest %d)", lost, sent, most)
		refused := w.hosts[1].udp.too_big + w.hosts[2].udp.too_big
		testing.expectf(t, refused > 0 && refused <= 2 * UDP_BATCH, "%d packets refused as too large: a batch's, at most, at each end", refused)
	})
}

// A path narrower than PACKET and its header by IPv4, which some are, and which a forged ICMP Fragmentation Needed can
// make the system take any path for where it heeds one (macOS's, BSD's, older Windows'): every packet of a link was
// refused, the link given up for dead, and its calls with it. Its packets of PACKET go now in fragments, and its probes
// never: the link takes PACKET, and loses nothing for it.
@(test)
links_go_on_by_an_ipv4_path_narrower_than_their_packets :: proc(t: ^testing.T) {
	narrow_run(t, "host.links_go_on_by_an_ipv4_path_narrower_than_their_packets", "narrower", proc(t: ^testing.T) {
		ip(t, "link", "set", "lo", "up", "mtu", "1100")
		ip(t, "addr", "add", "10.77.0.1/24", "dev", "lo")
		w: World
		testing.expect(t, world_init(t, &w))
		defer world_destroy(&w)
		testing.expect(t, world_ready(&w, direct = true), "a direct link by a path of 1100")
		most, sent, lost, whole := narrow_pump(t, &w)
		testing.expect(t, whole, "a megabyte there and back")
		testing.expectf(t, most == pipe.PACKET, "a link took packets of %d", most)
		for l in direct_links(&w) {
			testing.expectf(t, l.state == .Open && l.mtu == pipe.PACKET, "a link %v at %d", l.state, l.mtu)
		}
		testing.expectf(t, lost * 50 <= sent, "%d of %d packets lost", lost, sent)
		// Only probes were refused, as too large: never what every path carries.
		refused := w.hosts[1].udp.too_big + w.hosts[2].udp.too_big
		testing.expectf(t, refused <= 2 * pipe.MAX_PATH_PROBES, "%d packets refused as too large: probes alone should be", refused)
	})
}

// Runs `inside` in a network namespace of this test's own, by running this test alone again in one; or is it. The
// namespace is a user's own where the system allows it, else root's, by sudo where that asks no password (as in CI).
@(private = "file")
narrow_run :: proc(t: ^testing.T, name, kind: string, inside: proc(t: ^testing.T)) {
	if os.get_env(NARROW, context.temp_allocator) == kind {
		inside(t)
		return
	}
	when !NARROW_TESTS {
		log.info("skipped: run by ./x test in a binary of its own (-define:ZSP_NARROW_TESTS=true), which starts processes")
		return
	}
	// Which way this machine can make one, and set its loopback up there.
	ways := [][]string{{"unshare", "--map-root-user", "--net"}, {"sudo", "-n", "unshare", "--net"}}
	way: []string
	said_why := make([dynamic]string, context.temp_allocator)
	for w in ways {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, ..w)
		append(&command, "ip", "link", "set", "lo", "up")
		state, _, errout, err := os.process_exec({command = command[:]}, context.temp_allocator)
		if err == nil && state.success {
			way = w
			break
		}
		append(&said_why, fmt.tprintf("%s: %v %s", strings.join(w, " ", context.temp_allocator), err, strings.trim_space(string(errout))))
	}
	if way == nil {
		log.warnf("skipped: no network namespace with loopback set up can be made here (%s)", strings.join(said_why[:], "; ", context.temp_allocator))
		return
	}
	exe, eerr := os.get_executable_path(context.temp_allocator)
	if eerr != nil {
		testing.expectf(t, false, "cannot run itself again: %v", eerr)
		return
	}
	command := make([dynamic]string, context.temp_allocator)
	append(&command, ..way)
	append(&command, "env", fmt.tprintf("%s=%s", NARROW, kind), exe, fmt.tprintf("-tests:%s", name))
	state, out, errout, err := os.process_exec({command = command[:]}, context.temp_allocator)
	said := fmt.tprintf("%s%s", out, errout)
	if err != nil || !state.success {
		testing.expectf(t, false, "%s, in its namespace (%v, %v):\n%s", name, err, state.exit_code, said)
		return
	}
	// What it said of itself there, in the log here: its measures, or a skip; and that it ran at all.
	ran := false
	for line in strings.split_lines_iterator(&said) {
		if strings.contains(line, "narrow_pump:") || strings.contains(line, "skipped") {
			_, _, what := strings.partition(line, "()] ")
			log.info(what)
			ran = true
		}
	}
	testing.expectf(t, ran, "%s, in its namespace, said nothing of a call:\n%s", name, said)
}

@(private = "file")
ip :: proc(t: ^testing.T, args: ..string) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, "ip")
	append(&command, ..args)
	state, _, errout, err := os.process_exec({command = command[:]}, context.temp_allocator)
	testing.expectf(t, err == nil && state.success, "ip %v: %v %s", args, err, errout)
}

// Every direct link of A's and B's, open or being answered.
@(private = "file")
direct_links :: proc(w: ^World) -> []^pipe.Link {
	out := make([dynamic]^pipe.Link, context.temp_allocator)
	for i in 1 ..= 2 {
		for p in w.hosts[i].udp.links {
			for l in ([]^pipe.Link{p.link, p.answer}) {
				if l != nil && l.state == .Open {
					append(&out, l)
				}
			}
		}
	}
	return out[:]
}

// The direct links A's and B's sessions are on: one at each end.
@(private = "file")
session_links :: proc(w: ^World) -> []^pipe.Link {
	out := make([dynamic]^pipe.Link, context.temp_allocator)
	for i in 1 ..= 2 {
		for p in w.hosts[i].udp.links {
			if p.session != nil && p.link != nil && p.link.state == .Open {
				append(&out, p.link)
			}
		}
	}
	return out[:]
}

// A megabyte to B and back, by the direct link: the largest packets any link took meanwhile, and how many it sent, and
// of them lost.
@(private = "file")
narrow_pump :: proc(t: ^testing.T, w: ^World) -> (most: int, sent, lost: u64, whole: bool) {
	Watch :: struct {
		pump: Pump,
		most: int,
	}
	watch: Watch
	echo_serve(&w.hosts[2])
	before_sent, before_lost := links_packets(w)
	start := time.tick_now()
	if !pump_start(&watch.pump, w, 1 << 20) {
		return
	}
	world_run(w, proc(w: ^World, data: rawptr) -> bool {
		watch := (^Watch)(data)
		for l in direct_links(w) {
			watch.most = max(watch.most, l.mtu)
		}
		return pump_done(w, &watch.pump)
	}, &watch)
	after_sent, after_lost := links_packets(w)
	sent, lost = after_sent - before_sent, after_lost - before_lost
	log.infof("narrow_pump: a megabyte there and back in %v; %d packets, %d lost; largest %d; refused as too large %d", time.tick_since(start), sent, lost, watch.most, w.hosts[1].udp.too_big + w.hosts[2].udp.too_big)
	return watch.most, sent, lost, pump_whole(&watch.pump)
}

// A world on the namespace's narrow loopback: its link, by the family asked, never takes a size the path does not carry,
// nor loses packets for it, a megabyte there and back.
@(private = "file")
narrow_call :: proc(t: ^testing.T, path: int, v6: bool) {
	w: World
	testing.expect(t, world_init(t, &w))
	defer world_destroy(&w)
	if v6 && !(len(w.hosts[1].udp.v6) > 0 && len(w.hosts[2].udp.v6) > 0) {
		log.warn("skipped: the hosts have no IPv6 here")
		return
	}
	testing.expect(t, world_ready(&w, direct = true))
	for i in 1 ..= 2 {
		for p in w.hosts[i].udp.links {
			if p.session != nil {
				testing.expectf(t, pipe.address_is_v4(p.path.address) != v6, "host %d's link is by %v", i, p.path.address)
			}
		}
	}
	most, sent, lost, whole := narrow_pump(t, &w)
	testing.expect(t, whole, "a megabyte there and back")
	header := 48 if v6 else 28
	testing.expectf(t, most + header <= path, "a link took packets of %d, which with their header are more than the path's %d", most, path)
	probed := false
	for l in direct_links(&w) {
		probed ||= l.path_probes > 0
	}
	testing.expect(t, probed, "no probe of the path was ever sent: the size links took proves nothing")
	// Loopback loses nothing of itself.
	testing.expectf(t, lost * 50 <= sent, "%d of %d packets lost", lost, sent)
	refused := w.hosts[1].udp.too_big + w.hosts[2].udp.too_big
	testing.expectf(t, refused <= 2 * pipe.MAX_PATH_PROBES, "%d packets refused as too large: probes alone should be", refused)
}
