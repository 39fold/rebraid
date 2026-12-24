package browser_core

import portable "../portable"
import research "../research"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode"

// These are bounded lexical leads, not semantic retrieval or factual assertions.
MAX_HINT_POSTINGS :: 32
MAX_HINT_PAIRS :: 4096
MAX_HINT_PROOF_PAIRS :: 128
Hint_Passage :: struct {
	end:   Lead_End,
	terms: map[string]bool,
}
Hint_Page :: struct {
	id:       string,
	passages: [dynamic]Hint_Passage,
}
Hint_Pair :: struct {
	a, b, shared, score: int,
	terms:               [dynamic]string,
}

hint_terms :: proc(raw: string) -> []string {
	seen := make(map[string]bool); result := make([dynamic]string)
	for word in research.terms(strings.to_lower(raw)) {
		letters := 0; for r in word {if unicode.is_letter(r) {letters += 1}}
		if letters < 4 || seen[word] || research.stop_word(word) {continue}
		common := false
		for stop in ([]string{"this", "that", "with", "from", "have", "been", "were", "their", "they", "them", "these", "those", "there", "here", "when", "where", "which", "will", "would", "could", "should", "also", "into", "than", "then", "more", "most", "some", "such", "only", "other", "about", "between", "through", "because", "using", "used", "each", "both", "many", "very"}) {
			if word == stop {common = true; break}
		}
		if common {continue}; seen[word] = true; append(&result, word)
	}
	slice.sort(result[:]); return result[:]
}

// Sørensen–Dice overlap of two sorted sets of distinct passage terms.
// A short quotation and a long one can share words without being nearly identical.
passage_overlap :: proc(a, b: string) -> f64 {
	left, right := hint_terms(a), hint_terms(b)
	if len(left) == 0 || len(right) == 0 {return 0}
	i, j, shared := 0, 0, 0
	for i < len(left) && j < len(right) {
		if left[i] < right[j] {
			i += 1
		} else if left[i] > right[j] {
			j += 1
		} else {
			i += 1
			j += 1
			shared += 1
		}
	}
	return 2 * f64(shared) / f64(len(left) + len(right))
}

wiki_suggestions :: proc(
	state: ^State,
	loaded: View,
	saved: json.Array,
	focus := "",
	limit := 5,
) -> json.Array {
	blocked := make(map[string]bool); titles := make(map[string]string)
	for page in loaded.pages {key, _ := portable.title_key(page.node.title); titles[key] = page.node.id}
	for page in loaded.pages {
		for link in page.links {
			key, _ := portable.title_key(link)
			if target, found := titles[key];
			   found {blocked[pair_key("page", page.node.id, "page", target)] = true}
		}
	}
	for value in saved {
		lead := value.(json.Object); a, b := lead["a"].(json.Object), lead["b"].(json.Object)
		blocked[pair_key(text(a["kind"]), text(a["id"]), text(b["kind"]), text(b["id"]))] = true
	}
	ordered := make([]portable.Page, len(loaded.pages)); copy(ordered, loaded.pages)
	slice.sort_by(ordered, proc(a, b: portable.Page) -> bool {return a.node.id < b.node.id})
	pages := make([]Hint_Page, len(ordered)); postings := make(map[string][dynamic]int)
	for page, i in ordered {
		entry := Hint_Page {
			id       = page.node.id,
			passages = make([dynamic]Hint_Passage),
		}
		seen := make(map[string]bool)
		for citation in page.node.citations {
			end := Lead_End {
				kind        = "page",
				id          = page.node.id,
				revision    = page.node.hash,
				title       = page.node.title,
				source_hash = citation.source_hash,
				start       = citation.start.(i64),
				end         = citation.end.(i64),
				quote       = citation.quote,
			}
			words := make(map[string]bool)
			for term in hint_terms(end.quote) {words[term] = true; seen[term] = true}
			append(&entry.passages, Hint_Passage{end, words})
		}
		slice.sort_by(entry.passages[:], proc(a, b: Hint_Passage) -> bool {
			if a.end.source_hash !=
			   b.end.source_hash {return a.end.source_hash < b.end.source_hash}
			return a.end.start < b.end.start || a.end.start == b.end.start && a.end.end < b.end.end
		})
		pages[i] = entry
		for term in seen {
			items, found := postings[term]; if !found {items = make([dynamic]int)}
			if len(items) <= MAX_HINT_POSTINGS {append(&items, i); postings[term] = items}
		}
	}
	terms := make(
		[dynamic]string,
	); for term in postings {append(&terms, term)}; slice.sort(terms[:])
	pairs := make([dynamic]Hint_Pair); indexes := make(map[[2]int]int)
	for term in terms {
		items := postings[term]; if len(items) > MAX_HINT_POSTINGS {continue}
		for a, i in items {
			for b in items[i + 1:] {
				left, right := pages[a], pages[b]
				if focus != "" && left.id != focus && right.id != focus {continue}
				if blocked[pair_key("page", left.id, "page", right.id)] {continue}
				key := [2]int{a, b}; index, found := indexes[key]
				if !found {
					if len(pairs) >= MAX_HINT_PAIRS {continue}
					index = len(
						pairs,
					); indexes[key] = index; append(&pairs, Hint_Pair{a = a, b = b})
				}
				pairs[index].shared += 1; pairs[index].score += MAX_HINT_POSTINGS + 1 - len(items)
				append(&pairs[index].terms, term)
			}
		}
	}
	slice.sort_by(pairs[:], proc(a, b: Hint_Pair) -> bool {
		if a.shared !=
		   b.shared {return a.shared > b.shared}; if a.score != b.score {return a.score > b.score}
		return a.a < b.a || a.a == b.a && a.b < b.b
	})
	result := make(json.Array)
	for pair in pairs[:min(len(pairs), MAX_HINT_PROOF_PAIRS)] {
		if pair.shared < 2 {continue}
		best := Lead{}; best_count := 1
		for left in pages[pair.a].passages {
			for right in pages[pair.b].passages {
				if left.end.source_hash == right.end.source_hash {continue}
				shared := make([dynamic]string)
				for term in pair.terms {if left.terms[term] && right.terms[term] {append(&shared, term)}}
				if len(shared) <= best_count {continue}; best_count = len(shared)
				a, b := left.end, right.end; if b.id == focus {a, b = b, a}
				reason := fmt.aprintf(
					"Both cited passages use %s. Compare the evidence before treating this as a relationship.",
					strings.join(shared[:min(4, len(shared))], ", "),
				)
				best = {a, b, reason, pair.score}
			}
		}
		if best_count < 2 {continue}
		append(&result, lead_object(best)); if len(result) >= limit {break}
	}
	return result
}
