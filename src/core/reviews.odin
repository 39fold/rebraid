package browser_core

import portable "../portable"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

review_path :: proc(id: string) -> string {return join("reviews/", id, ".json")}
note_path :: proc(id: string) -> string {return join("notes/", id, ".md")}
page_id :: proc(seed: string) -> string {
	hash := portable.digest(seed)
	return fmt.aprintf(
		"%s-%s-4%s-8%s-%s",
		hash[:8],
		hash[8:12],
		hash[13:16],
		hash[17:20],
		hash[20:32],
	)
}
find_page :: proc(loaded: View, id: string) -> (portable.Page, bool) {
	for page in loaded.pages {if page.node.id == id {return page, true}}
	return {}, false
}
read_review :: proc(state: ^State, id: string) -> (portable.Review, string) {
	if !portable.uuid(id) {return {}, "Invalid review identity"}
	raw, found := state.files[review_path(id)]
	if !found {return {}, "This proposal is no longer in the library"}
	return portable.review_parse(raw, id)
}
// Restored copies can share the review ID and version but contain different
// edits. Bind mutations to the bytes the editor inspected, including choices.
pending_review :: proc(state: ^State, command: json.Object) -> (portable.Review, string) {
	review, error := read_review(state, text(command["reviewId"]))
	if error != "" {return {}, error}
	if review.status != "pending" ||
	   review.version != number(command["version"]) ||
	   text(command["reviewHash"]) != portable.digest(state.files[review_path(review.id)]) {
		return {},
			"The proposal changed. Your edits are kept; inspect the current saved version before continuing"
	}
	return review, ""
}
create_review :: proc(
	state: ^State,
	loaded: View,
	command: json.Object,
	kind: string,
	hashes, changes: json.Array,
	compilation: json.Object = nil,
) -> json.Object {
	id := text(command["id"])
	if _, present := state.files[review_path(id)];
	   present {return failure("This proposal identity is already saved; open the existing review")}
	root := obj(

	); root["id"], root["kind"], root["version"], root["status"], root["createdAt"] = id, kind, f64(1), "pending", command["now"]
	root["sourceHashes"], root["changes"] = hashes, changes
	draft := make(json.Array)
	for value in changes {item := obj(); item["decision"], item["body"] = "pending", value.(json.Object)["page"].(json.Object)["body"]; append(&draft, item)}
	root["draft"] = draft
	if compilation != nil {root["compilation"] = compilation}
	raw := join(encode(root), "\n")
	review, error := portable.review_parse(raw, id)
	if error != "" {return failure(error)}
	for change in review.changes {if proof_error := evidence(state, loaded, change.page); proof_error != "" {return failure(proof_error)}}
	writes := make(json.Array); write(state, &writes, review_path(id), raw)
	result := obj(); result["kind"], result["id"], result["status"] = "review", id, "pending"
	result["reviewHash"] = portable.digest(raw)
	return plan(state, command, writes, result)
}
excerpt :: proc(state: ^State, loaded: View, command: json.Object) -> json.Object {
	source, error := verified_source(loaded, text(command["sourceHash"]))
	if error != "" {return failure(error)}
	// Byte length bounds UTF-16 offsets even for larger restored sources.
	start, start_ok := portable.integer(command, "start", 0, i64(len(source.text)))
	end, end_ok := portable.integer(command, "end", start + 1, start + 4000)
	quote, span_ok := source_passage(source, start, end)
	title, title_ok := portable.field(command, "title", 120)
	if !start_ok ||
	   !end_ok ||
	   !span_ok ||
	   !title_ok {return failure("Choose a source passage of up to 4000 characters and a page title")}
	fields := obj(); fields["title"], fields["type"], fields["body"] = title, "concept", quote
	fields["tags"], fields["links"], fields["relationships"] =
		make(json.Array), make(json.Array), make(json.Array)
	citation := obj(

	); citation["sourceHash"], citation["start"], citation["end"], citation["quote"], citation["claim"] = source.hash, f64(start), f64(end), quote, quote
	fields["citations"] = arr(citation)
	change := obj(

	); change["action"], change["pageId"], change["baseHash"], change["page"] = "new", json.Null{}, json.Null{}, fields
	return create_review(state, loaded, command, "maintenance", arr(source.hash), arr(change))
}
edit_page :: proc(state: ^State, loaded: View, command: json.Object) -> json.Object {
	page, found := find_page(loaded, text(command["itemId"]))
	if !found ||
	   page.node.hash !=
		   text(
			   command["revision"],
		   ) {return failure("This page changed; open its current version before editing")}
	fields := json.clone_value(page.fields).(json.Object)
	fields["body"] = command["body"]
	hashes := make(json.Array); seen := make(map[string]bool)
	for citation in page.node.citations {if !seen[citation.source_hash] {append(&hashes, citation.source_hash); seen[citation.source_hash] = true}}
	change := obj(

	); change["action"], change["pageId"], change["baseHash"], change["page"] = "merge", page.node.id, page.node.hash, fields
	return create_review(state, loaded, command, "maintenance", hashes, arr(change))
}
review_detail :: proc(state: ^State, command: json.Object) -> json.Object {
	review, error := read_review(state, text(command["reviewId"]))
	if error != "" {return failure(error)}
	review.root["reviewHash"] = portable.digest(state.files[review_path(review.id)])
	return success(review.root)
}
review_list :: proc(loaded: View) -> json.Object {
	items := make(json.Array)
	for review in loaded.reviews {
		if review.status != "pending" {continue}
		item := obj(

		); item["id"], item["kind"], item["status"], item["version"] = review.id, review.kind, review.status, f64(review.version)
		titles := make(
			json.Array,
		); for change in review.changes {append(&titles, change.page.node.title)}
		item["titles"] = titles; append(&items, item)
	}
	return success(items)
}
save_draft :: proc(state: ^State, command: json.Object) -> json.Object {
	review, error := pending_review(state, command)
	if error != "" {return failure(error)}
	_, draft, draft_error := portable.review_parse_draft(command["draft"], review.changes)
	if draft_error != "" {return failure(draft_error)}
	review.root["draft"], review.root["version"] = draft, f64(review.version + 1)
	raw := join(encode(review.root), "\n")
	if _, validate_error := portable.review_parse(raw, review.id);
	   validate_error != "" {return failure(validate_error)}
	writes := make(json.Array); write(state, &writes, review_path(review.id), raw)
	result := obj()
	result["id"], result["version"], result["reviewHash"] =
		review.id, review.root["version"], portable.digest(raw)
	return plan(state, command, writes, result)
}
history_image :: proc(state: ^State, path: string, after: json.Value) -> json.Object {
	image := obj(); image["path"], image["before"], image["after"] = path, json.Null{}, after
	if before, present := state.files[path]; present {image["before"] = before}
	return image
}
finish_history :: proc(
	state: ^State,
	command: json.Object,
	review: portable.Review,
	images: json.Array,
	kind: string,
	undoes: json.Value = json.Null{},
) -> json.Object {
	if _, found := state.files[join("history/", text(command["id"]), ".json")];
	   found {return failure("This operation is already in History; inspect its original outcome")}
	op := obj(

	); op["id"], op["kind"], op["createdAt"], op["reviewId"], op["undoes"], op["writes"] = command["id"], kind, command["now"], review.id, undoes, images
	if _, shape_error := portable.writer_decode_operation(encode(op));
	   shape_error != "" {return failure(shape_error)}
	writes := make(json.Array)
	for value in images {image := value.(json.Object); write(state, &writes, text(image["path"]), image["after"])}
	write(state, &writes, join("history/", text(command["id"]), ".json"), join(encode(op), "\n"))
	result := obj(

	); result["id"], result["kind"], result["status"], result["operationId"] = review.id, "review", review.root["status"], command["id"]
	return plan(state, command, writes, result)
}
approve :: proc(
	state: ^State,
	loaded: View,
	command: json.Object,
	reject := false,
) -> json.Object {
	review, error := pending_review(state, command)
	if error != "" {return failure(error)}
	selected := 0
	for draft in review.draft {
		if !reject &&
		   draft.decision ==
			   "pending" {return failure("Save your choices for every change before publishing")}
		if draft.decision == "include" {selected += 1}
	}
	expected := "REJECT 1 REVIEW" if reject else fmt.aprintf("APPLY %d CHANGES", selected)
	if text(command["confirmation"]) != expected ||
	   !reject &&
		   selected == 0 {return failure("Confirm the exact displayed count before continuing")}
	if compilation, present := review.root["compilation"].(json.Object); present && !reject {
		if text(compilation["policyHash"]) !=
		   portable.digest(
			   loaded.policy,
		   ) {return failure("The library policy changed; prepare a fresh proposal")}
	}
	images := make(json.Array)
	projected_titles := make(map[string]bool)
	for page in loaded.pages {key, _ := portable.title_key(page.node.title); projected_titles[key] = true}
	count := len(loaded.pages)
	if !reject {
		for change, index in review.changes {
			draft := review.draft[index]
			if draft.decision != "include" {continue}
			fields := json.clone_value(
				change.page.fields,
			).(json.Object); fields["body"] = draft.body
			if draft.has_citations {fields["citations"] = portable.review_citations_json(draft.citations)}
			page, page_error := portable.review_page(fields)
			if page_error != "" {return failure(page_error)}
			if proof_error := evidence(state, loaded, page);
			   proof_error != "" {return failure(proof_error)}
			id := change.page_id
			if change.action ==
			   "new" {id = page_id(fmt.aprintf("%s:%d", review.id, index)); count += 1}
			path := note_path(id)
			before, present := state.files[path]
			if change.action == "new" && present ||
			   change.action != "new" &&
				   (!present ||
						   portable.digest(before) !=
							   change.base_hash) {return failure("A page changed since this proposal was prepared")}
			if original, found := find_page(loaded, id);
			   found {old_key, _ := portable.title_key(original.node.title); delete_key(&projected_titles, old_key)}
			key, _ := portable.title_key(page.node.title)
			if projected_titles[key] {return failure("A page with this title already exists")}
			if change.action != "delete" {projected_titles[key] = true}
			revisions, _ := portable.array(fields, "revisions", 30, true)
			for value in revisions {
				revision := value.(json.Object); cited, found := find_page(loaded, text(revision["id"]))
				if !found ||
				   cited.node.hash !=
					   text(
						   revision["hash"],
					   ) {return failure("A cited page changed; refresh this proposal")}
			}
			// Newly asserted relationships must retain their inspected target revision.
			relationships, _ := portable.array(fields, "relationships", 50, true)
			if review.kind == "maintenance" {
				if _, legacy_restore := review.root["legacyHistoryId"]; !legacy_restore {
					if original, found := find_page(loaded, change.page_id); found {
						for link in original.links {
							retained :=
								false; for current in page.links {if current == link {retained = true}}
							if retained {continue}
							link_key, _ := portable.title_key(link)
							for target in loaded.pages {target_key, _ := portable.title_key(target.node.title); if link_key == target_key {return failure("A removed link now resolves; prepare a fresh maintenance proposal")}}
						}
					}
				}
			}
			for value in relationships {
				if original, found := find_page(loaded, change.page_id);
				   found && portable.review_relationship_same(original, value) {continue}
				relation := value.(json.Object); target_key, _ := portable.title_key(text(relation["target"]))
				matched := false
				for target in loaded.pages {
					candidate_key, _ := portable.title_key(target.node.title)
					if candidate_key != target_key {continue}
					for hash in relation["pageHashes"].(json.Array) {if text(hash) == target.node.hash {matched = true}}
				}
				if !matched {return failure("A connected page changed; refresh this proposal")}
			}
			if change.action == "delete" {
				if draft.body !=
				   change.page.node.body {return failure("A deletion snapshot cannot be edited")}
				append(&images, history_image(state, path, json.Null{})); count -= 1
			} else {
				after, render_error := portable.review_render_fields(fields)
				if render_error != "" {return failure(render_error)}
				append(&images, history_image(state, path, after))
			}
		}
	}
	if count > 500 {return failure("This publication exceeds the 500-page limit")}
	review.root["status"], review.root["version"] =
		"rejected" if reject else "applied", f64(review.version + 1)
	append(&images, history_image(state, review_path(review.id), join(encode(review.root), "\n")))
	return finish_history(state, command, review, images, "reject" if reject else "apply")
}
history :: proc(state: ^State) -> json.Object {
	items := make(json.Array)
	for path, raw in state.files {
		if !strings.has_prefix(path, "history/") {continue}
		op, error := object(raw)
		if error != "" {return failure("A history record is unreadable")}
		item := obj(

		); for key in ([]string{"id", "kind", "createdAt", "reviewId", "undoes"}) {item[key] = op[key]}
		append(&items, item)
	}
	return success(items)
}
undo :: proc(state: ^State, command: json.Object) -> json.Object {
	id := text(command["operationId"])
	if !portable.uuid(id) {return failure("Choose the saved operation to undo")}
	op, error := file_object(state, join("history/", id, ".json"))
	if error != "" ||
	   text(op["kind"]) == "undo" {return failure("This operation cannot be undone")}
	review, review_error := read_review(state, text(op["reviewId"]))
	if review_error != "" {return failure(review_error)}
	if text(command["confirmation"]) !=
	   "UNDO 1 OPERATION" {return failure("Confirm UNDO 1 OPERATION")}
	images := make(json.Array)
	for value in op["writes"].(json.Array) {
		image := value.(json.Object); path := text(image["path"])
		current, present := state.files[path]
		after, after_present := image["after"].(string)
		if present != after_present ||
		   present &&
			   current !=
				   after {return failure("A later edit conflicts with this undo; no files changed")}
		if strings.has_prefix(
			path,
			"notes/",
		) {append(&images, history_image(state, path, image["before"]))}
	}
	review.root["status"], review.root["version"] =
		"pending" if text(op["kind"]) == "reject" else "undone", f64(review.version + 1)
	append(&images, history_image(state, review_path(review.id), join(encode(review.root), "\n")))
	return finish_history(state, command, review, images, "undo", id)
}
