#+test
package graph_model

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

DEMO_TEST :: #load("demo.json", string)
MINIMAL :: `{"formatVersion":1,"title":"研究😀","nodes":[{"id":"a","title":"A","type":"concept","body":"","citations":[]},{"id":"b","title":"B","type":"entity","body":"","citations":[]}],"edges":[{"from":"a","to":"a","type":"wiki_link","explanation":"","significance":"","stale":false}]}`

@(test)
demo_and_cycles_preserve_data :: proc(t: ^testing.T) {
	loaded := decode(DEMO_TEST)
	defer destroy(&loaded)
	testing.expect(t, loaded.error == "")
	testing.expect(t, len(loaded.snapshot.nodes) == 12)
	testing.expect(t, len(loaded.snapshot.edges) == 14)
	testing.expect(
		t,
		loaded.snapshot.nodes[0].citations[0].source_title ==
		"Synthetic teaching note: Feedback loops",
	)
	minimal := decode(MINIMAL)
	defer destroy(&minimal)
	testing.expect(t, minimal.error == "")
	testing.expect(t, minimal.snapshot.title == "研究😀")
	testing.expect(t, minimal.snapshot.edges[0].from_id == minimal.snapshot.edges[0].to_id)
}

@(test)
invalid_snapshot_domains_are_rejected :: proc(t: ^testing.T) {
	changes := [][2]string {
		{`"formatVersion":1`, `"formatVersion":2`},
		{`"formatVersion":1`, `"formatVersion":18446744073709551617`},
		{`"id":"b"`, `"id":"a"`},
		{`"id":"a"`, `"id":"../a"`},
		{`"id":"a"`, `"id":"a.b"`},
		{`"to":"a"`, `"to":"missing"`},
		{`"type":"concept"`, `"type":"unknown"`},
		{`"type":"wiki_link"`, `"type":"unknown"`},
		{`"stale":false`, `"stale":"false"`},
		{`"citations":[]`, `"citations":null`},
		{`"title":"A"`, `"title":"\ud800"`},
		{`"title":"A"`, `"title":"\ufeff"`},
		{`"title":"研究😀"`, `"title":"\ufeff"`},
		{`"body":""`, `"body":"\u0001"`},
	}
	for change in changes {
		raw, allocated := strings.replace(MINIMAL, change[0], change[1], 1)
		loaded := decode(raw)
		testing.expect(t, loaded.error != "")
		destroy(&loaded)
		if allocated {delete(raw)}
	}
	invalid := []string {
		`{"formatVersion":1,"title":"T","nodes":[],"edges":[],"extra":1e309}`,
		`{"formatVersion":1,"title":"T","nodes":[],"edges":[]} null`,
		`{"formatVersion":1,"title":"T","nodes":[{"id":"partial"}`,
		"\xff",
		`null`,
	}
	for raw in invalid {
		loaded := decode(raw)
		testing.expect(t, loaded.error != "")
		destroy(&loaded)
	}
}

@(test)
node_body_bound_counts_utf16_units :: proc(t: ^testing.T) {
	for count in 10_000 ..< 10_002 {
		body := strings.repeat("😀", count)
		encoded_body, encode_error := json.marshal(body)
		testing.expect(t, encode_error == nil)
		replacement := fmt.aprintf("\"body\":%s", string(encoded_body))
		raw, allocated := strings.replace(MINIMAL, `"body":""`, replacement, 1)
		loaded := decode(raw)
		testing.expect(t, (loaded.error == "") == (count == 10_000))
		destroy(&loaded)
		if allocated {delete(raw)}
		delete(replacement)
		delete(encoded_body)
		delete(body)
	}
}

