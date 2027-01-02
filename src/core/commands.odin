package browser_core

import portable "../portable"
import "core:encoding/json"

initialize :: proc(state: ^State, command: json.Object) -> json.Object {
	if len(state.files) != 0 {return failure("This library is already initialized")}
	id := text(command["vaultId"])
	if !portable.uuid(id) {return failure("The library needs a secure identity")}
	title, ok := portable.field(command, "title", 300)
	if !ok {title = "Your library"}
	manifest := obj()
	manifest["formatVersion"], manifest["application"] = f64(2), APPLICATION
	manifest["vaultId"], manifest["createdAt"], manifest["title"] = id, command["now"], title
	writes := make(json.Array)
	write(state, &writes, "vault.json", join(encode(manifest), "\n"))
	write(state, &writes, "schema.md", POLICY + "\n")
	return plan(state, command, writes, manifest)
}
intake :: proc(state: ^State, command: json.Object) -> json.Object {
	p, error := prepare_intake(command)
	if error != "" {return failure(error)}
	title, name, canonical := p.title, p.name, p.canonical
	hash, original_hash := portable.digest(canonical), portable.digest(p.original)
	base := join("sources/", hash)
	meta, meta_error := file_object(state, join(base, "/meta.json"))
	reused := meta_error == ""
	if !reused {
		meta = obj(

		); meta["hash"], meta["title"], meta["sourceType"], meta["createdAt"], meta["extractedTextHash"] = hash, title, "markdown" if p.media == "text/markdown" else "text", command["now"], hash
		meta["originals"], meta["labels"] = make(json.Array), make(json.Array)
	}
	labels, _ := meta["labels"].(json.Array)
	label_found := false; for label in labels {if text(label) == title {label_found = true}}
	if !label_found {append(&labels, title)}; meta["labels"] = labels
	originals, _ := meta["originals"].(json.Array)
	original_found :=
		false; for original in originals {if text(original.(json.Object)["hash"]) == original_hash {original_found = true}}
	if !original_found {
		original := obj(

		); original["hash"], original["fileName"], original["mediaType"], original["size"] = original_hash, name, p.media, f64(len(p.original))
		append(&originals, original)
	}
	if len(labels) > 100 ||
	   len(originals) >
		   100 {return failure("This source already has the maximum retained labels or originals")}
	meta["originals"] = originals
	attribution_added := false
	if p.format != "" {
		records, _ := meta["transcripts"].(json.Array)
		record := transcript_record(p, original_hash)
		found := false
		for value in records {if encode(value) == encode(record) {found = true; break}}
		if !found {
			if len(records) >=
			   100 {return failure("This source already has 100 transcript attributions")}
			append(&records, record); meta["transcripts"] = records; attribution_added = true
		}
	}
	writes := make(json.Array)
	if !reused {write(state, &writes, join(base, "/source.txt"), canonical)}
	if !original_found {write(state, &writes, join(base, "/originals/", original_hash, ".bin"), p.original)}
	if !reused ||
	   !label_found ||
	   !original_found ||
	   attribution_added {write(state, &writes, join(base, "/meta.json"), join(encode(meta), "\n"))}
	result := obj(

	); result["kind"], result["id"], result["title"], result["reused"] = "source", hash, meta["title"], reused
	result["attributionAdded"] = attribution_added
	return plan(state, command, writes, result)
}
source_item :: proc(loaded: View, hash: string) -> json.Object {
	source, error := verified_source(loaded, hash)
	if error != "" {return failure(error)}
	// The host reads the verified text via file_read outside the JSON envelope.
	result := obj(

	); result["kind"], result["id"], result["title"], result["revision"] = "source", source.hash, source.title, source.hash
	result["extractionVerified"] = source.verified
	result["originals"] = source.metadata["originals"]
	result["transcripts"] = transcript_summaries(source.metadata)
	result["vaultId"] = loaded.id
	return success(result)
}
page_item :: proc(state: ^State, loaded: View, id: string) -> json.Object {
	for page in loaded.pages {
		if page.node.id != id {continue}
		result := json.clone_value(page.fields).(json.Object)
		result["kind"], result["id"], result["revision"], result["body"] =
			"page", id, page.node.hash, page.node.body
		return success(result)
	}
	return failure("This Wiki page is no longer in the library")
}
// The worker has already validated the library at load or commit. Only parse
// the requested revision here, avoiding a full library scan per indexed page.
embedding_input :: proc(state: ^State, command: json.Object) -> json.Object {
	id := text(command["itemId"])
	if !portable.uuid(id) {return failure("Invalid Wiki page identity")}
	raw := state.files[note_path(id)]
	if raw == "" || portable.digest(raw) != text(command["revision"]) {
		return failure("The Wiki page changed before indexing")
	}
	page, ok := portable.parse_page(raw, id)
	if !ok {return failure("The Wiki page could not be read")}
	return success(embedding_chunks(join(page.node.title, "\n\n", page.node.body)))
}

