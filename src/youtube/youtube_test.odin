#+test
package youtube

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

@(test)
urls_are_canonical_and_watch_links_do_not_expand_playlists :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	for raw in ([]string{"https://youtu.be/dQw4w9WgXcQ?t=10", "https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PL123", "https://m.youtube.com/shorts/dQw4w9WgXcQ", "https://music.youtube.com/live/dQw4w9WgXcQ"}) {
		input, error := normalise_input(raw, allocator)
		testing.expect(
			t,
			error == .None &&
			input.kind == .Video &&
			input.id == "dQw4w9WgXcQ" &&
			input.url == "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
		)
	}
	playlist, error := normalise_input(
		"https://www.youtube.com/playlist?list=PL123&index=4",
		allocator,
	)
	testing.expect(
		t,
		error == .None &&
		playlist.kind == .Playlist &&
		playlist.url == "https://www.youtube.com/playlist?list=PL123",
	)
	for raw in ([]string{"http://youtube.com/watch?v=dQw4w9WgXcQ", "https://youtube.com.evil.test/watch?v=dQw4w9WgXcQ", "https://user@youtube.com/watch?v=dQw4w9WgXcQ", "https://youtube.com:443/watch?v=dQw4w9WgXcQ", "https://youtu.be/dQw4w9WgXcQ/extra", "https://youtube.com/watch?v=short", "https://youtube.com/playlist?list=../bad", "https://youtube.com/@channel"}) {
		_, refusal := normalise_input(raw, allocator)
		testing.expect(t, refusal == .Invalid_URL, raw)
	}
}

@(test)
profiles_require_separate_origins_and_no_embedded_credentials :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	profile := Profile{"https://extractor.example/runtime/", "https://relay.example/", "en"}
	testing.expect(t, validate_profile(profile, "https://app.example", allocator) == .None)
	for endpoint in ([]string{"https://app.example/", "https://APP.example:443/runtime/", "https://app.example:0443/runtime/", "https://user:password@extractor.example/", "http://extractor.example/", "https://extractor.example/?key=secret", "https://extractor.example/#fragment", "https://extractor.example:bad/", "https://extractor.example:/"}) {
		bad := profile
		bad.runtime_url = endpoint
		testing.expect(
			t,
			validate_profile(bad, "https://app.example", allocator) == .Invalid_Profile,
			endpoint,
		)
	}
	profile.runtime_url, profile.relay_url = "http://127.0.0.1:8081/", "http://[::1]:8787/"
	testing.expect(t, validate_profile(profile, "http://127.0.0.1:8080", allocator) == .None)
	profile.language = "en-"
	testing.expect(
		t,
		validate_profile(profile, "http://127.0.0.1:8080", allocator) == .Invalid_Profile,
	)
	profile.language = ""
	testing.expect(
		t,
		validate_profile(profile, "http://127.0.0.1:8080", allocator) == .Invalid_Profile,
	)
}

@(test)
extractor_options_are_caption_only_and_bound_playlist_enumeration :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	video := extract_options({kind = .Video}, "en", allocator)
	playlist := extract_options({kind = .Playlist}, "en", allocator)
	testing.expect(
		t,
		video.skip_download &&
		video.noplaylist &&
		video.writesubtitles &&
		video.writeautomaticsub &&
		!video.ignoreerrors,
	)
	testing.expect(
		t,
		video.subtitlesformat == "vtt" &&
		video.subtitleslangs[0] == "en" &&
		video.outtmpl == "%(id)s.%(ext)s",
	)
	testing.expect(
		t,
		playlist.skip_download &&
		!playlist.noplaylist &&
		playlist.playlistend == MAX_VIDEOS + 1 &&
		playlist.extract_flat == "in_playlist",
	)
	encoded, error := json.marshal(video, allocator = allocator)
	testing.expect(t, error == nil && strings.contains(string(encoded), `"subtitleslangs":["en"]`))
}

@(test)
playlist_replies_bind_identity_and_refuse_truncation_or_bad_entries :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	input, _ := normalise_input("https://youtube.com/playlist?list=PL123", allocator)
	raw := `{"_type":"playlist","id":"PL123","title":"Research 😀","playlist_count":2,"entries":[{"id":"dQw4w9WgXcQ","title":"One"},{"id":"D4uBfIe7SzA","title":"Two"}],"unused":"allowed"}`
	result, error := decode_playlist(input, raw, allocator)
	testing.expect(
		t,
		error == .None && len(result.videos) == 2 && result.videos[1].id == "D4uBfIe7SzA",
	)
	for replacement in ([][2]string{{`"PL123"`, `"PLother"`}, {`"playlist_count":2`, `"playlist_count":3`}, {`"playlist_count":2`, `"playlist_count":101`}, {`"title":"One"`, `"title":null`}, {`"D4uBfIe7SzA"`, `"dQw4w9WgXcQ"`}, {`"title":"One"`, `"title":"\ud800"`}}) {
		changed, _ := strings.replace_all(raw, replacement[0], replacement[1], allocator)
		_, refusal := decode_playlist(input, changed, allocator)
		testing.expect(t, refusal != .None, changed)
	}
}

@(test)
caption_metadata_preserves_provenance_without_trusting_unrelated_tracks :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	input, _ := normalise_input("https://youtu.be/dQw4w9WgXcQ", allocator)
	raw := `{"id":"dQw4w9WgXcQ","title":"Timed 😀 evidence","requested_subtitles":{"en":{"ext":"vtt","url":"https://captions.example/manual"}},"subtitles":{"en":[{"ext":"vtt","url":"https://captions.example/manual"}]},"automatic_captions":{"en":[{"ext":"vtt","url":"https://captions.example/automatic"}]}}`
	capture, error := decode_video(input, "en", raw, allocator)
	testing.expect(
		t,
		error == .None && capture.origin == "manual" && capture.file_name == "dQw4w9WgXcQ.en.vtt",
	)
	changed, _ := strings.replace(
		raw,
		`"url":"https://captions.example/manual"`,
		`"url":"https://captions.example/automatic"`,
		1,
		allocator,
	)
	capture, error = decode_video(input, "en", changed, allocator)
	testing.expect(t, error == .None && capture.origin == "automatic")
	_, error = decode_video(input, "fr", raw, allocator)
	testing.expect(t, error == .Missing_Captions)
	changed, _ = strings.replace_all(raw, `"id":"dQw4w9WgXcQ"`, `"id":"D4uBfIe7SzA"`, allocator)
	_, error = decode_video(input, "en", changed, allocator)
	testing.expect(t, error == .Conflicting_Identity)
}
