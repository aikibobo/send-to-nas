# Send to NAS

Move files and folders from MacOS Finder to a NAS over SSH. Faster and more robust than the standard MacOS implementation. Suitable for moving large amounts of files/folders. Transfer speeds increases dramatically for moving large sets of small/medium files. 

Right-click a selection in Finder → **Quick Actions → Send to NAS** → pick a
destination in a column browser → the files stream over SSH, every file is
verified at the destination, and only then are the originals moved to the Trash.

features:
- select folder(s) and transfer in batch
- send 2-3 batches at once, queue the rest for optimal throughput
- pause/resume transfers
- cancel transfer: preserves transferred folders,  
- abort: reverts to pre-transfer situation


## Why not just drag them in Finder

- **Merges** into an existing folder instead of replacing or duplicating it
- **Verifies** every file arrived before deleting anything locally
- **Far faster for many small files** — one continuous `tar` stream instead of a
  per-file network round trip (measured ~14× on a folder of small images)
- **Never destroys the other copy**: a file at the destination that is newer, or
  a different size, is protected and reported instead of overwritten
- **Undoable** — pause a batch, cancel it, or abort and revert it completely
- Auto-shortens filenames that are too long for the destination filesystem

## Requirements

- macOS 13+, Xcode Command Line Tools (`xcode-select --install`)
- An SSH host alias that works without a password prompt
- `pv` and `trash` (`brew install pv trash`)
- A remote with GNU or BSD `find`/`stat` (Linux, Synology, QNAP, TrueNAS, macOS)

## Install

```bash
git clone https://github.com/aikibobo/send-to-nas.git
cd send-to-nas
cp config.example ~/.config/send-to-nas/config   # edit NAS= and BASE=
./install.sh
```

Then enable the Quick Action once in **System Settings → Extensions → Finder**.

The app is compiled locally from source, so there is nothing to notarise and
nothing unsigned to approve.

## Configuration

All settings live in `~/.config/send-to-nas/config` — see
[config.example](config.example). The important ones are `NAS` (your SSH host
alias) and `BASE` (where the destination browser starts).

## How it works

| Path | What |
|---|---|
| `bin/send-to-nas` | the engine — all transfer logic, emits JSONL progress events |
| `bin/send-to-nas-rollback` | undoes a batch from its manifest (dry run by default) |
| `gui/main.swift` | SwiftUI progress window; renders engine events, no logic |
| `quickaction/` | the Finder Quick Action bundle |

Transfers run as `tar | ssh | tar`. Before each folder the engine snapshots what
is already at the destination, which is what makes both overwrite-protection and
precise rollback possible. Runtime state (log, queue, manifests) lives in
`~/.local/share/send-to-nas/`.

See [CLAUDE.md](CLAUDE.md) for the architecture and the invariants behind it.

## Safety model

- Originals are moved to the Trash, never deleted outright, and only after the
  destination copy is verified file-by-file
- If verification fails, the original stays put and the reason is reported
- Rollback restores the origin *before* removing anything from the destination
- Rollback only deletes files that were absent from the pre-transfer snapshot

## License

MIT — see [LICENSE](LICENSE).
