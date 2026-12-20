#+test
package graph_model

import "core:encoding/json"
import "core:strings"
import "core:testing"

EVIDENCE_FIXTURE :: `{"formatVersion":1,"title":"Evidence","sources":[{"hash":"69d9fc435de82a4ce5aa298ace41d048cb0eb672e0b4267113f34925a57c652a","title":"Archived source","text":"A😀漢éZ\r\n\f"}],"nodes":[{"id":"a","title":"Page","type":"concept","body":"A supported claim.","hash":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","citations":[{"sourceHash":"69d9fc435de82a4ce5aa298ace41d048cb0eb672e0b4267113f34925a57c652a","sourceTitle":"Archived source","quote":"😀漢","claim":"Claim","start":1,"end":4}],"archiveReferences":[{"sourceTitle":"Archived source","sourceHash":"69d9fc435de82a4ce5aa298ace41d048cb0eb672e0b4267113f34925a57c652a","originalHash":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]}],"edges":[]}`

@(test)
exact_source_and_archive_provenance_survive_round_trip :: proc(t: ^testing.T) {
	loaded := decode(EVIDENCE_FIXTURE)
	defer destroy(&loaded)
	testing.expect(t, loaded.error == "")
	if loaded.error != "" {return}
	testing.expect(t, loaded.snapshot.nodes[0].citations[0].start.(i64) == 1)
	testing.expect(t, loaded.snapshot.nodes[0].citations[0].end.(i64) == 4)
	testing.expect(t, loaded.snapshot.sources[0].text == "A😀漢e\u0301Z\r\n\f")
	testing.expect(t, len(loaded.snapshot.nodes[0].archive_references) == 1)
	testing.expect(
		t,
		loaded.snapshot.nodes[0].hash ==
		"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
	)
	encoded, error := json.marshal(loaded.snapshot)
	defer delete(encoded)
	testing.expect(t, error == nil)
	roundtrip := decode(string(encoded))
	defer destroy(&roundtrip)
	testing.expect(t, roundtrip.error == "")
	testing.expect(t, strings.contains(string(encoded), `"start":1`))
	testing.expect(t, strings.contains(string(encoded), `"archiveReferences"`))
}

@(test)
invalid_exact_and_archive_provenance_is_rejected :: proc(t: ^testing.T) {
	changes := [][2]string {
		{`"start":1`, `"start":2`},
		{`"end":4`, `"end":2`},
		{`"start":1`, `"start":"1"`},
		{`,"end":4`, ``},
		{`"quote":"😀漢"`, `"quote":"other"`},
		{`"text":"A😀漢éZ\r\n\f"`, `"text":"Changed original"`},
		{
			`"originalHash":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"`,
			`"originalHash":"bad"`,
		},
	}
	for change in changes {
		raw, allocated := strings.replace(EVIDENCE_FIXTURE, change[0], change[1], 1)
		loaded := decode(raw)
		testing.expect(t, loaded.error != "")
		destroy(&loaded)
		if allocated {delete(raw)}
	}
}

@(test)
zero_start_is_an_exact_coordinate_not_an_omitted_field :: proc(t: ^testing.T) {
	raw := EVIDENCE_FIXTURE
	owned := false
	changes := [][2]string {
		{`"quote":"😀漢"`, `"quote":"A"`},
		{`"start":1`, `"start":0`},
		{`"end":4`, `"end":1`},
	}
	for change in changes {
		next, allocated := strings.replace(raw, change[0], change[1], 1)
		if owned {delete(raw)}
		raw = next; owned = allocated
	}
	defer if owned {delete(raw)}
	loaded := decode(raw)
	defer destroy(&loaded)
	testing.expect(t, loaded.error == "")
	if loaded.error != "" {return}
	encoded, error := json.marshal(loaded.snapshot)
	defer delete(encoded)
	testing.expect(t, error == nil)
	testing.expect(t, strings.contains(string(encoded), `"start":0`))
	roundtrip := decode(string(encoded))
	defer destroy(&roundtrip)
	testing.expect(t, roundtrip.error == "")
}

@(test)
missing_extraction_verification_is_distinct_from_false :: proc(t: ^testing.T) {
	raw, allocated := strings.replace(
		EVIDENCE_FIXTURE,
		`"title":"Archived source","text":`,
		`"extractionVerified":false,"title":"Archived source","text":`,
		1,
	)
	defer if allocated {delete(raw)}
	loaded := decode(raw)
	defer destroy(&loaded)
	testing.expect(t, loaded.error == "")
	if loaded.error != "" {return}
	testing.expect(
		t,
		loaded.snapshot.sources[0].extraction_verified != nil &&
		!loaded.snapshot.sources[0].extraction_verified.(bool),
	)
	encoded, err := json.marshal(loaded.snapshot)
	defer delete(encoded)
	testing.expect(
		t,
		err == nil && strings.contains(string(encoded), `"extractionVerified":false`),
	)
	roundtrip := decode(string(encoded))
	defer destroy(&roundtrip)
	testing.expect(t, roundtrip.error == "")
	if roundtrip.error ==
	   "" {testing.expect(t, !roundtrip.snapshot.sources[0].extraction_verified.(bool))}
	invalid, invalid_owned := strings.replace(
		raw,
		`"extractionVerified":false`,
		`"extractionVerified":"false"`,
		1,
	)
	defer if invalid_owned {delete(invalid)}
	bad := decode(invalid)
	defer destroy(&bad)
	testing.expect(t, bad.error != "")
}
