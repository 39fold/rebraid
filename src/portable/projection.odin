package graph_portable

import model "../model"
import "core:encoding/json"

review_relationship_same :: proc(original: Page, current: json.Value) -> bool {
	old, _ := array(original.fields, "relationships", 50, optional = true)
	encoded, _ := review_encode(current)
	for value in old {previous, _ := review_encode(value); if encoded == previous {return true}}
	return false
}
review_matches_revision :: proc(page: Page, hashes: json.Array) -> bool {
	for value in hashes {
		hash := value.(string)
		if page.node.hash == hash ||
		   page.legacy_hash != "" &&
			   page.legacy_body == digest(page.node.body) &&
			   page.legacy_hash == hash {return true}
	}
	return false
}
review_projection_bounded :: proc(pages: map[string]Page) -> bool {
	if len(pages) > 500 {return false}
	titles := make(map[string]bool)
	sources := make(map[string]bool)
	for _, page in pages {
		key, _ := title_key(page.node.title); titles[key] = true
		for citation in page.node.citations {sources[citation.source_hash] = true}
		if legacy, present := page.fields["legacy"].(json.Object); present {
			references, _ := array(legacy, "references", 100)
			for value in references {reference := value.(json.Object); sources[reference["sourceHash"].(string)] = true}
		}
		if len(sources) > model.MAX_SOURCES {return false}
	}
	edges := 0
	for _, page in pages {
		relationships, _ := array(page.fields, "relationships", 50, optional = true)
		for link in page.links {
			key, _ := title_key(link)
			if !titles[key] {continue}
			matched := 0
			for value in relationships {r := value.(json.Object); target, _ := title_key(r["target"].(string)); if target == key {matched += 1}}
			edges += max(1, matched)
			if edges > 4000 {return false}
		}
	}
	return true
}
