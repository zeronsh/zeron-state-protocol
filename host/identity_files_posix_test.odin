#+build !windows
package host

import "core:crypto"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../tests/testlog"
import "../zsp"

// What a space keeps beside its store, its keys and its roster, read as a space opens and kept anew as they change, and
// one that could not be read: not taken for none, as it was, the space going on without it and keeping what it learnt
// next in its place, the keys learnt before (and all sealed under them) or the roster's changes since lost for good. The
// space does not open, saying so, and leaves it as it is; and once it can be read, it opens holding it.

@(private = "file")
Kept :: struct {
	dir:    string, // the host's
	space:  zsp.Key32,
	at:     string, // the space's directory
	keys:   []byte,
	roster: []byte,
}

// A space of this device's making, its roster and keys kept as a node keeps them, and let go of.
@(private = "file")
kept_space :: proc(t: ^testing.T) -> (k: Kept) {
	base, _ := os.temp_directory(context.temp_allocator)
	err: os.Error
	k.dir, err = os.make_directory_temp(base, "zsp-kept-*", context.allocator)
	testing.expect(t, err == nil)
	secret, made := device_secret(k.dir)
	testing.expect(t, made)
	root: zsp.Key32
	crypto.rand_bytes(root[:])
	k.space = zsp.ed25519_public(root)
	keys: zsp.Keyring
	zsp.keyring_init(&keys, secret)
	defer zsp.keyring_destroy(&keys)
	none: zsp.Roster
	d := zsp.draft_from(&none, now_ms() << 16)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, keys.device, keys.signer, home, {.Read, .Write, .Call}).owner = true
	ok: bool
	k.roster, ok = zsp.roster_sign(&keys, root, &d)
	testing.expect(t, ok)
	k.keys = slice.clone(zsp.keyring_save(&keys)) // out of temporary memory, which what is opened below may let go of
	h: Host
	if !testing.expect(t, host_init(&h, {dir = k.dir, full = true})) {
		return
	}
	defer host_destroy(&h)
	s := space_open(&h, k.space)
	if !testing.expect(t, s != nil) {
		return
	}
	k.at = strings.clone(s.dir)
	testing.expect(t, file_disk_make(&s.disk)) // which makes its directory, as keeping anything there does
	_, kept := roster_keep(k.at, k.space, k.roster)
	testing.expect(t, kept)
	testing.expect(t, save(file_in(k.at, "keys"), k.keys))
	return
}

@(private = "file")
kept_destroy :: proc(k: ^Kept) {
	os.remove_all(k.dir)
	delete(k.dir)
	delete(k.at)
	delete(k.keys)
	delete(k.roster)
}

// Whether the space opens on a host started in its directory; and if it does, whether it holds its roster.
@(private = "file")
opens :: proc(t: ^testing.T, k: ^Kept) -> (opened, member: bool) {
	h: Host
	if !testing.expect(t, host_init(&h, {dir = k.dir, full = true})) {
		return
	}
	defer host_destroy(&h)
	s := space_open(&h, k.space)
	if s == nil {
		return
	}
	return true, zsp.node_member(&s.node)
}

// Makes the file at `path` unreadable, `how`: by its mode, or by a directory in its place. Returns how to undo that.
@(private = "file")
unreadable :: proc(t: ^testing.T, path, how: string) -> (undo: proc(t: ^testing.T, path: string)) {
	switch how {
	case "mode":
		testing.expect(t, posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {}) == .OK)
		return proc(t: ^testing.T, path: string) {
			testing.expect(t, posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR}) == .OK)
		}
	case "directory":
		aside := strings.concatenate({path, ".aside"}, context.temp_allocator)
		testing.expect(t, os.rename(path, aside) == nil)
		testing.expect(t, os.make_directory(path) == nil) // which opens, and reads EISDIR
		return proc(t: ^testing.T, path: string) {
			testing.expect(t, os.remove(path) == nil)
			testing.expect(t, os.rename(strings.concatenate({path, ".aside"}, context.temp_allocator), path) == nil)
		}
	}
	unreachable()
}

@(test)
space_with_unreadable_keys_or_roster_does_not_open :: proc(t: ^testing.T) {
	for name in ([]string{"keys", "roster", "roster.old"}) {
		for how in ([]string{"mode", "directory"}) {
			if how == "mode" && posix.geteuid() == 0 {
				continue // root may read what its mode says it may not
			}
			k := kept_space(t)
			defer kept_destroy(&k)
			path := file_in(k.at, name)
			if name == "roster.old" {
				testing.expect(t, save(path, k.roster)) // as one kept before the roster
			}
			was, _ := read_file(path, context.temp_allocator)
			undo := unreadable(t, path, how)
			{
				heard: testlog.Quiet
				defer testlog.destroy(&heard)
				context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
				opened, _ := opens(t, &k)
				testing.expectf(t, !opened, "the space opened, its %s unreadable (%s)", name, how)
				testing.expectf(t, testlog.heard(&heard, "could not be read"), "its %s unreadable (%s), and nothing said so: %s", name, how, testlog.kept(&heard))
			}
			undo(t, path)
			now, _ := read_file(path, context.temp_allocator)
			testing.expectf(t, string(now) == string(was), "the space's %s was replaced while it could not be read (%s)", name, how)
			opened, member := opens(t, &k)
			testing.expectf(t, opened && member, "once its %s can be read again (%s), the space opens: %v, holding its roster: %v", name, how, opened, member)
			keys, _ := read_file(file_in(k.at, "keys"), context.temp_allocator)
			testing.expectf(t, string(keys) == string(k.keys), "the space's keys are not those kept, after its %s was unreadable (%s)", name, how)
		}
	}
}

// Keys kept that are not sound, as a disk that failed may leave them, are no keys either: kept anew in their place by
// the next keys learnt, all learnt before them would be lost.
@(test)
space_with_unsound_keys_does_not_open :: proc(t: ^testing.T) {
	k := kept_space(t)
	defer kept_destroy(&k)
	path := file_in(k.at, "keys")
	testing.expect(t, save(path, k.keys[:10]))
	{
		heard: testlog.Quiet
		defer testlog.destroy(&heard)
		context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
		opened, _ := opens(t, &k)
		testing.expect(t, !opened, "the space opened, its keys not sound")
	}
	now, _ := read_file(path, context.temp_allocator)
	testing.expect(t, string(now) == string(k.keys[:10]), "the space's keys were replaced")
}

// A roster kept anew, by a node or by `zspd join`, in place of one that could not be read: which may be newer, and
// would be undone, as who was let go of since. It fails, and the one there is left as it is.
@(test)
roster_not_kept_in_place_of_one_unread :: proc(t: ^testing.T) {
	for how in ([]string{"mode", "directory"}) {
		if how == "mode" && posix.geteuid() == 0 {
			continue
		}
		k := kept_space(t)
		defer kept_destroy(&k)
		path := file_in(k.at, "roster")
		undo := unreadable(t, path, how)
		{
			heard: testlog.Quiet
			defer testlog.destroy(&heard)
			context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
			_, ok := roster_keep(k.at, k.space, k.roster)
			testing.expectf(t, !ok, "a roster was kept in place of one that could not be read (%s)", how)
		}
		undo(t, path)
		now, _ := read_file(path, context.temp_allocator)
		testing.expectf(t, string(now) == string(k.roster), "the roster was replaced while it could not be read (%s)", how)
	}
}
