package main

import "core:fmt"
import "core:os"
import "core:time"
import "libs:zsp/client"
import "libs:zsp/host"
import "libs:zsp/zsp"
import "pkg:github.com/zeronsh/odinlibs/nbio"

Layout := client.Table{client.string_column("panel", 16)}

CREDENTIAL :: "the layout keeper"

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintln("usage: opm-consumer <dir>")
		os.exit(2)
	}
	dir := os.args[1]
	body := "the panel on the left, 240 wide"
	if !write(dir, body) {
		fail("could not write to the local space in ", dir)
	}
	for _ in 0 ..< 2 {
		if got, ok := read(dir); !ok || got != body {
			fail("read back ", got, ", not ", body)
		}
	}
	fmt.println("wrote and read back a row of the local space, across a restart:", body)
}

authenticate :: proc(_: rawptr, s: ^zsp.Session, credential: []byte) {
	if s.role == .Open && zsp.same_secret(credential, transmute([]byte)string(CREDENTIAL)) {
		zsp.session_accept(s, {{scope = 0, rights = {.Read, .Write, .Call}}})
	} else {
		zsp.session_refuse(s)
	}
}

write :: proc(dir: string, body: string) -> bool {
	h: host.Host
	host.host_init(&h, {dir = dir, authenticate = authenticate}) or_return
	defer host.host_destroy(&h)
	if h.loop != nbio.current_thread_event_loop() {
		fail("the host's event loop is not the one this thread's nbio has")
	}
	c := client.local_space(&h, CREDENTIAL)
	defer client.destroy(c)
	client.wait_ready(c, 10 * time.Second) or_return
	b := body
	if written, _ := client.write(c, 1, proc(ch: ^client.Change, data: rawptr) {
		client.insert(ch, Layout, "layout", 1, {{"panel", (^string)(data)^}})
	}, &b); !written {
		return false
	}
	client.close(c)
	ok, _ := client.flushed(c, 10 * time.Second)
	return ok
}

read :: proc(dir: string) -> (body: string, ok: bool) {
	h: host.Host
	host.host_init(&h, {dir = dir, authenticate = authenticate}) or_return
	defer host.host_destroy(&h)
	c := client.local_space(&h, CREDENTIAL)
	defer client.destroy(c)
	got, _ := client.fetch(c, {scope = 1, table = Layout, filter = client.in_list("layout")}, 10 * time.Second)
	if got == nil || len(got.rows) != 1 {
		return
	}
	panel, _ := client.get(got.rows[0], Layout, "panel").(string)
	return fmt.aprint(panel), true
}

fail :: proc(args: ..any) {
	fmt.eprintln(..args, sep = "")
	os.exit(1)
}
