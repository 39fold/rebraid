package research

import model "../model"
import "core:encoding/json"
import "core:strings"

// Context strings are the precise data sent to the model. Neither unsupplied
// page prose nor a different revision can establish an answer citation.
validate_answer :: proc(prepared: Prepared, raw: string) -> (Answer, string) {
	answer, error, _ := check_answer(prepared, raw)
	return answer, error
}

// A well-shaped but mismatched citation may request regeneration. This never
// accepts it as evidence; schema failures cannot request another model attempt.
check_answer :: proc(prepared: Prepared, raw: string) -> (Answer, string, bool) {
	if len(prepared.pages) == 0 ||
	   len(prepared.pages) >
		   MAX_PAGES {return {}, "Answer has no verified supplied context", false}
	if len(raw) > MAX_RESPONSE_BYTES {return {}, "Answer model response exceeds 128 KiB", false}
	value, parse_error := model.parse_json(raw)
	object, object_ok := value.(json.Object)
	if parse_error != "" ||
	   !object_ok ||
	   !model.valid_json_values(
			   value,
		   ) {return {}, "Answer model returned invalid bounded JSON", false}
	if _, paragraphs_present := object["paragraphs"]; paragraphs_present {
		if !keys(
			object,
			{"paragraphs"},
		) {return {}, "Answer model returned mixed or invalid fields", false}
		return check_paragraphs(prepared, object)
	}
	// Retain exact legacy validation for existing findings and their brief path.
	if !keys(
		object,
		{"text", "citations"},
	) {return {}, "Answer model returned invalid bounded JSON", false}
	text, text_ok := object["text"].(string)
	if !text_ok {return {}, "Answer text is missing", false}
	text = normalize(text)
	if !valid_text(
		text,
		10_000,
		multiline = true,
	) {return {}, "Answer requires 1 to 10000 valid UTF-16 units", false}
	items, items_ok := object["citations"].(json.Array)
	if !items_ok ||
	   len(items) == 0 ||
	   len(items) > 30 {return {}, "Answer requires 1 to 30 verifiable page citations", false}
	result := Answer {
		text      = text,
		citations = make([]Citation, len(items)),
	}
	needs_correction := false
	evidence_mismatch := false
	for item, index in items {
		entry, entry_ok := item.(json.Object)
		if !entry_ok ||
		   !keys(
				   entry,
				   {"pageId", "pageHash", "claim", "quote"},
			   ) {return {}, "Answer citation fields are invalid", false}
		citation := &result.citations[index]
		citation.page_id, text_ok = entry["pageId"].(string); if !text_ok {return {}, "Answer citation page identity is missing", false}
		citation.page_hash, text_ok = entry["pageHash"].(string); if !text_ok {return {}, "Answer citation page revision is missing", false}
		citation.claim, text_ok = entry["claim"].(string); if !text_ok {return {}, "Answer citation claim is missing", false}
		citation.quote, text_ok = entry["quote"].(string); if !text_ok {return {}, "Answer citation quotation is missing", false}
		citation.claim = normalize(citation.claim)
		if !valid_text(
			citation.quote,
			2000,
			multiline = true,
		) {return {}, "Answer citation quotation exceeds its bound", false}
		if !valid_text(citation.claim, 2000, multiline = true) ||
		   !strings.contains(text, citation.claim) {needs_correction = true}
		matched := false
		for page in prepared.pages {
			if page.id != citation.page_id || page.hash != citation.page_hash {continue}
			for claim in page.claims {if claim == citation.quote {matched = true; break}}
		}
		if !matched {evidence_mismatch = true}
	}
	// Inspect every citation's shape before offering one correction. Exact
	// quotation/page/revision matching remains mandatory for the regenerated reply.
	if evidence_mismatch {return {}, "Answer citation does not match an exact supplied page claim or archive passage and revision", true}
	if needs_correction {return {}, "Answer citation claim is absent from its findings or exceeds its bound", true}
	return result, "", false
}

check_paragraphs :: proc(prepared: Prepared, object: json.Object) -> (Answer, string, bool) {
	if len(prepared.references) == 0 ||
	   len(prepared.references) >
		   MAX_PAGES *
			   MAX_CLAIMS_PER_PAGE {return {}, "Answer has no verified supplied evidence references", false}
	items, valid := object["paragraphs"].(json.Array)
	if !valid ||
	   len(items) == 0 ||
	   len(items) > 30 {return {}, "Answer requires 1 to 30 supported paragraphs", false}
	paragraphs := make([]string, len(items))
	citations := make([dynamic]Citation)
	unknown := false
	reference_count := 0
	for item, index in items {
		entry, entry_ok := item.(json.Object)
		if !entry_ok ||
		   !keys(
				   entry,
				   {"text", "evidenceIds"},
			   ) {return {}, "Answer paragraph fields are invalid", false}
		text, text_ok := entry["text"].(string)
		if !text_ok {return {}, "Answer paragraph text is missing", false}
		text = normalize(text)
		if !valid_text(
			text,
			2000,
			multiline = true,
		) {return {}, "Answer paragraph requires 1 to 2000 valid UTF-16 units", false}
		paragraphs[index] = text
		ids, ids_ok := entry["evidenceIds"].(json.Array)
		if !ids_ok ||
		   len(ids) == 0 ||
		   len(ids) >
			   30 {return {}, "Answer paragraph requires supporting evidence references", false}
		reference_count += len(ids)
		if reference_count > 30 {return {}, "Answer exceeds 30 evidence references", false}
		seen := make(map[string]bool)
		for value in ids {
			id, id_ok := value.(string)
			if !id_ok ||
			   !valid_text(id, 16) ||
			   seen[id] {return {}, "Answer paragraph evidence references are invalid or repeated", false}
			seen[id] = true
			known := false
			for reference in prepared.references {
				if reference.id != id {continue}
				known = true
				matched := false
				for page in prepared.pages {
					if page.id != reference.page_id || page.hash != reference.page_hash {continue}
					for claim in page.claims {if claim == reference.quote {matched = true; break}}
				}
				if !matched {return {}, "Answer evidence reference no longer matches its supplied context", false}
				append(
					&citations,
					Citation{reference.page_id, reference.page_hash, text, reference.quote},
				)
				break
			}
			if !known {unknown = true}
		}
	}
	text := strings.join(paragraphs, "\n\n")
	if !valid_text(
		text,
		10_000,
		multiline = true,
	) {return {}, "Answer requires 1 to 10000 valid UTF-16 units", false}
	if unknown {return {}, "Answer selected an evidence reference absent from its supplied context", true}
	return Answer{text, citations[:]}, "", false
}
