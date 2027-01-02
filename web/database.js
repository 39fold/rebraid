import { fromBase64, toBase64 } from "./engine.js";

// Use SQLite's sync access handle pool. The other OPFS drivers require
// a proxy worker and cross-origin isolation.
let runtime;
export function sqlite() {
  return runtime ??= import("./sqlite3.mjs").then(({ default: init }) => {
    globalThis.sqlite3ApiConfig = {
      disable: { vfs: { opfs: true, "opfs-vfs": true, "opfs-wl": true, kvvfs: true } },
    };
    return init();
  }).catch(() => { throw Error("SQLite could not load. Reload Rebraid before opening the library."); });
}

const applicationId = 0x52425244; // RBRD
const schema = `
  PRAGMA application_id = ${applicationId};
  PRAGMA user_version = 1;
  CREATE TABLE library(singleton INTEGER PRIMARY KEY CHECK(singleton=1), revision INTEGER NOT NULL, generation INTEGER NOT NULL) STRICT;
  INSERT INTO library VALUES(1,0,0);
  CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT;
  CREATE TABLE files(path TEXT PRIMARY KEY, content BLOB NOT NULL) STRICT;
  CREATE TABLE pages(
    id TEXT PRIMARY KEY, revision TEXT NOT NULL, markdown TEXT NOT NULL,
    UNIQUE(id,revision)
  ) STRICT;
  CREATE TABLE receipts(
    id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, revision INTEGER NOT NULL UNIQUE, result TEXT NOT NULL
  ) STRICT;
  CREATE TABLE embedding_model(
    singleton INTEGER PRIMARY KEY CHECK(singleton=1), endpoint TEXT NOT NULL,
    model TEXT NOT NULL, digest TEXT NOT NULL, dimensions INTEGER NOT NULL CHECK(dimensions BETWEEN 1 AND 4096),
    UNIQUE(digest,dimensions)
  ) STRICT;
  CREATE TABLE embeddings(
    page TEXT PRIMARY KEY, revision TEXT NOT NULL, digest TEXT NOT NULL, dimensions INTEGER NOT NULL,
    chunks INTEGER NOT NULL CHECK(chunks BETWEEN 1 AND 16),
    vectors BLOB NOT NULL CHECK(length(vectors)=4*dimensions*chunks),
    FOREIGN KEY(page,revision) REFERENCES pages(id,revision) ON DELETE CASCADE,
    FOREIGN KEY(digest,dimensions) REFERENCES embedding_model(digest,dimensions) ON DELETE CASCADE
  ) STRICT;
`;

function verify(db) {
  if (db.selectValue("PRAGMA application_id") !== applicationId || db.selectValue("PRAGMA user_version") !== 1 ||
      db.selectValue("PRAGMA quick_check") !== "ok" || db.selectArray("PRAGMA foreign_key_check"))
    throw Error("The Rebraid database failed verification.");
}

export function configure(db, initialize) {
  db.exec("PRAGMA foreign_keys=ON; PRAGMA trusted_schema=OFF; PRAGMA secure_delete=ON; PRAGMA synchronous=FULL;");
  if (db.selectValue("PRAGMA foreign_keys") !== 1) throw Error("Missing foreign keys");
  if (initialize && db.selectValue("PRAGMA page_count") === 0)
    db.transaction(() => db.exec(schema));
  if (initialize) verify(db);
}

const run = (db, sql, bind) => db.exec({ sql, bind });
const pageId = path => path.startsWith("notes/") ? path.slice(6, -3) : null;
export const revision = db => db.selectValue("SELECT revision FROM library");
export const generation = db => db.selectValue("SELECT generation FROM library");
export const setRevision = (db, next) => run(db, "UPDATE library SET revision=?, generation=generation+1", [next]);

export function settings(db, key, value) {
  if (value === undefined) return JSON.parse(db.selectValue("SELECT value FROM settings WHERE key=?", [key]) ?? "null");
  run(db, "INSERT OR REPLACE INTO settings VALUES(?,?)", [key, JSON.stringify(value)]);
  return value;
}

