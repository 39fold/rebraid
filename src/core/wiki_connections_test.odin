#+test
package browser_core

import model "../model"
import portable "../portable"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

hint_test_page :: proc(id: int, title: string, proofs: []string) -> portable.Page {
	citations := make([]model.Citation, len(proofs))
	for proof, i in proofs {units, _ := model.utf16_length(proof); citations[i] = {
			quote       = proof,
			claim       = proof,
			source_hash = portable.digest(proof),
			start       = i64(0),
			end         = units,
		}}
	return {
		node = {
			id = fmt.aprintf("11111111-1111-4111-8111-%012d", id),
			title = title,
			hash = portable.digest(title),
			citations = citations,
		},
	}
}

@(test)
map_overlap_counts_distinct_filtered_terms :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	testing.expect(t, passage_overlap("with them", "with them") == 0)
	testing.expect(t, passage_overlap("carbon", "forest") == 0)
	testing.expect(t, passage_overlap("Carbon carbon soil", "soil carbon") == 1)
	testing.expect(t, passage_overlap("carbon soil", "forest soil") == 0.5)
	testing.expect(t, passage_overlap("soil", "soil forest carbon") == 0.5)
}

@(test)
lead_notes_enforce_the_byte_limit_after_normalizing_line_endings :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	full := strings.repeat("😀", 2000)
	note, error := lead_note(full)
	testing.expect(t, error == "" && note == full)
	lines, line_error := lead_note(strings.repeat("a\r\n", 4000))
	testing.expect(t, line_error == "" && lines == strings.repeat("a\n", 4000))
	for raw in ([]string{join(full, "!"), strings.repeat("a", 20_001)}) {
		_, size_error := lead_note(raw)
		testing.expect(t, strings.contains(size_error, "8000 UTF-8 bytes"), size_error)
	}
	for raw in ([]json.Value{json.Null{}, "bad\x01", "\xff"}) {
		_, invalid := lead_note(raw)
		testing.expect(t, invalid != "")
	}
}

// Keep page IDs and order fixed so only the passage wording changes.
map_test_pair :: proc(t: ^testing.T, state: ^State, second: string) -> json.Object {
	transcript_test_apply(t, state, "init")
	for quote, i in ([]string{"Forest carbon storage.", second}) {
		page := hint_test_page(i + 1, fmt.aprintf("Topic %d", i), []string{quote})
		input := obj()
		input["title"], input["fileName"] = page.node.title, "proof.txt"
		input["original"], _ = base64.encode(transmute([]u8)quote)
		transcript_test_apply(t, state, "intake", input)
		if testing.failed(t) {return nil}
		fields := obj()
		fields["title"], fields["type"], fields["body"] = page.node.title, "concept", quote
		fields["citations"] = portable.review_citations_json(page.node.citations)
		raw, error := portable.review_render_fields(fields)
		if !testing.expect(t, error == "" && load_file(state, note_path(page.node.id), raw)) {return nil}
	}
	result := transcript_test_apply(t, state, "connections")
	suggestions, ok := result["suggestions"].(json.Array)
	if !testing.expect(t, ok && len(suggestions) == 1) {return nil}
	return result
}

keep_map_test_pair :: proc(t: ^testing.T, state: ^State, result: json.Object) -> json.Object {
	pair := result["suggestions"].(json.Array)[0].(json.Object)
	keep := obj()
	keep["a"], keep["b"] = pair["a"], pair["b"]
	return transcript_test_apply(t, state, "keep-lead", keep)
}

