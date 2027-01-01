package graph_portable

import model "../model"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

Review_Change :: struct {
	action, page_id, base_hash: string,
	page:                       Page,
}
Review_Draft :: struct {
	decision, body: string,
	citations:      []model.Citation,
	has_citations:  bool,
}
Review :: struct {
	id, kind, status, created_at, raw: string,
	version:                           i64,
	root:                              json.Object,
	changes:                           []Review_Change,
	draft:                             []Review_Draft,
}

review_keys :: proc(o: json.Object, allowed, path: string) -> string {
	keys := strings.split(allowed, "|")
	for key in o {
		found := false
		for known in keys {if key == known {found = true; break}}
		if !found {return fmt.aprintf("%s: unsupported metadata field", path)}
	}
	return ""
}
review_null :: proc(value: json.Value) -> bool {_, ok := value.(json.Null); return(
		ok ||
		value == nil \
	)}
review_enum :: proc(o: json.Object, key, allowed: string) -> (string, bool) {
	text, ok := o[key].(string)
	if !ok {return "", false}
	choices := strings.split(allowed, "|")
	for choice in choices {if text == choice {return text, true}}
	return "", false
}
review_encode :: proc(value: json.Value, pretty := false) -> (string, string) {
	bytes, error := json.marshal(
		value,
		{spec = .JSON, pretty = pretty, use_spaces = true, spaces = 2, sort_maps_by_key = true},
	)
	if error != nil {return "", "Cannot encode portable review metadata"}
	return string(bytes), ""
}
review_citation_object :: proc(c: model.Citation) -> json.Object {
	o := make(json.Object)
	o["sourceHash"] =
		c.source_hash; o["start"] = f64(c.start.(i64)); o["end"] = f64(c.end.(i64)); o["quote"] = c.quote; o["claim"] = c.claim
	return o
}
review_citations_json :: proc(citations: []model.Citation) -> json.Array {
	result := make(json.Array)
	for c in citations {append(&result, review_citation_object(c))}
	return result
}

review_page_shape :: proc(o: json.Object) -> string {
	if error := review_keys(
		o,
		"title|type|body|tags|links|citations|relationships|legacy|revisions",
		"page",
	); error != "" {return error}
	groups := [][3]string {
		{"citations", "sourceHash|start|end|quote|claim", "page.citations"},
		{
			"relationships",
			"target|type|explanation|significance|pageHashes|confirmedAt|confirmedBodyHash",
			"page.relationships",
		},
		{"revisions", "id|hash", "page.revisions"},
	}
	for group in groups {
		if values, ok := o[group[0]].(json.Array); ok {
			for value in values {if item, object_ok := value.(json.Object); object_ok {if error := review_keys(item, group[1], group[2]); error != "" {return error}}}
		}
	}
	if legacy, ok := o["legacy"].(json.Object); ok {
		if error := review_keys(legacy, "originalHash|bodyHash|references", "page.legacy");
		   error != "" {return error}
		if values, array_ok := legacy["references"].(json.Array); array_ok {
			for value in values {if item, object_ok := value.(json.Object); object_ok {if error := review_keys(item, "originalHash|sourceHash", "page.legacy.references"); error != "" {return error}}}
		}
	}
	return ""
}
review_render_fields :: proc(o: json.Object) -> (string, string) {
	title, title_ok := o["title"].(string)
	body, body_ok := o["body"].(string)
	if !title_ok || !body_ok {return "", "Page title and body must be text"}
	lines := make([dynamic]string)
	append(&lines, "---")
	keys := []string {
		"title",
		"type",
		"tags",
		"links",
		"citations",
		"relationships",
		"legacy",
		"revisions",
	}
	for key in keys {
		value, present := o[key]
		if !present {continue}
		encoded, error := review_encode(value)
		if error != "" {return "", error}
		append(&lines, fmt.aprintf("%s: %s", key, encoded))
	}
	append(&lines, "---", "", fmt.aprintf("# %s", title), "", body, "")
	return strings.join(lines[:], "\n"), ""
}
review_page :: proc(input: json.Value) -> (page: Page, error: string) {
	o, ok := input.(json.Object)
	if !ok {return {}, "Change page must be an object"}
	if error = review_page_shape(o); error != "" {return}
	optional_arrays := []string{"tags", "links", "citations", "relationships"}
	for key in optional_arrays {if value, present := o[key]; present && review_null(value) {o[key] = json.Array{}}}
	markdown, render_error := review_render_fields(o)
	if render_error != "" {return {}, render_error}
	page, ok, error = parse_page_detailed(markdown, "")
	if !ok {return}
	canonical := page.fields
	canonical["title"] =
		page.node.title; canonical["type"] = page.node.kind; canonical["body"] = page.node.body
	tags, _, _ := page_title_list_detailed(canonical, "tags", 12)
	tag_values := make(json.Array)
	for tag in tags {append(&tag_values, tag)}
	canonical["tags"] = tag_values
	link_values := make(json.Array)
	for link in page.links {append(&link_values, link)}
	canonical["links"] = link_values
	canonical["citations"] = review_citations_json(page.node.citations)
	relationships, _ := array(canonical, "relationships", 50, optional = true)
	for value in relationships {
		r := value.(json.Object)
		keys := []string{"target", "explanation", "significance", "confirmedAt"}
		for key in keys {text, _ := field(r, key, 120 if key == "target" else 40 if key == "confirmedAt" else 2000, multiline = key == "explanation" || key == "significance"); r[key] = text}
	}
	if relationships == nil {canonical["relationships"] = json.Array{}}
	return page, ""
}

