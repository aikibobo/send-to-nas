# Send to NAS

Move files and folders from macOS Finder to a NAS over SSH — faster and more
robust than dragging them over SMB. Built for shifting large amounts of data:
for big sets of small and medium files, transfer speed increases dramatically.

![Transfer progress](docs/progress.png)

Right-click a selection in Finder → **Send to NAS** → pick a
destination in a column browser → the files stream over SSH, every file is
verified at the destination, and only then are the originals moved to the Trash.

![Destination picker](docs/picker.png)

## Why not just drag them in Finder

- **Batch transfers** — select any number of files and folders at once. Each is
  transferred, verified and trashed independently, so one problem folder never
  blocks the rest of the batch
- **Much faster for many small files** — one continuous `tar` stream instead of a
  per-file network round trip (~14× versus Finder over SMB on 500 small images).
  For a single very large file expect parity: SMB already handles that case well
- **Two batches run at once**, the rest queue — measured faster than running them
  one after another (+15% on large files, +19% on small)
- **Merges** into an existing folder instead of replacing or duplicating it
- **Verifies** every file arrived before deleting anything locally
- **Never destroys the other copy** — a file at the destination that is newer, or
  a different size, is protected and reported instead of overwritten
- **Pause and resume** — pausing frees the slot, so a queued batch starts while
  the big one waits
- **Cancel** — folders already transferred stay at the destination; the folder in
  flight is undone so it exists in exactly one place; the rest never start
- **Abort and revert** — puts the entire batch back the way it was, restoring
  every original before anything is deleted
- **Auto-shortens filenames** that are too long for the destination filesystem
  (encrypted shares cap names near 143 characters)

## Requirements

- macOS 13+, Xcode Command Line Tools (`xcode-select --install`)
- An SSH host alias that works without a password prompt
- `pv` and `trash` (`brew install pv trash`)
- A remote with GNU or BSD `find`/`stat` (Linux, Synology, QNAP, TrueNAS, macOS)

## Install

```bash
git clone https://github.com/aikibobo/send-to-nas.git
cd send-to-nas
./install.sh
```

The right-click item is a Finder Sync extension that install.sh registers and
enables. If it does not show up, switch on **Send to NAS** under **System
Settings → General → Login Items & Extensions**. The
Quick Action (**Quick Actions → Send to NAS**) is installed as well, as a fallback.

The app is compiled locally from source, so there is nothing to notarise and
nothing unsigned to approve.

## Configuration

Settings live in `~/.config/send-to-nas/config`, created on first install from
[config.example](config.example). The two that matter are `NAS` (your SSH host
alias) and `BASE` (where the destination browser starts).

Send to NAS → **Settings…** (⌘,) sets how long the app waits with nothing to
do before it quits (default 30 minutes, or never). The next Send to NAS opens it
again.

## How it works

| Path | What |
|---|---|
| `bin/send-to-nas` | the engine — all transfer logic, emits JSONL progress events |
| `bin/send-to-nas-rollback` | undoes a batch from its manifest (dry run by default) |
| `gui/main.swift` | SwiftUI progress window; renders engine events, holds no logic |
| `finder/` | the Finder Sync extension behind the right-click item |
| `quickaction/` | the Finder Quick Action bundle |
| `gui/make-icon.swift` | draws the app icon at install time |

Transfers run as `tar | ssh | tar`. Before each folder the engine snapshots what
is already at the destination — that snapshot is what makes both
overwrite-protection and precise rollback possible. Runtime state (log, queue,
manifests) lives in `~/.local/share/send-to-nas/`.

A run opens **one** ssh connection and reuses it for everything — the folder
picker, the checks, every transfer and a rollback — then closes it. If your key
sits in an agent that asks before each use (1Password with approvals not
remembered), you approve once per run. `tests/one-connection.sh` checks this
against a throw-away local sshd.

See [CLAUDE.md](CLAUDE.md) for the architecture and the invariants behind it.

## Safety model

- Originals are moved to the Trash, never deleted outright, and only after the
  destination copy is verified file by file
- If verification fails the original stays put and the reason is reported
- Rollback restores the origin *before* removing anything from the destination
- Rollback only deletes files that were absent from the pre-transfer snapshot

## License

MIT — see [LICENSE](LICENSE).
