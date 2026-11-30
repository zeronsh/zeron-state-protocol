package host

import "core:net"
import "core:sys/linux"
import "../pipe"

foreign import libc "system:c"

// core:net does not enumerate interfaces on Linux.

@(private = "file")
Ifaddrs :: struct {
	next:    ^Ifaddrs,
	name:    cstring,
	flags:   u32,
	addr:    ^[28]byte,
	netmask: ^[28]byte,
	other:   rawptr,
	data:    rawptr,
}

@(default_calling_convention = "c", private = "file")
foreign libc {
	getifaddrs :: proc(list: ^^Ifaddrs) -> i32 ---
	freeifaddrs :: proc(list: ^Ifaddrs) ---
}

@(private)
Interface :: struct {
	address:   net.Address,
	broadcast: Maybe(net.IP4_Address),
}

// Temporary memory.
@(private, require_results)
interfaces :: proc() -> []Interface {
	UP_AND_RUNNING :: 0x1 | 0x40
	out := make([dynamic]Interface, context.temp_allocator)
	head: ^Ifaddrs
	if getifaddrs(&head) != 0 {
		return nil
	}
	defer freeifaddrs(head)
	for a := head; a != nil; a = a.next {
		if a.addr == nil || a.flags & UP_AND_RUNNING != UP_AND_RUNNING {
			continue
		}
		switch (^u16)(a.addr)^ {
		case 2:
			ip := net.IP4_Address{a.addr[4], a.addr[5], a.addr[6], a.addr[7]}
			all: Maybe(net.IP4_Address)
			if a.netmask != nil {
				m := a.netmask
				all = net.IP4_Address{ip[0] | ~m[4], ip[1] | ~m[5], ip[2] | ~m[6], ip[3] | ~m[7]}
			}
			append(&out, Interface{ip, all})
		case 10:
			ip: net.IP6_Address
			for &part, i in ip {
				part = u16be(u16(a.addr[8 + i * 2]) << 8 | u16(a.addr[9 + i * 2]))
			}
			append(&out, Interface{ip, nil})
		}
	}
	return out[:]
}

// This machine's IPv6 addresses on interfaces that are up, each with what the system says of it, and its cards' hardware
// addresses: for pipe.v6_choose; not ok if the system would not say.
// What the system says is had from netlink (RTM_GETADDR), as getifaddrs has it but drops: IFA_F_TEMPORARY,
// IFA_F_DEPRECATED, IFA_F_TENTATIVE and IFA_F_OPTIMISTIC, IFA_F_DADFAILED. Where netlink says nothing of an address, it is not .Told.
// Temporary memory.
@(private, require_results)
v6_addresses :: proc() -> (all: []pipe.V6_Address, hardware: []pipe.Hardware, ok: bool) {
	UP_AND_RUNNING :: 0x1 | 0x40
	out := make([dynamic]pipe.V6_Address, context.temp_allocator)
	cards := make([dynamic]pipe.Hardware, context.temp_allocator)
	head: ^Ifaddrs
	if getifaddrs(&head) != 0 {
		return
	}
	defer freeifaddrs(head)
	for a := head; a != nil; a = a.next {
		if a.addr == nil {
			continue
		}
		switch (^u16)(a.addr)^ {
		case 10:
			if a.flags & UP_AND_RUNNING == UP_AND_RUNNING {
				v: pipe.V6_Address
				copy(v.ip[:], a.addr[8:24])
				append(&out, v)
			}
		case 17:
			// AF_PACKET: a sockaddr_ll, whose sll_halen is at 11 and its address at 12, as long as that says (glibc's
			// and musl's getifaddrs hold up to 24 bytes there); of every card, up or not. Of FireWire's 16 bytes the
			// first 8 are its EUI-64, of InfiniBand's 20 the last 8 its port's GUID, an identifier is made from.
			raw := ([^]byte)(a.addr)
			h: pipe.Hardware
			switch n := int(raw[11]); n {
			case 6, 8:
				h.n = n
				copy(h.bytes[:], raw[12:12 + n])
			case 16:
				h.n = 8
				copy(h.bytes[:], raw[12:20])
			case 20:
				h.n = 8
				copy(h.bytes[:], raw[24:32])
			}
			if h.n != 0 {
				append(&cards, h)
			}
		}
	}
	// Where netlink lists one address more than once (on two interfaces), what any says against it stands: temporary
	// only if every one says so.
	told := v6_flags(context.temp_allocator)
	for &v in out {
		temporary := true
		for f in told {
			if f.ip != v.ip {
				continue
			}
			v.flags += {.Told}
			temporary &&= f.flags & IFA_F_TEMPORARY != 0
			if f.flags & IFA_F_DEPRECATED != 0 {
				v.flags += {.Deprecated}
			}
			if f.flags & (IFA_F_TENTATIVE | IFA_F_OPTIMISTIC) != 0 { // Linux sends from an optimistic one meanwhile
				v.flags += {.Tentative}
			}
			if f.flags & IFA_F_DADFAILED != 0 {
				v.flags += {.Duplicate}
			}
		}
		if temporary && .Told in v.flags {
			v.flags += {.Temporary}
		}
	}
	return out[:], cards[:], true
}