@(test)
node_and_edge_limits_are_enforced :: proc(t: ^testing.T) {
	for count in MAX_NODES ..< MAX_NODES + 2 {
		nodes := make([]Node, count)
		for &node, i in nodes {
			node.id = fmt.aprintf("node%d", i)
			node.title = "Page"
			node.kind = "concept"
			node.citations = make([]Citation, 0)
		}
		snapshot := Snapshot {
			format_version = 1,
			title          = "Bounded graph",
			nodes          = nodes,
			edges          = make([]Edge, 0),
		}
		encoded, err := json.marshal(snapshot)
		testing.expect(t, err == nil)
		loaded := decode(string(encoded))
		testing.expect(t, (loaded.error == "") == (count == MAX_NODES))
		destroy(&loaded)
		delete(encoded)
		for node in nodes {delete(node.id); delete(node.citations)}
		delete(nodes)
		delete(snapshot.edges)
	}
	for count in MAX_EDGES ..< MAX_EDGES + 2 {
		nodes := []Node{{id = "a", title = "A", kind = "concept", citations = make([]Citation, 0)}}
		edges := make([]Edge, count)
		for &edge in edges {edge = {
				from_id = "a",
				to_id   = "a",
				kind    = "wiki_link",
			}}
		encoded, err := json.marshal(
			Snapshot{format_version = 1, title = "Edges", nodes = nodes, edges = edges},
		)
		testing.expect(t, err == nil)
		loaded := decode(string(encoded))
		testing.expect(t, (loaded.error == "") == (count == MAX_EDGES))
		destroy(&loaded)
		delete(encoded)
		delete(nodes[0].citations)
		delete(edges)
	}
}

@(test)
html_data_escaping_and_one_pass_expansion :: proc(t: ^testing.T) {
	encoded :=
		`{"text":"</script><script>bad()</script>&研究😀{{CLIENT}}` + "\u2028\u2029" + `"}`
	escaped := escape_json_for_html(encoded)
	defer delete(escaped)
	testing.expect(t, !strings.contains(escaped, "<"))
	testing.expect(t, !strings.contains(escaped, ">"))
	testing.expect(t, !strings.contains(escaped, "&"))
	decoded, error := parse_json(escaped)
	defer json.destroy_value(decoded)
	testing.expect(t, error == "")
	object := decoded.(json.Object)
	testing.expect(
		t,
		object["text"].(string) ==
		"</script><script>bad()</script>&研究😀{{CLIENT}}\u2028\u2029",
	)
	template := `<style>{{STYLE}}</style><script id="graph-data" type="application/json">{{GRAPH_DATA}}</script><script>/*{{CLIENT}}*/</script>`
	html, html_error := render_html(template, "STYLE", "REAL_CLIENT", escaped)
	defer delete(html)
	testing.expect(t, html_error == "")
	testing.expect(t, strings.count(html, "REAL_CLIENT") == 1)
	testing.expect(t, strings.count(html, "{{CLIENT}}") == 1)
	testing.expect(t, strings.count(html, "<script") == 2)
	testing.expect(t, strings.count(html, "</script>") == 2)
	bad, bad_error := render_html("{{CLIENT}}", "", "", escaped)
	defer delete(bad)
	testing.expect(t, bad_error != "")
}

@(test)
json_depth_and_input_bounds :: proc(t: ^testing.T) {
	deep := make([dynamic]u8, 0, 20_001)
	for _ in 0 ..< 10_000 {append(&deep, '[')}
	append(&deep, '0')
	for _ in 0 ..< 10_000 {append(&deep, ']')}
	loaded := decode(string(deep[:]))
	testing.expect(t, loaded.error != "")
	destroy(&loaded)
	delete(deep)
	large := make([]u8, MAX_INPUT_BYTES + 1)
	loaded = decode(string(large))
	testing.expect(t, loaded.error != "")
	destroy(&loaded)
	delete(large)
}

@(test)
bom_only_source_title_is_not_readable_provenance :: proc(t: ^testing.T) {
	raw, allocated := strings.replace(
		DEMO_TEST,
		`"sourceTitle": "Synthetic teaching note: Feedback loops"`,
		`"sourceTitle": "\ufeff"`,
		1,
	)
	defer if allocated {delete(raw)}
	loaded := decode(raw)
	defer destroy(&loaded)
	testing.expect(t, loaded.error != "")
}
