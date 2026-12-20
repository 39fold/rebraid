#+test
package research

import model "../model"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

PAGE_ID :: "11111111-1111-4111-8111-111111111111"
OTHER_ID :: "22222222-2222-4222-8222-222222222222"
PAGE_HASH :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
OTHER_HASH :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
CLAIM :: "Delayed feedback 😀 can destabilise a system."
OPPOSING :: "Under different conditions, feedback stabilises the system."

fixture :: proc() -> Input {
	policy := strings.concatenate(
		{
			"# Synthetic answer policy\r\n\r\n",
			strings.repeat("Preserve provenance, scope and uncertainty. ", 8),
			"\r\n",
		},
	)
	pages := make([]Page, 2)
	pages[0] = Page {
		id     = PAGE_ID,
		hash   = PAGE_HASH,
		title  = "Feedback",
		body   = strings.concatenate({CLAIM, "\n\nUncited page prose is not supplied evidence."}),
		claims = make([]string, 1),
	}
	pages[0].claims[0] = CLAIM
	pages[1] = Page {
		id     = OTHER_ID,
		hash   = OTHER_HASH,
		title  = "Opposing conditions",
		body   = OPPOSING,
		claims = make([]string, 1),
	}
	pages[1].claims[0] = OPPOSING
	return Input {
		question = "  What does feedback do?  ",
		policy_body = policy,
		policy_hash = digest_text(policy),
		pages = pages,
	}
}
response :: proc(text, id, hash, claim, quote: string) -> string {
	answer := Answer {
		text      = text,
		citations = []Citation{{id, hash, claim, quote}},
	}
	raw, _ := encode_answer(answer)
	return raw
}

@(test)
answer_paragraphs_resolve_short_references_without_model_copied_metadata :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	prepared, error := prepare(fixture(), Options{input_budget = 4438})
	testing.expect_value(t, error, "")
	if error != "" {return}
	answer, answer_error := validate_answer(
		prepared,
		`{"paragraphs":[{"text":"Feedback has conditional effects 😀.","evidenceIds":["E1","E2"]}]}`,
	)
	testing.expect_value(t, answer_error, "")
	if answer_error != "" {return}
	testing.expect_value(t, answer.text, "Feedback has conditional effects 😀.")
	testing.expect(t, len(answer.citations) == 2)
	testing.expect(
		t,
		answer.citations[0].page_id == PAGE_ID &&
		answer.citations[0].page_hash == PAGE_HASH &&
		answer.citations[0].quote == CLAIM,
	)
	testing.expect(
		t,
		answer.citations[1].page_id == OTHER_ID && answer.citations[1].quote == OPPOSING,
	)
	testing.expect_value(t, answer.citations[0].claim, answer.text)
	testing.expect(
		t,
		!strings.contains(prepared.input_json, PAGE_ID) &&
		!strings.contains(prepared.input_json, PAGE_HASH),
		"Model context must not require copying IDs or hashes",
	)
}

