# Architecture

Odin owns library rules and evidence. The browser owns storage, networking and
the interface. A library works without a model or native helper.

| Code | Responsibility |
| --- | --- |
| `src/core/`, `src/wasm/` | Commands, validated write plans and the Wasm interface |
| `src/model/`, `src/portable/` | Unicode, Markdown, citations and portable records |
| `src/transcript/`, `src/youtube/` | Captions, URLs and retrieval metadata |
| `src/compiler/`, `src/research/`, `src/layout/` | Wiki proposals, cited answers and [map layout](../src/layout/README.md) |
| `web/` | HTML, worker, SQLite on OPFS and provider adapters |
| `build.odin`, `tools/` | Build, tests, preview and optional caption retrieval |

## Library and evidence

The worker registers its handler before loading Wasm and shares startup across
requests. Persistent data and write plans must outlive each command's arena.

- **Format 2.** `vault.json` identifies the library and `schema.md` holds its
  policy. Sources retain immutable originals alongside citation text. Every
  citation must match the source hash, exact quote and UTF-16 range. Captions
  retain timing, overlaps, repeats, speakers, language and origin.
- **Writes.** Odin validates the proposed file tree. The store checks the
  revision and previous bytes, then commits files and a receipt atomically.
  Resolve uncertain saves by operation ID. Keep user input and block further
  writes until the outcome is known or the library reloads.
- **Review.** Autosave serializes edits against the review version and hash.
  Only explicit approval publishes saved decisions after verifying the count,
  policy, pages and evidence. Undo requires unchanged published bytes.
- **Backup.** Export one snapshot without settings, receipts or indexes. Restore
  validates paths, sizes, hashes and citations in a separate Odin/Wasm instance.
  Confirmed replacement checks the inspected revision and commits atomically.
  Preserve compatibility files as inert bytes.

## SQLite and the Wiki

The worker loads the bundled [SQLite Wasm](../NOTICE.md) module alongside
Odin. SQLite holds published Markdown as text, other format-2 files as blobs,
the library revision, the last 256 save receipts and derived embeddings.
The same database stores local assistant and video preferences.

The worker uses SQLite's [OPFS sync access handle pool](https://sqlite.org/wasm/doc/trunk/persistence.md)
in the `rebraid-library` directory. Each operation takes the origin's Web Lock,
resumes the pool, opens `/rebraid.sqlite3`, then closes the connection and pauses
the pool before releasing the lock. This serializes access across tabs without
holding file handles during model calls. At startup the worker reserves at
least three handles so SQLite can open its rollback journal even after an
interrupted first launch. SQLite uses full synchronization.
Index writes advance a generation counter separately
from the library revision. Unsupported browsers report a storage error.
There is no automatic migration or other library storage backend.

On every SQLite load, export or restore, Odin compares the exact set of
published page IDs and Markdown digests with the rows in `pages`. A page
stored under `notes/` in the generic `files` table fails this check.
The default backup copies the verified bytes and digests into a fresh SQLite file.
Both SQLite and format-2 tar backups omit private preferences, receipts and
derived vectors. Markdown export includes published pages only. SQLite restore
checks the application ID, schema and integrity in a read-only
connection before Odin validates the records. Only verified records enter
the replacement transaction. The original database stays in place and local
preferences survive. Browser persistence is optional and origin-bound.

Each explicit indexing run checks a separately selected local model. Odin
splits each published title and body into up to 16 consecutive passages of
at most 2,048 UTF-16 units, preserving scalar boundaries. Ollama receives
up to four per call with truncation disabled. Each complete page stores the
ordered vectors as little-endian float32 values (up to 4,096 dimensions).
Foreign keys tie them to the Markdown SHA-256 and the model digest and
dimension. Replacing a page or model cascades to its vectors. Each page commits
in its own transaction after every passage succeeds. A model switch takes
effect with the first committed page. After interruption, an explicit update
with the same model processes only pending pages. Restore clears the index.

## Assistant and connections

