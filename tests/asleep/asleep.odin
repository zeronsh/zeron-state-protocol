package asleep

import "core:thread"

BEGUN_RAISED :: thread.Thread_Priority.High when ODIN_OS == .Windows else thread.Thread_Priority.Normal
