package host

import "core:encoding/hex"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import "../zsp"

// A relay and two devices, A and B, in one process, as World has them, but with no space yet: A makes one, and governs
// it, by this package's API alone, as an application embedding a host does.
@(private = "file")
bare_world :: proc(t: ^testing.T, w: ^World) -> bool {
	w.t = t
	w.count = 3
	base, terr := os.temp_directory(context.temp_allocator)
	if terr != nil {
		return false
	}
	err: os.Error
	if w.root, err = os.make_directory_temp(base, "zsp-govern-*", context.allocator); err != nil {
		return false
	}
	names := [3]string{"relay", "a", "b"}
	for name, i in names {
		w.dirs[i], _ = filepath.join({w.root, name}) // the hosts keep them
		secret := device_secret(w.dirs[i]) or_return
		zsp.keyring_init(&w.keys[i], secret)
	}
	host_init(&w.hosts[0], {dir = w.dirs[0], relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}}) or_return
	bound, _ := net.bound_endpoint(w.hosts[0].listener)
	w.url = strings.concatenate({"ws://", net.endpoint_to_string(bound, context.temp_allocator)})
	w.urls[0] = w.url
	for i in 1 ..= 2 {
		host_init(&w.hosts[i], {dir = w.dirs[i], full = true, listen = net.Endpoint{net.IP4_Loopback, 0}}) or_return
	}
	return true
}

// Whether a space's node goes by the roster another's does: of this serial, and kept.
@(private = "file")
level :: proc(a, b: ^Space) -> bool {
	return a != nil && b != nil && a.node.staged == nil && b.node.staged == nil && a.node.roster.serial == b.node.roster.serial
}

