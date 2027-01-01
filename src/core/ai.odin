package browser_core

import compiler "../compiler"
import model "../model"
import portable "../portable"
import research "../research"
import captions "../transcript"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

Replay :: struct {
	replies: json.Array,
	index:   int,
	next:    json.Object,
}
replay_generate :: proc(
	role, system, input: string,
	cancel: ^i32,
	data: rawptr,
) -> (
	string,
	string,
) {
	replay := (^Replay)(data)
	if replay.index == len(replay.replies) {
		replay.next = obj(

		); replay.next["role"], replay.next["system"], replay.next["input"] = role, system, input
		return "", "Awaiting the explicitly requested model response"
	}
	entry, ok := replay.replies[replay.index].(json.Object)
	if !ok ||
	   text(entry["role"]) != role ||
	   text(entry["system"]) != system ||
	   text(entry["input"]) !=
		   input {return "", "The library or model transcript changed; no proposal was saved"}
	replay.index += 1
	return text(entry["reply"]), ""
}
compile_validator :: proc(fields: json.Object, data: rawptr) -> (json.Object, string) {
	page, error := portable.review_page(fields)
	return page.fields, error
}
compile_selector :: proc(
	titles: []string,
	pages: []compiler.Existing_Page,
	data: rawptr,
) -> (
	[]compiler.Existing_Page,
	string,
) {
	Ranked :: struct {
		page:  compiler.Existing_Page,
		score: int,
	}
	ranked := make([dynamic]Ranked)
	for page in pages {
		score := 0
		name := strings.to_lower(text(page.page["title"]))
		for title in titles {
			if name == strings.to_lower(title) {score += 100}
			for term in research.terms(strings.to_lower(title)) {if len(term) >= 3 && strings.contains(name, term) {score += 1}}
		}
		if score > 0 {append(&ranked, Ranked{page, score})}
	}
	slice.sort_by(
		ranked[:],
		proc(a, b: Ranked) -> bool {return(
				a.score > b.score ||
				a.score == b.score && a.page.id < b.page.id \
			)},
	)
	result := make([]compiler.Existing_Page, min(6, len(ranked)))
	for entry, index in ranked[:len(result)] {result[index] = entry.page}
	return result, ""
}
// Use a single verified timing track. Ambiguous attributions keep the complete
// canonical text. Never infer display repeats from text similarity alone.
compilation_gaps :: proc(state: ^State, source: Source) -> ([]compiler.Rolling_Gap, string) {
	records, _ := source.metadata["transcripts"].(json.Array)
	if len(records) == 0 {return nil, ""}
	record := records[0].(json.Object)
	if text(record["format"]) != "vtt" {return nil, ""}
	for other in records[1:] {
		if text(other.(json.Object)["originalHash"]) != text(record["originalHash"]) {return nil, ""}
	}
	parsed, _, error := parse_transcript_record(state, source.metadata, source.text, record)
	if error != "" {return nil, error}
	gaps := make([dynamic]compiler.Rolling_Gap)
	for i := 2; i < len(parsed.cues); i += 1 {
		previous, hold, next := parsed.cues[i-2], parsed.cues[i-1], parsed.cues[i]
		prefix := captions.rolling_prefix(previous, hold, next)
		if prefix > 0 {append(&gaps, compiler.Rolling_Gap{previous.end, next.start + prefix})}
	}
	return gaps[:], ""
}

