// YouTube intake policy/codecs. Network and extractor execution belong to the host.
// Allocated results use the supplied allocator; callers may group them in an arena.
package youtube

import model "../model"
import transcript "../transcript"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

MAX_VIDEOS :: 100
MAX_METADATA_BYTES :: 4 << 20
RUNTIME_VERSION :: "0.7.0"
RUNTIME_WORKER :: "https://cdn.jsdelivr.net/npm/@project516/yt-dlp-wasm@0.7.0/src/worker.mjs"

Kind :: enum {
	Video,
	Playlist,
}
Error :: enum {
	None,
	Invalid_URL,
	Invalid_Profile,
	Invalid_Reply,
	Too_Many_Videos,
	Missing_Captions,
	Conflicting_Identity,
	Invalid_File,
}
Input :: struct {
	kind:    Kind,
	id, url: string,
}
Video :: struct {
	id, title, url: string,
}
Playlist :: struct {
	id, title: string,
	videos:    []Video,
}
Capture :: struct {
	id, title, url, language, origin, file_name: string,
}
Profile :: struct {
	runtime_url: string `json:"runtimeUrl"`,
	relay_url:   string `json:"relayUrl"`,
	language:    string,
}

error_message :: proc(error: Error) -> string {
	switch error {
	case .None:
		return ""
	case .Invalid_URL:
		return "Enter an HTTPS YouTube video or playlist URL"
	case .Invalid_Profile:
		return(
			"Choose a separate HTTPS extractor address, an HTTPS relay and a caption language code (numeric loopback HTTP is allowed for development)" \
		)
	case .Invalid_Reply:
		return(
			"The extractor returned incomplete or invalid video information; nothing was imported" \
		)
	case .Too_Many_Videos:
		return "This playlist exceeds the 100-video limit; no entries were silently omitted"
	case .Missing_Captions:
		return "No VTT captions were found in the selected language"
	case .Conflicting_Identity:
		return "The extractor result does not match the requested video or playlist"
	case .Invalid_File:
		return "The extractor did not return exactly the expected caption file"
	}
	return "YouTube intake could not finish"
}

identifier_valid :: proc(value: string, minimum, maximum: int) -> bool {
	if len(value) < minimum || len(value) > maximum {return false}
	for c in value {if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {return false}}
	return true
}

normalise_input :: proc(raw: string, allocator := context.allocator) -> (Input, Error) {
	value := strings.trim_space(raw)
	if len(value) == 0 || len(value) > 2048 {return {}, .Invalid_URL}
	for c in value {if c <= 32 || c >= 127 || c == '\\' {return {}, .Invalid_URL}}
	scheme, host, path, query, _ := net.split_url(value, allocator)
	defer delete(query)
	if !strings.equal_fold(scheme, "https") {return {}, .Invalid_URL}
	short_host := strings.equal_fold(host, "youtu.be")
	if !short_host &&
	   !strings.equal_fold(host, "youtube.com") &&
	   !strings.equal_fold(host, "www.youtube.com") &&
	   !strings.equal_fold(host, "m.youtube.com") &&
	   !strings.equal_fold(host, "music.youtube.com") {return {}, .Invalid_URL}
	if !short_host && path == "/playlist" {
		id := query["list"]
		if !identifier_valid(id, 2, 100) {return {}, .Invalid_URL}
		return {
				.Playlist,
				strings.clone(id, allocator),
				strings.concatenate({"https://www.youtube.com/playlist?list=", id}, allocator),
			},
			.None
	}
	id := ""
	if short_host {
		id = strings.trim(path, "/")
	} else if path == "/watch" {
		id = query["v"]
	} else {
		parts := strings.split(strings.trim(path, "/"), "/", allocator)
		defer delete(parts, allocator)
		if len(parts) == 2 &&
		   (parts[0] == "shorts" || parts[0] == "embed" || parts[0] == "live") {id = parts[1]}
	}
	if !identifier_valid(id, 11, 11) {return {}, .Invalid_URL}
	return {
			.Video,
			strings.clone(id, allocator),
			strings.concatenate({"https://www.youtube.com/watch?v=", id}, allocator),
		},
		.None
}

