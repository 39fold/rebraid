import { createRequests, createSearch, writesLibrary } from "./requests.js";
import { createModelChoices } from "./model-choices.js";
import { createDraftSaver } from "./draft-save.js";
const $ = id => document.getElementById(id);
const main = $("content"), dialog = $("dialog"), body = $("dialog-body");
const welcome = $("welcome");
let worker, workerFailed = false, uncertain = null, recoveryNumber = 0;
try { worker = new Worker("./worker.js", { type: "module" }); } catch { workerFailed = true; }
let sequence = 0, generation = 0, libraryGeneration = 0, selected = null, catalog, page = 0, dialogDirty = false, timer, dialogOrigin, dialogEpoch = 0, dialogBusy = false, questionDraft = "", modelBusy = false;
let activeDraft, pendingWrites = 0, interruptedWrite = false, pendingDownloads = 0;
let interactionGeneration = 0, dialogCleanup, sourceDraftMessage, viewCleanup;
let modelTaskView = null, modelSourceView = null;
// A direct activation (including assistive technology) can arrive without
// pointerdown or keydown while the initial catalogue is still loading.
for (const event of ["pointerdown", "keydown", "click", "wheel", "touchmove"]) document.addEventListener(event, () => { interactionGeneration++; }, { capture: true, passive: true });
const operation = (op, args = {}) => ({ op, id: crypto.randomUUID(), now: new Date().toISOString(), vaultId: catalog?.id, ...args });
const requests = createRequests(worker, {
  onUncertain: updateRecoveries,
  onFailure: () => {
    interruptedWrite = pendingWrites > 0;
    workerFailed = true; uncertain?.remove(); uncertain = null;
    updateSaveStatus();
    main.setAttribute("aria-busy", "false");
    say("The library stopped responding. Keep unsaved text before reloading.");
  },
});
function rpc(command, progress) {
  if (workerFailed) return Promise.reject(Error("The library is unavailable. Keep unsaved text, then reload this page."));
  if (!writesLibrary(command) && !["configure", "configure-video"].includes(command.op)) return requests.send(command, progress);
  pendingWrites++;
  updateSaveStatus();
  return requests.send(command, progress).finally(() => {
    pendingWrites--;
    updateSaveStatus();
  });
}
if (worker) worker.onmessage = ({ data }) => requests.receive(data);
if (worker) worker.onerror = () => requests.terminal(Error("The library stopped responding. Keep any unsaved text, then reload this page."));
function canReturnFocus(node) { return node?.isConnected && node !== document.body && !node.disabled && !node.closest("[hidden], [inert], dialog:not([open])") && (!dialog.open || dialog.contains(node)); }
function showUncertain() {
  $("cancel-task").disabled = true;
  clearTimeout(timer);
  const host = dialog.open ? dialog : $("notice");
  if (uncertain.parentNode !== host) host.append(uncertain);
}
function updateRecoveries(entries) {
  if (!entries.length) {
    uncertain?.remove(); uncertain = null;
  } else {
    uncertain ??= el("div");
    showUncertain();
    for (const entry of entries) if (!entry.panel) addRecovery(entry);
  }
  updateSaveStatus();
  renderModelFeedback();
}
function addRecovery(waiting) {
  const origin = document.activeElement;
  const panel = waiting.panel = el("div", null, { role: "alert" });
  const kind = { intake: "Source", draft: "Draft", approve: "Publication", reject: "Rejection", "youtube-capture": "Caption", compile: "Proposal" }[waiting.command.op] ?? "Library";
  const label = `${kind} save ${++recoveryNumber}`;
  const message = el("p", `${label} is uncertain. Your input is kept.`);
  const finish = (node, result, interaction, ownedFocus) => {
    const restoreFocus = ownedFocus && interactionGeneration === interaction && [node, document.body].includes(document.activeElement);
    panel.remove();
    if (node === stop) waiting.request.stop();
    else waiting.request.resolve(result);
    if (restoreFocus) (uncertain?.querySelector("button:enabled") ?? (canReturnFocus(origin) ? origin : dialog.open ? $("close-dialog") : main)).focus();
  };
  const check = button("Check whether it saved", async node => {
    if (node.disabled || !panel.isConnected) return;
    const ownedFocus = document.activeElement === node, interaction = interactionGeneration;
    node.disabled = stop.disabled = true;
    try {
      const outcome = await rpc({ op: "outcome", operationId: waiting.operationId });
      if (!panel.isConnected) return;
      if (outcome.saved !== true) throw Error("The save is still uncertain.");
      finish(node, outcome.result, interaction, ownedFocus);
    } catch (error) {
      if (!panel.isConnected) return;
      message.textContent = `${label}. ${error.message} If you stop waiting, your input stays available and library changes are paused until reload.`;
      node.disabled = stop.disabled = stop.hidden = false;
      if (ownedFocus && interactionGeneration === interaction && document.activeElement === document.body) node.focus();
    }
  });
  const stop = button("Keep input and stop waiting", node => finish(node, undefined, interactionGeneration, document.activeElement === node));
  stop.hidden = true;
  for (const node of [check, stop]) node.setAttribute("aria-label", `${node.textContent} · ${label}`);
  panel.append(message, check, stop); uncertain.append(panel);
  if (!["INPUT", "TEXTAREA", "SELECT"].includes(origin?.tagName) && !uncertain.contains(origin)) check.focus();
}
function el(tag, text, attrs = {}) { const node = document.createElement(tag); if (text !== null && text !== undefined) node.textContent = text; for (const [key, value] of Object.entries(attrs)) node.setAttribute(key, value); return node; }
function button(text, action, primary = false) { const node = el("button", text, { type: "button" }); if (primary) node.className = "primary"; node.addEventListener("click", () => action(node)); return node; }
function say(text) { if (uncertain) { showUncertain(); return; } const notice = $("notice"); if (notice.dataset.error) return; clearTimeout(timer); notice.setAttribute("role", "status"); notice.setAttribute("aria-live", "polite"); notice.textContent = text; timer = setTimeout(() => { notice.textContent = ""; }, 7000); }
function fail(error) {
  if (uncertain) { showUncertain(); return; }
  clearTimeout(timer); const notice = $("notice"); notice.dataset.error = "true";
  notice.removeAttribute("role"); notice.removeAttribute("aria-live");
  notice.replaceChildren(el("p", error.message, { role: "alert" }), button("Dismiss error", node => {
    const focused = document.activeElement === node; delete notice.dataset.error; notice.replaceChildren();
    if (uncertain) showUncertain();
    else if (focused && !dialog.open) main.focus({ preventScroll: true });
  }));
}
function field(container, title, type = "text", value = "", attrs = {}) {
  const id = `field-${++sequence}`, input = el(type === "textarea" || type === "select" ? type : "input", null, { id, ...attrs });
  if (input.tagName === "INPUT") input.type = type;
  input.value = value; container.append(el("label", title, { for: id }), input); return input;
}
function unsavedDialogMessage() {
  if (!dialog.open) return "";
  if (sourceDraftMessage) return sourceDraftMessage();
  return dialogDirty ? "Discard the unsaved text in this dialog?" : "";
}
function openDialog(title, build) {
  if (dialogBusy) { say("Finish the current save before opening another dialog."); return false; }
  const message = unsavedDialogMessage();
  if (message && !confirm(message)) return false;
  dialogCleanup?.(); dialogCleanup = null; sourceDraftMessage = null;
  dialogEpoch++; dialogDirty = false; dialogOrigin = document.activeElement; $("dialog-title").textContent = title; body.replaceChildren(); $("dialog-error").textContent = "";
  build(body); if (!dialog.open) dialog.showModal();
  updateSaveStatus();
  if (uncertain) showUncertain();
  (body.querySelector("input:not([type=file]), textarea, select, button") ?? $("close-dialog")).focus(); return true;
}
function closeDialog() {
  if (!dialog.open) return;
  if (dialogBusy) { say("Checking the save outcome…"); return; }
  const message = unsavedDialogMessage();
  if (message && !confirm(message)) return;
  const origin = dialogOrigin; dialogDirty = false; dialog.close();
  if (!dialog.open) (canReturnFocus(origin) ? origin : main).focus({ preventScroll: true });
}
$("close-dialog").onclick = closeDialog;
dialog.addEventListener("cancel", event => { event.preventDefault(); closeDialog(); });
dialog.addEventListener("close", () => {
  if (dialog.open) return;
  dialogCleanup?.(); dialogCleanup = null; sourceDraftMessage = null; dialogEpoch++; dialogBusy = false;
  updateSaveStatus();
  if (uncertain) showUncertain();
  // A delayed close event must not replace a newer task/editor focus target.
  const focused = document.activeElement;
  if (focused === document.body || dialog.contains(focused)) (canReturnFocus(dialogOrigin) ? dialogOrigin : main).focus({ preventScroll: true });
});
body.addEventListener("input", () => { dialogDirty = true; });
async function action(node, work, done) {
  if (node.disabled) return; const focused = document.activeElement, interaction = interactionGeneration; node.disabled = true; const epoch = dialogEpoch, modal = dialog.open && dialog.contains(node);
  const frozen = modal ? [...body.querySelectorAll("input, textarea, select, button")].map(input => [input, input.disabled]) : [];
  if (modal) { dialogBusy = true; for (const [input] of frozen) input.disabled = true; }
  try { const result = await work(); if (modal) dialogBusy = false; if (done && (!modal || dialog.open && epoch === dialogEpoch)) await done(result); }
  catch (error) { if (dialog.open && epoch === dialogEpoch) $("dialog-error").textContent = error.message; else fail(error); }
  finally { if (modal) { if (epoch === dialogEpoch || !dialog.open) dialogBusy = false; for (const [input, disabled] of frozen) if (input.isConnected) input.disabled = disabled; } if (node.isConnected) node.disabled = false; if (focused?.isConnected && focused !== document.body && interactionGeneration === interaction && [document.body, dialog].includes(document.activeElement) && (!dialog.open || dialog.contains(focused))) focused.focus({ preventScroll: true }); }
}
function heading(eyebrow, title, description) { main.replaceChildren(el("p", eyebrow, { class: "eyebrow" }), el("h1", title)); if (description) main.append(el("p", description, { class: "muted" })); }
function link(kind, id, title) { return el("a", title, { href: `#item/${kind}/${id}` }); }
function evidenceLink(citation, title = "Read source passage") {
  const a = el("a", title, { href: `#evidence/${citation.sourceHash}/${citation.start}/${citation.end}` }); return a;
}
// Keep the clock out of the live region. Only phase changes need announcing.
function renderTaskActivity() {
  const task = modelTaskView, activity = $("task-activity");
  activity.hidden = !task?.phase || task.state !== "running" || task.cancelRequested || task.libraryId !== catalog?.id;
  if (activity.hidden) return;
  const seconds = Math.floor((performance.now() - task.lastActivity) / 1000);
  let text = task.phase === "receiving" ? `Last data received ${seconds}s ago.` : `Waiting ${seconds}s.`;
  if (seconds >= 30 && task.phase === "waiting") text += " Ollama may be loading the model or handling another request.";
  activity.textContent = text;
}

