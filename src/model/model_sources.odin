package graph_model

import "core:crypto/sha2"
import "core:encoding/json"
import "core:math"

MAX_SOURCE_BYTES :: 20 << 20
MAX_SAFE_INTEGER :: i64(9_007_199_254_740_991)

source_digest_matches :: proc(text, expected: string) -> bool {
	if !valid_digest(expected) {return false}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)text)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	encoded: [64]u8
	alphabet := "0123456789abcdef"
	for byte, i in digest {encoded[2 * i] = alphabet[int(byte >> 4)]; encoded[2 * i + 1] = alphabet[int(byte & 15)]}
	return string(encoded[:]) == expected
}

fill_sources :: proc(object: json.Object, snapshot: ^Snapshot) -> string {
	value, found := object["sources"]
	if !found {return ""}
	sources, ok := value.(json.Array)
	if !ok ||
	   len(sources) > MAX_SOURCES {return "Snapshot sources must contain at most 1,000 records"}
	snapshot.sources = make([]Source, len(sources))
	seen := make(map[string]bool)
	defer delete(seen)
	for item, i in sources {
		source, source_ok := item.(json.Object)
		if !source_ok {return "Every source must be an object"}
		hash, hash_ok := text_field(source, "hash", 64)
		title, title_ok := text_field(source, "title", 500)
		text, text_ok := source["text"].(string)
		// Preserve canonical source text, including CRLF, BOM and page separators.
		if !hash_ok ||
		   !valid_digest(hash) ||
		   seen[hash] ||
		   !title_ok ||
		   !text_ok ||
		   len(text) > MAX_SOURCE_BYTES {return "Source identity, title or text is invalid"}
		if !source_digest_matches(
			text,
			hash,
		) {return "Embedded source hash does not match its full text"}
		seen[hash] = true
		snapshot.sources[i] = {
			hash  = hash,
			title = title,
			text  = text,
		}
		if verification, has_verification := source["extractionVerified"]; has_verification {
			verified, valid := verification.(bool)
			if !valid {return "Source extractionVerified must be a boolean when recorded"}
			snapshot.sources[i].extraction_verified = verified
		}
	}
	return ""
}

json_offset :: proc(value: json.Value) -> (offset: i64, valid: bool) {
	number, ok := value.(f64)
	if !ok ||
	   math.is_nan(number) ||
	   math.is_inf(number) ||
	   number < 0 ||
	   number > f64(MAX_SAFE_INTEGER) ||
	   math.floor(number) != number {return 0, false}
	return i64(number), true
}

fill_citation_offsets :: proc(object: json.Object, citation: ^Citation) -> string {
	start_value, has_start := object["start"]
	end_value, has_end := object["end"]
	if has_start != has_end {return "Exact citations require both start and end offsets"}
	if !has_start {return ""}
	start, start_ok := json_offset(start_value)
	end, end_ok := json_offset(end_value)
	if !start_ok ||
	   !end_ok ||
	   end <= start {return "Citation offsets must be bounded nonnegative UTF-16 integers"}
	citation.start = start
	citation.end = end
	return ""
}

fill_node_provenance :: proc(object: json.Object, node: ^Node) -> string {
	if value, found := object["hash"]; found {
		hash, ok := value.(string)
		if !ok || !valid_digest(hash) {return "Page revision hash is invalid"}
		node.hash = hash
	}
	if value, found := object["archiveReferences"]; found {
		references, ok := value.(json.Array)
		if !ok ||
		   len(references) >
			   100 {return "Archive references must be an array of at most 100 records"}
		node.archive_references = make([]Archive_Reference, len(references))
		for item, i in references {
			reference, reference_ok := item.(json.Object)
			if !reference_ok {return "Archive reference must be an object"}
			title, title_ok := text_field(reference, "sourceTitle", 500)
			hash, hash_ok := text_field(reference, "sourceHash", 64)
			original, original_ok := text_field(reference, "originalHash", 64)
			if !title_ok ||
			   !hash_ok ||
			   !valid_digest(hash) ||
			   !original_ok ||
			   !valid_digest(original) {return "Archive reference provenance is invalid"}
			node.archive_references[i] = {
				source_title  = title,
				source_hash   = hash,
				original_hash = original,
			}
		}
	}
	return ""
}

utf16_byte_offset :: proc(text: string, wanted: i64) -> (offset: int, valid: bool) {
	if wanted < 0 {return 0, false}
	units: i64
	for r, index in text {
		if units == wanted {return index, true}
		units += 2 if r > 0xffff else 1
		if units > wanted {return 0, false}
	}
	return len(text), units == wanted
}

validate_evidence :: proc(snapshot: ^Snapshot) -> string {
	sources := make(map[string]Source)
	defer delete(sources)
	for source in snapshot.sources {sources[source.hash] = source}
	for node in snapshot.nodes {
		for citation in node.citations {
			if citation.start == nil {continue}
			source, found := sources[citation.source_hash]
			if !found {return "Exact citation source text is not embedded"}
			start, start_ok := utf16_byte_offset(source.text, citation.start.(i64))
			end, end_ok := utf16_byte_offset(source.text, citation.end.(i64))
			if !start_ok ||
			   !end_ok ||
			   source.text[start:end] !=
				   citation.quote {return "Citation offsets or quotation do not match the embedded source"}
		}
		for reference in node.archive_references {
			if _, found := sources[reference.source_hash];
			   !found {return "Archive reference source text is not embedded"}
		}
	}
	return ""
}
