# <img src="web/logo.svg" alt="Rebraid" width="264">

**Remember what you learned and where you learned it.**

Build a personal research library from what you read and watch. Discover
connections, develop your understanding and return to the exact passages behind
your findings.

[Explore my Hubble wiki](https://39fold.github.io/#rebraid) to see how two
passages helped me understand the repair. You can follow the connections in
your browser. [More projects from 39fold](https://39fold.github.io/#work)

Odin/Wasm handles library logic, compilation, evidence validation and layout.
Semantic HTML/CSS and JavaScript provide the browser interface. Build, test and
preview tooling uses Odin.

Import UTF-8 text, Markdown and VTT/SRT captions into a local SQLite library.
Local Ollama models and a YouTube URL helper are optional. PDF intake and hosted
AI providers are not implemented. See [architecture and targets](docs/ARCHITECTURE.md).

## Build and open

Use Odin revision `709b1cf` and ensure the LLVM `wasm-ld` linker is on `PATH`.
The browser needs OPFS synchronous file handles in a worker and Web Locks.
Use a regular browser window for your library. Private browsing may restrict
file storage or discard it when the window closes.
From the repository root:

```sh
odin run build.odin -file -- build
odin run build.odin -file -- serve
```

Open the printed URL, normally <http://127.0.0.1:8080/preview/>. This path loads
the running build directly, even if an older app is cached at `/`. Wait for
drafts to save, stop the preview before rebuilding, then restart it and reload
`/preview/`. Use `serve 9000` to choose a different port.

The offline copy at `/` updates after all tabs on the origin close. For static
deployment, serve `dist/browser/` over HTTPS with JavaScript MIME types for
`.js` and `.mjs` and `application/wasm` for `.wasm`. Builds install nothing. Opening
files directly with `file:` does not support the worker workflow.

## Use your library

1. **Add source**: paste text or choose `.txt`, `.md`, `.markdown`, `.vtt` or
   `.srt`, up to 512 KiB. Caption originals and supplied timing are retained.
2. Compare passages. **Keep lead** saves a tentative connection. **Keep with
   note** also saves your reasoning. Add or edit notes in **Connections**.
   Backups include these notes.
3. Select text and **Use a passage**, or explicitly **Prepare Wiki pages** with
   your configured assistant.
4. Review proposals. Edits and Include/Leave out choices autosave; wait for
   **Draft saved** before closing. **Include all** selects every change, keeping
   edits; **Publish selected** confirms the exact saved count.
5. **Ask** reviewed pages, inspect the cited evidence, then explicitly save a
   finding or propose a Wiki brief. Temporary answers are not saved
   automatically.

Use **Compare saved draft** to resolve conflicts and **Settings → Publication
history** to undo a publication.

In **Connections**, larger dots have more neighbours through kept leads or
published links. Rings and dotted lines mark suggestions. Shared wording pulls
paired passages closer. Check the evidence before drawing conclusions.

## Save and restore

Rebraid creates a SQLite database in the browser's origin-private file system
(OPFS) on first launch. Changing browser profile, hostname or port opens a
different library. Older browser libraries are left untouched. To bring one
over, download a tar backup in the old version and restore it here.

You don't need to export before closing. Rebraid saves changes to SQLite as
you work. It starts a draft save after a short pause, after two seconds of
continuous typing, or when you switch tabs. Wait for **Draft saved** before
closing. Saving a draft never publishes it.

If you try to close or reload with unsaved input or a save in progress, Rebraid
asks the browser to warn you. Cancel the close to finish saving. Browsers can
skip this warning, especially on mobile. A forced shutdown can lose recent
edits. Submit any open forms you want to keep.

In **Settings**, choose **Request persistent storage** if available. The browser
can decline. Even when granted, clearing site data deletes the database.
Use **Download a backup** regularly and keep the `.sqlite3` file somewhere
safe outside the browser. You can open the file with ordinary SQLite tools.

Choose the `.sqlite3` file or a format-2 tar backup under **Restore a Rebraid
portable backup**, then **Inspect backup**. Check the library name and counts
before confirming replacement. Backups contain private research in plain text.
They exclude local settings, save receipts and rebuildable embeddings.

Choose **Settings → Export Wiki as Markdown** to download a `.tar` archive.
Extract it to get one `.md` file per published page, including metadata and
quoted evidence. Only share pages whose contents you want to disclose.
Use the full backup for restore, source originals, drafts and history.

### Wiki embeddings

In **Settings → Wiki embeddings**, check the local server address, choose
**Find embedding models**, select an installed embedding model and click
**Update embeddings**. Discovery lists local models. Rebraid checks embedding
support before sending any page text. This selection is separate from Ask.

Only an explicit update sends the published titles and bodies to that server.
Saving works offline. Publishing an edit removes that page's old embeddings
and Settings lists pages awaiting an update. Each completed page is saved
immediately. After an interruption, run the update again with the same model
to resume. Switching models rebuilds the index. After restoring a
backup, select a model and rebuild. Search and Ask still use lexical matching.

### Recovery

If a save is uncertain, choose **Check whether it saved** for each pending
change. If a check fails, **Keep input and stop waiting** lets you copy your
text. Library changes stay paused in that tab until you reload. Check the saved
work before trying again.

Unsaved dialogs, model work and temporary answers do not survive restart.
Keep regular backups alongside autosave.

## YouTube URLs

On computers permitting native tools, install yt-dlp and Node yourself; neither
is bundled or installed by Rebraid. Put both on `PATH`, activating yt-dlp's
virtual environment first if applicable.

After building, stop the static preview and run:

```sh
odin run build.odin -file -- local
```

At the same <http://127.0.0.1:8080/preview/> address, choose **Add source → From
YouTube videos or a playlist**. Paste up to 100 video URLs separated by commas,
semicolons or new lines, or enter one playlist on its own. A watch link with a
playlist parameter still selects just that video. Repeated links to the same
video count once in the preview.

Choose the caption language and select **Find transcripts**. Review the list,
uncheck videos you want to skip and import the rest. Playlists are limited to
100 videos. Stop retains completed imports. Retries are explicit.

Retrieval contacts YouTube directly without a relay. The helper cannot read your
library or models. Keep its terminal running; Ctrl+C stops it. Restricted
computers can import caption files with the static app.

## Local assistant

Use stable Ollama 0.12.6 or newer with an installed model. In **Settings**,
enter its loopback address, **Find installed models**, select one and **Save
assistant**. The usual address, including for an SSH tunnel, is
`http://127.0.0.1:11434`. `localhost` normalises to IPv4; `http://[::1]:11434`
supports IPv6 loopback.

If discovery fails, open <http://127.0.0.1:11434/api/tags> in the same browser.
Refusal indicates a listener/tunnel problem; JSON confirms reachability. Check
Console for app CORS/local-network errors; keep browser security enabled.

Model requests are explicit, without model downloads or cloud fallback. If the
server is busy, let other work finish before retrying a timeout. See
[testing and qualification](docs/TESTING.md) for checks, evidence and limits.

[MIT licence](LICENSE) · [Dependency notices](NOTICE.md)
