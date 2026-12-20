#+test
package browser_core

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

YOUTUBE_METADATA :: `{"id":"dQw4w9WgXcQ","title":"Video evidence 😀","requested_subtitles":{"en":{"ext":"vtt","url":"https://captions.example/en"}},"automatic_captions":{"en":[{"ext":"vtt","url":"https://captions.example/en"}]}}`

@(test)
url_capture_uses_existing_portable_timing_cache_and_no_op_contract :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State; init(&state); defer destroy(&state)
	transcript_test_apply(t, &state, "init")
	input := transcript_test_input()
	delete_key(&input, "title"); delete_key(&input, "sourceUrl")
	input["inputUrl"], input["language"], input["metadata"], input["fileName"] =
		"https://youtu.be/dQw4w9WgXcQ", "en", YOUTUBE_METADATA, "dQw4w9WgXcQ.en.vtt"
	saved := transcript_test_apply(t, &state, "youtube-capture", input)
	testing.expect(t, text(saved["title"]) == "Video evidence 😀")
	revision := state.revision
	transcript_test_apply(t, &state, "youtube-capture", input)
	testing.expect(t, state.revision == revision)
	query := obj(

	); query["op"], query["inputUrl"], query["language"] = "youtube-cache", input["inputUrl"], "en"
	output, _ := object(run(&state, encode(query)))
	cached, _ := output["result"].(json.Object)
	testing.expect(t, text(cached["id"]) == text(saved["id"]))
	loaded, error := view(&state)
	testing.expect(t, error == "" && len(loaded.sources) == 1)
	source := loaded.sources[0]
	testing.expect(t, source.text == "Alpha 😀.\n\nAlpha 😀.")
	summaries := transcript_summaries(source.metadata)
	summary := summaries[0].(json.Object)
	testing.expect(
		t,
		text(summary["captionOrigin"]) == "automatic" &&
		text(summary["sourceUrl"]) == "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
	)
	query = obj(); query["sourceHash"], query["transcriptId"] = source.hash, summary["id"]
	timing := transcript_page(&state, query)["result"].(json.Object)
	cues := timing["cues"].(json.Array)
	testing.expect(
		t,
		number(cues[0].(json.Object)["startMs"]) == 1125 &&
		number(cues[1].(json.Object)["startMs"]) == 2500,
	)
}

@(test)
url_capture_refuses_changed_identity_filename_language_and_unknown_fields_before_writes :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State; init(&state); defer destroy(&state)
	transcript_test_apply(t, &state, "init")
	for alteration in ([]string{"metadata", "fileName", "language", "cookie"}) {
		input := transcript_test_input(

		); delete_key(&input, "title"); delete_key(&input, "sourceUrl")
		input["inputUrl"], input["language"], input["metadata"], input["fileName"] =
			"https://youtu.be/dQw4w9WgXcQ", "en", YOUTUBE_METADATA, "dQw4w9WgXcQ.en.vtt"
		switch alteration {
		case "metadata":
			changed, _ := strings.replace_all(YOUTUBE_METADATA, "dQw4w9WgXcQ", "D4uBfIe7SzA")
			input["metadata"] = changed
		case "fileName":
			input["fileName"] = "other.en.vtt"
		case "language":
			input["language"] = "fr"
		case "cookie":
			input["cookie"] = "refuse unknown options"
		}
		output, _ := object(
			run(&state, encode(transcript_test_command(&state, "youtube-capture", input))),
		)
		testing.expect(t, !output["ok"].(bool) && state.pending == "" && state.revision == 1)
	}
}
