#+test
package transcript

import "core:mem"
import "core:strings"
import "core:testing"

@(test)
vtt_preserves_overlapping_repeated_cues_voice_and_inline_precision :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	raw := "\ufeffWEBVTT\r\nLanguage: en-GB\r\n\r\nNOTE retained comment\r\nMetadata only\r\n\r\nSTYLE\r\n::cue { color: red }\r\n\r\nfirst\r\n00:00:01.125 --> 00:00:04.500 align:start\r\n<v Anna>Hello &amp; 😀 <00:00:02.375>world</v>\r\n\r\nsecond\r\n00:02.500 --> 00:05.000\r\nHello &amp; 😀 world\r\n"
	parsed, error := parse(raw, "vtt")
	testing.expect(t, error == "" && parsed.language == "en-GB" && len(parsed.cues) == 2)
	if error != "" || len(parsed.cues) != 2 {return}
	testing.expect(t, parsed.text == "Hello & 😀 world\n\nHello & 😀 world")
	a, b := parsed.cues[0], parsed.cues[1]
	testing.expect(
		t,
		a.start_ms == 1125 &&
		a.end_ms == 4500 &&
		a.start_label == "00:00:01.125" &&
		a.settings == "align:start",
	)
	testing.expect(
		t,
		a.start == 0 && a.end == 16 && b.start == 18 && b.end == 34 && b.start_ms < a.end_ms,
	)
	testing.expect(t, len(a.speakers) == 1 && a.speakers[0] == "Anna" && a.identifier == "first")
	testing.expect(
		t,
		len(a.marks) == 1 &&
		a.marks[0].time_ms == 2375 &&
		a.marks[0].offset == 11 &&
		a.marks[0].label == "00:00:02.375",
	)
	testing.expect(t, strings.contains(a.payload, "<00:00:02.375>"))
}

@(test)
vtt_space_only_rows_stay_in_their_timed_cue :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	raw := "WEBVTT\nKind: captions\nLanguage: en\n\n" +
	       "00:00:01.000 --> 00:00:03.000 align:start position:0%\n \nHi<00:00:01.500><c> there</c>\n\n" +
	       "00:00:03.000 --> 00:00:03.010\nHi there\n \n\n" +
	       "00:00:03.010 --> 00:00:04.000\nHi there\n \nAgain\n"
	parsed, error := parse(raw, "vtt")
	testing.expect(t, error == "" && len(parsed.cues) == 3, error)
	if len(parsed.cues) != 3 {return}
	testing.expect(t, parsed.text == "Hi there\n\nHi there\n\nHi there\n \nAgain")
	first := parsed.cues[0]
	testing.expect(t, first.payload == " \nHi<00:00:01.500><c> there</c>")
	testing.expect(t, len(first.marks) == 1 && first.marks[0].offset == 2 && first.marks[0].time_ms == 1500)
	testing.expect(t, parsed.cues[1].start_ms == 3000 && parsed.cues[1].end_ms == 3010)

	legacy := "WEBVTT\n\n00:01.000 --> 00:02.000\nOne\n \ntwo\n00:02.000 --> 00:03.000\nTwo"
	parsed, error = parse(legacy, "vtt")
	testing.expect(t, error == "" && len(parsed.cues) == 2 && parsed.text == "One\n\nTwo")
	_, error = parse("WEBVTT\n\n00:01.000 --> 00:02.000\nOne\n \n00:bad --> 00:03.000\nTwo", "vtt")
	testing.expect(t, error != "")
}

