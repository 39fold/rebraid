/** The host owns browser APIs; validation and plans run in the Odin module. */
export const MAX_BYTES = 128 * 2 ** 20;
const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { fatal: true });
const sourceDecoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

export function toBase64(bytes) {
  let binary = "";
  for (let offset = 0; offset < bytes.length; offset += 32768)
    binary += String.fromCharCode(...bytes.subarray(offset, offset + 32768));
  return btoa(binary);
}
export function fromBase64(value) {
  if (typeof value !== "string" || value.length > 36 * 2 ** 20 || value.length % 4)
    throw Error("A retained file has an invalid binary encoding");
  // atob accepts whitespace. Validate the alphabet and trailing padding
  // explicitly without a repeated regexp group proportional to file size.
  const padding = value.endsWith("==") ? 2 : value.endsWith("=") ? 1 : 0;
  const end = value.length - padding;
  if (value.length / 4 * 3 - padding > 25 * 2 ** 20) throw Error("The backup exceeds its supported file or library bounds");
  for (let i = 0; i < end; i++) {
    const c = value.charCodeAt(i);
    if (!(c >= 65 && c <= 90 || c >= 97 && c <= 122 || c >= 48 && c <= 57 || c === 43 || c === 47))
      throw Error("A retained file has an invalid binary encoding");
  }
  const binary = atob(value), result = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) result[i] = binary.charCodeAt(i);
  return result;
}

export async function createEngine(wasm, runtime = globalThis.odin) {
  if (!runtime) throw Error("Rebraid's browser runtime could not load");
  const memory = new runtime.WasmMemoryInterface();
  const imports = runtime.setupDefaultImports(memory);
  // Unexpected diagnostics must not send private library contents to the console.
  imports.odin_env.write = () => {};
  const { instance } = await WebAssembly.instantiate(wasm, imports);
  const api = instance.exports;
  memory.setExports(api); memory.setMemory(api.memory); api._start();
  const writeInput = bytes => {
    const pointer = api.request_alloc(bytes.length);
    if (!pointer) throw Error("This input exceeds Rebraid's supported memory bound");
    new Uint8Array(api.memory.buffer, pointer, bytes.length).set(bytes);
    return pointer;
  };
  // Consume this view before the next Wasm call can grow memory.
  const readFile = (path, limit = 25 << 20) => {
    const name = encoder.encode(path); writeInput(name);
    const pointer = api.file_read(name.length), size = api.response_size();
    if (size > limit) throw Error("The retained file exceeds its supported bound");
    return new Uint8Array(api.memory.buffer, pointer, size);
  };
  const command = request => {
    const bytes = encoder.encode(JSON.stringify(request));
    if (bytes.length > 16 * 2 ** 20) throw Error("This operation is too large; retained evidence was not truncated");
    writeInput(bytes);
    const pointer = api.request_run(bytes.length), size = api.response_size();
    if (size > 16 * 2 ** 20) throw Error("The browser response exceeds its supported bound");
    const response = JSON.parse(decoder.decode(new Uint8Array(api.memory.buffer, pointer, size)));
    if (response.ok !== true) throw Error(typeof response.error === "string" ? response.error : "The library operation could not be completed");
    if (request.op === "item" && request.kind === "source") {
      const item = response.result;
      if (item.kind !== "source" || item.id !== request.itemId || !/^[a-f0-9]{64}$/.test(item.id))
        throw Error("Invalid source identity");
      item.body = sourceDecoder.decode(readFile(`sources/${item.id}/source.txt`, 20 << 20));
    }
    return response;
  };
  const loadFiles = (files, revision) => {
    if (!Number.isSafeInteger(revision) || revision < 0) throw Error("Invalid saved library revision");
    if (!(files instanceof Map) || files.size > 10000) throw Error("The backup contains too many files");
    api.library_reset(revision);
    let total = 0;
    for (const [path, value] of files) {
      const name = encoder.encode(path), content = typeof value === "string" ? fromBase64(value) : new Uint8Array(value);
      total += content.length;
      if (total > MAX_BYTES || content.length > 25 * 2 ** 20 || name.length > 240) throw Error("The backup exceeds its supported file or library bounds");
      const input = new Uint8Array(name.length + content.length);
      input.set(name); input.set(content, name.length); writeInput(input);
      if (api.library_file(name.length, content.length) !== 1) throw Error("The backup contains an unsafe, repeated or unsupported file");
    }
  };
  const load = (files, revision = 0) => {
    loadFiles(files, revision);
    if (files.size) return command({ op: "status" }).result;
  };
  const loadSnapshot = (snapshot, revision = snapshot.revision) => {
    loadFiles(snapshot.files, revision);
    if (snapshot.files.size) return command({ op: "sqlite-status", pageRevisions: snapshot.pageRevisions }).result;
  };
  const exportArchive = (wikiOnly = false) => {
    const pointer = api.archive_export(wikiOnly ? 1 : 0), size = api.response_size();
    if (!size) throw Error(wikiOnly ? "No Markdown was exported. Publish a Wiki page first." : "The complete backup could not be prepared");
    return new Uint8Array(api.memory.buffer, pointer, size).slice();
  };
  const importArchive = (bytes, revision = 0) => {
    if (!Number.isSafeInteger(revision) || revision < 0) throw Error("Invalid saved library revision");
    if (!bytes.length || bytes.length > MAX_BYTES + 12 * 2 ** 20) throw Error("The backup is empty or too large");
    api.library_reset(revision); writeInput(bytes);
    const pointer = api.archive_import(bytes.length), size = api.response_size();
    const result = JSON.parse(decoder.decode(new Uint8Array(api.memory.buffer, pointer, size)));
    if (!result.ok) throw Error(result.error);
    return command({ op: "status" }).result;
  };
  const files = () => {
    const paths = command({ op: "file-list" }).result, result = new Map();
    for (const path of paths) result.set(path, toBase64(readFile(path)));
    return result;
  };
  return { command, load, loadSnapshot, exportArchive, importArchive, files, memoryBytes: () => api.memory.buffer.byteLength };
}
