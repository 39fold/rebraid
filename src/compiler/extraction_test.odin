#+test
package compiler

import model "../model"
import "base:intrinsics"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"

// Both request formats must carry exactly the same source bytes in order.
extraction_source :: proc(t: ^testing.T, input: json.Object) -> string {
	if source, ok := input["source"].(string); ok {return source}
	pairs := input["passages"].(json.Array)
	parts := make([dynamic]string)
	for pair, index in pairs {
		fields := pair.(json.Array)
		testing.expect(t, len(fields) == 2 && fields[0].(f64) == f64(index + 1))
		append(&parts, fields[1].(string))
	}
	return strings.join(parts[:], "")
}

Extraction_Replies :: struct {
	t:                        ^testing.T,
	source:                   string,
	replies:                  []string,
	retry_marker:             string,
	budget, calls, cancel_on: int,
}
extraction_reply :: proc(
	role, system, raw: string,
	cancel: ^i32,
	data: rawptr,
) -> (
	string,
	string,
) {
	fixture := (^Extraction_Replies)(data)
	fixture.calls += 1
	testing.expect(fixture.t, role == "extract" && len(system) + len(raw) <= fixture.budget)
	value, error := model.parse_json(raw)
	testing.expect(
		fixture.t,
		error == "" && extraction_source(fixture.t, value.(json.Object)) == fixture.source,
	)
	if fixture.calls == 2 {
		marker := EXTRACT_CORRECTION if fixture.retry_marker == "" else fixture.retry_marker
		testing.expect(fixture.t, strings.contains(system, marker))
		testing.expect(fixture.t, strings.contains(system, EXTRACT_PASSAGES))
		testing.expect(fixture.t, "passages" in value.(json.Object))
	}
	if fixture.calls == fixture.cancel_on {intrinsics.atomic_store_explicit(cancel, 1, .Relaxed)}
	if fixture.calls > len(fixture.replies) {return "", "Unexpected correction request"}
	return fixture.replies[fixture.calls - 1], ""
}

@(test)
empty_extraction_rechecks_the_complete_chunk_once_without_inventing_evidence :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	source := "A heading.\r\n\r\nClosing evidence 😀."
	empty := `{"claims":[]}`
	for mode in ([]string{"recover", "empty", "invalid"}) {
		second := `{"claims":[{"claim":"A closing finding.","quote":"Closing evidence 😀."}]}`
		if mode == "empty" {second = empty}
		if mode ==
		   "invalid" {second = `{"claims":[{"claim":"A closing finding.","quote":"absent"}]}`}
		fixture := Extraction_Replies {
			t            = t,
			source       = source,
			budget       = 4096,
			replies      = []string{empty, second},
			retry_marker = "previous extraction returned no findings",
		}
		state := State {
			options = {input_budget = fixture.budget, user_data = &fixture},
			generate = extraction_reply,
			started = time.tick_now(),
		}
		claims, error := extract(&state, "Synthetic policy.", []Chunk{{text = source, start = 41}})
		testing.expect(
			t,
			fixture.calls == 2,
			"An empty extraction needs one complete-chunk recheck",
		)
		if mode == "recover" {
			testing.expect(t, error == "" && len(claims) == 1, error)
			if len(claims) != 1 {continue}
			prefix, _ := model.utf16_length("A heading.\r\n\r\n")
			length, _ := model.utf16_length("Closing evidence 😀.")
			testing.expect(
				t,
				claims[0].start == 41 + prefix &&
				claims[0].end == 41 + prefix + length &&
				claims[0].quote == "Closing evidence 😀.",
			)
		} else {testing.expect(
				t,
				error != "" && len(claims) == 0,
				"Unverified rechecks cannot contribute claims",
			)}
	}
}

