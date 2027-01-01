#+test
package compiler

import model "../model"
import "base:intrinsics"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"

Consolidation_Fixture :: struct {
	t:                          ^testing.T,
	mode, last_input:           string,
	budget, calls, corrections: int,
	repeat:                     bool,
}

consolidation_claims :: proc(count: int) -> []Claim {
	claims := make([]Claim, count)
	for &claim, index in claims {claim = {fmt.aprintf("Related finding %d retains limits 😀.", index), "Exact evidence.", i64(index), i64(index + 1)}}
	return claims
}

consolidation_reply :: proc(
	role, system, raw: string,
	cancel: ^i32,
	data: rawptr,
) -> (
	string,
	string,
) {
	f := (^Consolidation_Fixture)(data); f.calls += 1
	testing.expect(f.t, role == "consolidate" && len(system) + len(raw) <= f.budget)
	value, error := model.parse_json(raw)
	if error != "" {return "", "Invalid synthetic request"}
	input := value.(json.Object)
	candidates := input["candidates"].(json.Array)
	limit, limit_ok := integer(input["maxGroups"], 1, 8)
	testing.expect(f.t, limit_ok, "Each batch needs an explicit output limit")
	if !limit_ok {limit = min(8, len(candidates))}
	correction := strings.contains(system, "previous grouping was rejected")
	if correction {
		f.corrections += 1
		testing.expect(f.t, raw == f.last_input, "Correction must retain the complete same batch")
	} else {f.last_input = raw}
	if f.mode == "transport" {return "", "Synthetic transport failure"}
	if f.mode == "json" {return "{", ""}
	if f.mode == "oversize" {return strings.repeat("x", MAX_RESPONSE_BYTES + 1), ""}
	if f.mode == "nonobject" {return "[]", ""}
	if f.mode == "cancel" && correction {intrinsics.atomic_store_explicit(cancel, 1, .Relaxed)}
	groups := make([dynamic]Group)
	for candidate in candidates {
		entry := candidate.(json.Object); claim_ids, ok := ids(entry["claimIds"], MAX_CLAIMS - 1)
		testing.expect(f.t, ok)
		append(&groups, Group{entry["title"].(string), "concept", nil, claim_ids})
	}
	if f.mode == "representative" {
		selected := make([dynamic]Group)
		for i in 0 ..< limit {
			references := make([dynamic]int)
			for j := i; j < len(groups); j += limit {
				for id in groups[j].ids {if len(references) < 4 {append(&references, id)}}
			}
			append(&selected, Group{groups[i].title, "concept", nil, references[:]})
		}
		groups = selected
	}
	if correction && !f.repeat {
		for len(groups) > limit {
			merged := false
			for a in 0 ..< len(groups) - 1 {
				if len(groups[a].ids) + len(groups[a + 1].ids) > 4 {continue}
				joined := make(
					[dynamic]int,
				); append(&joined, ..groups[a].ids); append(&joined, ..groups[a + 1].ids)
				groups[a].ids = joined[:]
				next := make([dynamic]Group)
				for group, b in groups {if b != a + 1 {append(&next, group)}}
				groups = next; merged = true; break
			}
			if !merged {return "", "Synthetic merge exceeds evidence bound"}
		}
	}
	if !correction || f.repeat {
		switch f.mode {
		case "title":
			groups[0].title = strings.repeat("x", 121)
		case "type":
			groups[0].kind = "unsupported"
		case "ids":
			groups[0].ids = []int{MAX_CLAIMS}
		}
	}
	response := make(json.Object); values := make(json.Array)
	for group in groups {append(&values, group_object(group))}
	response["groups"] = values
	if !correction || f.repeat {
		entry := values[0].(json.Object)
		switch f.mode {
		case "fields":
			response["unsupported"] = true
		case "empty":
			response["groups"] = make(json.Array)
		case "too-many-ids":
			entry["claimIds"] = test_array(f64(0), f64(1), f64(0), f64(1), f64(0))
		case "quoted-id":
			entry["claimIds"] = test_array("1")
		case "empty-ids":
			entry["claimIds"] = make(json.Array)
		case "fractional":
			entry["claimIds"] = test_array(f64(0.5))
		case "missing":
			delete_key(&entry, "title")
		case "tags":
			entry["tags"] = test_array(strings.repeat("x", 65))
		}
		values[0] = entry
	}
	return encode(response)
}

