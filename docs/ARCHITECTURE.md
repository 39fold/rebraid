# Architecture

## Implementation boundaries

| Location | Responsibility |
| --- | --- |
| `src/core/`, `src/wasm/` | Library operations, validated write plans, bounded Wasm ABI |
| `src/model/`, `src/portable/` | JSON/Unicode, Markdown, citations, records, history |
| `src/transcript/`, `src/youtube/` | Caption parsing/provenance, URL/extractor metadata validation |
| `src/compiler/`, `src/research/`, `src/layout/` | Compilation, cited answers, deterministic layout |
| `web/` | Semantic DOM, workers, IndexedDB, Fetch, file selection/downloads |
| `tools/`, `build.odin` | Odin build/tests, static preview, optional local retrieval |

The core needs no native companion or AI endpoint. JavaScript bridges browser
APIs and some orchestration. Register worker handlers before async loading and
share initialisation. Persistent records/plans own memory across command-arena
resets. Builds copy the official Wasm JavaScript runtime unmodified, including
[licence notices](../NOTICE.md).

## Authoritative data and transactions

IndexedDB commits a portable format-2 file tree:

| Record | Meaning |
| --- | --- |
| `vault.json`, `schema.md` | Library identity, compilation policy |
| `sources/` | Canonical text, metadata, immutable originals |
| `notes/` | Reviewed Markdown, citations |
| `reviews/` | Proposals, saved edits, decisions, versions |
| `history/` | Operation-bound before/after images, undo |
| `research-answers.json`, `connection-leads.json` | Saved findings, tentative leads |
| `queues/`, `discoveries/`, `legacy/` | Retained compatibility bytes; never executed |

Original bytes, hashes, page IDs/revisions and UTF-16 spans are authoritative;
keep canonical text separate. Preserve caption precision, overlaps, repeats,
speakers, language and origin; validate mappings on reload/restore. External
YouTube seeks use approximate whole seconds.

Odin validates the projected tree; IndexedDB atomically checks revisions/before
images and commits files plus a receipt. Conflicts retain input; uncertain saves
resolve the original receipt. The last 256 receipts are retained in commit order.
A missing receipt leaves the outcome uncertain. The request coordinator queues
uncertain operations in arrival order and groups waiters by operation ID.
Each outcome can be checked independently. Writes pause while checks remain.
Stopping an unresolved check releases the form and keeps library writes
blocked until reload. Before reporting a duplicate or
cached result, the worker checks the initiating library and durable revision.
Assistant tasks check the captured revision in IndexedDB before provider
preflight, before each generation request and before returning an Ask answer.
A replacement in another tab invalidates the task even with the same library ID.

Draft saves, approvals and rejections require the inspected review's version
and the digest of its exact saved bytes. The browser passes this digest as
`reviewHash` in commands and responses. New draft receipts carry only the
review ID, version and hash. The editor keeps the submitted snapshot while
newer edits wait. Portable records stay unchanged.
Reviews and draft comparisons show the draft's claim and passage pairs.
An absent citations field inherits the proposal evidence. An explicit empty
list removes it.
Publication checks saved decisions, exact count and current policy, page and
evidence revisions. Undo refuses conflicting later changes.

Backups read a consistent IndexedDB snapshot for the initiating library and
exclude private settings, receipts and derived indexes. Restore validates
tar in a separate Wasm preview, refusing unsafe paths, links, duplicates and
invalid sizes/hashes/spans. Review source references and proposed passages
are verified against the same tree as published evidence. Each retained
original must match its filename digest, including files absent from metadata.
Sparse UTF-16 offsets are shared only within that verified tree and rebuilt
on demand for each new view. Source text is
read directly from the verified Wasm file after the item lookup so the
20 MiB text limit is independent of JSON escaping and command size.
Explicit replacement requires the inspected revision;
transaction abort preserves the library. After commit, the validated preview
becomes the active engine at the new revision without a second storage read.
Closing or replacing the confirmation releases only the matching preview token.
Merge and original-Go migration are absent.

Search waits 150 ms after input and coalesces pending queries while a search is
running. Navigation and saves can refresh the catalogue immediately. Each tree
validation verifies sources and originals once, then resolves every citation
against that tree's source lookup and checks its exact UTF-16 span and quote.

## Compilation, answers and connections

One ten-minute deadline covers assistant verification and generation. It
aborts outstanding provider requests and is checked before writing a proposal.
After the write starts, the IndexedDB transaction determines the outcome.

Compilation extracts claims, groups findings, integrates pages and proposes
changes. Exact unique quotes establish spans. Reserve one complete-chunk
correction for absent/repeated quotes or empty extraction, and one complete-batch
grouping correction. Invalid retries create no partial review.

