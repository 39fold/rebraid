package compiler

import model "../model"
import "core:encoding/json"
import "core:strings"
import "core:time"

validate_input :: proc(input: Input, validator: Validator, data: rawptr) -> (Input, string) {
	if validator == nil {return {}, "Compilation needs the portable page validator"}
	if !model.source_digest_matches(input.source_text, input.source_hash) ||
	   !model.source_digest_matches(input.policy_body, input.policy_hash) ||
	   !model.valid_digest(
			   input.source_metadata_hash,
		   ) {return {}, "Compilation source, policy or metadata identity is invalid"}
	if _, ok := text(input.source_title, 500);
	   !ok {return {}, "Compilation source title is invalid"}
	policy, policy_ok := text(input.policy_body, 16_000, multiline = true)
	policy_units, _ := model.utf16_length(policy)
	if !policy_ok ||
	   policy_units < 200 ||
	   !strings.has_prefix(
			   policy,
			   "# ",
		   ) {return {}, "Compilation policy must contain a heading and 200 to 16000 UTF-16 units"}
	if len(input.existing_pages) >
	   500 {return {}, "Compilation supports at most 500 existing pages"}
	result := input
	result.existing_pages = make([]Existing_Page, len(input.existing_pages))
	seen := make(map[string]bool)
	for page, index in input.existing_pages {
		if !uuid(page.id) ||
		   !model.valid_digest(page.hash) ||
		   seen[page.id] {return {}, "Compilation page identities must be unique UUIDs with revision hashes"}
		fields := json.clone_value(page.page).(json.Object)
		canonical, error := validator(fields, data)
		if error != "" {return {}, error}
		if canonical == nil {return {}, "Compilation page validator returned no canonical page"}
		result.existing_pages[index] = Existing_Page{page.id, page.hash, canonical}
		seen[page.id] = true
	}
	return result, ""
}
prefix_units :: proc(value: string, maximum: i64) -> (string, bool) {
	units, valid := model.utf16_length(value)
	if !valid {return "", false}
	if units <= maximum {return value, false}
	end, exact := model.utf16_byte_offset(value, maximum)
	if !exact {end, _ = model.utf16_byte_offset(value, maximum - 1)}
	return value[:end], true
}
candidate_pages :: proc(
	groups: []Group,
	pages: []Existing_Page,
	selector: Selector,
	data: rawptr,
) -> (
	[]Existing_Page,
	string,
) {
	if selector == nil {return nil, "Compilation needs an explicit existing-page selector"}
	titles := make([]string, len(groups))
	for group, index in groups {titles[index] = group.title}
	selected, error := selector(titles, pages, data)
	if error != "" {return nil, error}
	if len(selected) > 6 {return nil, "Integration supports at most six existing pages"}
	known := make(map[string]Existing_Page)
	for page in pages {known[page.id] = page}
	seen := make(map[string]bool)
	result := make([]Existing_Page, len(selected))
	for page, index in selected {
		original, found := known[page.id]
		if !found ||
		   original.hash != page.hash ||
		   seen[page.id] {return nil, "Integration selector returned a missing, stale or repeated page revision"}
		// Resolve full fields from the supplied snapshot, never selector inventions.
		result[index] = original
		seen[page.id] = true
	}
	return result, ""
}
integration_input :: proc(groups: []Group, pages: []Existing_Page, excerpt_limit: i64 = 500, compact := false) -> json.Object {
	notes := make(json.Array)
	for group in groups {
		note := group_object(group)
		if compact {
			delete_key(&note, "claimIds")
			delete_key(&note, "tags")
		}
		append(&notes, note)
	}
	existing := make(json.Array)
	for page in pages {
		body, _ := page.page["body"].(string)
		excerpt, partial := prefix_units(body, excerpt_limit)
		value := make(json.Object)
		value["id"] = page.id
		if !compact {value["hash"] = page.hash}
		value["title"] = page.page["title"]
		value["type"] = page.page["type"]
		value["excerpt"] = excerpt
		value["excerpted"] = partial
		append(&existing, value)
	}
	result := make(json.Object)
	result["groups"] = notes
	result["existingPages"] = existing
	return result
}

