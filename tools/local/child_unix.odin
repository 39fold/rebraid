#+build linux, darwin
package local_transcripts
import "core:os"
import "core:sys/posix"

isolate_child :: proc() -> (uintptr, bool) {return 0, posix.setsid() >= 0}
finish_child :: proc(handle: uintptr) {_ = posix.kill(posix.pid_t(-os.get_pid()), .SIGKILL)}
kill_owned :: proc(process: os.Process, ready: bool) {
	if ready {_ = posix.kill(posix.pid_t(-process.pid), .SIGKILL)} else {_ = os.process_kill(process)}
}
