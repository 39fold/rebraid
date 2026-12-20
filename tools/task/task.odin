package sourcegrove_task

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

REVISION :: "709b1cf"
WEB_FILES :: []string {
	"app.js",
	"draft-save.js",
	"model-choices.js",
	"engine.js",
	"icon.svg",
	"index.html",
	"provider.js",
	"requests.js",
	"storage.js",
	"style.css",
	"sw.js",
	"worker.js",
	"video.js",
}
NOTICES :: []string {
	"LICENSE",
	"NOTICE.md",
	"licenses/Synthesis.MIT.txt",
	"licenses/Odin.Zlib.txt",
	"licenses/Odin.compiler-rt.txt",
}
PACKAGES :: []string {
	"src/model",
	"src/portable",
	"src/transcript",
	"src/youtube",
	"src/layout",
	"src/compiler",
	"src/research",
	"src/core",
	"tools/local",
	"tools/task",
}

cat :: proc(parts: ..string) -> string {return strings.concatenate(parts)}
path :: proc(parts: ..string) -> string {result, _ := os.join_path(parts, context.allocator)
	return result}
read :: proc(name: string, maximum := 32 << 20) -> (string, string) {
	info, error := os.lstat(name, context.allocator)
	if error != nil ||
	   info.type != .Regular ||
	   info.size < 0 ||
	   info.size > i64(maximum) {return "", "Expected a bounded ordinary file"}
	data, read_error := os.read_entire_file(name, context.allocator)
	if read_error != nil || len(data) != int(info.size) {return "", "Cannot read complete file"}
	return string(data), ""
}
directory :: proc(name: string) -> bool {
	if os.exists(
		name,
	) {info, error := os.lstat(name, context.allocator); return error == nil && info.type == .Directory}
	if os.make_directory_all(name) != nil {return false}
	info, error := os.lstat(name, context.allocator)
	return error == nil && info.type == .Directory
}
write :: proc(name, value: string) -> bool {
	if os.exists(
		name,
	) {info, error := os.lstat(name, context.allocator); if error != nil || info.type != .Regular {return false}}
	return os.write_entire_file(name, value) == nil
}
capture :: proc(arguments: []string) -> (string, string) {
	state, output, errors, error := os.process_exec({command = arguments}, context.allocator)
	if error != nil {return "", "Could not start the installed Odin compiler"}
	if !state.exited ||
	   state.exit_code != 0 {fmt.eprint(string(errors)); return "", "Odin command failed"}
	return strings.trim_space(string(output)), ""
}
command :: proc(arguments: []string) -> bool {
	process, error := os.process_start(
		{command = arguments, stdout = os.stdout, stderr = os.stderr},
	)
	if error != nil {fmt.eprintln("Could not start installed Odin:", error); return false}
	state, wait_error := os.process_wait(process)
	return wait_error == nil && state.exited && state.exit_code == 0
}
compiler_root :: proc() -> (string, string) {
	version, error := capture({"odin", "version"})
	if error != "" {return "", error}
	if !strings.has_suffix(
		version,
		cat(":", REVISION),
	) {return "", cat("This build requires Odin revision ", REVISION)}
	root, root_error := capture({"odin", "root"})
	if root_error != "" || root == "" {return "", "Cannot locate the installed Odin runtime"}
	return root, ""
}
digest :: proc(raw: string) -> string {
	state: sha2.Context_256; sha2.init_256(&state)
	sha2.update(&state, transmute([]u8)raw)
	bytes: [32]u8; sha2.final(&state, bytes[:])
	encoded, _ := hex.encode(bytes[:])
	return string(encoded)
}

