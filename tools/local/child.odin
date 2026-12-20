// The native supervisor owns its process tree before it accepts GO.
package local_transcripts

import "core:fmt"
import "core:os"
import "core:thread"
import "core:time"
READY :: "SOURCEGROVE_READY\n"
DONE :: "\nSOURCEGROVE_DONE:"

watch_parent :: proc(data: rawptr) {
	byte: [1]u8
	_, _ = os.read(os.stdin, byte[:])
	finish_child(uintptr(data))
}

child :: proc(args: []string) -> bool {
	if len(args) == 0 || args[0] != "--local-transcript-child" {return false}
	if len(args) < 2 {os.exit(2)}
	handle, isolated := isolate_child()
	if !isolated {os.exit(2)}
	defer finish_child(handle)
	fmt.print(READY)
	go_byte: [1]u8
	if n, error := os.read(os.stdin, go_byte[:]);
	   error != nil || n != 1 || go_byte[0] != 'G' {return true}
	_ = thread.create_and_start_with_data(rawptr(handle), watch_parent)
	process, start_error := os.process_start(
		{command = args[1:], stdout = os.stdout, stderr = os.stderr},
	)
	if start_error != nil {fmt.printf("%s2\n", DONE); return true}
	state, wait_error := os.process_wait(process, 90 * time.Second)
	fmt.printf(
		"%s%d\n",
		DONE,
		0 if wait_error == nil && state.exited && state.exit_code == 0 else 1,
	)
	return true
}
