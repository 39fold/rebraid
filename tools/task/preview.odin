package rebraid_task

import local "../local"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:thread"
import "core:time"

PREVIEW_PATH :: "/preview/"
TEST_FILES :: []string{"index.html", "suite.js"}
Asset :: struct {
	body, media: string,
}
Request :: struct {
	target: string,
	head:   bool,
	status: int,
}
Connection :: struct {
	socket:       net.TCP_Socket,
	assets:       ^map[string]Asset,
	host, origin: string,
	local:        ^local.Server,
}

decimal :: proc(value: string, maximum: int) -> (int, bool) {
	if value == "" {return 0, false}
	result := 0
	for c in value {if c < '0' || c > '9' || result > (maximum - int(c - '0')) / 10 {return 0, false}; result = result * 10 + int(c - '0')}
	return result, result <= maximum
}
parse_request :: proc(raw, host, origin: string) -> Request {
	if len(raw) > 16384 || !strings.has_suffix(raw, "\r\n\r\n") {return {status = 400}}
	lines := strings.split(raw[:len(raw) - 4], "\r\n")
	if len(lines) < 2 {return {status = 400}}
	parts := strings.split(lines[0], " ")
	if len(parts) != 3 || parts[2] != "HTTP/1.1" || len(parts[1]) > 512 {return {status = 400}}
	if parts[0] != "GET" && parts[0] != "HEAD" {return {status = 405}}
	target := parts[1]
	if !strings.has_prefix(target, "/") ||
	   strings.contains_any(target, "\\#%") ||
	   strings.contains(target, "..") {return {status = 400}}
	if query := strings.index_byte(target, '?'); query >= 0 {target = target[:query]}
	// Each relative asset URL must bypass older workers' exact root cache keys.
	if strings.has_prefix(target, PREVIEW_PATH) {target = target[len(PREVIEW_PATH) - 1:]}
	seen := make(map[string]bool)
	for line in lines[1:] {
		colon := strings.index_byte(line, ':')
		if colon <= 0 || line[0] == ' ' || line[0] == '\t' {return {status = 400}}
		name := strings.to_lower(line[:colon]); value := strings.trim_space(line[colon + 1:])
		for c in name {if !(c >= 'a' && c <= 'z' || c == '-') {return {status = 400}}}
		for c in value {if c < 32 || c == 127 {return {status = 400}}}
		if seen[name] {return {status = 400}}; seen[name] = true
		if name == "host" && value != host {return {status = 403}}
		if name == "origin" && value != origin {return {status = 403}}
		if name == "transfer-encoding" ||
		   name == "content-length" && value != "0" {return {status = 400}}
	}
	if !seen["host"] {return {status = 403}}
	return {target = target, head = parts[0] == "HEAD", status = 200}
}
media_type :: proc(name: string) -> string {
	if strings.has_suffix(name, ".html") {return "text/html; charset=utf-8"}
	if strings.has_suffix(name, ".js") || strings.has_suffix(name, ".mjs") {return "text/javascript; charset=utf-8"}
	if strings.has_suffix(name, ".css") {return "text/css; charset=utf-8"}
	if strings.has_suffix(name, ".svg") {return "image/svg+xml"}
	if strings.has_suffix(name, ".wasm") {return "application/wasm"}
	if strings.has_suffix(name, ".json") {return "application/json"}
	return "text/plain; charset=utf-8"
}
load_assets :: proc(root: string, tests: bool) -> (map[string]Asset, string) {
	assets := make(map[string]Asset)
	names := make(
		[dynamic]string,
	); append(&names, ..WEB_FILES); append(&names, "rebraid.wasm", "odin.js", "build-info.json", "LICENSE", "NOTICE.md")
	for name in NOTICES {if strings.has_prefix(name, "licenses/") {append(&names, name)}}
	if tests {for name in TEST_FILES {append(&names, cat("tests/", name))}}
	for name in names {
		body, error := read(path(root, "dist/browser", name))
		if error != "" {return nil, cat("Build first; cannot load asset: ", name)}
		assets[cat("/", name)] = {body, media_type(name)}
	}
	assets["/"] = assets["/index.html"]
	if tests {assets["/tests/"] = assets["/tests/index.html"]}
	return assets, ""
}
send_all :: proc(socket: net.TCP_Socket, value: string) -> bool {
	remaining := transmute([]u8)value
	for len(remaining) > 0 {
		n, error := net.send(socket, remaining)
		if error != nil || n <= 0 {return false}
		remaining = remaining[n:]
	}
	return true
}
handle_connection :: proc(task: thread.Task) {
	connection := (^Connection)(task.data)
	defer free(connection, os.heap_allocator())
	defer net.close(connection.socket)
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	if net.set_option(connection.socket, .Receive_Timeout, 5 * time.Second) != nil ||
	   net.set_option(connection.socket, .Send_Timeout, 5 * time.Second) != nil {return}
	buffer: [16384]u8
	used := 0; request: Request
	api_end := 0
	for used < len(buffer) {
		n, error := net.recv(connection.socket, buffer[used:])
		if error != nil || n == 0 {return}
		used += n
		if end := strings.index(string(buffer[:used]), "\r\n\r\n"); end >= 0 {
			if connection.local != nil &&
				   strings.has_prefix(string(buffer[:used]), "GET /api/local/") ||
			   connection.local != nil &&
				   strings.has_prefix(
					   string(buffer[:used]),
					   "POST /api/local/",
				   ) {api_end = end + 4; break}
			request = parse_request(
				string(buffer[:end + 4]),
				connection.host,
				connection.origin,
			); break
		}
	}
	if api_end != 0 {
		head := local.parse_head(
			string(buffer[:api_end]),
			connection.host,
			connection.origin,
			connection.local.token,
		)
		response := local.failure(head.status, "Local retrieval request refused")
		if head.status == 200 {
			if head.target == "/api/local/session" {response = local.encoded_response(200, struct {
						ok:     bool,
						result: struct {
							token:         string,
							formatVersion: int,
						},
					}{true, {connection.local.token, 1}})} else {
				body := make(
					[]u8,
					head.length,
				); initial := min(used - api_end, head.length); copy(body, buffer[api_end:api_end + initial]); received := initial
				for received <
				    len(
					    body,
				    ) {n, receive_error := net.recv(connection.socket, body[received:]); if receive_error != nil || n == 0 {break}; received += n}
				if received != len(body) ||
				   used - api_end >
					   head.length {response = local.failure(400, "Incomplete local retrieval request")} else {response = local.retrieve(connection.local, strings.trim_prefix(head.target, "/api/local/"), string(body))}
			}
		}
		headers := fmt.aprintf(
			"HTTP/1.1 %d Local retrieval\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nCross-Origin-Resource-Policy: same-origin\r\n\r\n",
			response.status,
			len(response.body),
		)
		if send_all(
			connection.socket,
			headers,
		) {send_all(connection.socket, response.body)}; return
	}
	if request.status == 0 {request.status = 431}
	asset := Asset {
		body  = "Request refused\n",
		media = "text/plain; charset=utf-8",
	}
	if request.status == 200 {
		found: bool
		asset, found = connection.assets^[request.target]
		if !found {request.status = 404; asset = {"Not found\n", "text/plain; charset=utf-8"}}
	}
	reason := "OK"
	switch request.status {case 400:
		reason = "Bad Request"; case 403:
		reason = "Forbidden"; case 404:
		reason = "Not Found"; case 405:
		reason = "Method Not Allowed"; case 431:
		reason = "Request Header Fields Too Large"}
	head := fmt.aprintf(
		"HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n",
		request.status,
		reason,
		asset.media,
		len(asset.body),
	)
	if send_all(connection.socket, head) && !request.head {send_all(connection.socket, asset.body)}
}
serve :: proc(root: string, port: int, tests: bool, helper_work := "") -> bool {
	assets, error := load_assets(root, tests)
	if error != "" {fmt.eprintln(error); return false}
	ip, _ := net.parse_ip4_address("127.0.0.1")
	socket, listen_error := net.listen_tcp({address = ip, port = port})
	if listen_error !=
	   nil {fmt.eprintln("Cannot start loopback preview:", listen_error); return false}
	defer net.close(socket)
	bound, bound_error := net.bound_endpoint(socket)
	if bound_error != nil {return false}
	host := fmt.aprintf("127.0.0.1:%d", bound.port); origin := cat("http://", host)
	fmt.println("Open", cat(origin, "/tests/" if tests else PREVIEW_PATH))
	if tests {fmt.println("Use a private browser window. The suite refuses a non-empty library and never calls a model.")}
	helper: local.Server
	if helper_work != "" {
		wrapper, wrapper_error := os.get_executable_path(context.allocator)
		if wrapper_error != nil {return false}
		local.initialize(&helper, helper_work, wrapper, "yt-dlp")
		fmt.println(
			"Optional local yt-dlp helper enabled. Requests go directly to YouTube; no account cookies or remote relays. Ctrl+C stops it.",
		)
	} else {fmt.println(
			"Static development preview only; Ctrl+C stops it. No vault or model server is hosted.",
		)}
	pool: thread.Pool
	thread.pool_init(&pool, os.heap_allocator(), 8)
	thread.pool_start(&pool)
	defer {thread.pool_finish(&pool); thread.pool_join(&pool); thread.pool_destroy(&pool)}
	outstanding := 0
	for {
		for {
			_, done := thread.pool_pop_done(&pool)
			if !done {break}; outstanding -= 1
		}
		if outstanding >= 16 {time.sleep(2 * time.Millisecond); continue}
		client, _, accept_error := net.accept_tcp(socket)
		if accept_error != nil {fmt.eprintln("Preview accept failed:", accept_error); return false}
		connection := new(Connection, os.heap_allocator())
		connection^ = {
			socket = client,
			assets = &assets,
			host   = host,
			origin = origin,
			local  = &helper if helper_work != "" else nil,
		}
		thread.pool_add_task(&pool, os.heap_allocator(), handle_connection, connection)
		outstanding += 1
	}
}
