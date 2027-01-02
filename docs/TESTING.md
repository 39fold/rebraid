# Testing

## Run locally

Use Odin `709b1cf` and LLVM `wasm-ld` on `PATH`. Stop the preview before
rebuilding. Run from the repository root in a disposable test workspace.

```sh
export TMPDIR="$PWD/.cache/agent-work/checks"
mkdir -p "$TMPDIR"
export TMP="$TMPDIR" TEMP="$TMPDIR" XDG_CACHE_HOME="$TMPDIR"
odin run build.odin -file -- test
odin run build.odin -file -- build
odin run build.odin -file -- test-browser
```

Native tests enforce memory checks and warnings as errors. Open the printed
`/tests/` URL in a fresh private window and choose **Run checks**. If private
mode disables OPFS, use a fresh disposable browser profile instead. Inspect
the embedded app, then stop the server. Tests use synthetic data, refuse an
existing library and never contact a model.

For tooling changes, also check usage and cross-compilation.

```sh
odin run build.odin -file -- --help
odin check build.odin -file -target:windows_amd64 -vet -warnings-as-errors
odin check build.odin -file -target:darwin_arm64 -vet -warnings-as-errors
```

## GitHub Actions

[Verify](../.github/workflows/ci.yml) checks whitespace, shell scripts, the
runner, native packages, cross-target compilation and the built app in Chrome.
Keep the Odin archive checksum, revision and compiler guard in sync.

```sh
bash tools/ci/browser_test.sh  # Synthetic runner tests
bash tools/ci/browser.sh       # Headless Chrome on Linux
```

The Chrome runner needs ChromeDriver, curl, jq and `setsid`. Set `CHROME_BIN`
or `CHROMEWEBDRIVER` (driver directory) to override discovery.
`REBRAID_BROWSER_TIMEOUT_SECONDS` accepts 1–240 seconds and defaults to 240.
Inspect `run.json`, the last valid `browser.json`, logs and screenshots under
`.cache/agent-work/ci/reports/`. CI retains diagnostics and successful builds
for seven days.

## Browser and manual acceptance

Use disposable libraries. Test changed [limits](ARCHITECTURE.md#operating-limits)
at and beyond the boundary, including existing records.

- **Interface.** Check keyboard and screen-reader navigation, focus return,
  320px reflow, 200% text, 400% zoom, contrast, forced colours and reduced motion.
- **Closing the tab.** Type continuously in a review, switch tabs, then check
  that the latest edit survives reload without publication. Download a SQLite
  backup immediately after editing and inspect the saved draft. Try reloading
  with unsent source text and cancel the browser warning. Check the text is
  intact. Verify clean reloads proceed without a prompt. Check protection
  during a pending write, a conflict and a lost acknowledgement.
- **Storage.** Exercise reload, quota failure, lost replies, concurrent edits
  and library replacement during model work. Preserve drafts and prevent stale
  writes. Round-trip format-2 backups with Unicode, citations and timed captions.
  Use a fresh OPFS directory. Compare SQLite files, receipt replay and revision
  after worker restart, browser restart and an interrupted write. Verify a
  standalone SQLite backup using an independent SQLite reader. Restore it on
  a fresh test origin and check a damaged file leaves the current library intact.
  Check that a one-handle pool can reopen and write. Reject altered Markdown
  and pages misplaced in `files` on reload, export and restore.
  Inspect the separate Markdown archive for published pages and exact quotes.
- **Embeddings.** Use synthetic replies for automated checks. Verify that
  editing, undoing, switching models and restoring invalidate obsolete vectors.
  Expire indexing on page eight and verify another worker resumes with just
  that page. Check that a late reply cannot
  write after library replacement. In a separate live trial, record the local
  model digest and dimensions and verify long pages without truncation.
- **Connections.** Check isolated pages, dense maps, both endpoints, non-drag
  controls and stable selection and viewport. Check note conflicts and backup.
- **[YouTube](../README.md#youtube-urls).** Check mixed separators, duplicates,
  missing tracks, playlist limits, stop, retry and helper cleanup.
  Use `check-video URL [language]` only for an authorised public URL.
  The [capture trial](../tests/browser/capture.html) covers the loaded transcript only.
- **Assistant.** Exercise corrections, cancellation and deadlines.
  Reject incomplete streams without saving a proposal.
  For a live trial, record the model and context. Compare citations, coverage
  and caveats with the source.

Cross-compilation cannot establish OS behaviour. Verify accessibility, recovery
after interruption, large libraries and model quality separately.
