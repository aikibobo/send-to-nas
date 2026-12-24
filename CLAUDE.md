# Send to NAS — notes for an agent working on this tool

Read this before changing anything here. Most rules below were learned by
breaking something in production.

## Architecture

Two pieces, one direction of truth:

- `bin/send-to-nas` — **bash engine, the single source of truth.** Picks up the
  files, transfers, verifies, trashes. All logic lives here.
- `gui/main.swift` — **SwiftUI app, renders only.** It spawns the engine and
  draws whatever the engine reports. It must never re-implement transfer logic.
- `bin/send-to-nas-rollback` — undoes a batch using the manifest the engine wrote.

They talk over a **JSONL event stream**: the engine appends events to the file in
`SEND_TO_NAS_EVENTS`, the app tails it.

Flow: Finder right-click item (`finder/`, a sandboxed Finder Sync extension that
writes the paths to the queue folder and opens the app) or the Quick Action → `send-to-nas <paths>` →
writes a job file to
`~/.local/share/send-to-nas/queue/` → app shows the column picker → app re-invokes
`send-to-nas` with `SEND_TO_NAS_DEST` + `SEND_TO_NAS_EVENTS` → engine runs inline.

Transfer mechanism is `tar | ssh | tar` — one stream, no per-file round trips.

## Invariants — do not break these

1. **Gate the move on VERIFICATION, never on tar's exit status.** tar exits
   non-zero for harmless Synology ACL noise. Trashing an original because tar
   grumbled = data loss risk. Verification counts real files at the destination.
2. **Escape newlines in event JSON** (`jesc` uses `perl -0777`). A multi-line
   `messages` field silently produced invalid JSON, the app dropped the event,
   and a folder sat on "verifying" forever while the engine had finished.
3. **Never add `--keep-newer-files` to the remote tar.** GNU tar refuses to
   combine it with `--no-overwrite-dir` and aborts the *entire* extraction with a
   usage error — transferring nothing while still looking fine.
4. **No `-m` on the remote tar.** It discards every original mtime; files land
   stamped with the transfer date. Timestamps matter for an archive.
5. **Overwrite policy:** same name + same size + destination not newer → overwrite
   (idempotent re-send). Destination newer, or a different size → protect it,
   exclude from the transfer, keep the folder local, report per file.
6. **Rollback restores the origin BEFORE deleting anything** at the destination,
   and only deletes files absent from the pre-transfer `.pre` snapshot.
7. **Process each item independently** — one bad folder must never block the rest.
8. `COPYFILE_DISABLE=1` plus `--exclude .DS_Store --exclude '._*'`, or macOS
   sidecar files litter the destination and double the file count.
9. **One ssh connection per run.** The key lives in an agent that asks for every
   new connection (1Password, approvals not remembered), so each extra bare
   `ssh` is one more prompt. Every ssh call goes through the run's master
   (`$SSHO` / `$SSHV` in the engine and rollback, `NAS.muxArgs` in the app),
   with the transfer cipher on the first call because the master decides it.
   The socket dir is `mktemp -d` (0700); whoever created it closes the master
   (`ssh -O exit`, trapped on EXIT/INT/TERM/HUP). The app hands its dir over in
   `SEND_TO_NAS_SSH_DIR` and closes it itself. `tests/one-connection.sh` checks it.

## Environment quirks this was built against

- The destination share is **eCryptfs-encrypted → filenames cap at 143 chars**
  (measured: 143 OK, 144 fails). The engine auto-shortens: strip `#hashtags`,
  then truncate the stem keeping the extension.
- **Synology Drive server must be stopped** when writing into a Drive Team Folder,
  or it shatters incoming folders into `<name>_ADMIN_<date>_Conflict` copies. The
  engine refuses to start if Drive is running and the destination is under Archive.
- macOS **TCC blocks listing `~/.Trash`** (stat of a known path is fine), so the
  trash path is recorded by probing the exact name; revert falls back to pulling
  the folder back from the NAS.
- **2 concurrent transfers are faster than 1** (+15% large files, +19% small).
  Do not serialise. The app caps concurrency at 2; extra batches queue.

## Testing

Env hooks let you drive the engine headlessly:

```bash
SEND_TO_NAS_DEST=/volume1/Archive/_test \
SEND_TO_NAS_INLINE=1 \
SEND_TO_NAS_KEEP=1 \          # copy only, do not trash originals
SEND_TO_NAS_EVENTS=/tmp/ev.jsonl \
SEND_TO_NAS_MANIFEST=/tmp/mf \
send-to-nas ~/some/folder
```

Others: `SEND_TO_NAS_DRYRUN=1` (print the generated script path),
`SEND_TO_NAS_CONTROL=<file>` (touch it to stop cleanly between folders),
`SEND_TO_NAS_UI=terminal` (old Terminal output instead of the GUI),
`SEND_TO_NAS_DEBUG=1` (dump the include list on conflicts).
`SEND_TO_NAS_SSH_DIR=<dir>` (reuse an ssh master opened by the caller, leave it open),
`SEND_TO_NAS_SSH_CONFIG=<file>` (ssh config for tests against a local sshd).

`tests/one-connection.sh` runs a throw-away sshd on 127.0.0.1 with its own keys
and asserts a run, a rollback and the app's shared-socket case each log in once.
It never touches `~/.ssh`, the agent or the NAS; run it after any ssh change.

Always assert **every event line is valid JSON** after touching event output:

```bash
while IFS= read -r l; do echo "$l" | python3 -c 'import sys,json;json.load(sys.stdin)' || echo "INVALID: $l"; done < /tmp/ev.jsonl
```

Rollback has a **dry run by default** — omit `--apply` to see what it would do:
`send-to-nas-rollback /tmp/mf all`

## Building the GUI

Run `./install.sh` from the main checkout. Do not run `swiftc` into the installed
app by hand: that breaks the bundle's ad-hoc signature, skips the Finder extension,
and fails on SDKs whose SwiftUI macros need Xcode (install.sh falls back to an
older SDK). Never run it from a temporary worktree either: it symlinks
`~/.local/bin` to whatever checkout it runs from.

To check the UI without asking the user for a screenshot: get the window rect via
`osascript -e 'tell application "System Events" to tell process "SendToNAS" to get {position, size} of window 1'`,
then `screencapture -x -R x,y,w,h /tmp/shot.png` (the PNG is 2× those points).

**Never patch `main.swift` with search strings derived from string slices.** A
slice that comes out empty turns `replace()` into "insert between every
character" and destroys the file. Use `Edit` on unique anchors, and commit first.
