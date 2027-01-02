package main

import kernel "../core"
import "base:runtime"
import "core:mem"

arena: mem.Dynamic_Arena
input: []u8
output: string
store: kernel.State

main :: proc() {mem.dynamic_arena_init(&arena); kernel.init(&store)}

@(export)
request_alloc :: proc "c" (size: u32) -> rawptr {
	context = runtime.default_context()
	if size == 0 || size > kernel.MAX_ARCHIVE_BYTES {return nil}
	delete(input)
	input = make([]u8, int(size))
	return raw_data(input)
}

@(export)
request_run :: proc "c" (size: u32) -> rawptr {
	context = runtime.default_context()
	mem.dynamic_arena_reset(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	if int(size) >
	   len(
		   input,
	   ) {output = `{"ok":false,"error":"Invalid request buffer"}`; return raw_data(output)}
	output = kernel.run(&store, string(input[:size]))
	return raw_data(output)
}

@(export)
response_size :: proc "c" () -> u32 {return u32(len(output))}

@(export)
library_reset :: proc "c" (revision: f64) {
	context = runtime.default_context()
	kernel.destroy(&store)
	kernel.init(&store, i64(revision))
}

@(export)
library_file :: proc "c" (path_size, data_size: u32) -> i32 {
	context = runtime.default_context()
	if path_size > 240 ||
	   data_size > kernel.MAX_FILE_BYTES ||
	   int(path_size) + int(data_size) > len(input) {return 0}
	return(
		1 if kernel.load_file(&store, string(input[:path_size]), string(input[path_size:path_size + data_size])) else 0 \
	)
}

@(export)
archive_export :: proc "c" (wiki_only: u32) -> rawptr {
	context = runtime.default_context()
	mem.dynamic_arena_reset(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	data, error := kernel.export_archive(&store, wiki_only == 1)
	output = data
	if error != "" {output = ""}
	return raw_data(output)
}

@(export)
file_read :: proc "c" (size: u32) -> rawptr {
	if int(size) > len(input) {output = ""; return nil}
	output = store.files[string(input[:size])]
	return raw_data(output)
}

@(export)
archive_import :: proc "c" (size: u32) -> rawptr {
	context = runtime.default_context()
	mem.dynamic_arena_reset(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	if int(size) >
	   len(input) {output = kernel.encode(kernel.failure("Invalid backup buffer"))} else {
		error := kernel.import_archive(&store, input[:size])
		output = kernel.encode(kernel.failure(error) if error != "" else kernel.success(true))
	}
	return raw_data(output)
}