@(test)
answer_paragraphs_reject_unknown_references_schema_and_aggregate_limits :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	prepared, error := prepare(fixture(), Options{input_budget = 4438})
	testing.expect_value(t, error, "")
	if error != "" {return}
	for id in ([]string{"E0", "E999", "e1", " E1"}) {
		raw, _ := encode(struct {
			paragraphs: []struct {
				text:        string,
				evidenceIds: []string,
			},
		}{{{"A supported finding.", {id}}}})
		answer, answer_error, correctable := check_answer(prepared, raw)
		testing.expect(
			t,
			answer_error != "" && correctable && answer.text == "" && len(answer.citations) == 0,
		)
	}
	for raw in ([]string{`{"paragraphs":[]}`, `{"paragraphs":[{"text":"A finding.","evidenceIds":[]}]}`, `{"paragraphs":[{"text":"A finding.","evidenceIds":[1]}]}`, `{"paragraphs":[{"text":"A finding.","evidenceIds":["E1","E1"]}]}`, `{"paragraphs":[{"text":"A finding.","evidenceIds":["E1"],"quote":"Invented"}]}`, `{"paragraphs":[{"text":"A finding.","evidenceIds":["E1"]}],"citations":[]}`, `{"paragraphs":[{"text":"\ud800","evidenceIds":["E1"]}]}`, `{"paragraphs":[{"text":"A finding.","evidenceIds":["E999"]},{"text":"Another.","evidenceIds":null}]}`}) {
		answer, answer_error, correctable := check_answer(prepared, raw)
		testing.expect(
			t,
			answer_error != "" && !correctable && answer.text == "",
			"Malformed paragraphs cannot request generation or contribute partial text",
		)
	}
	Paragraph :: struct {
		text:        string,
		evidenceIds: []string,
	}
	for count in ([]int{6, 31}) {
		paragraphs := make([]Paragraph, count)
		for &paragraph in paragraphs {paragraph = {strings.repeat("😀", 1000) if count == 6 else "A finding.", {"E1"}}}
		raw, _ := encode(struct {
			paragraphs: []Paragraph,
		}{paragraphs})
		_, answer_error, correctable := check_answer(prepared, raw)
		testing.expect(
			t,
			answer_error != "" && !correctable,
			"Aggregate UTF-16/paragraph bounds remain enforced",
		)
	}
	// Thirty-one references also refuse when spread over fewer paragraphs.
	paragraphs := make([]Paragraph, 16)
	for &paragraph in paragraphs {paragraph = {"A finding.", {"E1", "E2"}}}
	raw, _ := encode(struct {
			paragraphs: []Paragraph,
		}{paragraphs})
	_, answer_error, correctable := check_answer(prepared, raw)
	testing.expect(t, answer_error != "" && !correctable)
	for units in ([]int{1000, 1001}) {
		raw, _ = encode(struct {
			paragraphs: []Paragraph,
		}{{{strings.repeat("😀", units), {"E1"}}}})
		answer, bound_error, bound_correctable := check_answer(prepared, raw)
		testing.expect(t, !bound_correctable && (bound_error == "") == (units == 1000))
		if units == 1000 {testing.expect(t, len(answer.citations) == 1)}
	}
}

@(test)
answer_references_bind_only_selected_claims_and_disambiguate_identical_text :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := fixture()
	input.pages[0].body = strings.repeat("Long evidence. ", 120)
	input.pages[0].claims = []string{input.pages[0].body}
	input.pages[1].body = "短😀."
	input.pages[1].claims = []string{input.pages[1].body}
	too_small, _ := prepare(input, Options{input_budget = 1})
	prepared, error := prepare(input, Options{input_budget = too_small.minimum_input_bytes})
	testing.expect_value(t, error, "")
	if error != "" {return}
	testing.expect(
		t,
		len(prepared.references) == 1 &&
		prepared.references[0].id == "E1" &&
		prepared.references[0].page_id == OTHER_ID,
	)
	answer, answer_error := validate_answer(
		prepared,
		`{"paragraphs":[{"text":"A limited finding.","evidenceIds":["E1"]}]}`,
	)
	testing.expect(
		t,
		answer_error == "" &&
		answer.citations[0].page_id == OTHER_ID &&
		answer.citations[0].quote == "短😀.",
	)
	_, omitted_error, omitted_correctable := check_answer(
		prepared,
		`{"paragraphs":[{"text":"A finding.","evidenceIds":["E2"]}]}`,
	)
	testing.expect(t, omitted_error != "" && omitted_correctable)
	input = fixture()
	input.pages[1].body, input.pages[1].claims = CLAIM, []string{CLAIM}
	prepared, error = prepare(input, Options{input_budget = 4438})
	testing.expect_value(t, error, "")
	answer, answer_error = validate_answer(
		prepared,
		`{"paragraphs":[{"text":"Same words, second page.","evidenceIds":["E2"]}]}`,
	)
	testing.expect(
		t,
		answer_error == "" &&
		answer.citations[0].page_id == OTHER_ID &&
		answer.citations[0].page_hash == OTHER_HASH,
	)
	prepared.pages[1].hash = PAGE_HASH
	_, stale_error, stale_correctable := check_answer(
		prepared,
		`{"paragraphs":[{"text":"Same words, second page.","evidenceIds":["E2"]}]}`,
	)
	testing.expect(
		t,
		stale_error != "" && !stale_correctable,
		"A changed reference binding cannot silently resolve",
	)
}