compile_source :: proc(state: ^State, loaded: View, command: json.Object) -> json.Object {
	source, error := verified_source(loaded, text(command["sourceHash"]))
	if error != "" {return failure(error)}
	capture := portable.digest(
		join(
			research_revision(loaded),
			source.hash,
			portable.digest(state.files[join("sources/", source.hash, "/meta.json")]),
		),
	)
	if expected := text(command["capture"]); expected != "" {
		if expected !=
		   capture {return failure("The evidence or Wiki changed while preparing this proposal. Saved drafts are kept; try again")}
	} else if number(command["expectedRevision"]) !=
	   state.revision {return failure("The library changed; refresh it before preparing a proposal")}
	inspection := make(json.Array)
	for review in loaded.reviews {
		if review.kind != "ingest" {continue}
		hashes, _ := portable.array(review.root, "sourceHashes", 12)
		for hash in hashes {if text(hash) == source.hash {append(&inspection, review.root); break}}
	}
	if len(inspection) > 0 {
		fresh, _ := command["recompile"].(bool)
		if !fresh {
			result := obj(

			); result["id"], result["kind"], result["reused"], result["reviewSetHash"] = inspection[0].(json.Object)["id"], "review", true, portable.digest(encode(inspection))
			return success(result)
		}
		if text(command["confirmation"]) != "RECOMPILE 1 SOURCE" ||
		   text(command["reviewSetHash"]) !=
			   portable.digest(
				   encode(inspection),
			   ) {return failure("Inspect the current proposals and confirm RECOMPILE 1 SOURCE before creating a separate proposal")}
	}
	pages := make([]compiler.Existing_Page, len(loaded.pages))
	for page, index in loaded.pages {pages[index] = {
			id   = page.node.id,
			hash = page.node.hash,
			page = page.fields,
		}}
	input := compiler.Input {
		source_hash          = source.hash,
		source_title         = source.title,
		source_text          = source.text,
		policy_body          = loaded.policy,
		policy_hash          = portable.digest(loaded.policy),
		source_metadata_hash = portable.digest(
			state.files[join("sources/", source.hash, "/meta.json")],
		),
		extraction_verified  = source.verified,
		existing_pages       = pages,
	}
	replies, replies_ok := portable.array(command, "responses", compiler.MAX_CALLS)
	if !replies_ok {return failure("Compilation transcript is missing or exceeds its call bound")}
	budget, budget_ok := portable.integer(command, "inputBudget", 1, 32768)
	if !budget_ok {return failure("The checked model capacity is missing")}
	gaps, gap_error := compilation_gaps(state, source)
	if gap_error != "" {return failure(gap_error)}
	replay := Replay {
		replies = replies,
	}
	compiled, compile_error := compiler.compile_plan(
		input,
		compiler.Options{input_budget = int(budget), user_data = &replay, rolling_gaps = gaps},
		replay_generate,
		compile_selector,
		compile_validator,
		nil,
		nil,
	)
	if replay.next != nil {
		result := success(json.Null{}); result["request"], result["capture"] = replay.next, capture
		return result
	}
	if compile_error != "" {return failure(compile_error)}
	if replay.index !=
	   len(replay.replies) {return failure("The compilation transcript contains unused responses")}
	compiled.compilation["generationId"] = command["id"]
	return create_review(
		state,
		loaded,
		command,
		"ingest",
		arr(source.hash),
		compiled.changes,
		compiled.compilation,
	)
}

