package browser_core

import layout "../layout"
import model "../model"
import portable "../portable"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode"

Lead_End :: struct {
	kind, id, revision, title: string,
	source_hash:               string `json:"sourceHash"`,
	start, end:                i64,
	quote:                     string,
}
Lead :: struct {
	a, b:   Lead_End,
	reason: string,
	score:  int,
}
lead_end_object :: proc(endpoint: Lead_End) -> json.Object {
	value := obj(

	); value["kind"], value["id"], value["revision"], value["title"], value["sourceHash"] = endpoint.kind, endpoint.id, endpoint.revision, endpoint.title, endpoint.source_hash
	value["start"], value["end"], value["quote"] =
		f64(endpoint.start), f64(endpoint.end), endpoint.quote
	return value
}
lead_object :: proc(lead: Lead) -> json.Object {
	value := obj(

	); value["a"], value["b"], value["reason"] = lead_end_object(lead.a), lead_end_object(lead.b), lead.reason
	return value
}
Source_Window :: struct {
	start, end: i64,
	quote:      string,
}
Source_Index :: map[string]Source_Window
MAX_SOURCE_WINDOWS :: 4096
MAX_SOURCE_TERMS :: 8192
MAX_WINDOW_UNITS :: 600

// Index the first complete passage for each term. Both sides use the same
// rule, so reversing the comparison selects the same pair of quotations.
source_index :: proc(raw: string) -> Source_Index {
	index := make(Source_Index)
	seen := make(map[string]bool)
	start := 0; units: i64
	for start < len(raw) && len(seen) < MAX_SOURCE_WINDOWS && len(index) < MAX_SOURCE_TERMS {
		line := raw[start:]
		end := len(line); length: i64
		boundary := 0; boundary_units: i64
		for r, offset in line {
			if r == '\n' {end = offset; break}
			if !unicode.is_letter(r) && !unicode.is_number(r) {
				boundary, boundary_units = offset, length
			}
			width: i64 = 2 if r > 0xffff else 1
			if length + width > MAX_WINDOW_UNITS && boundary > 0 {
				end, length = boundary, boundary_units
				break
			}
			length += width
		}
		quote := line[:end]
		// Skip an oversized unbroken word rather than matching a fragment.
		if length <= MAX_WINDOW_UNITS && len(strings.trim_space(quote)) > 0 && !seen[quote] {
			seen[quote] = true
			for term in hint_terms(quote) {
				if term not_in index {index[term] = {units, units + length, quote}}
				if len(index) >= MAX_SOURCE_TERMS {break}
			}
		}
		start += end; units += length
		if start < len(raw) && raw[start] == '\n' {start += 1; units += 1}
	}
	return index
}
source_end :: proc(item: Source, window: Source_Window) -> Lead_End {
	return {
		kind = "source",
		id = item.hash,
		revision = item.hash,
		title = item.title,
		source_hash = item.hash,
		start = window.start,
		end = window.end,
		quote = window.quote,
	}
}
source_match :: proc(
	base, candidate: Source,
	index: Source_Index,
	scratch: mem.Allocator,
) -> (
	Lead,
	bool,
) {
	caller := context.allocator
	context.allocator = scratch
	other := source_index(candidate.text)
	counts := make(map[[2]i64]int)
	best: [2]i64; score := 0; word: string
	for term, b in other {
		a, shared := index[term]
		if !shared {continue}
		key := [2]i64{a.start, b.start}
		if base.hash > candidate.hash {key = {b.start, a.start}}
		counts[key] += 1
		if counts[key] > score ||
		   counts[key] == score && (key[0] < best[0] || key[0] == best[0] && key[1] < best[1]) {
			best, score, word = key, counts[key], term
		}
	}
	if score == 0 {return {}, false}
	a, b := index[word], other[word]
	shown := make([dynamic]string)
	for term, window in other {
		left, found := index[term]
		if found && left.start == a.start && window.start == b.start {append(&shown, term)}
	}
	slice.sort(shown[:])
	words := strings.join(shown[:min(5, len(shown))], ", ")
	// Quotes borrow verified source bytes. Only the reason needs to outlive scratch.
	context.allocator = caller
	reason := fmt.aprintf(
		"Shared words: %s. Compare the passages to decide whether there is a useful connection.",
		words,
	)
	return Lead{source_end(base, a), source_end(candidate, b), reason, score}, true
}
lead_passage :: proc(loaded: View, end: json.Object) -> (string, bool) {
	item, error := verified_source(loaded, text(end["sourceHash"]))
	if error != "" {return "", false}
	quote, ok := source_passage(item, number(end["start"]), number(end["end"]))
	return quote, ok && quote == text(end["quote"])
}
lead_records :: proc(state: ^State, loaded: View) -> (json.Array, string) {
	raw, found := state.files["connection-leads.json"]
	if !found {return make(json.Array), ""}
	root, error := object(raw)
	items, ok := portable.array(root, "leads", 1000)
	if error != "" ||
	   !ok ||
	   len(raw) > 4 << 20 ||
	   number(root["formatVersion"]) !=
		   1 {return nil, "Saved leads are malformed; preserve the backup"}
	if shape_error := portable.review_keys(root, "formatVersion|leads", "lead collection");
	   shape_error != "" {return nil, shape_error}
	ids := make(map[string]bool)
	for value in items {
		lead, object_ok := value.(json.Object)
		id := text(lead["id"])
		if !object_ok ||
		   !portable.uuid(id) ||
		   ids[id] {return nil, "Saved lead identities are invalid"}
		if shape_error := portable.review_keys(lead, "id|createdAt|status|a|b|note", "saved lead");
		   shape_error != "" {return nil, shape_error}
		if text(lead["status"]) != "tentative" ||
		   !portable.iso_timestamp(
				   text(lead["createdAt"]),
			   ) {return nil, "Saved lead status or time is invalid"}
		if note, note_ok := lead["note"].(string);
		   !note_ok || len(note) > 8000 {return nil, "Saved lead note is invalid"}
		ids[id] = true
		for key in ([]string{"a", "b"}) {
			end, end_ok := lead[key].(json.Object)
			if !end_ok ||
			   (text(end["kind"]) != "source" && text(end["kind"]) != "page") ||
			   !model.valid_digest(
					   text(end["revision"]),
				   ) {return nil, "A saved lead endpoint is invalid"}
			if shape_error := portable.review_keys(
				end,
				"kind|id|revision|title|sourceHash|start|end|quote",
				"lead endpoint",
			); shape_error != "" {return nil, shape_error}
			if _, title_ok := portable.field(end, "title", 500);
			   !title_ok {return nil, "A saved lead title is invalid"}
			if text(end["kind"]) == "source" &&
				   (text(end["id"]) != text(end["sourceHash"]) ||
						   text(end["revision"]) != text(end["id"])) ||
			   text(end["kind"]) == "page" &&
				   !portable.uuid(text(end["id"])) {return nil, "A saved lead identity is invalid"}
			if _, valid := lead_passage(loaded, end);
			   !valid {return nil, "A saved lead's immutable passage failed verification"}
		}
	}
	return items, ""
}
pair_key :: proc(a_kind, a, b_kind, b: string) -> string {
	left, right := item_key(a_kind, a), item_key(b_kind, b)
	return join(min(left, right), "|", max(left, right))
}
suggestions :: proc(state: ^State, loaded: View, command: json.Object) -> json.Object {
	kind, id := text(command["kind"]), text(command["itemId"])
	leads, leads_error := lead_records(state, loaded)
	if leads_error != "" {return failure(leads_error)}
	if kind == "page" {
		if _, found := find_page(loaded, id); !found {return success(make(json.Array))}
		return success(wiki_suggestions(state, loaded, leads, id, 3))
	}
	if kind != "source" {return success(make(json.Array))}
	base, error := verified_source(loaded, id)
	if error != "" || len(loaded.sources) < 2 {return success(make(json.Array))}
	kept := make(map[string]bool)
	for value in leads {
		lead := value.(json.Object); a, b := lead["a"].(json.Object), lead["b"].(json.Object)
		kept[pair_key(text(a["kind"]), text(a["id"]), text(b["kind"]), text(b["id"]))] = true
	}
	index := source_index(base.text)
	if len(index) == 0 {return success(make(json.Array))}
	candidates := make([dynamic]Lead)
	scratch: mem.Dynamic_Arena; mem.dynamic_arena_init(&scratch); defer mem.dynamic_arena_destroy(&scratch)
	for candidate in loaded.sources {
		if candidate.hash == base.hash ||
		   kept[pair_key(kind, id, "source", candidate.hash)] {continue}
		mem.dynamic_arena_reset(&scratch)
		if lead, matched := source_match(
			base,
			candidate,
			index,
			mem.dynamic_arena_allocator(&scratch),
		); matched {append(&candidates, lead)}
	}
	slice.sort_by(
		candidates[:],
		proc(a, b: Lead) -> bool {return(
				a.score > b.score ||
				a.score == b.score && a.b.id < b.b.id \
			)},
	)
	result := make(json.Array)
	for lead in candidates[:min(3, len(candidates))] {append(&result, lead_object(lead))}
	return success(result)
}
keep_lead :: proc(state: ^State, loaded: View, command: json.Object) -> json.Object {
	items, error := lead_records(state, loaded)
	if error != "" {return failure(error)}
	a, a_ok := command["a"].(json.Object); b, b_ok := command["b"].(json.Object)
	if !a_ok || !b_ok {return failure("Choose both sides of the connection")}
	for end in ([]json.Object{a, b}) {
		if text(end["kind"]) != "source" &&
		   text(end["kind"]) != "page" {return failure("Choose an ordinary source or Wiki page")}
		quote, valid := lead_passage(loaded, end)
		if !valid {return failure("The connection passage does not match its immutable source")}
		id, hash := text(end["id"]), text(end["sourceHash"])
		if text(end["kind"]) == "source" {
			if id != hash ||
			   text(end["revision"]) != hash ||
			   text(end["title"]) !=
				   loaded.by_hash[hash].title {return failure("The source identity changed")}
		} else {
			page, found := find_page(loaded, id)
			if !found ||
			   page.node.hash != text(end["revision"]) ||
			   page.node.title !=
				   text(
					   end["title"],
				   ) {return failure("This item changed; compare its current passages before keeping the lead")}
			matched := false
			for citation in page.node.citations {if citation.source_hash == hash && citation.quote == quote && citation.start.(i64) == number(end["start"]) && citation.end.(i64) == number(end["end"]) {matched = true}}
			if !matched {return failure("The cited page does not contain this primary passage")}
		}
	}
	if text(a["sourceHash"]) ==
	   text(b["sourceHash"]) {return failure("Choose independent sources for a connection lead")}
	for value in items {
		known := value.(json.Object); left, right := known["a"].(json.Object), known["b"].(json.Object)
		if pair_key(text(a["kind"]), text(a["id"]), text(b["kind"]), text(b["id"])) ==
		   pair_key(
			   text(left["kind"]),
			   text(left["id"]),
			   text(right["kind"]),
			   text(right["id"]),
		   ) {return success(known)}
	}
	if len(items) >= 1000 {return failure("This library already has 1000 kept leads")}
	lead := obj(

	); lead["id"], lead["createdAt"], lead["status"], lead["a"], lead["b"] = command["id"], command["now"], "tentative", a, b
	lead["note"] = ""
	if note, exists := command["note"];
	   exists {value, note_error := portable.review_draft_body(note); if note_error != "" || len(value) > 8000 {return failure("The lead note is too long")}; lead["note"] = value}
	append(&items, lead)
	root := obj(); root["formatVersion"], root["leads"] = f64(1), items
	writes := make(
		json.Array,
	); write(state, &writes, "connection-leads.json", join(encode(root), "\n"))
	return plan(state, command, writes, lead)
}
remove_lead :: proc(state: ^State, loaded: View, command: json.Object) -> json.Object {
	items, error := lead_records(state, loaded)
	if error != "" {return failure(error)}
	remaining := make(json.Array)
	for value in items {if text(value.(json.Object)["id"]) != text(command["leadId"]) {append(&remaining, value)}}
	root := obj(); root["formatVersion"], root["leads"] = f64(1), remaining
	writes := make(
		json.Array,
	); write(state, &writes, "connection-leads.json", join(encode(root), "\n"))
	return plan(state, command, writes, true)
}
connections :: proc(state: ^State, loaded: View) -> json.Object {
	leads, error := lead_records(state, loaded)
	if error != "" {return failure(error)}
	for value, index in leads {
		lead := value.(json.Object); stale := false
		for key in ([]string{"a", "b"}) {
			end := lead[key].(json.Object)
			if text(end["kind"]) ==
			   "page" {page, found := find_page(loaded, text(end["id"])); stale = stale || !found || page.node.hash != text(end["revision"])}
		}
		lead["stale"] = stale
		leads[index] = lead
	}
	nodes := make(json.Array); edges := make(json.Array)
	positions: layout.State
	if !layout.reset(&positions, len(loaded.pages)) {return failure("The map exceeds its bounds")}
	for page, index in loaded.pages {
		for link in page.links {
			for target, other in loaded.pages {
				if link != target.node.title {continue}
				if !layout.add_edge(
					&positions,
					index,
					other,
				) {return failure("The map exceeds its relationship bound")}
				relations, _ := portable.array(page.fields, "relationships", 50, true)
				typed := false
				for value in relations {
					relation := value.(json.Object)
					if text(relation["target"]) != target.node.title {continue}
					typed = true; hashes, _ := portable.array(relation, "pageHashes", 4)
					current :=
						false; for hash in hashes {if text(hash) == target.node.hash {current = true}}
					if confirmed := text(relation["confirmedBodyHash"]);
					   confirmed != "" &&
					   confirmed != portable.digest(page.node.body) {current = false}
					edge := obj(

					); edge["from"], edge["to"], edge["type"], edge["explanation"], edge["stale"] = page.node.id, target.node.id, relation["type"], relation["explanation"], !current
					append(&edges, edge)
				}
				if !typed {edge := obj(); edge["from"], edge["to"], edge["type"], edge["stale"] = page.node.id, target.node.id, "wiki_link", false; append(&edges, edge)}
			}
		}
	}
	for _ in 0 ..< layout.MAX_TICKS {if !positions.active {break}; layout.step(&positions)}
	for page, index in loaded.pages {node := obj(); node["id"], node["title"], node["x"], node["y"] = page.node.id, page.node.title, positions.positions[index].x, positions.positions[index].y; append(&nodes, node)}
	result := obj(); result["leads"], result["nodes"], result["edges"] = leads, nodes, edges
	result["suggestions"] = wiki_suggestions(state, loaded, leads)
	return success(result)
}
