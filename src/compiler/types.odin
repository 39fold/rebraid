package compiler

import model "../model"
import "base:intrinsics"
import "core:encoding/json"
import "core:math"
import "core:strings"
import "core:time"

MAX_CHUNK_UNITS :: 12_000
MAX_CLAIMS :: 256
MAX_CALLS :: model.MAX_COMPILATION_CALLS
MAX_RESPONSE_BYTES :: 128 << 10
MAX_PLAN_BYTES :: 1 << 20
MAX_DURATION :: 10 * time.Minute

// Input, options and callbacks are borrowed. Run the complete pipeline in one
// caller-owned arena, and retain that arena through encoding/validating the plan.
// Neither this package nor its callbacks may open a vault or publish any data.
Existing_Page :: struct {
	id, hash: string,
	page:     json.Object,
}
Input :: struct {
	source_hash:          string `json:"sourceHash"`,
	source_title:         string `json:"sourceTitle"`,
	source_text:          string `json:"sourceText"`,
	policy_body:          string `json:"policyBody"`,
	policy_hash:          string `json:"policyHash"`,
	source_metadata_hash: string `json:"sourceMetadataHash"`,
	extraction_verified:  bool `json:"extractionVerified"`,
	existing_pages:       []Existing_Page `json:"existingPages"`,
}
Options :: struct {
	input_budget: int,
	user_data:    rawptr,
	rolling_gaps: []Rolling_Gap,
}
// Verified UTF-16 ranges occupied solely by a rolling caption's redisplay.
Rolling_Gap :: struct {
	start, end: i64,
}
Plan :: struct {
	changes:     json.Array,
	compilation: json.Object,
}
Generator :: proc(role, system, input_json: string, cancel: ^i32, data: rawptr) -> (string, string)
Selector :: proc(
	titles: []string,
	pages: []Existing_Page,
	data: rawptr,
) -> (
	[]Existing_Page,
	string,
)
Validator :: proc(fields: json.Object, data: rawptr) -> (json.Object, string)
Progress :: proc(role: string, current, total: int, data: rawptr)

Claim :: struct {
	claim, quote: string,
	start, end:   i64,
}
Group :: struct {
	title, kind: string,
	tags:        []string,
	ids:         []int,
}
Chunk :: struct {
	start, end: i64,
	text:       string,
	passages:   []Chunk,
}
State :: struct {
	input:    Input,
	options:  Options,
	generate: Generator,
	progress: Progress,
	cancel:   ^i32,
	started:  time.Tick,
	calls:    int,
}

interrupted :: proc(state: ^State) -> string {
	if state.cancel != nil &&
	   intrinsics.atomic_load_explicit(state.cancel, .Relaxed) !=
		   0 {return "Compilation cancelled; no review was saved"}
	if time.tick_since(state.started) >=
	   MAX_DURATION {return "Compilation reached its ten-minute limit; no review was saved"}
	return ""
}
report :: proc(state: ^State, role: string, current, total: int) {
	if state.progress != nil {state.progress(role, current, total, state.options.user_data)}
}
encode :: proc(value: json.Value) -> (string, string) {
	bytes, error := json.marshal(value, {sort_maps_by_key = true})
	if error != nil {return "", "Cannot encode bounded compilation data"}
	return string(bytes), ""
}
fits :: proc(state: ^State, system: string, value: json.Value) -> bool {
	encoded, error := encode(value)
	defer delete(encoded)
	return error == "" && len(system) + len(encoded) <= state.options.input_budget
}
generate_object :: proc(
	state: ^State,
	role, system: string,
	value: json.Value,
) -> (
	json.Object,
	string,
) {
	if error := interrupted(state); error != "" {return nil, error}
	if state.calls >=
	   MAX_CALLS {return nil, "Compilation requires more than 128 model requests; no review was saved"}
	encoded, encoding_error := encode(value)
	if encoding_error != "" {return nil, encoding_error}
	if len(system) + len(encoded) >
	   state.options.input_budget {return nil, "Compilation evidence exceeds the selected conservative context allowance"}
	state.calls += 1
	raw, request_error := state.generate(
		role,
		system,
		encoded,
		state.cancel,
		state.options.user_data,
	)
	if request_error != "" {return nil, request_error}
	if error := interrupted(state); error != "" {return nil, error}
	if len(raw) > MAX_RESPONSE_BYTES {return nil, "Compilation model response exceeds 128 KiB"}
	parsed, parse_error := model.parse_json(raw)
	if parse_error != "" ||
	   !model.valid_json_values(
			   parsed,
		   ) {return nil, "Compilation model returned invalid bounded Unicode JSON"}
	object, ok := parsed.(json.Object)
	if !ok {return nil, "Compilation model response must be a JSON object"}
	return object, ""
}
object :: proc(value: json.Value) -> (json.Object, bool) {result, ok := value.(json.Object)
	return result, ok}
