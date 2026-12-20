package local_transcripts
import "core:strings"

Head :: struct {
	method, target: string,
	length, status: int,
}
decimal :: proc(raw: string, maximum: int) -> (int, bool) {
	if raw == "" {return 0, false}; value := 0
	for c in raw {if c < '0' || c > '9' || value > (maximum - int(c - '0')) / 10 {return 0, false}; value = value * 10 + int(c - '0')}
	return value, value <= maximum
}
parse_head :: proc(raw, host, origin, token: string) -> Head {
	if len(raw) > 16384 || !strings.has_suffix(raw, "\r\n\r\n") {return {status = 400}}
	lines := strings.split(raw[:len(raw) - 4], "\r\n")
	if len(lines) < 2 {return {status = 400}}
	parts := strings.split(lines[0], " ")
	if len(parts) != 3 || parts[2] != "HTTP/1.1" {return {status = 400}}
	method, target := parts[0], parts[1]
	if target != "/api/local/session" &&
	   target != "/api/local/discover" &&
	   target != "/api/local/capture" &&
	   target != "/api/local/cancel" {return {status = 404}}
	get := target == "/api/local/session"
	if get && method != "GET" || !get && method != "POST" {return {status = 405}}
	headers := make(map[string]string)
	for line in lines[1:] {
		colon := strings.index_byte(line, ':')
		if colon <= 0 || line[0] == ' ' || line[0] == '\t' {return {status = 400}}
		name, value := strings.to_lower(line[:colon]), strings.trim_space(line[colon + 1:])
		for c in name {if !(c >= 'a' && c <= 'z' || c == '-') {return {status = 400}}}
		for c in value {if c < 32 || c == 127 {return {status = 400}}}
		if _, exists := headers[name]; exists {return {status = 400}}; headers[name] = value
	}
	if headers["host"] != host || headers["transfer-encoding"] != "" {return {status = 403}}
	if supplied, exists := headers["origin"]; exists && supplied != origin {return {status = 403}}
	if site, exists := headers["sec-fetch-site"];
	   exists && site != "same-origin" && site != "none" {return {status = 403}}
	length := 0
	if supplied, exists := headers["content-length"];
	   exists {value, ok := decimal(supplied, 4096); if !ok {return {status = 413}}; length = value}
	if get {
		if length != 0 {return {status = 400}}
	} else {
		if headers["origin"] != origin ||
		   token == "" ||
		   headers["x-sourcegrove-token"] != token {return {status = 403}}
		if headers["content-type"] != "application/json" || length == 0 {return {status = 400}}
	}
	return {method, target, length, 200}
}