// Profiles contain no credentials. Relay keys are session-only browser input.
endpoint_origin :: proc(value: string, allocator := context.allocator) -> (string, bool) {
	if len(value) == 0 || len(value) > 2048 {return "", false}
	for c in value {if c <= 32 || c >= 127 || c == '\\' || c == '<' || c == '>' || c == '"' {return "", false}}
	scheme, host, path, query, fragment := net.split_url(value, allocator)
	defer delete(query)
	if len(query) != 0 ||
	   fragment != "" ||
	   strings.contains_any(value, "?#") ||
	   strings.contains(host, "@") ||
	   strings.contains(path, "..") {return "", false}
	if scheme != "https" && scheme != "http" {return "", false}
	loopback :=
		host == "127.0.0.1" ||
		host == "[::1]" ||
		strings.has_prefix(host, "127.0.0.1:") ||
		strings.has_prefix(host, "[::1]:")
	if scheme == "http" && !loopback {return "", false}
	if host == "" || strings.contains_any(host, "/%") {return "", false}
	hostname := host
	port := ""
	if strings.has_prefix(host, "[") {
		if !loopback {return "", false}
		hostname = "[::1]"
		if strings.has_prefix(host, "[::1]:") {port = host[6:]}
	} else if at := strings.index_byte(host, ':');
	   at >= 0 {hostname, port = host[:at], host[at + 1:]}
	parsed_port: u64
	if port !=
	   "" {parsed, ok := strconv.parse_u64(port); if !ok || parsed == 0 || parsed > 65535 {return "", false}; parsed_port = parsed}
	if strings.has_suffix(host, ":") {return "", false}
	if !strings.has_prefix(hostname, "[") {
		labels := hostname
		for label in strings.split_iterator(&labels, ".") {
			if len(label) == 0 ||
			   len(label) > 63 ||
			   label[0] == '-' ||
			   label[len(label) - 1] == '-' {return "", false}
			for c in label {if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {return "", false}}
		}
	}
	canonical_host := strings.to_lower(hostname, allocator)
	defer delete(canonical_host, allocator)
	if parsed_port != 0 &&
	   !(scheme == "https" && parsed_port == 443 ||
			   scheme == "http" &&
				   parsed_port ==
					   80) {return fmt.aprintf("%s://%s:%d", scheme, canonical_host, parsed_port, allocator = allocator), true}
	return strings.concatenate({scheme, "://", canonical_host}, allocator), true
}

validate_profile :: proc(
	profile: Profile,
	app_origin: string,
	allocator := context.allocator,
) -> Error {
	runtime_origin, runtime_ok := endpoint_origin(profile.runtime_url, allocator)
	relay_origin, relay_ok := endpoint_origin(profile.relay_url, allocator)
	defer delete(runtime_origin, allocator)
	defer delete(relay_origin, allocator)
	if !runtime_ok ||
	   !relay_ok ||
	   runtime_origin == app_origin ||
	   profile.language == "" ||
	   !transcript.language_valid(profile.language) {return .Invalid_Profile}
	return .None
}

Options :: struct {
	skip_download, noplaylist, quiet, no_warnings, noprogress: bool,
	ignoreerrors:                                              bool,
	extract_flat:                                              string `json:",omitempty"`,
	playlistend:                                               int `json:",omitempty"`,
	writesubtitles, writeautomaticsub:                         bool,
	subtitleslangs:                                            []string `json:",omitempty"`,
	subtitlesformat:                                           string `json:",omitempty"`,
	outtmpl:                                                   string `json:",omitempty"`,
	socket_timeout:                                            int,
	retries, extractor_retries:                                int,
}

extract_options :: proc(
	input: Input,
	language: string,
	allocator := context.allocator,
) -> Options {
	options := Options {
		skip_download  = true,
		noplaylist     = input.kind == .Video,
		quiet          = true,
		no_warnings    = true,
		noprogress     = true,
		socket_timeout = 15,
	}
	if input.kind == .Playlist {
		options.extract_flat = "in_playlist"
		options.playlistend = MAX_VIDEOS + 1
	} else {
		options.writesubtitles, options.writeautomaticsub = true, true
		options.subtitleslangs = make([]string, 1, allocator)
		options.subtitleslangs[0] = strings.clone(language, allocator)
		options.subtitlesformat, options.outtmpl = "vtt", "%(id)s.%(ext)s"
	}
	return options
}