array :: proc(
	value: json.Value,
	maximum: int,
) -> (
	json.Array,
	bool,
) {result, ok := value.(json.Array); return result, ok && len(result) <= maximum}
integer :: proc(value: json.Value, minimum, maximum: int) -> (int, bool) {
	n, ok := value.(f64)
	if !ok ||
	   math.is_inf(n) ||
	   math.is_nan(n) ||
	   n < f64(minimum) ||
	   n > f64(maximum) ||
	   math.floor(n) != n {return 0, false}
	return int(n), true
}
keys :: proc(object: json.Object, names: []string) -> bool {
	for key in object {
		found := false
		for name in names {if key == name {found = true; break}}
		if !found {return false}
	}
	return true
}
normalize :: proc(raw: string) -> string {
	text, _ := strings.replace_all(raw, "\r\n", "\n")
	text, _ = strings.replace_all(text, "\r", "\n")
	start, end := len(text), 0
	for r, offset in text {
		width := 1 if r < 0x80 else 2 if r < 0x800 else 3 if r < 0x10000 else 4
		if !model.js_whitespace(r) {start = min(start, offset); end = offset + width}
	}
	if start > end {return ""}
	return text[start:end]
}
text :: proc(value: json.Value, maximum: i64, multiline := false) -> (string, bool) {
	raw, ok := value.(string)
	if !ok {return "", false}
	clean := normalize(raw)
	units, valid := model.utf16_length(clean)
	if !valid || units < 1 || units > maximum {return "", false}
	for r in clean {
		if (r < 32 || r == 127) && !(multiline && (r == '\t' || r == '\n')) {return "", false}
	}
	return clean, true
}
title :: proc(value: json.Value) -> (string, bool) {
	name, ok := text(value, 120)
	return name, ok && !strings.contains(name, "[[") && !strings.contains(name, "]]")
}
uuid :: proc(value: string) -> bool {
	if len(value) != 36 {return false}
	for c, index in value {
		if index == 8 ||
		   index == 13 ||
		   index == 18 ||
		   index ==
			   23 {if c != '-' {return false}} else if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {return false}
	}
	return true
}
json_strings :: proc(values: []string) -> json.Array {
	result := make(json.Array)
	for value in values {append(&result, value)}
	return result
}
unique_strings :: proc(base: json.Array, additions: []string, maximum: int) -> (json.Array, bool) {
	result := make(json.Array)
	seen := make(map[string]bool)
	for value in base {
		name, ok := value.(string)
		if !ok {return nil, false}
		if !seen[name] {append(&result, name); seen[name] = true}
	}
	for name in additions {if !seen[name] {append(&result, name); seen[name] = true}}
	return result, len(result) <= maximum
}
ids :: proc(value: json.Value, maximum: int) -> ([]int, bool) {
	items, ok := array(value, 4)
	if !ok || len(items) == 0 {return nil, false}
	result := make([dynamic]int)
	seen := make(map[int]bool)
	for item in items {
		id, valid := integer(item, 0, maximum)
		if !valid {return nil, false}
		if !seen[id] {append(&result, id); seen[id] = true}
	}
	return result[:], true
}
has_id :: proc(values: []int, wanted: int) -> bool {for value in values {if value ==
		   wanted {return true}}
	return false}

decode_input :: proc(raw: string) -> (Input, string) {
	value, error := model.parse_json(raw)
	if error != "" ||
	   !model.valid_json_values(
			   value,
		   ) {return {}, "Compilation input must be bounded valid Unicode JSON"}
	input, ok := value.(json.Object)
	if !ok ||
	   !keys(
			   input,
			   {
				   "sourceHash",
				   "sourceTitle",
				   "sourceText",
				   "policyBody",
				   "policyHash",
				   "sourceMetadataHash",
				   "extractionVerified",
				   "existingPages",
			   },
		   ) {return {}, "Compilation input fields are invalid"}
	result: Input
	result.source_hash, ok = input["sourceHash"].(string); if !ok {return {}, "Compilation source identity is missing"}
	result.source_title, ok = input["sourceTitle"].(string); if !ok {return {}, "Compilation source title is missing"}
	result.source_text, ok = input["sourceText"].(string); if !ok {return {}, "Compilation source text is missing"}
	result.policy_body, ok = input["policyBody"].(string); if !ok {return {}, "Compilation policy body is missing"}
	result.policy_hash, ok = input["policyHash"].(string); if !ok {return {}, "Compilation policy identity is missing"}
	result.source_metadata_hash, ok = input["sourceMetadataHash"].(string); if !ok {return {}, "Compilation source metadata identity is missing"}
	result.extraction_verified, ok = input["extractionVerified"].(bool); if !ok {return {}, "Compilation extraction provenance must be explicit"}
	pages, pages_ok := array(input["existingPages"], 500)
	if !pages_ok {return {}, "Compilation supports at most 500 published pages"}
	result.existing_pages = make([]Existing_Page, len(pages))
	for item, index in pages {
		entry, entry_ok := object(item)
		if !entry_ok ||
		   !keys(
				   entry,
				   {"id", "hash", "page"},
			   ) {return {}, "Compilation published-page snapshot is invalid"}
		id, id_ok := entry["id"].(string)
		hash, hash_ok := entry["hash"].(string)
		page, page_ok := object(entry["page"])
		if !id_ok ||
		   !hash_ok ||
		   !page_ok {return {}, "Compilation published-page fields are missing"}
		result.existing_pages[index] = {id, hash, page}
	}
	return result, ""
}
encode_plan :: proc(plan: Plan) -> (string, string) {
	o := make(json.Object)
	o["changes"] = plan.changes
	o["compilation"] = plan.compilation
	raw, error := encode(o)
	if error != "" {return "", error}
	if len(raw) > MAX_PLAN_BYTES {return "", "Compiled review exceeds its 1 MiB portable bound"}
	return raw, ""
}