review_draft_body :: proc(value: json.Value) -> (string, string) {
	text, ok := value.(string)
	units, valid := model.utf16_length(text)
	if !ok ||
	   !valid ||
	   units >
		   20_000 {return "", "Draft body must be valid Unicode text of at most 20000 UTF-16 units"}
	text, _ = strings.replace_all(
		text,
		"\r\n",
		"\n",
	); text, _ = strings.replace_all(text, "\r", "\n")
	for r in text {if (r < 32 || r == 127) && r != 9 && r != 10 {return "", "Draft body contains an unsupported control character"}}
	return text, ""
}
review_parse_draft :: proc(
	input: json.Value,
	changes: []Review_Change,
) -> (
	draft: []Review_Draft,
	canonical: json.Array,
	error: string,
) {
	items, ok := input.(json.Array)
	if !ok ||
	   len(items) != len(changes) ||
	   len(items) > 12 {return nil, nil, "Draft must cover every change, at most twelve"}
	draft = make([]Review_Draft, len(items)); canonical = make(json.Array)
	for item, i in items {
		o, object_ok := item.(json.Object)
		if !object_ok {return nil, nil, "Draft item must be an object"}
		if error = review_keys(o, "decision|body|citations", "draft"); error != "" {return}
		decision, decision_ok := review_enum(o, "decision", "pending|include|exclude")
		body, body_error := review_draft_body(o["body"])
		if !decision_ok {return nil, nil, "Draft decision must be pending, include or exclude"}
		if body_error != "" {return nil, nil, body_error}
		draft[i] = {
			decision = decision,
			body     = body,
		}
		o["body"] = body
		if citations, present := o["citations"]; present {
			draft[i].has_citations = true
			if review_null(citations) {citations = json.Array{}}
			values, array_ok := citations.(json.Array)
			if !array_ok ||
			   len(values) >
				   100 {return nil, nil, "Draft citations must be an array of at most 100 items"}
			draft[i].citations = make([]model.Citation, len(values))
			for value, j in values {
				c, citation_ok := value.(json.Object)
				if !citation_ok {return nil, nil, "Draft citation must be an object"}
				if error = review_keys(c, "sourceHash|start|end|quote|claim", "draft.citations");
				   error != "" {return}
				hash, hash_ok := c["sourceHash"].(string); start, start_ok := integer(c, "start", 0, model.MAX_SAFE_INTEGER); end, end_ok := integer(c, "end", start + 1, model.MAX_SAFE_INTEGER)
				quote, quote_ok := field(c, "quote", 4000, multiline = true)
				claim, claim_error := review_draft_body(c["claim"])
				claim_units, _ := model.utf16_length(claim)
				if !hash_ok ||
				   !model.valid_digest(hash) ||
				   !start_ok ||
				   !end_ok ||
				   !quote_ok ||
				   claim_error != "" ||
				   claim_units >
					   4000 {return nil, nil, "Draft citation fields or bounds are invalid"}
				matched := false
				for original in changes[i].page.node.citations {
					if original.source_hash == hash &&
					   original.start.(i64) == start &&
					   original.end.(i64) == end &&
					   original.quote == quote {matched = true; break}
				}
				if !matched {return nil, nil, "Draft citations may remap claims or remove evidence; original source passages cannot be changed"}
				draft[i].citations[j] = {
					source_hash = hash,
					start       = start,
					end         = end,
					quote       = quote,
					claim       = claim,
				}
			}
			o["citations"] = review_citations_json(draft[i].citations)
		}
		append(&canonical, o)
	}
	return
}

