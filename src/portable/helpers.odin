package graph_portable

import model "../model"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:math"
import "core:strings"
import "core:time"
import dt "core:time/datetime"

Page :: struct {
	node:                     model.Node,
	fields:                   json.Object,
	links:                    []string,
	legacy_hash, legacy_body: string,
}

digest :: proc(text: string) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)text)
	bytes: [32]u8
	sha2.final(&ctx, bytes[:])
	result := make([]u8, 64)
	alphabet := "0123456789abcdef"
	for byte, i in bytes {result[2 * i] = alphabet[byte >> 4]; result[2 * i + 1] = alphabet[byte & 15]}
	return string(result)
}
normalize :: proc(input: string) -> string {
	text, _ := strings.replace_all(input, "\r\n", "\n")
	text, _ = strings.replace_all(text, "\r", "\n")
	start, end := 0, len(text)
	for r, i in text {if !model.js_whitespace(r) {start = i; break}; start = i + rune_bytes(r)}
	for r, i in text {if !model.js_whitespace(r) {end = i + rune_bytes(r)}}
	if start >= end {return ""}
	return text[start:end]
}
rune_bytes :: proc(r: rune) -> int {return(
		1 if r < 0x80 else 2 if r < 0x800 else 3 if r < 0x10000 else 4 \
	)}
field :: proc(o: json.Object, key: string, maximum: i64, multiline := false) -> (string, bool) {
	text, ok := o[key].(string)
	if !ok {return "", false}
	text = normalize(text)
	copy := make(json.Object)
	copy[key] = text
	return model.text_field(copy, key, maximum, multiline = multiline)
}
integer :: proc(o: json.Object, key: string, minimum, maximum: i64) -> (i64, bool) {
	number, ok := o[key].(f64)
	if !ok ||
	   math.is_nan(number) ||
	   math.is_inf(number) ||
	   number < f64(minimum) ||
	   number > f64(maximum) ||
	   math.floor(number) != number {return 0, false}
	return i64(number), true
}
array :: proc(o: json.Object, key: string, maximum: int, optional := false) -> (json.Array, bool) {
	v, found := o[key]
	if optional && (!found || v == nil) {return nil, true}
	items, ok := v.(json.Array)
	return items, ok && len(items) <= maximum
}
uuid :: proc(text: string) -> bool {
	if len(text) != 36 {return false}
	for c, i in transmute([]u8)text {
		if i == 8 ||
		   i == 13 ||
		   i == 18 ||
		   i ==
			   23 {if c != '-' {return false}} else if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
	}
	return true
}
utf16_slice :: proc(text: string, start, end: i64) -> (string, bool) {
	a, a_ok := model.utf16_byte_offset(text, start)
	b, b_ok := model.utf16_byte_offset(text, end)
	if !a_ok || !b_ok || b < a {return "", false}
	return text[a:b], true
}
title_key :: proc(title: string) -> (string, bool) {
	for r in title {if r == 0x130 || r == 0x3a3 {return "", false}}
	return strings.to_lower(title), true
}

go_rfc3339 :: proc(value: string) -> bool {
	if len(value) < 20 ||
	   len(value) > 35 ||
	   value[4] != '-' ||
	   value[7] != '-' ||
	   value[10] != 'T' ||
	   value[13] != ':' ||
	   value[16] != ':' {return false}
	zone := len(value) - 1
	if value[zone] != 'Z' {
		zone = len(value) - 6
		if zone < 19 ||
		   (value[zone] != '+' && value[zone] != '-') ||
		   value[zone + 3] != ':' {return false}
		for i in zone + 1 ..< len(value) {if i != zone + 3 && (value[i] < '0' || value[i] > '9') {return false}}
		hour := int(value[zone + 1] - '0') * 10 + int(value[zone + 2] - '0')
		minute := int(value[zone + 4] - '0') * 10 + int(value[zone + 5] - '0')
		if hour > 23 || minute > 59 {return false}
	}
	if zone != 19 {
		if value[19] != '.' || zone < 21 || zone > 29 {return false}
		for i in 20 ..< zone {if value[i] < '0' || value[i] > '9' {return false}}
	}
	components, _, leap, consumed := time.iso8601_to_components(value)
	if consumed != len(value) || leap {return false}
	_, error := dt.components_to_datetime(
		components.year,
		components.month,
		components.day,
		components.hour,
		components.minute,
		components.second,
		components.nano,
	)
	return error == nil
}


source_text_field :: proc(value: json.Value, maximum: int) -> (string, bool) {
	object := make(json.Object); object["value"] = value
	return field(object, "value", i64(maximum))
}
