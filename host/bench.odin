package host

import "../pipe"
import "../zsp"

host_link_packets :: proc(h: ^Host) -> (direct, direct_lost, relayed, relayed_lost: u64) {
	for p in h.udp.links {
		for l in ([]^pipe.Link{p.link, p.answer}) {
			if l != nil {
				direct += l.sent_packets
				direct_lost += l.lost_packets
			}
		}
	}
	for s in h.spaces {
		for r in s.relayed {
			if r.link != nil {
				relayed += r.link.sent_packets
				relayed_lost += r.link.lost_packets
			}
		}
	}
	return
}

host_linked :: proc(sp: ^Space, device: zsp.Key32) -> bool {
	for p in sp.host.udp.links {
		if p.space == sp && p.device == device && p.session != nil && p.session.ready {
			return true
		}
	}
	return false
}
