#+test
package browser_core

import portable "../portable"
import model "../model"
import "core:archive/tar"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

TRANSCRIPT_FIXTURE :: "\ufeffWEBVTT\r\nLanguage: en\r\n\r\none\r\n00:00:01.125 --> 00:00:04.500\r\n<v Anna>Alpha <00:00:02.375>😀.</v>\r\n\r\ntwo\r\n00:00:02.500 --> 00:00:05.000\r\nAlpha 😀.\r\n"
TRANSCRIPT_VAULT :: "22222222-2222-4222-8222-222222222222"

transcript_test_command :: proc(
	state: ^State,
	op: string,
	fields := json.Object{},
) -> json.Object {
	command := obj()
	command["op"], command["id"], command["now"], command["vaultId"] =
		op,
		fmt.aprintf("11111111-1111-4111-8111-%012d", state.revision + 1),
		"2026-12-05T12:00:00.000Z",
		TRANSCRIPT_VAULT
	for key, value in fields {command[key] = value}
	return command
}
transcript_test_apply :: proc(
	t: ^testing.T,
	state: ^State,
	op: string,
	fields := json.Object{},
) -> json.Object {
	command := transcript_test_command(state, op, fields)
	output, error := object(run(state, encode(command)))
	testing.expect(t, error == "" && output["ok"].(bool), text(output["error"]))
	if error != "" || !output["ok"].(bool) {return obj()}
	if _, planned := output["writes"];
	   planned {testing.expect(t, commit(state, text(command["id"]), state.revision + 1) == "")}
	result, _ := output["result"].(json.Object)
	return result
}
transcript_test_input :: proc(raw := TRANSCRIPT_FIXTURE) -> json.Object {
	encoded, _ := base64.encode(transmute([]u8)raw)
	input := obj(

	); input["title"], input["fileName"], input["original"], input["sourceUrl"] = "Caption evidence", "recording.vtt", encoded, "https://youtu.be/dQw4w9WgXcQ"
	return input
}

@(test)
youtube_url_lists_validate_before_discovery :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State
	init(&state)
	defer destroy(&state)
	first :: "https://youtu.be/dQw4w9WgXcQ"
	second :: "https://www.youtube.com/watch?v=D4uBfIe7SzA"
	playlist :: "https://www.youtube.com/playlist?list=PL123"
	command := obj()
	command["op"] = "youtube-inputs"
	command["inputUrls"] = first + ", " + second + "&list=PL123;\r\n https://youtube.com/shorts/dQw4w9WgXcQ ;"
	reply, _ := object(run(&state, encode(command)))
	items, _ := reply["result"].(json.Array)
	testing.expect(t, len(items) == 2)
	if len(items) == 2 {
		testing.expect(t, text(items[0].(json.Object)["url"]) == "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
		testing.expect(t, text(items[1].(json.Object)["url"]) == second)
	}
	command["inputUrls"] = playlist
	reply, _ = object(run(&state, encode(command)))
	items, _ = reply["result"].(json.Array)
	testing.expect(t, len(items) == 1 && text(items[0].(json.Object)["kind"]) == "playlist")

	list := strings.builder_make()
	for i in 0 ..< 100 {fmt.sbprintf(&list, "https://youtu.be/%011d\n", i)}
	command["inputUrls"] = strings.to_string(list)
	reply, _ = object(run(&state, encode(command)))
	items, _ = reply["result"].(json.Array)
	testing.expect(t, len(items) == 100)
	for raw in ([]string{
		" , ;\n", first + ";https://invalid.example", first + "," + playlist,
		playlist + "\n" + second, join(strings.to_string(list), first),
	}) {
		command["inputUrls"] = raw
		reply, _ = object(run(&state, encode(command)))
		testing.expect(t, !reply["ok"].(bool) && len(text(reply["error"])) > 0)
	}
	testing.expect(t, len(state.files) == 0 && state.pending == "" && state.revision == 0)
}

@(test)
caption_preflight_is_read_only_and_refuses_malformed_input_without_a_pending_plan :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State; init(&state); defer destroy(&state)
	input := transcript_test_input(); input["op"] = "inspect-intake"
	output, _ := object(run(&state, encode(input)))
	testing.expect(t, output["ok"].(bool))
	result, _ := output["result"].(json.Object)
	testing.expect(
		t,
		text(result["body"]) == "Alpha 😀.\n\nAlpha 😀." && number(result["cueCount"]) == 2,
	)
	testing.expect(t, len(state.files) == 0 && state.pending == "" && state.revision == 0)
	input = transcript_test_input(
		"WEBVTT\n\n00:bad --> 00:02.000\nBad",
	); input["op"] = "inspect-intake"
	output, _ = object(run(&state, encode(input)))
	testing.expect(
		t,
		!output["ok"].(bool) && strings.contains(text(output["error"]), "Caption line"),
	)
	testing.expect(t, len(state.files) == 0 && state.pending == "")
}

