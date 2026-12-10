package zsp

import "core:crypto"
import "core:crypto/sha2"

sha256 :: proc(parts: ..[]byte) -> (out: Key32) {
	ctx: sha2.Context_256 = ---
	sha2.init_256(&ctx)
	for p in parts {
		sha2.update(&ctx, p)
	}
	sha2.final(&ctx, out[:])
	return
}

hmac256 :: proc(key: []byte, parts: ..[]byte) -> (out: Key32) {
	assert(len(key) <= 64)
	ipad, opad: [64]byte
	inner: Key32
	defer {
		crypto.zero_explicit(&ipad, size_of(ipad))
		crypto.zero_explicit(&opad, size_of(opad))
		crypto.zero_explicit(&inner, size_of(inner))
	}
	copy(ipad[:], key)
	copy(opad[:], key)
	for i in 0 ..< 64 {
		ipad[i] ~= 0x36
		opad[i] ~= 0x5c
	}
	ctx: sha2.Context_256 = ---
	sha2.init_256(&ctx)
	sha2.update(&ctx, ipad[:])
	for p in parts {
		sha2.update(&ctx, p)
	}
	sha2.final(&ctx, inner[:])
	return sha256(opad[:], inner[:])
}

hkdf256 :: proc(salt, secret, info: []byte) -> Key32 {
	zero: Key32
	prk := hmac256(salt if salt != nil else zero[:], secret)
	defer crypto.zero_explicit(&prk, size_of(prk))
	return hmac256(prk[:], info, {1})
}

@(private, thread_local)
compare_secret: proc "contextless" (a, b: []byte) -> int

same_secret :: proc(given, secret: []byte) -> bool {
	same := len(given) == len(secret)
	compare := compare_secret if compare_secret != nil else crypto.compare_constant_time
	return compare(given if same else secret, secret) & int(same) & int(len(secret) > 0) == 1
}
