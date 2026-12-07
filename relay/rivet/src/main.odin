/*
The relay as a program: it serves Rivet actors of the name zsp-relay, one for each space, to the engine it is told of.

	RIVET_ENDPOINT=http://127.0.0.1:6420 RIVET_TOKEN=dev RELAY_SECRET=$(openssl rand -hex 32) zsp-relay-rivet

It says the relay's key, which devices pin, on its first line. Who it serves is whoever presents ACCESS_TOKEN as their
credential, or anyone if none is set: as relay/src/worker.js has it. Yours would check an account, a subscription, a JWT,
in an Authenticate of its own (see ../relay). The rest of what it reads from its environment is said in README.md.
*/
package main

import "core:crypto"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "libs:rivet"
import "libs:zsp/zsp"
import relay "../relay"

token: string

main :: proc() {
	context.logger = log.create_file_logger(os.stderr, .Info if os.get_env("LOG_DEBUG", context.temp_allocator) == "" else .Debug)
	secret, ok := parse_secret(os.get_env("RELAY_SECRET", context.allocator))
	if !ok {
		fmt.eprintln("RELAY_SECRET must be 64 hex digits: openssl rand -hex 32")
		os.exit(2)
	}
	c := relay.Config {
		secret       = secret,
		quiet_ms     = number("QUIET_MS"),
		quiet_tail   = u64(number("QUIET_TAIL")),
		handshake_ms = number("HANDSHAKE_MS"),
		unready_most = number("UNREADY_MOST"),
		sockets_most = number("SOCKETS_MOST"),
		disk         = {pages_most = number("PAGES_KEPT"), blocks_most = number("LOG_KEPT")},
		options      = {sleep_timeout_ms = number("SLEEP_MS")},
	}
	token = os.get_env("ACCESS_TOKEN", context.allocator)
	if token != "" {
		c.authenticate = proc(_: rawptr, _, _: zsp.Key32, credential: []byte) -> bool {
			return crypto.compare_constant_time(credential, transmute([]byte)token) == 1
		}
	}
	registry: rivet.Registry
	relay.register(&registry, c)
	config, configured := rivet.config_from_env()
	if !configured {
		fmt.eprintln("say where the engine is: RIVET_ENDPOINT, and RIVET_TOKEN, RIVET_NAMESPACE and RIVET_POOL as it wants them")
		os.exit(2)
	}
	key := relay.public_key(secret)
	fmt.printfln("%s serving %s actors through %s (namespace %s, pool %s)", relay.hex(key[:]), relay.NAME, config.endpoint, config.namespace, config.pool)
	if err := rivet.serve(&registry, config); err != nil {
		log.errorf("serving ended: %s", rivet.error_string(err))
		os.exit(1)
	}
}

parse_secret :: proc(text: string) -> (secret: zsp.Key32, ok: bool) {
	if len(text) != 64 {
		return
	}
	bytes := zsp.hex_decode(transmute([]byte)text, context.temp_allocator) or_return
	copy(secret[:], bytes)
	return secret, true
}

// A setting from the environment, or 0 for its default.
number :: proc(name: string) -> int {
	n, _ := strconv.parse_int(os.get_env(name, context.temp_allocator))
	return max(n, 0)
}