export const prepareFiles = files => Promise.all(Array.from(files, ([path, value]) => prepareFile(path, value)));

export async function prepareFile(path, value) {
  const id = pageId(path);
  const bytes = value === null ? null : fromBase64(value);
  let hash;
  if (id && bytes) {
    const digest = await crypto.subtle.digest("SHA-256", bytes);
    hash = Array.from(new Uint8Array(digest), n => n.toString(16).padStart(2, "0")).join("");
  }
  return { path, id, bytes, hash };
}

export function putFile(db, { path, id, bytes, hash }) {
  if (id) {
    // Deleting a revision cascades to its vectors, including on publication undo.
    run(db, "DELETE FROM pages WHERE id=?", [id]);
    if (bytes) run(db, "INSERT INTO pages VALUES(?,?,CAST(? AS TEXT))", [id, hash, bytes]);
  } else if (bytes) run(db, "INSERT OR REPLACE INTO files VALUES(?,?)", [path, bytes]);
  else run(db, "DELETE FROM files WHERE path=?", [path]);
}

export function original(db, path) {
  const id = pageId(path);
  const bytes = id ? db.selectValue("SELECT CAST(markdown AS BLOB) FROM pages WHERE id=?", [id])
    : db.selectValue("SELECT content FROM files WHERE path=?", [path]);
  return bytes === undefined ? null : toBase64(bytes);
}

// Read bytes and their stored digests together. Only the pages table can
// supply a digest. Odin checks the complete set after the connection closes.
export function readSnapshot(db) {
  const files = new Map(), pageRevisions = Object.create(null);
  let total = 0, pages = 0;
  const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
  db.exec({
    sql: `SELECT CAST(path AS BLOB),content,NULL FROM files
          UNION ALL SELECT CAST('notes/'||id||'.md' AS BLOB),CAST(markdown AS BLOB),CAST(revision AS BLOB) FROM pages`,
    rowMode: "array", callback: ([name, bytes, hash]) => {
      if (name.length > 240 || !bytes.length || bytes.length > 25 << 20 ||
          (total += bytes.length) > 128 << 20 || files.size >= 10000)
        throw Error("The database exceeds the library limits.");
      const path = decoder.decode(name);
      if (files.has(path)) throw Error("The database contains duplicate files.");
      if (hash !== null) {
        if (++pages > 500 || hash.length !== 64) throw Error("Invalid SQLite page record.");
        pageRevisions[pageId(path)] = decoder.decode(hash);
      }
      files.set(path, bytes);
    },
  });
  return { files, pageRevisions, revision: revision(db) };
}

export function receipt(db, id) {
  const row = db.selectObject("SELECT fingerprint,revision,result FROM receipts WHERE id=?", [id]);
  if (row) return { ...row, result: JSON.parse(row.result) };
}

export function remember(db, id, { fingerprint, revision, result }) {
  run(db, "INSERT INTO receipts VALUES(?,?,?,?)", [id, fingerprint, revision, JSON.stringify(result)]);
  db.exec("DELETE FROM receipts WHERE revision IN (SELECT revision FROM receipts ORDER BY revision DESC LIMIT -1 OFFSET 256)");
}

export function indexStatus(db) {
  const profile = db.selectObject("SELECT endpoint,model,digest AS modelDigest,dimensions FROM embedding_model") ?? null;
  const pages = db.selectObjects(`SELECT p.id,p.revision,e.page IS NOT NULL AS indexed
    FROM pages p LEFT JOIN embeddings e ON p.id=e.page ORDER BY p.id`);
  return { profile, pages };
}

