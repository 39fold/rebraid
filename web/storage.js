/** IndexedDB is the durable host, with revision CAS and one atomic file-tree commit. */
const DB_NAME = "sourcegrove-browser-v1";
const MAX_RECEIPTS = 256;
export class StorageConflict extends Error {}
export class UnknownSave extends Error {
  constructor(id) { super("The save outcome could not be checked. Keep your input and check saved work before trying again."); this.id = id; }
}
function opened(factory, name) {
  return new Promise((resolve, reject) => {
    const request = factory.open(name, 1);
    request.onupgradeneeded = () => {
      const db = request.result;
      for (const store of ["files", "meta", "receipts", "settings"])
        if (!db.objectStoreNames.contains(store)) db.createObjectStore(store);
    };
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(Error("Browser storage could not be opened. Keep this page open and download any available backup."));
    request.onblocked = () => reject(Error("Close another Sourcegrove tab to finish opening this library."));
  });
}
function requested(request) {
  return new Promise((resolve, reject) => { request.onsuccess = () => resolve(request.result); request.onerror = () => reject(request.error); });
}
function completed(transaction) {
  return new Promise((resolve, reject) => {
    transaction.oncomplete = () => resolve();
    transaction.onabort = () => reject(transaction.error ?? Error("The browser did not save this transaction"));
    transaction.onerror = () => {}; // onabort is the definitive transaction outcome.
  });
}
// Keep only operation IDs in commit order. Rebuild once for older databases
// or after a write from a tab that predates this metadata.
function rememberReceipt(meta, receipts, id, revision) {
  const save = ids => {
    ids.push(id);
    while (ids.length > MAX_RECEIPTS) receipts.delete(ids.shift());
    meta.put({ revision, ids }, "receiptOrder");
  };
  const order = meta.get("receiptOrder");
  order.onsuccess = () => {
    if (order.result?.revision === revision - 1) return save(order.result.ids);
    const entries = [], cursor = receipts.openCursor();
    cursor.onsuccess = () => {
      const row = cursor.result;
      if (!row) return save(entries.sort((a, b) => a.revision - b.revision).map(entry => entry.id));
      if (row.key !== id) entries.push({ id: row.key, revision: row.value.revision });
      row.continue();
    };
  };
}
export async function openStore(factory = globalThis.indexedDB, name = DB_NAME) {
  if (!factory) throw Error("This browser cannot provide local library storage");
  const db = await opened(factory, name);
  db.onversionchange = () => db.close();
  const read = async (store, key) => {
    const transaction = db.transaction([store], "readonly"), done = completed(transaction);
    const [value] = await Promise.all([requested(transaction.objectStore(store).get(key)), done]); return value;
  };
  const snapshot = async () => {
    const transaction = db.transaction(["files", "meta"], "readonly"), done = completed(transaction);
    const files = new Map(), store = transaction.objectStore("files");
    const revision = requested(transaction.objectStore("meta").get("revision"));
    const walked = new Promise((resolve, reject) => {
      const cursor = store.openCursor(); cursor.onerror = () => reject(Error("Could not read the local library"));
      cursor.onsuccess = () => { const item = cursor.result; if (!item) { resolve(); return; } files.set(item.key, item.value); item.continue(); };
    });
    const [value] = await Promise.all([revision, walked, done]);
    return { files, revision: value ?? 0 };
  };
  const receipt = id => read("receipts", id);
  const checkRevision = async revision => {
    if (await read("meta", "revision") !== revision)
      throw new StorageConflict("Another tab changed the library. Keep your input and reload saved work before continuing.");
  };
  const commit = async (plan, fingerprint, beforeWrite) => {
    if (!plan?.id || !Number.isSafeInteger(plan.baseRevision) || !Array.isArray(plan.writes) || !plan.writes.length)
      throw Error("The prepared save is incomplete");
    const old = await receipt(plan.id);
    if (old) {
      if (old.fingerprint !== fingerprint) throw new StorageConflict("This save identity belongs to different input");
      return { revision: old.revision, result: old.result, replayed: true };
    }
    beforeWrite?.();
    let reason = null;
    const transaction = db.transaction(["files", "meta", "receipts"], "readwrite", { durability: "strict" });
    const done = completed(transaction), files = transaction.objectStore("files"), meta = transaction.objectStore("meta"), receipts = transaction.objectStore("receipts");
    const refuse = message => { reason = new StorageConflict(message); transaction.abort(); };
    const revision = meta.get("revision");
    revision.onsuccess = () => {
      if ((revision.result ?? 0) !== plan.baseRevision) { refuse("Another tab changed the library. Your input is kept; reload saved work before saving again."); return; }
      let remaining = plan.writes.length;
      const checked = () => {
        if (--remaining !== 0) return;
        // The transaction may have waited behind another tab's write.
        try { beforeWrite?.(); }
        catch (error) { reason = error; transaction.abort(); return; }
        for (const change of plan.writes) { if (change.after === null) files.delete(change.path); else files.put(change.after, change.path); }
        const next = plan.baseRevision + 1;
        meta.put(next, "revision");
        receipts.put({ fingerprint, revision: next, result: plan.result }, plan.id);
        rememberReceipt(meta, receipts, plan.id, next);
      };
      for (const change of plan.writes) {
        const original = files.get(change.path);
        original.onsuccess = () => {
          if ((original.result ?? null) !== change.before) { refuse("A saved record changed before this operation could finish"); return; }
          checked();
        };
      }
    };
    try { await done; return { revision: plan.baseRevision + 1, result: plan.result, replayed: false }; }
    catch (error) {
      try {
        const saved = await receipt(plan.id);
        if (saved?.fingerprint === fingerprint) return { revision: saved.revision, result: saved.result, replayed: true };
      } catch { throw new UnknownSave(plan.id); }
      if (reason) throw reason;
      if (error?.name === "QuotaExceededError") throw Error("The browser has no room to save this change. Your input is kept; export a backup before freeing space.");
      throw Error("The browser could not save this change. Your input is kept.");
    }
  };
  const settings = async (value, key = "assistant") => {
    if (value === undefined) return (await read("settings", key)) ?? null;
    const transaction = db.transaction(["settings"], "readwrite", { durability: "strict" }), done = completed(transaction);
    transaction.objectStore("settings").put(value, key); await done; return value;
  };
  const replace = async (files, expectedRevision) => {
    // Validation is completed by a separate Wasm instance before this transaction.
    let reason = null;
    const transaction = db.transaction(["files", "meta", "receipts"], "readwrite", { durability: "strict" }), done = completed(transaction);
    const meta = transaction.objectStore("meta"), revision = meta.get("revision");
    revision.onsuccess = () => {
      if ((revision.result ?? 0) !== expectedRevision) { reason = new StorageConflict("The library changed while you inspected the backup"); transaction.abort(); return; }
      const store = transaction.objectStore("files"); store.clear(); transaction.objectStore("receipts").clear();
      meta.put({ revision: expectedRevision + 1, ids: [] }, "receiptOrder");
      for (const [path, content] of files) store.put(content, path);
      meta.put(expectedRevision + 1, "revision");
    };
    try { await done; } catch { throw reason ?? Error("The backup was not restored; the previous library is kept"); }
    return expectedRevision + 1;
  };
  return { snapshot, commit, receipt, checkRevision, settings, replace, close: () => db.close() };
}
