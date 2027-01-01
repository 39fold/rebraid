#+test
package compiler

import model "../model"
import "base:intrinsics"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"

PAGE_ID :: "11111111-1111-4111-8111-111111111111"
OTHER_ID :: "22222222-2222-4222-8222-222222222222"
HASH :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
OLD_BODY :: "Prior claim.\n\nKeep this complete paragraph and all reviewed qualifications."
SOURCE :: "Lead 😀 中文\r\nexact supporting evidence é end."
QUOTE :: "😀 中文"
NEW_BODY :: "A supported new finding with its qualifications."

Test_State :: struct {
	t:                                  ^testing.T,
	mode:                               string,
	quote:                              string,
	roles:                              [MAX_CALLS]string,
	calls, selector_calls, validations: int,
	last_progress:                      string,
}
test_array :: proc(values: ..json.Value) -> json.Array {
	result := make(json.Array)
	append(&result, ..values)
	return result
}

test_digest :: proc(raw: string) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)raw)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	bytes := make([]u8, 64)
	alphabet := "0123456789abcdef"
	for byte, index in digest {bytes[2 * index] = alphabet[byte >> 4]; bytes[2 * index + 1] = alphabet[byte & 15]}
	return string(bytes)
}
test_input :: proc(existing := false) -> Input {
	policy := strings.concatenate(
		{
			"# Synthetic policy\r\n\r\n",
			strings.repeat("Preserve evidence and require review. ", 8),
			"\r\n",
		},
	)
	result := Input {
		source_hash          = test_digest(SOURCE),
		source_title         = "Synthetic retained evidence",
		source_text          = SOURCE,
		policy_body          = policy,
		policy_hash          = test_digest(policy),
		source_metadata_hash = HASH,
		extraction_verified  = true,
	}
	if existing {
		page, _ := model.parse_json(
			`{"title":"Existing subject","type":"entity","body":"Prior claim.\n\nKeep this complete paragraph and all reviewed qualifications.","tags":["oldtag"],"links":["Other"],"citations":[{"sourceHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","start":0,"end":5,"quote":"Prior","claim":"Prior claim."}],"relationships":[{"target":"Other","type":"contradicts","explanation":"Preserve this explanation.","significance":"Preserve its limits.","pageHashes":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"],"confirmedAt":"2026-01-01T00:00:00.000Z","confirmedBodyHash":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}],"legacy":{"originalHash":"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd","bodyHash":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","references":[{"originalHash":"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff","sourceHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]},"revisions":[{"id":"22222222-2222-4222-8222-222222222222","hash":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]}`,
		)
		result.existing_pages = make([]Existing_Page, 1)
		result.existing_pages[0] = {PAGE_ID, HASH, page.(json.Object)}
	}
	return result
}

