package local_transcripts

import model "../../src/model"
import portable "../../src/portable"
import captions "../../src/transcript"
import youtube "../../src/youtube"
import "core:crypto"
import "core:encoding/base64"
import "core:encoding/hex"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

Server :: struct {
	work, wrapper, extractor, token: string,
	mutex:                           sync.Mutex,
	busy, canceled:                  bool,
	request:                         [36]u8,
}
Response :: struct {
	status: int,
	body:   string,
}

initialize :: proc(server: ^Server, work, wrapper, extractor: string) {
	bytes: [32]u8; crypto.rand_bytes(bytes[:])
	token, _ := hex.encode(bytes[:])
	server.work, server.wrapper, server.extractor, server.token =
		work, wrapper, extractor, string(token)
}
is_canceled :: proc(server: ^Server) -> bool {sync.mutex_lock(&server.mutex)
	defer sync.mutex_unlock(&server.mutex)
	return server.canceled}
begin :: proc(server: ^Server, id: string) -> bool {
	sync.mutex_lock(&server.mutex); defer sync.mutex_unlock(&server.mutex)
	if server.busy || !portable.uuid(id) {return false}
	server.busy, server.canceled =
		true, false; copy(server.request[:], transmute([]u8)id); return true
}
end :: proc(server: ^Server) {sync.mutex_lock(&server.mutex); defer sync.mutex_unlock(
		&server.mutex,
	)
	server.busy, server.canceled = false, false
	server.request = {}}
cancel :: proc(server: ^Server, id: string) -> bool {
	sync.mutex_lock(&server.mutex); defer sync.mutex_unlock(&server.mutex)
	if !server.busy || string(server.request[:]) != id {return false}
	server.canceled = true; return true
}
encoded_response :: proc(status: int, value: any) -> Response {
	encoded, error := json.marshal(value)
	if error != nil {return {500, `{"ok":false,"error":"Cannot encode local retrieval response"}`}}
	return {status, string(encoded)}
}
Failure :: struct {
	ok:          bool,
	error, code: string,
}
failure :: proc(
	status: int,
	message: string,
	code := "LOCAL_FAILED",
) -> Response {return encoded_response(status, Failure{false, message, code})}

arguments :: proc(
	extractor: string,
	input: youtube.Input,
	language, folder: string,
	capture: bool,
) -> []string {
	args := make([dynamic]string)
	append(
		&args,
		extractor,
		"--ignore-config",
		"--no-plugin-dirs",
		"--no-cookies",
		"--no-cookies-from-browser",
		"--no-cache-dir",
		"--no-remote-components",
		"--no-exec",
		"--no-sponsorblock",
		"--proxy",
		"",
		"--socket-timeout",
		"15",
		"--retries",
		"0",
		"--extractor-retries",
		"0",
		"--fragment-retries",
		"0",
		"--skip-download",
		"--dump-single-json",
		"--quiet",
		"--no-warnings",
		"--no-progress",
		"--no-part",
		"--max-filesize",
		"524288",
		"--no-check-formats",
		"--ignore-no-formats-error",
		"--no-js-runtimes",
		"--js-runtimes",
		"node",
	)
	if input.kind ==
	   .Playlist {append(&args, "--flat-playlist", "--playlist-end", "101", "--simulate")} else {
		append(
			&args,
			"--no-playlist",
			"--write-subs",
			"--write-auto-subs",
			"--sub-langs",
			language,
			"--sub-format",
			"vtt",
			"--output",
			"%(id)s.%(ext)s",
			"--paths",
			folder,
		)
		append(&args, "--no-simulate" if capture else "--simulate")
	}
	append(&args, "--", input.url)
	return args[:]
}

