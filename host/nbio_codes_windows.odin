package host

import win "core:sys/windows"

REFUSED_CODE :: u16(win.System_Error.WSAECONNREFUSED)
RESET_CODES :: [?]u16{u16(win.System_Error.WSAECONNRESET), u16(win.System_Error.WSAECONNABORTED)}
