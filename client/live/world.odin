package live

import "core:crypto"
import "core:encoding/hex"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "../../host"
import "../../zsp"

// A relay and two devices, A and B, in this process and on this thread's loop, over loopback: what the clients are tested
// against in process, as end_to_end.py's two zspd and their relay are over WebSockets. A owns the space; B is admitted to
// scope 1, and to scope 2, which is signed, with the right to vouch. A goes by "ann" and B by "bob".
//
// Each host lets in a local client by its credential (`credential`): "all" may do anything anywhere; "one" may read,
// write and call in scope 1 alone; anything else is refused.
World :: struct {
	root:  string, // a directory of its own, removed after
	hosts: [3]host.Host, // the relay, A, B
	keys:  [3]zsp.Keyring,
	dirs:  [3]string,
	space: zsp.Key32,
	up:    [3]bool,
}

ONE_SCOPE :: "one"
ALL :: "all"

@(private)
GRANTS_ALL := []zsp.Grant{{scope = 0, rights = {.Read, .Write, .Call}}}
@(private)
GRANTS_ONE := []zsp.Grant{{scope = 1, rights = {.Read, .Write, .Call}}}

credential :: proc(_: rawptr, s: ^zsp.Session, credential: []byte) {
	if s.role != .Open {
		zsp.session_accept(s)
		return
	}
	switch string(credential) {
	case ALL:
		zsp.session_accept(s, GRANTS_ALL)
	case ONE_SCOPE:
		zsp.session_accept(s, GRANTS_ONE)
	case:
		zsp.session_refuse(s)
	}
}

world_init :: proc(w: ^World) -> bool {
	base, terr := os.temp_directory(context.temp_allocator)
	if terr != nil {
		return false
	}
	err: os.Error
	w.root, err = os.make_directory_temp(base, "zsp-client-*", context.allocator)
	if err != nil {
		return false
	}
	names := [3]string{"relay", "a", "b"}
	for name, i in names {
		w.dirs[i], _ = filepath.join({w.root, name})
		secret := host.device_secret(w.dirs[i]) or_return
		zsp.keyring_init(&w.keys[i], secret)
	}
	root: zsp.Key32
	crypto.rand_bytes(root[:])
	w.space = zsp.ed25519_public(root)
	none: zsp.Roster
	d := zsp.draft_from(&none, host.now_ms() << 16)
	one := zsp.draft_scope(&d)
	signed := zsp.draft_scope(&d, {.Signed})
	a := zsp.draft_grant(&d, w.keys[1].device, w.keys[1].signer, one, {.Read, .Write, .Call})
	a.owner = true
	zsp.draft_grant(&d, w.keys[1].device, w.keys[1].signer, signed, {.Read, .Write, .Call})
	zsp.draft_grant(&d, w.keys[2].device, w.keys[2].signer, one, {.Read, .Write, .Call})
	zsp.draft_grant(&d, w.keys[2].device, w.keys[2].signer, signed, {.Read, .Write, .Call, .Vouch})
	for &m in d.members {
		m.subject = transmute([]byte)string("ann" if m.device == w.keys[1].device else "bob")
	}
	roster := zsp.roster_sign(&w.keys[1], root, &d, context.temp_allocator) or_return
	name := string(hex.encode(w.space[:], context.temp_allocator))
	for i in 1 ..= 2 {
		dir, _ := filepath.join({w.dirs[i], name}, context.temp_allocator)
		if os.make_directory_all(dir) != nil {
			return false
		}
		at, _ := filepath.join({dir, "roster"}, context.temp_allocator)
		host.save(at, roster) or_return
	}
	host.host_init(&w.hosts[0], {dir = w.dirs[0], relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}}) or_return
	w.up[0] = true
	bound, _ := net.bound_endpoint(w.hosts[0].listener)
	url := strings.concatenate({"ws://", net.endpoint_to_string(bound, context.temp_allocator), "/", name}, context.temp_allocator)
	for i in 1 ..= 2 {
		host.host_init(&w.hosts[i], {dir = w.dirs[i], full = true, authenticate = credential}) or_return
		w.up[i] = true
		if host.space_open(&w.hosts[i], w.space) == nil {
			return false
		}
		host.dial(&w.hosts[i], w.hosts[i].spaces[0], w.keys[0].device, url) or_return
	}
	return true
}

world_destroy :: proc(w: ^World) {
	for i := 2; i >= 0; i -= 1 {
		if w.up[i] {
			host.host_destroy(&w.hosts[i])
		}
	}
	for &k in w.keys {
		zsp.keyring_destroy(&k)
	}
	if w.root != "" {
		os.remove_all(w.root)
	}
	delete(w.root)
	for d in w.dirs {
		delete(d)
	}
}

// One turn of every host on the loop, which they share: each settles, and the loop waits for the soonest of what they
// wait for, `most` at most.
world_turn :: proc(data: rawptr, most: time.Duration) -> bool {
	w := (^World)(data)
	last := -1
	for up, i in w.up {
		if up {
			last = i
		}
	}
	for i in 0 ..< last {
		if w.up[i] && !host.host_turn(&w.hosts[i], 0) {
			return false
		}
	}
	return last < 0 || host.host_turn(&w.hosts[last], most)
}
