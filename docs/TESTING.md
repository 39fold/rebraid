# Testing

## Automated checks

Use Odin `709b1cf` from the repository root; stop previews before rebuilding.
Before compiling, set `TMPDIR`, `TMP`, `TEMP` and `XDG_CACHE_HOME` inside one
ignored `.cache/agent-work/<task>/` workspace.

```sh
odin run build.odin -file -- test
odin run build.odin -file -- build
odin run build.odin -file -- test-browser
```

Native tests enforce memory checks, deterministic seeds, vetting and warnings as
errors. Builds install nothing. For tooling changes, also run:

```sh
odin run build.odin -file -- --help
odin check build.odin -file -target:windows_amd64 -vet -warnings-as-errors
odin check build.odin -file -target:darwin_arm64 -vet -warnings-as-errors
```

Open the printed `/tests/` URL in a fresh private window, choose **Run checks**,
inspect the embedded app, then stop the server. Tests use synthetic data, refuse
existing libraries and never call models. Cross-compilation is not runtime acceptance.

## GitHub Actions

[Verify](../.github/workflows/ci.yml) runs on PRs, `main` pushes, merge queues and
manual dispatch: whitespace, shell lint, runner regressions, native tests,
cross-target checks, Wasm build and headless Chrome. Missing results and timeouts fail.

CI verifies the official Odin archive's SHA-256 and revision. Update version,
digest and revision guard together. Actions are SHA-pinned; checkout credentials
are not retained. The token is read-only. CI deploys nothing.

The Linux Odin archive needs a separate LLVM `wasm-ld` executable on `PATH`.
CI downloads Ubuntu's `lld-18` through authenticated APT indexes and extracts
it into the ignored workspace, using the runner's existing LLVM 18 libraries.
APT lists, caches and logs stay in that workspace. The linker version is retained
with the diagnostics, and its binary directory is added to later steps' `PATH`.

Local Linux runners:

```sh
bash tools/ci/browser_test.sh  # Synthetic; no Chrome or Odin needed
bash tools/ci/browser.sh
```

The browser runner needs Odin, Chrome, ChromeDriver, curl, jq and `setsid`.
Overrides: `CHROME_BIN` and `CHROMEWEBDRIVER` (driver directory). It uses a fresh
incognito profile without weakening browser security.

Polling has a 240-second elapsed deadline, including time spent waiting for
WebDriver. `SOURCEGROVE_BROWSER_TIMEOUT_SECONDS` can reduce it to 1–240 seconds;
each polling request is capped by the remaining budget. Late passes fail.
Cancellation interrupts active requests as well as compiler/browser startup.

Scripts print unique report paths under `.cache/agent-work/ci/reports/`.
`run.json` records status/exit code; browser reports include results, screenshot,
logs and versions when available. `browser.json` retains the last complete,
validated snapshot if a request fails or is cancelled. WebDriver replies must
contain exactly one JSON object; empty, whitespace-only, multiple-document and
non-object replies fail before replacing that snapshot. The latest raw reply and
curl errors are separate `webdriver-response.json` and `webdriver-error.log`
files. Cleanup stops owned processes and removes
profiles/executables; failed cleanup retains its workspace. CI keeps diagnostics
and successful builds for seven days.

## Coverage

Tests live beside Odin source and in [tests/browser](../tests/browser): evidence
integrity, compilation/Ask, draft races, atomic storage/restore, graph navigation
and worker/provider/helper failures. Changes to
[operating limits](ARCHITECTURE.md#operating-limits) require boundary and existing-data checks.

## Browser and manual acceptance

Use disposable synthetic libraries.

- Keyboard/screen reader, focus, modal/evidence return and save/error status.
- 320px reflow, 200% text, actual 400% zoom, contrast, light/dark, forced colours,
  reduced motion and long/empty/loading/error states.
- Save/reload/restart, two-tab conflicts, late/lost replies, cancellation and
  library replacement: retain unsaved input; prevent cross-library writes.
- Replace a library from a second worker while an Ask reply is pending.
  Check both a valid reply and one requiring correction. Neither may trigger
  another request or return an answer until the library is reloaded.
- Check source suggestions in both directions, including repeated lines and
  non-BMP text. Restore must refuse empty lead spans and altered originals
  even when metadata omits the file.
- Sparse/dense graphs, isolated pages, complete lists, non-drag controls and stable viewport.
- Quota failures and backup/restore with Unicode captions and old format-2 records.
  Qualify browser/OS restart and power loss separately.

For URL intake, use the [stable local origin](../README.md#youtube-urls). Check
missing captions/languages, duplicates, playlist bounds/incomplete lists, partial
completion, helper restart, retries, cancellation during retrieval/save and
Windows/macOS descendant cleanup. Preserve caption bytes, precision, overlaps and
repeats; use no cookies, config, plugins, proxy or relay.
`check-video URL [language]` tests a shell-quoted public URL without a library/model.
The [capture trial](../tests/browser/capture.html) covers loaded DOM only.

Model trials need a separate library and recorded endpoint/model/context. Compare
coverage, caveats, support, duplication and connections against originals.

## Recorded verification and limits

Recorded 2026-12-12; these are separate checks:

| Check | Result |
| --- | --- |
| Native | 90 passed with memory enforcement |
| Wasm | 14 passed in an independent harness |
| Worker/provider | Referenced answers, correction, save and cancellation passed with thread bridge/in-memory storage |
| Browser | 28 passed, Linux Chrome for Testing 159.0.8154.59; screenshot inspected; loopback permission required |
| Runner | 32 synthetic cases passed with jq 1.6: startup, active-request cancellation, result/error retention, empty/invalid response rejection, failed checks, deadlines and invalid timeout bounds; TERM-ignoring descendants included |
| URL import/Ask | User-reported success; latest model/browser unrecorded |

Hosted CI has not run. Manual accessibility, broad browser/OS support, offline
egress blocking, large-library performance, playlists and model quality remain
unqualified. A transcript audit found omissions and under-supported claims.
No Go parity, WCAG or productivity claim.