@(test)
empty_recheck_respects_cancellation_transport_and_the_shared_retry_and_call_limits :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	empty := `{"claims":[]}`
	for mode in ([]string{"cancel", "transport", "call-limit", "quote-then-empty"}) {
		fixture := Extraction_Replies {
			t            = t,
			source       = "Exact evidence.",
			budget       = 4096,
			replies      = []string{empty, empty},
			retry_marker = "previous extraction returned no findings",
		}
		if mode == "transport" {fixture.replies = fixture.replies[:1]}
		if mode == "cancel" {fixture.cancel_on = 2}
		if mode == "quote-then-empty" {
			fixture.replies[0] = `{"claims":[{"claim":"A finding.","quote":"absent"}]}`
			fixture.retry_marker = EXTRACT_CORRECTION
		}
		stopped: i32
		state := State {
			options = {input_budget = fixture.budget, user_data = &fixture},
			generate = extraction_reply,
			started = time.tick_now(),
			cancel = &stopped,
		}
		if mode == "call-limit" {state.calls = MAX_CALLS - 1}
		claims, error := extract(&state, "Synthetic policy.", []Chunk{{text = fixture.source}})
		testing.expect(t, error != "" && len(claims) == 0, mode)
		testing.expect(
			t,
			fixture.calls == (1 if mode == "call-limit" else 2),
			"Both recheck reasons share one retry",
		)
		if mode == "cancel" {testing.expect(t, strings.contains(error, "cancelled"))}
		if mode == "transport" {testing.expect(t, error == "Unexpected correction request")}
		if mode ==
		   "call-limit" {testing.expect(t, state.calls == MAX_CALLS && strings.contains(error, "128 model requests"))}
	}
}

@(test)
default_context_reserves_either_retry_and_retains_every_unicode_source_boundary :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	input := test_input()
	input.source_text = strings.concatenate(
		{
			strings.repeat("Evidence 😀 keeps its scope.\r\n\r\n", 300),
			"A final distinct procedure with qualifications.",
		},
	)
	budget := 8192 - 8192 / 3 - 1024
	state := State {
		input = input,
		options = {input_budget = budget},
		started = time.tick_now(),
	}
	system, system_error := instructions(input, EXTRACT)
	testing.expect(t, system_error == "")
	pieces, error := split_chunks(&state, extraction_reserve(system))
	testing.expect(t, error == "" && len(pieces) > 1, error)
	joined := make([dynamic]string)
	end: i64
	for piece in pieces {
		testing.expect(t, piece.start == end)
		units, valid := model.utf16_length(piece.text)
		testing.expect(t, valid && units == piece.end - piece.start)
		testing.expect(t, fits(&state, strings.concatenate({system, EXTRACT_QUOTES}), chunk_input(piece)))
		retry, _ := passage_input(piece)
		testing.expect(t, extraction_source(t, retry) == piece.text)
		for reason in ([]string{EXTRACT_CORRECTION, EXTRACT_EMPTY}) {
			testing.expect(t, fits(&state, strings.concatenate({system, reason, EXTRACT_PASSAGES}), retry))
		}
		append(&joined, piece.text); end = piece.end
	}
	testing.expect(t, strings.join(joined[:], "") == input.source_text)
}

@(test)
quote_correction_discards_the_entire_invalid_response_and_deduplicates_exact_spans :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	source := "Lead 😀.\r\n\r\nClosing evidence."
	fixture := Extraction_Replies {
		t       = t,
		source  = source,
		budget  = 4096,
		replies = []string {
			`{"claims":[{"claim":"Discard this valid fragment too.","quote":"Lead 😀."},{"claim":"Bad finding.","quote":"absent"}]}`,
			`{"claims":[{"claim":"Retain this finding.","quote":"Closing evidence."},{"claim":"Retain this finding.","quote":"Closing evidence."}]}`,
		},
	}
	state := State {
		options = {input_budget = fixture.budget, user_data = &fixture},
		generate = extraction_reply,
		started = time.tick_now(),
	}
	claims, error := extract(&state, "Synthetic policy.", []Chunk{{text = source, start = 19}})
	testing.expect(t, error == "" && len(claims) == 1 && fixture.calls == 2, error)
	if len(claims) != 1 {return}
	prefix, _ := model.utf16_length("Lead 😀.\r\n\r\n")
	testing.expect(
		t,
		claims[0].claim == "Retain this finding." && claims[0].quote == "Closing evidence.",
	)
	testing.expect(t, claims[0].start == 19 + prefix && claims[0].end == 19 + prefix + 17)
}