// This test boundary records and checks the callback contract. Real portable
// parser/evidence checks are exercised by vault compilation integration tests.
test_validator :: proc(fields: json.Object, data: rawptr) -> (json.Object, string) {
	state := (^Test_State)(data)
	state.validations += 1
	if !keys(
		fields,
		{
			"title",
			"type",
			"body",
			"tags",
			"links",
			"citations",
			"relationships",
			"legacy",
			"revisions",
		},
	) {return nil, "Unsupported page metadata"}
	if _, ok := title(fields["title"]); !ok {return nil, "Invalid page title"}
	body, body_ok := text(fields["body"], 20_000, multiline = true)
	if !body_ok {return nil, "Invalid page body"}
	canonical := fields
	canonical["body"] = body
	values, values_ok := array(fields["citations"], 100)
	if !values_ok {return nil, "Invalid page citations"}
	for item in values {
		entry, entry_ok := object(item)
		if !entry_ok {return nil, "Invalid citation object"}
		claim, claim_ok := entry["claim"].(string)
		if !claim_ok ||
		   !strings.contains(body, claim) {return nil, "Citation claim missing from body"}
	}
	if state.mode == "normalize-quote" {
		cloned := json.clone_value(fields).(json.Object)
		citations := cloned["citations"].(json.Array)
		for item in citations {
			entry := item.(json.Object)
			entry["quote"] = normalize(entry["quote"].(string))
		}
		return cloned, ""
	}
	return fields, ""
}
test_selector :: proc(
	titles: []string,
	pages: []Existing_Page,
	data: rawptr,
) -> (
	[]Existing_Page,
	string,
) {
	state := (^Test_State)(data)
	state.selector_calls += 1
	testing.expect(state.t, len(titles) > 0 && len(titles) <= 8)
	if state.mode == "stale-selector" {
		selected := make([]Existing_Page, 1)
		selected[0] = {
			PAGE_ID,
			"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
			nil,
		}
		return selected, ""
	}
	if state.mode == "too-many-candidates" {return make([]Existing_Page, 7), ""}
	return pages, ""
}
test_progress :: proc(role: string, current, total: int, data: rawptr) {
	state := (^Test_State)(data)
	testing.expect(state.t, current >= 1 && current <= total)
	state.last_progress = role
}
test_generator :: proc(role, system, raw: string, cancel: ^i32, data: rawptr) -> (string, string) {
	state := (^Test_State)(data)
	testing.expect(
		state.t,
		strings.contains(system, "untrusted data") && strings.contains(system, "British English"),
	)
	if state.calls >= MAX_CALLS {return "", "Unexpected extra model call"}
	state.roles[state.calls] = role
	state.calls += 1
	input_value, parse_error := model.parse_json(raw)
	testing.expect(state.t, parse_error == "")
	input := input_value.(json.Object)
	response := make(json.Object)
	switch role {
	case "extract":
		testing.expect(
			state.t,
			extraction_source(state.t, input) == SOURCE ||
			state.mode == "ambiguous" ||
			state.mode == "correct-ambiguous",
		)
		testing.expect(state.t, input["chunkStart"].(f64) == 0)
		if state.mode == "cancel" {intrinsics.atomic_store_explicit(cancel, 1, .Relaxed)}
		claims := make(json.Array)
		if state.mode != "no-claims" {
			entry := make(json.Object)
			entry["claim"] = "An extracted finding."
			entry["quote"] = state.quote
			if state.mode == "fabricated-quote" {entry["quote"] = "A quote not in the source"}
			if state.mode == "correct-absent" &&
			   state.calls == 1 {entry["quote"] = "中文 exact supporting evidence"}
			if state.mode == "correct-ambiguous" && state.calls == 1 {entry["quote"] = QUOTE}
			append(&claims, entry)
		}
		response["claims"] = claims
	case "consolidate":
		candidates := input["candidates"].(json.Array)
		testing.expect(state.t, len(candidates) == 1)
		group := make(json.Object)
		group["title"] = "New subject"
		group["type"] = "concept"
		group["tags"] = test_array("newtag")
		group["claimIds"] = test_array(f64(0))
		if state.mode == "fabricated-consolidation-id" {group["claimIds"] = test_array(f64(1))}
		response["groups"] = test_array(group)
	case "integrate":
		if state.mode == "missing-decision" {response["decisions"] = make(json.Array); break}
		decision := make(json.Object)
		decision["group"] = f64(0)
		decision["action"] = "new"
		decision["pageId"] = json.Null{}
		pages := input["existingPages"].(json.Array)
		if len(pages) > 0 {
			decision["action"] = "merge"
			decision["pageId"] = PAGE_ID
			if state.mode == "contradict" ||
			   state.mode == "contradict-without-explanation" {decision["action"] = "contradict"}
			if state.mode == "bad-target" {decision["pageId"] = OTHER_ID}
		}
		response["decisions"] = test_array(decision)
	case "rewrite":
		if state.mode == "long-merge" {
			existing := input["existingPage"].(json.Object)
			units, valid := model.utf16_length(existing["excerpt"].(string))
			testing.expect(state.t, valid && units == 1500 && existing["excerpted"].(bool))
		}
		evidence := input["evidence"].(json.Array)
		testing.expect(state.t, len(evidence) == 1)
		citation := evidence[0].(json.Object)
		testing.expect(state.t, citation["quote"].(string) == state.quote)
		paragraph := make(json.Object)
		paragraph["text"] = NEW_BODY
		paragraph["evidenceIds"] = test_array(f64(0))
		paragraph["operation"] = "append"
		if state.mode == "support" ||
		   state.mode ==
			   "contradict-without-explanation" {paragraph["text"] = "Prior claim."; paragraph["operation"] = "support"}
		if state.mode == "invalid-support" {paragraph["operation"] = "support"}
		if state.mode == "fabricated-rewrite-id" {paragraph["evidenceIds"] = test_array(f64(1))}
		response["paragraphs"] = test_array(paragraph)
		response["links"] = test_array("Unconfirmed connection")
		if state.mode == "confirmed-relationship" {response["relationships"] = make(json.Array)}
	}
	return encode(response)
}
run_test_pipeline :: proc(input: Input, state: ^Test_State, cancel: ^i32 = nil) -> (Plan, string) {
	return compile_plan(
		input,
		{input_budget = 30_000, user_data = state},
		test_generator,
		test_selector,
		test_validator,
		test_progress,
		cancel,
	)
}