function renderModelFeedback() {
  renderTaskActivity();
  const task = $("task"), focused = document.activeElement;
  const ownedFocus = focused !== document.body && (task.contains(focused) || focused === modelSourceView?.button);
  if (!modelTaskView || modelTaskView.libraryId !== catalog?.id && !modelBusy) {
    task.querySelectorAll("[data-task-result]").forEach(node => node.remove()); modelTaskView = null;
  }
  const current = modelTaskView?.libraryId === catalog?.id ? modelTaskView : null;
  const previous = !current && modelBusy && modelTaskView;
  task.hidden = !current && !previous; task.dataset.state = current?.state ?? (previous ? "running" : "idle");
  const message = previous ? "An assistant task from the previous library is still running. Cancel it before starting another task." : current?.message ?? "", error = current?.error ?? "";
  if ($("task-status").textContent !== message) $("task-status").textContent = message;
  $("task-error").hidden = !error; if ($("task-error").textContent !== error) $("task-error").textContent = error;
  $("cancel-task").hidden = !previous && current?.state !== "running";
  $("cancel-task").disabled = !!uncertain || !!modelTaskView?.cancelRequested;
  $("dismiss-task").hidden = !["failed", "setup", "stopped"].includes(current?.state);
  $("setup-task").hidden = current?.state !== "setup";
  if (modelSourceView?.button.isConnected) {
    const view = modelSourceView, matches = current?.sourceHash === view.sourceHash;
    view.button.disabled = modelBusy || workerFailed || !!uncertain || current?.state === "ready";
    view.status.textContent = uncertain ? "Check whether the previous change saved before preparing pages." : matches ? [current.message, current.error].filter(Boolean).join(" ") : previous ? message : modelBusy ? "Another assistant task is running. Its progress and Cancel control are below." : "";
    view.status.hidden = !view.status.textContent;
  }
  // Only replace focus lost by this render; do not interrupt typing or a modal.
  if (ownedFocus && !canReturnFocus(focused) && !dialog.open && [focused, document.body].includes(document.activeElement)) {
    const target = [task.querySelector("[data-task-result]"), $("cancel-task"), $("setup-task"), $("dismiss-task"), modelSourceView?.button].find(canReturnFocus);
    (target ?? main).focus();
  }
}
function clearModelFeedback() {
  modelTaskView = null; renderModelFeedback();
}
const search = createSearch(refresh, fail);
async function refresh() {
  search.cancel();
  const request = ++libraryGeneration;
  let result;
  try { result = await rpc({ op: "library", query: $("search").value, page }); }
  catch (error) { if (request === libraryGeneration) throw error; return; }
  if (request === libraryGeneration) renderCatalogue(result);
}
function renderCatalogue(result) {
  catalog = result; page = result.page; renderModelFeedback();
  $("review").hidden = !result.pending; $("review-count").textContent = result.pending;
  const focused = document.activeElement, focusHref = focused?.getAttribute("href"), focusText = focused?.textContent, ownedFocus = $("navigator").contains(focused);
  const list = $("library-list"); list.replaceChildren();
  for (const item of result.items) { const a = link(item.kind, item.id, item.title); a.append(el("small", item.summary)); if (selected?.id === item.id) a.setAttribute("aria-current", "true"); const row = el("li"); row.append(a); list.append(row); }
  if (!result.items.length) list.append(el("li", $("search").value ? "No matching titles" : "Add your first source to begin.", { class: "muted" }));
  const pager = $("pagination"); pager.replaceChildren();
  if (result.total > 20) { const previous = button("Previous", () => { page--; refresh().catch(fail); }); previous.disabled = page === 0; const next = button("Next", () => { page++; refresh().catch(fail); }); next.disabled = (page + 1) * 20 >= result.total; pager.append(previous, el("small", `${page + 1} / ${Math.ceil(result.total / 20)}`), next); }
  if (ownedFocus && !focused.isConnected && document.activeElement === document.body) {
    const target = [...$("navigator").querySelectorAll("a, button")].find(node => focusHref ? node.getAttribute("href") === focusHref : node.textContent === focusText && !node.disabled);
    (target ?? list.querySelector("a") ?? $("search")).focus();
  }
}
function navigateSafe() { return !activeDraft?.state().dirty || confirm("Leave this proposal with unsaved edits? Save the draft first to keep them."); }
let lastHash = location.hash || "#library";
const readingViews = new Map();
function rememberView() {
  const focused = document.activeElement;
  readingViews.set(lastHash, { x: scrollX, y: scrollY, href: main.contains(focused) ? focused.getAttribute("href") : null, timings: [...main.querySelectorAll("details[data-transcript]")].map(node => ({ id: node.dataset.transcript, open: node.open, offset: Number(node.dataset.offset ?? 0) })) });
}
document.addEventListener("click", event => { if (event.target.closest("a[href^='#']")) rememberView(); }, { capture: true });
window.addEventListener("hashchange", () => { if (!navigateSafe()) { history.replaceState(null, "", lastHash); return; } lastHash = location.hash; route().catch(fail); });
function saveUncertain() { return uncertain || requests.readOnly || interruptedWrite; }
function closeAtRisk() { return pendingWrites || pendingDownloads || saveUncertain() || activeDraft?.state().dirty; }
function updateSaveStatus() {
  const status = $("save-status");
  const text = saveUncertain() ? "Save unconfirmed." : workerFailed ? "Library unavailable."
    : pendingWrites ? "Saving changes…" : activeDraft?.state().dirty ? "Unsaved draft."
    : pendingDownloads ? "Preparing download…" : "Saved in this browser.";
  if (status.textContent !== text) status.textContent = text;
  // A dialog can acquire unsaved input through file selection as well as typing.
  if (dialog.open || closeAtRisk()) window.addEventListener("beforeunload", confirmClose);
  else window.removeEventListener("beforeunload", confirmClose);
}
function confirmClose(event) {
  if (!closeAtRisk() && !unsavedDialogMessage()) return;
  event.preventDefault();
  event.returnValue = true;
  activeDraft?.autosave();
}
document.addEventListener("visibilitychange", () => { if (document.hidden) activeDraft?.autosave(); });
window.addEventListener("pagehide", () => activeDraft?.autosave());
$("search").addEventListener("input", () => { page = 0; libraryGeneration++; search.changed(); });
async function route(restored) {
  viewCleanup?.(); viewCleanup = null;
  const token = ++generation, parts = location.hash.slice(1).split("/"), focusAtStart = document.activeElement, interactionAtStart = interactionGeneration; selected = null;
  $("nav-library").toggleAttribute("aria-current", parts[0] !== "connections"); $("nav-connections").toggleAttribute("aria-current", parts[0] === "connections");
  for (const id of ["nav-library", "nav-connections"]) if ($(id).hasAttribute("aria-current")) $(id).setAttribute("aria-current", "page");
  main.setAttribute("aria-busy", "true");
  try {
    if (parts[0] === "item" || parts[0] === "evidence") {
      const kind = parts[0] === "evidence" ? "source" : parts[1], id = parts[0] === "evidence" ? parts[1] : parts[2];
      const item = await rpc({ op: "item", kind, itemId: id }); if (token !== generation) return;
      selected = { kind, id }; await showItem(item, parts[0] === "evidence" ? { start: Number(parts[2]), end: Number(parts[3]) } : null, token);
    } else if (parts[0] === "answer") {
      const stored = answerViews.get(parts[1]);
      if (stored && stored.libraryId === catalog?.id) showAnswer(stored.answer);
      else heading("Temporary answer", "This answer is no longer open.", "Open a saved finding from Library, or ask the question again.");
    } else if (parts[0] === "connections") { const data = await rpc({ op: "connections" }); if (token !== generation) return; showConnections(data); }
    else if (parts[0] === "review" && parts[1]) { const review = await rpc({ op: "review", reviewId: parts[1] }); if (token !== generation) return; showReview(review); }
    else if (parts[0] === "reviews") { const reviews = await rpc({ op: "reviews" }); if (token !== generation) return; heading("Proposed changes", "Review", "A saved draft stays private until you publish the selected changes."); for (const review of reviews) { const a = el("a", review.titles.join(" · "), { href: `#review/${review.id}`, class: "card" }); main.append(a, el("p", `${review.titles.length} proposed change${review.titles.length === 1 ? "" : "s"}`, { class: "muted" })); } if (!reviews.length) main.append(el("p", "You're all caught up.")); }
    else main.replaceChildren(welcome);
    if (token === generation) {
      if (restored) renderCatalogue(restored); else await refresh();
      if (token === generation && !dialog.open && interactionGeneration === interactionAtStart && [focusAtStart, document.body, main].includes(document.activeElement)) {
        const saved = readingViews.get(location.hash || "#library");
        const focus = saved?.href ? [...main.querySelectorAll("a")].find(node => node.getAttribute("href") === saved.href) : null;
        (focus ?? main).focus({ preventScroll: true });
        if (saved) scrollTo(saved.x, saved.y);
      }
    }
  } finally { if (token === generation) main.setAttribute("aria-busy", "false"); }
}
async function showItem(item, passage, token) {
  heading(item.kind === "source" ? "Source" : item.kind === "answer" ? "Saved finding" : "Wiki page", item.title ?? item.question);
  const toolbar = el("div", null, { class: "toolbar" }); main.append(toolbar);
  if (item.kind === "source") {
    const prepare = button("Prepare Wiki pages", () => runModel({ op: "compile", sourceHash: item.id }, result => { location.hash = `#review/${result.id}`; }));
    const status = el("p", "", { id: `model-source-status-${++sequence}`, class: "muted" });
    prepare.setAttribute("aria-describedby", status.id); prepare.dataset.prepareWiki = "true";
    modelSourceView = { button: prepare, status, sourceHash: item.id };
    toolbar.append(prepare, button("Use a passage", () => excerpt(item))); main.append(status); renderModelFeedback();
    main.append(el("p", "Read and select a passage to create a cited page, or let your assistant propose Wiki pages for review.", { class: "muted" }));
  } else if (item.kind === "page") toolbar.append(button("Ask about this", () => askDialog(`What does ${item.title} tell us?`)), button("Edit page", () => editPage(item)));
  const content = el("pre", null, { id: "reading-text" }); const text = item.body ?? item.text;
  if (passage && Number.isSafeInteger(passage.start) && Number.isSafeInteger(passage.end) && passage.start >= 0 && passage.end > passage.start && passage.end <= text.length) { content.append(document.createTextNode(text.slice(0, passage.start)), el("mark", text.slice(passage.start, passage.end), { id: "passage" }), document.createTextNode(text.slice(passage.end))); } else content.textContent = text;
  main.append(content);
  const timingLoads = [];
  if (item.kind === "source") for (const [index, transcript] of (item.transcripts ?? []).entries()) timingLoads.push(showTranscriptTiming(item, transcript, passage, token, index));
  if (passage && !readingViews.has(location.hash)) requestAnimationFrame(() => { if (token === generation) $("passage")?.scrollIntoView({ block: "center" }); });
  if (item.citations?.length) { main.append(el("h2", "Evidence")); for (const citation of item.citations) { const proof = el("div", null, { class: "card" }); proof.append(el("blockquote", citation.quote), citation.sourceHash ? evidenceLink(citation) : link("page", citation.pageId, citation.pageTitle)); main.append(proof); } }
  if (item.kind === "answer") { toolbar.append(button("Create Wiki brief", () => openDialog("Create a Wiki brief", container => { const title = field(container, "Brief title", "text", item.question.slice(0, 120), { maxlength: "120" }); container.append(button("Create proposal", node => action(node, () => rpc(operation("brief-from-finding", { answerId: item.id, title: title.value })), result => { dialogDirty = false; dialog.close(); location.hash = `#review/${result.id}`; refresh().catch(fail); }), true)); }))); main.append(el("p", item.limits ?? "Generated findings should be checked against the cited evidence.", { class: "muted" })); return; }
  const related = el("section", null, { "aria-label": "Possible connections" }); main.append(related);
  rpc({ op: "suggestions", kind: item.kind, itemId: item.id }).then(leads => { if (token !== generation || !related.isConnected) return; if (leads.length) related.append(el("h2", "A few threads to follow"), el("p", "Related words suggest these passages may be worth comparing.", { class: "muted" })); for (const lead of leads) related.append(leadCard(lead, false)); }).catch(error => { if (token === generation) related.append(el("p", error.message)); });
  await Promise.all(timingLoads);
}
function showTranscriptTiming(item, transcript, passage, token, index) {
  const details = el("details", null, { "data-transcript": transcript.id, "data-offset": "0" }), summary = el("summary", `Transcript timing · ${transcript.fileName}`);
  details.append(summary, el("p", [transcript.language || "Language unknown", `${transcript.captionOrigin} caption origin`].join(" · "), { class: "muted" }));
  const status = el("p", "", { role: "status" }), list = el("ol", null, { id: `cues-${++sequence}` }), pager = el("div", null, { class: "toolbar" });
  details.append(status, list, pager); main.append(details);
  const saved = readingViews.get(location.hash || "#library")?.timings?.find(value => value.id === transcript.id);
  details.open = saved ? saved.open : !!passage && index === 0;
  details.dataset.offset = String(saved?.offset ?? 0);
  let requested = -1, requestNumber = 0, pending = Promise.resolve();
  const previous = button("Previous cues", node => { if (node.getAttribute("aria-disabled") !== "true") load(Math.max(0, Number(details.dataset.offset) - 40)); }), next = button("Next cues", node => { if (node.getAttribute("aria-disabled") !== "true") load(Number(details.dataset.offset) + 40); });
  for (const control of [previous, next]) control.setAttribute("aria-controls", list.id);
  pager.append(previous, next); pager.hidden = true;
  if (transcript.sourceUrl) details.append(el("a", `Open source video: ${transcript.sourceUrl} (new tab)`, { href: transcript.sourceUrl, target: "_blank", rel: "noopener noreferrer", class: "transcript-video" }));
  if (passage && index === 0) main.insertBefore(button("View timing for this passage", () => { details.open = true; summary.focus({ preventScroll: true }); details.scrollIntoView({ block: "start" }); }), $("reading-text"));
  function load(offset) {
    if (offset === requested) return pending;
    requested = offset; const request = ++requestNumber, focusAtRequest = document.activeElement, interactionAtRequest = interactionGeneration;
    for (const control of [previous, next]) control.setAttribute("aria-disabled", "true");
    status.textContent = "Reading preserved caption timing…"; details.setAttribute("aria-busy", "true");
    const command = { op: "transcript", sourceHash: item.id, transcriptId: transcript.id, vaultId: item.vaultId, offset };
    if (passage) Object.assign(command, { start: passage.start, end: passage.end });
    pending = rpc(command).then(data => {
      if (token !== generation || request !== requestNumber || !details.isConnected) return;
      details.dataset.offset = String(offset); list.replaceChildren();
      summary.textContent = `Transcript timing · ${data.cueCount} cues · ${transcript.fileName}`;
      status.textContent = data.total ? `${passage ? `This passage intersects ${data.total} caption cues. ` : ""}Showing ${offset + 1}–${offset + data.cues.length} of ${data.total}.` : "This passage has no caption text with a timing reference.";
      for (const cue of data.cues) {
        const row = el("li", null, { value: String(cue.index + 1) }), label = `${cue.startLabel} – ${cue.endLabel}`;
        row.append(cue.end > cue.start ? evidenceLink({ sourceHash: item.id, start: cue.start, end: cue.end }, label) : el("span", label));
        if (cue.speakers.length) row.append(el("p", cue.speakers.join(", "), { class: "muted" }));
        row.append(el("p", cue.text || "No caption text", { class: "cue-text" }));
        if (cue.seekLabel !== cue.startLabel) row.append(el("p", `Passage reference: ${cue.seekLabel}`, { class: "muted" }));
        if (cue.seekUrl) row.append(el("a", `Open video near ${cue.seekLabel} (new tab)`, { href: cue.seekUrl, target: "_blank", rel: "noopener noreferrer" }));
        list.append(row);
      }
      previous.setAttribute("aria-disabled", String(offset === 0)); next.setAttribute("aria-disabled", String(!data.hasMore)); pager.hidden = data.total <= 40;
      if (focusAtRequest && !focusAtRequest.isConnected && document.activeElement === document.body && interactionGeneration === interactionAtRequest) (list.querySelector("a") ?? summary).focus({ preventScroll: true });
    }).catch(error => {
      if (token !== generation || request !== requestNumber || !details.isConnected) return;
      requested = -1; status.textContent = error.message; const row = el("li"); row.append(button("Try reading timing again", () => load(offset))); list.replaceChildren(row);
    }).finally(() => { if (request === requestNumber) details.setAttribute("aria-busy", "false"); });
    return pending;
  }
  details.addEventListener("toggle", () => { if (details.open) load(Number(details.dataset.offset)); });
  return details.open ? load(saved?.offset ?? 0) : Promise.resolve();
}
function excerpt(item) {
  const selection = getSelection(), reading = $("reading-text"); let start = 0, end = Math.min(1000, item.body.length);
  if (selection && !selection.isCollapsed && (!reading.contains(selection.anchorNode) || !reading.contains(selection.focusNode))) { say("Select the passage within the source text. Timing controls are separate from the cited text."); return; }
  if (selection?.rangeCount && reading.contains(selection.anchorNode) && reading.contains(selection.focusNode)) { const range = selection.getRangeAt(0), prefix = range.cloneRange(); prefix.selectNodeContents(reading); prefix.setEnd(range.startContainer, range.startOffset); start = prefix.toString().length; end = start + range.toString().length; }
  openDialog("Create a cited page", container => {
    container.append(el("p", "Select up to 4000 characters in the source, then check the passage below. This creates a proposal for review."), el("blockquote", item.body.slice(start, end)));
    const title = field(container, "Page title", "text", item.title.slice(0, 120), { maxlength: "120" });
    container.append(button("Create proposal", node => action(node, () => rpc(operation("excerpt", { sourceHash: item.id, start, end, title: title.value })), async result => { dialogDirty = false; dialog.close(); location.hash = `#review/${result.id}`; await refresh(); }), true));
  });
}
function editPage(item) {
  openDialog("Edit Wiki page", container => {
    container.append(el("p", "Your edit becomes a proposal. Keep claims and their cited evidence together.")); const text = field(container, "Page text", "textarea", item.body, { maxlength: "20000" });
    container.append(button("Create proposal", node => action(node, () => rpc(operation("edit-page", { itemId: item.id, revision: item.revision, body: text.value })), result => { dialogDirty = false; dialog.close(); location.hash = `#review/${result.id}`; refresh().catch(fail); }), true));
  });
}
function leadCard(lead, kept, changed = () => {}) {
  const card = el("article", null, { class: "lead" }), label = el("p", "", { class: "lead-label" });
  const columns = el("div", null, { class: "split" });
  for (const end of [lead.a, lead.b]) { const column = el("div"); column.append(link(end.kind, end.id, end.title), el("blockquote", end.quote), evidenceLink(end, "Read original passage")); columns.append(column); }
  const explanation = el("p", null, { class: "muted lead-explanation" });
  const actions = el("div", null, { class: "toolbar" });
  const vaultId = catalog.id;
  function describe() {
    label.textContent = kept ? `Kept lead · Tentative${lead.stale ? " · Page changed" : ""}` : "Possible connection";
    explanation.textContent = kept ? lead.note : lead.reason;
    explanation.hidden = !explanation.textContent;
    toggle.textContent = kept ? "Remove lead" : "Keep lead";
    toggle.classList.toggle("primary", !kept);
    annotate.textContent = !kept ? "Keep with note" : lead.note ? "Edit note" : "Add note";
  }
  function keep(result) {
    lead = result; kept = true; describe();
    changed("keep", lead, card);
    say("Lead kept · Tentative");
  }
  const toggle = button("", async node => {
    const focused = document.activeElement === node, interaction = interactionGeneration;
    const command = kept
      ? operation("remove-lead", { vaultId, leadId: lead.id, expectedNote: lead.note })
      : operation("keep-lead", { vaultId, a: lead.a, b: lead.b });
    annotate.disabled = true;
    await action(node, () => rpc(command), result => {
      if (!card.isConnected) return;
      const restoreFocus = focused && interactionGeneration === interaction && [node, document.body].includes(document.activeElement);
      if (kept) {
        const target = card.nextElementSibling?.querySelector("button, a") ?? card.previousElementSibling?.querySelector("button, a") ?? main;
        card.remove(); changed("remove", lead, card); if (restoreFocus) target.focus(); say("Lead removed");
      } else {
        keep(result); node.disabled = false; if (restoreFocus) node.focus({ preventScroll: true });
      }
    });
    annotate.disabled = false;
  });
  const annotate = button("", origin => {
    openDialog(origin.textContent, container => {
      container.append(el("p", `${lead.a.title} · ${lead.b.title}`));
      const input = field(container, "Lead note", "textarea", lead.note ?? "", { placeholder: "Why are these passages worth keeping together?" });
      const save = button(kept ? "Save note" : "Keep lead and note", node => action(node, () => {
        const note = input.value.trim() ? input.value : "";
        return rpc(kept
          ? operation("edit-lead-note", { vaultId, leadId: lead.id, expectedNote: lead.note, note })
          : operation("keep-lead", { vaultId, a: lead.a, b: lead.b, note }));
      }, result => {
        dialogDirty = false; dialog.close();
        if (!card.isConnected) return;
        if (kept) {
          lead.note = result.note;
          describe(); changed("note", lead, card);
          say(lead.note ? "Note saved" : "Note cleared");
        } else keep(result);
        origin.focus();
      }), true);
      const controls = el("div", null, { class: "toolbar" });
      controls.append(save, button("Cancel", closeDialog));
      container.append(controls);
    });
  });
  actions.append(toggle, annotate);
  card.append(label, columns, explanation, actions);
  describe();
  return card;
}
const graphViews = new Map();
// Keep labels clear of dots, earlier labels and the lines they describe.
function placeMapLabels(items, links) {
  const boxes = items.map(({ x, y, radius }) => [x - radius, y - radius, x + radius, y + radius]);
  const widths = items.map(item => item.label.getComputedTextLength());
  for (const [index, { x, y, radius, label }] of items.entries()) {
    const half = widths[index] / 2 + 3, gap = radius + 4;
    const offsets = [[0, gap + 9], [0, -gap - 9], [gap + half, 0], [-gap - half, 0]];
    let best, cost = Infinity;
    for (const [dx, dy] of offsets) {
      const left = x + dx - half, right = x + dx + half, top = y + dy - 9, bottom = y + dy + 9;
      let score = 0;
      for (const [l, t, r, b] of boxes) if (l < right && r > left && t < bottom && b > top) score += 100;
      for (const [a, b] of links) {
        if (Math.max(a.y, b.y) < top || Math.min(a.y, b.y) > bottom ||
            Math.max(a.x, b.x) < left || Math.min(a.x, b.x) > right) continue;
        // Project the label rectangle onto the normal of the line.
        const nx = a.y - b.y, ny = b.x - a.x;
        if (Math.abs((x + dx - a.x) * nx + (y + dy - a.y) * ny) <= half * Math.abs(nx) + 9 * Math.abs(ny)) score++;
      }
      if (score < cost) { cost = score; best = [left, top, right, bottom]; }
      if (!score) break;
    }
    boxes.push(best);
    label.setAttribute("x", best[0] + half);
    label.setAttribute("y", best[1] + 14);
  }
}
function showConnections(data) {
  heading("Follow your curiosity", "Connections", "Compare promising passages across your Wiki. Possible connections and kept leads stay tentative until you publish a relationship.");
  const kept = el("section", null, { "aria-label": "Kept leads" }), possible = el("section", null, { "aria-label": "Possible Wiki connections" });
  const empty = el("p", "Keep a useful lead to return to it here.", { class: "muted" });
  kept.append(el("h2", "Kept leads"), empty); main.append(kept, possible);
  possible.append(el("h2", "Possible Wiki connections"), el("p", "These cited passages share specific words. Compare their meaning before keeping a lead.", { class: "muted" }));
  let updateMap = () => {};
  const pairKey = lead => [lead.a.id, lead.b.id].sort().join("|");
  const updateGroups = () => { empty.hidden = kept.querySelector("article") !== null; possible.hidden = possible.querySelector("article") === null; };
  const changed = (operation, lead, card) => {
    if (operation === "keep") { data.leads.push(lead); data.suggestions = (data.suggestions ?? []).filter(item => pairKey(item) !== pairKey(lead)); kept.append(card); }
    else if (operation === "remove") data.leads = data.leads.filter(item => item.id !== lead.id);
    updateGroups(); updateMap();
  };
  for (const lead of data.leads) kept.append(leadCard(lead, true, changed));
  for (const lead of data.suggestions ?? []) possible.append(leadCard(lead, false, changed));
  updateGroups(); main.append(el("h2", "Your Wiki map"));
  if (!data.nodes.length) { main.append(el("p", "Review your first cited page to begin the map.")); return; }
  const ns = "http://www.w3.org/2000/svg", svg = document.createElementNS(ns, "svg");
  svg.setAttribute("class", "graph"); svg.setAttribute("role", "img"); svg.setAttribute("aria-label", "Wiki relationship map. Every page and connection is also listed below.");
  const key = catalog?.id ?? "library", savedView = graphViews.has(key); let view = graphViews.get(key) ?? [-360, -260, 720, 520];
  const update = () => { svg.setAttribute("viewBox", view.join(" ")); graphViews.set(key, [...view]); }; update();
  const nodes = new Map(data.nodes.map(node => [node.id, node]));
  for (const item of data.nodes) {
    const a = document.createElementNS(ns, "a"); a.setAttribute("href", `#item/page/${item.id}`); a.setAttribute("aria-label", item.title);
    const circle = document.createElementNS(ns, "circle"); circle.setAttribute("cx", item.x); circle.setAttribute("cy", item.y);
    const ring = circle.cloneNode(); ring.setAttribute("class", "suggestion-ring");
    const title = document.createElementNS(ns, "title"); a.append(title, circle, ring);
    const label = document.createElementNS(ns, "text"); label.setAttribute("text-anchor", "middle"); label.textContent = item.title.length > 28 ? item.title.slice(0, 27) + "…" : item.title;
    Object.assign(item, { circle, ring, label, tooltip: title, neighbours: new Set() });
    if (data.nodes.length > 60) label.classList.add("dense-label"); a.append(label); svg.append(a);
  }
  const controls = el("div", null, { class: "toolbar", "aria-label": "Map controls" });
  for (const [name, dx, dy] of [["Left", -1, 0], ["Right", 1, 0], ["Up", 0, -1], ["Down", 0, 1]]) controls.append(button(name, () => { view[0] += dx * view[2] / 4; view[1] += dy * view[3] / 4; update(); }));
  for (const [label, factor] of [["Zoom in", .8], ["Zoom out", 1.25]]) controls.append(button(label, () => { const width = view[2] * factor; if (width < 50 || width > 20000) return; view = [view[0] + view[2] * (1 - factor) / 2, view[1] + view[3] * (1 - factor) / 2, width, view[3] * factor]; update(); }));
  const fit = () => {
    const box = svg.getBBox(), width = Math.max(280, box.width + 48), height = Math.max(180, box.height + 48);
    view = [box.x + (box.width - width) / 2, box.y + (box.height - height) / 2, width, height]; update();
  };
  controls.append(button("Fit map", fit));
  main.append(controls, svg,
    el("p", "Larger dots connect to more pages through published links or kept leads. Rings and dotted lines mark suggestions. Dashed lines mark kept leads or links that need checking.", { class: "muted" }),
    el("p", "Connected pages pull together. For leads and suggestions, more shared wording in the two passages pulls them closer. Distance also depends on other connections and says nothing about accuracy.", { class: "muted" }));
  const details = el("details"); details.open = true;
  const summary = el("summary"), list = el("ul"); details.append(summary, list); main.append(details);
  updateMap = () => {
    const edges = (data.edges ?? []).filter(edge => nodes.has(edge.from) && nodes.has(edge.to));
    const pairs = new Set(edges.map(edge => [edge.from, edge.to].sort().join("|")));
    for (const [leads, type] of [[data.leads, "tentative_lead"], [data.suggestions ?? [], "possible_connection"]]) for (const lead of leads) {
      if (lead.a.kind !== "page" || lead.b.kind !== "page" || !nodes.has(lead.a.id) || !nodes.has(lead.b.id)) continue;
      const key = pairKey(lead); if (pairs.has(key)) continue; pairs.add(key);
      edges.push({ from: lead.a.id, to: lead.b.id, type, explanation: lead.reason ?? lead.note, stale: lead.stale });
    }
    for (const line of svg.querySelectorAll("line")) line.remove();
    for (const item of data.nodes) { item.neighbours.clear(); item.suggested = false; }
    for (const edge of edges) {
      const a = nodes.get(edge.from), b = nodes.get(edge.to), line = document.createElementNS(ns, "line");
      if (edge.type === "possible_connection") a.suggested = b.suggested = true;
      else if (a !== b) { a.neighbours.add(b.id); b.neighbours.add(a.id); }
      for (const [attr, value] of Object.entries({ x1: a.x, y1: a.y, x2: b.x, y2: b.y })) line.setAttribute(attr, value);
      line.dataset.connection = edge.type;
      if (edge.type === "possible_connection") line.setAttribute("stroke-dasharray", "2 5"); else if (edge.type === "tentative_lead" || edge.stale) line.setAttribute("stroke-dasharray", "8 4");
      svg.insertBefore(line, svg.firstChild);
    }
    for (const item of data.nodes) {
      const count = item.neighbours.size;
      const radius = Math.min(19, 5 + 4 * Math.sqrt(count));
      item.circle.setAttribute("r", radius);
      item.radius = radius + (item.suggested ? 4 : 0);
      item.ring.setAttribute("r", item.suggested ? item.radius : 0);
      item.count = `${count} connected page${count === 1 ? "" : "s"}`;
      item.tooltip.textContent = `${item.title} · ${item.count}${item.suggested ? " · Has suggestions" : ""}`;
    }
    if (data.nodes.length <= 60) placeMapLabels(data.nodes, edges.map(edge => [nodes.get(edge.from), nodes.get(edge.to)]));
    else for (const item of data.nodes) {
      item.label.setAttribute("x", item.x);
      item.label.setAttribute("y", item.y + item.radius + 18);
    }
    const focused = document.activeElement, href = list.contains(focused) ? focused.getAttribute("href") : null;
    list.replaceChildren(); summary.textContent = `All ${data.nodes.length} pages and ${edges.length} connections`;
    for (const item of data.nodes) {
      const row = el("li"); row.append(link("page", item.id, item.title), ` · ${item.count}`);
      const outgoing = edges.filter(edge => edge.from === item.id);
      if (!outgoing.length) row.append(document.createTextNode(" · No outgoing connections"));
      for (const edge of outgoing) {
        const line = el("p"); line.append(document.createTextNode(`${edge.type.replaceAll("_", " ")}${edge.stale ? " (needs checking)" : ""} → `), link("page", edge.to, nodes.get(edge.to).title));
        if (edge.explanation) line.append(document.createTextNode(`: ${edge.explanation}`)); row.append(line);
      }
      list.append(row);
    }
    if (href && !focused.isConnected && document.activeElement === document.body) [...list.querySelectorAll("a")].find(node => node.getAttribute("href") === href)?.focus();
  };
  updateMap();
  if (!savedView) fit();
}
function reviewEvidence(change, draft, heading, links = true) {
  const original = change.page.citations ?? [];
  // An explicit empty array removes the original citations. A missing field
  // inherits them, matching the portable draft and publication rules.
  const effective = Object.hasOwn(draft, "citations") ? draft.citations ?? [] : original;
  const group = el("div", null, { "data-review-evidence": "" });
  if (!original.length && !effective.length) return group;
  group.append(el("h3", heading));
  // Several claims may cite the same immutable span.
  const retained = new Map();
  const span = c => `${c.sourceHash}:${c.start}:${c.end}`;
  for (const citation of effective) {
    const key = span(citation);
    retained.set(key, (retained.get(key) ?? 0) + 1);
  }
  let removed = 0;
  for (const citation of original) {
    const key = span(citation), count = retained.get(key);
    if (count) retained.set(key, count - 1);
    else removed++;
  }
  if (removed) group.append(el("p", effective.length
    ? `${removed} original citation${removed === 1 ? "" : "s"} removed.`
    : "All original citations removed."));
  for (const citation of effective) {
    group.append(el("p", citation.claim), el("blockquote", citation.quote));
    if (links) group.append(evidenceLink(citation));
  }
  return group;
}
function showReview(review) {
  heading("Proposed Wiki changes", "Review before publishing", "Edits and choices save automatically in this browser. Publishing requires your confirmation of the selected count.");
  const drafts = [], inputs = [], viewToken = generation, libraryId = catalog.id;
  const mutable = review.status === "pending";
  const status = el("p", "Draft saved", { id: `draft-status-${++sequence}`, role: "status", "aria-live": "polite", "aria-atomic": "true" });
  let saver, compare, lastEditor;
  const includeAll = mutable && review.changes.length > 1 ? button("Include all", node => action(node, async () => {
    if (viewToken !== generation || catalog.id !== libraryId) return;
    let changed = false;
    for (const { select } of inputs) if (select.value !== "include") { select.value = "include"; changed = true; }
    if (changed) saver.changed();
    await saver.flush();
  })) : null;
  if (includeAll) {
    includeAll.setAttribute("aria-describedby", status.id);
    const choices = el("div", null, { class: "toolbar" }); choices.append(includeAll); main.append(choices);
  }
  for (const [index, change] of review.changes.entries()) {
    const titleId = `review-change-${++sequence}`;
    const card = el("section", null, { class: "card", role: "group", "aria-labelledby": titleId });
    card.append(el("h2", change.page.title, { id: titleId }), el("small", change.action === "new" ? "New page" : change.action === "delete" ? "Delete page" : "Update page"));
    const select = field(card, "Include this change", "select", "", { "aria-describedby": status.id });
    for (const [value, label] of [["pending", "Choose…"], ["include", "Include"], ["exclude", "Leave out"]]) select.append(el("option", label, { value }));
    select.value = review.draft[index].decision; select.disabled = !mutable;
    const text = field(card, "Page text", "textarea", review.draft[index].body, { maxlength: "20000", class: "review-body", "aria-describedby": status.id });
    text.readOnly = !mutable || change.action === "delete";
    const evidence = reviewEvidence(change, review.draft[index], "Evidence");
    card.append(evidence);
    drafts.push({ ...review.draft[index] }); inputs.push({ select, text, evidence });
    if (mutable) for (const input of [select, text]) { input.addEventListener("input", () => saver.changed()); input.addEventListener("focus", () => { lastEditor = input; }); }
    main.append(card);
  }
  if (!mutable) { status.textContent = review.status === "applied" ? "These changes have already been published. This is the saved review." : "This proposal was rejected. Its saved text remains available here."; main.append(status); return; }
  const readDraft = () => drafts.map((item, index) => ({ ...item, decision: inputs[index].select.value, body: inputs[index].text.value }));
  function closeComparisonToEditor() {
    const target = lastEditor?.isConnected ? lastEditor : inputs[0].text;
    dialogOrigin = target; dialogDirty = false; dialog.close();
    if (viewToken === generation && catalog.id === libraryId && canReturnFocus(target)) target.focus({ preventScroll: true });
  }
  saver = createDraftSaver({
    read: readDraft,
    write: async draft => {
      const updated = await rpc(operation("draft", { vaultId: libraryId, reviewId: review.id, version: review.version, reviewHash: review.reviewHash, draft }));
      review.version = updated.version; review.reviewHash = updated.reviewHash; review.draft = updated.draft ?? draft; return updated;
    },
    onState: state => {
      if (viewToken !== generation) return;
      updateSaveStatus(); if (compare) compare.hidden = !state.error;
      const text = state.error?.code === "UNRESOLVED" ? state.error.message : state.error ? `Draft not saved: ${state.error.message} Your edits are kept. Retry saving or compare the saved draft.` : state.saving ? "Saving draft…" : state.dirty ? "Unsaved changes" : "Draft saved";
      if (status.textContent !== text) status.textContent = text;
    },
  });
  activeDraft = saver;
  viewCleanup = () => {
    saver.dispose(); activeDraft = null; updateSaveStatus();
    if (includeAll) includeAll.disabled = true;
    for (const item of inputs) { item.select.disabled = true; item.text.readOnly = true; }
  };
  compare = button("Compare saved draft", node => action(node, async () => {
    const current = await rpc({ op: "reload" });
    if (current.id !== libraryId) throw Error("The open library changed. Your local text is kept; open the intended library before continuing.");
    return rpc({ op: "review", vaultId: libraryId, reviewId: review.id });
  }, latest => {
    if (viewToken !== generation || catalog.id !== libraryId || !saver.state().error) return;
    const opened = openDialog("Compare draft versions", container => {
      container.append(el("p", "Your text is kept in the review. Compare it with the saved version before choosing what to retain."));
      const local = readDraft();
      for (const [index, item] of local.entries()) {
        container.append(el("h3", review.changes[index].page.title), el("p", `Your choice: ${item.decision}. Saved choice: ${latest.draft[index]?.decision ?? "unavailable"}.`));
        field(container, "Your unsaved text", "textarea", item.body, { readonly: "", class: "review-body" });
        container.append(reviewEvidence(review.changes[index], item, "Your evidence", false));
        field(container, "Saved text", "textarea", latest.draft[index]?.body ?? "", { readonly: "", class: "review-body" });
        if (latest.draft[index]) container.append(reviewEvidence(latest.changes[index], latest.draft[index], "Saved evidence", false));
      }
      const sameProposal = latest.status === "pending" && JSON.stringify(latest.changes) === JSON.stringify(review.changes);
      if (sameProposal) {
        container.append(button("Use saved draft", () => {
          review.version = latest.version; review.reviewHash = latest.reviewHash; review.draft = latest.draft;
          drafts.splice(0, drafts.length, ...latest.draft.map(item => ({ ...item })));
          for (const [index, item] of latest.draft.entries()) {
            const input = inputs[index];
            input.select.value = item.decision; input.text.value = item.body;
            const evidence = reviewEvidence(latest.changes[index], item, "Evidence");
            input.evidence.replaceWith(evidence); input.evidence = evidence;
          }
          saver.acceptSaved(); closeComparisonToEditor();
        }));
        container.append(button("Replace saved draft with my edits", control => action(control, async () => {
          review.version = latest.version; review.reviewHash = latest.reviewHash; await saver.flush();
        }, closeComparisonToEditor)));
      } else {
        container.append(el("p", "The proposal was published, rejected or changed. Copy any text you need before opening its saved version."));
        container.append(button("Discard my edits and open saved version", control => action(control, () => rpc({ op: "reload" }), async () => {
          dialogDirty = false; dialog.close(); await route();
        })));
      }
    });
    if (opened) dialogOrigin = compare;
  }));
  compare.hidden = true;
  const toolbar = el("div", null, { class: "toolbar" });
  toolbar.append(button("Save draft", node => action(node, () => saver.flush())), button("Publish selected", node => action(node, async () => {
    await saver.flush();
    if (viewToken !== generation || saver.state().dirty) return;
    const count = review.draft.filter(item => item.decision === "include").length;
    if (!count || review.draft.some(item => item.decision === "pending")) throw Error("Choose Include or Leave out for every change before publishing");
    confirmation("Publish Wiki changes", `Publish ${count} selected change${count === 1 ? "" : "s"}?`, `APPLY ${count} CHANGES`, async confirmation => {
      await rpc(operation("approve", { vaultId: libraryId, reviewId: review.id, version: review.version, reviewHash: review.reviewHash, confirmation }));
      saver.dispose(); await refresh(); location.hash = "#reviews"; say("Wiki changes published");
    });
  }), true), button("Reject proposal", node => action(node, async () => {
    await saver.flush(); if (viewToken !== generation || saver.state().dirty) return;
    confirmation("Reject proposal", "Keep the original evidence and saved draft in history; reject this proposal.", "REJECT 1 REVIEW", async confirmation => {
      await rpc(operation("reject", { vaultId: libraryId, reviewId: review.id, version: review.version, reviewHash: review.reviewHash, confirmation }));
      saver.dispose(); await refresh(); location.hash = "#reviews";
    });
  })));
  toolbar.append(compare); main.append(toolbar, status);
}
function confirmation(title, description, expected, perform) {
  return openDialog(title, container => { container.append(el("p", description)); const input = field(container, `Type ${expected}`, "text", "", { autocomplete: "off", spellcheck: "false" }); container.append(button("Confirm", node => action(node, async () => { if (input.value !== expected) throw Error(`Type ${expected} exactly`); await perform(input.value); }, () => { dialogDirty = false; dialog.close(); }), true)); });
}
function videoSource(container, canStart) {
  const section = el("details"); section.append(el("summary", "From YouTube videos or a playlist")); container.append(section);
  const urls = field(section, "YouTube URLs", "textarea", "", { rows: "3", class: "video-urls", spellcheck: "false", autocapitalize: "off", placeholder: "https://www.youtube.com/watch?v=…" });
  const hint = el("small", "Separate up to 100 video URLs with commas, semicolons or new lines. Paste a playlist on its own.", { id: `video-hint-${++sequence}` });
  section.append(hint);
  const language = field(section, "Caption language", "text", "en", { maxlength: "63" });
  const setup = el("details"); setup.append(el("summary", "Local video import (optional)"), el("p", "On a computer that permits local tools, install yt-dlp and its required local JavaScript runtime yourself. In the Rebraid project folder, run:"), el("pre", "odin run build.odin -file -- local"), el("p", "Stop the static preview first if it already uses port 8080. Open http://127.0.0.1:8080/preview/ and keep the helper running; Ctrl+C stops it. Keep the same address and port as your existing library. Changing the address opens a different browser library; use backup/restore if needed.")); section.append(setup);
  const network = el("p", "Find transcripts uses the optional local helper to contact YouTube directly. No relay or model is used. You can always choose a caption file instead.", { class: "muted" }); section.append(network);
  const status = el("p", "", { id: `video-status-${++sequence}`, role: "status", "aria-live": "polite" }), preview = el("div", null, { class: "video-preview" }), controls = el("div", null, { class: "toolbar" });
  urls.setAttribute("aria-describedby", `${hint.id} ${status.id}`);
  const epoch = dialogEpoch, vaultId = catalog.id; let profile = { language: "en" }, importer, controller, videos = [], busy = false, languageEdited = false;
  const ownsDialog = () => dialog.open && dialogEpoch === epoch;
  const live = () => ownsDialog() && catalog.id === vaultId;
  let pending = false, hasSavedCaptions = false;
  const hasPendingInput = () => pending || videos.some(video => video.chosen && !video.saved);
  const dispose = () => { controller?.abort(); importer?.close(); importer = null; };
  dialogCleanup = dispose;
  rpc({ op: "video-settings" }).then(value => { if (live() && !languageEdited && !busy) language.value = value.language; }).catch(error => { if (live()) $("dialog-error").textContent = error.message; });
  const freeze = value => {
    busy = value; dialogBusy = value;
    for (const input of body.querySelectorAll("input, textarea, select, button")) if (input !== cancel) {
      if (value) { input.dataset.videoDisabled = input.disabled ? "yes" : "no"; input.disabled = true; }
      else if (input.dataset.videoDisabled) { input.disabled = input.dataset.videoDisabled === "yes"; delete input.dataset.videoDisabled; }
    }
    progress.hidden = false; cancel.hidden = !value; if (value) { cancel.disabled = false; cancel.focus(); } if (!value) { render(); find.disabled = false; }
  };
  const cancel = button("Stop video import", () => { dispose(); cancel.disabled = true; status.textContent = "Stopping after the current save is checked…"; }); cancel.hidden = true;
  function finish(batch = false) {
    if (!ownsDialog()) return;
    freeze(false);
    if (!live()) {
      dispose();
      find.disabled = importButton.disabled = retry.disabled = true;
      status.textContent = "The library changed. Copy any unsaved text, then reopen Add source in the intended library.";
      $("close-dialog").focus();
      return;
    }
    let target = find;
    if (!done.hidden) target = done;
    else if (!section.open) target = section.querySelector("summary");
    else if (batch && !retry.hidden) target = retry;
    else if (batch && !importButton.disabled) target = importButton;
    target.focus();
  }
  function invalidate() { if (busy) return; pending = true; dispose(); videos = []; preview.replaceChildren(); status.textContent = ""; progress.hidden = true; find.textContent = "Find transcripts"; render(); }
  urls.addEventListener("input", invalidate);
  language.addEventListener("input", () => { languageEdited = true; invalidate(); });
  function render() {
    retry.hidden = !videos.some(video => video.chosen && video.status === "Failed");
    const selected = videos.filter(video => video.chosen && !video.saved).length;
    const complete = live() && !busy && videos.length > 0 && !hasPendingInput();
    done.hidden = !complete;
    chooseFile.hidden = complete;
    importButton.hidden = !videos.length || complete;
    for (const video of videos) video.check.disabled = busy || video.saved;
    importButton.textContent = `Import captions from ${selected} video${selected === 1 ? "" : "s"}`; importButton.disabled = busy || !selected || !live();
    retry.textContent = `Retry ${videos.filter(video => video.chosen && video.status === "Failed").length} failed`; retry.disabled = busy || !live();
  }
  async function connect() {
    if (importer) return importer;
    status.textContent = "Connecting to the local helper…";
    const { openLocalImporter } = await import("./video.js");
    importer = await openLocalImporter(profile, { signal: controller.signal }); return importer;
  }
  const find = button("Find transcripts", async () => {
    if (busy || !live()) return;
    if (!canStart()) { $("dialog-error").textContent = "Wait for the selected file to finish loading"; return; }
    languageEdited = true; invalidate(); controller = new AbortController(); freeze(true);
    try {
      const inputs = await rpc({ op: "youtube-inputs", inputUrls: urls.value });
      if (!live() || controller.signal.aborted) return;
      profile = await rpc({ op: "configure-video", profile: { language: language.value.trim() } });
      if (!live() || controller.signal.aborted) return;
      const runtime = await connect();
      const found = [], unavailable = [];
      let title = "YouTube videos";
      // The local helper owns one retrieval at a time. Verify each reply before moving on.
      for (const [index, input] of inputs.entries()) {
        if (!live() || controller.signal.aborted) return;
        const playlist = input.kind === "playlist";
        status.textContent = playlist ? "Finding videos…" : `Checking captions for video ${index + 1} of ${inputs.length}…`;
        try {
          const result = await runtime.discover(input.url);
          if (!live() || controller.signal.aborted) return;
          const checked = await rpc({ op: playlist ? "youtube-playlist" : "youtube-video", inputUrl: input.url, language: profile.language, metadata: result.metadata });
          if (inputs.length === 1) title = checked.title;
          if (playlist) found.push(...checked.videos);
          else found.push({ id: checked.id, url: checked.url, title: checked.title });
        } catch (error) {
          if (inputs.length === 1 || error.code !== "VIDEO_FAILED") throw error;
          unavailable.push(`${input.url} — ${error.message}`);
        }
      }
      if (!live() || controller.signal.aborted) return;
      videos = found.map(video => ({ ...video, chosen: true, status: "Not started" }));
      preview.append(el("h3", title), el("p", `Videos to check · ${videos.length} · captions: ${profile.language}. Unavailable captions will be reported per video.`));
      const list = el("ul"); preview.append(list);
      for (const video of videos) {
        const row = el("li"), label = el("label"), check = el("input", null, { type: "checkbox" }); check.checked = true;
        const outcome = el("p", "Not started", { class: "muted" }); label.append(check, document.createTextNode(video.title)); row.append(label, outcome); list.append(row);
        video.check = check; video.outcome = outcome;
        check.onchange = () => { video.chosen = check.checked; render(); };
      }
      for (const message of unavailable) list.append(el("li", message));
      status.textContent = unavailable.length
        ? `${videos.length} ready to import, ${unavailable.length} unavailable. Check the list for details.`
        : "Check the list, then import the captions you want.";
    } catch (error) {
      if (live()) {
        status.textContent = error.message;
        if (!controller.signal.aborted && !importer && error.code === "IMPORTER_STOPPED") setup.open = true;
      }
    } finally {
      if (!videos.length) {
        if (live() && controller.signal.aborted) status.textContent = "Stopped importing. Local retrieval stop requested.";
        find.textContent = "Try again";
        dispose();
      }
      finish();
    }
  }, true);
  find.setAttribute("aria-describedby", status.id);
  async function runBatch(failedOnly) {
    if (busy || !live() || !videos.length || uncertain) return;
    if (requests.readOnly) { $("dialog-error").textContent = "Reload and check saved work before importing more captions."; return; }
    if (!canStart()) { $("dialog-error").textContent = "Wait for the selected file to finish loading"; return; }
    pending = true; controller = new AbortController(); cancel.disabled = false; freeze(true);
    const batch = videos.filter(video => video.chosen && !video.saved && (!failedOnly || video.status === "Failed"));
    try {
      const { importVideos, importSummary, captionInput } = await import("./video.js");
      const result = await importVideos(batch, {
        signal: controller.signal,
        cached: video => rpc({ op: "youtube-cache", vaultId, inputUrl: video.url, language: profile.language }),
        capture: async video => (await connect()).capture(video.url),
        save: async (video, result) => {
          if (!live()) throw Error("The open library changed; reopen this import");
          // The same command remains pending through uncertain-outcome recovery.
          await rpc(operation("youtube-capture", { ...captionInput(video.url, profile.language, result), vaultId }));
        },
        update: video => { if (live()) { video.outcome.textContent = video.error ? `${video.status}: ${video.error}` : video.status; status.textContent = `${batch.filter(item => item.saved).length} of ${batch.length} saved · ${video.status}`; } },
      });
      if (live()) {
        if (result.saved) hasSavedCaptions = true;
        status.textContent = requests.readOnly
          ? "Import paused. Copy your input, then reload and check saved captions."
          : importSummary(batch, result, controller.signal.aborted);
        await refresh();
        if (live() && !requests.readOnly && !uncertain && !controller.signal.aborted &&
            batch.length && videos.every(video => !video.chosen || video.saved)) {
          pending = false;
          const count = videos.filter(video => video.saved).length;
          status.textContent = `Captions for ${count} video${count === 1 ? "" : "s"} are in your library.`;
        }
      }
    } catch (error) { if (live()) $("dialog-error").textContent = error.message; }
    finally { dispose(); finish(true); }
  }
  const importButton = button("Import captions", () => runBatch(false), true), retry = button("Retry failed", () => runBatch(true));
  const done = button("Done", closeDialog, true);
  done.setAttribute("aria-describedby", status.id);
  const chooseFile = button("Choose a caption file", () => { const file = container.querySelector("input[type=file]"); file?.focus(); file?.click(); });
  const progress = el("div", null, { role: "group", "aria-label": "Video import progress" });
  progress.hidden = true;
  progress.append(status, done, cancel, chooseFile);
  controls.append(find, importButton, retry); section.append(controls, preview); container.append(progress); render();
  return { section, hasPendingInput, hasSavedCaptions: () => hasSavedCaptions };
}

