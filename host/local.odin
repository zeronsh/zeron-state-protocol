package host

import "core:crypto"
import "core:encoding/hex"
import "core:os"
import "core:path/filepath"
import "../zsp"

LOCAL_DIR :: "local"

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
	store := dir_hold(at) or_return
	defer dir_unlock(store)
	save(file_in(at, LOCAL_MARK), hex.encode(k.device[:], context.temp_allocator)) or_return
	save(path, bytes) or_return
	return id, true
}

LOCAL_MARK :: "local-space"

DEVICE_KEYS :: [?]string{"device.key", "device.0", "device.1"}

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

@(private)
local_refused_say :: proc(at, why: string) {
	report(.Error, "the device's local space in ", at, " ", why, ": it is left as it is and does not open, and the device's space goes on without it. To have a new one made, remove ", at, ", and all it holds with it")
}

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

@(private)
local_authenticate :: proc(data: rawptr, s: ^zsp.Session, credential: []byte) {
	if s.role != .Open {
		zsp.session_refuse(s)
		return
	}
	space_authenticate(data, s, credential)
}