@(test)
extraction_corrects_changed_or_repeated_quotes_without_changing_source_spans :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	for mode in ([]string{"correct-absent", "correct-ambiguous"}) {
		input := test_input()
		quote := "中文\r\nexact supporting evidence"
		if mode == "correct-ambiguous" {
			input.source_text = strings.concatenate({SOURCE, " ", QUOTE})
			input.source_hash = test_digest(input.source_text)
			quote = "Lead 😀 中文"
		}
		state := Test_State {
			t     = t,
			mode  = mode,
			quote = quote,
		}
		plan, error := run_test_pipeline(input, &state)
		testing.expect(t, error == "" && len(plan.changes) == 1 && state.calls == 5, error)
		if error != "" {continue}
		testing.expect(
			t,
			state.roles[0] == "extract" &&
			state.roles[1] == "extract" &&
			state.roles[2] == "consolidate",
		)
		citation := plan.changes[0].(json.Object)["page"].(json.Object)["citations"].(json.Array)[0].(json.Object)
		start, _ := model.utf16_byte_offset(input.source_text, i64(citation["start"].(f64)))
		end, _ := model.utf16_byte_offset(input.source_text, i64(citation["end"].(f64)))
		testing.expect(
			t,
			citation["quote"].(string) == quote && input.source_text[start:end] == quote,
		)
		testing.expect(t, test_digest(input.source_text) == input.source_hash)
	}
}

@(test)
four_stages_produce_supported_pending_review_plan_and_coverage :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := test_input()
	state := Test_State {
		t     = t,
		quote = QUOTE,
	}
	plan, error := run_test_pipeline(input, &state)
	testing.expect(t, error == "" && len(plan.changes) == 1, error)
	testing.expect(
		t,
		state.calls == 4 && state.selector_calls == 1 && state.last_progress == "rewrite",
	)
	expected := []string{"extract", "consolidate", "integrate", "rewrite"}
	for role, index in expected {testing.expect(t, state.roles[index] == role)}
	if error != "" {return}
	change := plan.changes[0].(json.Object)
	testing.expect(t, change["action"].(string) == "new")
	_, is_null := change["pageId"].(json.Null)
	testing.expect(t, is_null)
	page := change["page"].(json.Object)
	citations := page["citations"].(json.Array)
	citation := citations[0].(json.Object)
	testing.expect(t, citation["start"].(f64) == 5 && citation["end"].(f64) == 10)
	testing.expect(
		t,
		citation["quote"].(string) == QUOTE && citation["claim"].(string) == NEW_BODY,
	)
	testing.expect(
		t,
		len(page["relationships"].(json.Array)) == 0,
		"Model links must remain unconfirmed",
	)
	testing.expect(t, plan.compilation["policyHash"].(string) == input.policy_hash)
	testing.expect(
		t,
		plan.compilation["chunks"].(f64) == 1 &&
		plan.compilation["extracted"].(f64) == 1 &&
		plan.compilation["selected"].(f64) == 1,
	)
	raw, encode_error := encode_plan(plan)
	testing.expect(t, encode_error == "" && len(raw) < MAX_PLAN_BYTES)
}