function addSource() {
  openDialog("Add a source", container => {
    const vaultId = catalog.id;
    const { section: videoSection, hasPendingInput, hasSavedCaptions } = videoSource(container, () => !readingFile);
    container.append(el("p", "Paste something worth keeping, or choose a UTF-8 text, Markdown or caption file (up to 512 KiB). Caption timing and originals stay in your library."));
    const title = field(container, "Title", "text", "", { maxlength: "500", required: "" }), text = field(container, "Source text", "textarea", "", { placeholder: "An article, a useful passage, your notes…", maxlength: "500000" }), file = field(container, "Or choose a file", "file", "", { accept: ".txt,.md,.markdown,.vtt,.srt,text/plain,text/markdown,text/vtt,application/x-subrip" });
    const provenance = el("details"); provenance.hidden = true; provenance.append(el("summary", "Transcript details (optional)"));
    const sourceUrl = field(provenance, "Video URL (optional)", "url", "", { maxlength: "2048" }), language = field(provenance, "Language (optional)", "text", "", { maxlength: "63", placeholder: "For example, en or fr-CA" }), origin = field(provenance, "Caption origin", "select");
    for (const [value, label] of [["unknown", "Unknown"], ["manual", "Manual captions"], ["automatic", "Automatic captions"]]) origin.append(el("option", label, { value }));
    origin.value = "unknown"; provenance.append(el("p", "These details do not contact the video site. Different details on re-import are kept as another attribution.", { class: "muted" })); container.append(provenance);
    let original = null, fileName = "source.txt", fileRead = 0, readingFile = false, captionFile = false, cueCount = 0, titleEdited = false; const epoch = dialogEpoch;
    sourceDraftMessage = () => {
      const manual = title.value || text.value || original || readingFile;
      const video = hasPendingInput();
      if (!manual && !video) return "";
      const draft = manual && video ? "unsaved source draft and video choices" : manual ? "unsaved source draft" : "video URLs and choices";
      return `Discard the ${draft}?` + (hasSavedCaptions() ? " Saved captions will stay in your library." : "");
    };
    title.addEventListener("input", () => { titleEdited = true; });
    const fileStatus = el("p", "Using pasted text", { class: "muted", role: "status" }); container.append(fileStatus);
    const retainedFileStatus = () => original ? `Retained original: ${fileName}${captionFile ? ` · ${cueCount} cues with preserved timing` : ""}` : "Using pasted text";
    file.onchange = async () => {
      const read = ++fileRead, chosen = file.files[0]; readingFile = !!chosen; videoSection.inert = readingFile;
      for (const control of [sourceUrl, language, origin]) control.disabled = !!chosen;
      text.readOnly = !!chosen || !!original;
      if (!chosen) { fileStatus.textContent = retainedFileStatus(); return; }
      if (chosen.size > 512 * 1024) { $("dialog-error").textContent = "Choose a file of up to 512 KiB. Nothing was saved; your previous source is kept."; file.value = ""; readingFile = false; videoSection.inert = false; text.readOnly = !!original; fileStatus.textContent = retainedFileStatus(); for (const control of [sourceUrl, language, origin]) control.disabled = false; return; }
      fileStatus.textContent = `Checking ${chosen.name}…`;
      try { const bytes = new Uint8Array(await chosen.arrayBuffer()); new TextDecoder("utf-8", { fatal: true }).decode(bytes);
        const { toBase64 } = await import("./engine.js");
        const preview = await rpc({ op: "inspect-intake", title: chosen.name.replace(/\.(txt|md|markdown|vtt|srt)$/i, "") || chosen.name, fileName: chosen.name, original: toBase64(bytes) });
        if (read !== fileRead || epoch !== dialogEpoch || file.files[0] !== chosen) return;
        original = bytes; text.value = preview.body; fileName = chosen.name; captionFile = !!preview.format; cueCount = preview.cueCount;
        sourceUrl.value = ""; language.value = preview.language; origin.value = "unknown"; provenance.hidden = !captionFile; provenance.open = false;
        if (!titleEdited) title.value = chosen.name.replace(/\.(txt|md|markdown|vtt|srt)$/i, "") || chosen.name;
        text.readOnly = true; fileStatus.textContent = `Retained original: ${fileName}${captionFile ? ` · ${preview.cueCount} cues with preserved timing` : ""}`; $("dialog-error").textContent = ""; dialogDirty = true;
      } catch (error) { if (read === fileRead && epoch === dialogEpoch) { file.value = ""; $("dialog-error").textContent = `${error.name === "TypeError" ? "Choose a valid UTF-8 file." : error.message} Nothing was saved. Your previous source is kept.`; } }
      finally { if (read === fileRead) { readingFile = false; videoSection.inert = false; text.readOnly = !!original; fileStatus.textContent = retainedFileStatus(); for (const control of [sourceUrl, language, origin]) control.disabled = false; } }
    };
    container.append(button("Add to library", node => action(node, async () => { if (readingFile) throw Error("Wait for the selected file to finish loading"); if (!title.value.trim() || !text.value.trim()) throw Error("Give this source a title and some text"); const { toBase64 } = await import("./engine.js"); const input = { title: title.value, fileName, original: toBase64(original ?? new TextEncoder().encode(text.value)) }; if (captionFile) Object.assign(input, { sourceUrl: sourceUrl.value, language: language.value, captionOrigin: origin.value }); return rpc(operation("intake", { ...input, vaultId })); }, async result => { dialogDirty = false; dialog.close(); location.hash = `#item/source/${result.id}`; await refresh(); say(result.reused ? result.attributionAdded ? "Transcript attribution added; existing attributions retained" : "Source already saved; original retained" : "Source added to your library"); }), true));
  });
}
function askDialog(seed) {
  openDialog("Ask your library", container => {
    container.append(el("p", "Ask a question of your reviewed Wiki pages. Your assistant will return claims linked to their evidence.")); const question = field(container, "Your question", "textarea", typeof seed === "string" ? seed : questionDraft, { maxlength: "1000", placeholder: "What connects these ideas?" });
    question.addEventListener("input", () => { questionDraft = question.value; });
    container.append(button("Ask", node => action(node, async () => { if (!question.value.trim()) throw Error("Enter a question"); const value = question.value; questionDraft = value; dialogDirty = false; dialog.close(); await runModel({ op: "ask", question: value }, openAnswer); }), true));
  });
}
async function runModel(command, done) {
  if (modelBusy) { say("Finish or cancel the current assistant task first."); return; }
  renderModelFeedback();
  if ($("task").querySelector("[data-task-result]")) { say("Open your completed result before starting another assistant task."); return; }
  if (!navigateSafe()) return;
  const origin = generation, originLibrary = catalog?.id; modelBusy = true;
  const task = modelTaskView = { libraryId: originLibrary, sourceHash: command.sourceHash, state: "running", message: command.op === "ask" ? "Reading the relevant Wiki evidence…" : "Preparing proposed Wiki pages…" };
  renderModelFeedback();
  const clock = command.op === "compile" ? setInterval(renderTaskActivity, 1000) : null;
  try { const result = await rpc({ ...command, vaultId: originLibrary }, ({ stage, request, phase }) => {
      if (modelTaskView !== task || task.cancelRequested) return;
      task.lastActivity = performance.now();
      if (phase === "receiving" && task.phase === phase && task.step === request) return;
      task.phase = phase; task.step = request;
      const activity = { checking: " Checking the selected model.", waiting: " Waiting for Ollama.", receiving: " Receiving a reply." };
      const labels = { extract: "Reading the source…", consolidate: "Organizing the evidence…", integrate: "Connecting to your Wiki…", rewrite: "Preparing a review…", ask: "Checking your question against the Wiki…" };
      task.message = (labels[stage] ?? "Working with your evidence…") + (Number.isSafeInteger(request) && request > 0 ? ` Step ${request}.` : "") + (activity[phase] ?? ""); renderModelFeedback();
    });
    await refresh(); if (catalog?.id !== originLibrary) { clearModelFeedback(); say("This result belongs to the previous library"); return; }
    if (origin === generation && !activeDraft?.state().dirty && !dialog.open) { done(result); clearModelFeedback(); } else {
      task.state = "ready"; task.message = "Your result is ready";
      const open = button("Open result", () => {
        if (catalog?.id !== originLibrary) { clearModelFeedback(); say("This result belongs to the previous library"); return; }
        if (!navigateSafe()) return;
        try { done(result); clearModelFeedback(); } catch (error) { task.error = error.message; renderModelFeedback(); }
      });
      open.dataset.taskResult = "true"; $("task").append(open); renderModelFeedback();
    } }
  catch (error) {
    const stopped = task.cancelRequested && error.message === "Cancelled; no new proposal was saved";
    task.state = stopped ? "stopped" : error.code === "SETUP" ? "setup" : "failed";
    const progress = error.code === "TIMEOUT" && !task.cancelRequested ? task.message : "";
    task.message = stopped ? "Assistant task stopped." : command.op === "ask" ? "Your question needs attention." : "Wiki preparation needs attention.";
    task.error = stopped ? "" : [progress, error.message].filter(Boolean).join(" "); renderModelFeedback();
  }
  finally { clearInterval(clock); modelBusy = false; renderModelFeedback(); }
}
const answerViews = new Map();
function openAnswer(answer) {
  answerViews.set(answer.taskId, { libraryId: catalog?.id, answer });
  while (answerViews.size > 8) answerViews.delete(answerViews.keys().next().value);
  location.hash = `#answer/${answer.taskId}`;
}
function showAnswer(answer) {
  heading("Answer from your Wiki", answer.question); main.append(el("pre", answer.text));
  for (const citation of answer.citations) { const card = el("div", null, { class: "card" }); card.append(link("page", citation.pageId, citation.pageTitle), el("blockquote", citation.quote)); for (const proof of citation.sourceCitations) card.append(evidenceLink(proof)); main.append(card); }
  const toolbar = el("div", null, { class: "toolbar" }); toolbar.append(button("Save finding", node => action(node, () => rpc(operation("save-finding", { taskId: answer.taskId })), result => { node.replaceWith(link("answer", result.id, "Open saved finding")); refresh().catch(fail); say("Finding saved in your library"); }), true), button("Create Wiki brief", () => openDialog("Create a Wiki brief", container => { const title = field(container, "Brief title", "text", answer.question.slice(0, 120), { maxlength: "120" }); container.append(button("Create proposal", node => action(node, () => rpc(operation("brief", { taskId: answer.taskId, title: title.value })), result => { dialogDirty = false; dialog.close(); location.hash = `#review/${result.id}`; refresh().catch(fail); }), true)); }))); main.append(toolbar); main.focus();
}
async function downloadBackup(op = "export-sqlite") {
  const vaultId = catalog.id;
  const wikiOnly = op === "export-markdown";
  if (!wikiOnly && activeDraft?.state().dirty) {
    if (activeDraft.state().error || saveUncertain()) {
      if (!confirm("This backup may omit your unsaved draft. Download only what's saved in the library?")) return;
    } else await activeDraft.flush();
  }
  pendingDownloads++;
  updateSaveStatus();
  let data;
  try { ({ data } = await rpc({ op, vaultId })); }
  finally { pendingDownloads--; updateSaveStatus(); }
  const sqlite = op === "export-sqlite";
  const url = URL.createObjectURL(new Blob([data], { type: sqlite ? "application/vnd.sqlite3" : "application/x-tar" }));
  const prefix = wikiOnly ? "rebraid-wiki" : "rebraid";
  const a = el("a", null, { href: url, download: `${prefix}-${new Date().toISOString().slice(0, 10)}.${sqlite ? "sqlite3" : "tar"}` });
  document.body.append(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(url), 1000);
  say(wikiOnly ? "Extract the downloaded archive to read your Markdown files." : "Backup prepared. Keep the downloaded file somewhere safe.");
}
function storageSettings(container) {
  container.append(el("h3", "Your library"), el("p", "Your SQLite library lives in this browser. Clearing site data deletes it. Keep a recent backup outside the browser."));
  const status = el("p", "", { role: "status", class: "muted" });
  const request = button("Request persistent storage", async node => {
    await action(node, async () => {
      const granted = await navigator.storage.persist();
      node.hidden = granted;
      status.textContent = granted ? "Persistent storage granted." : "The browser declined. Keep regular backups.";
    });
  });
  request.hidden = true;
  container.append(status, request);
  if (navigator.storage?.persisted && navigator.storage.persist) {
    navigator.storage.persisted().then(granted => {
      request.hidden = granted;
      status.textContent = granted ? "Persistent storage granted." : "Request protection from automatic deletion when storage runs low.";
    }).catch(() => { status.textContent = "The browser could not confirm storage protection."; });
  } else status.textContent = "This browser cannot request storage protection.";
  container.append(el("p", "Backups include sources, published pages, drafts and history. Settings stay private and embeddings can be rebuilt."),
    button("Download SQLite backup", node => action(node, downloadBackup)),
    button("Download tar backup", node => action(node, () => downloadBackup("backup"))));
}
function embeddingSettings(container, initial, assistant) {
  const vaultId = catalog.id;
  const section = el("details"), summary = el("summary");
  const status = el("p", "", { role: "status", id: `index-status-${++sequence}` });
  const list = el("details"), pending = el("ul");
  list.append(el("summary", "Pages awaiting an update"), pending);
  section.append(summary, el("p", "Update embeddings to send published page titles and text to a local Ollama embedding model. Switching models rebuilds the index. Saving pages works offline."), status, list);
  const address = field(section, "Embedding server", "url", initial.profile?.endpoint ?? assistant?.endpoint ?? "http://127.0.0.1:11434");
  const model = field(section, "Embedding model", "select");
  const message = el("p", "", { id: `embedding-model-${++sequence}`, role: "status", class: "muted" });
  model.setAttribute("aria-describedby", message.id);
  const choices = createModelChoices(initial.profile, "Choose a model that supports embeddings.");
  let state = initial;
  function showStatus(next) {
    state = next;
    const count = state.total - state.pending.length;
    summary.textContent = `Wiki embeddings · ${count} of ${state.total} pages indexed`;
    status.textContent = state.total ? (state.profile ? `Saved with ${state.profile.model}. ` : "") +
      (state.pending.length ? "Run an update to index pending pages." : "All published pages are indexed.") : "Publish a Wiki page to start indexing.";
    pending.replaceChildren(...state.pending.map(page => el("li", page.title)));
    list.hidden = !state.pending.length;
  }
  function refreshChoices() {
    model.replaceChildren(el("option", "Choose an embedding model", { value: "" }));
    for (const item of choices.state.items) model.append(el("option", item.name, { value: item.name }));
    model.value = choices.state.selected;
    model.disabled = !choices.available();
    update.disabled = !state.total || !choices.canSave();
    message.textContent = choices.state.message;
  }
  const find = button("Find embedding models", async node => {
    await action(node, async () => {
      const result = choices.refresh(address.value, endpoint => rpc({ op: "models", endpoint }));
      message.textContent = choices.state.message;
      await result;
    });
    refreshChoices();
  });
  const stop = button("Stop updating", node => {
    node.disabled = true;
    worker.postMessage({ command: { op: "cancel" } });
  });
  stop.hidden = true;
  const update = button("Update embeddings", async node => {
    if (modelBusy) { $("dialog-error").textContent = "Finish or cancel your assistant task first."; return; }
    const item = choices.state.items.find(option => option.name === model.value);
    const profile = { endpoint: address.value, model: model.value, modelDigest: item?.digest };
    await action(node, async () => {
      $("dialog-error").textContent = "";
      stop.hidden = stop.disabled = false;
      stop.focus();
      status.textContent = "Checking the embedding model…";
      try {
        const result = await rpc({ op: "update-embeddings", vaultId, generation: state.generation, profile },
          ({ completed, total }) => { status.textContent = `Embedding page ${completed + 1} of ${total}…`; });
        showStatus(result);
      } catch (error) {
        try { showStatus(await rpc({ op: "embedding-status", vaultId })); }
        catch { status.textContent = "Reopen Settings to check the saved index."; }
        throw error;
      } finally { stop.hidden = true; }
    });
    refreshChoices();
    if (document.activeElement === document.body || document.activeElement === stop) node.focus();
  });
  model.addEventListener("change", () => { choices.select(model.value); update.disabled = !state.total || !choices.canSave(); });
  address.addEventListener("input", () => { choices.changeAddress(address.value); refreshChoices(); });
  section.addEventListener("input", event => event.stopPropagation());
  const actions = el("div", null, { class: "toolbar" });
  actions.append(find, update, stop);
  section.append(message, actions);
  showStatus(initial);
  refreshChoices();
  container.append(section);
}

