#+build windows
package vanish

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import win "core:sys/windows"

Rename_Info :: struct {
	flags: win.DWORD,
	root:  win.HANDLE,
	size:  win.DWORD,
	name:  [1]u16,
}

Rename :: struct {
	at, took: time.Duration,
}

Saver :: struct {
	target:  string,
	share:   win.DWORD,
	origin:  time.Tick,
	done:    bool,
	saves:   int,
	lock:    sync.Mutex,
	renames: [dynamic]Rename,
}

saving :: proc(s: ^Saver) {
	to := ([^]u16)(win.utf8_to_wstring(s.target, context.allocator))
	n := 0
	for to[n] != 0 {
		n += 1
	}
	room := make([]u64, (size_of(Rename_Info) + n * 2 + 7) / 8)
	info := (^Rename_Info)(raw_data(room))
	info.flags = 0x1 | 0x2
	info.size = win.DWORD(n * 2)
	copy(([^]u16)(&info.name)[:n], to[:n])
	data: [4096]byte
	for i := 0; !sync.atomic_load(&s.done); i += 1 {
		name := win.utf8_to_wstring(fmt.tprintf("%s.%d.new", s.target, i))
		h := win.CreateFileW(name, win.GENERIC_WRITE | win.DELETE, s.share, nil, win.CREATE_NEW, win.FILE_ATTRIBUTE_NORMAL, nil)
		if h == win.INVALID_HANDLE_VALUE {
			fmt.eprintln("a staging file could not be made:", win.GetLastError())
			os.exit(1)
		}
		written: win.DWORD
		win.WriteFile(h, &data[0], len(data), &written, nil)
		win.FlushFileBuffers(h)
		for {
			at := time.tick_now()
			renamed := win.SetFileInformationByHandle(h, win.FILE_INFO_BY_HANDLE_CLASS(22), info, win.DWORD(len(room) * 8))
			if took := time.tick_since(at); took > 2 * time.Millisecond {
				sync.guard(&s.lock)
				append(&s.renames, Rename{time.tick_diff(s.origin, at), took})
			}
			if renamed {
				break
			}
			if err := win.GetLastError(); err != win.ERROR_ACCESS_DENIED && err != win.ERROR_SHARING_VIOLATION {
				fmt.eprintln("a rename failed:", err)
				os.exit(1)
			}
			win.Sleep(0)
		}
		win.FlushFileBuffers(h)
		win.CloseHandle(h)
		s.saves += 1
		free_all(context.temp_allocator)
	}
}

Stretch :: struct {
	at, took: time.Duration,
	looks:    int,
	staged:   int,
}

main :: proc() {
	if len(os.args) < 3 {
		fmt.eprintln("vanish <dir> <seconds> [none|rd] [open|attr]")
		os.exit(2)
	}
	seconds, _ := strconv.parse_int(os.args[2])
	share := "rd" if len(os.args) < 4 else os.args[3]
	reader := "open" if len(os.args) < 5 else os.args[4]
	s := new(Saver)
	s.target = strings.concatenate({os.args[1], "\\roster"})
	s.share = win.FILE_SHARE_READ | win.FILE_SHARE_DELETE if share == "rd" else 0
	s.origin = time.tick_now()
	if os.write_entire_file(s.target, transmute([]byte)string("first")) != nil {
		fmt.eprintln("could not write", s.target)
		os.exit(1)
	}
	saver := thread.create_and_start_with_poly_data(s, saving)
	name := win.utf8_to_wstring(s.target, context.allocator)
	pattern := win.utf8_to_wstring(strings.concatenate({s.target, ".*.new"}), context.allocator)
	looks := 0
	stretches: [dynamic]Stretch
	missing: ^Stretch
	for time.tick_since(s.origin) < time.Duration(seconds) * time.Second {
		looks += 1
		at := time.tick_now()
		there := true
		if reader == "attr" {
			there = win.GetFileAttributesW(name) != win.INVALID_FILE_ATTRIBUTES
		} else if h := win.CreateFileW(name, win.GENERIC_READ, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, nil, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, nil); h != win.INVALID_HANDLE_VALUE {
			win.CloseHandle(h)
		} else {
			there = false
		}
		if there {
			if missing != nil {
				missing.took = time.tick_diff(s.origin, at) - missing.at
				missing = nil
			}
			continue
		}
		if err := win.GetLastError(); err != win.ERROR_FILE_NOT_FOUND {
			continue
		}
		if missing == nil {
			append(&stretches, Stretch{at = time.tick_diff(s.origin, at)})
			missing = &stretches[len(stretches) - 1]
		}
		missing.looks += 1
		found: win.WIN32_FIND_DATAW
		if f := win.FindFirstFileW(pattern, &found); f != win.INVALID_HANDLE_VALUE {
			missing.staged += 1
			win.FindClose(f)
		}
	}
	sync.atomic_store(&s.done, true)
	thread.join(saver)
	inside := 0
	for m in stretches {
		fmt.printf("  nothing by its name at %v for %v: %d looks, a staging file there at %d;", m.at, m.took, m.looks, m.staged)
		within := false
		for r in s.renames {
			if r.at <= m.at && m.at <= r.at + r.took {
				fmt.printf(" in a rename at %v that took %v", r.at, r.took)
				within = true
				break
			}
		}
		if within {
			inside += 1
		} else {
			fmt.print(" in no rename that took over 2 ms")
		}
		fmt.println()
	}
	fmt.printfln("share %s, reader %s: %d saves, %d looks; nothing by its name %d times, %d of them in a rename", share, reader, s.saves, looks, len(stretches), inside)
}
