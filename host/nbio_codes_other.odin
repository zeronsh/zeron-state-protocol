#+build !windows
package host

import "core:sys/posix"

REFUSED_CODE :: u16(posix.Errno.ECONNREFUSED)
RESET_CODES :: [?]u16{u16(posix.Errno.ECONNRESET), u16(posix.Errno.EPIPE)}