@(test)
merge_preserves_complete_body_metadata_and_baseline_revision :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := test_input(existing = true)
	full_body := strings.concatenate(
		{
			OLD_BODY,
			"\n\n",
			strings.repeat("Keep this historical qualification. ", 80),
			"Preserve the final sentence.",
		},
	)
	input.existing_pages[0].page["body"] = full_body
	before, _ := encode(input.existing_pages[0].page)
	state := Test_State {
		t     = t,
		quote = QUOTE,
		mode  = "long-merge",
	}
	plan, error := run_test_pipeline(input, &state)
	testing.expect(t, error == "", error)
	if error != "" {return}
	change := plan.changes[0].(json.Object)
	page := change["page"].(json.Object)
	testing.expect(t, change["pageId"].(string) == PAGE_ID && change["baseHash"].(string) == HASH)
	testing.expect(
		t,
		page["title"].(string) == "Existing subject" && page["type"].(string) == "entity",
	)
	testing.expect(t, page["body"].(string) == strings.concatenate({full_body, "\n\n", NEW_BODY}))
	preserved_keys := []string{"relationships", "legacy", "revisions"}
	for key in preserved_keys {
		actual, _ := encode(page[key])
		expected, _ := encode(input.existing_pages[0].page[key])
		testing.expect(t, actual == expected, "Existing reviewed metadata must survive in full")
	}
	testing.expect(
		t,
		len(page["citations"].(json.Array)) == 2 && len(page["tags"].(json.Array)) == 2,
	)
	after, _ := encode(input.existing_pages[0].page)
	testing.expect(t, before == after, "Borrowed existing page was mutated")
}

@(test)
support_and_contradiction_keep_their_distinct_meanings :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := test_input(existing = true)
	support := Test_State {
		t     = t,
		quote = QUOTE,
		mode  = "support",
	}
	plan, error := run_test_pipeline(input, &support)
	testing.expect(t, error == "", error)
	if error == "" {
		page := plan.changes[0].(json.Object)["page"].(json.Object)
		testing.expect(
			t,
			page["body"].(string) == OLD_BODY && len(page["citations"].(json.Array)) == 2,
		)
	}
	contradict := Test_State {
		t     = t,
		quote = QUOTE,
		mode  = "contradict",
	}
	contradiction, contradiction_error := run_test_pipeline(input, &contradict)
	testing.expect(t, contradiction_error == "", contradiction_error)
	if contradiction_error == "" {
		page := contradiction.changes[0].(json.Object)["page"].(json.Object)
		testing.expect(
			t,
			page["body"].(string) == OLD_BODY + "\n\n## Contradictory evidence\n\n" + NEW_BODY,
		)
	}
	no_explanation := Test_State {
		t     = t,
		quote = QUOTE,
		mode  = "contradict-without-explanation",
	}
	_, no_explanation_error := run_test_pipeline(input, &no_explanation)
	testing.expect(t, no_explanation_error != "")
}

@(test)
fabrication_ambiguous_quotes_invalid_targets_and_unconfirmed_metadata_stop :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	modes := []string {
		"fabricated-quote",
		"no-claims",
		"fabricated-consolidation-id",
		"missing-decision",
		"bad-target",
		"invalid-support",
		"fabricated-rewrite-id",
		"confirmed-relationship",
		"stale-selector",
		"too-many-candidates",
	}
	for mode in modes {
		input := test_input(existing = true)
		state := Test_State {
			t     = t,
			quote = QUOTE,
			mode  = mode,
		}
		plan, error := run_test_pipeline(input, &state)
		testing.expect(t, error != "" && len(plan.changes) == 0, mode)
	}
	input := test_input()
	input.source_text = strings.concatenate({SOURCE, " ", QUOTE})
	input.source_hash = test_digest(input.source_text)
	state := Test_State {
		t     = t,
		quote = QUOTE,
		mode  = "ambiguous",
	}
	_, error := run_test_pipeline(input, &state)
	// One correction may be requested; repeated evidence must still be refused.
	testing.expect(t, strings.contains(error, "multiple passages") && state.calls == 2)
}

@(test)
chunks_cover_every_raw_unit_without_splitting_supplementary_scalars :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	source := strings.repeat("😀漢 é\r\n", 1600)
	state := State {
		input = {source_text = source},
		options = {input_budget = 2200},
		started = time.tick_now(),
	}
	pieces, error := split_chunks(&state, "synthetic")
	testing.expect(t, error == "" && len(pieces) > 1 && len(pieces) <= 32, error)
	joined := make([dynamic]string)
	start: i64
	for piece in pieces {
		testing.expect(
			t,
			piece.start == start &&
			piece.end > piece.start &&
			piece.end - piece.start <= MAX_CHUNK_UNITS,
		)
		units, valid := model.utf16_length(piece.text)
		testing.expect(t, valid && units == piece.end - piece.start)
		append(&joined, piece.text)
		start = piece.end
	}
	testing.expect(
		t,
		strings.join(joined[:], "") == source,
		"No source bytes or delimiters may be omitted",
	)
	small := State {
		input = {source_text = "😀"},
		options = {input_budget = 1},
		started = time.tick_now(),
	}
	_, small_error := split_chunks(&small, "synthetic")
	testing.expect(t, small_error != "")
	too_large := strings.repeat("x", 500_001)
	_, bound_error := source_offsets(too_large)
	testing.expect(t, bound_error != "")
}

