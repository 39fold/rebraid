#+test
package graph_portable

import model "../model"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

@(test)
portable_unicode_page_rendering_retains_canonical_bytes_and_citations :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	value, parse_error := model.parse_json(
		`{"title":"Research 🧭","type":"concept","body":"Supported 😀 claim.","tags":[],"links":[],"citations":[{"sourceHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","start":1,"end":3,"quote":"😀","claim":"Supported 😀 claim."}],"relationships":[]}`,
	)
	testing.expect(t, parse_error == "")
	fields := value.(json.Object)
	raw, render_error := review_render_fields(fields)
	testing.expect(t, render_error == "")
	page, ok, page_error := parse_page_detailed(raw, "11111111-1111-4111-8111-111111111111")
	testing.expect(
		t,
		ok &&
		page_error == "" &&
		page.node.body == "Supported 😀 claim." &&
		len(page.node.citations) == 1,
	)
	testing.expect(
		t,
		page.node.citations[0].quote == "😀" &&
		page.node.citations[0].start.(i64) == 1 &&
		page.node.citations[0].end.(i64) == 3,
	)
	canonical, canonical_error := review_page(page.fields)
	testing.expect(t, canonical_error == "")
	again, _ := review_render_fields(canonical.fields)
	testing.expect(t, raw == again && digest(raw) == digest(again))
	fields["unsupported"] = "injected"
	_, shape_error := review_page(fields)
	testing.expect(t, shape_error != "")
}

@(test)
portable_history_rejects_unsafe_paths_and_preserves_before_images :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	op := Operation {
		id         = "11111111-1111-4111-8111-111111111111",
		review_id  = "22222222-2222-4222-8222-222222222222",
		kind       = "apply",
		created_at = "2026-12-04T12:00:00.000Z",
		writes     = []Write {
			{
				path = "notes/33333333-3333-4333-8333-333333333333.md",
				before = "Original 😀\r\n",
				after = "Reviewed 😀\n",
			},
		},
	}
	raw, error := writer_encode_operation(op)
	testing.expect(t, error == "")
	readback, read_error := writer_decode_operation(raw)
	testing.expect(
		t,
		read_error == "" &&
		readback.writes[0].before.(string) == "Original 😀\r\n" &&
		readback.writes[0].after.(string) == "Reviewed 😀\n",
	)
	bad, _ := strings.replace_all(raw, "notes/33333333", "../notes/33333333")
	_, unsafe_error := writer_decode_operation(bad)
	testing.expect(t, unsafe_error != "")
	op.writes = []Write{op.writes[0], op.writes[0]}
	_, duplicate_error := writer_encode_operation(op)
	testing.expect(t, duplicate_error != "")
}

@(test)
portable_utf16_boundaries_never_split_a_surrogate_pair :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	quote, valid := utf16_slice("A😀中文B", 1, 3)
	testing.expect(t, valid && quote == "😀")
	_, split := utf16_slice("A😀中文B", 2, 3)
	testing.expect(t, !split)
	_, outside := utf16_slice("A😀中文B", 1, 99)
	testing.expect(t, !outside)
}