// Keep the complete choice of notes and page IDs together. Revisions, tags
// and evidence are bound locally and need not be echoed by the model.
integration_request :: proc(state: ^State, system: string, groups: []Group, pages: []Existing_Page) -> json.Object {
	input := integration_input(groups, pages)
	if fits(state, system, input) {return input}
	for limit := i64(500); ; limit /= 2 {
		input = integration_input(groups, pages, limit, true)
		if limit == 0 || len(pages) == 0 || fits(state, system, input) {return input}
	}
}
claim_object :: proc(claim: Claim, source_hash: string, body := "") -> json.Object {
	value := make(json.Object)
	value["sourceHash"] = source_hash
	value["start"] = f64(claim.start)
	value["end"] = f64(claim.end)
	value["quote"] = claim.quote
	value["claim"] = claim.claim if body == "" else body
	return value
}
rewrite_input :: proc(
	group: Group,
	claims: []Claim,
	source_hash, action: string,
	current: ^Existing_Page,
	excerpt_limit: i64 = 1500,
	compact := false,
) -> json.Object {
	evidence := make(json.Array)
	for id in group.ids {
		value := make(json.Object)
		if compact {
			value["quote"] = claims[id].quote
		} else {
			value = claim_object(claims[id], source_hash)
		}
		value["id"] = f64(id)
		append(&evidence, value)
	}
	result := make(json.Object)
	note := group_object(group)
	if compact {delete_key(&note, "tags")}
	result["note"] = note
	result["evidence"] = evidence
	result["action"] = action
	result["existingPage"] = json.Null{}
	if current != nil {
		body := current.page["body"].(string)
		excerpt, partial := prefix_units(body, excerpt_limit)
		value := make(json.Object)
		value["title"] = current.page["title"]
		value["type"] = current.page["type"]
		value["excerpt"] = excerpt
		value["excerpted"] = partial
		result["existingPage"] = value
	}
	return result
}