@(test)
connections_use_passage_overlap_until_a_published_link_takes_precedence :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	distance_squared :: proc(t: ^testing.T, result: json.Object) -> f64 {
		nodes, ok := result["nodes"].(json.Array)
		if !testing.expect(t, ok && len(nodes) == 2) {return 0}
		a, b := nodes[0].(json.Object), nodes[1].(json.Object)
		x, y := a["x"].(f64) - b["x"].(f64), a["y"].(f64) - b["y"].(f64)
		return x * x + y * y
	}
	weak, strong: State
	init(&weak); defer destroy(&weak)
	init(&strong); defer destroy(&strong)
	low := map_test_pair(t, &weak, "Forest carbon improves soil resilience.")
	high := map_test_pair(t, &strong, "Carbon storage forest.")
	if low == nil || high == nil {return}
	testing.expect(t, distance_squared(t, high) < distance_squared(t, low))

	lead := keep_map_test_pair(t, &strong, high)
	kept := transcript_test_apply(t, &strong, "connections")
	if testing.failed(t) {return}
	testing.expect(t, len(kept["suggestions"].(json.Array)) == 0)
	testing.expect(t, distance_squared(t, kept) == distance_squared(t, high))

	// A published link in the opposite direction must win for the same pair.
	loaded, error := view(&strong)
	if !testing.expect(t, error == "" && len(loaded.pages) == 2, error) {return}
	page := loaded.pages[1]
	page.fields["links"] = arr(loaded.pages[0].node.title)
	raw, render_error := portable.review_render_fields(page.fields)
	if !testing.expect(t, render_error == "", render_error) {return}
	writes := make(json.Array)
	write(&strong, &writes, note_path(page.node.id), raw)
	command := transcript_test_command(&strong, "approve")
	output := plan(&strong, command, writes, true)
	if !testing.expect(t, output["ok"].(bool), text(output["error"])) {return}
	if !testing.expect(t, commit(&strong, text(command["id"]), strong.revision + 1) == "") {return}
	both := transcript_test_apply(t, &strong, "connections")
	if testing.failed(t) {return}
	testing.expect(t, len(both["edges"].(json.Array)) == 1)
	testing.expect(t, len(both["leads"].(json.Array)) == 1)
	testing.expect(t, distance_squared(t, both) > distance_squared(t, kept))
	page.fields["links"] = arr("tOPIC 0")
	loaded.pages[1], error = portable.review_page(page.fields)
	if !testing.expect(t, error == "", error) {return}
	loaded.pages[1].node.id = page.node.id
	mixed, ok := connections(&strong, loaded)["result"].(json.Object)
	if !testing.expect(t, ok) {return}
	testing.expect(t, len(mixed["edges"].(json.Array)) == 1)
	testing.expect(t, distance_squared(t, mixed) == distance_squared(t, both))
	remove := obj()
	remove["leadId"], remove["expectedNote"] = lead["id"], ""
	transcript_test_apply(t, &strong, "remove-lead", remove)
	published := transcript_test_apply(t, &strong, "connections")
	if testing.failed(t) {return}
	testing.expect(t, len(published["leads"].(json.Array)) == 0)
	testing.expect(t, distance_squared(t, published) == distance_squared(t, both))
}

@(test)
suggestion_keeps_the_published_link_clear_of_an_unrelated_page :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	pages := []portable.Page {
		hint_test_page(1, "Trees", []string{"Canopy cover."}),
		hint_test_page(2, "Survey", []string{"Forest carbon."}),
		hint_test_page(3, "Soil", []string{"Soil nutrients."}),
		hint_test_page(4, "Wildlife", []string{"Carbon forest."}),
		hint_test_page(5, "Water", []string{"Rainfall totals."}),
	}
	pages[0].links = []string{"Wildlife", "Water"}
	pages[1].links = []string{"Soil", "Water"}
	state: State
	loaded := View{pages = pages}
	result, ok := connections(&state, loaded)["result"].(json.Object)
	if !testing.expect(t, ok) {return}
	testing.expect(t, len(result["suggestions"].(json.Array)) == 1)
	testing.expect(t, encode(result) == encode(connections(&state, loaded)["result"]))

	// The Survey–Wildlife suggestion used to pull Survey onto the Trees–Wildlife line.
	nodes := result["nodes"].(json.Array)
	x, y: [5]f64
	for node, i in nodes {
		item := node.(json.Object)
		x[i], y[i] = item["x"].(f64), item["y"].(f64)
	}
	dx, dy := x[3] - x[0], y[3] - y[0]
	px, py := x[1] - x[0], y[1] - y[0]
	fraction := clamp((px*dx + py*dy) / (dx*dx + dy*dy), 0.0, 1.0)
	px -= fraction * dx
	py -= fraction * dy
	// A page with two neighbours has a radius of just under 11 map units.
	testing.expect(t, px*px + py*py > 11*11)
}