// A owns a space, and pairs B with it as an application does: B's own device says its key, the application carries it
// to A however it likes, and A admits it. B then joins, syncs, is held to its grant, is made an admin and no longer, and
// is cut off; and what only an owner may do, an admin may not, nor anyone what only an admin may.
@(test)
govern_in_process :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, bare_world(t, &w))
	defer world_destroy(&w)
	ha, hb := &w.hosts[1], &w.hosts[2]
	a, made := space_create(ha)
	testing.expect_value(t, made, Govern_Error.None)
	if a == nil {
		return
	}
	w.space = a.node.space
	testing.expect(t, zsp.node_member(&a.node))
	name := string(hex.encode(w.space[:], context.temp_allocator))

	// A names the relay, which its node then dials, as the roster says; and a second scope, which B is given no part of.
	_, err := space_govern(a, Add_Relay{w.keys[0].device, w.url})
	testing.expect_value(t, err, Govern_Error.None)
	testing.expect(t, len(a.node.roster.relays) == 1 && a.node.roster.relays[0].url == space_url(w.url, name))
	_, err = space_govern(a, Add_Relay{w.keys[0].device, "not a url"})
	testing.expect_value(t, err, Govern_Error.Bad_Url)
	two: zsp.Scope
	two, err = space_govern(a, Add_Scope{})
	testing.expect_value(t, err, Govern_Error.None)
	testing.expect_value(t, two, zsp.Scope(2))
	_, err = space_govern(a, Admit{device_key(hb), 7, {.Read}})
	testing.expect_value(t, err, Govern_Error.No_Scope)
	_, err = space_govern(a, Admit{device_key(hb), 2, {.Read}})
	testing.expect_value(t, err, Govern_Error.Unsound) // only a signed scope may have readers who do not write

	// Paired: A admits B's key, carried to it, to scope 1.
	key := device_key(hb)
	testing.expect(t, string(key[:32]) == string(w.keys[2].device[:]) && string(key[32:]) == string(w.keys[2].signer[:]))
	_, err = space_govern(a, Admit{key, 1, {.Read, .Write, .Call}})
	testing.expect_value(t, err, Govern_Error.None)
	_, err = space_govern(a, Set_Subject{w.keys[2].device, "ann's phone"})
	testing.expect_value(t, err, Govern_Error.None)
	m := zsp.roster_member(&a.node.roster, w.keys[2].device)
	testing.expect(t, m != nil && zsp.member_rights(m, 1) == {.Read, .Write, .Call} && zsp.member_rights(m, 2) == {} && string(m.subject) == "ann's phone")

	// What cannot be signed is refused, saying why; and nothing changes.
	serial := a.node.roster.serial
	not_text := [2]byte{0xff, 0xfe}
	_, err = space_govern(a, Set_Subject{w.keys[2].device, string(not_text[:])})
	testing.expect_value(t, err, Govern_Error.Bad_Subject)
	_, err = space_govern(a, Admit{{}, 1, {.Read, .Write}}) // a point of small order: no device's
	testing.expect_value(t, err, Govern_Error.Bad_Key)
	huge := strings.repeat("x", zsp.MAX_ROSTER)
	defer delete(huge)
	_, err = space_govern(a, Set_Subject{w.keys[2].device, huge})
	testing.expect_value(t, err, Govern_Error.Too_Large)
	_, err = space_govern(a, nil)
	testing.expect_value(t, err, Govern_Error.No_Change)
	testing.expect_value(t, a.node.roster.serial, serial)
	_, err = space_create(&w.hosts[0])
	testing.expect_value(t, err, Govern_Error.Relay)

	// Something written before B came, for B to have once it joins.
	write :: proc(s: ^Space, scope: zsp.Scope, n: u64) -> bool {
		place: [24]byte
		zsp.put_u64(place[:], u64(scope) << 32 | 5)
		zsp.put_u64(place[8:], 5)
		zsp.put_u64(place[16:], n)
		id := zsp.node_id(&s.node, scope)
		body := []byte{1, 2, 3}
		return zsp.node_write(&s.node, {{id, zsp.PLACE, .Place, zsp.node_stamp(&s.node), place[:]}, {id, zsp.DATA, .Value, zsp.node_stamp(&s.node), body}})
	}
	held :: proc(s: ^Space, scope: zsp.Scope) -> int { // rows
		return zsp.store_range(&s.node.store, zsp.scope_lo(scope), zsp.scope_hi(scope)).count
	}
	testing.expect(t, write(a, 1, 1))
	testing.expect(t, write(a, 2, 1))

	// B joins as a running host does: it opens the space, and dials the relay, which it was told of with the space's id.
	b := space_open(hb, w.space)
	testing.expect(t, b != nil)
	if b == nil {
		return
	}
	testing.expect(t, dial(hb, b, w.keys[0].device, space_url(w.url, name)))
	testing.expect(t, world_run(&w, proc(w: ^World, _: rawptr) -> bool {
		a, b := world_space(w, 1), world_space(w, 2)
		return level(a, b) && zsp.node_member(&b.node) && held(b, 1) >= 1
	}), "B was not brought level with A")
	testing.expect_value(t, held(b, 2), 0) // what it was given no part of

	// B writes where it may, and A has it; where it may not, nothing is written.
	testing.expect(t, write(b, 1, 2))
	testing.expect(t, !write(b, 2, 2), "B wrote outside its grant")
	testing.expect(t, world_run(&w, proc(w: ^World, _: rawptr) -> bool {
		return held(world_space(w, 1), 1) >= 2
	}), "what B wrote did not reach A")

	// B is no admin: it may change nothing.
	other: zsp.Keyring
	secret: zsp.Key32
	secret[0] = 7
	zsp.keyring_init(&other, secret)
	defer zsp.keyring_destroy(&other)
	third: Device_Key
	copy(third[:32], other.device[:])
	copy(third[32:], other.signer[:])
	_, err = space_govern(b, Admit{third, 1, {.Read, .Write}})
	testing.expect_value(t, err, Govern_Error.Not_Admin)
	_, err = space_govern(b, Set_Admin{key, true})
	testing.expect_value(t, err, Govern_Error.Not_Admin)
	_, err = space_govern(hb.local, Add_Scope{})
	testing.expect_value(t, err, Govern_Error.Local)

	// Made an admin, it may admit others, and reads, writes and calls in every scope; but makes no owners or admins.
	_, err = space_govern(a, Set_Admin{key, true})
	testing.expect_value(t, err, Govern_Error.None)
	testing.expect(t, world_run(&w, proc(w: ^World, _: rawptr) -> bool {
		b := world_space(w, 2)
		return level(world_space(w, 1), b) && zsp.keyring_rules(&b.keys, &b.node.roster) && held(b, 2) >= 1
	}), "B was not made an admin")
	_, err = space_govern(b, Admit{third, 1, {.Read, .Write}})
	testing.expect_value(t, err, Govern_Error.None)
	_, err = space_govern(b, Add_Owner{third})
	testing.expect_value(t, err, Govern_Error.Not_Owner)
	_, err = space_govern(b, Set_Admin{third, true})
	testing.expect_value(t, err, Govern_Error.Not_Owner)
	_, err = space_govern(b, Revoke{w.keys[1].device, 0})
	testing.expect_value(t, err, Govern_Error.Owner_Kept)
	testing.expect(t, world_run(&w, proc(w: ^World, _: rawptr) -> bool {
		return level(world_space(w, 1), world_space(w, 2))
	}), "what B did as an admin did not reach A")
	testing.expect(t, zsp.roster_member(&a.node.roster, other.device) != nil)

	// And no longer.
	_, err = space_govern(a, Set_Admin{key, false})
	testing.expect_value(t, err, Govern_Error.None)
	testing.expect(t, world_run(&w, proc(w: ^World, _: rawptr) -> bool {
		b := world_space(w, 2)
		return level(world_space(w, 1), b) && !zsp.keyring_rules(&b.keys, &b.node.roster)
	}), "B was left an admin")
	_, err = space_govern(b, Revoke{other.device, 0})
	testing.expect_value(t, err, Govern_Error.Not_Admin)

	// The third, made an owner, is one for good.
	_, err = space_govern(a, Add_Owner{third})
	testing.expect_value(t, err, Govern_Error.None)
	m = zsp.roster_member(&a.node.roster, other.device)
	testing.expect(t, m != nil && m.owner && zsp.member_rights(m, 2) >= {.Read, .Write, .Call})
	_, err = space_govern(a, Revoke{other.device, 0})
	testing.expect_value(t, err, Govern_Error.Owner_Kept)

	// B revoked: it is cut off, told by the roster that it no longer belongs, and given nothing written after.
	_, err = space_govern(a, Revoke{w.keys[2].device, 0})
	testing.expect_value(t, err, Govern_Error.None)
	testing.expect(t, world_run(&w, proc(w: ^World, _: rawptr) -> bool {
		return !zsp.node_member(&world_space(w, 2).node)
	}), "B was not cut off")
	testing.expect(t, !write(b, 1, 3), "B wrote once revoked")
	before := held(b, 1)
	testing.expect(t, write(a, 1, 4))
	testing.expect(t, world_run(&w, proc(w: ^World, _: rawptr) -> bool {
		return held(world_space(w, 0), 1) >= held(world_space(w, 1), 1) // the relay has it
	}))
	world_run(&w, proc(w: ^World, _: rawptr) -> bool {return false}, within = 300 * time.Millisecond) // as long again, for B to be given it
	testing.expect_value(t, held(b, 1), before)
	_, err = space_govern(b, Add_Scope{})
	testing.expect_value(t, err, Govern_Error.Not_Member)
}