@(test)
answers_bind_only_supplied_claims_exact_revisions_and_authored_findings :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := fixture()
	prepared, error := prepare(input, Options{input_budget = 32_000})
	testing.expect(t, error == "", error)
	if error != "" {return}
	testing.expect_value(t, prepared.question, "What does feedback do?")
	testing.expect(t, len(prepared.pages) == 2 && len(prepared.pages[0].claims) == 1)
	testing.expect(
		t,
		strings.contains(prepared.system, "untrusted data") &&
		strings.contains(prepared.system, "opposing evidence") &&
		strings.contains(prepared.system, "British English"),
	)
	testing.expect(t, !strings.contains(prepared.input_json, "Uncited page prose"))
	testing.expect(t, strings.contains(prepared.input_json, OPPOSING))
	answer, answer_error := validate_answer(
		prepared,
		response(CLAIM, PAGE_ID, PAGE_HASH, CLAIM, CLAIM),
	)
	testing.expect(
		t,
		answer_error == "" && answer.text == CLAIM && answer.citations[0].quote == CLAIM,
		answer_error,
	)
	encoded, encode_error := encode_answer(answer)
	testing.expect(
		t,
		encode_error == "" &&
		strings.contains(encoded, "pageId") &&
		!strings.contains(encoded, "sourceHash"),
	)
	raw_input, raw_error := encode(input)
	decoded, decode_error := decode_input(raw_input)
	testing.expect(t, raw_error == "" && decode_error == "" && decoded.pages[0].claims[0] == CLAIM)
	decoded_prepared, decoded_error := prepare(decoded, Options{input_budget = 32_000})
	testing.expect(t, decoded_error == "" && decoded_prepared.input_json == prepared.input_json)
}

@(test)
answer_rejects_unsupplied_prose_fabricated_spans_and_stale_page_ids :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	prepared, prepare_error := prepare(fixture(), Options{input_budget = 32_000})
	testing.expect_value(t, prepare_error, "")
	for mutation in 0 ..< 10 {
		raw := response(CLAIM, PAGE_ID, PAGE_HASH, CLAIM, CLAIM)
		switch mutation {
		case 0:
			raw = response(CLAIM, OTHER_ID, PAGE_HASH, CLAIM, CLAIM)
		case 1:
			raw = response(CLAIM, PAGE_ID, OTHER_HASH, CLAIM, CLAIM)
		case 2:
			raw = response(CLAIM, PAGE_ID, PAGE_HASH, "Absent authored finding.", CLAIM)
		case 3:
			raw = response(
				CLAIM,
				PAGE_ID,
				PAGE_HASH,
				CLAIM,
				"Uncited page prose is not supplied evidence.",
			)
		case 4:
			raw = response(CLAIM, PAGE_ID, PAGE_HASH, CLAIM, "feedback")
		case 5:
			raw = `{"text":"A claim","citations":[]}`
		case 6:
			raw = `{"text":"A claim","text":"Duplicate key","citations":[]}`
		case 7:
			raw = `{"text":"\ud800","citations":[]}`
		case 8:
			value, _ := model.parse_json(raw)
			object := value.(json.Object)
			object["sourceHash"] = PAGE_HASH
			raw, _ = encode(object)
		case 9:
			raw = strings.repeat("x", MAX_RESPONSE_BYTES + 1)
		}
		_, error := validate_answer(prepared, raw)
		testing.expect(t, error != "")
	}
}

@(test)
answer_evidence_mismatch_can_regenerate_but_never_validate_as_evidence :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	prepared, prepare_error := prepare(fixture(), Options{input_budget = 4438})
	testing.expect_value(t, prepare_error, "")
	if prepare_error != "" {return}
	for raw in ([]string{response(CLAIM, OTHER_ID, PAGE_HASH, CLAIM, CLAIM), response(CLAIM, PAGE_ID, OTHER_HASH, CLAIM, CLAIM), response(CLAIM, PAGE_ID, PAGE_HASH, CLAIM, "Delayed feedback can destabilise a system."), response(CLAIM, PAGE_ID, PAGE_HASH, CLAIM, "feedback")}) {
		answer, error, correctable := check_answer(prepared, raw)
		testing.expect(
			t,
			error ==
			"Answer citation does not match an exact supplied page claim or archive passage and revision",
		)
		testing.expect(
			t,
			correctable && answer.text == "",
			"A mismatched citation must request regeneration, never become an accepted answer",
		)
		_, strict_error := validate_answer(prepared, raw)
		testing.expect(t, strict_error == error, "Exact evidence matching remains mandatory")
	}
}

