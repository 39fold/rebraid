package main
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	mode := os.args[1]
	switch mode {
	case "success":
		fmt.eprint("Synthetic warning must not contaminate JSON output"); fmt.print("safe"); return
	case "fail":
		fmt.print("SYNTHETIC_PRIVATE_DIAGNOSTIC"); os.exit(7)
	case "overflow":
		for _ in 0 ..< 3000 {fmt.print("overflow")}; return
	case "sleep":
		time.sleep(2 * time.Second); return
	case "late-write":
		time.sleep(500 * time.Millisecond)
		_ = os.write_entire_file(os.args[2], "unexpected descendant survived")
		return
	case "tree":
		process, error := os.process_start({command = {os.args[0], "late-write", os.args[2]}})
		if error !=
		   nil {os.exit(2)}; fmt.print("child started"); _, _ = os.process_wait(process); time.sleep(2 * time.Second); return
	}
	input := os.args[len(os.args) - 1]
	id := "dQw4w9WgXcQ"; if strings.contains(input, "D4uBfIe7SzA") {id = "D4uBfIe7SzA"}
	folder, language := "", "en"; capture := false
	for arg, index in os.args {if arg == "--paths" {folder = os.args[index + 1]}; if arg == "--sub-langs" {language = os.args[index + 1]}; if arg == "--no-simulate" {capture = true}}
	if strings.contains(
		input,
		"/playlist?",
	) {fmt.print(`{"_type":"playlist","id":"PL123","title":"Local playlist","playlist_count":2,"entries":[{"id":"dQw4w9WgXcQ","title":"One"},{"id":"D4uBfIe7SzA","title":"Two"}]}`); return}
	metadata := make(json.Object); metadata["id"], metadata["title"] = id, "Local evidence 😀"
	track := make(json.Object); track["ext"], track["url"] = "vtt", "https://captions.example/en"
	selected := make(
		json.Object,
	); selected[language] = track; metadata["requested_subtitles"] = selected
	automatic := make(
		json.Object,
	); tracks := make(json.Array); append(&tracks, track); automatic[language] = tracks; metadata["automatic_captions"] = automatic
	if capture {
		file, _ := os.join_path(
			{folder, strings.concatenate({id, ".", language, ".vtt"})},
			context.allocator,
		)
		raw := strings.concatenate(
			{
				"WEBVTT\r\nLanguage: ",
				language,
				"\r\n\r\n00:00:01.125 --> 00:00:04.500\r\nAlpha 😀.\r\n\r\n00:00:02.500 --> 00:00:05.000\r\nAlpha 😀.\r\n",
			},
		)
		if os.write_entire_file(file, raw) != nil {os.exit(3)}
	}
	encoded, _ := json.marshal(metadata); fmt.print(string(encoded))
}