async function settings(resume) {
  if (!navigateSafe()) return;
  let profile, index;
  try { [profile, index] = await Promise.all([rpc({ op: "settings" }), rpc({ op: "embedding-status", vaultId: catalog.id }).catch(() => null)]); }
  catch (error) { fail(error); return; }
  openDialog("Settings", container => {
    container.append(el("h3", "Assistant"), el("p", "Use a locally installed Ollama model. Source text is sent only when you ask a question or prepare Wiki pages. No model is downloaded by Rebraid."));
    const base = field(container, "Local Ollama address", "url", profile?.endpoint ?? "http://127.0.0.1:11434"), model = field(container, "Installed model", "select");
    const choices = createModelChoices(profile), epoch = dialogEpoch;
    const modelStatus = el("p", choices.state.message, { id: `model-status-${++sequence}`, role: "status", "aria-live": "polite", class: "muted" });
    model.setAttribute("aria-describedby", modelStatus.id);
    const advanced = el("details"); advanced.append(el("summary", "Request capacity")); const context = field(advanced, "Context size", "number", profile?.context ?? 8192, { min: "4096", max: "32768", step: "1024" });
    const updateChoices = () => {
      if (!dialog.open || epoch !== dialogEpoch) return;
      const state = choices.state;
      model.replaceChildren(el("option", state.items.length ? "Choose an installed model" : "Find installed models first", { value: "" }));
      for (const item of state.items) model.append(el("option", item.name, { value: item.name }));
      model.value = state.selected; model.disabled = !choices.available(); save.disabled = !choices.canSave(); modelStatus.textContent = state.message;
    };
    const find = button("Find installed models", async node => {
      await action(node, async () => {
        const pending = choices.refresh(base.value, address => rpc({ op: "models", endpoint: address }));
        modelStatus.textContent = choices.state.message; await pending;
      });
      // Apply owned disabled states after action() restores its frozen controls.
      updateChoices(); if (dialog.open && epoch === dialogEpoch) find.focus();
    });
    const save = button("Save assistant", node => action(node, () => rpc({ op: "configure", profile: { endpoint: base.value, model: choices.state.selected, context: Number(context.value) } }), () => { dialogDirty = false; dialog.close(); say("Assistant saved"); resume?.(); }), true);
    base.addEventListener("input", () => { choices.changeAddress(base.value); updateChoices(); });
    model.addEventListener("change", () => { choices.select(model.value); save.disabled = !choices.canSave(); });
    container.append(modelStatus, find, save, advanced);
    // The form is being constructed before showModal(); its initial state is known.
    model.append(el("option", profile ? "Choose an installed model" : "Find installed models first", { value: "" }));
    if (profile) model.append(el("option", profile.model, { value: profile.model }));
    model.value = choices.state.selected; model.disabled = !choices.available(); save.disabled = !choices.canSave();
    storageSettings(container);
    const file = field(container, "Restore a Rebraid portable backup", "file", "", { accept: ".sqlite3,.tar,.gz,.tgz,application/vnd.sqlite3,application/x-tar,application/gzip" });
    container.append(button("Inspect backup", node => action(node, async () => {
      const source = file.files[0], vaultId = catalog.id;
      if (!source || source.size > 192 * 2 ** 20) throw Error("Choose a SQLite backup up to 192 MiB or a tar backup up to 140 MiB.");
      const result = await rpc({ op: "inspect-backup", vaultId, data: await source.arrayBuffer() });
      return { ...result, vaultId };
    }, result => {
      dialogDirty = false;
      const opened = confirmation("Restore library", `Replace the current browser library with “${result.title}” (${result.total} library items, ${result.pending} pending reviews)? Download a backup of the current library first.`, "REPLACE THIS LIBRARY", async confirmation => {
        if (!navigateSafe()) throw Error("Save the current draft before restoring a library");
        const restored = await rpc({ op: "restore", vaultId: result.vaultId, token: result.token, confirmation });
        if (dialogCleanup === discard) dialogCleanup = null;
        try {
          search.cancel(); libraryGeneration++;
          graphViews.clear(); readingViews.clear(); answerViews.clear(); questionDraft = "";
          $("search").value = ""; page = 0; catalog = restored; clearModelFeedback();
          lastHash = "#library"; history.replaceState(null, "", lastHash);
          await route(restored);
          say("Library restored");
        } catch {
          dialogDirty = false; dialog.close();
          fail(Error("The library was restored. Reload this page to display it."));
        }
      });
      const discard = () => { rpc({ op: "discard-backup", token: result.token }).catch(fail); };
      if (opened) dialogCleanup = discard;
      else discard();
    })));
    container.append(el("h3", "Published Wiki"), el("p", "Download one Markdown file per published page, including quoted evidence. This archive cannot restore your library."),
      button("Export Wiki as Markdown", node => action(node, () => downloadBackup("export-markdown"))),
      button("Publication history", () => { dialogDirty = false; dialog.close(); showHistory().catch(fail); }));
    if (index) embeddingSettings(container, index, profile);
    else container.append(el("p", "Reload the saved library to check Wiki embeddings."));
  });
}
async function showHistory() { if (!navigateSafe()) return; const items = await rpc({ op: "history" }); viewCleanup?.(); viewCleanup = null; generation++; heading("Saved operations", "Publication history", "Undo checks the exact saved operation and refuses if later edits conflict."); for (const item of items.sort((a, b) => b.createdAt.localeCompare(a.createdAt))) { const card = el("div", null, { class: "card" }); card.append(el("p", `${item.kind} · ${new Date(item.createdAt).toLocaleString()}`), el("a", "Open proposal", { href: `#review/${item.reviewId}` })); if (item.kind !== "undo") card.append(button("Undo operation", () => confirmation("Undo operation", "Restore the page state from before this operation, if no later edits conflict.", "UNDO 1 OPERATION", async confirmation => { await rpc(operation("undo", { operationId: item.id, confirmation })); await refresh(); await showHistory(); }))); main.append(card); } if (!items.length) main.append(el("p", "No Wiki changes have been published yet.")); }
$("add").onclick = addSource; $("ask").onclick = askDialog; $("settings").onclick = () => settings(); $("review").onclick = () => { location.hash = "#reviews"; }; $("backup").onclick = () => downloadBackup().catch(fail);
$("cancel-task").onclick = () => { if (!modelBusy || !modelTaskView) return; worker.postMessage({ command: { op: "cancel" } }); modelTaskView.cancelRequested = true; modelTaskView.message = "Cancelling…"; renderModelFeedback(); };
$("setup-task").onclick = () => settings().catch(fail);
$("dismiss-task").onclick = () => { if (!modelBusy && ["failed", "setup", "stopped"].includes(modelTaskView?.state)) clearModelFeedback(); };
try {
  catalog = await rpc({ op: "boot" });
  updateSaveStatus();
  welcome.querySelector("button").onclick = addSource;
  welcome.querySelector("#startup").remove();
  welcome.querySelector("#introduction").hidden = false;
  for (const id of ["add", "ask", "settings", "backup", "review"]) $(id).disabled = false;
  await route();
  main.dataset.startup = "ready";
  if ("serviceWorker" in navigator) {
    // Keep one offline copy at the root. The local preview always loads from the server.
    const preview = location.protocol === "http:" && location.hostname === "127.0.0.1" && location.pathname.startsWith("/preview/");
    navigator.serviceWorker.register(preview ? "/sw.js" : "./sw.js").catch(() => say("Offline app caching is unavailable. Your saved library remains in browser storage."));
  }
}
catch (error) {
  main.dataset.startup = "failed"; main.setAttribute("aria-busy", "false");
  $("save-status").textContent = "Library unavailable.";
  if ($("startup")) $("startup").replaceChildren(document.createTextNode(error.message));
  else main.append(el("p", error.message, { role: "alert" }));
  main.append(button("Try opening again", () => location.reload()));
}
