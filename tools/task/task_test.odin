#+test
package rebraid_task

import "core:mem"
import "core:strings"
import "core:testing"

@(test)
html_dependencies_are_in_the_packaged_static_allowlist :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	html :: #load("../../web/index.html", string)
	for attribute in ([]string{`href="./`, `src="./`}) {
		for reference in strings.split(html, attribute)[1:] {
			end := strings.index_byte(reference, '"')
			testing.expect(t, end > 0)
			if end <= 0 {continue}
			// SVG fragment identifiers select part of the file after download.
			if fragment := strings.index_byte(reference[:end], '#'); fragment >= 0 {end = fragment}
			found := false
			for name in WEB_FILES {if name == reference[:end] {found = true; break}}
			testing.expect(t, found, "HTML asset absent from build and preview allowlist")
		}
	}
}

@(test)
preview_accepts_only_bounded_same_origin_static_requests :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	host, origin := "127.0.0.1:8080", "http://127.0.0.1:8080"
	for name in ([]string{"", "index.html", "app.js", "style.css", "logo.svg", "worker.js", "rebraid.wasm"}) {
		raw := cat("GET /preview/", name, " HTTP/1.1\r\nHost: ", host, "\r\n\r\n")
		request := parse_request(raw, host, origin)
		testing.expect(t, request.status == 200 && request.target == cat("/", name))
	}
	valid := parse_request(
		"GET /rebraid.wasm HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n",
		host,
		origin,
	)
	testing.expect(t, valid.status == 200 && valid.target == "/rebraid.wasm" && !valid.head)
	head := parse_request(
		"HEAD /index.html?cache=one HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n",
		host,
		origin,
	)
	testing.expect(t, head.status == 200 && head.head && head.target == "/index.html")
	for request in ([]string{"GET /preview/../LICENSE HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n", "GET /../LICENSE HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n", "GET /%2e%2e/LICENSE HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n", "GET / HTTP/1.1\r\nHost: attacker.invalid\r\n\r\n", "GET / HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: https://attacker.invalid\r\n\r\n", "GET / HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nHost: 127.0.0.1:8080\r\n\r\n", "GET / HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nTransfer-Encoding: chunked\r\n\r\n", "GET / HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nContent-Length: 1\r\n\r\n", "GET / HTTP/1.1\r\n\r\n"}) {testing.expect(t, parse_request(request, host, origin).status != 200)}
	testing.expect(
		t,
		parse_request("POST / HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n", host, origin).status ==
		405,
	)
	testing.expect(t, media_type("rebraid.wasm") == "application/wasm")
	testing.expect(t, media_type("sqlite3.mjs") == "text/javascript; charset=utf-8")
}

@(test)
tool_checksums_and_port_bounds_are_platform_independent :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	testing.expect(
		t,
		digest("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
	)
	for text in ([]string{"65536", "-1", "not-a-port", "999999999999999999999999"}) {_, valid := decimal(text, 65535); testing.expect(t, !valid)}
	port, valid := decimal("8080", 65535)
	testing.expect(t, valid && port == 8080)
}
