package host

import "../zsp"

Inproc :: struct {
	host:    ^Host,
	space:   ^Space,
	session: ^zsp.Session,
	hello:   bool,
	inbox:   [dynamic]byte,
	taken:   [dynamic]byte,
	data:    rawptr,
	said:    proc(data: rawptr, bytes: []byte),
	ended:   proc(data: rawptr, gone: bool),
	closed:  bool,
	over:    bool,
}

inproc_open :: proc(h: ^Host, hello: []byte, data: rawptr, said: proc(data: rawptr, bytes: []byte), ended: proc(data: rawptr, gone: bool)) -> ^Inproc {
	flags, whole := zsp.hello_flags(hello)
	if !whole || h.relay {
		return nil
	}
	space: ^Space
	if flags.local {
		space = h.local if h.no_local else local_open(h)
	} else if len(h.spaces) > 0 {
		space = h.spaces[0]
	}
	if space == nil {
		return nil
	}
	p := new(Inproc)
	p.host, p.space, p.data, p.said, p.ended = h, space, data, said, ended
	p.hello = true
	append(&p.inbox, ..hello)
	append(&h.inprocs, p)
	return p
}

inproc_input :: proc(p: ^Inproc, bytes: []byte) {
	if !p.closed && !p.over {
		append(&p.inbox, ..bytes)
	}
}

inproc_close :: proc(p: ^Inproc) {
	p.closed = true
}

@(private)
inproc_take :: proc(p: ^Inproc) -> bool {
	if p.closed || p.over {
		return false
	}
	if p.hello {
		p.hello = false
		p.session = zsp.session_open(&p.space.node, .Open, false)
	}
	if len(p.inbox) > 0 {
		p.space.node.now = now_ms()
		_ = zsp.session_input(p.session, p.inbox[:])
		clear(&p.inbox)
		if cap(p.inbox) > 64 << 10 {
			shrink(&p.inbox)
		}
	}
	return true
}

@(private)
inproc_give :: proc(p: ^Inproc) {
	if p.closed || p.over || p.session == nil {
		return
	}
	s := p.session
	clear(&p.taken)
	for len(p.taken) < FLUSH_TURN {
		out := zsp.session_output(s)
		if len(out) == 0 {
			break
		}
		append(&p.taken, ..out)
		zsp.session_sent(s, len(out))
	}
	if len(p.taken) >= FLUSH_TURN {
		p.host.more = true
	}
	if len(p.taken) > 0 {
		p.said(p.data, p.taken[:])
	}
	if cap(p.taken) > 64 << 10 {
		shrink(&p.taken)
	}
	if s.closing && len(zsp.session_output(s)) == 0 {
		p.over = true
	}
}

@(private)
inproc_free :: proc(p: ^Inproc, gone := false) {
	h := p.host
	for x, i in h.inprocs {
		if x == p {
			ordered_remove(&h.inprocs, i)
			break
		}
	}
	if p.session != nil {
		session_end(p.session)
		p.session = nil
	}
	if !p.closed && p.ended != nil {
		p.ended(p.data, gone)
	}
	delete(p.inbox)
	delete(p.taken)
	free(p)
}

@(private)
inprocs_take :: proc(h: ^Host) {
	for i := 0; i < len(h.inprocs); {
		p := h.inprocs[i]
		if inproc_take(p) {
			i += 1
		} else {
			inproc_free(p)
		}
	}
}

@(private)
inprocs_give :: proc(h: ^Host) {
	for i := 0; i < len(h.inprocs); i += 1 {
		inproc_give(h.inprocs[i])
	}
}

@(private)
inprocs_due :: proc(h: ^Host) -> bool {
	for p in h.inprocs {
		if len(p.inbox) > 0 || p.closed || p.over || p.hello || (p.session != nil && len(zsp.session_output(p.session)) > 0) {
			return true
		}
	}
	return false
}