@(test)
consolidation_corrects_invalid_fields_once_and_refuses_repeated_invalidity :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	claims := consolidation_claims(2)
	for mode in ([]string{"title", "type", "ids", "too-many-ids", "quoted-id", "empty-ids", "fields", "empty", "fractional", "missing", "tags"}) {
		for repeated in ([]bool{false, true}) {
			fixture := Consolidation_Fixture {
				t      = t,
				mode   = mode,
				budget = 24000,
				repeat = repeated,
			}
			state := State {
				options = {input_budget = fixture.budget, user_data = &fixture},
				generate = consolidation_reply,
				started = time.tick_now(),
			}
			groups, error := consolidate(&state, "Synthetic policy.", claims)
			testing.expect(
				t,
				fixture.calls == 2 && fixture.corrections == 1 && state.calls == 2,
				mode,
			)
			if repeated {
				testing.expect(
					t,
					len(groups) == 0 &&
					strings.contains(error, "one grouping correction was unsuccessful"),
					mode,
				)
			} else {
				testing.expect(t, error == "" && len(groups) == 2, mode)
			}
		}
	}
	fixture := Consolidation_Fixture {
		t      = t,
		budget = 24000,
		repeat = true,
	}
	state := State {
		options = {input_budget = fixture.budget, user_data = &fixture},
		generate = consolidation_reply,
		started = time.tick_now(),
	}
	groups, error := consolidate(&state, "Synthetic policy.", consolidation_claims(9))
	testing.expect(
		t,
		len(groups) == 0 &&
		strings.contains(error, "maxGroups") &&
		strings.contains(error, "one grouping correction"),
	)
	testing.expect(
		t,
		fixture.calls == 2 && fixture.corrections == 1,
		"An unchanged correction must stop without a third request",
	)
}

@(test)
consolidation_does_not_retry_transport_or_invalid_json :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	for mode in ([]string{"transport", "json", "oversize", "nonobject"}) {
		fixture := Consolidation_Fixture {
			t      = t,
			mode   = mode,
			budget = 24000,
		}
		state := State {
			options = {input_budget = fixture.budget, user_data = &fixture},
			generate = consolidation_reply,
			started = time.tick_now(),
		}
		groups, error := consolidate(&state, "Synthetic policy.", consolidation_claims(2))
		testing.expect(
			t,
			len(groups) == 0 && error != "" && fixture.calls == 1 && fixture.corrections == 0,
			mode,
		)
	}
}

@(test)
consolidation_correction_obeys_cancellation_time_and_call_limits :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	for mode in ([]string{"cancel", "calls", "time"}) {
		fixture := Consolidation_Fixture {
			t      = t,
			mode   = "title" if mode == "calls" else mode,
			budget = 24000,
		}
		cancel: i32
		state := State {
			options = {input_budget = fixture.budget, user_data = &fixture},
			generate = consolidation_reply,
			started = time.tick_now(),
			cancel = &cancel,
		}
		if mode == "calls" {state.calls = MAX_CALLS - 1}
		if mode == "time" {state.started = time.tick_add(time.tick_now(), -MAX_DURATION)}
		// The cancellation fixture needs an invalid first reply to reach its correction.
		claims := consolidation_claims(9 if mode == "cancel" else 2)
		groups, error := consolidate(&state, "Synthetic policy.", claims)
		testing.expect(t, len(groups) == 0 && error != "", mode)
		switch mode {
		case "cancel":
			testing.expect(
				t,
				strings.contains(error, "cancelled") && fixture.calls == 2 && cancel == 1,
			)
		case "calls":
			testing.expect(
				t,
				strings.contains(error, "128 model requests") &&
				fixture.calls == 1 &&
				state.calls == MAX_CALLS,
			)
		case "time":
			testing.expect(t, strings.contains(error, "ten-minute") && fixture.calls == 0)
		}
	}
}

@(test)
consolidation_refuses_context_that_cannot_compare_findings_without_calls :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	claims := consolidation_claims(9)
	groups := make([]Group, len(claims))
	budget := 0
	for claim, index in claims {
		groups[index] = {seed_title(claim.claim), "concept", nil, []int{index}}
		raw, _ := encode(group_input(groups[index:index + 1], claims, 1))
		budget = max(budget, len(CONSOLIDATE_CORRECTION) + len(raw))
	}
	for insufficient in ([]bool{false, true}) {
		fixture := Consolidation_Fixture {
			t      = t,
			budget = 1 if insufficient else budget,
		}
		state := State {
			options = {input_budget = fixture.budget, user_data = &fixture},
			generate = consolidation_reply,
			started = time.tick_now(),
		}
		parsed, error := consolidate(&state, "", claims)
		testing.expect(
			t,
			len(parsed) == 0 && strings.contains(error, "context allowance") && fixture.calls == 0,
		)
		if !insufficient {testing.expect(t, strings.contains(error, "choose a larger context"))}
	}
}