@(test)
mixed_case_relationships_retain_type_proof_and_direction :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State; init(&state); defer destroy(&state)
	if map_test_pair(t, &state, "Carbon storage forest.") == nil {return}
	loaded, error := view(&state)
	if !testing.expect(t, error == "" && len(loaded.pages) == 2, error) {return}
	source, target := loaded.pages[1], loaded.pages[0]
	relation := obj()
	relation["target"], relation["type"] = "topic 0", "supports"
	relation["explanation"], relation["significance"] = "Shared evidence", "Compare findings"
	relation["confirmedAt"] = "2026-12-05T12:00:00.000Z"
	relation["pageHashes"] = arr(source.node.hash, target.node.hash)
	source.fields["links"] = arr("TOPIC 0", "topic 0", "Missing page")
	source.fields["relationships"] = arr(relation)
	loaded.pages[1], error = portable.review_page(source.fields)
	if !testing.expect(t, error == "", error) {return}
	loaded.pages[1].node.id = source.node.id
	result, ok := connections(&state, loaded)["result"].(json.Object)
	if !testing.expect(t, ok) {return}
	edges, has_edges := result["edges"].(json.Array)
	if !testing.expect(t, has_edges && len(edges) == 1) {return}
	edge := edges[0].(json.Object)
	testing.expect(t, text(edge["from"]) == source.node.id && text(edge["to"]) == target.node.id)
	testing.expect(t, text(edge["type"]) == "supports" && !edge["stale"].(bool))
	testing.expect(t, text(edge["explanation"]) == "Shared evidence")
	testing.expect(t, len(result["suggestions"].(json.Array)) == 0)
	loaded.pages[0].node.hash = portable.digest("Updated topic")
	updated, valid := connections(&state, loaded)["result"].(json.Object)
	if !testing.expect(t, valid) {return}
	edges, has_edges = updated["edges"].(json.Array)
	if !testing.expect(t, has_edges && len(edges) == 1) {return}
	testing.expect(t, edges[0].(json.Object)["stale"].(bool))
}

@(test)
removal_requires_the_note_seen_on_the_lead_card :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	state: State; init(&state); defer destroy(&state)
	result := map_test_pair(t, &state, "Carbon storage forest.")
	if result == nil {return}
	lead := keep_map_test_pair(t, &state, result)
	edit := obj()
	edit["leadId"], edit["expectedNote"], edit["note"] = lead["id"], "", "New note"
	transcript_test_apply(t, &state, "edit-lead-note", edit)
	if testing.failed(t) {return}
	before := state.files["connection-leads.json"]
	remove := obj()
	remove["leadId"] = lead["id"]
	for expected in ([]json.Value{nil, json.Null{}, "", "Old note"}) {
		if expected != nil {remove["expectedNote"] = expected}
		command := transcript_test_command(&state, "remove-lead", remove)
		output, error := object(run(&state, encode(command)))
		testing.expect(t, error == "" && !output["ok"].(bool))
		testing.expect(t, strings.contains(text(output["error"]), "changed"))
		testing.expect(t, state.pending == "" && state.files["connection-leads.json"] == before)
	}
	remove["expectedNote"] = "New note"
	transcript_test_apply(t, &state, "remove-lead", remove)
	after := transcript_test_apply(t, &state, "connections")
	if testing.failed(t) {return}
	testing.expect(t, len(after["leads"].(json.Array)) == 0)
}

@(test)
source_offsets_reuse_verified_boundaries_in_either_direction :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	raw := join(strings.repeat("a", 1023), "😀", strings.repeat("漢", 2046), "😀end")
	item := Source {
		text      = raw,
		positions = new([dynamic]Text_Position),
	}
	for wanted in ([]i64{3072, 3073, 3076, 3077, 1024, 1025, 1023, 2048, 0, -1, 3072, 3071}) {
		expected, valid := model.utf16_byte_offset(raw, wanted)
		actual, ok := source_offset(item, wanted)
		testing.expect(t, valid == ok && (!valid || actual == expected))
	}
	testing.expect(t, len(item.positions^) == 3)
}

@(test)
source_hints_use_whole_words_across_windows_and_repeated_lines :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	raw := join(
		"😀 Intro\n",
		strings.repeat("Intro\n", 50),
		strings.repeat("word ", 119),
		"Carbonated drinks. Redwood forest.",
	)
	index := source_index(raw)
	testing.expect(t, "carbon" not_in index && "carbonated" in index && "redwood" in index)
	for _, window in index {
		actual, valid := portable.utf16_slice(raw, window.start, window.end)
		testing.expect(t, valid && actual == window.quote && window.end - window.start <= 600)
	}
	exact := strings.repeat("x", MAX_WINDOW_UNITS)
	long := source_index(join(exact, "\n", strings.repeat("y", MAX_WINDOW_UNITS + 1), " forest"))
	testing.expect(t, len(long) == 2 && exact in long && "forest" in long)
	lines := make([]string, MAX_SOURCE_WINDOWS + 1)
	for _, i in lines {lines[i] = fmt.aprintf("word%d forest%d plants%d", i, i, i)}
	testing.expect(t, len(source_index(strings.join(lines, "\n"))) == MAX_SOURCE_TERMS)
	for _, i in lines {lines[i] = fmt.aprintf("word%d", i)}
	testing.expect(t, len(source_index(strings.join(lines, "\n"))) == MAX_SOURCE_WINDOWS)
}

