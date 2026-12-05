package host

import "core:crypto"
import "../zsp"

// A device's local space: one of its own, beside whatever space it is of, kept in <dir>/local, whose only member is
// this device. What is written there never leaves it: no relay is named in its roster, nobody else is in it, and the
// host neither dials, links, beacons nor routes for it, for it is no space of h.spaces (see local_open). It is for what
// is this device's alone, as what a user has open on it, and drafts: stored, asked and watched as any space is, and as
// durable.
//
// A local client asks for it by its Hello (Hello_Flags.local), through the same listener and token as the device's
// space, and is told so by the node's Hello, which an older node, binding it to the device's space instead, would not
// say: the client goes no further then.

LOCAL_DIR :: "local"

// The local space of the device whose directory this is: its id, and it made, with this device its owner and only
// member, in scope 1, if there certainly is none. To be called holding the directory (see hold.odin), as a node
// running there or a command changing it does. One whose roster could not be read is not none: it is left as it is,
// and false.
@(require_results)
local_ensure :: proc(dir: string, secret: zsp.Key32) -> (id: zsp.Key32, ok: bool) {
	at := file_in(dir, LOCAL_DIR)
	path := file_in(at, "roster")
	switch kept, read := read_file_said(path, context.temp_allocator); read {
	case .Read:
		if len(kept) >= 38 {
			copy(id[:], kept[6:38])
			if _, sound := zsp.roster_claims(kept, id); sound {
				return id, true
			}
		}
		report(.Error, path, " is not a roster: it is left as it is, and the local space does not open (see README.md, on a store that will not open)")
		return
	case .Failed:
		report(.Error, path, " could not be read: it is left as it is, and the local space does not open (see README.md, on a store that will not open)")
		return
	case .Absent:
	}
	root: zsp.Key32
	crypto.rand_bytes(root[:])
	defer crypto.zero_explicit(&root, size_of(root))
	id = zsp.ed25519_public(root)
	k: zsp.Keyring
	zsp.keyring_init(&k, secret)
	defer zsp.keyring_destroy(&k)
	none: zsp.Roster
	d := zsp.draft_from(&none, now_ms() << 16)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, k.device, k.signer, home, {.Read, .Write, .Call}).owner = true
	bytes := zsp.roster_sign(&k, root, &d, context.temp_allocator) or_return
	store := dir_hold(at) or_return // which makes it; and as whoever keeps a store there holds it
	defer dir_unlock(store)
	// Written last, and whole: until it is, there is no local space here, and the next try makes one afresh.
	save(path, bytes) or_return
	return id, true
}

// Opens the device's local space beside its others, made if there is none: h.local. Never on a relay. Nil, said
// through report, if it could not be.
local_open :: proc(h: ^Host) -> ^Space {
	if h.relay {
		return nil
	}
	if h.local != nil {
		return h.local
	}
	id, ok := local_ensure(h.dir, h.secret)
	if !ok {
		return nil
	}
	s := space_load(h, id, file_in(h.dir, LOCAL_DIR), local = true)
	if s == nil {
		return nil
	}
	if !zsp.node_member(&s.node) {
		report(.Error, "this device is not the owner of the local space in ", s.dir, ": it does not open")
		space_close(s)
		return nil
	}
	h.local = s
	return s
}

// Of the local space: a local client, and nobody else, whatever the host's own authentication would say.
@(private)
local_authenticate :: proc(data: rawptr, s: ^zsp.Session, credential: []byte) {
	if s.role != .Open {
		zsp.session_refuse(s)
		return
	}
	space_authenticate(data, s, credential)
}
