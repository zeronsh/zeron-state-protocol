package host

import "core:testing"
import "../pipe"
import "../zsp"

@(test)
a_link_opens_at_no_address_only_a_rewritten_knock_came_from :: proc(t: ^testing.T) {
	mine, theirs, root: zsp.Key32
	for i in 0 ..< 32 {
		mine[i], theirs[i], root[i] = byte(i + 1), byte(i * 3 + 7), byte(i * 5 + 2)
	}
	ours, other: zsp.Keyring
	zsp.keyring_init(&ours, mine)
	zsp.keyring_init(&other, theirs)
	defer zsp.keyring_destroy(&ours)
	defer zsp.keyring_destroy(&other)
	none: zsp.Roster
	d := zsp.draft_from(&none, 1)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, ours.device, ours.signer, home, {.Write}).owner = true
	zsp.draft_grant(&d, other.device, other.signer, home, {.Write})
	roster, ok := zsp.roster_sign(&ours, root, &d, context.temp_allocator)
	testing.expect(t, ok)
	h: Host
	h.secret = mine
	s: Space
	s.host = &h
	m: zsp.Memory_Disk
	defer zsp.memory_disk_destroy(&m)
	testing.expect(t, zsp.node_init(&s.node, zsp.memory_disk(&m), zsp.ed25519_public(root), &ours, true))
	defer zsp.node_destroy(&s.node)
	testing.expect(t, zsp.node_adopt(&s.node, roster))
	append(&h.spaces, &s)
	defer delete(h.spaces)
	defer {
		for p in h.udp.links {
			peer_drop(p)
			delete(p.candidates)
			free(p)
		}
		delete(h.udp.links)
	}
	victim := pipe.address_v4(192, 0, 2, 66, 4000)
	real := pipe.address_v4(198, 51, 100, 7, 5000)
	b: pipe.Link
	testing.expect(t, pipe.link_dial(&b, theirs, zsp.x25519_public(h.secret), s.node.space, 100))
	defer pipe.link_destroy(&b)
	knock_buf: [pipe.PACKET]byte
	knock := pipe.link_hello(&b, knock_buf[:])
	peer_answer(&h, knock, victim)
	peer_answer(&h, knock, real)
	if !testing.expect_value(t, len(h.udp.links), 1) {
		return
	}
	p := h.udp.links[0]
	answer_buf: [pipe.PACKET]byte
	answer := pipe.link_hello(p.answer, answer_buf[:], now_us())
	testing.expect(t, pipe.link_input(&b, answer, now_us()))
	b.want_probe = true
	first_buf: [pipe.PACKET_MAX]byte
	first := pipe.link_output(&b, first_buf[:], now_us())
	testing.expect(t, len(first) > 0)
	udp_input(&h, first, victim)
	testing.expectf(t, !(p.path.address == victim && p.path.trusted), "the link opened at a third party's address, proven, though nothing came back from there")
}

