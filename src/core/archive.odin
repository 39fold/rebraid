package browser_core

import "core:archive"
import "core:archive/tar"
import "core:bytes"
import "core:slice"
import "core:strings"

MAX_ARCHIVE_BYTES :: MAX_LIBRARY_BYTES + 12 << 20

export_archive :: proc(state: ^State) -> (string, string) {
	_, error := view(state)
	if error != "" {return "", error}
	buffer: bytes.Buffer
	bytes.buffer_init_allocator(&buffer, 0, state.bytes + 1 << 20)
	writer: tar.Writer
	if tar.create_from_stream(&writer, bytes.buffer_to_stream(&buffer), {deterministic = true}) !=
	   nil {return "", "Could not prepare the backup"}
	defer tar.close(&writer)
	paths := make([dynamic]string, 0, len(state.files))
	for path in state.files {append(&paths, path)}
	slice.sort(paths[:])
	for path in paths {
		data := state.files[path]
		info := archive.File_Info {
			path = path,
			type = .Regular,
			size = i64(len(data)),
		}
		if tar.write_entry(&writer, info, transmute([]u8)data) !=
		   nil {return "", "Could not write the complete backup"}
	}
	if tar.commit(&writer) != nil {return "", "Could not finish the backup"}
	return string(bytes.buffer_to_bytes(&buffer)), ""
}

// The caller uses a separate kernel instance: failure never changes the open library.
import_archive :: proc(state: ^State, data: []u8) -> string {
	if len(state.files) != 0 ||
	   len(data) > MAX_ARCHIVE_BYTES {return "Open this backup in an empty preview"}
	reader: tar.Reader
	if tar.open_from_bytes(
		   &reader,
		   data,
		   {max_output_size = MAX_ARCHIVE_BYTES, max_memory = 32 << 20},
	   ) !=
	   nil {return "Choose a complete Sourcegrove tar backup"}
	defer tar.close(&reader)
	iterator := tar.iterator_create(&reader)
	defer tar.iterator_destroy(&iterator)
	for info in tar.iterate(&iterator) {
		path := info.path
		if strings.has_prefix(path, "./") {path = path[2:]}
		if info.type == .Directory {
			if strings.has_suffix(path, "/") {path = path[:len(path) - 1]}
			if path == "." || path == "" {continue}
			for part in strings.split(path, "/") {if part == "" || part == "." || part == ".." || strings.contains_any(part, "\\:") {return "The backup contains an unsafe directory"}}
			if strings.has_prefix(path, "/") {return "The backup contains an unsafe directory"}
			continue
		}
		if info.type != .Regular ||
		   info.size <= 0 ||
		   info.size > MAX_FILE_BYTES ||
		   !valid_path(path) {return "The backup contains an unsupported file, link or path"}
		if state.bytes + int(info.size) >
		   MAX_LIBRARY_BYTES {return "The backup exceeds the 128 MiB portable-data bound"}
		content := make([dynamic]u8)
		if tar.extract_current(&iterator, &content) != nil ||
		   len(content) != int(info.size) {return "The backup has an incomplete file"}
		if !load_file(
			state,
			path,
			string(content[:]),
		) {return "The backup contains a duplicate file or exceeds its limits"}
	}
	_, tar_error := tar.iterator_error(&iterator)
	if tar_error != nil {return "The backup is damaged or incomplete"}
	if len(state.files) == 0 {return "The backup contains no library"}
	_, error := view(state)
	return error
}