Only explicit actions contact local Ollama. Verify the selected model, digest,
context and library revision before generation. Reject stale results, tool calls
and incomplete replies. A timeout or cancellation ends the task without retry.
After a write starts, the storage transaction determines the outcome.

**Prepare Wiki pages** packs extraction batches to the checked context,
including space for a correction, and shares the findings budget across
unread batches. A missing or ambiguous quote or empty extraction gets one
retry with numbered passages. Grouping uses only claim IDs from the current
batch, up to four per group. When full findings crowd out comparisons,
grouping can use abbreviated topic labels with the same IDs. Each pass
must reduce the candidate count until at most eight notes remain. The
review records extracted and selected counts separately. Selection can
be representative, especially for sources with more than 32 findings.

Integration can shorten existing page excerpts while keeping every candidate
title and page ID. Writing uses complete quotations, splitting them across
requests when necessary. Each reply may cite only its own batch. Odin binds
the original hashes and UTF-16 spans and validates the combined page before
creating a review. The configured context stays unchanged. A failed correction,
an indivisible quotation that cannot fit, or an exhausted task budget ends
preparation without a partial proposal.

For rolling WebVTT, a row can appear at the end of one cue, alone for up to
10 ms, then above the next row. When timing and text confirm this sequence,
the compiler sends the first occurrence and new speech as numbered passages.
Each ID maps to a continuous UTF-16 span in the retained source. Ambiguous
tracks, speaker changes and newly timed repetitions keep their text. The
original file, reading text, hashes and seek times remain authoritative.

**Ask** cites reviewed claims by temporary ID. Odin resolves each reference
to the saved page and its source passages. Save findings explicitly. Exact
citations establish provenance but still need review for meaning and coverage.

**Connections** suggests links from shared wording in independent passages.
Kept leads remain tentative. Editing or removing a lead requires its ID and the
displayed note. Dot size counts distinct neighbours through published links
and kept leads. Rings indicate suggestions.

## Browser and helper

The service worker caches application assets only. Use `/preview/` for
the current build on the same origin. The offline copy at `/` updates once
all tabs close. Rebraid requires `rebraid` in the backup manifest.
The static preview accepts only allowlisted files on loopback. Explicit
`local` mode adds caption retrieval with origin, session and job checks.
The helper runs yt-dlp without cookies, plugins or media downloads. Odin
validates the metadata and VTT before saving to the initiating library.

## Operating limits

| Area | Limit |
| --- | --- |
| Library | 128 MiB total, 10,000 files, 25 MiB per file |
| Records | 1,000 sources, 500 pages, 1,000 reviews, 4,000 Wiki relationships |
| Collections | 128 findings, 1,000 leads, 8,000 UTF-8 bytes per lead note, 4 MiB per collection |
| Intake | 512 KiB per text or caption file, 100 videos, 4 MiB metadata |
| Captions | 4,000 cues, 10,000 inline marks, 100 attributions per source |
| Commands and backup | 16 MiB per command or write plan, 140 MiB tar input, 192 MiB SQLite input |
| Ask | 30 paragraphs and references, 2,000 UTF-16 units per paragraph, 10,000 per answer |
| Compilation | 500,000 source UTF-16 units, 256 claims, 128 calls, 10 minutes across the task |
| Ollama | 15 s per Settings check, 30 s per task check, 2 min per Ask reply, 5 min per Wiki reply |

Extraction leaves at least one call each for grouping, integration and
rewriting. Corrections and additional calls share the same budget. Format-2
reviews record the actual extraction batch count in `chunks`. Older builds
that enforce a 32-chunk limit reject backups containing larger reviews.

Ask shares the ten-minute task limit. Wiki progress reports model
checks, waiting and incoming data. The worker validates the entire
[stream](https://docs.ollama.com/api/streaming) before passing any text to
Odin. The 1 MiB response limit covers all records combined.

## Future work

Retrieval uses lexical matching. Semantic retrieval, PDF extraction and
hosted providers remain proposals.
Adoption requires browser tests for data preservation, resource use,
cancellation and privacy. See [testing](TESTING.md).
