package browser_core

import "core:archive"
import "core:archive/tar"
import "core:bytes"
import "core:slice"
import "core:strings"

MAX_ARCHIVE_BYTES :: MAX_LIBRARY_BYTES + 12 << 20

// Keep filenames portable even for titles with separators or reserved names.
// The UUID distinguishes titles which produce the same slug.
markdown_name :: proc(title, id: string) -> string {
	slug := make([dynamic]u8)
	for c in transmute([]u8)title {
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {
			append(&slug, c)
		} else if len(slug) > 0 && slug[len(slug) - 1] != '-' {
			append(&slug, '-')
		}
		if len(slug) == 56 {break}
	}
	name := strings.trim_right(string(slug[:]), "-")
	return join("Wiki/", name if name != "" else "Page", "-", id, ".md")
}

export_archive :: proc(state: ^State, wiki_only := false) -> (string, string) {
	loaded, error := view(state)
	if error != "" {return "", error}
	if wiki_only && len(loaded.pages) == 0 {return "", "Publish a Wiki page before exporting Markdown"}
	entries := state.files
	size := state.bytes
	if wiki_only {
		entries = make(map[string]string)
		size = 0
		for page in loaded.pages {
			data := state.files[note_path(page.node.id)]
			entries[markdown_name(page.node.title, page.node.id)] = data
			size += len(data)
		}
	}
	buffer: bytes.Buffer
	bytes.buffer_init_allocator(&buffer, 0, size + 1 << 20)
	writer: tar.Writer
	if tar.create_from_stream(&writer, bytes.buffer_to_stream(&buffer), {deterministic = true}) !=
	   nil {return "", "Could not prepare the backup"}
	defer tar.close(&writer)
	paths := make([dynamic]string, 0, len(entries))
	for path in entries {append(&paths, path)}
	slice.sort(paths[:])
	for path in paths {
		data := entries[path]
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
	   nil {return "Choose a complete Rebraid tar backup"}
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