Ask assigns reviewed claims request-local IDs such as `E1`; the model returns
paragraphs with supporting IDs. Odin derives citation claims from paragraphs and
resolves retained quotes, page revisions and primary-source proof. Unknown IDs
share one same-context correction; invalid structure/bounds, stale context and
transport failures refuse. Legacy exact responses remain readable. Saved findings
retain canonical citations and request/response hashes, never temporary IDs.
Provenance checks do not establish semantic support or coverage.

Connections use bounded lexical matches between independent cited passages.
Source comparisons index the first passage for each term on both sides,
using up to 4,096 distinct windows and 8,192 terms per source. Windows end at
line or word boundaries within 600 UTF-16 units. Longer unbroken words are
skipped. These limits affect suggestions only. Kept leads require nonempty,
exact UTF-16 passages both when saved and when restored.
Similarity is advisory; kept leads remain tentative and cannot publish Wiki links.
Graph geometry supports navigation independently of proposed relationships.

## Browser and local boundaries

Required browser APIs: WebAssembly, module workers, IndexedDB, Web Crypto, Fetch
and dialogs. Only assets enter the service-worker cache; updates await closed
tabs. Quota, eviction, privacy modes and each OS need qualification. Wasm retains
browser restrictions.

The preview serves preloaded, allowlisted assets on numeric loopback with exact
Host/Origin checks and bounded connections/headers/timeouts. Explicit `local` mode
adds acquisition endpoints; session tokens/request IDs bind retrieval and
cancellation to one owned job. The helper cannot read libraries, backups or
models. Odin revalidates metadata/VTT before storage commits.
Video results belong to the initiating library. If the library changes during
import, the original dialog releases its controls and keeps unsaved text
available for copying.

Installed yt-dlp uses caption-only arguments without config, cookies, plugins,
inherited proxies or remote downloads. The supervisor cleans owned descendants
on completion/timeout/cancel; each OS needs qualification. Public relays/Invidious
are not local extraction; browser extractor candidates remain inactive.

## Interaction contract

**Library** and **Connections** are the main destinations; Ask, Review and Settings
are contextual. Use semantic controls, labelled inputs, visible keyboard focus
and concise statuses/errors. Keep implementation choices out of normal flows;
colours, dimensions and responsive rules live in
[web/style.css](../web/style.css).

Serialize autosave; old acknowledgements cannot mark newer edits saved. Retain
conflicting input for comparison; Include all preserves edits without publishing.
Keep assistant status, Cancel and unread results accessible. Navigation and late
replies/modal events preserve drafts, focus, library identity, scroll and graph
viewport. Provide complete graph lists/non-drag controls. Keep timing outside
selectable citation text, model discovery explicit and valid selections after
failed refreshes. See
[manual checks](TESTING.md#browser-and-manual-acceptance).

## Operating limits

Refusal boundaries, not measured capacity promises:

| Area | Limit |
| --- | --- |
| Portable library | 128 MiB, 10,000 files, 25 MiB/file |
| Records | 1,000 sources, 500 pages, 1,000 reviews, 4,000 Wiki relationships |
| Saved collections | 128 findings; 1,000 leads; 4 MiB/collection |
| Text/Markdown/caption intake | 512 KiB, valid UTF-8 |
| Captions | 4,000 cues, 10,000 inline marks, 100 attributions/source; 40 cues/reader response |
| URL intake | 100 videos, 4 MiB metadata, 512 KiB VTT/video |
| Commands/write plans; tar input | 16 MiB; 140 MiB archive |
| Ask | 30 paragraphs/references, 2,000 UTF-16 units/paragraph, 10,000 units/answer |
| Model transport | 15-second checks; 120-second generation requests |
| Compilation | 128 calls, ten minutes; per-request limits also apply |

Target: 16–32 GB laptops; large-library performance and an overall memory budget
remain unqualified. Source constants govern limit changes.

## Targets and adoption gates

| Area | Current | Target |
| --- | --- | --- |
| Storage | IndexedDB | One SQLite DB; sqlite-vec candidate |
| Retrieval | Lexical ranking | Embedding → ANN → ColBERT reranking → LLM curator |
| Generation | Checked local Ollama-native API | Capability-aware OpenAI-compatible local/paid adapters |
| Distribution | Odin/Wasm, separate browser assets | One application Wasm module, smaller browser bridge |
| Intake | Text/Markdown/captions, optional native URL helper | Qualified local browser PDF extraction |

Prefer Odin stdlib, then maintained C/C++ through a small ABI; browser APIs stay
in the host bridge. Qualify Wasm linking, ownership, licences, cancellation and
resource use. SQLite migration needs restart/quota/interruption/multi-tab and
snapshot/old-tar checks. Exact KNN cannot qualify ANN, nor pooled embeddings
ColBERT: validate token inference, tokenizer, projection, masks, Unicode and quality.

Hosted support needs explicit selection, capability/CORS/auth checks, credential
lifetime rules and disclosure when evidence leaves the device. Never ship shared
keys, invent model digests or equate chat plans with API credentials. Current
loopback Ollama calls are explicit; navigation starts no calls, downloads or cloud
fallback.
