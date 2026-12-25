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
MAX_LEAD_NOTE_BYTES :: 8000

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
		   !note_ok || len(note) > MAX_LEAD_NOTE_BYTES {return nil, "Saved lead note is invalid"}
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
lead_note :: proc(value: json.Value) -> (string, string) {
	// The draft validator folds CRLF to LF. Count the stored bytes first so
	// its larger UTF-16 limit cannot obscure the note-specific error.
	raw := text(value)
	if len(raw) - strings.count(raw, "\r\n") > MAX_LEAD_NOTE_BYTES {
		return "", "Shorten the lead note to 8000 UTF-8 bytes or fewer"
	}
	note, error := portable.review_draft_body(value)
	if error != "" {return "", "Use plain text for the lead note"}
	return note, ""
}

save_leads :: proc(state: ^State, command: json.Object, items: json.Array, result: json.Value) -> json.Object {
	root := obj()
	root["formatVersion"], root["leads"] = f64(1), items
	writes := make(json.Array)
	write(state, &writes, "connection-leads.json", join(encode(root), "\n"))
	return plan(state, command, writes, result)
}

change_saved_lead :: proc(state: ^State, loaded: View, command: json.Object) -> json.Object {
	items, error := lead_records(state, loaded)
	if error != "" {return failure(error)}
	removing := text(command["op"]) == "remove-lead"
	expected, supplied := command["expectedNote"].(string)
	for value, index in items {
		lead := value.(json.Object)
		if text(lead["id"]) != text(command["leadId"]) {continue}
		if !supplied || text(lead["note"]) != expected {
			if removing {return failure("This note changed. Reload to review it before removing the lead.")}
			return failure("This note changed. Copy your text and reload before editing it.")
		}
		if removing {
			ordered_remove(&items, index)
			return save_leads(state, command, items, true)
		}
		note, note_error := lead_note(command["note"])
		if note_error != "" {return failure(note_error)}
		if note == expected {return success(lead)}
		lead["note"] = note
		items[index] = lead
		return save_leads(state, command, items, lead)
	}
	if removing {return failure("This lead is no longer saved. Reload to see the current leads.")}
	return failure("This lead is no longer saved. Copy your note before closing.")
}

keep_lead :: proc(state: ^State, loaded: View, command: json.Object) -> json.Object {
	items, error := lead_records(state, loaded)
	if error != "" {return failure(error)}
	note := ""
	if value, supplied := command["note"]; supplied {
		note, error = lead_note(value)
		if error != "" {return failure(error)}
	}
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
		   ) {
			if note != "" && note != text(known["note"]) {
				return failure("This lead is already saved. Copy your note and edit the lead in Connections.")
			}
			return success(known)
		}
	}
	if len(items) >= 1000 {return failure("This library already has 1000 kept leads")}
	lead := obj(

	); lead["id"], lead["createdAt"], lead["status"], lead["a"], lead["b"] = command["id"], command["now"], "tentative", a, b
	lead["note"] = note
	append(&items, lead)
	return save_leads(state, command, items, lead)
}
add_page_springs :: proc(positions: ^layout.State, indices: map[string]int, leads: json.Array) -> bool {
	for value in leads {
		lead := value.(json.Object)
		a, b := lead["a"].(json.Object), lead["b"].(json.Object)
		if text(a["kind"]) != "page" || text(b["kind"]) != "page" {continue}
		i, found_a := indices[text(a["id"])]
		j, found_b := indices[text(b["id"])]
		if !found_a || !found_b {continue}
		overlap := passage_overlap(text(a["quote"]), text(b["quote"]))
		if !layout.add_edge(positions, i, j, overlap) {return false}
	}
	return true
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
	by_title := make(map[string]int)
	indices := make(map[string]int)
	for page, i in loaded.pages {
		key, _ := portable.title_key(page.node.title)
		by_title[key] = i
		indices[page.node.id] = i
	}
	for page, index in loaded.pages {
		if len(page.links) == 0 {continue}
		relations, _ := portable.array(page.fields, "relationships", 50, true)
		target_keys := make([]string, len(relations))
		for value, i in relations {
			target_keys[i], _ = portable.title_key(text(value.(json.Object)["target"]))
		}
		// Multiple spellings of a link resolve to one page. Keep every typed relationship.
		seen: [layout.MAX_NODES]bool
		for link in page.links {
			key, _ := portable.title_key(link)
			other, found := by_title[key]
			if !found || seen[other] {continue}
			seen[other] = true
			if !layout.add_edge(&positions, index, other) {
				return failure("The map exceeds its relationship bound")
			}
			target := loaded.pages[other].node
			typed := false
			for value, i in relations {
				if target_keys[i] != key {continue}
				typed = true
				relation := value.(json.Object)
				hashes, _ := portable.array(relation, "pageHashes", 4)
				current := false
				for hash in hashes {if text(hash) == target.hash {current = true}}
				if confirmed := text(relation["confirmedBodyHash"]);
				   confirmed != "" && confirmed != portable.digest(page.node.body) {current = false}
				edge := obj()
				edge["from"], edge["to"] = page.node.id, target.id
				edge["type"], edge["explanation"] = relation["type"], relation["explanation"]
				edge["stale"] = !current
				append(&edges, edge)
			}
			if !typed {
				edge := obj()
				edge["from"], edge["to"] = page.node.id, target.id
				edge["type"], edge["stale"] = "wiki_link", false
				append(&edges, edge)
			}
		}
	}
	// Published links take precedence over a lead for the same two pages.
	if !add_page_springs(&positions, indices, leads) {
		return failure("The map exceeds its relationship bound")
	}
	suggested := wiki_suggestions(state, loaded, leads)
	remaining := layout.MAX_TICKS
	if len(suggested) > 0 && positions.edge_count > 0 {
		// Let published links and kept leads shape the map before suggestions pull.
		// On synthetic maps, 64 ticks reduced crossings at a lower cost than 128.
		HEAD_START_TICKS :: 64
		for positions.active && positions.ticks < HEAD_START_TICKS {layout.step(&positions)}
		remaining -= positions.ticks // Adding a spring resets the tick counter.
	}
	if !add_page_springs(&positions, indices, suggested) {
		return failure("The map exceeds its relationship bound")
	}
	for _ in 0 ..< remaining {if !positions.active {break}; layout.step(&positions)}
	for page, index in loaded.pages {node := obj(); node["id"], node["title"], node["x"], node["y"] = page.node.id, page.node.title, positions.positions[index].x, positions.positions[index].y; append(&nodes, node)}
	result := obj(); result["leads"], result["nodes"], result["edges"] = leads, nodes, edges
	result["suggestions"] = suggested
	return success(result)
}
