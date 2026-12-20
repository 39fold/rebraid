#+test
package local_transcripts

import model "../../src/model"
import youtube "../../src/youtube"
import "core:encoding/base64"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
local_http_requires_same_origin_token_and_bounded_json :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena); context.allocator = mem.dynamic_arena_allocator(&arena)
	host, origin, token := "127.0.0.1:8080", "http://127.0.0.1:8080", "synthetic-token"
	raw := "POST /api/local/capture HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: http://127.0.0.1:8080\r\nX-Sourcegrove-Token: synthetic-token\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n"
	testing.expect(t, parse_head(raw, host, origin, token).status == 200)
	for replacement in ([][2]string{{"Host: 127.0.0.1:8080", "Host: attacker.test"}, {"Origin: http://127.0.0.1:8080", "Origin: https://attacker.test"}, {"X-Sourcegrove-Token: synthetic-token", "X-Sourcegrove-Token: wrong"}, {"Content-Length: 2", "Content-Length: 4097"}, {"Content-Length: 2", "Content-Length: 2\r\nContent-Length: 2"}, {"Content-Length: 2", "Content-Length: 2\r\nTransfer-Encoding: chunked"}, {"Content-Type: application/json", "Content-Type: text/plain"}, {"/api/local/capture", "/api/local/capture?url=anything"}}) {
		changed, _ := strings.replace_all(
			raw,
			replacement[0],
			replacement[1],
		); testing.expect(t, parse_head(changed, host, origin, token).status != 200)
	}
	testing.expect(
		t,
		parse_head("GET /api/local/session HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n", host, origin, token).status ==
		200,
	)
	testing.expect(
		t,
		parse_head("GET /api/local/session HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nSec-Fetch-Site: cross-site\r\n\r\n", host, origin, token).status ==
		403,
	)
}

@(test)
local_commands_are_caption_only_direct_and_owned_cancel_is_exact :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena); context.allocator = mem.dynamic_arena_allocator(&arena)
	input, _ := youtube.normalise_input("https://youtu.be/dQw4w9WgXcQ?list=PL123")
	args := arguments("yt-dlp", input, "en", "owned-dir", true)
	joined := strings.join(args, "|")
	for expected in ([]string{"--proxy||", "--ignore-config", "--no-plugin-dirs", "--no-cookies-from-browser", "--no-remote-components", "--skip-download", "--no-playlist", "--no-simulate", "--write-subs", "--write-auto-subs", "--sub-format|vtt", "--sub-langs|en", "--paths|owned-dir"}) {testing.expect(t, strings.contains(joined, expected), expected)}
	testing.expect(
		t,
		args[len(args) - 2] == "--" &&
		args[len(args) - 1] == "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
	)
	server: Server
	id := "11111111-1111-4111-8111-111111111111"
	testing.expect(t, begin(&server, id) && !begin(&server, id))
	testing.expect(
		t,
		!cancel(&server, "22222222-2222-4222-8222-222222222222") && !is_canceled(&server),
	)
	testing.expect(t, cancel(&server, id) && is_canceled(&server)); end(&server)
	testing.expect(t, !cancel(&server, id) && begin(&server, id)); end(&server)
}

read_marker :: proc(reader: ^os.File, wanted: string) -> bool {
	started := time.tick_now(); bytes := make([dynamic]u8); buffer: [128]u8
	for time.tick_since(started) < 2 * time.Second {
		available, _ := os.pipe_has_data(reader)
		if available {n, _ := os.read(reader, buffer[:]); if n == 0 {return false}; append(&bytes, ..buffer[:n]); if strings.contains(string(bytes[:]), wanted) {return true}; if len(bytes) > 1024 {return false}}
		time.sleep(5 * time.Millisecond)
	}
	return false
}

compile_fixture :: proc(t: ^testing.T, source, output: string) -> bool {
	state, _, errors, error := os.process_exec(
		{
			command = {
				"odin",
				"build",
				source,
				"-file",
				"-vet",
				"-warnings-as-errors",
				strings.concatenate({"-out:", output}),
			},
		},
		context.allocator,
	)
	good := error == nil && state.exited && state.exit_code == 0
	testing.expect(t, good, string(errors)); return good
}