@(test)
a_link_opens_unproven_where_only_another_handshake_was_sent :: proc(t: ^testing.T) {
	mine, theirs, root: zsp.Key32
	for i in 0 ..< 32 {
		mine[i], theirs[i], root[i] = byte(i + 1), byte(i * 3 + 7), byte(i * 5 + 2)
	}
	ours, other: zsp.Keyring
	zsp.keyring_init(&ours, mine)
	zsp.keyring_init(&other, theirs)
	defer zsp.keyring_destroy(&ours)
	defer zsp.keyring_destroy(&other)
	none: zsp.Roster
	d := zsp.draft_from(&none, 1)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, ours.device, ours.signer, home, {.Write}).owner = true
	zsp.draft_grant(&d, other.device, other.signer, home, {.Write})
	roster, ok := zsp.roster_sign(&ours, root, &d, context.temp_allocator)
	testing.expect(t, ok)
	h: Host
	h.secret = mine
	s: Space
	s.host = &h
	m: zsp.Memory_Disk
	defer zsp.memory_disk_destroy(&m)
	testing.expect(t, zsp.node_init(&s.node, zsp.memory_disk(&m), zsp.ed25519_public(root), &ours, true))
	defer zsp.node_destroy(&s.node)
	testing.expect(t, zsp.node_adopt(&s.node, roster))
	append(&h.spaces, &s)
	defer delete(h.spaces)
	defer {
		for p in h.udp.links {
			peer_drop(p)
			delete(p.candidates)
			free(p)
		}
		delete(h.udp.links)
	}
	there := pipe.address_v4(198, 51, 100, 7, 5000)
	p := peer_for(&s, other.device)
	if !testing.expect(t, p != nil) {
		return
	}
	p.link = new(pipe.Link)
	testing.expect(t, pipe.link_dial(p.link, h.secret, other.device, s.node.space, 50))
	peer_wire(p, p.link)
	peer_hello(&h, p, p.link, there)
	b: pipe.Link
	testing.expect(t, pipe.link_dial(&b, theirs, zsp.x25519_public(h.secret), s.node.space, 100))
	defer pipe.link_destroy(&b)
	knock_buf: [pipe.PACKET]byte
	peer_answer(&h, pipe.link_hello(&b, knock_buf[:]), there)
	if !testing.expect(t, p.answer != nil) {
		return
	}
	answer_buf: [pipe.PACKET]byte
	testing.expect(t, pipe.link_input(&b, pipe.link_hello(p.answer, answer_buf[:], now_us()), now_us()))
	b.want_probe = true
	first_buf: [pipe.PACKET_MAX]byte
	first := pipe.link_output(&b, first_buf[:], now_us())
	udp_input(&h, first, there)
	testing.expectf(t, p.path.address == there && !p.path.trusted, "the link's path is %v, trusted %v", p.path.address, p.path.trusted)
}

@(test)
a_link_opens_unproven_where_the_one_before_was_proven :: proc(t: ^testing.T) {
	mine, theirs, root: zsp.Key32
	for i in 0 ..< 32 {
		mine[i], theirs[i], root[i] = byte(i + 1), byte(i * 3 + 7), byte(i * 5 + 2)
	}
	ours, other: zsp.Keyring
	zsp.keyring_init(&ours, mine)
	zsp.keyring_init(&other, theirs)
	defer zsp.keyring_destroy(&ours)
	defer zsp.keyring_destroy(&other)
	none: zsp.Roster
	d := zsp.draft_from(&none, 1)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, ours.device, ours.signer, home, {.Write}).owner = true
	zsp.draft_grant(&d, other.device, other.signer, home, {.Write})
	roster, ok := zsp.roster_sign(&ours, root, &d, context.temp_allocator)
	testing.expect(t, ok)
	h: Host
	h.secret = mine
	s: Space
	s.host = &h
	m: zsp.Memory_Disk
	defer zsp.memory_disk_destroy(&m)
	testing.expect(t, zsp.node_init(&s.node, zsp.memory_disk(&m), zsp.ed25519_public(root), &ours, true))
	defer zsp.node_destroy(&s.node)
	testing.expect(t, zsp.node_adopt(&s.node, roster))
	append(&h.spaces, &s)
	defer delete(h.spaces)
	defer {
		for p in h.udp.links {
			peer_drop(p)
			delete(p.candidates)
			free(p)
		}
		delete(h.udp.links)
	}
	old := pipe.address_v4(192, 0, 2, 66, 4000)
	now_at := pipe.address_v4(198, 51, 100, 7, 5000)
	p := peer_for(&s, other.device)
	if !testing.expect(t, p != nil) {
		return
	}
	p.path = {address = old, proven = old, trusted = true}
	peer_drop(p)
	b: pipe.Link
	testing.expect(t, pipe.link_dial(&b, theirs, zsp.x25519_public(h.secret), s.node.space, 100))
	defer pipe.link_destroy(&b)
	knock_buf: [pipe.PACKET]byte
	peer_answer(&h, pipe.link_hello(&b, knock_buf[:]), now_at)
	if !testing.expect(t, p.answer != nil) {
		return
	}
	answer_buf: [pipe.PACKET]byte
	testing.expect(t, pipe.link_input(&b, pipe.link_hello(p.answer, answer_buf[:], now_us()), now_us()))
	pipe.link_write(&b, 0, {1, 2, 3})
	first_buf: [pipe.PACKET_MAX]byte
	first := pipe.link_output(&b, first_buf[:], now_us())
	testing.expect(t, len(first) > 0)
	udp_input(&h, first, old)
	testing.expect(t, p.session != nil, "the link opened")
	testing.expectf(t, !(p.path.address == old && p.path.trusted), "the link opened at %v, trusted %v, with no check", p.path.address, p.path.trusted)
}