build :: proc(root, work: string) -> bool {
	odin_root, error := compiler_root()
	if error != "" {fmt.eprintln(error); return false}
	stage := ""
	for attempt in 0 ..< 100 {
		candidate := path(work, fmt.aprintf("build-%d-%d", os.get_pid(), attempt))
		if os.exists(candidate) {continue}
		if os.make_directory(candidate) !=
		   nil {fmt.eprintln("Cannot create a private build stage"); return false}
		stage = candidate; break
	}
	if stage ==
	   "" {fmt.eprintln("Too many retained build stages; inspect the work directory"); return false}
	defer os.remove_all(stage) // Only the newly created, owned temporary stage.
	if !command(
		{
			"odin",
			"build",
			path(root, "src/wasm"),
			"-target:js_wasm32",
			"-o:size",
			"-webkit-switch-workaround",
			"-vet",
			"-warnings-as-errors",
			cat("-path-prefix-map:", root, "=."),
			cat("-out:", path(stage, "sourcegrove.wasm")),
		},
	) {return false}
	for name in WEB_FILES {
		value, read_error := read(path(root, "web", name))
		if read_error != "" ||
		   !write(
				   path(stage, name),
				   value,
			   ) {fmt.eprintln("Cannot stage browser asset:", name); return false}
	}
	runtime, runtime_error := read(path(odin_root, "core/sys/wasm/js/odin.js"))
	if runtime_error != "" ||
	   !write(
			   path(stage, "odin.js"),
			   runtime,
		   ) {fmt.eprintln("Cannot stage the official Odin runtime"); return false}
	for name in NOTICES {
		value, read_error := read(path(root, name))
		if read_error != "" ||
		   !directory(os.dir(path(stage, name))) ||
		   !write(
				   path(stage, name),
				   value,
			   ) {fmt.eprintln("Cannot stage distribution notice:", name); return false}
	}
	// Browser regression tests use platform APIs directly; no Node or npm runner.
	for name in TEST_FILES {
		value, read_error := read(path(root, "tests/browser", name))
		if read_error != "" ||
		   !directory(path(stage, "tests")) ||
		   !write(
				   path(stage, "tests", name),
				   value,
			   ) {fmt.eprintln("Cannot stage browser test:", name); return false}
	}
	names := make([dynamic]string)
	for name in WEB_FILES {if name != "sw.js" {append(&names, name)}}
	append(&names, "sourcegrove.wasm", "odin.js", "LICENSE", "NOTICE.md")
	slice.sort(names[:])
	fingerprint := strings.builder_make()
	for name in names {value, _ := read(path(stage, name)); strings.write_string(&fingerprint, name); strings.write_string(&fingerprint, digest(value))}
	// A worker-template or licence change also produces a fresh cache identity.
	for name in ([]string{"sw.js", "licenses/Synthesis.MIT.txt", "licenses/Odin.Zlib.txt", "licenses/Odin.compiler-rt.txt"}) {
		value, _ := read(
			path(stage, name),
		); strings.write_string(&fingerprint, name); strings.write_string(&fingerprint, digest(value))
	}
	version := digest(strings.to_string(fingerprint))[:20]
	metadata := make(
		json.Object,
	); metadata["odin"], metadata["artifact"], metadata["qualification"] = REVISION, version, "browser-first; platform qualification separate"
	encoded, encode_error := json.marshal(metadata, {pretty = true, sort_maps_by_key = true})
	if encode_error != nil ||
	   !write(path(stage, "build-info.json"), string(encoded)) {return false}
	assets := make([dynamic]string); append(&assets, "./", "./build-info.json")
	for name in names {append(&assets, cat("./", name))}
	asset_json, _ := json.marshal(assets[:])
	sw, _ := read(path(stage, "sw.js"))
	sw, _ = strings.replace_all(sw, `"BUILD_VERSION"`, cat(`"`, version, `"`))
	sw, _ = strings.replace_all(sw, `["BUILD_ASSETS"]`, string(asset_json))
	if !write(path(stage, "sw.js"), sw) {return false}
	output := path(root, "dist/browser")
	if !directory(path(root, "dist")) ||
	   !directory(output) ||
	   !directory(path(output, "licenses")) ||
	   !directory(
			   path(output, "tests"),
		   ) {fmt.eprintln("Cannot prepare an ordinary output directory"); return false}
	all := make(
		[dynamic]string,
	); append(&all, ..names[:]); append(&all, "sw.js", "build-info.json")
	for name in NOTICES {if strings.has_prefix(name, "licenses/") {append(&all, name)}}
	for name in TEST_FILES {append(&all, cat("tests/", name))}
	for name in all {
		value, read_error := read(path(stage, name))
		if read_error != "" ||
		   !write(
				   path(output, name),
				   value,
			   ) {fmt.eprintln("Cannot copy complete artifact:", name); return false}
	}
	fmt.printf("Built dist/browser (Odin %s, artifact %s)\n", REVISION, version)
	return true
}

test_packages :: proc(root, work: string) -> bool {
	if _, error := compiler_root(); error != "" {fmt.eprintln(error); return false}
	for package_path in PACKAGES {
		fmt.println("Testing", package_path)
		name := os.base(package_path)
		when ODIN_OS == .Windows {name = cat(name, ".exe")}
		if !command(
			{
				"odin",
				"test",
				path(root, package_path),
				"-vet",
				"-warnings-as-errors",
				"-define:ODIN_TEST_TRACK_MEMORY=true",
				"-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
				"-define:ODIN_TEST_THREADS=1",
				"-define:ODIN_TEST_RANDOM_SEED=1",
				cat("-out:", path(work, cat("test-", name))),
			},
		) {return false}
	}
	return true
}

run :: proc(root: string, arguments: []string) -> int {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena); defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	if len(arguments) == 0 || arguments[0] == "help" || arguments[0] == "--help" {
		fmt.println(
			"Sourcegrove: odin run build.odin -file -- build | test | serve [port] | local [port] | check-video URL [language] | test-browser",
		)
		return 0
	}
	work := path(root, ".cache/agent-work/sourcegrove")
	if !directory(path(root, ".cache")) ||
	   !directory(path(root, ".cache/agent-work")) ||
	   !directory(work) ||
	   !directory(
			   path(work, "tmp"),
		   ) {fmt.eprintln("Cannot prepare confined tool workspace"); return 1}
	for key in ([]string{"TMPDIR", "TMP", "TEMP", "XDG_CACHE_HOME"}) {
		if os.set_env(key, path(work, "tmp")) !=
		   nil {fmt.eprintln("Cannot confine tool temporary files"); return 1}
	}
	switch arguments[0] {
	case "build":
		if len(arguments) != 1 {return 2}; return 0 if build(root, work) else 1
	case "test":
		if len(arguments) != 1 {return 2}; return 0 if test_packages(root, work) else 1
	case "check-video":
		if len(arguments) < 2 || len(arguments) > 3 {return 2}
		return(
			0 if check_video(path(work, "tmp"), arguments[1], arguments[2] if len(arguments) == 3 else "en") else 1 \
		)
	case "serve", "local", "test-browser":
		if len(arguments) > 2 || arguments[0] == "test-browser" && len(arguments) != 1 {return 2}
		port := 8080
		if arguments[0] == "test-browser" {
			if !build(root, work) {return 1}
			port = 0
		}
		if len(arguments) ==
		   2 {value, ok := decimal(arguments[1], 65535); if !ok || value == 0 {fmt.eprintln("Choose a TCP port from 1 to 65535"); return 2}; port = value}
		return(
			0 if serve(root, port, arguments[0] == "test-browser", path(work, "tmp") if arguments[0] == "local" else "") else 1 \
		)
	case:
		fmt.eprintln("Unknown command; use --help"); return 2
	}
}
