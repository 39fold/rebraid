package graph_portable

import model "../model"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"
import dt "core:time/datetime"

value_digest :: proc(value: json.Value) -> bool {text, ok := value.(string); return(
		ok &&
		model.valid_digest(text) \
	)}

// Diagnostic labels come only from fixed schema paths and array indices. Never
// include titles, article text, tags, hashes or other record values in errors.
page_text_detailed :: proc(
	o: json.Object,
	key: string,
	maximum: i64,
	path: string,
	multiline := false,
) -> (
	text: string,
	ok: bool,
	error: string,
) {
	raw, typed := o[key].(string)
	if !typed {return "", false, fmt.aprintf("%s: expected Unicode text", path)}
	text, ok = field(o, key, maximum, multiline = multiline)
	if ok {return text, true, ""}
	units, valid := model.utf16_length(normalize(raw))
	if !valid {return "", false, fmt.aprintf("%s: invalid Unicode text", path)}
	if units >
	   maximum {return "", false, fmt.aprintf("%s: contains %d UTF-16 units; maximum %d", path, units, maximum)}
	if normalize(raw) == "" {return "", false, fmt.aprintf("%s: expected nonblank text", path)}
	return "", false, fmt.aprintf("%s: contains an unsupported control character", path)
}
page_title_detailed :: proc(
	o: json.Object,
	key, path: string,
) -> (
	text: string,
	ok: bool,
	error: string,
) {
	text, ok, error = page_text_detailed(o, key, 120, path)
	if !ok {return}
	if strings.contains(text, "[[") ||
	   strings.contains(
		   text,
		   "]]",
	   ) {return "", false, fmt.aprintf("%s: wiki delimiters are not permitted", path)}
	_, case_ok := title_key(text)
	if !case_ok {return "", false, fmt.aprintf("%s: unsupported Unicode title casing", path)}
	return text, true, ""
}
page_array_error :: proc(o: json.Object, key, path: string, maximum: int) -> string {
	if values, typed := o[key].(json.Array);
	   typed &&
	   len(values) >
		   maximum {return fmt.aprintf("%s: contains %d items; maximum %d", path, len(values), maximum)}
	return fmt.aprintf("%s: expected an array of at most %d items", path, maximum)
}
page_title_list_detailed :: proc(
	o: json.Object,
	key: string,
	maximum: int,
) -> (
	titles: []string,
	ok: bool,
	error: string,
) {
	items, items_ok := array(o, key, maximum, optional = true)
	if !items_ok {return nil, false, page_array_error(o, key, key, maximum)}
	result := make([dynamic]string)
	seen := make(map[string]bool)
	for item, index in items {
		entry := make(json.Object)
		entry["title"] = item
		title, title_ok, title_error := page_title_detailed(
			entry,
			"title",
			fmt.aprintf("%s[%d]", key, index),
		)
		if !title_ok {return nil, false, title_error}
		if !seen[title] {append(&result, title); seen[title] = true}
	}
	return result[:], true, ""
}

parse_page :: proc(markdown, id: string) -> (page: Page, ok: bool) {
	page, ok, _ = parse_page_detailed(markdown, id)
	return
}

