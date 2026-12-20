#+build windows
package local_transcripts
import "core:os"
import win "core:sys/windows"

// Odin's pinned Win32 bindings omit job objects. Match the Windows SDK C ABI.
foreign import kernel32 "system:kernel32.lib"
Job_Limits :: struct {
	process_time, job_time: i64,
	flags:                  u32,
	minimum, maximum:       uintptr,
	active:                 u32,
	affinity:               uintptr,
	priority, scheduling:   u32,
}
Job_Extended :: struct {
	basic:                                              Job_Limits,
	io:                                                 [6]u64,
	process_memory, job_memory, peak_process, peak_job: uintptr,
}
when size_of(uintptr) == 8 {#assert(size_of(Job_Extended) == 144)}
foreign kernel32 {
	CreateJobObjectW :: proc "system" (attributes: rawptr, name: ^u16) -> win.HANDLE ---
	AssignProcessToJobObject :: proc "system" (job, process: win.HANDLE) -> win.BOOL ---
	SetInformationJobObject :: proc "system" (job: win.HANDLE, class: u32, info: rawptr, size: u32) -> win.BOOL ---
}
isolate_child :: proc() -> (uintptr, bool) {
	job := CreateJobObjectW(nil, nil)
	if job == nil {return 0, false}
	limits := Job_Extended {
		basic = {flags = 0x2000},
	}
	if SetInformationJobObject(job, 9, &limits, u32(size_of(limits))) == false ||
	   AssignProcessToJobObject(job, win.GetCurrentProcess()) ==
		   false {win.CloseHandle(job); return 0, false}
	return uintptr(job), true
}
finish_child :: proc(handle: uintptr) {win.CloseHandle(win.HANDLE(handle))}
kill_owned :: proc(process: os.Process, ready: bool) {_ = os.process_kill(process)}