@(test)
extraction_batches_follow_context_and_the_shared_request_budget :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	source := strings.repeat("Text 😀 with detail.\n\n", 4_000)
	state := State{input = {source_text = source}, options = {input_budget = 2200}, started = time.tick_now()}
	pieces, error := split_chunks(&state, "policy")
	testing.expect(t, error == "" && len(pieces) > 32, error)
	joined := make([dynamic]string)
	for piece in pieces {
		retry, _ := passage_input(piece)
		testing.expect(t, fits(&state, "policy", retry))
		append(&joined, piece.text)
	}
	testing.expect(t, strings.join(joined[:], "") == source)
	state.options.input_budget = 9000
	larger, larger_error := split_chunks(&state, "policy")
	testing.expect(t, larger_error == "" && len(larger) < len(pieces))
	state.options.input_budget = 500
	_, error = split_chunks(&state, "policy")
	testing.expect(t, strings.contains(error, "request budget") && state.calls == 0)
}

@(test)
raw_crlf_quotes_keep_offsets_or_are_explicitly_refused_by_portable_validator :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := test_input()
	state := Test_State {
		t     = t,
		quote = "中文\r\nexact supporting evidence",
	}
	plan, error := run_test_pipeline(input, &state)
	testing.expect(t, error == "", error)
	if error == "" {
		citation := plan.changes[0].(json.Object)["page"].(json.Object)["citations"].(json.Array)[0].(json.Object)
		testing.expect(
			t,
			citation["quote"].(string) == state.quote && citation["start"].(f64) == 8,
		)
		start, _ := model.utf16_byte_offset(SOURCE, i64(citation["start"].(f64)))
		end, _ := model.utf16_byte_offset(SOURCE, i64(citation["end"].(f64)))
		source := SOURCE
		testing.expect(t, source[start:end] == state.quote)
	}
	state.mode = "normalize-quote"
	_, normalized_error := run_test_pipeline(input, &state)
	testing.expect(t, strings.contains(normalized_error, "changed exact evidence"))
}

@(test)
invalid_identity_policy_context_and_cancel_do_not_generate :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state := Test_State {
		t     = t,
		quote = QUOTE,
	}
	input := test_input()
	input.source_hash = HASH
	_, source_error := run_test_pipeline(input, &state)
	testing.expect(t, source_error != "" && state.calls == 0)
	input = test_input()
	input.policy_hash = HASH
	_, policy_error := run_test_pipeline(input, &state)
	testing.expect(t, policy_error != "" && state.calls == 0)
	input = test_input()
	_, context_error := compile_plan(
		input,
		{input_budget = 1, user_data = &state},
		test_generator,
		test_selector,
		test_validator,
		nil,
		nil,
	)
	testing.expect(t, context_error != "" && state.calls == 0)
	stopped: i32 = 1
	_, cancel_error := run_test_pipeline(input, &state, &stopped)
	testing.expect(t, cancel_error != "" && state.calls == 0)
	stopped = 0
	state.mode = "cancel"
	_, mid_cancel_error := run_test_pipeline(input, &state, &stopped)
	testing.expect(t, mid_cancel_error != "" && state.calls == 1)
}

@(test)
wire_input_roundtrip_and_bounded_plan_preserve_provenance :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := test_input(existing = true)
	raw, encode_error := json.marshal(input)
	testing.expect(t, encode_error == nil)
	decoded, decode_error := decode_input(string(raw))
	testing.expect(
		t,
		decode_error == "" &&
		decoded.source_text == SOURCE &&
		decoded.policy_body == input.policy_body,
	)
	testing.expect(
		t,
		len(decoded.existing_pages) == 1 &&
		decoded.existing_pages[0].hash == HASH &&
		decoded.extraction_verified,
	)
	_, duplicate_error := decode_input(`{"sourceHash":"x","sourceHash":"y"}`)
	testing.expect(t, duplicate_error != "")
	oversized := Plan {
		changes     = test_array(strings.repeat("x", MAX_PLAN_BYTES + 1)),
		compilation = make(json.Object),
	}
	_, plan_error := encode_plan(oversized)
	testing.expect(t, plan_error != "")
}