@(test)
vtt_late_word_requires_a_matching_rolling_caption :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	first :: "WEBVTT\n\n00:02.800 --> 00:06.950\nEarlier\n😀<00:00:06.960><c> word</c>\n\n"
	roll :: "00:06.950 --> 00:06.960\n😀 word\n \n"
	parsed, error := parse(first + roll, "vtt")
	testing.expect(t, error == "" && len(parsed.cues) == 2, error)
	if len(parsed.cues) == 2 {
		cue := parsed.cues[0]
		testing.expect(t, parsed.text == "Earlier\n😀 word\n\n😀 word")
		testing.expect(t, cue.end_ms == 6950 && cue.end_label == "00:06.950")
		testing.expect(t, len(cue.marks) == 1 && cue.marks[0] == Mark{6960, 10, "00:00:06.960"})
	}
	parsed, error = parse(
		"WEBVTT\n\n00:01.000 --> 00:01.999\nOne<00:02.000> two\n\n00:01.999 --> 00:02.000\nOne two",
		"vtt",
	)
	testing.expect(t, error == "" && len(parsed.cues) == 2, error)
	for raw in ([]string{
		first,
		first + "00:06.950 --> 00:06.960\nDifferent line",
		first + "00:06.951 --> 00:06.960\n😀 word",
		first + "00:06.950 --> 00:06.961\n😀 word",
		first + "00:06.950 --> 00:06.960\n😀<00:06.955> word",
		"WEBVTT\n\n00:02.800 --> 00:06.949\n😀<00:06.960> word\n\n00:06.949 --> 00:06.960\n😀 word",
		"WEBVTT\n\n00:02.800 --> 00:06.950\n<00:06.960>Earlier\n😀 word\n\n" + roll,
		"WEBVTT\n\n00:02.800 --> 00:06.950\n😀 word<00:06.960>\n\n" + roll,
		"WEBVTT\n\n00:02.800 --> 00:06.950\n😀<00:06.960> <00:06.960>word\n\n" + roll,
		"WEBVTT\n\n00:02.800 --> 00:06.950\n😀<00:06.960> <00:06.940>word\n\n" + roll,
		"WEBVTT\n\n00:02.800 --> 00:06.950\n😀<00:06.930> <00:06.920>word\n\n" + roll,
		"WEBVTT\n\n00:02.800 --> 00:06.950\n😀<00:02.799> word\n\n" + roll,
		"WEBVTT\n\n00:02.800 --> 00:06.950\n😀<00:06.96> word\n\n" + roll,
	}) {
		result, reason := parse(raw, "vtt")
		testing.expect(t, reason != "" && len(result.cues) == 0 && result.text == "")
	}
	_, error = parse(first, "vtt")
	testing.expect(t, strings.has_prefix(error, "Caption line 5:"))
}

@(test)
rolling_prefix_requires_an_untimed_contiguous_redisplay :: proc(t: ^testing.T) {
	previous := Cue{end_ms = 2000, text = "First\nAgain"}
	hold := Cue{start_ms = 2000, end_ms = 2010, text = "Again", start = 13, end = 18}
	next := Cue{start_ms = 2010, end_ms = 3000, text = "Again\nAgain"}
	testing.expect(t, rolling_prefix(previous, hold, next) == 6)
	for mode in ([]string{"gap", "overlap", "long", "speaker", "timed", "different", "no-new-row"}) {
		middle, last := hold, next
		switch mode {
		case "gap": last.start_ms += 1
		case "overlap": middle.start_ms -= 1
		case "long": middle.end_ms += 1; last.start_ms += 1
		case "speaker": last.speakers = []string{"Alice"}
		case "timed": last.marks = []Mark{{time_ms = 2015, offset = 3}}
		case "different": last.text = "Again!\nAgain"
		case "no-new-row": last.text = "Again"
		}
		testing.expect(t, rolling_prefix(previous, middle, last) == 0, mode)
	}
}

@(test)
srt_keeps_millisecond_labels_multiline_text_and_empty_cues :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	raw := "1\n00:01:02,123 --> 00:01:03,456\nKeep <i>this</i>.\nLine two.\n\n2\n00:01:03,456 --> 00:01:05,000\n\n3\n00:01:03,500 --> 00:01:06,000\nKeep this.\n"
	parsed, error := parse(raw, "srt")
	testing.expect(t, error == "" && len(parsed.cues) == 3)
	if error != "" || len(parsed.cues) != 3 {return}
	testing.expect(t, parsed.text == "Keep this.\nLine two.\n\nKeep this.")
	testing.expect(
		t,
		parsed.cues[0].start_ms == 62123 &&
		parsed.cues[0].end_ms == 63456 &&
		parsed.cues[0].end_label == "00:01:03,456",
	)
	testing.expect(t, parsed.cues[1].text == "" && parsed.cues[1].start == parsed.cues[1].end)
}