@(test)
a_new_link_opens_unproven_where_the_one_it_replaces_was_proven :: proc(t: ^testing.T) {
	mine, theirs, root: zsp.Key32
	for i in 0 ..< 32 {
		mine[i], theirs[i], root[i] = byte(i + 1), byte(i * 3 + 7), byte(i * 5 + 2)
	}
	ours, other: zsp.Keyring
	zsp.keyring_init(&ours, mine)
	zsp.keyring_init(&other, theirs)
	defer zsp.keyring_destroy(&ours)
	defer zsp.keyring_destroy(&other)
	none: zsp.Roster
	d := zsp.draft_from(&none, 1)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, ours.device, ours.signer, home, {.Write}).owner = true
	zsp.draft_grant(&d, other.device, other.signer, home, {.Write})
	roster, ok := zsp.roster_sign(&ours, root, &d, context.temp_allocator)
	testing.expect(t, ok)
	h: Host
	h.secret = mine
	s: Space
	s.host = &h
	m: zsp.Memory_Disk
	defer zsp.memory_disk_destroy(&m)
	testing.expect(t, zsp.node_init(&s.node, zsp.memory_disk(&m), zsp.ed25519_public(root), &ours, true))
	defer zsp.node_destroy(&s.node)
	testing.expect(t, zsp.node_adopt(&s.node, roster))
	append(&h.spaces, &s)
	defer delete(h.spaces)
	defer {
		for p in h.udp.links {
			peer_drop(p)
			delete(p.candidates)
			free(p)
		}
		delete(h.udp.links)
	}
	old := pipe.address_v4(192, 0, 2, 66, 4000)
	now_at := pipe.address_v4(198, 51, 100, 7, 5000)
	p := peer_for(&s, other.device)
	if !testing.expect(t, p != nil) {
		return
	}
	b1: pipe.Link
	testing.expect(t, pipe.link_dial(&b1, theirs, zsp.x25519_public(h.secret), s.node.space, 100))
	defer pipe.link_destroy(&b1)
	knock1: [pipe.PACKET]byte
	peer_answer(&h, pipe.link_hello(&b1, knock1[:]), old)
	if !testing.expect(t, p.answer != nil) {
		return
	}
	answer1: [pipe.PACKET]byte
	testing.expect(t, pipe.link_input(&b1, pipe.link_hello(p.answer, answer1[:], now_us()), now_us()))
	pipe.link_write(&b1, 0, {1, 2, 3})
	first1: [pipe.PACKET_MAX]byte
	udp_input(&h, pipe.link_output(&b1, first1[:], now_us()), old)
	if !testing.expect(t, p.session != nil && p.link != nil, "the first link opened") {
		return
	}
	first_link := p.link
	p.path = {address = old, proven = old, trusted = true}
	b2: pipe.Link
	testing.expect(t, pipe.link_dial(&b2, theirs, zsp.x25519_public(h.secret), s.node.space, 200))
	defer pipe.link_destroy(&b2)
	knock2: [pipe.PACKET]byte
	peer_answer(&h, pipe.link_hello(&b2, knock2[:]), now_at)
	if !testing.expect(t, p.answer != nil) {
		return
	}
	answer2: [pipe.PACKET]byte
	testing.expect(t, pipe.link_input(&b2, pipe.link_hello(p.answer, answer2[:], now_us()), now_us()))
	pipe.link_write(&b2, 0, {4, 5, 6})
	first2: [pipe.PACKET_MAX]byte
	udp_input(&h, pipe.link_output(&b2, first2[:], now_us()), old)
	testing.expect(t, p.link != first_link && p.session != nil, "the new link took the old one's place")
	testing.expectf(t, !(p.path.address == old && p.path.trusted), "the new link opened at %v, trusted %v, with no check", p.path.address, p.path.trusted)
}
