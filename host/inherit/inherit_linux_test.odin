#+build linux
package inherit

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "../../host"

@(private)
child_holds :: proc(pid: int, dir: string, tcp: []int, udp: int) -> []string {
	held := make([dynamic]string, context.temp_allocator)
	real, _ := host.dir_real(dir)
	fds := fmt.tprintf("/proc/%d/fd", pid)
	dfd, oerr := linux.open(strings.clone_to_cstring(fds, context.temp_allocator), {.DIRECTORY, .CLOEXEC})
	if oerr != .NONE {
		append(&held, fmt.tprintf("what could not be told (%s: %v)", fds, oerr))
		return held[:]
	}
	defer linux.close(dfd)
	ports := socket_inodes(tcp, udp)
	buf: [4096]u8
	for {
		n, gerr := linux.getdents(dfd, buf[:])
		if gerr != .NONE {
			append(&held, fmt.tprintf("what could not be told (%s: %v)", fds, gerr))
			return held[:]
		}
		if n == 0 {
			break
		}
		offset := 0
		for d in linux.dirent_iterate_buf(buf[:n], &offset) {
			name := linux.dirent_name(d)
			fd, ok := strconv.parse_int(name)
			if !ok || fd <= 2 {
				continue
			}
			link: [4096]u8
			k, rerr := linux.readlinkat(dfd, strings.clone_to_cstring(name, context.temp_allocator), link[:])
			if rerr == .ENOENT {
				continue
			}
			if rerr != .NONE {
				append(&held, fmt.tprintf("what could not be told of its descriptor %d (%v)", fd, rerr))
				continue
			}
			to := string(link[:k])
			mine := strings.has_prefix(to, real) || strings.has_prefix(to, dir) || strings.has_prefix(to, "anon_inode:")
			for inode in ports {
				mine ||= to == fmt.tprintf("socket:[%s]", inode)
			}
			if mine {
				append(&held, fmt.tprintf("its descriptor %d, %s", fd, strings.clone(to, context.temp_allocator)))
			}
		}
	}
	return held[:]
}

@(private = "file")
socket_inodes :: proc(tcp: []int, udp: int) -> []string {
	inodes := make([dynamic]string, context.temp_allocator)
	Table :: struct {
		path: string,
		port: int,
	}
	tables := make([dynamic]Table, context.temp_allocator)
	for port in tcp {
		if port != 0 {
			append(&tables, Table{"/proc/net/tcp", port}, Table{"/proc/net/tcp6", port})
		}
	}
	append(&tables, Table{"/proc/net/udp", udp}, Table{"/proc/net/udp6", udp})
	for table in tables {
		data, err := os.read_entire_file(table.path, context.temp_allocator)
		if err != nil {
			continue
		}
		want := fmt.tprintf(":%04X", table.port)
		for line, i in strings.split_lines(string(data), context.temp_allocator) {
			fields := strings.fields(line, context.temp_allocator)
			if i == 0 || len(fields) < 10 {
				continue
			}
			if strings.has_suffix(fields[1], want) {
				append(&inodes, fields[9])
			}
		}
	}
	return inodes[:]
}