// A group can hold four complete quotations. If they cannot travel together,
// each request is authorised to cite only its own original IDs. Assemble the
// responses before applying the usual whole-page and portable record checks.
generate_rewrite :: proc(
	state: ^State, system: string, group: Group, claims: []Claim,
	source_hash, action: string, current: ^Existing_Page,
) -> (json.Object, string) {
	full := rewrite_input(group, claims, source_hash, action, current)
	if fits(state, system, full) {return generate_object(state, "rewrite", system, full)}
	Part :: struct {
		input: json.Object,
		ids: []int,
	}
	parts := make([dynamic]Part)
	partial := strings.concatenate({system, " This is one part of a note. Return at most two paragraphs using only this part's evidence IDs."})
	for start := 0; start < len(group.ids); {
		part: Part
		for end := len(group.ids); end > start; end -= 1 {
			batch := group
			batch.ids = group.ids[start:end]
			prompt := system if len(batch.ids) == len(group.ids) else partial
			for limit := i64(1500) if current != nil else i64(0); ; limit /= 2 {
				input := rewrite_input(batch, claims, source_hash, action, current, limit, true)
				if fits(state, prompt, input) {
					part = Part{input, batch.ids}
					break
				}
				if limit == 0 {break}
			}
			if len(part.ids) > 0 {break}
		}
		if len(part.ids) == 0 {return nil, "A complete quotation and the writing instructions exceed the context allowance. No proposal was saved."}
		append(&parts, part)
		start += len(part.ids)
	}
	if len(parts) == 1 {return generate_object(state, "rewrite", system, parts[0].input)}
	if len(parts) > MAX_CALLS - state.calls {return nil, "Writing this note exceeds the model request budget. No proposal was saved."}
	paragraphs, links := make(json.Array), make(json.Array)
	for part in parts {
		reply, error := generate_object(state, "rewrite", partial, part.input)
		if error != "" {return nil, error}
		values, ok := array(reply["paragraphs"], 2)
		if !keys(reply, {"paragraphs", "links"}) || !ok || len(values) == 0 {return nil, "Invalid partial rewrite"}
		for value in values {
			paragraph, valid := object(value)
			if !valid {return nil, "Invalid partial rewrite paragraph"}
			references, valid_ids := ids(paragraph["evidenceIds"], len(claims) - 1)
			if !valid_ids {return nil, "Invalid partial rewrite evidence IDs"}
			for id in references {
				if !has_id(part.ids, id) {return nil, "Rewrite cited evidence outside its supplied batch"}
			}
			append(&paragraphs, value)
		}
		if raw := reply["links"]; raw != nil {
			if _, null := raw.(json.Null); !null {
				items, valid := array(raw, 50)
				if !valid {return nil, "Rewritten links exceed fifty titles"}
				append(&links, ..items[:])
			}
		}
	}
	result := make(json.Object)
	result["paragraphs"], result["links"] = paragraphs, links
	return result, ""
}
same_citation_identities :: proc(before, after: json.Array) -> bool {
	if len(before) != len(after) {return false}
	identity_keys := []string{"sourceHash", "start", "end", "quote"}
	for value, index in before {
		first, first_ok := object(value)
		second, second_ok := object(after[index])
		if !first_ok || !second_ok {return false}
		for key in identity_keys {
			if key == "start" || key == "end" {
				a, a_ok := first[key].(f64)
				b, b_ok := second[key].(f64)
				if !a_ok || !b_ok || a != b {return false}
			} else {
				a, a_ok := first[key].(string)
				b, b_ok := second[key].(string)
				if !a_ok || !b_ok || a != b {return false}
			}
		}
	}
	return true
}
rewrite_page :: proc(
	response: json.Object,
	group: Group,
	claims: []Claim,
	source_hash, action: string,
	current: ^Existing_Page,
	validator: Validator,
	data: rawptr,
) -> (
	json.Object,
	string,
) {
	if !keys(
		response,
		{"paragraphs", "links"},
	) {return nil, "Rewrite returned unsupported fields or attempted to confirm relationships"}
	paragraphs, paragraphs_ok := array(response["paragraphs"], 8)
	if !paragraphs_ok ||
	   len(paragraphs) == 0 {return nil, "Rewrite must return one to eight supported paragraphs"}
	fields := make(json.Object)
	old_body := ""
	if current != nil {
		fields = json.clone_value(current.page).(json.Object)
		old_body = current.page["body"].(string)
	} else {
		fields["title"] = group.title
		fields["type"] = group.kind
		fields["tags"] = make(json.Array)
		fields["links"] = make(json.Array)
		fields["citations"] = make(json.Array)
		fields["relationships"] = make(json.Array)
	}
	citations, _ := fields["citations"].(json.Array)
	additions := make([dynamic]string)
	added := make(map[string]bool)
	for value in paragraphs {
		paragraph, paragraph_ok := object(value)
		if !paragraph_ok ||
		   !keys(
				   paragraph,
				   {"text", "evidenceIds", "operation"},
			   ) {return nil, "Rewrite paragraph fields are invalid"}
		body, body_ok := text(paragraph["text"], 2000, multiline = true)
		evidence_ids, ids_ok := ids(paragraph["evidenceIds"], len(claims) - 1)
		if !body_ok ||
		   !ids_ok {return nil, "Rewrite paragraph text or supplied evidence IDs are invalid"}
		for id in evidence_ids {if !has_id(group.ids, id) {return nil, "Rewrite cited evidence outside its note"}}
		operation := "append"
		if operation_value, present := paragraph["operation"]; present && operation_value != nil {
			if _, is_null := operation_value.(json.Null); !is_null {
				ok: bool
				operation, ok = operation_value.(string)
				if !ok {return nil, "Rewrite operation must be append or support"}
			}
		}
		if operation != "append" &&
		   operation != "support" {return nil, "Rewrite operation must be append or support"}
		contained := current != nil && strings.contains(old_body, body)
		if operation == "support" &&
		   !contained {return nil, "Support must refer to exact existing page text"}
		if !contained && !added[body] {append(&additions, body); added[body] = true}
		for id in evidence_ids {append(&citations, claim_object(claims[id], source_hash, body))}
		if len(citations) > 100 {return nil, "Compiled page exceeds 100 citations"}
	}
	if action == "contradict" &&
	   len(additions) == 0 {return nil, "A contradiction needs an explicit new explanation"}
	parts := make([dynamic]string)
	if old_body != "" {append(&parts, old_body)}
	if action == "contradict" && len(additions) > 0 {append(&parts, "## Contradictory evidence")}
	append(&parts, ..additions[:])
	fields["body"] = strings.join(parts[:], "\n\n")
	fields["citations"] = citations
	base_tags, _ := fields["tags"].(json.Array)
	tags, tags_ok := unique_strings(base_tags, group.tags, 12)
	if !tags_ok {return nil, "Compiled page exceeds twelve tags"}
	fields["tags"] = tags
	base_links, _ := fields["links"].(json.Array)
	links := make([dynamic]string)
	if value, found := response["links"]; found && value != nil {
		if _, is_null := value.(json.Null); !is_null {
			items, links_ok := array(value, 50)
			if !links_ok {return nil, "Rewritten links exceed fifty titles"}
			for item in items {link, link_ok := title(item); if !link_ok {return nil, "Rewritten link title is invalid"}; append(&links, link)}
		}
	}
	merged_links, links_ok := unique_strings(base_links, links[:], 50)
	if !links_ok {return nil, "Compiled page exceeds fifty links"}
	fields["links"] = merged_links
	canonical, error := validator(fields, data)
	if error != "" {return nil, error}
	if canonical == nil {return nil, "Compiled page validator returned no page"}
	canonical_citations, _ := canonical["citations"].(json.Array)
	if !same_citation_identities(
		citations,
		canonical_citations,
	) {return nil, "Portable page validation changed exact evidence identities; compilation stopped"}
	return canonical, ""
}

