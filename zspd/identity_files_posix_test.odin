#+build !windows
package main

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../host"

// The token local clients present, and the relay a device keeps its space through, as zspd keeps them: one that could
// not be read is not none. The token is not made anew in place of one a client may have, nor does a node start
// without its relay, quietly, keeping nothing there; and each is left as it is.

@(private = "file")
unreadable :: proc(t: ^testing.T, path, how: string) {
	switch how {
	case "mode":
		testing.expect(t, posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {}) == .OK)
	case "directory":
		testing.expect(t, os.rename(path, strings.concatenate({path, ".aside"}, context.temp_allocator)) == nil)
		testing.expect(t, os.make_directory(path) == nil) // which opens, and reads EISDIR
	}
}

@(private = "file")
readable :: proc(t: ^testing.T, path, how: string) {
	switch how {
	case "mode":
		testing.expect(t, posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR}) == .OK)
	case "directory":
		testing.expect(t, os.remove(path) == nil)
		testing.expect(t, os.rename(strings.concatenate({path, ".aside"}, context.temp_allocator), path) == nil)
	}
}

@(test)
token_unreadable_is_not_made_anew :: proc(t: ^testing.T) {
	for how in ([]string{"mode", "directory"}) {
		if how == "mode" && posix.geteuid() == 0 {
			continue // root may read what its mode says it may not
		}
		base, _ := os.temp_directory(context.temp_allocator)
		dir, err := os.make_directory_temp(base, "zspd-token-*", context.allocator)
		testing.expect(t, err == nil)
		defer delete(dir)
		defer os.remove_all(dir)
		first := local_token(dir)
		defer delete(first)
		testing.expect(t, first != "")
		path := in_dir(dir, "token")
		unreadable(t, path, how)
		again := local_token(dir)
		testing.expectf(t, again == "", "a token was had while it could not be read (%s)", how)
		readable(t, path, how)
		kept, _ := host.read_file(path, context.temp_allocator)
		testing.expectf(t, string(kept) == first, "the token was replaced while it could not be read (%s)", how)
	}
}

// A token there, as one made by another meanwhile, is the token: never one made in its place.
@(test)
token_made_once :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zspd-token-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := in_dir(dir, "token")
	testing.expect(t, host.save(path, transmute([]byte)string("theirs")))
	token := local_token(dir)
	defer delete(token)
	testing.expect_value(t, token, "theirs")
}

@(test)
relay_file_unreadable_fails_the_start :: proc(t: ^testing.T) {
	for how in ([]string{"mode", "directory"}) {
		if how == "mode" && posix.geteuid() == 0 {
			continue
		}
		base, _ := os.temp_directory(context.temp_allocator)
		dir, err := os.make_directory_temp(base, "zspd-relay-*", context.allocator)
		testing.expect(t, err == nil)
		defer delete(dir)
		defer os.remove_all(dir)
		_, _, have, sound := kept_relay(dir)
		testing.expect(t, sound && !have, "no relay file, and so no relay")
		key := "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
		line := strings.concatenate({key, " ws://127.0.0.1:1/", key}, context.temp_allocator)
		path := in_dir(dir, "relay")
		testing.expect(t, host.save(path, transmute([]byte)line))
		_, url, had, read := kept_relay(dir)
		testing.expect(t, read && had && url == strings.concatenate({"ws://127.0.0.1:1/", key}, context.temp_allocator))
		delete(url)
		unreadable(t, path, how)
		_, _, _, sound = kept_relay(dir)
		testing.expectf(t, !sound, "a relay file that could not be read was taken for none (%s)", how)
		readable(t, path, how)
	}
}