Research_Row :: struct {
	id, hash, title, body: string,
	claims:                []string,
	legacy_archive_only:   bool `json:"legacyArchiveOnly"`,
	contradicts:           []string,
	fields:                json.Object,
}
research_revision :: proc(loaded: View) -> string {
	rows := make([]Research_Row, len(loaded.pages))
	by_title := make(map[string]string)
	for page in loaded.pages {key, _ := portable.title_key(page.node.title); by_title[key] = page.node.id}
	for page, index in loaded.pages {
		claims := make([dynamic]string); seen := make(map[string]bool)
		for citation in page.node.citations {if !seen[citation.claim] {append(&claims, citation.claim); seen[citation.claim] = true}}
		contradicts := make([dynamic]string)
		relations, _ := portable.array(page.fields, "relationships", 50, true)
		for value in relations {
			relation := value.(json.Object); key, _ := portable.title_key(text(relation["target"]))
			if text(relation["type"]) == "contradicts" {
				if id, found := by_title[key]; found {
					seen := false; for current in contradicts {if current == id {seen = true}}
					if !seen {append(&contradicts, id)}
				}
			}
		}
		rows[index] = {
			id                  = page.node.id,
			hash                = page.node.hash,
			title               = page.node.title,
			body                = page.node.body,
			claims              = make([]string, 0),
			legacy_archive_only = len(page.node.citations) == 0 && page.legacy_hash != "",
			contradicts         = make([]string, 0),
			fields              = page.fields,
		}
		if len(claims) >
		   0 {rows[index].claims = claims[:]}; if len(contradicts) > 0 {rows[index].contradicts = contradicts[:]}
	}
	raw, _ := json.marshal(rows, {sort_maps_by_key = true})
	return portable.digest(fmt.aprintf("%d:%s%s", len(loaded.policy), loaded.policy, string(raw)))
}
prepare_question :: proc(loaded: View, command: json.Object) -> (research.Prepared, string) {
	question, error := research.normalize_question(text(command["question"]))
	if error != "" {return {}, error}
	budget, budget_ok := portable.integer(command, "inputBudget", 1, 32768)
	if !budget_ok {return {}, "A checked model capacity is required"}
	Ranked :: struct {
		page:  portable.Page,
		score: int,
	}
	ranked := make([dynamic]Ranked)
	words := research.terms(strings.to_lower(research.remove_stop_words(question)))
	for page in loaded.pages {
		if len(page.node.citations) == 0 {continue}
		body := strings.to_lower(join(page.node.title, " ", page.node.body)); score := 0
		for word in words {if len(word) >= 3 && strings.contains(body, word) {score += 1}}
		if score > 0 {append(&ranked, Ranked{page, score})}
	}
	slice.sort_by(
		ranked[:],
		proc(a, b: Ranked) -> bool {return(
				a.score > b.score ||
				a.score == b.score && a.page.node.id < b.page.node.id \
			)},
	)
	selected := make([dynamic]portable.Page)
	for entry in ranked[:min(6, len(ranked))] {append(&selected, entry.page)}
	// Include linked opposing reports in the bounded context, regardless of keyword rank.
	for page in selected[:] {
		relations, _ := portable.array(page.fields, "relationships", 50, true)
		for value in relations {
			relation := value.(json.Object); if text(relation["type"]) != "contradicts" {continue}
			for target in loaded.pages {
				if target.node.title != text(relation["target"]) || len(selected) >= 8 {continue}
				found :=
					false; for current in selected {if current.node.id == target.node.id {found = true}}
				if !found && len(target.node.citations) > 0 {append(&selected, target)}
			}
		}
	}
	pages := make([]research.Page, len(selected))
	for page, index in selected {
		claims := make([dynamic]string); seen := make(map[string]bool)
		for citation in page.node.citations {if !seen[citation.claim] {append(&claims, citation.claim); seen[citation.claim] = true}}
		pages[index] = {
			id     = page.node.id,
			hash   = page.node.hash,
			title  = page.node.title,
			body   = page.node.body,
			claims = claims[:],
		}
	}
	return research.prepare(
		research.Input {
			question = question,
			policy_body = loaded.policy,
			policy_hash = portable.digest(loaded.policy),
			pages = pages,
		},
		research.Options{input_budget = int(budget)},
	)
}
ask :: proc(state: ^State, loaded: View, command: json.Object) -> json.Object {
	if text(command["vaultId"]) !=
	   loaded.id {return failure("This research belongs to a different open library")}
	capture := research_revision(loaded)
	if expected := text(command["capture"]); expected != "" {
		if expected !=
		   capture {return failure("The Wiki or policy changed; ask this question again using current pages")}
	} else if number(command["expectedRevision"]) !=
	   state.revision {return failure("The library changed; refresh it before asking")}
	prepared, error := prepare_question(loaded, command)
	if error != "" {return failure(error)}
	raw, response_present := command["response"].(string)
	corrected := false
	if value, present := command["answerCorrection"]; present {
		flag, valid := value.(bool)
		if !valid {return failure("Answer correction flag is invalid")}
		corrected = flag
	}
	if corrected &&
	   !response_present {return failure("Answer correction requires a complete model response")}
	if !response_present {
		request := obj(

		); request["role"], request["system"], request["input"] = "ask", prepared.system, prepared.input_json
		result := success(
			json.Null{},
		); result["request"], result["capture"] = request, capture; return result
	}
	answer, answer_error, correctable := research.check_answer(prepared, raw)
	if answer_error != "" {
		if correctable && !corrected && text(command["op"]) == "ask" {
			request := obj(

			); request["role"], request["system"], request["input"] = "ask", research.correction_system(prepared.system), prepared.input_json
			result := success(
				json.Null{},
			); result["request"], result["capture"], result["answerCorrection"] = request, capture, true
			return result
		}
		if corrected {return failure(join("One citation correction was unsuccessful; no answer was accepted. ", answer_error))}
		return failure(answer_error)
	}
	result := obj(

	); result["text"], result["question"], result["policyHash"], result["researchRevision"] = answer.text, prepared.question, portable.digest(loaded.policy), research_revision(loaded)
	citations := make(json.Array)
	for citation in answer.citations {
		page, _ := find_page(loaded, citation.page_id)
		entry := obj(

		); entry["pageId"], entry["pageHash"], entry["pageTitle"], entry["claim"], entry["quote"], entry["legacyArchiveOnly"] = citation.page_id, citation.page_hash, page.node.title, citation.claim, citation.quote, false
		primary := make(json.Array)
		for proof in page.node.citations {if proof.claim == citation.quote {append(&primary, portable.review_citation_object(proof))}}
		if len(primary) == 0 {return failure("The answer lacks immutable source provenance")}
		entry["sourceCitations"] = primary; append(&citations, entry)
	}
	result["citations"] = citations
	return success(result)
}
saved_answers :: proc(state: ^State, loaded: View) -> (json.Array, string) {
	raw, present := state.files["research-answers.json"]
	if !present {return make(json.Array), ""}
	root, error := object(raw); answers, ok := portable.array(root, "answers", 128)
	if error != "" ||
	   !ok ||
	   len(raw) > 4 << 20 ||
	   number(root["formatVersion"]) !=
		   1 {return nil, "Saved research is malformed; preserve the original backup"}
	manifest, _ := file_object(state, "vault.json")
	ids, tasks := make(map[string]bool), make(map[string]bool)
	for value in answers {
		record, record_ok := value.(json.Object)
		if !record_ok {return nil, "A saved finding is invalid"}
		if record_error := portable.answer_validate(record, browser_endpoint);
		   record_error != "" {return nil, record_error}
		id, task := text(record["id"]), text(record["taskId"])
		if ids[id] ||
		   tasks[task] ||
		   text(record["vaultId"]) !=
			   text(
				   manifest["vaultId"],
			   ) {return nil, "Saved findings contain duplicate or foreign identities"}
		ids[id], tasks[task] = true, true
		citations, _ := portable.array(record, "citations", 30)
		for citation_value in citations {
			citation := citation_value.(json.Object); proofs, _ := portable.array(citation, "sourceCitations", 100)
			for proof_value in proofs {
				proof := proof_value.(json.Object); source, source_error := verified_source(loaded, text(proof["sourceHash"]))
				quote, valid := source_passage(
					source,
					number(proof["start"]),
					number(proof["end"]),
				)
				if source_error != "" ||
				   !valid ||
				   quote !=
					   text(proof["quote"]) {return nil, "Saved research source evidence changed"}
			}
		}
	}
	return answers, ""
}
browser_endpoint :: proc(value: string) -> bool {
	if len(value) > 128 || !strings.has_prefix(value, "http://") {return false}
	rest := strings.trim_suffix(value[7:], "/")
	if strings.has_prefix(
		rest,
		"127.0.0.1",
	) {rest = rest[9:]} else if strings.has_prefix(rest, "[::1]") {rest = rest[5:]} else {return false}
	if rest == "" {return true}
	if !strings.has_prefix(rest, ":") || len(rest) < 2 || len(rest) > 6 {return false}
	port := 0
	for c in rest[1:] {if c < '0' || c > '9' {return false}; port = port * 10 + int(c - '0')}
	return port > 0 && port <= 65535
}
save_answer :: proc(
	state: ^State,
	loaded: View,
	command: json.Object,
	brief := false,
) -> json.Object {
	validated := ask(state, loaded, command)
	if ok, _ := validated["ok"].(bool); !ok {return validated}
	answer, valid_answer := validated["result"].(json.Object)
	if !valid_answer {return failure("Finish the answer before saving it")}
	if brief {
		title, title_ok := portable.field(command, "title", 120)
		if !title_ok {return failure("Give the brief a title")}
		fields := obj(

		); fields["title"], fields["type"], fields["body"] = title, "synthesis", answer["text"]
		fields["tags"], fields["links"], fields["relationships"] =
			make(json.Array), make(json.Array), make(json.Array)
		citations, revisions, hashes, links :=
			make(json.Array), make(json.Array), make(json.Array), make(json.Array)
		seen_pages, seen_sources := make(map[string]bool), make(map[string]bool)
		for value in answer["citations"].(json.Array) {
			citation := value.(json.Object); page, _ := find_page(loaded, text(citation["pageId"]))
			if !seen_pages[page.node.id] {rev := obj(); rev["id"], rev["hash"] = page.node.id, page.node.hash; append(&revisions, rev); append(&links, page.node.title); seen_pages[page.node.id] = true}
			for proof in citation["sourceCitations"].(json.Array) {
				entry := json.clone_value(
					proof,
				).(json.Object); entry["claim"] = citation["claim"]; append(&citations, entry)
				hash := text(
					entry["sourceHash"],
				); if !seen_sources[hash] {append(&hashes, hash); seen_sources[hash] = true}
			}
		}
		fields["citations"], fields["revisions"], fields["links"] = citations, revisions, links
		change := obj(

		); change["action"], change["pageId"], change["baseHash"], change["page"] = "new", json.Null{}, json.Null{}, fields
		return create_review(state, loaded, command, "brief", hashes, arr(change))
	}
	items, store_error := saved_answers(state, loaded)
	if store_error != "" {return failure(store_error)}
	if len(items) >= 128 {return failure("This library already contains 128 saved answers")}
	for value in items {
		known := value.(json.Object)
		if text(known["taskId"]) == text(command["taskId"]) {return success(known)}
		if text(known["id"]) ==
		   text(command["id"]) {return failure("This answer identity belongs to a saved finding")}
	}
	answer["formatVersion"], answer["id"], answer["taskId"], answer["vaultId"], answer["createdAt"] =
		f64(1), command["id"], command["taskId"], loaded.id, command["now"]
	for key in ([]string{"model", "endpoint", "modelDigest", "context"}) {answer[key] = command[key]}
	if !portable.uuid(text(answer["taskId"])) ||
	   !model.valid_digest(
			   text(answer["modelDigest"]),
		   ) {return failure("The original model task identity is missing")}
	answer["retrieval"], answer["briefEligible"] = "keyword", true
	answer["requestHash"], answer["resultHash"] =
		portable.digest(prepared_request(loaded, command)),
		portable.digest(text(command["response"]))
	answer["limits"] = "Generated from the cited Wiki passages. Exact quotations establish provenance, not factual correctness or complete evidence coverage."
	answer["openQuestions"] = "No separate open questions were recorded."
	if validation_error := portable.answer_validate(answer, browser_endpoint);
	   validation_error != "" {return failure(validation_error)}
	append(&items, answer)
	root := obj(); root["formatVersion"], root["answers"] = f64(1), items
	raw := join(encode(root), "\n")
	if len(raw) > 4 << 20 {return failure("Saved research exceeds its 4 MiB collection bound")}
	writes := make(json.Array); write(state, &writes, "research-answers.json", raw)
	return plan(state, command, writes, answer)
}
prepared_request :: proc(loaded: View, command: json.Object) -> string {
	prepared, _ := prepare_question(loaded, command)
	if corrected, _ := command["answerCorrection"].(bool);
	   corrected {prepared.system = research.correction_system(prepared.system)}
	return join(prepared.system, prepared.input_json)
}

brief_from_finding :: proc(state: ^State, loaded: View, command: json.Object) -> json.Object {
	items, error := saved_answers(state, loaded)
	if error != "" {return failure(error)}
	for value in items {
		record := value.(json.Object)
		if text(record["id"]) != text(command["answerId"]) {continue}
		eligible, _ := record["briefEligible"].(bool)
		if !eligible {return failure("This historical finding lacks the primary evidence needed for a Wiki brief")}
		if text(record["researchRevision"]) !=
		   research_revision(
			   loaded,
		   ) {return failure("Your Wiki changed since this finding was saved. Ask the question again before creating a brief.")}
		response := obj(); response["text"] = record["text"]; citations := make(json.Array)
		for item in record["citations"].(json.Array) {
			citation := item.(json.Object); proof := obj()
			for key in ([]string{"pageId", "pageHash", "claim", "quote"}) {proof[key] = citation[key]}
			append(&citations, proof)
		}
		response["citations"] = citations
		request := json.clone_value(command).(json.Object)
		request["question"], request["capture"], request["response"], request["inputBudget"] =
			record["question"], record["researchRevision"], encode(response), f64(32768)
		return save_answer(state, loaded, request, true)
	}
	return failure("This finding is no longer saved")
}