compile_plan :: proc(
	input: Input,
	options: Options,
	generator: Generator,
	selector: Selector,
	validator: Validator,
	progress: Progress,
	cancel: ^i32,
) -> (
	Plan,
	string,
) {
	if options.input_budget < 1 ||
	   options.input_budget > 32_768 ||
	   generator ==
		   nil {return {}, "Compilation requires an explicit bounded provider input allowance and generator"}
	state := State {
		options  = options,
		generate = generator,
		progress = progress,
		cancel   = cancel,
		started  = time.tick_now(),
	}
	if error := interrupted(&state); error != "" {return {}, error}
	validated, validation_error := validate_input(input, validator, options.user_data)
	if validation_error != "" {return {}, validation_error}
	state.input = validated
	extract_system, _ := instructions(validated, EXTRACT)
	// Either retry must fit the same complete chunk without dropping evidence.
	pieces, chunk_error := split_chunks(&state, extraction_reserve(extract_system))
	if chunk_error != "" {return {}, chunk_error}
	claims, extract_error := extract(&state, extract_system, pieces)
	if extract_error != "" {return {}, extract_error}
	consolidate_system, _ := instructions(validated, CONSOLIDATE)
	groups, consolidate_error := consolidate(&state, consolidate_system, claims)
	if consolidate_error != "" {return {}, consolidate_error}
	candidates, selection_error := candidate_pages(
		groups,
		validated.existing_pages,
		selector,
		options.user_data,
	)
	if selection_error != "" {return {}, selection_error}
	integrate_system, _ := instructions(validated, INTEGRATE)
	report(&state, "integrate", 1, 1)
	response, integration_error := generate_object(
		&state,
		"integrate",
		integrate_system,
		integration_request(&state, integrate_system, groups, candidates),
	)
	if integration_error != "" {return {}, integration_error}
	if !keys(response, {"decisions"}) {return {}, "Integration returned unsupported fields"}
	decisions, decisions_ok := array(response["decisions"], len(groups))
	if !decisions_ok ||
	   len(decisions) !=
		   len(groups) {return {}, "Integration must decide every consolidated note exactly once"}
	known := make(map[string]Existing_Page)
	for candidate in candidates {known[candidate.id] = candidate}
	used_groups := make(map[int]bool)
	used_targets := make(map[string]bool)
	used_titles := make(map[string]bool)
	changes := make(json.Array)
	rewrite_system, _ := instructions(validated, REWRITE)
	for value in decisions {
		decision, decision_ok := object(value)
		if !decision_ok ||
		   !keys(
				   decision,
				   {"group", "action", "pageId"},
			   ) {return {}, "Integration decision fields are invalid"}
		index, index_ok := integer(decision["group"], 0, len(groups) - 1)
		action, action_ok := decision["action"].(string)
		if !index_ok ||
		   used_groups[index] ||
		   !action_ok ||
		   (action != "new" &&
				   action != "merge" &&
				   action !=
					   "contradict") {return {}, "Integration repeated a note or selected an invalid action"}
		used_groups[index] = true
		group := groups[index]
		current: ^Existing_Page
		page: Existing_Page
		if action != "new" {
			id, id_ok := decision["pageId"].(string)
			found: bool
			page, found = known[id]
			if !id_ok ||
			   !found ||
			   used_targets[id] {return {}, "Integration selected a missing or repeated existing target"}
			used_targets[id] = true
			current = &page
		} else if id := decision["pageId"]; id != nil {
			if _, is_null := id.(json.Null);
			   !is_null {return {}, "A new note cannot select an existing target"}
		}
		report(&state, "rewrite", len(changes) + 1, len(groups))
		rewritten, rewrite_error := generate_rewrite(
			&state, rewrite_system, group, claims, validated.source_hash, action, current,
		)
		if rewrite_error != "" {return {}, rewrite_error}
		fields, page_error := rewrite_page(
			rewritten,
			group,
			claims,
			validated.source_hash,
			action,
			current,
			validator,
			options.user_data,
		)
		if page_error != "" {return {}, page_error}
		name, name_ok := title(fields["title"])
		if !name_ok {return {}, "Compiled page title is invalid"}
		key := strings.to_lower(name)
		if used_titles[key] {return {}, "Compilation proposed duplicate page titles"}
		used_titles[key] = true
		change := make(json.Object)
		change["action"] = action
		change["pageId"] = json.Null{}
		change["baseHash"] = json.Null{}
		change["page"] = fields
		if current != nil {change["pageId"] = current.id; change["baseHash"] = current.hash}
		append(&changes, change)
	}
	if error := interrupted(&state); error != "" {return {}, error}
	included := make(map[int]bool)
	for group in groups {for id in group.ids {included[id] = true}}
	coverage := make(json.Object)
	coverage["policyHash"] = validated.policy_hash
	coverage["chunks"] = f64(len(pieces))
	coverage["extracted"] = f64(len(claims))
	coverage["selected"] = f64(len(included))
	plan := Plan{changes, coverage}
	if _, error := encode_plan(plan); error != "" {return {}, error}
	return plan, ""
}
