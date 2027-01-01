# Architecture

Odin owns library rules and evidence. The browser owns storage, networking and
the interface. A library works without a model or native helper.

| Code | Responsibility |
| --- | --- |
| `src/core/`, `src/wasm/` | Commands, validated write plans and the Wasm interface |
| `src/model/`, `src/portable/` | Unicode, Markdown, citations and portable records |
| `src/transcript/`, `src/youtube/` | Captions, URLs and retrieval metadata |
| `src/compiler/`, `src/research/`, `src/layout/` | Wiki proposals, cited answers and [map layout](../src/layout/README.md) |
| `web/` | HTML, worker, IndexedDB and provider adapters |
| `build.odin`, `tools/` | Build, tests, preview and optional caption retrieval |

## Library and evidence

The worker registers its handler before loading Wasm and shares startup across
requests. Persistent data and write plans must outlive each command's arena.

- **Format 2.** `vault.json` identifies the library and `schema.md` holds its
  policy. Sources retain immutable originals alongside citation text. Every
  citation must match the source hash, exact quote and UTF-16 range. Captions
  retain timing, overlaps, repeats, speakers, language and origin.
- **Writes.** Odin validates the proposed file tree. IndexedDB checks the
  revision and previous bytes, then commits files and a receipt atomically.
  Resolve uncertain saves by operation ID. Keep user input and block further
  writes until the outcome is known or the library reloads.
- **Review.** Autosave serializes edits against the review version and hash.
  Only explicit approval publishes saved decisions after verifying the count,
  policy, pages and evidence. Undo requires unchanged published bytes.
- **Backup.** Export one snapshot without settings, receipts or indexes. Restore
  validates paths, sizes, hashes and citations in a separate Wasm instance.
  Confirmed replacement checks the inspected revision and commits atomically.
  Preserve compatibility files as inert bytes.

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
all tabs close. Rebraid uses `rebraid-browser-v1` and requires `rebraid` in
the backup manifest. There is no automatic Sourcegrove migration.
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
| Commands and backup | 16 MiB per command or write plan, 140 MiB tar input |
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

Current storage uses IndexedDB and retrieval uses lexical matching. SQLite,
semantic retrieval, PDF extraction and hosted providers remain proposals.
Adoption requires browser tests for data preservation, resource use,
cancellation and privacy. See [testing](TESTING.md).