@(test)
real_supervisor_bounds_output_timeout_cancel_descendants_and_caption_capture :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena); context.allocator = mem.dynamic_arena_allocator(&arena)
	root, root_error := os.get_working_directory(
		context.allocator,
	); testing.expect(t, root_error == nil)
	work, _ := os.join_path({root, ".cache/agent-work/local-transcripts"}, context.allocator)
	if !os.exists(work) {testing.expect(t, os.make_directory_all(work) == nil)}
	folder, folder_error := os.make_directory_temp(
		work,
		"test-",
		context.allocator,
	); testing.expect(t, folder_error == nil); if folder_error != nil {return}; defer os.remove_all(folder)
	wrapper, _ := os.join_path(
		{folder, "wrapper.exe" if ODIN_OS == .Windows else "wrapper"},
		context.allocator,
	)
	fixture, _ := os.join_path(
		{folder, "fixture.exe" if ODIN_OS == .Windows else "fixture"},
		context.allocator,
	)
	if !compile_fixture(t, "build.odin", wrapper) ||
	   !compile_fixture(t, "tests/fixtures/local-extractor.odin", fixture) {return}
	environment := child_environment(folder)
	value, error := run_process(
		wrapper,
		{fixture, "success"},
		environment,
		folder,
		"",
		1024,
		2 * time.Second,
	)
	testing.expect(t, error == "" && value == "safe", error)
	value, error = run_process(
		wrapper,
		{fixture, "fail"},
		environment,
		folder,
		"",
		1024,
		2 * time.Second,
	)
	testing.expect(
		t,
		error != "" && value == "" && !strings.contains(error, "SYNTHETIC_PRIVATE_DIAGNOSTIC"),
	)
	_, error = run_process(
		wrapper,
		{fixture, "overflow"},
		environment,
		folder,
		"",
		64,
		2 * time.Second,
	)
	testing.expect(t, strings.contains(error, "limit"), error)
	_, error = run_process(
		wrapper,
		{fixture, "sleep"},
		environment,
		folder,
		"",
		1024,
		80 * time.Millisecond,
	)
	testing.expect(t, strings.contains(error, "timed out"), error)
	marker, _ := os.join_path({folder, "descendant-marker"}, context.allocator)
	_, error = run_process(
		wrapper,
		{fixture, "tree", marker},
		environment,
		folder,
		"",
		1024,
		100 * time.Millisecond,
	)
	testing.expect(
		t,
		strings.contains(error, "timed out"),
		error,
	); time.sleep(650 * time.Millisecond)
	testing.expect(t, !os.exists(marker), "An owned descendant survived termination")
	parent_marker, _ := os.join_path({folder, "parent-loss-marker"}, context.allocator)
	reader, writer, pipe_error := os.pipe(); testing.expect(t, pipe_error == nil)
	input, sender, input_error := os.pipe(); testing.expect(t, input_error == nil)
	owner, owner_error := os.process_start(
		{
			command = {wrapper, "--local-transcript-child", fixture, "tree", parent_marker},
			working_dir = folder,
			env = environment,
			stdin = input,
			stdout = writer,
			stderr = writer,
		},
	)
	os.close(input); os.close(writer)
	testing.expect(t, owner_error == nil)
	if owner_error == nil {
		testing.expect(
			t,
			read_marker(reader, READY),
		); sent, send_error := os.write(sender, []u8{'G'}); testing.expect(t, send_error == nil && sent == 1)
		testing.expect(t, read_marker(reader, "child started")); os.close(sender)
		state, wait_error := os.process_wait(owner, 2 * time.Second)
		if wait_error != nil {kill_owned(owner, true); _, _ = os.process_wait(owner)}
		testing.expect(
			t,
			wait_error == nil && state.exited,
			"Parent loss did not terminate the owned tree",
		)
	} else {os.close(sender)}
	os.close(
		reader,
	); time.sleep(650 * time.Millisecond); testing.expect(t, !os.exists(parent_marker))
	server: Server; initialize(&server, folder, wrapper, fixture)
	id := "11111111-1111-4111-8111-111111111111"; begin(&server, id); cancel(&server, id)
	_, error = run_process(
		wrapper,
		{fixture, "sleep"},
		environment,
		folder,
		"",
		1024,
		2 * time.Second,
		&server,
	)
	testing.expect(t, strings.contains(error, "Stopped")); end(&server)
	for method in ([]string{"discover", "capture"}) {
		response := retrieve(
			&server,
			method,
			`{"id":"11111111-1111-4111-8111-111111111111","inputUrl":"https://youtu.be/dQw4w9WgXcQ","language":"en"}`,
		)
		testing.expect(t, response.status == 200, response.body)
		parsed, parse_error := model.parse_json(
			response.body,
		); testing.expect(t, parse_error == "")
		result := parsed.(json.Object)["result"].(json.Object)
		if method == "capture" {
			original, _ := result["original"].(string); decoded, decode_error := base64.decode(original)
			testing.expect(
				t,
				decode_error == nil &&
				strings.contains(string(decoded), "00:00:01.125 --> 00:00:04.500\r\nAlpha 😀."),
			)
		}
	}
}
