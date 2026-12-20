package browser_core

import model "../model"
import captions "../transcript"
import youtube "../youtube"
import "core:encoding/json"

youtube_result :: proc(value: any) -> json.Object {
	encoded, error := json.marshal(value)
	if error != nil {return failure("Video information could not be encoded")}
	parsed, parse_error := model.parse_json(string(encoded))
	if parse_error != "" {return failure("Video information exceeds the supported format")}
	return success(parsed)
}

Youtube_Request :: struct {
	kind, id, url: string,
	options:       youtube.Options,
}

youtube_query :: proc(command: json.Object) -> json.Object {
	if text(command["op"]) == "youtube-language" {
		language := text(command["language"])
		if language == "" ||
		   !captions.language_valid(
				   language,
			   ) {return failure("Choose a caption language such as en or fr-CA")}
		return success(language)
	}
	if text(command["op"]) == "youtube-profile" {
		profile := youtube.Profile {
			text(command["runtimeUrl"]),
			text(command["relayUrl"]),
			text(command["language"]),
		}
		if error := youtube.validate_profile(profile, text(command["appOrigin"]));
		   error != .None {return failure(youtube.error_message(error))}
		return youtube_result(profile)
	}
	input, error := youtube.normalise_input(text(command["inputUrl"]))
	if error != .None {return failure(youtube.error_message(error))}
	language := text(command["language"])
	if language == "" ||
	   !captions.language_valid(
			   language,
		   ) {return failure("Choose a caption language such as en or fr-CA")}
	switch text(command["op"]) {
	case "youtube-input":
		return youtube_result(
			Youtube_Request {
				"video" if input.kind == .Video else "playlist",
				input.id,
				input.url,
				youtube.extract_options(input, language),
			},
		)
	case "youtube-playlist":
		playlist, decode_error := youtube.decode_playlist(input, text(command["metadata"]))
		if decode_error != .None {return failure(youtube.error_message(decode_error))}
		return youtube_result(playlist)
	case "youtube-video":
		capture, decode_error := youtube.decode_video(input, language, text(command["metadata"]))
		if decode_error != .None {return failure(youtube.error_message(decode_error))}
		return youtube_result(capture)
	}
	return failure("Unsupported video inspection")
}

youtube_capture :: proc(state: ^State, command: json.Object) -> json.Object {
	input, error := youtube.normalise_input(text(command["inputUrl"]))
	if error != .None {return failure(youtube.error_message(error))}
	capture, decode_error := youtube.decode_video(
		input,
		text(command["language"]),
		text(command["metadata"]),
	)
	if decode_error != .None {return failure(youtube.error_message(decode_error))}
	if text(command["fileName"]) !=
	   capture.file_name {return failure(youtube.error_message(.Invalid_File))}
	prepared := obj()
	for key in ([]string{"id", "now", "vaultId", "original"}) {prepared[key] = command[key]}
	prepared["title"], prepared["fileName"], prepared["sourceUrl"], prepared["language"], prepared["captionOrigin"] =
		capture.title, capture.file_name, capture.url, capture.language, capture.origin
	p, intake_error := prepare_intake(prepared)
	if intake_error != "" {return failure(intake_error)}
	if p.captions.language != "" &&
	   p.captions.language !=
		   capture.language {return failure("The caption header does not match the requested language")}
	return intake(state, prepared)
}

youtube_cached :: proc(loaded: View, command: json.Object) -> json.Object {
	input, error := youtube.normalise_input(text(command["inputUrl"]))
	if error != .None ||
	   input.kind != .Video {return failure("Choose one video to check saved captions")}
	for source in loaded.sources {
		if !source.verified {continue}
		records, _ := source.metadata["transcripts"].(json.Array)
		for value in records {
			record, ok := value.(json.Object)
			if ok &&
			   text(record["sourceUrl"]) == input.url &&
			   text(record["language"]) == text(command["language"]) {
				result := obj(); result["id"], result["title"] = source.hash, source.title
				return success(result)
			}
		}
	}
	return success(nil)
}
