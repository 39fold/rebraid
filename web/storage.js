import * as library from "./database.js";

export const DB_NAME = "rebraid-library";
const FILE = "/rebraid.sqlite3";
const POOL_CAPACITY = 3;
export class StorageConflict extends Error { name = "StorageConflict"; }
export class UnknownSave extends Error {
  constructor(id) { super("The save outcome could not be checked. Keep your input and check saved work before trying again."); this.id = id; }
}

function requireRevision(db, expected) {
  if (library.revision(db) !== expected)
    throw new StorageConflict("Another tab changed the library. Keep your input and reload saved work before continuing.");
}

function replay(row, fingerprint) {
  if (!row) return;
  if (row.fingerprint !== fingerprint) throw new StorageConflict("This save identity belongs to different input");
  return { revision: row.revision, result: row.result, replayed: true };
}

export async function openStore(name = DB_NAME) {
  if (!navigator.locks?.request || !navigator.storage?.getDirectory || !globalThis.FileSystemFileHandle?.prototype.createSyncAccessHandle)
    throw Error("Rebraid requires browser file storage (OPFS) and Web Locks. Try a supported browser in a regular window.");
  const sql = await library.sqlite();
  let pool, closed = false;
  // Sync access handles are exclusive. Acquire them under the origin lock,
  // close SQLite and release every handle before the next tab takes its turn.
  // No model, UI or hashing work runs while a connection is open.
  async function access(work, initialize = false) {
    if (closed) throw Error("The library has been closed.");
    try {
      return await navigator.locks.request(name, { signal: AbortSignal.timeout(30000) }, async () => {
        pool ??= await sql.installOpfsSAHPoolVfs({
          name, directory: name, initialCapacity: POOL_CAPACITY, preserveOnInitFailure: true,
          forceReinitIfPreviouslyFailed: true,
        });
        await pool.unpauseVfs();
        try {
          // A previous launch may have stopped between creating the database
          // slot and the journal slot. initialCapacity only fills empty pools.
          if (initialize) await pool.reserveMinimumCapacity(POOL_CAPACITY);
          const exists = pool.getFileNames().includes(FILE);
          if (!exists && (!initialize || pool.getFileCount())) throw Error("The saved SQLite file is unavailable. Reopen the library.");
          const db = new pool.OpfsSAHPoolDb(FILE, exists ? "w" : "c");
          try {
            library.configure(db, initialize);
            return work(db);
          } finally { db.close(); }
        } finally { pool.pauseVfs(); }
      });
    } catch (error) {
      if (error instanceof sql.SQLite3Error || error?.name === "QuotaExceededError") {
        if (error.resultCode === sql.capi.SQLITE_FULL || error.name === "QuotaExceededError")
          throw Error("The browser has no room for this change. Download a backup before freeing space.");
        throw Error("SQLite could not complete this operation. Keep your input and check the saved library.");
      }
      if (error instanceof DOMException)
        throw Error("Cannot open the SQLite file. Check browser storage access, close other Rebraid tabs and retry.");
      throw error;
    }
  }
  await access(() => {}, true);

  const receipt = id => access(db => library.receipt(db, id));
  async function commit(plan, fingerprint, guard) {
    if (!plan?.id || !Number.isSafeInteger(plan.baseRevision) || !Array.isArray(plan.writes) || !plan.writes.length)
      throw Error("The prepared save is incomplete");
    guard?.();
    const files = await Promise.all(plan.writes.map(change => library.prepareFile(change.path, change.after)));
    try {
      return await access(db => db.transaction(() => {
        const saved = replay(library.receipt(db, plan.id), fingerprint);
        if (saved) return saved;
        requireRevision(db, plan.baseRevision);
        for (const change of plan.writes)
          if (library.original(db, change.path) !== change.before)
            throw new StorageConflict("A saved record changed before this operation could finish");
        for (const file of files) library.putFile(db, file);
        const revision = plan.baseRevision + 1, result = plan.result;
        library.setRevision(db, revision);
        library.remember(db, plan.id, { fingerprint, revision, result });
        guard?.();
        return { revision, result, replayed: false };
      }));
    } catch (error) {
      if (error instanceof StorageConflict) throw error;
      let row;
      try { row = await receipt(plan.id); } catch { throw new UnknownSave(plan.id); }
      if (row) return replay(row, fingerprint);
      throw error;
    }
  }
  async function replace(files, expected) {
    const prepared = await library.prepareFiles(files);
    return access(db => db.transaction(() => {
      requireRevision(db, expected);
      // Only verified records cross from the preview. Keep local preferences.
      db.exec("DELETE FROM embedding_model; DELETE FROM pages; DELETE FROM files; DELETE FROM receipts;");
      for (const file of prepared) library.putFile(db, file);
      library.setRevision(db, expected + 1);
      return expected + 1;
    }));
  }

  return {
    async snapshot(candidate) {
      const snapshot = await access(library.readSnapshot);
      const status = candidate.loadSnapshot(snapshot);
      return { ...snapshot, status };
    },
    receipt,
    checkRevision: expected => access(db => requireRevision(db, expected)),
    indexStatus: expected => access(db => {
      requireRevision(db, expected);
      return { ...library.indexStatus(db), generation: library.generation(db) };
    }),
    saveVectors: (expected, token, profile, page, guard) => access(db => db.transaction(() => {
      requireRevision(db, expected);
      if (library.generation(db) !== token) throw new StorageConflict("The index changed. Reopen Settings.");
      library.saveVectors(db, profile, page);
      db.exec("UPDATE library SET generation=generation+1");
      guard?.();
      return library.generation(db);
    })),
    settings: (value, key = "assistant") => access(db => library.settings(db, key, value)),
    commit, replace, close: () => { closed = true; },
  };
}