@(private)
Entry :: struct {
	id, title: string,
}
@(private)
Playlist_Reply :: struct {
	kind:                      string `json:"_type"`,
	id, title:                 string,
	playlist_count, n_entries: i64,
	entries:                   []Entry,
}
@(private)
Track :: struct {
	ext, url: string,
}
@(private)
Video_Reply :: struct {
	id, title:                     string,
	requested_subtitles:           map[string]Track,
	subtitles, automatic_captions: map[string][]Track,
}

@(private)
text_valid :: proc(value: string, maximum: int) -> bool {
	if value == "" || len(value) > maximum || !utf8.valid_string(value) {return false}
	for c in value {if c < 32 || c == 127 {return false}}
	return true
}

@(private)
metadata_valid :: proc(raw: string) -> bool {
	return(
		len(raw) > 0 &&
		len(raw) <= MAX_METADATA_BYTES &&
		utf8.valid_string(raw) &&
		model.valid_json_preflight(raw) \
	)
}

decode_playlist :: proc(
	input: Input,
	raw: string,
	allocator := context.allocator,
) -> (
	Playlist,
	Error,
) {
	if input.kind != .Playlist || !metadata_valid(raw) {return {}, .Invalid_Reply}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	reply: Playlist_Reply
	if json.unmarshal(
		   transmute([]u8)raw,
		   &reply,
		   allocator = scratch,
		   flags = {.Disallow_Integer_Wrap},
	   ) !=
	   nil {return {}, .Invalid_Reply}
	if reply.id != input.id {return {}, .Conflicting_Identity}
	if reply.kind != "playlist" ||
	   !text_valid(reply.title, 500) ||
	   len(reply.entries) == 0 {return {}, .Invalid_Reply}
	if len(reply.entries) > MAX_VIDEOS ||
	   reply.playlist_count > MAX_VIDEOS ||
	   reply.n_entries > MAX_VIDEOS {return {}, .Too_Many_Videos}
	if (reply.playlist_count != 0 && reply.playlist_count != i64(len(reply.entries))) ||
	   (reply.n_entries != 0 &&
			   reply.n_entries != i64(len(reply.entries))) {return {}, .Invalid_Reply}
	seen := make(map[string]bool, scratch)
	for entry in reply.entries {
		if !identifier_valid(entry.id, 11, 11) ||
		   !text_valid(entry.title, 500) ||
		   seen[entry.id] {return {}, .Invalid_Reply}
		seen[entry.id] = true
	}
	result := Playlist {
		id     = strings.clone(reply.id, allocator),
		title  = strings.clone(reply.title, allocator),
		videos = make([]Video, len(reply.entries), allocator),
	}
	for entry, index in reply.entries {result.videos[index] = {strings.clone(entry.id, allocator), strings.clone(entry.title, allocator), strings.concatenate({"https://www.youtube.com/watch?v=", entry.id}, allocator)}}
	return result, .None
}

decode_video :: proc(
	input: Input,
	language, raw: string,
	allocator := context.allocator,
) -> (
	Capture,
	Error,
) {
	if input.kind != .Video ||
	   language == "" ||
	   !transcript.language_valid(language) ||
	   !metadata_valid(raw) {return {}, .Invalid_Reply}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	reply: Video_Reply
	if json.unmarshal(
		   transmute([]u8)raw,
		   &reply,
		   allocator = scratch,
		   flags = {.Disallow_Integer_Wrap},
	   ) !=
	   nil {return {}, .Invalid_Reply}
	if reply.id != input.id {return {}, .Conflicting_Identity}
	if !text_valid(reply.title, 500) {return {}, .Invalid_Reply}
	selected, found := reply.requested_subtitles[language]
	if !found || selected.ext != "vtt" {return {}, .Missing_Captions}
	origin := "unknown"
	for track in reply.subtitles[language] {if track.url != "" && track.url == selected.url && track.ext == "vtt" {origin = "manual"; break}}
	if origin ==
	   "unknown" {for track in reply.automatic_captions[language] {if track.url != "" && track.url == selected.url && track.ext == "vtt" {origin = "automatic"; break}}}
	return {
			strings.clone(reply.id, allocator),
			strings.clone(reply.title, allocator),
			strings.clone(input.url, allocator),
			strings.clone(language, allocator),
			origin,
			strings.concatenate({reply.id, ".", language, ".vtt"}, allocator),
		},
		.None
}
