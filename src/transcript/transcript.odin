// Bounded caption extraction. Raw files remain authoritative; all results use
// the caller's allocator and must not outlive its arena.
package transcript

import model "../model"
import portable "../portable"
import "core:encoding/entity"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:unicode/utf8"

MAX_BYTES :: 512 << 10
MAX_CUES :: 4000
MAX_MARKS :: 10_000
MAX_ROLL_MS :: 10

Mark :: struct {
	time_ms, offset: i64,
	label:           string,
}
Cue :: struct {
	identifier, settings, payload, text, start_label, end_label: string,
	start_ms, end_ms, start, end:                                i64,
	speakers:                                                    []string,
	marks:                                                       []Mark,
}
Transcript :: struct {
	text, language: string,
	cues:           []Cue,
}

digits :: proc(value: string, maximum: i64) -> (i64, bool) {
	if value == "" {return 0, false}
	result: i64
	for c in value {
		if c < '0' || c > '9' || result > (maximum - i64(c - '0')) / 10 {return 0, false}
		result = result * 10 + i64(c - '0')
	}
	return result, result <= maximum
}
clock :: proc(label, format: string) -> (i64, bool) {
	separator := "." if format == "vtt" else ","
	parts := strings.split(label, separator)
	if len(parts) != 2 || len(parts[1]) != 3 {return 0, false}
	ms, ms_ok := digits(parts[1], 999)
	fields := strings.split(parts[0], ":")
	if !ms_ok || (len(fields) != 3 && !(format == "vtt" && len(fields) == 2)) {return 0, false}
	hours: i64
	if len(fields) == 3 {
		var_ok: bool
		hours, var_ok = digits(fields[0], 999_999)
		if !var_ok || len(fields[0]) < 2 {return 0, false}
	}
	minute, second := fields[len(fields) - 2], fields[len(fields) - 1]
	m, m_ok := digits(minute, 59); s, s_ok := digits(second, 59)
	if !m_ok || !s_ok || len(minute) != 2 || len(second) != 2 {return 0, false}
	return ((hours * 60 + m) * 60 + s) * 1000 + ms, true
}
language_valid :: proc(value: string) -> bool {
	if len(value) > 63 ||
	   strings.has_prefix(value, "-") ||
	   strings.has_suffix(value, "-") {return false}
	if value == "" {return true}
	parts := value
	for part in strings.split_iterator(&parts, "-") {
		if len(part) == 0 || len(part) > 8 {return false}
		for c in part {if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9') {return false}}
	}
	return true
}
video_url_valid :: proc(value: string) -> bool {
	if value == "" {return true}
	if len(value) > 2048 {return false}
	for c in value {if c <= 32 || c >= 127 || c == '\\' || c == '<' || c == '>' || c == '"' {return false}}
	scheme, host, _, _, _ := net.split_url(value)
	if scheme != "https" ||
	   host == "" ||
	   len(host) > 255 ||
	   strings.contains(host, "@") {return false}
	// This slice accepts DNS/IPv4 authority with an optional explicit port.
	parts := strings.split(host, ":")
	if len(parts) > 2 {return false}
	if len(parts) == 2 {port, ok := digits(parts[1], 65535); if !ok || port == 0 {return false}}
	hostname := strings.trim_suffix(parts[0], ".")
	for label in strings.split(hostname, ".") {
		if len(label) == 0 ||
		   len(label) > 63 ||
		   label[0] == '-' ||
		   label[len(label) - 1] == '-' {return false}
		for c in label {if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-') {return false}}
	}
	return true
}
seek_url :: proc(value: string, time_ms: i64) -> string {
	if value == "" || time_ms < 0 || !video_url_valid(value) {return ""}
	_, host, path, query, _ := net.split_url(value)
	host = strings.to_lower(host)
	id := ""
	parts := strings.split(strings.trim(path, "/"), "/")
	if host == "youtu.be" && len(parts) == 1 {id = parts[0]}
	if host == "youtube.com" ||
	   host == "www.youtube.com" ||
	   host == "m.youtube.com" ||
	   host == "music.youtube.com" {
		if path == "/watch" {id = query["v"]}
		if len(parts) == 2 &&
		   (parts[0] == "shorts" || parts[0] == "embed" || parts[0] == "live") {id = parts[1]}
	}
	if len(id) != 11 {return ""}
	for c in id {if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {return ""}}
	// External players need not seek at millisecond precision. The UI says "near";
	// supplied labels/millisecond values remain exact in our evidence record.
	return fmt.aprintf("https://www.youtube.com/watch?v=%s&t=%d", id, time_ms / 1000)
}

payload_text :: proc(cue: ^Cue, format: string, payload_line: ^int) -> string {
	output := strings.builder_make()
	marks := make([dynamic]Mark)
	speakers := make([dynamic]string)
	units: i64
	input := cue.payload
	emit := proc(output: ^strings.Builder, units: ^i64, value: string) -> bool {
		decoded, error := entity.decode_xml(
			value,
			{.HTML_Entities, .Keep_Unknown_Entities, .Keep_Comments},
		)
		if error != .None {return false}
		count, ok := model.utf16_length(decoded)
		if !ok {return false}
		strings.write_string(output, decoded); units^ += count
		return true
	}
	for len(input) > 0 {
		opening := strings.index_byte(input, '<')
		if opening < 0 {if !emit(&output, &units, input) {return "Invalid caption entity"}; break}
		if !emit(&output, &units, input[:opening]) {return "Invalid caption entity"}
		input = input[opening:]
		closing := strings.index_byte(input, '>')
		if closing < 0 {if !emit(&output, &units, input) {return "Invalid caption entity"}; break}
		tag := input[1:closing]
		recognised := false
		if len(tag) > 0 && tag[0] >= '0' && tag[0] <= '9' && format == "vtt" {
			time_ms, ok := clock(tag, "vtt")
			previous := cue.start_ms
			if len(marks) > 0 {previous = marks[len(marks) - 1].time_ms}
			if previous > cue.end_ms {return "Only the last word can extend into a rolling caption"}
			if !ok || time_ms < previous || time_ms > cue.end_ms {
				payload_line^ += strings.count(cue.payload[:len(cue.payload) - len(input)], "\n")
				if !ok {return "Invalid inline caption timestamp"}
				if time_ms < cue.start_ms {return "Inline timestamp precedes the caption start"}
				if time_ms < previous {return "Inline timestamps go backwards"}
				if time_ms - cue.end_ms > MAX_ROLL_MS {return "Inline timestamp exceeds the caption end"}
				// A small overrun is provisional until the following cue confirms it.
			}
			append(&marks, Mark{time_ms, i64(strings.builder_len(output)), tag}); recognised = true
		} else {
			name := strings.trim_prefix(tag, "/")
			if end := strings.index_any(name, " .\t"); end >= 0 {name = name[:end]}
			for known in ([]string{"b", "i", "u", "c", "v", "lang", "ruby", "rt", "font", "s"}) {if name == known {recognised = true; break}}
			if name == "v" && !strings.has_prefix(tag, "/") {
				if at := strings.index_any(tag, " \t"); at >= 0 {
					speaker := portable.normalize(tag[at + 1:])
					if len(speaker) > 256 {return "Caption speaker label is too long"}
					if speaker != "" {append(&speakers, speaker)}
				}
			}
		}
		if !recognised &&
		   !emit(&output, &units, input[:closing + 1]) {return "Invalid caption entity"}
		input = input[closing + 1:]
		if len(marks) > MAX_MARKS ||
		   len(speakers) > 100 {return "Caption markup exceeds its supported bound"}
	}
	raw := strings.to_string(output)
	normalized, _ := strings.replace_all(raw, "\r\n", "\n")
	normalized, _ = strings.replace_all(normalized, "\r", "\n")
	cue.text = portable.normalize(normalized)
	for r in cue.text {if (r < 32 || r == 127) && r != 9 && r != 10 {return "Decoded captions contain unsupported control characters"}}
	left := strings.index(normalized, cue.text)
	prefix, _ := model.utf16_length(normalized[:max(0, left)])
	length, _ := model.utf16_length(cue.text)
	// Map raw decoded byte boundaries into final canonical UTF-16 positions in
	// one pass, including CRLF produced by numeric entities across a marker.
	mark_index := 0
	canonical_units: i64
	previous_cr := false
	for r, byte in raw {
		for mark_index < len(marks) && marks[mark_index].offset <= i64(byte) {
			marks[mark_index].offset = clamp(canonical_units - prefix, 0, length); mark_index += 1
		}
		if !(r == '\n' && previous_cr) {canonical_units += 2 if r > 0xffff else 1}
		previous_cr = r == '\r'
	}
	for mark_index <
	    len(
		    marks,
	    ) {marks[mark_index].offset = clamp(canonical_units - prefix, 0, length); mark_index += 1}
	cue.marks, cue.speakers = marks[:], speakers[:]
	return ""
}

// Rolling VTT can briefly repeat the last row without word timings. The final word
// may be timed at the end of that repeat. Keep both clocks exactly as supplied.
confirms_roll :: proc(previous, next: Cue) -> bool {
	mark := previous.marks[len(previous.marks) - 1]
	if next.start_ms != previous.end_ms || next.end_ms != mark.time_ms || len(next.marks) != 0 {
		return false
	}
	last_row := previous.text[strings.last_index(previous.text, "\n") + 1:]
	if last_row == "" || last_row != next.text {return false}
	length, _ := model.utf16_length(last_row)
	position := previous.start + mark.offset
	return previous.end - length <= position && position < previous.end
}

// A rolling display holds the last row briefly, then carries it above a new
// row. Only the contiguous, untimed copies are redundant. A fresh word mark,
// speaker attribution or a separate utterance must survive even for equal text.
rolling_prefix :: proc(previous, hold, next: Cue) -> i64 {
	if previous.end_ms != hold.start_ms || hold.end_ms != next.start_ms ||
	   hold.end_ms - hold.start_ms > MAX_ROLL_MS || hold.text == "" ||
	   len(hold.marks) != 0 || len(previous.speakers) != 0 ||
	   len(hold.speakers) != 0 || len(next.speakers) != 0 {
		return 0
	}
	last := previous.text[strings.last_index(previous.text, "\n") + 1:]
	first_end := strings.index_byte(next.text, '\n')
	if last != hold.text || first_end < 0 || next.text[:first_end] != last {return 0}
	prefix := hold.end - hold.start + 1
	if len(next.marks) > 0 && next.marks[0].offset < prefix {return 0}
	return prefix
}

vtt_metadata :: proc(line: string) -> bool {
	return line == "NOTE" || strings.has_prefix(line, "NOTE ") ||
	       strings.has_prefix(line, "NOTE\t") || line == "STYLE" || line == "REGION"
}

// A space-only row can be part of a rolling WebVTT caption. Keep accepting
// older files that used whitespace before the next cue (with or without an ID).
vtt_block_start :: proc(lines: []string) -> bool {
	if len(lines) == 0 || lines[0] == "" {return false}
	return vtt_metadata(lines[0]) || strings.contains(lines[0], "-->") ||
	       len(lines) > 1 && strings.contains(lines[1], "-->")
}

parse :: proc(original, format: string) -> (result: Transcript, error: string) {
	if format != "vtt" && format != "srt" {return {}, "Choose a VTT or SRT caption file"}
	if len(original) == 0 ||
	   len(original) > MAX_BYTES ||
	   !utf8.valid_string(
			   original,
		   ) {return {}, "Choose a valid UTF-8 caption file of up to 512 KiB"}
	for r in original {if (r < 32 || r == 127) && r != 9 && r != 10 && r != 13 {return {}, "Captions contain unsupported control characters"}}
	raw, _ := strings.replace_all(original, "\r\n", "\n")
	raw, _ = strings.replace_all(raw, "\r", "\n")
	raw = strings.trim_prefix(raw, "\ufeff")
	lines := strings.split(raw, "\n")
	line := 0
	if format == "vtt" {
		if lines[0] != "WEBVTT" &&
		   !strings.has_prefix(lines[0], "WEBVTT ") &&
		   !strings.has_prefix(
				   lines[0],
				   "WEBVTT\t",
			   ) {return {}, "Caption line 1: missing WEBVTT header"}
		line = 1
		for line < len(lines) && strings.trim_space(lines[line]) != "" {
			if strings.contains(
				lines[line],
				"-->",
			) {return {}, fmt.aprintf("Caption line %d: add a blank line after the header", line + 1)}
			if strings.has_prefix(lines[line], "Language:") {
				language := strings.trim_space(
					lines[line][9:],
				); if language_valid(language) {result.language = language}
			}
			line += 1
		}
	}
	cues := make([dynamic]Cue)
	text := strings.builder_make()
	units: i64
	mark_count := 0
	pending_roll_line := 0
	for line < len(lines) {
		for line < len(lines) && strings.trim_space(lines[line]) == "" {line += 1}
		if line >= len(lines) {break}
		first := line
		for line < len(lines) && lines[line] != "" {
			if strings.trim_space(lines[line]) == "" &&
			   (format == "srt" || vtt_block_start(lines[line + 1:])) {break}
			line += 1
		}
		block := lines[first:line]
		if format == "vtt" && vtt_metadata(block[0]) {continue}
		at := 0
		cue: Cue
		if !strings.contains(block[0], "-->") {
			cue.identifier = block[0]; at = 1
			if format ==
			   "srt" {_, ok := digits(cue.identifier, 1_000_000_000); if !ok {return {}, fmt.aprintf("Caption line %d: invalid SRT cue number", first + 1)}}
		}
		if at >=
		   len(block) {return {}, fmt.aprintf("Caption line %d: missing cue timing", first + 1)}
		timing := strings.fields(block[at])
		if len(timing) < 3 ||
		   timing[1] != "-->" ||
		   format == "srt" &&
			   len(timing) !=
				   3 {return {}, fmt.aprintf("Caption line %d: expected start --> end", first + at + 1)}
		cue.start_label, cue.end_label = timing[0], timing[2]
		var_ok, end_ok: bool
		cue.start_ms, var_ok = clock(cue.start_label, format)
		cue.end_ms, end_ok = clock(cue.end_label, format)
		if !var_ok ||
		   !end_ok ||
		   cue.end_ms <=
			   cue.start_ms {return {}, fmt.aprintf("Caption line %d: invalid or reversed timestamp", first + at + 1)}
		if len(timing) > 3 {cue.settings = strings.join(timing[3:], " ")}
		cue.payload = strings.join(block[at + 1:], "\n")
		if strings.contains(
			cue.payload,
			"-->",
		) {return {}, fmt.aprintf("Caption line %d: separate cues with a blank line", first + at + 2)}
		payload_line := first + at + 2
		if payload_error := payload_text(&cue, format, &payload_line); payload_error != "" {
			return {}, fmt.aprintf("Caption line %d: %s", payload_line, payload_error)
		}
		if pending_roll_line != 0 && !confirms_roll(cues[len(cues) - 1], cue) {
			return {}, fmt.aprintf("Caption line %d: late word timestamp lacks a matching repeat", pending_roll_line)
		}
		pending_roll_line = 0
		if len(cue.marks) > 0 && cue.marks[len(cue.marks) - 1].time_ms > cue.end_ms {
			pending_roll_line = payload_line
		}
		if len(cues) >=
		   MAX_CUES {return {}, "The transcript exceeds the 4000-cue bound; no cues were omitted"}
		mark_count += len(cue.marks)
		if mark_count >
		   MAX_MARKS {return {}, "The transcript exceeds the inline-timestamp bound; nothing was omitted"}
		if cue.text != "" {
			if strings.builder_len(text) > 0 {strings.write_string(&text, "\n\n"); units += 2}
			cue.start = units
			count, _ := model.utf16_length(cue.text)
			strings.write_string(&text, cue.text); units += count
			cue.end = units
		} else {cue.start, cue.end = units, units}
		if units >
		   500_000 {return {}, "The transcript exceeds 500000 text units; nothing was omitted"}
		append(&cues, cue)
	}
	if pending_roll_line != 0 {
		return {}, fmt.aprintf("Caption line %d: inline timestamp exceeds the final caption end", pending_roll_line)
	}
	if len(cues) == 0 ||
	   units == 0 {return {}, "No readable caption cues were found; nothing was saved"}
	result.text, result.cues = strings.to_string(text), cues[:]
	return
}
