package graph_model

import "core:encoding/json"
import "core:math"
import "core:unicode/utf8"

MAX_NODES :: 500
MAX_EDGES :: 4_000
MAX_SOURCES :: 1_000
MAX_COMPILATION_CALLS :: 128
// A finished proposal needs at least one grouping, integration and rewrite.
MAX_EXTRACTION_BATCHES :: MAX_COMPILATION_CALLS - 3

Optional_Offset :: union {
	i64,
}
Optional_Bool :: union {
	bool,
}
Citation :: struct {
	quote, claim: string,
	source_title: string `json:"sourceTitle"`,
	source_hash:  string `json:"sourceHash"`,
	start, end:   Optional_Offset `json:",omitempty"`,
}
Source :: struct {
	hash, title, text:   string,
	extraction_verified: Optional_Bool `json:"extractionVerified,omitempty"`,
}
Archive_Reference :: struct {
	source_title:  string `json:"sourceTitle"`,
	source_hash:   string `json:"sourceHash"`,
	original_hash: string `json:"originalHash"`,
}
Node :: struct {
	id, title:          string,
	kind:               string `json:"type"`,
	body:               string,
	citations:          []Citation,
	hash:               string `json:"hash,omitempty"`,
	archive_references: []Archive_Reference `json:"archiveReferences,omitempty"`,
	x, y:               f64,
}
Edge :: struct {
	from_id:                   string `json:"from"`,
	to_id:                     string `json:"to"`,
	kind:                      string `json:"type"`,
	explanation, significance: string,
	stale:                     bool,
}
Snapshot :: struct {
	format_version: int `json:"formatVersion"`,
	title:          string,
	nodes:          []Node,
	edges:          []Edge,
	sources:        []Source `json:"sources,omitempty"`,
	notices:        []string `json:"notices,omitempty"`,
	layout_engine:  string `json:"layoutEngine,omitempty"`,
}
Loaded :: struct {
	root:        json.Value,
	snapshot:    Snapshot,
	error:       string,
	owned_error: bool,
}

// Strings alias root's JSON allocations; only derived arrays are separately owned.
destroy :: proc(loaded: ^Loaded) {
	for node in loaded.snapshot.nodes {
		delete(node.citations)
		delete(node.archive_references)
	}
	delete(loaded.snapshot.sources)
	delete(loaded.snapshot.notices)
	delete(loaded.snapshot.nodes)
	delete(loaded.snapshot.edges)
	json.destroy_value(loaded.root)
	if loaded.owned_error {delete(loaded.error)}
	loaded^ = {}
}

valid_id :: proc(value: string) -> bool {
	if len(value) < 1 || len(value) > 80 {return false}
	for i in 0 ..< len(value) {
		c := value[i]
		if !((c >= 'a' && c <= 'z') ||
			   (c >= 'A' && c <= 'Z') ||
			   (c >= '0' && c <= '9') ||
			   c == '_' ||
			   c == '-') {return false}
	}
	return true
}

text_field :: proc(
	object: json.Object,
	key: string,
	maximum: i64,
	empty := false,
	multiline := false,
) -> (
	text: string,
	valid: bool,
) {
	value, found := object[key]
	if !found {return "", false}
	text, valid = value.(string)
	if !valid {return "", false}
	units, unicode_valid := utf16_length(text)
	if !unicode_valid || units > maximum {return "", false}
	if !empty {
		non_blank := false
		for r in text {if !js_whitespace(r) {non_blank = true; break}}
		if !non_blank {return "", false}
	}
	for r in text {
		if (r < 32 || r == 127) &&
		   !(multiline && (r == 9 || r == 10 || r == 13)) {return "", false}
	}
	return text, true
}

valid_json_values :: proc(value: json.Value) -> bool {
	#partial switch v in value {
	case f64:
		return !math.is_nan(v) && !math.is_inf(v)
	case string:
		return utf8.valid_string(v)
	case json.Array:
		for item in v {if !valid_json_values(item) {return false}}
	case json.Object:
		for key, item in v {if !utf8.valid_string(key) || !valid_json_values(item) {return false}}
	}
	return true
}

valid_node_type :: proc(value: string) -> bool {
	return value == "concept" || value == "entity" || value == "synthesis"
}
valid_edge_type :: proc(value: string) -> bool {
	switch value {
	case "supports",
	     "contradicts",
	     "analogous",
	     "shared_constraint",
	     "depends_on",
	     "mechanistic",
	     "causal_hypothesis",
	     "temporal",
	     "research_gap",
	     "consolidation_candidate",
	     "wiki_link":
		return true
	case:
		return false
	}
}

