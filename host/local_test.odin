package host

import "core:crypto"
import "core:encoding/hex"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import "../tests/testlog"
import "../zsp"

// Every file under a directory, by its path, with what it holds.
@(private = "file")
files_under :: proc(dir: string, into: ^map[string]string) {
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for e in entries {
		if e.type == .Directory {
			files_under(e.fullpath, into)
		} else {
			data, _ := os.read_entire_file(e.fullpath, context.temp_allocator)
			into[strings.clone(e.fullpath, context.temp_allocator)] = string(data)
		}
	}
}

// A local space that will not open, its roster not sound, or it made by another key than this device's (the key
// replaced, and local/ kept), is refused, and said, naming the directory to remove: the device's space opens and goes
// on all the same, a local client is turned away, and nothing of the local space is changed, removed or made again.
@(test)
a_local_space_that_will_not_open_leaves_the_space_open :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test, keep = true) // the refusal, as it is meant to be said
	Case :: enum {
		Not_Sound,
		Another_Key,
	}
	for c in Case {
		base, _ := os.temp_directory(context.temp_allocator)
		root, err := os.make_directory_temp(base, "zsp-local-*", context.temp_allocator)
		testing.expect(t, err == nil)
		defer os.remove_all(root)
		dir, _ := filepath.join({root, "device"}, context.temp_allocator)
		secret, made := device_secret(dir)
		testing.expect(t, made)
		// A space this device owns, as zspd create makes.
		k: zsp.Keyring
		zsp.keyring_init(&k, secret)
		defer zsp.keyring_destroy(&k)
		space_root: zsp.Key32
		crypto.rand_bytes(space_root[:])
		space := zsp.ed25519_public(space_root)
		none: zsp.Roster
		d := zsp.draft_from(&none, now_ms() << 16)
		zsp.draft_grant(&d, k.device, k.signer, zsp.draft_scope(&d), {.Read, .Write, .Call}).owner = true
		roster, signed := zsp.roster_sign(&k, space_root, &d, context.temp_allocator)
		testing.expect(t, signed)
		space_dir := file_in(dir, string(hex.encode(space[:], context.temp_allocator)))
		testing.expect(t, os.make_directory_all(space_dir) == nil)
		testing.expect(t, save(file_in(space_dir, "roster"), roster))
		// Its first run, which makes the local space.
		h: Host
		testing.expect(t, host_init(&h, {dir = dir, full = true}))
		testing.expect(t, space_open(&h, space) != nil && h.local != nil, "no local space at the first run")
		host_destroy(&h)
		at := file_in(dir, LOCAL_DIR)
		switch c {
		case .Not_Sound:
			testing.expect(t, save(file_in(at, "roster"), transmute([]byte)string("ZSPRST and not a roster at all, not one bit of it")))
		case .Another_Key:
			// One this device had under a key since replaced: made beside it, and put in its place.
			other, _ := filepath.join({root, "before"}, context.temp_allocator)
			before: zsp.Key32
			crypto.rand_bytes(before[:])
			testing.expect(t, os.make_directory_all(other) == nil)
			_, had := local_ensure(other, before)
			testing.expect(t, had)
			testing.expect(t, os.remove_all(at) == nil)
			testing.expect(t, os.rename(file_in(other, LOCAL_DIR), at) == nil)
		}
		kept := make(map[string]string, context.temp_allocator)
		files_under(at, &kept)
		testing.expect(t, len(kept) > 0)
		// zspd join's, and the like: said, and no other made in its place.
		_, ensured := local_ensure(dir, secret)
		testing.expectf(t, !ensured, "%v: taken for the device's local space", c)
		// And the next run: the device's space opens, and the local space does not, and is not tried again.
		next: Host
		testing.expect(t, host_init(&next, {dir = dir, full = true}))
		testing.expectf(t, space_open(&next, space) != nil, "%v: the device's space did not open for its local one", c)
		testing.expectf(t, next.local == nil && next.local_refused, "%v: the local space opened", c)
		testing.expect(t, local_open(&next) == nil && next.local == nil)
		testing.expectf(t, testlog.heard(&q, strings.concatenate({"remove ", at}, context.temp_allocator)), "%v: not said which directory to remove", c)
		host_destroy(&next)
		now := make(map[string]string, context.temp_allocator)
		files_under(at, &now)
		testing.expectf(t, len(now) == len(kept), "%v: %d files in the local space, of %d", c, len(now), len(kept))
		for path, data in kept {
			testing.expectf(t, now[path] == data, "%v: %s was changed", c, path)
		}
	}
}

// The device's local space is never dialled, nor called out of: dial and host_call refuse it, and a relay that is there to
// be dialled hears nothing of it.
@(test)
the_local_space_is_never_dialled :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test) // the refusal, as it is meant to be said
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = false))
	h := &w.hosts[1]
	local := h.local
	testing.expect(t, local != nil, "no local space beside the space")
	if local == nil {
		return
	}
	dialers := len(h.dialers)
	testing.expect(t, !dial(h, local, w.keys[0].device, w.urls[0]), "the local space was dialled")
	testing.expect(t, !dial(h, local, w.keys[0].device, w.urls[0], pinned = false))
	testing.expect_value(t, len(h.dialers), dialers)
	for d in h.dialers {
		testing.expect(t, d.space != local, "a dialer of the local space")
	}
	testing.expect_value(t, host_call(local, w.keys[2].device, 1, "anything", nil, nil), 0)
	world_run(&w, proc(w: ^World, _: rawptr) -> bool {return false}, within = time.Second)
	relay := &w.hosts[0]
	for s in relay.spaces {
		testing.expect(t, s.node.space != local.node.space, "the relay heard of the local space")
	}
	name := string(hex.encode(local.node.space[:], context.temp_allocator))
	testing.expect(t, !os.exists(file_in(w.dirs[0], name)), "the relay keeps the local space")
}
