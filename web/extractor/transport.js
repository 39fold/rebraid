/** Browser transport only. Odin validates URLs, metadata and retained captions. */
export async function openVideoImporter(profile, key, { signal, document: doc = document, window: host = window, timeout = 300000 } = {}) {
  signal?.throwIfAborted();
  const target = new URL(profile.runtimeUrl), nonce = crypto.randomUUID();
  if (target.origin === host.location.origin) throw Error("The video importer must use a separate origin");
  target.hash = new URLSearchParams({ nonce, parent: host.location.origin }).toString();
  const frame = doc.createElement("iframe");
  frame.hidden = true; frame.tabIndex = -1; frame.title = "Video transcript importer";
  frame.referrerPolicy = "no-referrer"; frame.sandbox = "allow-scripts allow-same-origin";
  const channel = new MessageChannel(), waiting = new Map(); let sequence = 0, closed = false;
  const close = () => {
    if (closed) return; closed = true;
    signal?.removeEventListener("abort", close);
    for (const request of waiting.values()) { clearTimeout(request.timer); request.reject(new DOMException("Video import stopped", "AbortError")); }
    waiting.clear(); channel.port1.close(); channel.port2.close(); frame.remove();
  };
  const request = (method, args = {}) => new Promise((resolve, reject) => {
    if (closed) { reject(new DOMException("Video import stopped", "AbortError")); return; }
    const id = ++sequence, timer = setTimeout(() => { waiting.delete(id); reject(Object.assign(Error("Video retrieval timed out. Check the importer and relay, then retry."), { code: "IMPORTER_STOPPED" })); close(); }, timeout);
    waiting.set(id, { resolve, reject, timer });
    channel.port1.postMessage({ id, method, ...args });
  });
  channel.port1.onmessage = ({ data }) => {
    const pending = waiting.get(data?.id); if (!pending) return;
    waiting.delete(data.id); clearTimeout(pending.timer);
    if (data.error) pending.reject(Object.assign(Error(typeof data.error === "string" && data.error.length <= 300 ? data.error : "Video retrieval failed"), { code: data.fatal ? "IMPORTER_STOPPED" : "VIDEO_FAILED" }));
    else pending.resolve(data.result);
  };
  signal?.addEventListener("abort", close, { once: true });
  try {
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => { cleanup(); reject(Error("The video importer could not open. Check its address and browser policy.")); }, timeout);
      const cleanup = () => { clearTimeout(timer); host.removeEventListener("message", ready); signal?.removeEventListener("abort", stopped); };
      const stopped = () => { cleanup(); reject(new DOMException("Video import stopped", "AbortError")); };
      const ready = event => {
        if (event.source !== frame.contentWindow || event.origin !== target.origin || event.data?.type !== "rebraid-extractor-ready" || event.data.nonce !== nonce) return;
        cleanup(); frame.contentWindow.postMessage({ type: "rebraid-extractor-connect", nonce }, target.origin, [channel.port2]); resolve();
      };
      host.addEventListener("message", ready); signal?.addEventListener("abort", stopped, { once: true });
      frame.src = target.href; doc.body.append(frame);
    });
    await request("init", { profile: { relayUrl: profile.relayUrl, language: profile.language }, key });
    return { discover: inputUrl => request("discover", { inputUrl }), capture: inputUrl => request("capture", { inputUrl }), close };
  } catch (error) {
    close();
    if (error.name === "AbortError") throw error;
    throw Object.assign(Error(error.message || "The video importer could not start"), { code: "IMPORTER_STOPPED" });
  }
}
