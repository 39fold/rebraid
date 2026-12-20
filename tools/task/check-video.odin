package sourcegrove_task

import captions "../../src/transcript"
import local "../local"
import "core:crypto"
import "core:encoding/base64"
import "core:encoding/json"
import "core:encoding/uuid"
import "core:fmt"
import "core:os"

check_video :: proc(work, input_url, language: string) -> bool {
	wrapper, error := os.get_executable_path(context.allocator)
	if error != nil {fmt.eprintln("Cannot locate the installed local helper"); return false}
	context.random_generator = crypto.random_generator()
	server: local.Server; local.initialize(&server, work, wrapper, "yt-dlp")
	request, encode_error := json.marshal(struct {
		id, inputUrl, language: string,
	}{uuid.to_string(uuid.generate_v4()), input_url, language})
	if encode_error != nil {return false}
	response := local.retrieve(&server, "capture", string(request))
	if response.status != 200 {fmt.eprintln(response.body); return false}
	Reply :: struct {
		result: struct {
			original: string,
		},
	}
	reply: Reply
	if json.unmarshal(transmute([]u8)response.body, &reply) != nil {return false}
	original, decode_error := base64.decode(reply.result.original)
	if decode_error != nil {return false}
	transcript, caption_error := captions.parse(string(original), "vtt")
	if caption_error != "" {return false}
	fmt.printf(
		"PASS: direct local yt-dlp capture; %d cues and %d original bytes validated. No model or library was opened.\n",
		len(transcript.cues),
		len(original),
	)
	return true
}
