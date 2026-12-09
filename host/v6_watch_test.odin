package host

import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"

_ :: nbio
_ :: sync
_ :: time

@(test)
v6_watch_hears :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-v6-watch-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	h: Host
	if !testing.expect(t, host_init(&h, {dir = dir, full = true, udp_port = 0})) {
		return
	}
	defer host_destroy(&h)
	when ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .Windows {
		testing.expect(t, h.udp.watch.on, "nothing tells the host of changes to its addresses")
	}
	when ODIN_OS == .Windows {
		v6_watch_close(&h)
		v6_watch_open_as(&h, true)
		testing.expect(t, h.udp.watch.on)
		heard := false
		for began := time.tick_now(); !heard && time.tick_since(began) < 5 * time.Second; {
			nbio.tick(time.Second)
			heard = sync.atomic_load(&h.udp.v6_changed)
		}
		testing.expect(t, heard, "what Windows told never reached the loop")
		links_run(&h)
		testing.expect(t, !sync.atomic_load(&h.udp.v6_changed) && !h.udp.v6_stale, "the loop did not read the system afresh")
	}
}