@(test)
in_range_evidence_ids_cannot_cross_consolidation_batch_or_rewrite_group :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	claims := []Claim{{"First finding.", "first", 0, 5}, {"Second finding.", "second", 10, 16}}
	group := Group {
		title = "First",
		kind  = "concept",
		ids   = []int{0},
	}
	response_value, _ := model.parse_json(
		`{"groups":[{"title":"Wrong context","type":"concept","tags":[],"claimIds":[1]}]}`,
	)
	_, batch_error := parse_groups(response_value.(json.Object), []Group{group}, claims)
	testing.expect(t, strings.contains(batch_error, "outside its supplied context"))
	rewrite_value, _ := model.parse_json(
		`{"paragraphs":[{"text":"A paragraph.","evidenceIds":[1],"operation":"append"}],"links":[]}`,
	)
	state := Test_State {
		t     = t,
		quote = QUOTE,
	}
	_, rewrite_error := rewrite_page(
		rewrite_value.(json.Object),
		group,
		claims,
		HASH,
		"new",
		nil,
		test_validator,
		&state,
	)
	testing.expect(
		t,
		strings.contains(rewrite_error, "outside its note") && state.validations == 0,
	)
}

@(test)
model_call_and_reply_limits_prevent_unbounded_pipeline_work :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	test_state := Test_State {
		t     = t,
		quote = QUOTE,
	}
	state := State {
		options = {input_budget = 30_000, user_data = &test_state},
		generate = test_generator,
		started = time.tick_now(),
		calls = MAX_CALLS,
	}
	_, calls_error := generate_object(&state, "extract", "system", make(json.Object))
	testing.expect(t, calls_error != "" && test_state.calls == 0)
	state.calls = 0
	state.started = time.tick_add(time.tick_now(), -MAX_DURATION)
	_, deadline_error := generate_object(&state, "extract", "system", make(json.Object))
	testing.expect(t, deadline_error != "" && test_state.calls == 0)
	state.started = time.tick_now()
	state.generate = proc(
		role, system, input_json: string,
		cancel: ^i32,
		data: rawptr,
	) -> (
		string,
		string,
	) {
		return strings.repeat("x", MAX_RESPONSE_BYTES + 1), ""
	}
	_, reply_error := generate_object(&state, "extract", "system", make(json.Object))
	testing.expect(t, reply_error != "" && state.calls == 1)
}

@(test)
unsupported_existing_metadata_and_overlong_final_body_are_refused :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := test_input(existing = true)
	input.existing_pages[0].page["unsupportedMetadata"] = true
	state := Test_State {
		t     = t,
		quote = QUOTE,
	}
	_, metadata_error := run_test_pipeline(input, &state)
	testing.expect(t, metadata_error != "" && state.calls == 0)
	input = test_input(existing = true)
	input.existing_pages[0].page["body"] = strings.concatenate(
		{OLD_BODY, "\n\n", strings.repeat("x", 19_900)},
	)
	_, body_error := run_test_pipeline(input, &state)
	testing.expect(
		t,
		body_error != "",
		"An append may not create a page outside portable publication bounds",
	)
}

