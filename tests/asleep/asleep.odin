// For tests that time a thread: whether it is asleep, waiting for something, or not, as the system says of it at the
// moment it is asked (thread_asleep). So a test may tell a thread that waits for what it should not, as a loop sleeping
// on a wake that never came or blocked on the disk, from one woken and kept from a core by the machine, which, among
// the rest of the suite on GitHub's runners, was seen to take 66 to 339 ms on Windows and up to 289 ms on macOS.
// Where the system is not asked (ASKS false), it says nothing.
package asleep