// With no node running there, a device's directory is governed as zspd's commands govern it: kept, for the node to read.
@(test)
govern_a_directory :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-govern-dir-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(root)
	defer os.remove_all(root)
	dir, other := file_in(root, "a"), file_in(root, "b")
	space, made := dir_create(dir)
	testing.expect_value(t, made, Govern_Error.None)
	_, made = dir_create(dir)
	testing.expect_value(t, made, Govern_Error.Space_Exists)
	key, ok := dir_device_key(other)
	testing.expect(t, ok)
	scope, gerr := dir_govern(dir, Add_Scope{signed = true})
	testing.expect_value(t, gerr, Govern_Error.None)
	testing.expect_value(t, scope, zsp.Scope(2))
	_, gerr = dir_govern(dir, Admit{key, 2, {.Read}})
	testing.expect_value(t, gerr, Govern_Error.None)
	_, gerr = dir_govern(dir, Revoke{zsp.Key32{}, 9})
	testing.expect_value(t, gerr, Govern_Error.No_Scope)
	r, rerr := dir_roster(dir)
	testing.expect_value(t, rerr, Govern_Error.None)
	defer zsp.roster_destroy(&r)
	device: zsp.Key32
	copy(device[:], key[:32])
	m := zsp.roster_member(&r, device)
	testing.expect(t, m != nil && zsp.member_rights(m, 2) == {.Read} && zsp.member_rights(m, 1) == {})
	// The other device is no admin of it: given the roster, it may change nothing.
	data, read := read_file(file_in(file_in(dir, string(hex.encode(space[:], context.temp_allocator))), "roster"), context.temp_allocator)
	testing.expect(t, read)
	testing.expect_value(t, dir_peer(other, data), Govern_Error.None)
	_, gerr = dir_govern(other, Add_Scope{})
	testing.expect_value(t, gerr, Govern_Error.Not_Admin)
	testing.expect_value(t, dir_peer(other, data[:10]), Govern_Error.Unsound)
}
