package graph_model

import "core:encoding/json"
import "core:unicode/utf8"

MAX_INPUT_BYTES :: 16 << 20
MAX_JSON_DEPTH :: 128

// Reuses the qualified boundary experiment's UTF-16 and JSON preflight contract.
utf16_length :: proc(value: string) -> (units: i64, valid: bool) {
	if !utf8.valid_string(value) {return 0, false}
	for r in value {
		units += 2 if r > 0xffff else 1
	}
	return units, true
}

valid_digest :: proc(value: string) -> bool {
	if len(value) != 64 {return false}
	for i in 0 ..< len(value) {
		c := value[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {return false}
	}
	return true
}

hex_quad :: proc(raw: string, offset: int) -> (value: u32, valid: bool) {
	if offset < 0 || offset + 4 > len(raw) {return 0, false}
	for i in offset ..< offset + 4 {
		c := raw[i]
		digit: u32
		switch {
		case c >= '0' && c <= '9':
			digit = u32(c - '0')
		case c >= 'a' && c <= 'f':
			digit = u32(c - 'a') + 10
		case c >= 'A' && c <= 'F':
			digit = u32(c - 'A') + 10
		case:
			return 0, false
		}
		value = value * 16 + digit
	}
	return value, true
}

// The JSON library handles grammar. This preflight bounds nesting before its recursive
// parser and forbids unpaired escapes, preventing silent Unicode repair.
valid_json_preflight :: proc(raw: string) -> bool {
	inside := false
	depth := 0
	i := 0
	for i < len(raw) {
		if raw[i] == '"' {inside = !inside; i += 1; continue}
		if !inside {
			switch raw[i] {
			case '{', '[':
				depth += 1
			case '}', ']':
				depth -= 1
			}
			if depth < 0 || depth > MAX_JSON_DEPTH {return false}
		}
		if !inside || raw[i] != '\\' {i += 1; continue}
		if i + 1 >= len(raw) {return false}
		if raw[i + 1] != 'u' {i += 2; continue}
		value, valid := hex_quad(raw, i + 2)
		if !valid {return false}
		if value >= 0xdc00 && value <= 0xdfff {return false}
		if value >= 0xd800 && value <= 0xdbff {
			if i + 12 > len(raw) || raw[i + 6] != '\\' || raw[i + 7] != 'u' {return false}
			low, low_valid := hex_quad(raw, i + 8)
			if !low_valid || low < 0xdc00 || low > 0xdfff {return false}
			i += 12
		} else {i += 6}
	}
	return true
}

parse_json :: proc(raw: string) -> (value: json.Value, error: string) {
	if len(raw) > MAX_INPUT_BYTES || !utf8.valid_string(raw) || !valid_json_preflight(raw) {
		return {}, "Snapshot exceeds its size, Unicode or nesting bound"
	}
	parser := json.make_parser_from_string(raw, spec = .JSON, parse_integers = false)
	if parser.curr_token_err != .None {return {}, "Invalid snapshot JSON"}
	parsed, err := json.parse_value(&parser)
	if err != .None ||
	   (parser.curr_token_err != .None && parser.curr_token_err != .EOF) ||
	   parser.curr_token.kind != .EOF {
		json.destroy_value(parsed)
		return {}, "Invalid snapshot JSON"
	}
	return parsed, ""
}

js_whitespace :: proc(r: rune) -> bool {
	switch r {
	case 0x09,
	     0x0a,
	     0x0b,
	     0x0c,
	     0x0d,
	     0x20,
	     0xa0,
	     0x1680,
	     0x2028,
	     0x2029,
	     0x202f,
	     0x205f,
	     0x3000,
	     0xfeff:
		return true
	case:
		return r >= 0x2000 && r <= 0x200a
	}
}
