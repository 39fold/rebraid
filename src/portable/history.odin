package graph_portable

import model "../model"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

Optional_Text :: union {
	string,
}
Write :: struct {
	path:          string,
	before, after: Optional_Text,
}
Operation :: struct {
	id, kind:   string,
	created_at: string `json:"createdAt"`,
	review_id:  string `json:"reviewId"`,
	undoes:     Optional_Text,
	writes:     []Write,
}
WRITER_RECORD_BYTES :: 1 << 20
WRITER_OPERATION_BYTES :: 4 << 20

writer_record_path :: proc(path: string) -> bool {
	if strings.has_prefix(path, "notes/") &&
	   strings.has_suffix(path, ".md") &&
	   len(path) == 45 {return uuid(path[6:len(path) - 3])}
	if strings.has_prefix(path, "reviews/") &&
	   strings.has_suffix(path, ".json") &&
	   len(path) == 49 {return uuid(path[8:len(path) - 5])}
	return false
}

writer_image_valid :: proc(image: Optional_Text) -> bool {
	if image == nil {return true}
	text := image.(string)
	if len(text) == 0 || len(text) > WRITER_RECORD_BYTES {return false}
	_, valid := model.utf16_length(text)
	return valid
}

writer_operation_shape :: proc(op: Operation) -> string {
	if !uuid(op.id) ||
	   !uuid(op.review_id) ||
	   (op.kind != "apply" &&
			   op.kind != "undo" &&
			   op.kind != "reject") {return "Invalid portable operation identity or kind"}
	if !iso_timestamp(
		op.created_at,
	) {return "Portable operation time must be a valid UTC timestamp"}
	if op.kind == "undo" {
		id, present := op.undoes.(string)
		if !present || !uuid(id) {return "Undo operation must identify the original operation"}
	} else if op.undoes != nil {return "Only undo operations may identify an undone operation"}
	if len(op.writes) == 0 ||
	   len(op.writes) > 13 {return "Portable operation must contain 1–13 record writes"}
	seen := make(map[string]bool)
	for write in op.writes {
		if !writer_record_path(write.path) ||
		   seen[write.path] {return "Portable operation contains an unsafe or duplicate target"}
		if !writer_image_valid(write.before) ||
		   !writer_image_valid(
				   write.after,
			   ) {return "Portable operation images must be valid UTF-8 of at most 1 MiB"}
		if write.before == nil &&
		   write.after ==
			   nil {return "Portable operation cannot contain an absent-to-absent write"}
		if op.kind == "reject" &&
		   !strings.has_prefix(
				   write.path,
				   "reviews/",
			   ) {return "Rejection operations may change only review records"}
		seen[write.path] = true
	}
	return ""
}

writer_json_image :: proc(image: Optional_Text) -> json.Value {
	if image == nil {return json.Null(nil)}
	return image.(string)
}

writer_encode_operation :: proc(op: Operation) -> (string, string) {
	if error := writer_operation_shape(op); error != "" {return "", error}
	o := make(json.Object)
	o["id"] =
		op.id; o["kind"] = op.kind; o["createdAt"] = op.created_at; o["reviewId"] = op.review_id
	o["undoes"] = writer_json_image(op.undoes)
	writes := make(json.Array)
	for write in op.writes {
		item := make(json.Object)
		item["path"] =
			write.path; item["before"] = writer_json_image(write.before); item["after"] = writer_json_image(write.after)
		append(&writes, item)
	}
	o["writes"] = writes
	bytes, error := json.marshal(
		o,
		{spec = .JSON, pretty = true, use_spaces = true, spaces = 2, sort_maps_by_key = true},
	)
	if error != nil ||
	   len(bytes) + 1 >
		   WRITER_OPERATION_BYTES {return "", "Portable operation exceeds the 4 MiB bound or cannot be encoded"}
	return fmt.aprintf("%s\n", string(bytes)), ""
}

writer_decode_image :: proc(o: json.Object, key: string) -> (Optional_Text, bool) {
	value, present := o[key]
	if !present {return nil, false}
	if _, is_null := value.(json.Null); is_null {return nil, true}
	text, typed := value.(string)
	if !typed || !writer_image_valid(Optional_Text(text)) {return nil, false}
	return text, true
}

writer_decode_operation :: proc(raw: string) -> (op: Operation, error: string) {
	if len(raw) > WRITER_OPERATION_BYTES {return op, "Portable operation exceeds 4 MiB"}
	value, parse_error := model.parse_json(raw)
	o, object_ok := value.(json.Object)
	if parse_error != "" || !object_ok {return op, "Portable operation is not valid bounded JSON"}
	if shape_error := review_keys(o, "id|kind|createdAt|reviewId|undoes|writes", "operation");
	   shape_error != "" {return op, shape_error}
	var_ok: bool
	op.id, var_ok = o["id"].(string); if !var_ok {return op, "Invalid operation ID"}
	op.kind, var_ok = o["kind"].(string); if !var_ok {return op, "Invalid operation kind"}
	op.created_at, var_ok = o["createdAt"].(string); if !var_ok {return op, "Invalid operation time"}
	op.review_id, var_ok = o["reviewId"].(string); if !var_ok {return op, "Invalid operation review ID"}
	if v, present := o["undoes"];
	   !present {return op, "Missing operation undo identity"} else if _, is_null := v.(json.Null); !is_null {
		id, id_ok := v.(string)
		if !id_ok {return op, "Invalid operation undo identity"}
		op.undoes = id
	}
	items, items_ok := array(o, "writes", 13)
	if !items_ok {return op, "Invalid portable operation writes"}
	op.writes = make([]Write, len(items))
	for item, index in items {
		write, write_ok := item.(json.Object)
		if !write_ok {return op, "Invalid portable write"}
		if shape_error := review_keys(write, "path|before|after", "write");
		   shape_error != "" {return op, shape_error}
		path, path_ok := write["path"].(string)
		before, before_ok := writer_decode_image(write, "before")
		after, after_ok := writer_decode_image(write, "after")
		if !path_ok || !before_ok || !after_ok {return op, "Invalid portable write path or images"}
		op.writes[index] = {
			path   = path,
			before = before,
			after  = after,
		}
	}
	return op, writer_operation_shape(op)
}
