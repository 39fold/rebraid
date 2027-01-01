package compiler

import model "../model"
import "core:encoding/json"
import "core:strings"

BATCH_LIMIT :: "The complete source would exceed the request budget of 128 model requests. Choose a larger context or a shorter source. No proposal was saved."

chunk_input :: proc(chunk: Chunk) -> json.Object {
	result := make(json.Object)
	result["source"] = chunk.text
	result["chunkStart"] = f64(chunk.start)
	return result
}

// Keep every byte in order so a retry sees the same chunk. Prefer a word
// boundary after 160 UTF-16 units, but bound even a long unbroken token.
split_passages :: proc(piece: Chunk) -> []Chunk {
	passages := make([dynamic]Chunk)
	start, units := 0, i64(0)
	position := piece.start
	space := false
	for r, offset in piece.text {
		if units >= 240 || (units >= 160 && space && !model.js_whitespace(r)) {
			append(&passages, Chunk{start = position, end = position + units, text = piece.text[start:offset]})
			position += units
			start, units = offset, 0
		}
		units += 2 if r > 0xffff else 1
		space = model.js_whitespace(r)
	}
	append(&passages, Chunk{start = position, end = position + units, text = piece.text[start:]})
	return passages[:]
}

passage_pair :: proc(id: int, passage: Chunk) -> json.Array {
	pair := make(json.Array, 2)
	pair[0], pair[1] = f64(id), passage.text
	return pair
}

passage_input :: proc(piece: Chunk) -> (json.Object, []Chunk) {
	passages := piece.passages
	if len(passages) == 0 {passages = split_passages(piece)}
	pairs := make(json.Array, len(passages))
	for passage, index in passages {pairs[index] = passage_pair(index + 1, passage)}
	result := make(json.Object)
	result["passages"] = pairs
	result["chunkStart"] = f64(piece.start)
	return result, passages
}

// Offset entries inside a supplementary scalar are -1. Every actual slice uses
// a scalar boundary, but published coordinates count UTF-16 units as in the vault.
source_offsets :: proc(source: string) -> ([]int, string) {
	units, valid := model.utf16_length(source)
	if !valid || units == 0 {return nil, "Source must contain valid nonempty Unicode text"}
	if units > 500_000 {return nil, "Compilation supports up to 500000 source text units"}
	result := make([]int, int(units) + 1)
	unit := 0
	for r, offset in source {
		result[unit] = offset
		if r > 0xffff {result[unit + 1] = -1; unit += 2} else {unit += 1}
	}
	result[unit] = len(source)
	return result, ""
}

// Disjoint spans travel as numbered passages. They never become one invented
// quotation. Size the encoded pairs once per batch, including IDs and commas.
rolling_batches :: proc(state: ^State, system: string, offsets: []int) -> ([]Chunk, string) {
	passages := make([dynamic]Chunk)
	start := i64(0)
	units := i64(len(offsets) - 1)
	for i in 0 ..= len(state.options.rolling_gaps) {
		gap := Rolling_Gap{units, units}
		if i < len(state.options.rolling_gaps) {gap = state.options.rolling_gaps[i]}
		if gap.start <= start || gap.end < gap.start || gap.end > units ||
		   offsets[gap.start] < 0 || offsets[gap.end] < 0 {
			return nil, "Invalid rolling caption boundaries"
		}
		span := Chunk{start = start, end = gap.start, text = state.input.source_text[offsets[start]:offsets[gap.start]]}
		append(&passages, ..split_passages(span))
		start = gap.end
	}
	batches := make([dynamic]Chunk)
	for first := 0; first < len(passages); {
		if len(batches) >= model.MAX_EXTRACTION_BATCHES - state.calls {return nil, BATCH_LIMIT}
		piece := Chunk{start = passages[first].start}
		envelope := make(json.Object)
		envelope["chunkStart"], envelope["passages"] = f64(piece.start), make(json.Array, 0)
		encoded, error := encode(envelope)
		if error != "" {return nil, error}
		remaining := state.options.input_budget - len(system) - len(encoded)
		end, used := first, i64(0)
		for end < len(passages) {
			part := passages[end]
			pair, pair_error := encode(passage_pair(end - first + 1, part))
			if pair_error != "" {return nil, pair_error}
			remaining -= len(pair) + (1 if end > first else 0)
			used += part.end - part.start
			if remaining < 0 || used > MAX_CHUNK_UNITS {break}
			end += 1
		}
		if end == first {return nil, "Increase Context size to fit a complete caption passage"}
		piece.passages = passages[first:end]
		piece.end = passages[end - 1].end
		append(&batches, piece)
		first = end
	}
	return batches[:], ""
}

split_chunks :: proc(state: ^State, system: string) -> ([]Chunk, string) {
	offsets, offset_error := source_offsets(state.input.source_text)
	if offset_error != "" {return nil, offset_error}
	if len(state.options.rolling_gaps) > 0 {return rolling_batches(state, system, offsets)}
	result := make([dynamic]Chunk)
	start := 0
	units := len(offsets) - 1
	for start < units {
		if len(result) >= model.MAX_EXTRACTION_BATCHES - state.calls {return nil, BATCH_LIMIT}
		low, high := start, min(units, start + MAX_CHUNK_UNITS, start + state.options.input_budget)
		for low < high {
			middle := (low + high + 1) / 2
			boundary := middle
			if offsets[boundary] < 0 {boundary -= 1}
			candidate := Chunk {
				start = i64(start),
				end   = i64(boundary),
				text  = state.input.source_text[offsets[start]:offsets[boundary]],
			}
			// The numbered retry contains the full text plus the passage IDs.
			retry, _ := passage_input(candidate)
			if fits(state, system, retry) {low = middle} else {high = middle - 1}
		}
		end := low
		if offsets[end] < 0 {end -= 1}
		if end <=
		   start {return nil, "Model context cannot fit the policy and a complete source scalar"}
		tail := state.input.source_text[offsets[start]:offsets[end]]
		boundary := max(strings.last_index(tail, "\n\n"), strings.last_index(tail, ". "))
		if end < units && boundary >= 0 {
			boundary_units, _ := model.utf16_length(tail[:boundary])
			if boundary_units * 10 > i64(end - start) * 7 {end = start + int(boundary_units) + 2}
		}
		append(
			&result,
			Chunk {
				start = i64(start),
				end = i64(end),
				text = state.input.source_text[offsets[start]:offsets[end]],
			},
		)
		start = end
	}
	return result[:], ""
}
