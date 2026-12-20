#+test
package browser_core

import model "../model"
import portable "../portable"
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