parse_page_detailed :: proc(markdown, id: string) -> (page: Page, ok: bool, error: string) {
	error = "frontmatter: expected an opening --- line"
	text, _ := strings.replace_all(markdown, "\r\n", "\n")
	text, _ = strings.replace_all(text, "\r", "\n")
	if !strings.has_prefix(text, "---\n") {return}
	close := strings.index(text[4:], "\n---\n")
	if close < 0 {error = "frontmatter: expected a closing --- line"; return}
	frontmatter := text[4:4 + close]
	rest := text[4 + close + 5:]
	start := len(rest)
	for r, i in rest {if !model.js_whitespace(r) {start = i; break}}
	rest = rest[start:]
	heading_end := strings.index(rest, "\n")
	if !strings.has_prefix(rest, "# ") ||
	   heading_end <= 2 ||
	   heading_end + 1 >= len(rest) ||
	   rest[heading_end + 1] !=
		   '\n' {error = "heading: expected a # title line followed by a blank line"; return}
	o := make(json.Object)
	lines := strings.split(frontmatter, "\n")
	for line, index in lines {
		separator := strings.index(line, ": ")
		if separator <
		   1 {error = fmt.aprintf("frontmatter line %d: expected JSON-valued metadata", index + 2); return}
		key := line[:separator]
		if _, exists := o[key];
		   exists {error = fmt.aprintf("frontmatter line %d: duplicate metadata key", index + 2); return}
		value, json_error := model.parse_json(line[separator + 2:])
		if json_error != "" ||
		   !model.valid_json_values(
				   value,
			   ) {error = fmt.aprintf("frontmatter line %d: invalid bounded JSON metadata", index + 2); return}
		o[key] = value
	}
	o["body"] = rest[heading_end + 2:]
	title, title_ok, title_error := page_title_detailed(o, "title", "title")
	if !title_ok {error = title_error; return}
	body, body_ok, body_error := page_text_detailed(o, "body", 20_000, "body", multiline = true)
	if !body_ok {error = body_error; return}
	kind, kind_ok := o["type"].(string)
	if !kind_ok ||
	   !model.valid_node_type(kind) {error = "type: expected concept, entity or synthesis"; return}
	_, tags_ok, tags_error := page_title_list_detailed(o, "tags", 12)
	if !tags_ok {error = tags_error; return}
	links, links_ok, links_error := page_title_list_detailed(o, "links", 50)
	if !links_ok {error = links_error; return}
	key, _ := title_key(title)
	filtered := make([dynamic]string)
	for link in links {link_key, _ := title_key(link); if link_key != key {append(&filtered, link)}}
	page.fields = o
	page.links = filtered[:]
	page.node = {
		id    = id,
		title = title,
		kind  = kind,
		body  = body,
		hash  = digest(markdown),
	}
	citations, citations_ok := array(o, "citations", 100, optional = true)
	if !citations_ok {error = page_array_error(o, "citations", "citations", 100); return}
	page.node.citations = make([]model.Citation, len(citations))
	for value, i in citations {
		citation, object_ok := value.(json.Object)
		path := fmt.aprintf("citations[%d]", i)
		if !object_ok {error = fmt.aprintf("%s: expected an object", path); return}
		hash, hash_ok := citation["sourceHash"].(string)
		if !hash_ok ||
		   !model.valid_digest(
				   hash,
			   ) {error = fmt.aprintf("%s.sourceHash: expected a SHA-256 digest", path); return}
		start, start_ok := integer(citation, "start", 0, model.MAX_SAFE_INTEGER)
		if !start_ok {error = fmt.aprintf("%s.start: expected a nonnegative safe UTF-16 integer offset", path); return}
		end, end_ok := integer(citation, "end", start + 1, model.MAX_SAFE_INTEGER)
		if !end_ok {error = fmt.aprintf("%s.end: expected a safe UTF-16 integer offset after start", path); return}
		quote, quote_ok, quote_error := page_text_detailed(
			citation,
			"quote",
			4000,
			fmt.aprintf("%s.quote", path),
			multiline = true,
		)
		if !quote_ok {error = quote_error; return}
		claim, claim_ok, claim_error := page_text_detailed(
			citation,
			"claim",
			4000,
			fmt.aprintf("%s.claim", path),
			multiline = true,
		)
		if !claim_ok {error = claim_error; return}
		if !strings.contains(
			body,
			claim,
		) {error = fmt.aprintf("%s.claim: must occur verbatim in body", path); return}
		page.node.citations[i] = {
			source_hash = hash,
			start       = start,
			end         = end,
			quote       = quote,
			claim       = claim,
		}
	}
	relationships, relationships_ok := array(o, "relationships", 50, optional = true)
	if !relationships_ok {error = page_array_error(o, "relationships", "relationships", 50); return}
	for value, index in relationships {
		r, object_ok := value.(json.Object)
		path := fmt.aprintf("relationships[%d]", index)
		if !object_ok {error = fmt.aprintf("%s: expected an object", path); return}
		target, target_ok, target_error := page_title_detailed(
			r,
			"target",
			fmt.aprintf("%s.target", path),
		)
		if !target_ok {error = target_error; return}
		linked := false
		for link in page.links {if link == target {linked = true}}
		if !linked {error = fmt.aprintf("%s.target: must exactly match an entry in links; self-links are removed", path); return}
		relation_kind, relation_kind_ok := r["type"].(string)
		if !relation_kind_ok ||
		   relation_kind == "wiki_link" ||
		   !model.valid_edge_type(
				   relation_kind,
			   ) {error = fmt.aprintf("%s.type: expected a supported typed relationship", path); return}
		_, explanation_ok, explanation_error := page_text_detailed(
			r,
			"explanation",
			2000,
			fmt.aprintf("%s.explanation", path),
			multiline = true,
		)
		if !explanation_ok {error = explanation_error; return}
		_, significance_ok, significance_error := page_text_detailed(
			r,
			"significance",
			2000,
			fmt.aprintf("%s.significance", path),
			multiline = true,
		)
		if !significance_ok {error = significance_error; return}
		confirmed, confirmed_ok, confirmed_error := page_text_detailed(
			r,
			"confirmedAt",
			40,
			fmt.aprintf("%s.confirmedAt", path),
		)
		if !confirmed_ok {error = confirmed_error; return}
		if !page_timestamp(
			confirmed,
		) {error = fmt.aprintf("%s.confirmedAt: expected a valid RFC3339 timestamp", path); return}
		hashes, hashes_ok := array(r, "pageHashes", 4)
		if !hashes_ok {error = page_array_error(r, "pageHashes", fmt.aprintf("%s.pageHashes", path), 4); return}
		if len(hashes) <
		   2 {error = fmt.aprintf("%s.pageHashes: contains %d items; expected 2 to 4 page revision digests", path, len(hashes)); return}
		for hash, i in hashes {if !value_digest(hash) {error = fmt.aprintf("%s.pageHashes[%d]: expected a SHA-256 digest", path, i); return}}
		if v, exists := r["confirmedBodyHash"];
		   exists &&
		   !value_digest(
				   v,
			   ) {error = fmt.aprintf("%s.confirmedBodyHash: expected a SHA-256 digest", path); return}
	}
	if value, present := o["legacy"]; present {
		legacy, legacy_ok := value.(json.Object)
		if !legacy_ok {error = "legacy: expected an object"; return}
		if !value_digest(
			legacy["originalHash"],
		) {error = "legacy.originalHash: expected a SHA-256 digest"; return}
		if !value_digest(
			legacy["bodyHash"],
		) {error = "legacy.bodyHash: expected a SHA-256 digest"; return}
		references, references_ok := array(legacy, "references", 100)
		if !references_ok {error = page_array_error(legacy, "references", "legacy.references", 100); return}
		for reference, index in references {
			r, reference_ok := reference.(json.Object)
			if !reference_ok {error = fmt.aprintf("legacy.references[%d]: expected an object", index); return}
			if !value_digest(
				r["sourceHash"],
			) {error = fmt.aprintf("legacy.references[%d].sourceHash: expected a SHA-256 digest", index); return}
			if !value_digest(
				r["originalHash"],
			) {error = fmt.aprintf("legacy.references[%d].originalHash: expected a SHA-256 digest", index); return}
		}
		page.legacy_hash = legacy["originalHash"].(string)
		page.legacy_body = legacy["bodyHash"].(string)
	}
	if _, present := o["revisions"]; present {
		revisions, revisions_ok := array(o, "revisions", 30)
		if !revisions_ok {error = page_array_error(o, "revisions", "revisions", 30); return}
		for value, index in revisions {
			r, revision_ok := value.(json.Object)
			if !revision_ok {error = fmt.aprintf("revisions[%d]: expected an object", index); return}
			revision_id, id_ok := r["id"].(string)
			if !id_ok ||
			   !uuid(
					   revision_id,
				   ) {error = fmt.aprintf("revisions[%d].id: expected a lowercase UUID", index); return}
			if !value_digest(
				r["hash"],
			) {error = fmt.aprintf("revisions[%d].hash: expected a SHA-256 digest", index); return}
		}
	}
	return page, true, ""
}

