package local_transcripts

import "core:io"
import "core:os"
import "core:strings"
import "core:time"

// No inherited proxy, Python startup variables, account cookies or user config.
child_environment :: proc(work: string) -> []string {
	values := make([dynamic]string)
	for key in ([]string{"PATH", "SystemRoot", "SystemDrive", "PATHEXT"}) {
		value := os.get_env(key, context.allocator)
		if value != "" {append(&values, strings.concatenate({key, "=", value}))}
	}
	for key in ([]string{"TMPDIR", "TMP", "TEMP", "XDG_CACHE_HOME"}) {append(&values, strings.concatenate({key, "=", work}))}
	append(
		&values,
		"PYTHONIOENCODING=utf-8",
		"PYTHONNOUSERSITE=1",
		"PYTHONSAFEPATH=1",
		"PYTHONDONTWRITEBYTECODE=1",
		"NO_COLOR=1",
	)
	return values[:]
}

run_process :: proc(
	wrapper: string,
	arguments, environment: []string,
	work, watched_file: string,
	maximum: int,
	timeout: time.Duration,
	server: ^Server = nil,
) -> (
	string,
	string,
) {
	output, writer, pipe_error := os.pipe()
	if pipe_error != nil {return "", "Cannot create local retrieval pipes"}
	defer os.close(output)
	errors, errors_writer, errors_error := os.pipe()
	if errors_error != nil {os.close(writer); return "", "Cannot create local retrieval pipes"}
	defer os.close(errors)
	input, sender, input_error := os.pipe()
	if input_error !=
	   nil {os.close(writer); os.close(errors_writer); return "", "Cannot create local retrieval pipes"}
	defer os.close(sender)
	command := make(
		[dynamic]string,
	); append(&command, wrapper, "--local-transcript-child"); append(&command, ..arguments)
	process, start_error := os.process_start(
		{
			command = command[:],
			working_dir = work,
			env = environment,
			stdout = writer,
			stderr = errors_writer,
			stdin = input,
		},
	)
	os.close(writer); os.close(errors_writer); os.close(input)
	if start_error != nil {return "", "Cannot start the local retrieval supervisor"}
	ready, reaped := false, false
	defer {if !reaped {kill_owned(process, ready); _, _ = os.process_wait(process)}}
	buffer: [16384]u8
	bytes := make([dynamic]u8)
	started := time.tick_now()
	state: os.Process_State
	error_bytes := 0
	for {
		if server != nil && is_canceled(server) {return "", "Stopped local retrieval"}
		if time.tick_since(started) > timeout {return "", "Local retrieval timed out"}
		if watched_file != "" && os.exists(watched_file) {
			info, error := os.lstat(watched_file, context.allocator)
			if error != nil ||
			   info.type != .Regular ||
			   info.size > 512 << 10 {return "", "Caption file exceeds its supported limit"}
		}
		stderr_available, stderr_check := os.pipe_has_data(errors)
		if stderr_check != nil &&
		   stderr_check !=
			   os.Error(
				   os.General_Error.Broken_Pipe,
			   ) {return "", "Cannot read local retrieval diagnostics"}
		if stderr_available {
			count, read_error := os.read(errors, buffer[:])
			error_bytes += count
			if error_bytes >
			   64 << 10 {return "", "Local retrieval diagnostics exceed their supported limit"}
			if read_error != nil &&
			   read_error != os.Error(io.Error.EOF) &&
			   read_error !=
				   os.Error(
					   os.General_Error.Broken_Pipe,
				   ) {return "", "Cannot read local retrieval diagnostics"}
		}
		available, check_error := os.pipe_has_data(output)
		if check_error != nil &&
		   check_error !=
			   os.Error(
				   os.General_Error.Broken_Pipe,
			   ) {return "", "Cannot read local retrieval output"}
		if available {
			n, error := os.read(output, buffer[:])
			if n > 0 {append(&bytes, ..buffer[:n])}
			if len(bytes) >
			   maximum + 128 {return "", "Local retrieval output exceeds its supported limit"}
			if error != nil &&
			   error != os.Error(os.General_Error.Broken_Pipe) &&
			   error != os.Error(io.Error.EOF) {return "", "Cannot read local retrieval output"}
			if !ready && len(bytes) >= len(READY) {
				if string(bytes[:len(READY)]) !=
				   READY {return "", "Local process isolation could not start"}
				ready = true; clear(&bytes)
				if sent, send_error := os.write(sender, []u8{'G'});
				   send_error != nil || sent != 1 {return "", "Cannot start local retrieval"}
			}
			if n > 0 {continue}
		}
		if !reaped {
			waited, wait_error := os.process_wait(process, 0)
			if wait_error != nil &&
			   wait_error !=
				   os.Error(
					   os.General_Error.Timeout,
				   ) {reaped = true; return "", "Cannot establish local retrieval outcome"}
			if wait_error == nil {state = waited; reaped = true; continue}
		}
		if reaped {break}
		time.sleep(5 * time.Millisecond)
	}
	if !ready || !state.exited {return "", "Local retrieval could not finish"}
	raw := string(bytes[:])
	if strings.has_suffix(
		raw,
		strings.concatenate({DONE, "2\n"}),
	) {return "", "yt-dlp is not installed or could not start; install it explicitly on this computer or import a caption file"}
	if !strings.has_suffix(
		raw,
		strings.concatenate({DONE, "0\n"}),
	) {return "", "yt-dlp could not retrieve captions. Check its installation/runtime and whether the video is public; no remote service was used."}
	raw = strings.trim_space(raw[:len(raw) - len(DONE) - 2])
	if len(raw) > maximum {return "", "Local retrieval output exceeds its supported limit"}
	return raw, ""
}
