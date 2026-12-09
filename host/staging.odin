package host

import "core:crypto"
import "core:encoding/hex"
import "core:strings"

STAGING_SUFFIX :: ".new"
@(private)
STAGING_DRAWN :: 32
@(private)
STAGING_TRIES :: 8

@(private, thread_local)
staging_random: proc(into: []byte)

@(private)
staging_name :: proc(path: string) -> string {
	drawn: [STAGING_DRAWN / 2]byte
	if staging_random != nil {
		staging_random(drawn[:])
	} else {
		crypto.rand_bytes(drawn[:])
	}
	return strings.concatenate({path, ".", string(hex.encode(drawn[:], context.temp_allocator)), STAGING_SUFFIX}, context.temp_allocator)
}

@(private)
staging_named :: proc(name: string) -> bool {
	if len(name) <= 1 + STAGING_DRAWN + len(STAGING_SUFFIX) || !strings.has_suffix(name, STAGING_SUFFIX) {
		return false
	}
	at := len(name) - len(STAGING_SUFFIX) - STAGING_DRAWN
	if name[at - 1] != '.' {
		return false
	}
	for c in transmute([]byte)name[at:][:STAGING_DRAWN] {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

staging_clear :: proc(dir: string) {
	for name in dir_names(dir) {
		if staging_named(name) {
			staging_remove_unheld(file_in(dir, name))
		}
	}
}