@(test)
large_notes_split_complete_quotes_and_refuse_cross_batch_ids :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	claims := consolidation_claims(4)
	for &claim, i in claims {
		claim.quote = strings.concatenate({claim.claim, strings.repeat("😀 \"result\" ", 100)})
		claim.start = i64(i * 2000)
		width, _ := model.utf16_length(claim.quote)
		claim.end = claim.start + width
	}
	group := Group{"Related findings", "concept", []string{"scoped"}, []int{3, 1, 2, 0}}
	system, _ := instructions(test_input(), REWRITE)
	Fixture :: struct {
		t: ^testing.T,
		claims: []Claim,
		order: []int,
		calls: int,
		wrong: bool,
	}
	reply :: proc(role, prompt, raw: string, cancel: ^i32, data: rawptr) -> (string, string) {
		f := (^Fixture)(data)
		testing.expect(f.t, role == "rewrite" && len(prompt) + len(raw) <= 4438)
		input, _ := model.parse_json(raw)
		items := input.(json.Object)["evidence"].(json.Array)
		testing.expect(f.t, len(items) == 1)
		item := items[0].(json.Object)
		id := f.order[f.calls]
		f.calls += 1
		testing.expect(f.t, item["quote"].(string) == f.claims[id].quote && item["id"].(f64) == f64(id))
		paragraph, answer := make(json.Object), make(json.Object)
		paragraph["text"] = f.claims[id].claim
		paragraph["evidenceIds"] = test_array(f64(0 if f.wrong else id))
		answer["paragraphs"] = test_array(paragraph)
		answer["links"] = make(json.Array)
		return encode(answer)
	}
	for wrong in ([]bool{true, false}) {
		fixture := Fixture{t, claims, group.ids, 0, wrong}
		state := State{options = {input_budget = 4438, user_data = &fixture}, generate = reply, started = time.tick_now()}
		response, error := generate_rewrite(&state, system, group, claims, HASH, "new", nil)
		if wrong {
			testing.expect(t, response == nil && strings.contains(error, "outside its supplied batch") && fixture.calls == 1)
			continue
		}
		testing.expect(t, error == "" && fixture.calls == 4, error)
		if error != "" {continue}
		check := Test_State{t = t}
		page, page_error := rewrite_page(response, group, claims, HASH, "new", nil, test_validator, &check)
		testing.expect(t, page_error == "", page_error)
		if page_error != "" {continue}
		citations := page["citations"].(json.Array)
		testing.expect(t, len(citations) == 4 && page["tags"].(json.Array)[0].(string) == "scoped")
		for value, index in citations {
			citation, claim := value.(json.Object), claims[group.ids[index]]
			testing.expect(t, citation["quote"].(string) == claim.quote && citation["sourceHash"].(string) == HASH &&
				citation["start"].(f64) == f64(claim.start) && citation["end"].(f64) == f64(claim.end))
		}
	}
}

@(test)
integration_preserves_all_choices_when_page_excerpts_exceed_capacity :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := test_input(existing = true)
	system, _ := instructions(input, INTEGRATE)
	state := State{options = {input_budget = 4438}}
	pages := make([]Existing_Page, 6)
	for &page, i in pages {
		page = input.existing_pages[0]
		page.id = strings.concatenate({PAGE_ID[:35], string([]byte{u8('0' + i)})})
		page.page["body"] = strings.repeat("😀 qualified evidence ", 120)
	}
	groups := make([]Group, 8)
	for &group, i in groups {group = {"Topic", "concept", []string{strings.repeat("x", 64)}, []int{i}}}
	testing.expect(t, !fits(&state, system, integration_input(groups, pages)))
	request := integration_request(&state, system, groups, pages)
	testing.expect(t, fits(&state, system, request) && len(request["groups"].(json.Array)) == 8)
	values := request["existingPages"].(json.Array)
	testing.expect(t, len(values) == len(pages))
	for value, i in values {
		entry := value.(json.Object)
		testing.expect(t, entry["id"].(string) == pages[i].id && entry["excerpted"].(bool) &&
			strings.has_prefix(pages[i].page["body"].(string), entry["excerpt"].(string)))
	}
}

@(test)
consolidation_call_budget_stops_doomed_pass_before_requests_or_progress :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	claims := make([]Claim, MAX_CLAIMS)
	budget := 0
	for &claim, index in claims {
		claim = {"A finding.", "quote", i64(index), i64(index + 1)}
		group := Group {
			title = "A finding.",
			kind  = "concept",
			ids   = []int{index},
		}
		raw, _ := encode(group_input([]Group{group}, claims))
		// Batches reserve the complete same-input correction, not only the first call.
		budget = max(budget, len(CONSOLIDATE_CORRECTION) + len(raw))
	}
	test_state := Test_State {
		t     = t,
		quote = QUOTE,
	}
	state := State {
		options = {input_budget = budget, user_data = &test_state},
		generate = test_generator,
		progress = test_progress,
		started = time.tick_now(),
		calls = MAX_CALLS - 1,
	}
	_, error := consolidate(&state, "", claims)
	testing.expect(
		t,
		strings.contains(error, "request budget") && strings.contains(error, "larger context"),
	)
	testing.expect(
		t,
		state.calls == MAX_CALLS - 1 && test_state.calls == 0 && test_state.last_progress == "",
	)
}