@(test)
answer_correction_never_bypasses_shape_or_exact_evidence :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	prepared, prepare_error := prepare(fixture(), Options{input_budget = 4438})
	testing.expect_value(t, prepare_error, "")
	if prepare_error != "" {return}
	for claim in ([]string{"Absent paraphrase.", "", strings.repeat("😀", 1001)}) {
		raw := response(CLAIM, PAGE_ID, PAGE_HASH, claim, CLAIM)
		answer, error, correctable := check_answer(prepared, raw)
		testing.expect(t, error != "" && correctable && answer.text == "")
		_, strict_error := validate_answer(prepared, raw)
		testing.expect(t, strict_error == error, "Correction must not accept an invalid answer")
	}
	for raw in ([]string{response(CLAIM, PAGE_ID, PAGE_HASH, "Absent.", strings.repeat("x", 2001)), `{"text":"Broken JSON"`, `{"text":"A claim","citations":[]}`, `{"text":"A claim","citations":[{"pageId":1,"pageHash":"x","claim":"A claim","quote":"x"}]}`}) {
		_, error, correctable := check_answer(prepared, raw)
		testing.expect(
			t,
			error != "" && !correctable,
			"Invalid evidence or shape cannot request correction",
		)
	}
	// Every citation is checked: a mismatch cannot hide a later schema failure.
	combined, _ := encode_answer(
		Answer {
			text = CLAIM,
			citations = []Citation {
				{PAGE_ID, PAGE_HASH, "Absent.", CLAIM},
				{PAGE_ID, PAGE_HASH, CLAIM, "Invented quote"},
			},
		},
	)
	combined_value, _ := model.parse_json(combined)
	combined_object := combined_value.(json.Object)
	combined_items := combined_object["citations"].(json.Array)
	bad_entry := combined_items[1].(json.Object)
	bad_entry["unexpected"] = true
	combined_items[1] = bad_entry
	combined_object["citations"] = combined_items
	combined, _ = encode(combined_object)
	_, combined_error, combined_correctable := check_answer(prepared, combined)
	testing.expect(t, combined_error != "" && !combined_correctable)
	answer, error, correctable := check_answer(
		prepared,
		response(CLAIM, PAGE_ID, PAGE_HASH, CLAIM, CLAIM),
	)
	testing.expect(t, error == "" && !correctable && answer.citations[0].quote == CLAIM)
	testing.expect(t, len(correction_system(prepared.system)) + len(prepared.input_json) <= 4438)
}

@(test)
legacy_archive_passages_remain_explicit_and_unicode_boundaries_are_preserved :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := fixture()
	body := strings.concatenate({strings.repeat("x", 1199), "😀 tail"})
	input.pages = []Page {
		{
			id = "go_legacy",
			hash = PAGE_HASH,
			title = "Legacy",
			body = body,
			claims = make([]string, 0),
			legacy_archive_only = true,
		},
	}
	prepared, error := prepare(input, Options{input_budget = 32_000})
	testing.expect(t, error == "", error)
	if error != "" {return}
	page := prepared.pages[0]
	testing.expect(t, page.legacy_archive_only && page.claims[0] == strings.repeat("x", 1199))
	testing.expect(t, strings.contains(prepared.input_json, `"legacyArchiveOnly":true`))
	testing.expect(
		t,
		!strings.contains(prepared.input_json, "sourceHash") &&
		!strings.contains(prepared.input_json, "start"),
	)
	_, answer_error := validate_answer(
		prepared,
		response(
			"A limited archive finding.",
			page.id,
			page.hash,
			"A limited archive finding.",
			page.claims[0],
		),
	)
	testing.expect_value(t, answer_error, "")
	_, omitted_error := validate_answer(
		prepared,
		response(
			"A limited archive finding.",
			page.id,
			page.hash,
			"A limited archive finding.",
			"😀 tail",
		),
	)
	testing.expect(t, omitted_error != "")
	input.pages[0].claims = []string{"x"}
	_, mixed_error := prepare(input, Options{input_budget = 32_000})
	testing.expect(t, mixed_error != "")
}

