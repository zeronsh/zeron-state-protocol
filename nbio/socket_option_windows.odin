#+build windows
package nbio

import "core:net"
import "core:time"
import win "core:sys/windows"

@(private="file")
name :: proc(option: Socket_Option) -> (level, opt: i32, ok: bool) {
	switch option {
	case .Reuse_Address:       return win.SOL_SOCKET, win.SO_REUSEADDR, true
	case .Reuse_Port:          return 0, 0, false // Windows shares a port by SO_REUSEADDR
	case .Exclusive_Address:   return win.SOL_SOCKET, win.SO_EXCLUSIVEADDRUSE, true
	case .Broadcast:           return win.SOL_SOCKET, win.SO_BROADCAST, true
	case .TCP_Nodelay:         return win.IPPROTO_TCP, win.TCP_NODELAY, true
	case .Receive_Buffer_Size: return win.SOL_SOCKET, win.SO_RCVBUF, true
	case .Receive_Buffer_Size_Forced: return 0, 0, false // Linux's
	case .Send_Buffer_Size:    return win.SOL_SOCKET, win.SO_SNDBUF, true
	case .Receive_Timeout:     return win.SOL_SOCKET, win.SO_RCVTIMEO, true
	case .IPv6_Only:           return win.IPPROTO_IPV6, win.IPV6_V6ONLY, true
	case .IPv4_Dont_Fragment:  return win.IPPROTO_IP, 14, true // IP_DONTFRAGMENT, where IP_MTU_DISCOVER is not had
	case .IPv6_Dont_Fragment:  return win.IPPROTO_IPV6, 14, true // IPV6_DONTFRAG, likewise
	}
	return 0, 0, false
}

// IP_MTU_DISCOVER and IPV6_MTU_DISCOVER, from Windows 10 1809 (and Server 2019): a mode, as Linux's, of which
// IP_PMTUDISC_PROBE sets DF and refuses only what is larger than the interface, heeding no ICMP of the path's size,
// which anyone may forge; where they are not had, IP_DONTFRAGMENT and IPV6_DONTFRAG, which heed it.
@(private="file")
MTU_DISCOVER :: 71
@(private="file")
PMTUDISC_DO :: 1
@(private="file")
PMTUDISC_DONT :: 2
@(private="file")
PMTUDISC_PROBE :: 3

// Windows wants a BOOL (an int) for each flag, an int for a size, and a DWORD of milliseconds for a timeout.
@(private="package")
_set_socket_option :: proc(s: net.Socket, option: Socket_Option, value: Socket_Option_Value) -> (err: Socket_Option_Error, code: int) {
	level, opt, ok := name(option)
	if !ok { return .Unsupported, 0 }
	res: i32
	switch v in value {
	case bool:
		if option == .IPv4_Dont_Fragment || option == .IPv6_Dont_Fragment {
			mode := i32(PMTUDISC_PROBE if v else PMTUDISC_DONT)
			if win.setsockopt(win.SOCKET(s), level, MTU_DISCOVER, &mode, size_of(mode)) == 0 {
				return .None, 0
			}
		}
		x := win.BOOL(v)
		res = win.setsockopt(win.SOCKET(s), level, opt, &x, size_of(x))
	case int:
		x := i32(v)
		res = win.setsockopt(win.SOCKET(s), level, opt, &x, size_of(x))
	case time.Duration:
		x := win.DWORD(timeout_ms(v))
		res = win.setsockopt(win.SOCKET(s), level, opt, &x, size_of(x))
	}
	if res != 0 { return .System, int(win.WSAGetLastError()) }
	return .None, 0
}

// A timeout as Windows takes it, milliseconds in a DWORD, where 0 is none (a read waits for ever): a positive one is
// rounded up, so that none less than a millisecond becomes 0, and one longer than a DWORD holds is held to its most
// rather than wrapping.
@(private="file")
timeout_ms :: proc "contextless" (v: time.Duration) -> u32 {
	if v <= 0 {
		return 0
	}
	ms := v / time.Millisecond
	if v % time.Millisecond != 0 {
		ms += 1
	}
	return u32(min(ms, time.Duration(max(u32))))
}

@(private="package")
_socket_option :: proc(s: net.Socket, option: Socket_Option) -> (value: Socket_Option_Value, err: Socket_Option_Error, code: int) {
	level, opt, ok := name(option)
	if !ok { return nil, .Unsupported, 0 }
	x: i32
	n := i32(size_of(x))
	if option == .IPv4_Dont_Fragment || option == .IPv6_Dont_Fragment {
		if win.getsockopt(win.SOCKET(s), level, MTU_DISCOVER, ([^]u8)(&x), &n) == 0 {
			return x == PMTUDISC_DO || x == PMTUDISC_PROBE, .None, 0
		}
		n = size_of(x)
	}
	if win.getsockopt(win.SOCKET(s), level, opt, ([^]u8)(&x), &n) != 0 {
		return nil, .System, int(win.WSAGetLastError())
	}
	switch option {
	case .Reuse_Address, .Reuse_Port, .Exclusive_Address, .Broadcast, .TCP_Nodelay, .IPv6_Only, .IPv4_Dont_Fragment, .IPv6_Dont_Fragment: value = x != 0
	case .Receive_Buffer_Size, .Receive_Buffer_Size_Forced, .Send_Buffer_Size: value = int(x)
	case .Receive_Timeout:                                      value = time.Duration(u32(x)) * time.Millisecond
	}
	return
}