@(test)
consolidation_keeps_small_valid_batches_without_forcing_merges :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	fixture := Consolidation_Fixture {
		t      = t,
		budget = 24000,
	}
	state := State {
		options = {input_budget = fixture.budget, user_data = &fixture},
		generate = consolidation_reply,
		started = time.tick_now(),
	}
	groups, error := consolidate(&state, "Synthetic policy.", consolidation_claims(8))
	testing.expect(
		t,
		error == "" && len(groups) == 8 && fixture.calls == 1 && fixture.corrections == 0,
	)
}

@(test)
consolidation_reserves_full_policy_and_unicode_batches_at_default_context :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	fixture := Consolidation_Fixture {
		t      = t,
		budget = 4438,
	}
	state := State {
		options = {input_budget = fixture.budget, user_data = &fixture},
		generate = consolidation_reply,
		started = time.tick_now(),
	}
	system, _ := instructions(
		Input{policy_body = "Keep exact evidence and qualifications."},
		CONSOLIDATE,
	)
	groups, error := consolidate(&state, system, consolidation_claims(20))
	testing.expect(t, error == "" && len(groups) <= 8 && fixture.corrections > 0, error)
	seen := make(map[int]bool)
	for group in groups {for id in group.ids {seen[id] = true}}
	testing.expect(
		t,
		len(seen) == 20,
		"This related synthetic corpus fits the evidence bounds without dropping findings",
	)
}

@(test)
consolidation_leaves_room_for_writing_after_forty_extraction_requests :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	claims := consolidation_claims(MAX_CLAIMS)
	for &claim in claims {
		claim.claim = strings.concatenate({claim.claim, strings.repeat(" Retain the applicable qualifications.", 6)})
	}
	fixture := Consolidation_Fixture{t = t, budget = 4438, mode = "representative"}
	state := State {
		options = {input_budget = fixture.budget, user_data = &fixture},
		generate = consolidation_reply,
		started = time.tick_now(),
		calls = 40,
	}
	system, _ := instructions(Input{policy_body = #load("../../tests/fixtures/policy.md", string)}, CONSOLIDATE)
	groups, error := consolidate(&state, system, claims)
	testing.expect(t, error == "" && len(groups) > 0 && len(groups) <= 8, error)
	testing.expect(t, state.calls == 40 + fixture.calls && state.calls + 1 + len(groups) <= MAX_CALLS)
}

@(test)
consolidation_compares_long_findings_inside_the_checked_context :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	claims := consolidation_claims(12)
	for &claim in claims {
		claim.claim = strings.concatenate({claim.claim, strings.repeat("Qualified \"result\" 😀. ", 48)})
	}
	fixture := Consolidation_Fixture{t = t, budget = 4438}
	state := State {
		options = {input_budget = fixture.budget, user_data = &fixture},
		generate = consolidation_reply,
		started = time.tick_now(),
	}
	system, _ := instructions(test_input(), CONSOLIDATE)
	groups, error := consolidate(&state, system, claims)
	testing.expect(t, error == "" && len(groups) <= 8 && fixture.corrections > 0, error)
	seen := make(map[int]bool)
	for group in groups {for id in group.ids {seen[id] = true}}
	testing.expect(t, len(seen) == len(claims))
}

@(test)
consolidation_corrects_nonreducing_batches_without_losing_evidence :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	claims := consolidation_claims(12)
	fixture := Consolidation_Fixture {
		t      = t,
		budget = 1200,
	}
	state := State {
		options = {input_budget = fixture.budget, user_data = &fixture},
		generate = consolidation_reply,
		started = time.tick_now(),
	}
	groups, error := consolidate(&state, "Synthetic policy.", claims)
	testing.expect(t, error == "" && len(groups) > 0 && len(groups) <= 8, error)
	testing.expect(t, fixture.corrections > 0 && fixture.calls == state.calls)
	seen := make(map[int]bool)
	for group in groups {
		testing.expect(t, len(group.ids) >= 1 && len(group.ids) <= 4)
		for id in group.ids {seen[id] = true}
	}
	testing.expect(
		t,
		len(seen) == len(claims),
		"This mergeable fixture must retain every evidence identity",
	)
}