@(test)
caption_capture_preserves_original_timing_attributions_and_no_op_metadata_bytes :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State; init(&state); defer destroy(&state)
	transcript_test_apply(t, &state, "init")
	input := transcript_test_input()
	saved := transcript_test_apply(t, &state, "intake", input); hash := text(saved["id"])
	if hash == "" {return}
	metadata_path := join("sources/", hash, "/meta.json")
	original_path := join(
		"sources/",
		hash,
		"/originals/",
		portable.digest(TRANSCRIPT_FIXTURE),
		".bin",
	)
	testing.expect(t, state.files[original_path] == TRANSCRIPT_FIXTURE)
	before, revision := state.files[metadata_path], state.revision
	transcript_test_apply(t, &state, "intake", input)
	testing.expect(t, state.files[metadata_path] == before && state.revision == revision)
	input["language"] = "fr" // Keep a distinct attribution, never overwrite or ignore a correction.
	transcript_test_apply(t, &state, "intake", input)
	loaded, load_error := view(&state)
	testing.expect(t, load_error == "")
	item := source_item(loaded, hash)["result"].(json.Object)
	variants := item["transcripts"].(json.Array)
	testing.expect(
		t,
		len(variants) == 2 &&
		text(variants[0].(json.Object)["language"]) == "en" &&
		text(variants[1].(json.Object)["language"]) == "fr",
	)
	testing.expect(t, state.files[original_path] == TRANSCRIPT_FIXTURE)
	backup, backup_error := export_archive(&state)
	testing.expect(t, backup_error == "")
	preview: State; init(&preview); defer destroy(&preview)
	testing.expect(t, import_archive(&preview, transmute([]u8)backup) == "")
	testing.expect(
		t,
		preview.files[metadata_path] == state.files[metadata_path] &&
		preview.files[original_path] == TRANSCRIPT_FIXTURE,
	)
	query := obj(

	); query["sourceHash"], query["transcriptId"] = hash, variants[0].(json.Object)["id"]
	cues := transcript_page(&preview, query)["result"].(json.Object)["cues"].(json.Array)
	first := cues[0].(json.Object)
	testing.expect(
		t,
		number(first["startMs"]) == 1125 &&
		number(first["endMs"]) == 4500 &&
		text(first["startLabel"]) == "00:00:01.125",
	)
	testing.expect(
		t,
		len(first["speakers"].(json.Array)) == 1 &&
		number(first["marks"].(json.Array)[0].(json.Object)["offset"]) == 6,
	)
}

@(test)
caption_passage_mapping_survives_review_publication_and_rejects_split_surrogates :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State; init(&state); defer destroy(&state)
	transcript_test_apply(t, &state, "init")
	saved := transcript_test_apply(
		t,
		&state,
		"intake",
		transcript_test_input(),
	); hash := text(saved["id"])
	if hash == "" {return}
	input := obj(

	); input["sourceHash"], input["title"], input["start"], input["end"] = hash, "Caption knowledge", f64(0), f64(20)
	review := transcript_test_apply(t, &state, "excerpt", input)
	if text(review["id"]) == "" {return}
	draft_entry := obj(

	); draft_entry["decision"], draft_entry["body"] = "include", "Alpha 😀.\n\nAlpha 😀."
	draft := obj(

	); draft["reviewId"], draft["version"], draft["draft"] = review["id"], f64(1), arr(draft_entry)
	draft["reviewHash"] = review["reviewHash"]
	selected := transcript_test_apply(t, &state, "draft", draft)
	approval := obj(

	); approval["reviewId"], approval["version"], approval["confirmation"] = review["id"], selected["version"], "APPLY 1 CHANGES"
	approval["reviewHash"] = selected["reviewHash"]
	_, unpublished_error := export_archive(&state, true)
	testing.expect(t, unpublished_error != "")
	transcript_test_apply(t, &state, "approve", approval)
	loaded, load_error := view(&state)
	testing.expect(
		t,
		load_error == "" &&
		len(loaded.pages) == 1 &&
		loaded.pages[0].node.citations[0].quote == "Alpha 😀.\n\nAlpha 😀.",
	)
	check_markdown_export(t, &state, loaded.pages[0].node.id)
	index := obj()
	index["op"], index["itemId"], index["revision"] = "embedding-input", loaded.pages[0].node.id, loaded.pages[0].node.hash
	indexed, _ := object(run(&state, encode(index)))
	testing.expect(t, text(indexed["result"].(json.Array)[0]) == "Caption knowledge\n\nAlpha 😀.\n\nAlpha 😀.")
	index["revision"] = "stale"
	stale, _ := object(run(&state, encode(index)))
	testing.expect(t, !stale["ok"].(bool))
	summaries := transcript_summaries(loaded.sources[0].metadata)
	query := obj(

	); query["sourceHash"], query["transcriptId"], query["start"], query["end"] = hash, summaries[0].(json.Object)["id"], f64(0), f64(20)
	matched := transcript_page(&state, query)["result"].(json.Object)
	testing.expect(t, number(matched["total"]) == 2 && len(matched["cues"].(json.Array)) == 2)
	query["start"], query["end"] = f64(8), f64(9)
	precise := transcript_page(&state, query)["result"].(json.Object)["cues"].(json.Array)[0].(json.Object)
	testing.expect(
		t,
		number(precise["seekMs"]) == 2375 &&
		text(precise["seekLabel"]) == "00:00:02.375" &&
		strings.has_suffix(text(precise["seekUrl"]), "&t=2"),
	)
	query["start"], query["end"] = f64(7), f64(8)
	testing.expect(t, !transcript_page(&state, query)["ok"].(bool))
}