@(test)
quote_correction_is_bounded_and_preserves_invalid_schema_cancel_and_call_guards :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	bad := `{"claims":[{"claim":"A finding.","quote":"absent"}]}`
	good := `{"claims":[{"claim":"A finding.","quote":"Exact evidence."}]}`
	for mode in ([]string{"still-absent", "still-repeated", "invalid-json", "invalid-schema", "cancel", "call-limit", "transport"}) {
		source := "Exact evidence."
		first, second := bad, bad
		if mode ==
		   "still-repeated" {source = "Exact evidence. Exact evidence."; first, second = good, good}
		if mode == "invalid-json" {first = "{"}
		if mode ==
		   "invalid-schema" {first = `{"claims":[{"claim":"A finding.","quote":"absent","unexpected":true}]}`}
		fixture := Extraction_Replies {
			t       = t,
			source  = source,
			budget  = 4096,
			replies = []string{first, second},
		}
		stopped: i32
		if mode == "cancel" {fixture.cancel_on = 2; fixture.replies[1] = good}
		if mode == "transport" {fixture.replies = fixture.replies[:1]}
		state := State {
			options = {input_budget = fixture.budget, user_data = &fixture},
			generate = extraction_reply,
			started = time.tick_now(),
			cancel = &stopped,
		}
		if mode == "call-limit" {state.calls = MAX_CALLS - 1}
		claims, error := extract(&state, "Synthetic policy.", []Chunk{{text = source}})
		expected :=
			1 if mode == "invalid-json" || mode == "invalid-schema" || mode == "call-limit" else 2
		testing.expect(t, error != "" && len(claims) == 0 && fixture.calls == expected, mode)
		if mode ==
		   "still-absent" {testing.expect(t, strings.contains(error, QUOTE_ABSENT) && strings.contains(error, "one correction"))}
		if mode ==
		   "still-repeated" {testing.expect(t, strings.contains(error, QUOTE_AMBIGUOUS) && strings.contains(error, "one correction"))}
	}
}

@(test)
passage_retry_binds_the_selected_occurrence_and_refuses_invalid_references :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	quote := strings.concatenate({strings.repeat("😀", 77), " caption."})
	block := strings.concatenate({quote, "\r\n\r\n"})
	source := strings.repeat(block, 2)
	first := `{"claims":[{"claim":"A finding.","quote":"Changed text."}]}`
	valid := `{"claims":[{"claim":"Repeated caption.","passageId":2}]}`
	for reply in ([]string{
		valid,
		`{"claims":[{"claim":"One.","passageId":1},{"claim":"Unknown.","passageId":3}]}`,
		`{"claims":[{"claim":"Zero.","passageId":0}]}`,
		`{"claims":[{"claim":"Fraction.","passageId":1.5}]}`,
		`{"claims":[{"claim":"String.","passageId":"1"}]}`,
		`{"claims":[{"claim":"Mixed.","passageId":1,"quote":"Changed text."}]}`,
	}) {
		fixture := Extraction_Replies{t = t, source = source, budget = 4096, replies = []string{first, reply}}
		state := State {
			options = {input_budget = fixture.budget, user_data = &fixture},
			generate = extraction_reply,
			started = time.tick_now(),
		}
		claims, error := extract(&state, "Policy.", []Chunk{{text = source, start = 17}})
		testing.expect(t, fixture.calls == 2)
		if reply != valid {
			testing.expect(t, error != "" && len(claims) == 0)
			continue
		}
		testing.expect(t, error == "" && len(claims) == 1, error)
		if len(claims) != 1 {continue}
		prefix, _ := model.utf16_length(block)
		length, _ := model.utf16_length(quote)
		testing.expect(t, claims[0].quote == quote && claims[0].start == 17 + prefix &&
		               claims[0].end == 17 + prefix + length)
	}
}

@(test)
correction_context_reservation_preserves_every_source_scalar :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	source := strings.repeat("Caption 😀.\n\n", 70)
	fixture := Extraction_Replies {
		t      = t,
		budget = 1200,
	}
	state := State {
		input = {source_text = source},
		options = {input_budget = fixture.budget},
		started = time.tick_now(),
	}
	reserve := extraction_reserve("Synthetic policy.")
	pieces, error := split_chunks(&state, reserve)
	testing.expect(t, error == "" && len(pieces) > 1, error)
	joined := make([dynamic]string)
	for piece in pieces {
		retry, _ := passage_input(piece)
		testing.expect(t, fits(&state, reserve, retry))
		testing.expect(t, extraction_source(t, retry) == piece.text)
		append(&joined, piece.text)
	}
	testing.expect(t, strings.join(joined[:], "") == source)
}
