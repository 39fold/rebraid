package research

import model "../model"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:strings"

MAX_PAGES :: 8
MAX_CLAIMS_PER_PAGE :: 8
MAX_RESPONSE_BYTES :: 128 << 10

// Input strings are borrowed. Prepared data, parsed responses and encoded output
// use context.allocator. Keep one caller-owned arena alive through validation and
// serialisation; this package never opens a vault or contacts a model server.
Page :: struct {
	id, hash, title, body: string,
	claims:                []string,
	legacy_archive_only:   bool `json:"legacyArchiveOnly"`,
}
Input :: struct {
	question:    string,
	policy_body: string `json:"policyBody"`,
	policy_hash: string `json:"policyHash"`,
	pages:       []Page,
}
Options :: struct {
	input_budget: int,
}
Context_Page :: struct {
	id, hash, title:     string,
	claims:              []string,
	legacy_archive_only: bool `json:"legacyArchiveOnly"`,
}
Evidence_Reference :: struct {
	id, page_id, page_hash, quote: string,
}
Context_Evidence :: struct {
	id, title, text:     string,
	legacy_archive_only: bool `json:"legacyArchiveOnly"`,
}
Prepared :: struct {
	question, system, input_json: string,
	pages:                        []Context_Page,
	references:                   []Evidence_Reference,
	// Set only when no evidence fits: the smallest eligible single-claim
	// request, including the complete system and JSON-encoded policy/question.
	minimum_input_bytes:          int,
}
Citation :: struct {
	page_id:      string `json:"pageId"`,
	page_hash:    string `json:"pageHash"`,
	claim, quote: string,
}
Answer :: struct {
	text:      string,
	citations: []Citation,
}

digest_text :: proc(raw: string) -> string {
	state: sha2.Context_256
	sha2.init_256(&state)
	sha2.update(&state, transmute([]u8)raw)
	bytes: [32]u8
	sha2.final(&state, bytes[:])
	hex := make([]u8, 64)
	alphabet := "0123456789abcdef"
	for value, index in bytes {hex[index * 2] = alphabet[value >> 4]; hex[index * 2 + 1] = alphabet[value & 15]}
	return string(hex)
}
normalize :: proc(raw: string) -> string {
	text, _ := strings.replace_all(raw, "\r\n", "\n")
	text, _ = strings.replace_all(text, "\r", "\n")
	start, end := len(text), 0
	for r, offset in text {
		width := 1 if r < 0x80 else 2 if r < 0x800 else 3 if r < 0x10000 else 4
		if !model.js_whitespace(r) {start = min(start, offset); end = offset + width}
	}
	return "" if start > end else text[start:end]
}
valid_text :: proc(raw: string, maximum: i64, multiline := false) -> bool {
	object := make(json.Object)
	object["value"] = raw
	_, ok := model.text_field(object, "value", maximum, multiline = multiline)
	return ok
}
normalize_question :: proc(raw: string) -> (string, string) {
	if _, valid := model.utf16_length(raw); !valid {return "", "Question contains invalid Unicode"}
	question := normalize(raw)
	if len(question) > 4096 || !valid_text(question, 1000) {
		return "",
			"Question must contain 1 to 1000 valid UTF-16 units and at most 4096 UTF-8 bytes, without control characters"
	}
	return question, ""
}
keys :: proc(object: json.Object, names: []string) -> bool {
	for key in object {
		found := false
		for name in names {if key == name {found = true; break}}
		if !found {return false}
	}
	return true
}
encode :: proc(value: any) -> (string, string) {
	raw, error := json.marshal(value, {sort_maps_by_key = true})
	if error != nil {return "", "Cannot encode bounded answer data"}
	return string(raw), ""
}
decode_input :: proc(raw: string) -> (Input, string) {
	value, error := model.parse_json(raw)
	object, ok := value.(json.Object)
	if error != "" ||
	   !ok ||
	   !model.valid_json_values(value) ||
	   !keys(object, {"question", "policyBody", "policyHash", "pages"}) {
		return {}, "Answer input must be bounded valid Unicode JSON"
	}
	result: Input
	result.question, ok = object["question"].(string); if !ok {return {}, "Answer question is missing"}
	result.policy_body, ok = object["policyBody"].(string); if !ok {return {}, "Answer policy is missing"}
	result.policy_hash, ok = object["policyHash"].(string); if !ok {return {}, "Answer policy identity is missing"}
	pages, pages_ok := object["pages"].(json.Array)
	if !pages_ok ||
	   len(pages) > MAX_PAGES {return {}, "Answer context supports at most eight reviewed pages"}
	result.pages = make([]Page, len(pages))
	for item, index in pages {
		entry, entry_ok := item.(json.Object)
		if !entry_ok ||
		   !keys(
				   entry,
				   {"id", "hash", "title", "body", "claims", "legacyArchiveOnly"},
			   ) {return {}, "Answer page fields are invalid"}
		page := &result.pages[index]
		page.id, ok = entry["id"].(string); if !ok {return {}, "Answer page identity is missing"}
		page.hash, ok = entry["hash"].(string); if !ok {return {}, "Answer page revision is missing"}
		page.title, ok = entry["title"].(string); if !ok {return {}, "Answer page title is missing"}
		page.body, ok = entry["body"].(string); if !ok {return {}, "Answer page body is missing"}
		page.legacy_archive_only, ok = entry["legacyArchiveOnly"].(bool); if !ok {return {}, "Answer page provenance must be explicit"}
		claims, claims_ok := entry["claims"].(json.Array)
		if !claims_ok ||
		   len(claims) > 100 {return {}, "Answer page claims exceed their portable bound"}
		page.claims = make([]string, len(claims))
		for claim, position in claims {
			page.claims[position], ok = claim.(string)
			if !ok {return {}, "Answer page claim must be text"}
		}
	}
	return result, ""
}
encode_answer :: proc(answer: Answer) -> (string, string) {return encode(answer)}
