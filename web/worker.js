import { createEngine } from "./engine.js";
import { openStore } from "./storage.js";
import { check, checkForTask, models, generate } from "./provider.js";

globalThis.window = globalThis; // Official Odin runtime's global, no DOM is used.
let store, engine, wasm, initialized = false, opening = null, mutation = Promise.resolve(), active = null, preview = null;
const findings = new Map();
const uuid = () => crypto.randomUUID();
const fresh = command => ({ id: uuid(), now: new Date().toISOString(), ...command });
const hash = async value => [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify(value))))].map(byte => byte.toString(16).padStart(2, "0")).join("");
const sequential = action => { const next = mutation.then(action); mutation = next.catch(() => {}); return next; };
async function reload() {
  const snapshot = await store.snapshot();
  const next = await createEngine(wasm);
  next.load(snapshot.files, snapshot.revision);
  engine = next;
  return snapshot;
}
// Keep preparation and acknowledgement in one sequential action, including
// the final model step. Once IndexedDB commits, its result is authoritative.
async function commitPlan(output, fingerprint, beforeWrite) {
  let saved;
  try {
    saved = await store.commit(output, await fingerprint, beforeWrite);
  } catch (error) {
    engine.command({ op: "abort" });
    try { await reload(); } catch { initialized = false; }
    throw error;
  }
  try {
    if (saved.replayed) await reload();
    else engine.command({ op: "commit", id: output.id, revision: saved.revision });
  } catch {
    try { await reload(); } catch { initialized = false; }
  }
  return saved.result;
}
async function checkReuse(command, output) {
  if (!command.vaultId || command.vaultId !== output.vaultId) throw Error("The open library changed. Keep your input and reopen the intended library.");
  await store.checkRevision(output.baseRevision);
}
async function execute(command) {
  let fingerprint;
  if (command.id) {
    fingerprint = await hash(command);
    const prior = await store.receipt(command.id);
    if (prior) { if (prior.fingerprint !== fingerprint) throw Error("This operation identity belongs to different input"); await reload(); return prior.result; }
  }
  const output = engine.command(command);
  if (output.writes) return commitPlan(output, fingerprint);
  if (command.id || command.op === "youtube-cache") await checkReuse(command, output);
  return output.result;
}
async function openLibrary() {
  if (initialized) return;
  // Keep the message handler registered synchronously. A top-level await here
  // can lose the first boot message while the runtime module is still loading.
  await import("./odin.js");
  store ??= await openStore();
  if (!wasm) {
    const response = await fetch("./rebraid.wasm", { cache: "no-cache" });
    if (!response.ok) throw Error("The application engine could not be downloaded. Reload the page to try again.");
    wasm = new Uint8Array(await response.arrayBuffer());
  }
  const snapshot = await reload();
  if (!snapshot.files.size) await execute(fresh({ op: "init", vaultId: uuid(), title: "Your library" }));
  initialized = true;
}
async function ready() {
  if (initialized) return;
  opening ??= openLibrary().finally(() => { opening = null; });
  return opening;
}
function cancel() { active?.abort(); }
async function modelTask(message, notify) {
  if (active) throw Error("Finish or cancel the current assistant task first");
  const controller = new AbortController(); active = controller;
  const limit = 10 * 60 * 1000, deadline = Date.now() + limit;
  const timeout = Object.assign(Error("This assistant task reached its ten-minute limit"), { code: "TIMEOUT" });
  const timer = setTimeout(() => controller.abort(timeout), limit);
  const guard = () => {
    if (Date.now() >= deadline) controller.abort(timeout);
    controller.signal.throwIfAborted();
  };
  try {
    const captured = await sequential(() => engine.command({ op: "status" }).result);
    if (message.vaultId !== captured.id) throw Error("The open library changed; reopen the intended library before asking your assistant");
    const checkCurrent = async () => {
      await store.checkRevision(captured.revision);
      guard();
    };
    const profile = await store.settings(); if (!profile) { const error = Error("Set up your assistant once to continue"); error.code = "SETUP"; throw error; }
    await checkCurrent();
    const checked = await checkForTask(profile, controller.signal);
    const taskId = uuid(), command = fresh({ ...message, vaultId: captured.id, inputBudget: checked.inputBudget, expectedRevision: captured.revision });
    if (command.op === "compile") command.responses = [];
    for (let count = 0; count <= 128; count++) {
      const output = await sequential(async () => {
        guard();
        const step = engine.command(command);
        if (step.writes) return { committed: true, result: await commitPlan(step, hash(command), guard) };
        // The engine cannot observe a replacement committed by another tab.
        // Recheck before each prompt (including corrections) and final answer.
        if (step.request || command.op === "ask") await checkCurrent();
        else await checkReuse(command, step);
        return step;
      });
      if (output.committed) return output.result;
      guard();
      if (!output.request) {
        if (command.op === "ask") {
          findings.set(taskId, { ...command, ...checked, taskId, op: "save-answer" });
          while (findings.size > 8) findings.delete(findings.keys().next().value);
          return { ...output.result, taskId };
        }
        return output.result;
      }
      command.capture = output.capture;
      if (command.op === "ask" && output.answerCorrection === true) command.answerCorrection = true;
      const step = { stage: output.request.role, request: count + 1 };
      const wiki = command.op === "compile";
      notify(wiki ? { ...step, phase: "checking" } : step);
      let nextUpdate = 0;
      const reply = await generate(checked, output.request, controller.signal, undefined, async () => {
        await checkCurrent();
        if (wiki) notify({ ...step, phase: "waiting" });
      }, () => {
        if (!wiki || controller.signal.aborted || performance.now() < nextUpdate) return;
        nextUpdate = performance.now() + 1000;
        notify({ ...step, phase: "receiving" });
      });
      if (command.op === "ask") command.response = reply;
      else command.responses.push({ ...output.request, reply });
    }
    throw Error("The assistant exceeded its bounded request count");
  } catch (error) {
    if (controller.signal.reason === timeout && !error.id) throw timeout;
    throw error;
  } finally { clearTimeout(timer); active = null; }
}
async function dispatch(message, notify) {
  await ready();
  switch (message.op) {
    case "boot": return { ...(engine.command({ op: "status" }).result), assistant: !!(await store.settings()) };
    case "reload": return sequential(async () => { await reload(); return engine.command({ op: "status" }).result; });
    case "outcome": return sequential(async () => {
      const saved = await store.receipt(message.operationId);
      if (!saved) throw Error("No receipt is available. Copy your input, then reload and check saved work before retrying.");
      await reload();
      return { saved: true, result: saved.result };
    });
    case "settings": return store.settings();
    case "video-settings": {
      const current = await store.settings(undefined, "local-video"), previous = current ?? await store.settings(undefined, "video");
      try { return { language: engine.command({ op: "youtube-language", language: previous?.language ?? "en" }).result }; }
      catch { return { language: "en" }; }
    }
    case "configure-video": {
      const profile = { language: engine.command({ op: "youtube-language", language: message.profile?.language }).result };
      await store.settings(profile, "local-video"); return profile;
    }
    case "models": return models(message.endpoint);
    case "configure": { if (active) throw Error("Finish or cancel your assistant task before changing models"); const profile = await check(message.profile); await store.settings(profile); return profile; }
    case "compile": case "ask": return modelTask(message, notify);
    case "save-finding": case "brief": {
      const finding = findings.get(message.taskId); if (!finding) throw Error("This answer is no longer in memory. Ask the question again.");
      return sequential(() => execute(fresh({ ...finding, id: message.id ?? uuid(), now: message.now ?? new Date().toISOString(), op: message.op === "brief" ? "save-brief" : "save-answer", title: message.title })));
    }
    case "backup": return sequential(async () => {
      const snapshot = await store.snapshot(), copy = await createEngine(wasm);
      const status = copy.load(snapshot.files, snapshot.revision);
      if (!status || status.id !== message.vaultId) throw Error("The library changed. Reopen it before downloading a backup.");
      return { data: copy.exportArchive() };
    });
    case "inspect-backup": return sequential(async () => {
      if (active) throw Error("Finish or cancel the assistant before inspecting a backup");
      preview = null;
      const { id, revision } = engine.command({ op: "status" }).result;
      if (id !== message.vaultId) throw Error("The library changed. Reopen it before restoring a backup.");
      const candidate = await createEngine(wasm), summary = candidate.importArchive(new Uint8Array(message.data), revision + 1);
      preview = { candidate, summary, token: uuid(), baseRevision: revision, vaultId: id };
      return { ...summary, token: preview.token };
    });
    case "discard-backup": return sequential(() => {
      if (!preview || preview.token !== message.token) return false;
      preview = null;
      return true;
    });
    case "restore": return sequential(async () => {
      if (active || !preview || preview.vaultId !== message.vaultId || preview.token !== message.token || message.confirmation !== "REPLACE THIS LIBRARY") throw Error("Inspect the backup and confirm REPLACE THIS LIBRARY");
      const { candidate, summary, baseRevision } = preview;
      await store.replace(candidate.files(), baseRevision);
      engine = candidate; preview = null; findings.clear();
      return summary;
    });
    default: return sequential(() => execute(message));
  }
}
self.onmessage = event => {
  const { requestId, command } = event.data;
  if (command.op === "cancel") { cancel(); return; }
  const notify = progress => self.postMessage({ requestId, progress });
  dispatch(command, notify).then(result => self.postMessage({ requestId, result })).catch(error => self.postMessage({ requestId, error: error?.name === "AbortError" ? "Cancelled; no new proposal was saved" : error?.message ?? "This operation could not finish", code: error?.id ? "UNCERTAIN" : error?.code, operationId: error?.id }));
};