// Keep every scalar exactly once. Prefer a word boundary in the last quarter.
embedding_chunks :: proc(content: string) -> json.Array {
	input := content
	chunks := make(json.Array)
	for len(input) > 0 {
		end, boundary, units := len(input), 0, 0
		for c, offset in input {
			units += 2 if c > 0xffff else 1
			if units > 2048 {
				end = boundary if boundary > 0 else offset
				break
			}
			if units >= 1536 && (c == ' ' || c == '\n') {boundary = offset + 1}
		}
		append(&chunks, input[:end])
		input = input[end:]
	}
	return chunks
}

run :: proc(state: ^State, raw: string) -> string {
	command, parse_error := object(raw)
	if parse_error != "" {return encode(failure(parse_error))}
	op := text(command["op"])
	keys := "op|id|now|vaultId"
	switch op {
	case "commit":
		keys = join(keys, "|revision")
	case "init":
		keys = join(keys, "|vaultId|title")
	case "library", "status":
		keys = join(keys, "|query|kind|page")
	case "sqlite-status":
		keys = join(keys, "|pageRevisions")
	case "intake", "inspect-intake":
		keys = join(keys, "|title|fileName|original|sourceUrl|language|captionOrigin")
	case "youtube-language":
		keys = join(keys, "|language")
	case "youtube-inputs":
		keys = join(keys, "|inputUrls")
	case "youtube-input", "youtube-cache":
		keys = join(keys, "|inputUrl|language")
	case "youtube-playlist", "youtube-video":
		keys = join(keys, "|inputUrl|language|metadata")
	case "youtube-profile":
		keys = join(keys, "|runtimeUrl|relayUrl|language|appOrigin")
	case "youtube-capture":
		keys = join(keys, "|inputUrl|language|metadata|fileName|original")
	case "transcript":
		keys = join(keys, "|sourceHash|transcriptId|offset|start|end")
	case "excerpt":
		keys = join(keys, "|sourceHash|title|start|end")
	case "edit-page":
		keys = join(keys, "|itemId|revision|body")
	case "embedding-input":
		keys = join(keys, "|itemId|revision")
	case "review":
		keys = join(keys, "|reviewId")
	case "draft":
		keys = join(keys, "|reviewId|version|reviewHash|draft")
	case "approve", "reject":
		keys = join(keys, "|reviewId|version|reviewHash|confirmation")
	case "undo":
		keys = join(keys, "|operationId|confirmation")
	case "item", "suggestions":
		keys = join(keys, "|kind|itemId")
	case "keep-lead":
		keys = join(keys, "|a|b|note")
	case "edit-lead-note":
		keys = join(keys, "|leadId|expectedNote|note")
	case "remove-lead":
		keys = join(keys, "|leadId|expectedNote")
	case "compile":
		keys = join(
			keys,
			"|sourceHash|capture|expectedRevision|responses|inputBudget|recompile|reviewSetHash|confirmation",
		)
	case "ask", "save-answer", "save-brief":
		keys = join(
			keys,
			"|question|capture|expectedRevision|response|answerCorrection|inputBudget|title|model|endpoint|modelDigest|context|taskId",
		)
	case "brief-from-finding":
		keys = join(keys, "|answerId|title")
	}
	if key_error := portable.review_keys(command, keys, "browser command");
	   key_error != "" {return encode(failure(key_error))}
	if op == "commit" {
		error := commit(state, text(command["id"]), number(command["revision"]))
		return encode(failure(error) if error != "" else success(f64(state.revision)))
	}
	if op ==
	   "abort" {delete(state.pending, state.allocator); state.pending = ""; return encode(success(true))}
	if op == "init" {return encode(initialize(state, command))}
	if op == "embedding-input" {return encode(embedding_input(state, command))}
	if op == "inspect-intake" {return encode(inspect_intake(command))}
	if op == "youtube-inputs" {return encode(youtube_inputs(text(command["inputUrls"])))}
	if op == "youtube-input" ||
	   op == "youtube-playlist" ||
	   op == "youtube-video" ||
	   op == "youtube-profile" ||
	   op == "youtube-language" {return encode(youtube_query(command))}
	loaded, load_error := view(state)
	if load_error != "" {return encode(failure(load_error))}
	result: json.Object
	switch op {
	case "status", "library":
		result = catalogue(state, loaded, command)
	case "sqlite-status":
		if !sqlite_pages_match(loaded.pages, command["pageRevisions"]) {
			return encode(failure("The saved Wiki pages do not match their SQLite revisions."))
		}
		result = catalogue(state, loaded, command)
	case "file-list":
		paths := make(json.Array); for path in state.files {append(&paths, path)}
		result = success(paths)
	case "embedding-pages":
		pages := make(json.Array)
		for page in loaded.pages {
			item := obj()
			item["id"], item["title"], item["revision"] = page.node.id, page.node.title, page.node.hash
			append(&pages, item)
		}
		result = success(pages)
	case "intake":
		result = intake(state, command)
	case "youtube-capture":
		result = youtube_capture(state, command)
	case "youtube-cache":
		result = youtube_cached(loaded, command)
	case "transcript":
		result = transcript_page(state, command)
	case "excerpt":
		result = excerpt(state, loaded, command)
	case "edit-page":
		result = edit_page(state, loaded, command)
	case "reviews":
		result = review_list(loaded)
	case "review":
		result = review_detail(state, command)
	case "draft":
		result = save_draft(state, command)
	case "approve":
		result = approve(state, loaded, command)
	case "reject":
		result = approve(state, loaded, command, true)
	case "history":
		result = history(state)
	case "undo":
		result = undo(state, command)
	case "suggestions":
		result = suggestions(state, loaded, command)
	case "keep-lead":
		result = keep_lead(state, loaded, command)
	case "edit-lead-note", "remove-lead":
		result = change_saved_lead(state, loaded, command)
	case "connections":
		result = connections(state, loaded)
	case "compile":
		result = compile_source(state, loaded, command)
	case "ask":
		result = ask(state, loaded, command)
	case "save-answer":
		result = save_answer(state, loaded, command)
	case "save-brief":
		result = save_answer(state, loaded, command, true)
	case "brief-from-finding":
		result = brief_from_finding(state, loaded, command)
	case "item":
		if text(command["kind"]) ==
		   "source" {result = source_item(loaded, text(command["itemId"]))} else if text(command["kind"]) == "answer" {
			answers, _ := saved_answers(
				state,
				loaded,
			); result = failure("This finding is no longer saved")
			for value in answers {answer := value.(json.Object); if text(answer["id"]) == text(command["itemId"]) {answer["kind"] = "answer"; result = success(answer); break}}
		} else {result = page_item(state, loaded, text(command["itemId"]))}
	case:
		result = failure("This operation is not supported")
	}
	// Reuse does not produce a write plan. Let the host verify the same
	// snapshot before reporting that the requested work is already saved.
	if (text(command["id"]) != "" || op == "youtube-cache") &&
	   !("writes" in result) &&
	   !("request" in result) {
		result["baseRevision"], result["vaultId"] = f64(state.revision), loaded.id
	}
	return encode(result)
}
