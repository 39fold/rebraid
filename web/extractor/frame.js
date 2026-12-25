import { createEngine } from "./engine.js";
import { createCaptionReader } from "./video-extractor.js";
const parameters = new URLSearchParams(location.hash.slice(1));
const nonce = parameters.get("nonce"), parentOrigin = parameters.get("parent");
let port, worker, engine, profile, reader, initialized = false, sequence = 0, active = false;
const waiting = new Map();
const failure = "Video retrieval failed. Check relay access or whether the video is public, then retry.";
function stop() {
  worker?.terminate(); worker = null;
  for (const pending of waiting.values()) { clearTimeout(pending.timer); pending.reject(Error(failure)); }
  waiting.clear();
}
const call = (method, args) => new Promise((resolve, reject) => {
  const id = ++sequence, timer = setTimeout(() => { waiting.delete(id); reject(Error("Video retrieval timed out; retry explicitly.")); stop(); }, 240000);
  waiting.set(id, { resolve, reject, timer }); worker.postMessage({ id, method, ...args });
});
async function init(options, key) {
  if (initialized) throw Error("The video importer is already configured");
  if (typeof WebAssembly.Suspending !== "function" || typeof WebAssembly.promising !== "function") throw Error("This browser lacks WebAssembly JSPI. Use an approved browser with JSPI, or import a caption file.");
  await import("./odin.js");
  const response = await fetch("./rebraid.wasm"); if (!response.ok) throw Error("The video validation engine could not load");
  engine = await createEngine(new Uint8Array(await response.arrayBuffer()));
  profile = engine.command({ op: "youtube-profile", runtimeUrl: location.href.split("#")[0], appOrigin: parentOrigin, relayUrl: options?.relayUrl, language: options?.language }).result;
  if (typeof key !== "string" || key.length > 4096 || /[\r\n\0]/.test(key)) throw Error("Use a valid relay key");
  worker = new Worker("./runtime.js", { type: "module" });
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(Error("The optional video runtime could not load. Check allowed network access.")), 60000);
    worker.onerror = event => { event.preventDefault(); clearTimeout(timer); stop(); reject(Error("The optional video runtime could not run")); };
    worker.onmessage = ({ data }) => {
      if (data?.type === "runtime-ready") { clearTimeout(timer); resolve(); return; }
      if (data?.type === "runtime-unavailable") { clearTimeout(timer); reject(Error("The pinned yt-dlp-Wasm runtime could not load. Check its published assets and browser policy.")); return; }
      const pending = waiting.get(data?.id);
      if (!pending || !["result", "error"].includes(data.type)) return; // Drop stdout, tracebacks and progress URLs.
      waiting.delete(data.id); clearTimeout(pending.timer);
      if (data.type === "error") pending.reject(Error(failure)); else pending.resolve(data.result);
    };
  });
  await call("init", { options: { corsProxy: profile.relayUrl, corsProxyKey: key } }); reader = createCaptionReader(engine, call, profile.language); initialized = true;
}
async function execute(method, inputUrl) {
  if (!initialized || !worker) throw Error("Prepare the video importer again");
  return reader[method](inputUrl);
}
window.addEventListener("message", async event => {
  if (port || !nonce || event.source !== parent || event.origin !== parentOrigin || event.origin === location.origin || event.data?.type !== "rebraid-extractor-connect" || event.data.nonce !== nonce || event.ports.length !== 1) return;
  port = event.ports[0];
  port.onmessage = async ({ data }) => {
    if (!Number.isSafeInteger(data?.id) || !["init", "discover", "capture"].includes(data.method)) return;
    if (active) { port.postMessage({ id: data.id, error: "Finish the current video request first" }); return; }
    active = true;
    try { const result = data.method === "init" ? await init(data.profile, data.key) : await execute(data.method, data.inputUrl); port.postMessage({ id: data.id, result }); }
    catch (error) { if (data.method === "init") stop(); port.postMessage({ id: data.id, error: error.message, fatal: !worker }); }
    finally { active = false; }
  };
});
window.addEventListener("pagehide", stop);
if (nonce && parentOrigin && parent !== window) parent.postMessage({ type: "rebraid-extractor-ready", nonce }, parentOrigin);
