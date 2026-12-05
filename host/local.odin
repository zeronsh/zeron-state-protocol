package host

import "core:crypto"
import "core:encoding/hex"
import "core:os"
import "core:path/filepath"
import "../zsp"

// A device's local space: one of its own, beside whatever space it is of, kept in <dir>/local, whose only member is
// this device. What is written there never leaves it: no relay is named in its roster, nobody else is in it, and the
// host neither dials, links, beacons nor routes for it, for it is no space of h.spaces (see local_open), and dial and
// host_call refuse it. It is for what is this device's alone, as what a user has open on it, and drafts: stored, asked
// and watched as any space is, and as durable.
//
// A local client asks for it by its Hello (Hello_Flags.local), through the same listener and token as the device's
// space, and is told so by the node's Hello, which an older node, binding it to the device's space instead, would not
// say: the client goes no further then.
//
// One that will not open, as one whose roster cannot be read or is not sound, or one made by another key than this
// device's (the key replaced, the local space kept), is refused, and said, naming the directory to remove: the
// device's space goes on without it, and nothing of it is changed, removed or made again.

LOCAL_DIR :: "local"

// The local space of the device whose directory this is: its id, and it made, with this device its owner and only
// member, in scope 1, if there certainly is none. To be called holding the directory (see hold.odin), as a node
// running there or a command changing it does. One there that could not be read, is not sound, or is not this
// device's, is not none: it is left as it is, said, and false.
@(require_results)
local_ensure :: proc(dir: string, secret: zsp.Key32) -> (id: zsp.Key32, ok: bool) {
	at := file_in(dir, LOCAL_DIR)
	path := file_in(at, "roster")
	k: zsp.Keyring
	zsp.keyring_init(&k, secret)
	defer zsp.keyring_destroy(&k)
	switch kept, read := read_file_said(path, context.temp_allocator); read {
	case .Read:
		if len(kept) < 38 {
			local_refused_say(at, "has a roster that is not sound")
			return
		}
		copy(id[:], kept[6:38])
		r, sound := zsp.roster_parse(kept, id)
		defer zsp.roster_destroy(&r)
		if !sound {
			local_refused_say(at, "has a roster that is not sound")
			return
		}
		// Known before its store is opened, which would be to change what is another's.
		if m := zsp.roster_member(&r, k.device); m == nil || !m.owner {
			local_refused_say(at, "was made by another key than this device's (as one it had before its key was replaced)")
			return
		}
		return id, true
	case .Failed:
		local_refused_say(at, "has a roster that could not be read")
		return
	case .Absent:
	}
	root: zsp.Key32
	crypto.rand_bytes(root[:])
	defer crypto.zero_explicit(&root, size_of(root))
	id = zsp.ed25519_public(root)
	none: zsp.Roster
	d := zsp.draft_from(&none, now_ms() << 16)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, k.device, k.signer, home, {.Read, .Write, .Call}).owner = true
	bytes := zsp.roster_sign(&k, root, &d, context.temp_allocator) or_return
	store := dir_hold(at) or_return // which makes it; and as whoever keeps a store there holds it
	defer dir_unlock(store)
	// Marked first, as the web's are (web/src/node.ts, LOCAL_MARK): nothing here is opened as a device from then on.
	save(file_in(at, LOCAL_MARK), hex.encode(k.device[:], context.temp_allocator)) or_return
	// Written last, and whole: until it is, there is no local space here, and the next try makes one afresh.
	save(path, bytes) or_return
	return id, true
}

// What says a directory is a device's local space, zspd's or the web's: a file of this name in it, saying the device's id
// in hex, made before anything else there. One made before there was a mark is known by its parent (local_dir).
LOCAL_MARK :: "local-space"

// The files a device's directory has its key in: zspd's, and those of a device of the web's package in Node (its store's
// two copies of what it keeps, web/src/store.ts).
DEVICE_KEYS :: [?]string{"device.key", "device.0", "device.1"}

// Whether a directory is, or may be, a device's local space, zspd's or the web's, as both have it: marked as one, or in a
// device's directory, as every local space is (and nothing else there is to be opened as a device). Such a one is never
// opened as a device of its own, which could then be joined to a space and dial its relays, or beacon: zspd refuses it,
// whatever it is asked to do there, and so does the web's package in Node (web/src/node.ts, notLocal).
@(require_results)
local_dir :: proc(dir: string) -> bool {
	if os.exists(file_in(dir, LOCAL_MARK)) {
		return true
	}
	clean, _ := filepath.clean(dir, context.temp_allocator)
	parent, _ := filepath.split(clean)
	for name in DEVICE_KEYS {
		if os.exists(file_in(parent, name)) {
			return true
		}
	}
	return false
}

// Says that the local space in `at` does not open, why, and what to do.
@(private)
local_refused_say :: proc(at, why: string) {
	report(.Error, "the device's local space in ", at, " ", why, ": it is left as it is and does not open, and the device's space goes on without it. To have a new one made, remove ", at, ", and all it holds with it")
}

// Opens the device's local space beside its others, made if there is none: h.local. Never on a relay. Nil, said
// through report, if it could not be, and not tried again: the device's space goes on without it.
local_open :: proc(h: ^Host) -> ^Space {
	if h.relay || h.local_refused {
		return nil
	}
	if h.local != nil {
		return h.local
	}
	id, ok := local_ensure(h.dir, h.secret)
	if !ok {
		h.local_refused = true
		return nil
	}
	at := file_in(h.dir, LOCAL_DIR)
	s := space_load(h, id, at, local = true)
	if s == nil {
		local_refused_say(at, "could not be opened (as said above)")
		h.local_refused = true
		return nil
	}
	if !zsp.node_member(&s.node) {
		local_refused_say(at, "is not this device's")
		h.local_refused = true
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