check_markdown_export :: proc(t: ^testing.T, state: ^State, id: string) {
	data, error := export_archive(state, true)
	testing.expect(t, error == "")
	reader: tar.Reader
	testing.expect(t, tar.open_from_bytes(&reader, transmute([]u8)data) == nil)
	defer tar.close(&reader)
	iterator := tar.iterator_create(&reader)
	defer tar.iterator_destroy(&iterator)
	count := 0
	for entry in tar.iterate(&iterator) {
		count += 1
		testing.expect(t, entry.path == join("Wiki/Caption-knowledge-", id, ".md"))
		raw := make([dynamic]u8)
		testing.expect(t, tar.extract_current(&iterator, &raw) == nil)
		testing.expect(t, string(raw[:]) == state.files[note_path(id)])
	}
	_, read_error := tar.iterator_error(&iterator)
	testing.expect(t, count == 1 && read_error == nil)
	testing.expect(t, markdown_name("../😀/", id) == join("Wiki/Page-", id, ".md"))
}

@(test)
rolling_caption_compilation_cites_the_original_timed_occurrence_after_restore :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State
	init(&state)
	defer destroy(&state)
	transcript_test_apply(t, &state, "init")
	// Two identical spoken rows with separate word timings, each displayed three times.
	raw :: "WEBVTT\n\n00:01.000 --> 00:02.990\nGo<00:02.000> 😀\n\n" +
	       "00:02.990 --> 00:03.000\nGo 😀\n\n" +
	       "00:03.000 --> 00:04.990\nGo 😀\n<00:03.125>Go 😀\n\n" +
	       "00:04.990 --> 00:05.000\nGo 😀\n\n" +
	       "00:05.000 --> 00:06.000\nGo 😀\nFinish.\n"
	saved := transcript_test_apply(t, &state, "intake", transcript_test_input(raw))
	hash := text(saved["id"])
	if hash == "" {return}
	body :: "Go 😀\n\nGo 😀\n\nGo 😀\nGo 😀\n\nGo 😀\n\nGo 😀\nFinish."
	testing.expect(t, state.files[join("sources/", hash, "/source.txt")] == body)
	command := transcript_test_command(&state, "compile")
	command["sourceHash"], command["expectedRevision"], command["inputBudget"] = hash, f64(state.revision), f64(4438)
	replies := make(json.Array)
	for response, index in ([]string{
		`{"claims":[{"claim":"Joined","quote":"Go 😀 Finish."}]}`,
		`{"claims":[{"claim":"Repeated.","passageId":2}]}`,
		`{"groups":[{"title":"Repeat","type":"concept","claimIds":[0]}]}`,
		`{"decisions":[{"group":0,"action":"new","pageId":null}]}`,
		`{"paragraphs":[{"text":"Repeated.","evidenceIds":[0],"operation":"append"}],"links":[]}`,
	}) {
		command["responses"] = replies
		step, _ := object(run(&state, encode(command)))
		request, ok := step["request"].(json.Object)
		testing.expect(t, ok && state.pending == "", text(step["error"]))
		if !ok {return}
		if index < 2 {
			input, _ := object(text(request["input"]))
			rows, _ := input["passages"].(json.Array)
			testing.expect(t, len(rows) == 3)
			if len(rows) != 3 {return}
			for expected, i in ([]string{"Go 😀", "Go 😀", "Finish."}) {
				pair := rows[i].(json.Array)
				testing.expect(t, len(pair) == 2 && number(pair[0]) == i64(i + 1) && text(pair[1]) == expected)
			}
		}
		command["capture"] = step["capture"]
		request["reply"] = response
		append(&replies, request)
	}
	command["responses"] = replies
	result := transcript_test_apply(t, &state, "compile", command)
	id := text(result["id"])
	if id == "" {return}
	archive, error := export_archive(&state)
	testing.expect(t, error == "")
	restored: State
	init(&restored)
	defer destroy(&restored)
	testing.expect(t, import_archive(&restored, transmute([]u8)archive) == "")
	testing.expect(t, restored.files[join("sources/", hash, "/originals/", portable.digest(raw), ".bin")] == raw)
	review, review_error := read_review(&restored, id)
	testing.expect(t, review_error == "" && len(review.changes) == 1)
	if len(review.changes) != 1 {return}
	proof := review.changes[0].page.node.citations[0]
	testing.expect(t, proof.quote == "Go 😀" && proof.start.(i64) == 20 && proof.end.(i64) == 25)
	metadata, _ := file_object(&restored, join("sources/", hash, "/meta.json"))
	query := obj()
	query["sourceHash"], query["transcriptId"] = hash, transcript_summaries(metadata)[0].(json.Object)["id"]
	query["start"], query["end"] = f64(20), f64(25)
	timing := transcript_page(&restored, query)["result"].(json.Object)
	testing.expect(t, number(timing["total"]) == 1 && number(timing["cues"].(json.Array)[0].(json.Object)["seekMs"]) == 3125)

	coverage := review.root["compilation"].(json.Object)
	for count in ([]int{1, 32, 33, model.MAX_EXTRACTION_BATCHES, model.MAX_EXTRACTION_BATCHES + 1}) {
		coverage["chunks"] = f64(count)
		review.root["compilation"] = coverage
		_, parse_error := portable.review_parse(encode(review.root), id)
		testing.expect(t, (parse_error == "") == (count <= model.MAX_EXTRACTION_BATCHES))
	}
}