@(test)
caption_errors_refuse_complete_input_instead_of_discarding_bad_cues :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	for raw in ([]string{"not WEBVTT\n\n00:01.000 --> 00:02.000\nText", "WEBVTT\n00:01.000 --> 00:02.000\nText", "WEBVTT\n\n00:01.00 --> 00:02.000\nText", "WEBVTT\n\n00:60.000 --> 00:62.000\nText", "WEBVTT\n\n00:02.000 --> 00:01.000\nText", "WEBVTT\n\n00:01.000 --> 00:01.000\nText", "WEBVTT\n\n00:01.000 --> 00:02.000\nGood\n\n00:bad --> 00:04.000\nBad", "WEBVTT\n\n00:01.000 --> 00:02.000\nGood\n00:03.000 --> 00:04.000\nMissing separator", "WEBVTT\n\n00:01.000 --> 00:02.000\n<00:03.000>Outside cue", "WEBVTT\n\n00:01.000 --> 00:02.000\nControl\x00", "WEBVTT\n\n00:01.000 --> 00:02.000\nControl&#1;"}) {result, error := parse(raw, "vtt"); testing.expect(t, error != "" && len(result.cues) == 0)}
	_, error := parse("1\n00:00:01.000 --> 00:00:02.000\nWrong separator", "srt")
	testing.expect(t, error != "")
}

@(test)
caption_markup_does_not_drop_unknown_text_or_break_trimmed_inline_offsets :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	parsed, error := parse(
		"WEBVTT\n\n00:01.000 --> 00:04.000\n<v Alice>  <00:01.125>😀 &lt;literal&gt; <script>text</script> &unknown;  ",
		"vtt",
	)
	testing.expect(t, error == "" && len(parsed.cues) == 1)
	if error != "" {return}
	testing.expect(t, parsed.text == "😀 <literal> <script>text</script> &unknown;")
	testing.expect(t, parsed.cues[0].marks[0].offset == 0)
	parsed, error = parse("WEBVTT\n\n00:01.000 --> 00:02.000\nA&#13;&#10;<00:01.500>B", "vtt")
	testing.expect(t, error == "" && parsed.text == "A\nB" && parsed.cues[0].marks[0].offset == 2)
	parsed, error = parse("WEBVTT\n\n00:01.000 --> 00:02.000\nA&#13;<00:01.500>&#10;B", "vtt")
	testing.expect(t, error == "" && parsed.text == "A\nB" && parsed.cues[0].marks[0].offset == 2)
}

@(test)
caption_bounds_cover_input_cues_and_decoded_text_without_truncation :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	_, error := parse(strings.repeat("x", MAX_BYTES + 1), "vtt"); testing.expect(t, error != "")
	_, error = parse(
		strings.concatenate(
			{"WEBVTT\n\n", strings.repeat("00:01.000 --> 00:02.000\nx\n\n", MAX_CUES + 1)},
		),
		"vtt",
	); testing.expect(t, error != "")
	_, error = parse(
		strings.concatenate({"WEBVTT\n\n00:01.000 --> 00:02.000\n", strings.repeat("x", 500_001)}),
		"vtt",
	); testing.expect(t, error != "")
	_, error = parse(
		strings.concatenate(
			{
				"WEBVTT\n\n00:01.000 --> 00:02.000\n",
				strings.repeat("<00:01.000>", MAX_MARKS + 1),
				"x",
			},
		),
		"vtt",
	); testing.expect(t, error != "")
}

@(test)
video_references_validate_https_and_only_offer_supported_seek_semantics :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	for value in ([]string{"javascript:alert(1)", "http://youtube.com/", "https://user:secret@youtube.com/", "https://bad host/", "https:///missing", "https://example.org:0/", "https://example.org/a\n"}) {testing.expect(t, !video_url_valid(value))}
	testing.expect(
		t,
		video_url_valid("https://video.example.org/recording?id=one") &&
		seek_url("https://video.example.org/recording", 1125) == "",
	)
	testing.expect(
		t,
		seek_url("https://youtu.be/dQw4w9WgXcQ?t=99", 1125) ==
		"https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=1",
	)
	testing.expect(t, seek_url("https://youtube.com.evil.test/watch?v=dQw4w9WgXcQ", 1125) == "")
	testing.expect(t, language_valid("en-GB") && language_valid("") && !language_valid("en--GB"))
}