@(private)
IFA_F_TEMPORARY :: 0x01
@(private)
IFA_F_OPTIMISTIC :: 0x04
@(private)
IFA_F_DADFAILED :: 0x08
@(private)
IFA_F_DEPRECATED :: 0x20
@(private)
IFA_F_TENTATIVE :: 0x40

@(private)
V6_Told :: struct {
	ip:    [16]byte,
	flags: u32, // IFA_F_*
}

// Every IPv6 address netlink has, with its flags; nil if it would not say.
@(private, require_results)
v6_flags :: proc(allocator := context.allocator) -> []V6_Told {
	RTM_NEWADDR :: 20
	RTM_GETADDR :: 22
	NLMSG_ERROR :: 2
	NLMSG_DONE :: 3
	IFA_ADDRESS :: 1
	IFA_LOCAL :: 2
	IFA_FLAGS :: 8
	fd, err := linux.socket(.NETLINK, .RAW, {.CLOEXEC}, .UNSPECIFIED) // NETLINK_ROUTE
	if err != .NONE {
		return nil
	}
	defer linux.close(fd)
	// nlmsghdr, and an ifaddrmsg that asks for IPv6's.
	Request :: struct #packed {
		len:    u32,
		type:   u16,
		flags:  u16,
		seq:    u32,
		pid:    u32,
		family: u8,
		prefix: u8,
		ifa:    u8,
		scope:  u8,
		index:  u32,
	}
	request := Request{len = size_of(Request), type = RTM_GETADDR, flags = 0x1 | 0x300, seq = 1, family = 10} // NLM_F_REQUEST | NLM_F_DUMP
	for {
		n, e := linux.send(fd, ([^]byte)(&request)[:size_of(request)], {})
		if e == .EINTR {
			continue
		}
		if e != .NONE || n != size_of(request) {
			return nil
		}
		break
	}
	out := make([dynamic]V6_Told, allocator)
	buf := make([]byte, 32 << 10, context.temp_allocator)
	for {
		n, e := linux.recv(fd, buf, {})
		if e == .EINTR {
			continue
		}
		if e != .NONE || n <= 0 {
			delete(out)
			return nil
		}
		for at := 0; at + 16 <= n; {
			size := int((^u32le)(&buf[at])^)
			type := (^u16le)(&buf[at + 4])^
			if size < 16 || at + size > n {
				delete(out)
				return nil
			}
			switch type {
			case NLMSG_DONE:
				return out[:]
			case NLMSG_ERROR:
				delete(out)
				return nil
			case RTM_NEWADDR:
				if size < 24 || buf[at + 16] != 10 {
					break
				}
				// ifa_flags, of which IFA_FLAGS, if there, says all; and the address: IFA_LOCAL's where there is one, as
				// of a point-to-point link's (local X peer Y), whose IFA_ADDRESS is the other end's.
				told := V6_Told{flags = u32(buf[at + 18])}
				has, local := false, false
				for r := at + 24; r + 4 <= at + size; {
					rlen := int((^u16le)(&buf[r])^)
					rtype := (^u16le)(&buf[r + 2])^
					if rlen < 4 || r + rlen > at + size {
						break
					}
					switch {
					case rtype == IFA_LOCAL && rlen == 4 + 16:
						copy(told.ip[:], buf[r + 4:r + 20])
						has, local = true, true
					case rtype == IFA_ADDRESS && rlen == 4 + 16 && !local:
						copy(told.ip[:], buf[r + 4:r + 20])
						has = true
					case rtype == IFA_FLAGS && rlen == 4 + 4:
						told.flags = u32((^u32le)(&buf[r + 4])^)
					}
					r += (rlen + 3) &~ 3
				}
				if has {
					append(&out, told)
				}
			}
			at += (size + 3) &~ 3
		}
	}
}
