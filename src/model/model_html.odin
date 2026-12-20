package graph_model

import "core:strings"

// Data is embedded only as JSON, never as executable JavaScript or HTML markup.
escape_json_for_html :: proc(encoded: string) -> string {
	builder: strings.Builder
	strings.builder_init(&builder)
	defer strings.builder_destroy(&builder)
	for r in encoded {
		switch r {
		case '<':
			strings.write_string(&builder, "\\u003c")
		case '>':
			strings.write_string(&builder, "\\u003e")
		case '&':
			strings.write_string(&builder, "\\u0026")
		case 0x2028:
			strings.write_string(&builder, "\\u2028")
		case 0x2029:
			strings.write_string(&builder, "\\u2029")
		case:
			strings.write_rune(&builder, r)
		}
	}
	return strings.clone(strings.to_string(builder))
}

// Expand the trusted template in one pass, so data containing a placeholder can
// never cause a second replacement pass to insert script/style content into it.
render_html :: proc(
	template, style, client, escaped_json: string,
) -> (
	html: string,
	error: string,
) {
	markers := []string{"{{GRAPH_DATA}}", "{{STYLE}}", "/*{{CLIENT}}*/"}
	replacements := []string{escaped_json, style, client}
	for marker in markers {
		if strings.count(template, marker) !=
		   1 {return "", "HTML template placeholders are invalid"}
	}
	builder: strings.Builder
	strings.builder_init(&builder)
	defer strings.builder_destroy(&builder)
	i := 0
	for i < len(template) {
		replaced := false
		for marker, j in markers {
			if strings.has_prefix(template[i:], marker) {
				strings.write_string(&builder, replacements[j])
				i += len(marker)
				replaced = true
				break
			}
		}
		if !replaced {strings.write_byte(&builder, template[i]); i += 1}
	}
	return strings.clone(strings.to_string(builder)), ""
}