// Page metadata retains predecessor RFC3339/Nano offsets and precision. Durable
// operation times continue to use the stricter canonical UTC validator below.
page_timestamp :: proc(value: string) -> bool {return iso_timestamp(value) || go_rfc3339(value)}

// Sourcegrove writes canonical UTC ISO timestamps. Broader implementation-
// dependent Date.parse spellings are refused by this bounded native reader.
iso_timestamp :: proc(value: string) -> bool {
	if len(value) != 20 && len(value) != 24 {return false}
	if value[4] != '-' ||
	   value[7] != '-' ||
	   value[10] != 'T' ||
	   value[13] != ':' ||
	   value[16] != ':' ||
	   value[len(value) - 1] != 'Z' {return false}
	if len(value) == 24 && value[19] != '.' {return false}
	for c, i in transmute([]u8)value {
		if i == 4 ||
		   i == 7 ||
		   i == 10 ||
		   i == 13 ||
		   i == 16 ||
		   i == len(value) - 1 ||
		   len(value) == 24 && i == 19 {continue}
		if c < '0' || c > '9' {return false}
	}
	components, offset, leap, consumed := time.iso8601_to_components(value)
	if consumed != len(value) || offset != 0 || leap {return false}
	_, error := dt.components_to_datetime(
		components.year,
		components.month,
		components.day,
		components.hour,
		components.minute,
		components.second,
		components.nano,
	)
	return error == nil
}
