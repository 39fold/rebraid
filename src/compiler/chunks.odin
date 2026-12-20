package compiler

import model "../model"
import "core:encoding/json"
import "core:strings"

chunk_input :: proc(chunk: Chunk) -> json.Object {
	result := make(json.Object)
	result["source"] = chunk.text
	result["chunkStart"] = f64(chunk.start)
	return result
}

// Offset entries inside a supplementary scalar are -1. Every actual slice uses
// a scalar boundary, but published coordinates count UTF-16 units as in the vault.
source_offsets :: proc(source: string) -> ([]int, string) {
	units, valid := model.utf16_length(source)
	if !valid || units == 0 {return nil, "Source must contain valid nonempty Unicode text"}
	if units >
	   MAX_CHUNKS *
		   MAX_CHUNK_UNITS {return nil, "Source requires more than 32 chunks; split the source or choose a focused source"}
	result := make([]int, int(units) + 1)
	unit := 0
	for r, offset in source {
		result[unit] = offset
		if r > 0xffff {result[unit + 1] = -1; unit += 2} else {unit += 1}
	}
	result[unit] = len(source)
	return result, ""
}

split_chunks :: proc(state: ^State, system: string) -> ([]Chunk, string) {
	offsets, offset_error := source_offsets(state.input.source_text)
	if offset_error != "" {return nil, offset_error}
	result := make([dynamic]Chunk)
	start := 0
	units := len(offsets) - 1
	for start < units {
		if len(result) >=
		   MAX_CHUNKS {return nil, "Source requires more than 32 chunks with this context allowance; nothing was omitted"}
		low, high := start, min(units, start + MAX_CHUNK_UNITS)
		for low < high {
			middle := (low + high + 1) / 2
			boundary := middle
			if offsets[boundary] < 0 {boundary -= 1}
			candidate := Chunk {
				start = i64(start),
				end   = i64(boundary),
				text  = state.input.source_text[offsets[start]:offsets[boundary]],
			}
			if fits(state, system, chunk_input(candidate)) {low = middle} else {high = middle - 1}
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