@(test)
wiki_hints_use_secondary_cited_passages_whole_words_and_independent_sources :: proc(
	t: ^testing.T,
) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	pages := []portable.Page {
		hint_test_page(
			1,
			"Forest resilience",
			[]string {
				"An unrelated introductory passage.",
				"Forest carbon storage improves soil resilience 😀.",
			},
		),
		hint_test_page(
			2,
			"Soil recovery",
			[]string{"Soil resilience supports carbon storage in forests."},
		),
		hint_test_page(
			3,
			"Beverages",
			[]string{"Carbonated drinks appear in storageware catalogs."},
		),
		hint_test_page(
			4,
			"Generic prose",
			[]string{"This should have been about those other things."},
		),
	}
	view := View {
		pages = pages,
	}; state: State
	leads := wiki_suggestions(&state, view, nil, pages[0].node.id)
	testing.expect(t, len(leads) == 1)
	if len(leads) != 1 {return}
	lead := leads[0].(json.Object); a, b := lead["a"].(json.Object), lead["b"].(json.Object)
	testing.expect(t, text(a["id"]) == pages[0].node.id && text(b["id"]) == pages[1].node.id)
	testing.expect(t, text(a["quote"]) == pages[0].node.citations[1].quote)
	testing.expect(t, text(a["kind"]) == "page" && text(b["kind"]) == "page")
	testing.expect(t, text(a["sourceHash"]) != text(b["sourceHash"]))
	for end in ([]json.Object{a, b}) {
		units, _ := model.utf16_length(
			text(end["quote"]),
		); testing.expect(t, number(end["end"]) == units)
	}
	testing.expect(
		t,
		strings.contains(text(lead["reason"]), "carbon") &&
		!strings.contains(text(lead["reason"]), "carbonated"),
	)
	testing.expect(
		t,
		encode(leads) == encode(wiki_suggestions(&state, view, nil, pages[0].node.id)),
	)
	kept := arr(lead)
	testing.expect(t, len(wiki_suggestions(&state, view, kept)) == 0)
	pages[0].links = []string{pages[1].node.title}
	testing.expect(t, len(wiki_suggestions(&state, view, nil)) == 0)
	pages[0].links = nil; pages[1].node.citations = pages[0].node.citations
	testing.expect(t, len(wiki_suggestions(&state, view, nil)) == 0)
}

@(test)
wiki_hints_count_pages_not_repeated_citations_as_common_words :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	quotes := make([]string, 40)
	for &quote, i in quotes {quote = fmt.aprintf("Forest carbon storage supports soil resilience, passage %d.", i)}
	pages := []portable.Page {
		hint_test_page(1, "Collected forest notes", quotes),
		hint_test_page(
			2,
			"Soil observations",
			[]string{"Soil carbon storage improves forest resilience."},
		),
	}
	state: State
	testing.expect(t, len(wiki_suggestions(&state, View{pages = pages}, nil)) == 1)
}

@(test)
wiki_hints_are_bounded_deduplicated_and_stable_without_publishing :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	pages := make([]portable.Page, 8)
	for &page, i in pages {page = hint_test_page(i + 1, fmt.aprintf("Topic %d", i), []string{fmt.aprintf("Forest carbon storage resilience unique passage %d.", i)})}
	state: State; view := View {
		pages = pages,
	}
	first := wiki_suggestions(&state, view, nil)
	testing.expect(t, len(first) == 5 && state.pending == "" && len(state.files) == 0)
	seen := make(map[string]bool)
	for value in first {
		lead := value.(json.Object); a, b := lead["a"].(json.Object), lead["b"].(json.Object)
		key := pair_key("page", text(a["id"]), "page", text(b["id"]))
		testing.expect(t, !seen[key] && text(a["id"]) != text(b["id"])); seen[key] = true
	}
	for i in 0 ..< len(pages) / 2 {pages[i], pages[len(pages) - 1 - i] = pages[len(pages) - 1 - i], pages[i]}
	testing.expect(t, encode(first) == encode(wiki_suggestions(&state, view, nil)))
	testing.expect(t, len(hint_terms("this that with 2026 carbonated storageware")) == 2)
}