export function saveVectors(db, profile, { id, revision, chunks, vectors }) {
  const { endpoint, model, modelDigest, dimensions } = profile;
  const current = db.selectObject("SELECT * FROM embedding_model");
  if (current?.digest === modelDigest && current.dimensions !== dimensions)
    throw Error("The embedding model returned a different vector size.");
  if (current?.digest !== modelDigest || current.model !== model || current.endpoint !== endpoint) {
    db.exec("DELETE FROM embedding_model");
    run(db, "INSERT INTO embedding_model VALUES(1,?,?,?,?)", [endpoint, model, modelDigest, dimensions]);
  }
  run(db, "INSERT OR REPLACE INTO embeddings VALUES(?,?,?,?,?,?)",
    [id, revision, modelDigest, dimensions, chunks, vectors]);
}

// Build a fresh SQLite file from a validated snapshot. Copying the live file
// would expose local settings, receipts, vectors and potentially freed pages.
export async function exportDatabase({ files, pageRevisions, revision }) {
  const sql = await sqlite();
  const db = new sql.oo1.DB(":memory:", "c");
  try {
    db.transaction(() => {
      db.exec(schema);
      for (const [path, bytes] of files) {
        const id = pageId(path);
        putFile(db, { path, id, bytes, hash: id ? pageRevisions[id] : undefined });
      }
      setRevision(db, revision);
    });
    verify(db);
    return sql.capi.sqlite3_js_db_export(db.pointer);
  } finally { db.close(); }
}

const signature = new TextEncoder().encode("SQLite format 3\0");
export const isDatabase = bytes => signature.every((value, i) => bytes[i] === value);

function definition(db) {
  return JSON.stringify(db.selectArrays("SELECT type,name,tbl_name,sql FROM sqlite_schema ORDER BY type,name LIMIT 32"));
}

// Never install a supplied file as the working database. Read it in an
// isolated, read-only connection and pass only bounded records to Odin.
export async function inspectDatabase(bytes, candidate, nextRevision) {
  if (!isDatabase(bytes) || bytes.length > 192 << 20 || bytes.length % 512)
    throw Error("Choose a complete Rebraid SQLite backup.");
  const { capi, wasm, oo1 } = await sqlite();
  const db = new oo1.DB(":memory:", "c");
  const reference = new oo1.DB(":memory:", "c");
  try {
    reference.exec(schema);
    const length = BigInt(bytes.length);
    db.checkRc(capi.sqlite3_deserialize(db.pointer, "main", wasm.allocFromTypedArray(bytes),
      length, length, capi.SQLITE_DESERIALIZE_FREEONCLOSE | capi.SQLITE_DESERIALIZE_READONLY));
    db.checkRc(capi.sqlite3_db_config(db.pointer, capi.SQLITE_DBCONFIG_DEFENSIVE, 1, 0));
    db.checkRc(capi.sqlite3_db_config(db.pointer, capi.SQLITE_DBCONFIG_ENABLE_TRIGGER, 0, 0));
    db.checkRc(capi.sqlite3_db_config(db.pointer, capi.SQLITE_DBCONFIG_ENABLE_VIEW, 0, 0));
    capi.sqlite3_limit(db.pointer, capi.SQLITE_LIMIT_LENGTH, 26 << 20);
    const deadline = performance.now() + 30000;
    capi.sqlite3_progress_handler(db.pointer, 10000, () => Number(performance.now() > deadline), 0);
    db.exec("PRAGMA trusted_schema=OFF; PRAGMA query_only=ON;");
    if (definition(db) !== definition(reference) ||
        db.selectValue("PRAGMA page_size") * db.selectValue("PRAGMA page_count") !== bytes.length)
      throw Error("Invalid SQLite schema");
    verify(db);
    const snapshot = readSnapshot(db);
    if (!Number.isSafeInteger(snapshot.revision) || snapshot.revision < 1 || !snapshot.files.size)
      throw Error("Missing library");
    return candidate.loadSnapshot(snapshot, nextRevision);
  } catch {
    throw Error("Choose a complete, verified Rebraid SQLite backup. The open library is unchanged.");
  } finally { reference.close(); db.close(); }
}