@(test)
caption_maps_refuse_wrong_versions_missing_originals_and_changed_text :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State; init(&state); defer destroy(&state)
	transcript_test_apply(t, &state, "init")
	saved := transcript_test_apply(
		t,
		&state,
		"intake",
		transcript_test_input(),
	); hash := text(saved["id"])
	if hash == "" {return}
	metadata, _ := file_object(&state, join("sources/", hash, "/meta.json"))
	records := metadata["transcripts"].(json.Array); record := records[0].(json.Object)
	record["formatVersion"] = f64(2)
	testing.expect(
		t,
		validate_transcripts(
			&state,
			metadata,
			state.files[join("sources/", hash, "/source.txt")],
		) !=
		"",
	)
	record["formatVersion"] = f64(1)
	testing.expect(t, validate_transcripts(&state, metadata, "Unrelated source text") != "")
	record["originalHash"] = strings.repeat("a", 64)
	testing.expect(t, validate_transcripts(&state, metadata, "Alpha 😀.\n\nAlpha 😀.") != "")
	metadata["transcripts"] = json.Array{}
	testing.expect(t, validate_transcripts(&state, metadata, "Alpha 😀.\n\nAlpha 😀.") != "")
}

@(test)
caption_pages_are_bounded_and_markdown_long_extension_preserves_originals :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State; init(&state); defer destroy(&state)
	transcript_test_apply(t, &state, "init")
	raw := join("WEBVTT\n\n", strings.repeat("00:01.000 --> 00:02.000\nRepeated\n\n", 45))
	saved := transcript_test_apply(
		t,
		&state,
		"intake",
		transcript_test_input(raw),
	); hash := text(saved["id"])
	if hash == "" {return}
	metadata, _ := file_object(&state, join("sources/", hash, "/meta.json"))
	query := obj(

	); query["sourceHash"], query["transcriptId"] = hash, transcript_summaries(metadata)[0].(json.Object)["id"]
	first := transcript_page(&state, query)["result"].(json.Object)
	testing.expect(
		t,
		len(first["cues"].(json.Array)) == 40 &&
		number(first["total"]) == 45 &&
		first["hasMore"].(bool),
	)
	query["offset"] = f64(40)
	last := transcript_page(&state, query)["result"].(json.Object)
	testing.expect(
		t,
		len(last["cues"].(json.Array)) == 5 &&
		number(last["cues"].(json.Array)[0].(json.Object)["index"]) == 40 &&
		!last["hasMore"].(bool),
	)
	input := obj(

	); original_markdown := "\ufeff# Original\r\n\r\nEvidence."; encoded, _ := base64.encode(transmute([]u8)original_markdown)
	input["title"], input["fileName"], input["original"] = "Markdown", "notes.markdown", encoded
	markdown := transcript_test_apply(t, &state, "intake", input)
	loaded, load_error := view(&state)
	testing.expect(t, load_error == "")
	item := source_item(loaded, text(markdown["id"]))["result"].(json.Object)
	testing.expect(
		t,
		loaded.by_hash[text(item["id"])].text == "# Original\n\nEvidence." &&
		len(item["transcripts"].(json.Array)) == 0,
	)
}