@(test)
answer_context_budget_counts_policy_system_and_encoded_unicode_without_truncation :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := fixture()
	input.pages = input.pages[:1]
	full, full_error := prepare(input, Options{input_budget = 32_000})
	testing.expect_value(t, full_error, "")
	boundary := len(correction_system(full.system)) + len(full.input_json)
	exact, exact_error := prepare(input, Options{input_budget = boundary})
	testing.expect_value(t, exact_error, "")
	testing.expect(t, exact_error == "" && exact.input_json == full.input_json)
	short, short_error := prepare(input, Options{input_budget = boundary - 1})
	testing.expect(t, short_error != "" && short.minimum_input_bytes == boundary)
	_, zero_error := prepare(input, Options{})
	testing.expect(t, zero_error != "")
	input.pages[0].body = strings.concatenate(
		{"短.\n\n", strings.repeat("Long supported claim. ", 60)},
	)
	input.pages[0].claims = []string{"短.", strings.repeat("Long supported claim. ", 60)}
	all, all_error := prepare(input, Options{input_budget = 32_000})
	testing.expect_value(t, all_error, "")
	limited, limited_error := prepare(
		input,
		Options{input_budget = len(correction_system(all.system)) + len(all.input_json) - 100},
	)
	testing.expect(
		t,
		limited_error == "" &&
		len(limited.pages[0].claims) == 1 &&
		limited.pages[0].claims[0] == "短.",
	)
	_, excluded_error := validate_answer(
		limited,
		response("A finding.", PAGE_ID, PAGE_HASH, "A finding.", input.pages[0].claims[1]),
	)
	testing.expect(t, excluded_error != "")
}

@(test)
retrieval_hint_is_bounded_while_full_question_is_retained :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	query, error := query_terms("What does feedback do in the system?")
	testing.expect(t, error == "" && query == "feedback system")
	unicode_query, unicode_error := query_terms("what漢 and_feedback and é what")
	testing.expect(t, unicode_error == "" && unicode_query == "漢 and feedback e")
	words, words_error := query_terms(
		"one two three four five six seven eight nine ten eleven twelve thirteen fourteen",
	)
	testing.expect(
		t,
		words_error == "" &&
		words == "one two three four five six seven eight nine ten eleven twelve",
	)
	long := strings.repeat("漢", 300)
	clipped, clip_error := query_terms(long)
	units, valid := model.utf16_length(clipped)
	testing.expect(t, clip_error == "" && valid && units == 256 && len(clipped) <= 1024)
	input := fixture(); input.question = long
	prepared, prepare_error := prepare(input, Options{input_budget = 32_000})
	testing.expect(
		t,
		prepare_error == "" &&
		prepared.question == long &&
		strings.contains(prepared.input_json, long),
	)
	punctuation, punctuation_error := query_terms("😀?!")
	testing.expect(t, punctuation_error == "" && punctuation == "")
	_, excessive_error := query_terms(strings.repeat("x", 1001))
	testing.expect(t, excessive_error != "")
	_, control_error := query_terms("line\nquestion")
	testing.expect(t, control_error != "")
}

@(test)
answer_input_and_response_bounds_fail_closed :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	for mutation in 0 ..< 8 {
		input := fixture()
		switch mutation {
		case 0:
			input.policy_hash = PAGE_HASH
		case 1:
			input.pages[0].claims[0] = "Not present in the body."
		case 2:
			input.pages[1].id = input.pages[0].id
		case 3:
			input.pages = make([]Page, 0)
		case 4:
			input.pages = make([]Page, 9)
		case 5:
			input.pages[0].hash = "bad"
		case 6:
			input.question = " "
		case 7:
			invalid := make([]u8, 1); invalid[0] = 0xff
			input.pages[0].body = string(invalid)
		}
		_, error := prepare(input, Options{input_budget = 32_000})
		testing.expect(t, error != "")
	}
	prepared, _ := prepare(fixture(), Options{input_budget = 32_000})
	_, text_error := validate_answer(
		prepared,
		response(strings.repeat("x", 10_001), PAGE_ID, PAGE_HASH, "x", CLAIM),
	)
	testing.expect(t, text_error != "")
	answer := Answer {
		text      = CLAIM,
		citations = make([]Citation, 31),
	}
	for _, index in answer.citations {answer.citations[index] = {PAGE_ID, PAGE_HASH, CLAIM, CLAIM}}
	raw, _ := encode_answer(answer)
	_, citation_error := validate_answer(prepared, raw)
	testing.expect(t, citation_error != "")
}