fill_snapshot :: proc(root: json.Value, snapshot: ^Snapshot) -> string {
	if !valid_json_values(root) {return "Snapshot contains non-finite numbers or invalid Unicode"}
	object, object_ok := root.(json.Object)
	if !object_ok {return "Snapshot must be an object"}
	version, version_ok := object["formatVersion"].(f64)
	if !version_ok || version != 1 {return "Snapshot formatVersion must be 1"}
	title, title_ok := text_field(object, "title", 300)
	if !title_ok {return "Snapshot title is missing or invalid"}
	nodes, nodes_ok := object["nodes"].(json.Array)
	edges, edges_ok := object["edges"].(json.Array)
	if !nodes_ok || len(nodes) > MAX_NODES {return "Snapshot requires at most 500 nodes"}
	if !edges_ok || len(edges) > MAX_EDGES {return "Snapshot requires at most 4,000 edges"}
	snapshot.format_version = 1
	snapshot.title = title
	if value, found := object["notices"]; found {
		notices, notices_ok := value.(json.Array)
		if !notices_ok ||
		   len(notices) > 8 {return "Snapshot notices must contain at most eight messages"}
		snapshot.notices = make([]string, len(notices))
		for notice, i in notices {
			wrapper := make(json.Object)
			wrapper["notice"] = notice
			message, valid := text_field(wrapper, "notice", 500)
			delete(wrapper)
			if !valid {return "Snapshot notice text is invalid"}
			snapshot.notices[i] = message
		}
	}
	snapshot.nodes = make([]Node, len(nodes))
	snapshot.edges = make([]Edge, len(edges))
	if error := fill_sources(object, snapshot); error != "" {return error}
	ids := make(map[string]bool)
	defer delete(ids)
	for value, i in nodes {
		node_object, ok := value.(json.Object)
		if !ok {return "Every node must be an object"}
		id, id_ok := text_field(node_object, "id", 80)
		name, name_ok := text_field(node_object, "title", 120)
		kind, kind_ok := text_field(node_object, "type", 40)
		body, body_ok := text_field(node_object, "body", 20_000, empty = true, multiline = true)
		citations, citations_ok := node_object["citations"].(json.Array)
		if !id_ok ||
		   !valid_id(id) ||
		   ids[id] {return "Node IDs must be unique 1–80 character alphanumeric/underscore/hyphen identifiers"}
		if !name_ok ||
		   !kind_ok ||
		   !valid_node_type(kind) ||
		   !body_ok {return "Node title, type or body is invalid"}
		if !citations_ok ||
		   len(citations) >
			   100 {return "Every node requires a citation array of at most 100 items"}
		ids[id] = true
		snapshot.nodes[i] = {
			id        = id,
			title     = name,
			kind      = kind,
			body      = body,
			citations = make([]Citation, len(citations)),
		}
		for citation_value, j in citations {
			citation, citation_ok := citation_value.(json.Object)
			if !citation_ok {return "Every citation must be an object"}
			quote, quote_ok := text_field(citation, "quote", 4_000, multiline = true)
			claim, claim_ok := text_field(
				citation,
				"claim",
				20_000,
				empty = true,
				multiline = true,
			)
			source_title, source_title_ok := text_field(citation, "sourceTitle", 500)
			source_hash, source_hash_ok := text_field(citation, "sourceHash", 64)
			if !quote_ok ||
			   !claim_ok ||
			   !source_title_ok ||
			   !source_hash_ok ||
			   !valid_digest(source_hash) {return "Citation text or source provenance is invalid"}
			snapshot.nodes[i].citations[j] = {
				quote        = quote,
				claim        = claim,
				source_title = source_title,
				source_hash  = source_hash,
			}
			if error := fill_citation_offsets(citation, &snapshot.nodes[i].citations[j]);
			   error != "" {return error}
		}
		if error := fill_node_provenance(node_object, &snapshot.nodes[i]);
		   error != "" {return error}
	}
	for value, i in edges {
		edge_object, ok := value.(json.Object)
		if !ok {return "Every edge must be an object"}
		from, from_ok := text_field(edge_object, "from", 80)
		to, to_ok := text_field(edge_object, "to", 80)
		kind, kind_ok := text_field(edge_object, "type", 80)
		explanation, explanation_ok := text_field(
			edge_object,
			"explanation",
			20_000,
			empty = true,
			multiline = true,
		)
		significance, significance_ok := text_field(
			edge_object,
			"significance",
			20_000,
			empty = true,
			multiline = true,
		)
		stale, stale_ok := edge_object["stale"].(bool)
		if !from_ok ||
		   !to_ok ||
		   !ids[from] ||
		   !ids[to] {return "Every edge endpoint must identify a snapshot node"}
		if !kind_ok ||
		   !valid_edge_type(kind) ||
		   !explanation_ok ||
		   !significance_ok ||
		   !stale_ok {return "Edge type, text or stale flag is invalid"}
		snapshot.edges[i] = {
			from_id      = from,
			to_id        = to,
			kind         = kind,
			explanation  = explanation,
			significance = significance,
			stale        = stale,
		}
	}
	return validate_evidence(snapshot)
}

decode :: proc(raw: string) -> (loaded: Loaded) {
	loaded.root, loaded.error = parse_json(raw)
	if loaded.error != "" {return}
	loaded.error = fill_snapshot(loaded.root, &loaded.snapshot)
	return
}
