#+build darwin, openbsd, netbsd
package host

import "core:c"
import "core:net"
import "core:sys/posix"
import "../pipe"

when ODIN_OS == .Darwin {
	foreign import libc "system:System"
} else {
	foreign import libc "system:c"
}

@(private = "file")
Ifaddrs :: struct {
	next:    ^Ifaddrs,
	name:    cstring,
	flags:   u32,
	addr:    ^posix.sockaddr,
	netmask: ^posix.sockaddr,
	dstaddr: ^posix.sockaddr,
	data:    rawptr,
}

@(default_calling_convention = "c", private = "file")
foreign libc {
	getifaddrs :: proc(list: ^^Ifaddrs) -> posix.result ---
	freeifaddrs :: proc(list: ^Ifaddrs) ---
	ioctl :: proc(fd: posix.FD, request: c.ulong, #c_vararg args: ..rawptr) -> c.int ---
}

@(private)
Interface :: struct {
	address:   net.Address,
	broadcast: Maybe(net.IP4_Address),
}

@(private, require_results)
interfaces :: proc() -> []Interface {
	out := make([dynamic]Interface, context.temp_allocator)
	head: ^Ifaddrs
	if getifaddrs(&head) != .OK {
		return nil
	}
	defer freeifaddrs(head)
	for a := head; a != nil; a = a.next {
		if a.addr == nil {
			continue
		}
		#partial switch a.addr.sa_family {
		case .INET:
			ip := transmute(net.IP4_Address)(^posix.sockaddr_in)(a.addr).sin_addr
			all: Maybe(net.IP4_Address)
			if a.netmask != nil && a.netmask.sa_family == .INET {
				m := transmute(net.IP4_Address)(^posix.sockaddr_in)(a.netmask).sin_addr
				all = net.IP4_Address{ip[0] | ~m[0], ip[1] | ~m[1], ip[2] | ~m[2], ip[3] | ~m[3]}
			}
			append(&out, Interface{ip, all})
		case .INET6:
			append(&out, Interface{transmute(net.IP6_Address)(^posix.sockaddr_in6)(a.addr).sin6_addr, nil})
		}
	}
	return out[:]
}

@(private, require_results)
v6_addresses :: proc() -> (all: []pipe.V6_Address, hardware: []pipe.Hardware, ok: bool) {
	UP_AND_RUNNING :: 0x1 | 0x40
	out := make([dynamic]pipe.V6_Address, context.temp_allocator)
	cards := make([dynamic]pipe.Hardware, context.temp_allocator)
	head: ^Ifaddrs
	if getifaddrs(&head) != .OK {
		return
	}
	defer freeifaddrs(head)
	when ODIN_OS == .Darwin {
		fd := socket_cloexec(.INET6, .DGRAM)
		defer if fd >= 0 {
			posix.close(fd)
		}
	}
	for a := head; a != nil; a = a.next {
		if a.addr == nil {
			continue
		}
		#partial switch a.addr.sa_family {
		case .INET6:
			if a.flags & UP_AND_RUNNING != UP_AND_RUNNING {
				continue
			}
			v := pipe.V6_Address{ip = transmute([16]byte)(^posix.sockaddr_in6)(a.addr).sin6_addr}
			when ODIN_OS == .Darwin {
				if flags, said := darwin_v6_flags(fd, a.name, (^posix.sockaddr_in6)(a.addr)); said {
					v.flags += {.Told}
					if flags & IN6_IFF_TEMPORARY != 0 {
						v.flags += {.Temporary}
					}
					if flags & (IN6_IFF_DEPRECATED | IN6_IFF_DETACHED) != 0 {
						v.flags += {.Deprecated}
					}
					if flags & (IN6_IFF_TENTATIVE | IN6_IFF_OPTIMISTIC) != 0 {
						v.flags += {.Tentative}
					}
					if flags & IN6_IFF_DUPLICATED != 0 {
						v.flags += {.Duplicate}
					}
				}
			}
			append(&out, v)
		case posix.sa_family_t(18):
			raw := ([^]byte)(a.addr)
			name, n := int(raw[5]), int(raw[6])
			if n == 6 || n == 8 {
				h := pipe.Hardware{n = n}
				copy(h.bytes[:], raw[8 + name:8 + name + n])
				append(&cards, h)
			}
		}
	}
	return out[:], cards[:], true
}

when ODIN_OS == .Darwin {
	@(private)
	IN6_IFF_TENTATIVE :: 0x0002
	@(private)
	IN6_IFF_DUPLICATED :: 0x0004
	@(private)
	IN6_IFF_DETACHED :: 0x0008
	@(private)
	IN6_IFF_DEPRECATED :: 0x0010
	@(private)
	IN6_IFF_TEMPORARY :: 0x0080
	@(private)
	IN6_IFF_OPTIMISTIC :: 0x0200

	@(private = "file")
	In6_Ifreq :: struct {
		name: [16]byte,
		ifru: struct #raw_union {
			addr:   posix.sockaddr_in6,
			flags6: c.int,
			_:      [272]byte,
		},
	}
	#assert(size_of(In6_Ifreq) == 288)
	@(private = "file")
	SIOCGIFAFLAG_IN6 :: 0xc1206949

	@(private, require_results)
	darwin_v6_flags :: proc(fd: posix.FD, name: cstring, addr: ^posix.sockaddr_in6) -> (flags: int, ok: bool) {
		if fd < 0 || name == nil || len(name) >= 16 {
			return
		}
		r: In6_Ifreq
		copy(r.name[:], string(name))
		r.ifru.addr = addr^
		if ioctl(fd, SIOCGIFAFLAG_IN6, &r) != 0 {
			return
		}
		return int(r.ifru.flags6), true
	}
}