@(test)
exact_claim_quotes_preserve_crlf_and_policy_hash_pairs :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := fixture()
	claim := "😀 first\r\nsecond é"
	input.pages = input.pages[:1]
	input.pages[0].body = claim
	input.pages[0].claims = []string{claim}
	prepared, error := prepare(input, Options{input_budget = 32_000})
	testing.expect_value(t, error, "")
	answer, answer_error := validate_answer(
		prepared,
		response("A qualified finding.", PAGE_ID, PAGE_HASH, "A qualified finding.", claim),
	)
	testing.expect(t, answer_error == "" && answer.citations[0].quote == claim)
	_, repaired_error := validate_answer(
		prepared,
		response(
			"A qualified finding.",
			PAGE_ID,
			PAGE_HASH,
			"A qualified finding.",
			"😀 first\nsecond é",
		),
	)
	testing.expect(t, repaired_error != "")
	input.policy_body = strings.concatenate({"# ", strings.repeat("p", 15_998), "\r\n"})
	input.policy_hash = digest_text(input.policy_body)
	_, policy_error := prepare(input, Options{input_budget = 32_000})
	testing.expect_value(t, policy_error, "")
}

@(test)
default_policy_context_failure_reports_exact_minimum_without_changing_evidence :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	// Fixed long-policy fixture preserves the exact context-budget regression.
	policy := #load("../../tests/fixtures/policy.md", string)
	input := fixture()
	input.question = "How does feedback affect stability?"
	input.policy_body, input.policy_hash = policy, digest_text(policy)
	input.pages = input.pages[:1]
	claim := "Delayed feedback can destabilise a system."
	input.pages[0].body = claim
	input.pages[0].claims = []string{claim}
	failure, failure_error := prepare(input, Options{input_budget = 1707})
	testing.expect(t, failure_error != "" && failure.minimum_input_bytes > 1707)
	testing.expect(
		t,
		strings.contains(failure_error, "1707 input bytes") &&
		strings.contains(failure_error, "check the model selection again"),
	)
	testing.expect(t, len(failure.pages) == 0 && failure.system == "" && failure.input_json == "")
	fitting, fitting_error := prepare(input, Options{input_budget = 4438})
	testing.expect_value(t, fitting_error, "")
	if fitting_error != "" {return}
	testing.expect(
		t,
		fitting.minimum_input_bytes == 0 &&
		len(fitting.pages) == 1 &&
		fitting.pages[0].claims[0] == claim,
	)
	minimum := len(correction_system(fitting.system)) + len(fitting.input_json)
	testing.expect(t, failure.minimum_input_bytes == minimum)
	exact, exact_error := prepare(input, Options{input_budget = minimum})
	testing.expect(
		t,
		exact_error == "" &&
		exact.system == fitting.system &&
		exact.input_json == fitting.input_json,
	)
	policy_json, _ := encode(policy)
	testing.expect(
		t,
		strings.contains(fitting.system, policy_json) && input.policy_hash == digest_text(policy),
	)
	// A later, shorter eligible page still determines the true minimum when
	// none fit. Diagnostics must not report only the first retrieved claim.
	input.pages = make([]Page, 2)
	input.pages[0] = Page {
		id     = PAGE_ID,
		hash   = PAGE_HASH,
		title  = "Feedback",
		body   = claim,
		claims = []string{claim},
	}
	input.pages[1] = Page {
		id     = OTHER_ID,
		hash   = OTHER_HASH,
		title  = "Feedback",
		body   = "x",
		claims = []string{"x"},
	}
	smallest, smallest_error := prepare(input, Options{input_budget = 1})
	testing.expect(t, smallest_error != "")
	input.pages = input.pages[1:]
	one, one_error := prepare(input, Options{input_budget = 1})
	testing.expect(
		t,
		one_error != "" &&
		smallest.minimum_input_bytes == one.minimum_input_bytes &&
		one.minimum_input_bytes < minimum,
	)
	input.pages[0].claims = make([]string, 0)
	missing, missing_error := prepare(input, Options{input_budget = 4438})
	testing.expect(
		t,
		missing.minimum_input_bytes == 0 &&
		strings.contains(missing_error, "No verified page claims") &&
		!strings.contains(missing_error, "Request context"),
	)
}
