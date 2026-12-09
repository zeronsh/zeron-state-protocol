package main

import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "libs:odinlibs/async"
import "libs:rivet"
import relay "../relay"

main :: proc() {
	context.logger = log.create_file_logger(os.stderr, .Info if os.get_env("LOG_DEBUG", context.temp_allocator) == "" else .Debug)
	stop, stopping := relay.stop_signals()
	files_before, files := relay.raise_file_limit()
	if files_before != files {
		log.infof("zsp-relay-front: descriptors: at most %d open, raised from %d", files, files_before)
	}
	key, ok := relay.parse_key(os.get_env("RELAY_KEY", context.temp_allocator))
	if !ok {
		fmt.eprintln("RELAY_KEY is the relay's public key, as 64 hex digits: what the relay says on its first line")
		os.exit(2)
	}
	engine, configured := rivet.config_from_env()
	if !configured {
		fmt.eprintln("say where the engine is: RIVET_ENDPOINT, and RIVET_TOKEN, RIVET_NAMESPACE and RIVET_POOL as it wants them")
		os.exit(2)
	}
	front, problem := relay.front_from_env(engine, key)
	if problem != "" {
		fmt.eprintln(problem)
		os.exit(2)
	}
	front.files = files
	if stopping {
		front.stop = stop
	}
	served, failed := async.run(serve, front)
	if failed != nil || !served {
		os.exit(1)
	}
}

serve :: proc(front: relay.Front) -> bool {
	front := front
	relay.front_listen(&front) or_return
	at, _ := net.bound_endpoint(front.listener)
	fmt.printfln("%s: devices at ws://%s, passed to %s (namespace %s, pool %s)", relay.hex(front.key[:]), net.endpoint_to_string(at, context.temp_allocator), front.engine, front.namespace, front.pool)
	relay.front_serve(front)
	return true
}
