package host

import "core:testing"
import "../pipe"

// Where the system heeds what ICMP says of the path's size (macOS, the BSDs, Windows without IP_PMTUDISC_PROBE), a
// forged Fragmentation Needed can have it take a path for narrower than PACKET and its header, as IPv4 lets it, and
// refuse every packet of a link to it: a link once went quiet so until it was given up for dead, ten seconds later.
// Those of PACKET or less go again, fragments let be once for each run of them, and only those larger are said to be
// refused, so that the link falls back to PACKET and loses nothing. Here a stand-in for such a system, which refuses
// whole what is larger than 548 bytes; the same on Linux, in a namespace, is links_go_on_by_an_ipv4_path_narrower_than_their_packets.
@(test)
a_batch_goes_whole_or_in_pieces :: proc(t: ^testing.T) {
	System :: struct {
		pieces:  bool,
		lets:    int, // times fragments were let be
		went:    [dynamic]int, // the sizes of those that went
		whole:   bool, // fragments not let be when the batch is done
	}
	sys := System{whole = true}
	defer delete(sys.went)
	b := new(Batch)
	defer free(b)
	sizes := []int{1452, 1200, 1200, 80, 1452, 600, 1200, 1452}
	for size, i in sizes {
		b.sizes[i] = size
	}
	b.n = len(sizes)
	send_whole(b, {
		data = &sys,
		send = proc(data: rawptr, packet: []byte) -> bool {
			sys := (^System)(data)
			if !sys.pieces && len(packet) > 548 {
				return true
			}
			append(&sys.went, len(packet))
			return false
		},
		pieces = proc(data: rawptr, let: bool) -> bool {
			sys := (^System)(data)
			sys.pieces = let
			if let {
				sys.lets += 1
			}
			sys.whole = !let
			return true
		},
	})
	testing.expectf(t, sys.whole, "the socket is left letting fragments be")
	for size, i in sizes {
		testing.expectf(t, b.too_big[i] == (size > pipe.PACKET), "a packet of %d said refused %v", size, b.too_big[i])
	}
	testing.expectf(t, len(sys.went) == 5, "what went: %v", sys.went[:])
	for size in sys.went {
		testing.expectf(t, size <= pipe.PACKET, "%d went, in pieces: no packet larger than PACKET may, as no probe may", size)
	}
	// Once for 1200, 1200, 80, and once for 600, 1200: not once a packet.
	testing.expect_value(t, sys.lets, 2)
}