retrieve :: proc(server: ^Server, method, raw: string) -> Response {
	if len(raw) > 4096 {return failure(413, "Local retrieval request is too large")}
	value, parse_error := model.parse_json(raw)
	command, object_ok := value.(json.Object)
	if parse_error != "" || !object_ok {return failure(400, "Use a valid local retrieval request")}
	if portable.review_keys(command, "id|inputUrl|language", "local retrieval") !=
	   "" {return failure(400, "Unexpected local retrieval field")}
	id, id_ok := command["id"].(string)
	if !id_ok ||
	   !portable.uuid(id) {return failure(400, "Local retrieval needs a secure request identity")}
	if method == "cancel" {
		canceled := cancel(server, id)
		return encoded_response(200, struct {
			ok:     bool,
			result: bool,
		}{true, canceled})
	}
	input_url, _ := command["inputUrl"].(string); language, _ := command["language"].(string)
	input, error := youtube.normalise_input(input_url)
	if error != .None ||
	   language == "" ||
	   !captions.language_valid(language) ||
	   method != "discover" && method != "capture" ||
	   method == "capture" &&
		   input.kind !=
			   .Video {return failure(400, "Choose a valid YouTube URL and one caption language")}
	if !begin(
		server,
		id,
	) {return failure(409, "Another local retrieval is still running; stop it or wait", "IMPORTER_STOPPED")}
	defer end(server)
	folder, folder_error := os.make_directory_temp(server.work, "captions-", context.allocator)
	if folder_error !=
	   nil {return failure(500, "Cannot prepare a private local capture directory", "IMPORTER_STOPPED")}
	defer os.remove_all(folder)
	file_name := strings.concatenate({input.id, ".", language, ".vtt"})
	file_path, _ := os.join_path({folder, file_name}, context.allocator)
	metadata, execution_error := run_process(
		server.wrapper,
		arguments(server.extractor, input, language, folder, method == "capture"),
		child_environment(folder),
		folder,
		file_path,
		youtube.MAX_METADATA_BYTES,
		90 * time.Second,
		server,
	)
	if execution_error !=
	   "" {return failure(502, execution_error, "VIDEO_FAILED" if strings.has_prefix(execution_error, "yt-dlp could not retrieve captions.") else "IMPORTER_STOPPED")}
	if is_canceled(server) {return failure(409, "Stopped local retrieval", "IMPORTER_STOPPED")}
	if method == "discover" && input.kind == .Playlist {
		_, decode_error := youtube.decode_playlist(input, metadata)
		if decode_error != .None {return failure(422, youtube.error_message(decode_error))}
		return encoded_response(200, struct {
			ok:     bool,
			result: struct {
				metadata: string,
			},
		}{true, {metadata}})
	}
	capture, decode_error := youtube.decode_video(input, language, metadata)
	if decode_error != .None {return failure(422, youtube.error_message(decode_error))}
	if method == "discover" {return encoded_response(200, struct {
			ok:     bool,
			result: struct {
				metadata: string,
			},
		}{true, {metadata}})}
	files, listing_error := os.read_directory_by_path(folder, -1, context.allocator)
	if listing_error != nil ||
	   len(files) != 1 ||
	   files[0].name != capture.file_name ||
	   files[0].type != .Regular ||
	   files[0].size >
		   captions.MAX_BYTES {return failure(422, youtube.error_message(.Invalid_File))}
	bytes, read_error := os.read_entire_file(file_path, context.allocator)
	if read_error != nil ||
	   len(bytes) != int(files[0].size) ||
	   len(bytes) >
		   captions.MAX_BYTES {return failure(422, "Cannot read the complete local caption file")}
	parsed, caption_error := captions.parse(string(bytes), "vtt")
	if caption_error != "" {return failure(422, caption_error)}
	if parsed.language != "" && parsed.language != language {
		return failure(422, "The caption header does not match the requested language")
	}
	original, _ := base64.encode(bytes)
	return encoded_response(200, struct {
		ok:     bool,
		result: struct {
			metadata, fileName, original: string,
		},
	}{true, {metadata, capture.file_name, string(original)}})
}
