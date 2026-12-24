/** Same-origin optional native helper. No remote address or relay is accepted. */
export async function openLocalImporter(profile, { signal: parentSignal, fetch: request = fetch, origin = location.origin } = {}) {
  parentSignal?.throwIfAborted();
  const lifetime = new AbortController(), signal = lifetime.signal;
  const abort = () => lifetime.abort();
  parentSignal?.addEventListener("abort", abort, { once: true });
  const close = () => { parentSignal?.removeEventListener("abort", abort); lifetime.abort(); };
  const address = new URL(origin);
  if (address.protocol !== "http:" || address.hostname !== "127.0.0.1") { close(); throw Object.assign(Error("Open Rebraid at http://127.0.0.1:8080/preview/ using the optional local helper, or choose a caption file."), { code: "IMPORTER_STOPPED" }); }
  const unavailable = () => Object.assign(Error("The local helper is unavailable. Start it from the Rebraid folder, then try again or choose a caption file."), { code: "IMPORTER_STOPPED" });
  const readReply = async (response, maximum) => {
      const reader = response.body.getReader(), chunks = []; let size = 0;
      try { while (true) { const { done, value } = await reader.read(); if (done) break; size += value.byteLength; if (size > maximum) { await reader.cancel(); throw unavailable(); } chunks.push(value); } }
      finally { reader.releaseLock(); }
      const bytes = new Uint8Array(size); let offset = 0; for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
      return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
  };
  let session;
  const startup = new AbortController(), startupAbort = () => startup.abort();
  signal.addEventListener("abort", startupAbort, { once: true });
  const startupTimer = setTimeout(startupAbort, 5000);
  try {
    const response = await request(new URL("/api/local/session", address), { signal: startup.signal, cache: "no-store", credentials: "omit", redirect: "error" });
    if (!response.ok) throw unavailable();
    const reply = await readReply(response, 1024); session = reply.result;
    if (reply.ok !== true || session?.formatVersion !== 1 || !/^[a-f0-9]{64}$/.test(session.token)) throw unavailable();
  } catch (error) { close(); if (parentSignal?.aborted) throw new DOMException("Local retrieval stop requested", "AbortError"); throw unavailable(); }
  finally { clearTimeout(startupTimer); signal.removeEventListener("abort", startupAbort); }
  async function call(method, inputUrl) {
    signal?.throwIfAborted();
    const id = crypto.randomUUID(), controller = new AbortController();
    let timedOut = false;
    const stop = () => {
      controller.abort();
      request(new URL("/api/local/cancel", address), { method: "POST", headers: { "Content-Type": "application/json", "X-Rebraid-Token": session.token }, body: JSON.stringify({ id }), cache: "no-store", credentials: "omit", redirect: "error", keepalive: true }).catch(() => {});
    };
    signal?.addEventListener("abort", stop, { once: true });
    const timer = setTimeout(() => { timedOut = true; stop(); }, 100000);
    try {
      const response = await request(new URL(`/api/local/${method}`, address), { method: "POST", headers: { "Content-Type": "application/json", "X-Rebraid-Token": session.token }, body: JSON.stringify({ id, inputUrl, language: profile.language }), signal: controller.signal, cache: "no-store", credentials: "omit", redirect: "error" });
      // The helper caps metadata and captions; also bound the browser stream before decoding.
      const reply = await readReply(response, 6 * 2 ** 20);
      if (!response.ok || reply.ok !== true) throw Object.assign(Error(typeof reply.error === "string" && reply.error.length <= 300 ? reply.error : "Local retrieval failed"), { code: [403, 404, 405].includes(response.status) || reply.code === "IMPORTER_STOPPED" ? "IMPORTER_STOPPED" : "VIDEO_FAILED" });
      return reply.result;
    } catch (error) {
      if (timedOut) throw Object.assign(Error("Local retrieval timed out; stop was requested. Try again explicitly."), { code: "IMPORTER_STOPPED" });
      if (signal?.aborted) throw new DOMException("Local retrieval stop requested", "AbortError");
      if (error.code === "VIDEO_FAILED" || error.code === "IMPORTER_STOPPED") throw error;
      throw unavailable();
    } finally { clearTimeout(timer); signal?.removeEventListener("abort", stop); }
  }
  return { discover: url => call("discover", url), capture: url => call("capture", url), close };
}

/** Stop between durable saves, never pretend an interrupted save was rolled back. */
export async function importVideos(videos, { capture, cached, save, signal, update = () => {} }) {
  for (const video of videos) {
    if (signal.aborted) break;
    try {
      delete video.error; video.status = "Checking saved captions"; update(video);
      const prior = await cached(video);
      if (signal.aborted) { video.status = "Not started"; update(video); break; }
      if (prior) { video.status = "Already in library"; video.saved = true; update(video); continue; }
      video.status = "Retrieving captions"; update(video);
      const result = await capture(video);
      if (signal.aborted) { video.status = "Not started"; update(video); break; }
      video.status = "Checking evidence and saving"; update(video);
      await save(video, result);
      video.status = "Saved"; video.saved = true; delete video.error;
    } catch (error) {
      if (signal.aborted && error.name === "AbortError") { video.status = "Not started"; update(video); break; }
      video.error = `${video.status} — ${error.message}`;
      if (error.code === "UNRESOLVED") { video.status = "Save unknown"; update(video); break; }
      video.status = "Failed";
      // A lost worker is terminal. Its durable outcome must be checked after reload.
      if (["TERMINAL", "IMPORTER_STOPPED"].includes(error.code)) { update(video); break; }
    }
    update(video);
  }
  return { saved: videos.filter(video => video.saved).length, failed: videos.filter(video => video.status === "Failed").length, remaining: videos.filter(video => !video.saved && video.status !== "Failed").length };
}

export function importSummary(videos, result, stopped) {
  const { saved, failed, remaining } = result;
  const heading = stopped ? "Stopped importing" : failed && !saved ? "Import failed" : "Finished";
  const counts = `${saved} saved or already in library, ${failed} failed, ${remaining} not started.`;
  const summary = `${heading}: ${counts}`;
  if (!failed) return summary;
  const errors = new Set(videos.filter(video => video.status === "Failed").map(video => video.error));
  const [first] = errors;
  return errors.size === 1 ? `${summary} ${first}` : `${summary} Check each video for details. First error: ${first}`;
}

// A separate origin can return evidence, never library operation headers.
export function captionInput(inputUrl, language, result) {
  return { inputUrl, language, metadata: result?.metadata, fileName: result?.fileName, original: result?.original };
}
