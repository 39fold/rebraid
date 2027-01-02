export function writesLibrary(command) {
  return !!command.id || ["compile", "restore", "brief", "save-finding", "update-embeddings"].includes(command.op);
}

/** Message lifetimes, including uncertain saves, independent of DOM rendering. */
export function createRequests(worker, { onUncertain, onFailure, schedule = setTimeout, unschedule = clearTimeout, timeout = command => ["ask", "compile", "update-embeddings"].includes(command.op) ? 11 * 60 * 1000 : 90000 } = {}) {
  const pending = new Map(), paused = new Map(); let sequence = 0, failure = null, writeBlock = null;
  const terminal = error => {
    if (failure) return;
    error.code ??= "TERMINAL"; failure = error;
    const waiting = [...pending.values(), ...[...paused.values()].flatMap(entry => entry.waiters)];
    pending.clear(); paused.clear();
    for (const request of waiting) { unschedule(request.timer); request.reject(error); }
    onFailure?.(error);
  };
  const send = (command, progress) => {
    if (failure) return Promise.reject(failure);
    if (!worker) return Promise.reject(Error("The library worker is unavailable"));
    if ((paused.size || writeBlock) && writesLibrary(command))
      return Promise.reject(writeBlock ?? Error("Check the previous save before starting another change"));
    const requestId = ++sequence;
    return new Promise((resolve, reject) => {
      const request = { command, progress, resolve, reject };
      request.timer = schedule(() => terminal(Error("The library stopped responding. Keep unsaved text, then reload to check saved work.")), timeout(command));
      pending.set(requestId, request);
      try { worker.postMessage({ requestId, command }); } catch { terminal(Error("The library worker is unavailable. Keep unsaved text before reloading.")); }
    });
  };
  const receive = data => {
    const request = pending.get(data.requestId); if (!request) return;
    if (data.progress) { request.progress?.(data.progress); return; }
    pending.delete(data.requestId); unschedule(request.timer);
    if (data.code === "UNCERTAIN") {
      const { operationId } = data;
      const existing = paused.get(operationId);
      if (existing) { existing.waiters.push(request); return; }
      const entry = { operationId, waiters: [request] };
      entry.handle = { command: request.command, operationId, request: {
        resolve: result => settle(entry, result),
        stop: () => settle(entry, undefined, true),
      } };
      paused.set(operationId, entry);
      announce();
    } else if (data.error) { const error = Error(data.error); error.code = data.code; request.reject(error); }
    else request.resolve(data.result);
  };
  function announce() {
    onUncertain?.([...paused.values()].map(entry => entry.handle));
  }
  function settle(entry, result, stop = false) {
    if (paused.get(entry.operationId) !== entry) return;
    paused.delete(entry.operationId);
    if (stop) writeBlock = Object.assign(Error("Save outcome unknown. Copy your input, then reload and check saved work before making changes."), { code: "UNRESOLVED" });
    for (const waiter of entry.waiters) {
      if (stop) waiter.reject(writeBlock);
      else waiter.resolve(result);
    }
    announce();
  }
  return { send, receive, terminal, get readOnly() { return !!writeBlock; } };
}

// Only search input is delayed. Navigation and post-save refreshes supersede it.
export function createSearch(run, onError, schedule = setTimeout, unschedule = clearTimeout) {
  let timer, running = false, queued = false;
  async function drain() {
    timer = undefined;
    if (running) return;
    running = true;
    try {
      while (queued && timer === undefined) {
        queued = false;
        try { await run(); } catch (error) { onError(error); }
      }
    } finally { running = false; }
  }
  function cancel() {
    if (timer !== undefined) unschedule(timer);
    timer = undefined; queued = false;
  }
  return {
    cancel,
    changed() { cancel(); queued = true; timer = schedule(drain, 150); },
  };
}
