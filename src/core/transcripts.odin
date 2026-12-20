package browser_core

import model "../model"
import portable "../portable"
import captions "../transcript"
import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"
import "core:unicode/utf8"

Prepared_Intake :: struct {
	title, name, original, canonical, media, format, source_url, language, origin: string,
	captions:                                                                      captions.Transcript,
}
optional_string :: proc(command: json.Object, key: string, fallback := "") -> (string, bool) {
	value, found := command[key]
	if !found {return fallback, true}
	result, ok := value.(string)
	return result, ok
}
prepare_intake :: proc(command: json.Object) -> (p: Prepared_Intake, error: string) {
	title_ok, name_ok: bool
	p.title, title_ok = portable.field(command, "title", 500)
	p.name, name_ok = portable.field(command, "fileName", 255)
	if !title_ok ||
	   !name_ok ||
	   strings.contains_any(p.name, "/\\:") ||
	   p.name == "." ||
	   p.name == ".." {return {}, "Give the source a title and a simple supported filename"}
	lower := strings.to_lower(p.name)
	p.media = "text/plain"
	switch {
	case strings.has_suffix(lower, ".md"), strings.has_suffix(lower, ".markdown"):
		p.media = "text/markdown"
	case strings.has_suffix(lower, ".vtt"):
		p.media, p.format = "text/vtt", "vtt"
	case strings.has_suffix(lower, ".srt"):
		p.media, p.format = "application/x-subrip", "srt"
	case strings.has_suffix(lower, ".txt"):
	case:
		return {}, "Choose a UTF-8 .txt, .md, .markdown, .vtt or .srt file"
	}
	encoded, encoded_ok := command["original"].(string)
	if !encoded_ok || len(encoded) > 700_000 {return {}, "Add up to 512 KiB at a time"}
	bytes, decode_error := base64.decode(encoded)
	if decode_error != nil ||
	   len(bytes) == 0 ||
	   len(bytes) > captions.MAX_BYTES ||
	   !utf8.valid_string(
			   string(bytes),
		   ) {return {}, "The original must be valid UTF-8 of at most 512 KiB"}
	p.original = string(bytes)
	url_ok, language_ok, origin_ok: bool
	p.source_url, url_ok = optional_string(command, "sourceUrl")
	p.language, language_ok = optional_string(command, "language")
	p.origin, origin_ok = optional_string(command, "captionOrigin", "unknown")
	p.source_url, p.language = strings.trim_space(p.source_url), strings.trim_space(p.language)
	if !url_ok ||
	   !captions.video_url_valid(
			   p.source_url,
		   ) {return {}, "Use an HTTPS video URL without credentials (DNS or IPv4 host), or leave it blank"}
	if !language_ok ||
	   !captions.language_valid(
			   p.language,
		   ) {return {}, "Use a language code such as en or fr-CA, or leave it blank"}
	if !origin_ok ||
	   p.origin != "unknown" &&
		   p.origin != "manual" &&
		   p.origin !=
			   "automatic" {return {}, "Caption origin must be unknown, manual or automatic"}
	if p.format != "" {
		p.captions, error = captions.parse(p.original, p.format)
		if error != "" {return {}, error}
		p.canonical = p.captions.text
		if p.language == "" {p.language = p.captions.language}
	} else {
		if p.source_url != "" ||
		   p.language != "" ||
		   p.origin != "unknown" {return {}, "Video details apply only to caption files"}
		p.canonical = portable.normalize(p.original)
	}
	units, ok := model.utf16_length(p.canonical)
	if !ok ||
	   units == 0 ||
	   units > 500_000 {return {}, "The source must contain up to 500000 Unicode text units"}
	for r in p.canonical {if (r < 32 || r == 127) && r != 9 && r != 10 {return {}, "The source contains unsupported control characters"}}
	return
}
inspect_intake :: proc(command: json.Object) -> json.Object {
	p, error := prepare_intake(command)
	if error != "" {return failure(error)}
	result := obj(

	); result["body"], result["format"], result["cueCount"], result["language"] = p.canonical, p.format, f64(len(p.captions.cues)), p.language
	return success(result)
}
transcript_record :: proc(p: Prepared_Intake, original_hash: string) -> json.Object {
	record := obj()
	record["formatVersion"], record["originalHash"], record["format"] =
		f64(1), original_hash, p.format
	record["sourceUrl"], record["language"], record["captionOrigin"] =
		p.source_url, p.language, p.origin
	return record
}
parse_transcript_record :: proc(
	state: ^State,
	metadata: json.Object,
	canonical: string,
	record: json.Object,
) -> (
	parsed: captions.Transcript,
	name, error: string,
) {
	if key_error := portable.review_keys(
		record,
		"formatVersion|originalHash|format|sourceUrl|language|captionOrigin",
		"transcript attribution",
	); key_error != "" {return {}, "", key_error}
	if number(record["formatVersion"]) !=
	   1 {return {}, "", "Unsupported transcript extraction version"}
	hash, format := text(record["originalHash"]), text(record["format"])
	url, url_ok := record["sourceUrl"].(string)
	language, language_ok := record["language"].(string)
	origin, origin_ok := record["captionOrigin"].(string)
	if !model.valid_digest(hash) ||
	   format != "vtt" && format != "srt" ||
	   !url_ok ||
	   !captions.video_url_valid(url) ||
	   !language_ok ||
	   !captions.language_valid(language) ||
	   !origin_ok ||
	   origin != "unknown" &&
		   origin != "manual" &&
		   origin != "automatic" {return {}, "", "Invalid transcript provenance"}
	originals, _ := metadata["originals"].(json.Array)
	found := false
	for value in originals {
		entry, ok := value.(json.Object)
		if !ok || text(entry["hash"]) != hash {continue}
		name = text(entry["fileName"])
		expected_media := "text/vtt" if format == "vtt" else "application/x-subrip"
		if text(entry["mediaType"]) != expected_media ||
		   !strings.has_suffix(
				   strings.to_lower(name),
				   join(".", format),
			   ) {return {}, "", "Caption format does not match its retained original"}
		found = true; break
	}
	if !found {return {}, "", "A transcript has no matching retained original"}
	raw, present :=
		state.files[join("sources/", text(metadata["hash"]), "/originals/", hash, ".bin")]
	if !present ||
	   portable.digest(raw) !=
		   hash {return {}, "", "The original caption file failed verification"}
	parsed, error = captions.parse(raw, format)
	if error != "" {return {}, "", error}
	if parsed.text !=
	   canonical {return {}, "", "Transcript timing does not match the retained source text"}
	return
}
validate_transcripts :: proc(state: ^State, metadata: json.Object, canonical: string) -> string {
	records, ok := portable.array(metadata, "transcripts", 100, true)
	if !ok {return "Transcript attributions exceed their supported bound"}
	seen, originals := make(map[string]bool), make(map[string]bool)
	for value in records {
		record, record_ok := value.(json.Object)
		if !record_ok {return "Invalid transcript attribution"}
		id := portable.digest(encode(record))
		if seen[id] {return "Duplicate transcript attribution"}; seen[id] = true
		_, _, error := parse_transcript_record(state, metadata, canonical, record)
		if error != "" {return error}
		originals[text(record["originalHash"])] = true
	}
	entries, _ := metadata["originals"].(json.Array)
	for value in entries {
		entry := value.(json.Object); media := text(entry["mediaType"])
		if (media == "text/vtt" || media == "application/x-subrip") &&
		   !originals[text(entry["hash"])] {return "A retained caption file has no verified timing attribution"}
	}
	return ""
}
transcript_summaries :: proc(metadata: json.Object) -> json.Array {
	result := make(json.Array)
	records, _ := metadata["transcripts"].(json.Array)
	originals, _ := metadata["originals"].(json.Array)
	for value in records {
		record := value.(json.Object)
		summary := json.clone_value(record).(json.Object)
		summary["id"] = portable.digest(encode(record))
		for original in originals {entry := original.(json.Object); if text(entry["hash"]) == text(record["originalHash"]) {summary["fileName"] = entry["fileName"]; break}}
		append(&result, summary)
	}
	return result
}
transcript_page :: proc(state: ^State, command: json.Object) -> json.Object {
	if identity, supplied := command["vaultId"]; supplied {
		manifest, _ := file_object(state, "vault.json")
		if text(identity) !=
		   text(
			   manifest["vaultId"],
		   ) {return failure("The open library changed; reopen the source before reading its timing")}
	}
	source, source_error := source(state, text(command["sourceHash"]))
	if source_error != "" {return failure(source_error)}
	offset := i64(0)
	if _, supplied := command["offset"]; supplied {offset = number(command["offset"])}
	if offset < 0 || offset > captions.MAX_CUES {return failure("Invalid transcript page")}
	start, end := i64(0), i64(0)
	_, has_start := command["start"]; _, has_end := command["end"]
	if has_start != has_end {return failure("Choose a complete source passage")}
	if has_start {
		start, end = number(command["start"]), number(command["end"])
		if _, ok := portable.utf16_slice(source.text, start, end);
		   start < 0 || end <= start || !ok {return failure("Invalid transcript source passage")}
	}
	records, _ := source.metadata["transcripts"].(json.Array)
	for value in records {
		record := value.(json.Object)
		if portable.digest(encode(record)) != text(command["transcriptId"]) {continue}
		parsed, _, error := parse_transcript_record(state, source.metadata, source.text, record)
		if error != "" {return failure(error)}
		cues := make(json.Array)
		matched := i64(0)
		for cue, index in parsed.cues {
			if has_start && !(cue.start < end && cue.end > start) {continue}
			if matched >= offset && len(cues) < 40 {
				entry := obj()
				entry["index"], entry["start"], entry["end"], entry["startMs"], entry["endMs"] =
					f64(index), f64(cue.start), f64(cue.end), f64(cue.start_ms), f64(cue.end_ms)
				entry["startLabel"], entry["endLabel"], entry["text"], entry["identifier"], entry["settings"], entry["payload"] =
					cue.start_label,
					cue.end_label,
					cue.text,
					cue.identifier,
					cue.settings,
					cue.payload
				speakers := make(
					json.Array,
				); for speaker in cue.speakers {append(&speakers, speaker)}; entry["speakers"] = speakers
				marks := make(json.Array)
				for mark in cue.marks {item := obj(); item["timeMs"], item["offset"], item["label"] = f64(mark.time_ms), f64(cue.start + mark.offset), mark.label; append(&marks, item)}
				seek_ms, seek_label := cue.start_ms, cue.start_label
				if has_start {for mark in cue.marks {if cue.start + mark.offset <= max(start, cue.start) {seek_ms, seek_label = mark.time_ms, mark.label}}}
				entry["marks"], entry["seekMs"], entry["seekLabel"], entry["seekUrl"] =
					marks,
					f64(seek_ms),
					seek_label,
					captions.seek_url(text(record["sourceUrl"]), seek_ms)
				append(&cues, entry)
			}
			matched += 1
		}
		if offset > matched {return failure("This transcript page is outside its cue list")}
		result := obj()
		result["cues"], result["total"], result["cueCount"], result["offset"], result["hasMore"] =
			cues,
			f64(matched),
			f64(len(parsed.cues)),
			f64(offset),
			offset + i64(len(cues)) <
			matched
		return success(result)
	}
	return failure("This source does not contain the selected transcript attribution")
}
