package host

import "core:testing"
import "../pipe"

@(test)
stream_tls_refusal_says_why_and_takes_no_more :: proc(t: ^testing.T) {
	h: Host
	s: Stream
	s.host, s.phase = &h, .Request
	s.tls = new(pipe.Tls)
	defer {
		pipe.tls_destroy(s.tls)
		free(s.tls)
		delete(s.in_buf)
		delete(s.pieces)
		delete(s.out)
		delete(s.pong)
	}
	pipe.tls_start(s.tls, "", &s.out)
	hello := len(s.out)
	empty := [?]byte{22, 3, 3, 0, 4, 2, 0, 0, 0}
	testing.expect(t, stream_input(&s, empty[:]))
	testing.expectf(t, string(s.out[hello:]) == "\x15\x03\x03\x00\x02\x02\x32", "a ServerHello with nothing in it answered with %v, not decode_error", s.out[hello:])
	testing.expect(t, s.shut && s.closing && !s.linger, "a refused TLS stream not shut, closing, and let go once said")
	testing.expect(t, s.failing != {} && h.failing == 1, "not let go of FAIL_WAIT on")
	testing.expect_value(t, s.tls.state, pipe.Tls_State.Refused)
}
