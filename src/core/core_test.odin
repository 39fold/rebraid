#+test
package browser_core

import portable "../portable"
import "core:encoding/json"
import "core:mem"
import "core:testing"

@(test)
prepared_files_survive_command_arena_reset_without_publishing_early :: proc(t: ^testing.T) {
	state: State
	init(&state)
	defer destroy(&state)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	raw := run(
		&state,
		`{"op":"init","id":"11111111-1111-4111-8111-111111111111","vaultId":"22222222-2222-4222-8222-222222222222","now":"2026-12-04T12:00:00.000Z","title":"Synthetic"}`,
	)
	root, error := object(raw)
	testing.expect(t, error == "" && root["ok"].(bool))
	testing.expect(t, len(state.files) == 0 && state.pending != "")
	mem.dynamic_arena_reset(&arena)
	raw = run(&state, `{"op":"commit","id":"11111111-1111-4111-8111-111111111111","revision":1}`)
	root, error = object(raw)
	testing.expect(t, error == "" && root["ok"].(bool))
	mem.dynamic_arena_reset(&arena)
	loaded, load_error := view(&state)
	testing.expect(t, load_error == "" && loaded.title == "Synthetic" && state.revision == 1)
	manifest, manifest_error := file_object(&state, "vault.json")
	testing.expect(t, manifest_error == "" && text(manifest["application"]) == "rebraid")
	archive, archive_error := export_archive(&state)
	testing.expect(t, archive_error == "" && len(archive) > 1024)
	preview: State
	context.allocator = state.allocator
	init(&preview)
	defer destroy(&preview)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	testing.expect(t, import_archive(&preview, transmute([]u8)archive) == "")
	testing.expect(t, preview.files["vault.json"] == state.files["vault.json"])
	mem.dynamic_arena_reset(&arena)
	_, load_error = view(&preview)
	testing.expect(t, load_error == "")
}

@(test)
format_2_libraries_must_identify_rebraid :: proc(t: ^testing.T) {
	state: State
	init(&state); defer destroy(&state)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	manifest := `{"formatVersion":2,"application":"other","vaultId":"22222222-2222-4222-8222-222222222222"}`
	testing.expect(t, load_file(&state, "vault.json", manifest))
	testing.expect(t, load_file(&state, "schema.md", POLICY))
	_, error := view(&state)
	testing.expect(t, error != "")
}

@(test)
projected_invalid_history_or_cross_library_write_cannot_mutate_live_files :: proc(t: ^testing.T) {
	state: State
	init(&state)
	defer destroy(&state)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	testing.expect(t, !load_file(&state, "../vault.json", "secret"))
	manifest := `{"formatVersion":2,"application":"rebraid","vaultId":"22222222-2222-4222-8222-222222222222","createdAt":"2026-12-04T12:00:00.000Z"}`
	testing.expect(t, load_file(&state, "vault.json", manifest))
	testing.expect(t, load_file(&state, "schema.md", POLICY))
	command, _ := object(
		`{"id":"11111111-1111-4111-8111-111111111111","vaultId":"22222222-2222-4222-8222-222222222222","now":"2026-12-04T12:00:00.000Z"}`,
	)
	writes := make(json.Array)
	write(&state, &writes, "history/11111111-1111-4111-8111-111111111111.json", `{"writes":false}`)
	result := plan(&state, command, writes, true)
	testing.expect(t, !result["ok"].(bool) && state.pending == "" && len(state.files) == 2)
	writes = make(json.Array)
	write(&state, &writes, "schema.md", POLICY + "\n")
	command["vaultId"] = "33333333-3333-4333-8333-333333333333"
	result = plan(&state, command, writes, true)
	testing.expect(
		t,
		!result["ok"].(bool) && state.pending == "" && state.files["schema.md"] == POLICY,
	)
	testing.expect(t, portable.digest(state.files["vault.json"]) == portable.digest(manifest))
}