review_parse :: proc(raw, id: string) -> (review: Review, error: string) {
	if !uuid(id) ||
	   len(raw) > 1 << 20 {return {}, "Review identity or 1 MiB record bound is invalid"}
	root_value, json_error := model.parse_json(raw)
	if json_error != "" ||
	   !model.valid_json_values(root_value) {return {}, "Review must be bounded valid JSON"}
	o, ok := root_value.(json.Object)
	if !ok {return {}, "Review must be an object"}
	if error = review_keys(
		o,
		"id|kind|discoveryIds|legacyHistoryId|compilation|sourceHashes|changes|draft|version|status|createdAt",
		"review",
	); error != "" {return}
	stored_id, id_ok := o["id"].(string)
	if !id_ok || stored_id != id {return {}, "Review ID mismatch"}
	if kind, present := o["kind"]; !present || review_null(kind) {o["kind"] = "ingest"}
	kind, kind_ok := review_enum(o, "kind", "ingest|connection|brief|maintenance")
	status, status_ok := review_enum(o, "status", "pending|applied|rejected|undone")
	version, version_ok := integer(o, "version", 1, model.MAX_SAFE_INTEGER)
	created, created_ok := field(o, "createdAt", 40)
	if !kind_ok ||
	   !status_ok ||
	   !version_ok ||
	   !created_ok {return {}, "Review kind, status, version or creation time is invalid"}
	o["createdAt"] = created
	sources, sources_ok := array(o, "sourceHashes", 12)
	if !sources_ok {return {}, "Review requires a sourceHashes array of at most twelve digests"}
	for source in sources {if !value_digest(source) {return {}, "Review source identity is invalid"}}
	if values, present := o["discoveryIds"]; present {
		ids, array_ok := values.(json.Array)
		if !array_ok ||
		   len(ids) > 12 {return {}, "Review discoveryIds must contain at most twelve identifiers"}
		for value in ids {text, typed := value.(string); if !typed || !uuid(text) {return {}, "Review discovery identity is invalid"}}
	}
	if value, present := o["legacyHistoryId"];
	   present {text, typed := value.(string); if !typed || !uuid(text) {return {}, "Review legacy history identity is invalid"}}
	if value, present := o["compilation"]; present {
		c, object_ok := value.(json.Object)
		if !object_ok {return {}, "Review compilation must be an object"}
		if error = review_keys(
			c,
			"policyHash|generationId|chunks|extracted|selected",
			"review.compilation",
		); error != "" {return}
		extracted, extracted_ok := integer(
			c,
			"extracted",
			1,
			256,
		)
		_, chunks_ok := integer(c, "chunks", 1, model.MAX_EXTRACTION_BATCHES)
		_, selected_ok := integer(c, "selected", 1, extracted)
		if !value_digest(c["policyHash"]) ||
		   !extracted_ok ||
		   !chunks_ok ||
		   !selected_ok {return {}, "Review compilation bounds or policy identity are invalid"}
		if generation, generation_present := c["generationId"];
		   generation_present {text, typed := generation.(string); if !typed || !uuid(text) {return {}, "Review compilation generation identity is invalid"}}
	}
	changes, changes_ok := array(o, "changes", 12)
	if !changes_ok || len(changes) == 0 {return {}, "Review requires one to twelve changes"}
	review = {
		id         = id,
		kind       = kind,
		status     = status,
		version    = version,
		created_at = created,
		raw        = raw,
		root       = o,
		changes    = make([]Review_Change, len(changes)),
	}
	titles := make(map[string]bool); targets := make(map[string]bool)
	for value, i in changes {
		c, object_ok := value.(json.Object)
		if !object_ok {return {}, "Review change must be an object"}
		if error = review_keys(c, "action|pageId|baseHash|page", "review.changes");
		   error != "" {return}
		action, action_ok := review_enum(c, "action", "new|merge|contradict|delete")
		if !action_ok {return {}, "Review change action is invalid"}
		page, page_error := review_page(c["page"])
		if page_error != "" {return {}, page_error}
		key, _ := title_key(page.node.title)
		if titles[key] {return {}, "Review contains duplicate change titles"}; titles[key] = true
		page_id, base_hash: string
		if action != "new" {
			page_id, _ = c["pageId"].(string); base_hash, _ = c["baseHash"].(string)
			if !uuid(page_id) ||
			   !model.valid_digest(base_hash) ||
			   targets[page_id] {return {}, "Review target identity, revision or uniqueness is invalid"}
			targets[page_id] = true
		} else {c["pageId"] = json.Null(nil); c["baseHash"] = json.Null(nil)}
		c["page"] = page.fields
		review.changes[i] = {
			action    = action,
			page_id   = page_id,
			base_hash = base_hash,
			page      = page,
		}
	}
	draft, canonical, draft_error := review_parse_draft(o["draft"], review.changes)
	if draft_error != "" {return {}, draft_error}
	review.draft = draft; o["draft"] = canonical
	return review, ""
}
