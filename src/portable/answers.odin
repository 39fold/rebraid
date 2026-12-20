package graph_portable

import model "../model"
import "core:encoding/json"
import "core:strings"

answer_validate :: proc(record: json.Object, endpoint_valid: proc(_: string) -> bool) -> string {
	if error := review_keys(
		record,
		"formatVersion|id|taskId|vaultId|createdAt|question|text|citations|limits|openQuestions|model|endpoint|modelDigest|context|retrieval|policyHash|researchRevision|briefEligible|requestHash|resultHash",
		"saved answer",
	); error != "" {return error}
	if _, ok := integer(record, "formatVersion", 1, 1);
	   !ok {return "Unsupported saved answer format"}
	for key in ([]string{"id", "taskId", "vaultId"}) {
		if value, ok := record[key].(string);
		   !ok || !uuid(value) {return "Saved answer has an invalid identity"}
	}
	for key in ([]string{"modelDigest", "policyHash", "researchRevision", "requestHash", "resultHash"}) {
		if !value_digest(record[key]) {return "Saved answer has an invalid provenance digest"}
	}
	stamp, stamp_ok := record["createdAt"].(string)
	if !stamp_ok || !iso_timestamp(stamp) {return "Saved answer has an invalid creation time"}
	for key, index in ([]string{"question", "text", "limits", "openQuestions", "model"}) {
		bounds := [5]i64{1000, 10_000, 2000, 2000, 160}
		if _, ok := field(
			record,
			key,
			bounds[index],
			multiline = key != "question" && key != "model",
		); !ok {return "Saved answer contains invalid or oversized text"}
	}
	endpoint, endpoint_ok := record["endpoint"].(string)
	if !endpoint_ok {return "Saved answer lacks a provider origin"}
	if !endpoint_valid(endpoint) {return "Saved answer provider origin is unsupported"}
	if _, ok := integer(record, "context", 4096, 32768);
	   !ok {return "Saved answer context is invalid"}
	if _, ok := review_enum(record, "retrieval", "keyword|hybrid");
	   !ok {return "Saved answer retrieval mode is invalid"}
	eligible, eligible_ok := record["briefEligible"].(bool)
	values, values_ok := array(record, "citations", 30)
	if !eligible_ok ||
	   !values_ok ||
	   len(values) == 0 {return "Saved answer requires 1 to 30 citation records"}
	for value in values {
		citation, ok := value.(json.Object)
		if !ok {return "Saved answer citation must be an object"}
		if error := review_keys(
			citation,
			"pageId|pageHash|pageTitle|claim|quote|legacyArchiveOnly|sourceCitations",
			"saved answer citation",
		); error != "" {return error}
		id, id_ok := citation["pageId"].(string)
		if !id_ok ||
		   !uuid(id) ||
		   !value_digest(
				   citation["pageHash"],
			   ) {return "Saved answer citation has an invalid page revision"}
		for key in ([]string{"pageTitle", "claim", "quote"}) {
			if _, text_ok := field(
				citation,
				key,
				120 if key == "pageTitle" else 2000,
				multiline = key != "pageTitle",
			); !text_ok {return "Saved answer citation text is invalid"}
		}
		if !strings.contains(
			record["text"].(string),
			citation["claim"].(string),
		) {return "Saved answer citation claim is absent from its findings"}
		legacy, legacy_ok := citation["legacyArchiveOnly"].(bool)
		primary, primary_ok := array(citation, "sourceCitations", 100)
		if !legacy_ok ||
		   !primary_ok ||
		   legacy && len(primary) != 0 ||
		   eligible &&
			   (legacy ||
					   len(primary) ==
						   0) {return "Saved answer primary provenance is inconsistent"}
		for proof in primary {
			source, source_ok := proof.(json.Object)
			if !source_ok {return "Saved answer primary citation must be an object"}
			if error := review_keys(
				source,
				"sourceHash|start|end|quote|claim",
				"saved primary citation",
			); error != "" {return error}
			start, start_ok := integer(source, "start", 0, model.MAX_SAFE_INTEGER)
			end, end_ok := integer(source, "end", start + 1, model.MAX_SAFE_INTEGER)
			quote, quote_ok := field(source, "quote", 4000, multiline = true)
			claim, claim_ok := field(source, "claim", 4000, multiline = true)
			units, unicode_ok := model.utf16_length(quote)
			if !value_digest(source["sourceHash"]) ||
			   !start_ok ||
			   !end_ok ||
			   !quote_ok ||
			   !claim_ok ||
			   !unicode_ok ||
			   units != end - start ||
			   claim !=
				   citation["quote"].(string) {return "Saved primary citation has invalid UTF-16 offsets or claim identity"}
		}
	}
	raw, error := review_encode(record)
	if error != "" ||
	   len(raw) > WRITER_RECORD_BYTES {return "Saved answer exceeds its 1 MiB record bound"}
	return ""
}
