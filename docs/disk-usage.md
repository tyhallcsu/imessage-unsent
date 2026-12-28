# Disk usage and the failed-archive policy

Every detected unsend creates an archive under
`~/Library/Application Support/imessage-unsent/archives/<timestamp>-<id>/`.
This page explains what an archive holds, what it costs on disk, and how to
reclaim space. Nothing here ever touches `~/Library/Messages`; the daemon only
reads from it.

> Settings named below (`keep_failed_snapshots`, `auto_compact_recovered`, `min_free_disk_gb`,
> `archive_max_bytes`, `archive_max_age_days`, and the
> new `archive_retention` default) apply to daemons built from the release that
> includes this policy. Installed daemons do not update themselves; see
> [Upgrading the daemon](#upgrading-the-daemon).

## What an archive contains

| File or folder | What it is | Typical size |
| --- | --- | --- |
| `chat.db` (and `chat.db-shm`) | A clone of the live Messages database taken at detection time. | About the size of your `chat.db`; roughly 1 GB for a database of several hundred thousand messages. |
| `chat.db-wal` | Copy of the write-ahead log at detection time. The pre-retraction text, if any survives, is here. | Kilobytes to a few megabytes. |
| `wal-history/` | Rolling WAL snapshots copied in for the recovery run (see [recovery vectors](recovery-vectors.md)). | Up to a few tens of megabytes. |
| `manifest.json`, `recovery.json`, `wal-candidates.json`, `iphone-backup.json`, `recovery.stderr.txt` | JSON reports and logs from the run. | Kilobytes. |
| `report.txt`, `candidates.tsv`, `msi.*`, `wal-hits.txt`, `ab.bin` | Recovery working output. May contain message content. | Kilobytes. |

The `chat.db` clone dominates. Everything else is small.

After a successful recovery the daemon compacts the archive automatically: it
deletes the `chat.db` family, `wal-history/` and the scan intermediates and
keeps only `manifest.json`, `recovery.json`, `recovery.stderr.txt` and
`report.txt` (`compaction_state = "compacted"`). A recovered archive therefore
costs tens of kilobytes, not the size of `chat.db`. The recovered text stays in
`recovery.json` and `report.txt`. Set `auto_compact_recovered = false` to keep
the full archive. A compaction error is logged and does not affect the event,
which stays recovered and is not retried.

## Clone semantics: why one archive is cheaper than it looks

On APFS the `chat.db` copy is made with `clonefile`. A clone shares blocks with
the live database until one side changes a page. So a fresh archive costs
almost nothing, and then grows as Messages rewrites pages in the live database.
The cost of an archive is therefore not fixed, and several archives taken close
together share most of their blocks with each other as well as with the live
database.

### Why the History "Disk" number can overstate

The History view adds up the logical size of each archive. Six archives of a
1.1 GB database show as about 6.6 GB, even though shared blocks are counted
once per archive. Removing those six archives frees only the blocks that were
unique to them, which can be far less than the displayed total (about 1 GB in
one measured case). Treat the number as an upper bound.

Archives are made with `clonefile(2)`, so a fresh archive shares its blocks
with the live `chat.db` and costs almost nothing. Blocks only become unique to
an archive as Messages.app rewrites pages in the live database, so an archive
gets more expensive the longer it sits. `du` (and the History "Disk" number)
reports each archive's logical size and cannot see this sharing; in one
measurement `du` showed 8.6 GB while deleting the archives freed 2.56 GB.

To see what is actually reclaimed, compare free space before and after:

```bash
df -k / | awk 'NR==2 {print $4 " KB available"}'   # run before and after
```

## The failed-archive policy

An archive is "failed" when recovery finished without recovered text, for
example when the WAL had already been checkpointed away
(`failure_category` is `wal_checkpointed` in `recovery.json`), or when a long
message's overflow chain could not be completed (`overflow_unfollowed`).

- **No retries for clean diagnoses.** If `recover.sh` exits cleanly and reports
  a deterministic category, the daemon does not run it again. Earlier builds
  retried up to three times and created a new archive directory each time.
- **One archive directory per event.** Retries, where they still happen (for
  example a timeout), reuse the same directory.
- **Slimming after a final failure.** Once an event has finally failed, the
  `chat.db` and `chat.db-shm` copies are deleted from its archive. The
  `chat.db-wal`, `wal-history/` and JSON reports are kept, so the failure can
  still be diagnosed and a later WAL-only pass is still possible. Set
  `keep_failed_snapshots = true` to keep the full clone.
- **Low-disk guard.** If free space is below `min_free_disk_gb`, the daemon
  skips the `chat.db` clone for that event and records that it did so. The WAL
  and reports are still archived.

## Retention caps

After every archive the daemon prunes the `archives/` folder in three passes:

1. **Count.** Archives beyond `archive_retention` (default 25), oldest first,
   are deleted.
2. **Age.** Archives taken more than `archive_max_age_days` ago (default 30) are
   deleted, except archives holding recovered text: those may be the only copy
   of it, so they are kept and only their `chat.db` / `chat.db-shm` clone (if
   any) is dropped. Age comes from the timestamp in the directory name. `0`
   turns the age cap off.
3. **Bytes.** While the archives together occupy more than `archive_max_bytes`
   (default 5 GiB, `5368709120`), archives still holding a full `chat.db` clone
   (64 MiB or more) are handled oldest first. An archive holding recovered text,
   or a failed one that may still be retried, is never deleted: only its
   `chat.db` and `chat.db-shm` are dropped (`chat.db-wal`, `wal-history/` and
   the reports stay). Any other clone is deleted. Only if that is not enough
   are the small archives without recovered text deleted, again oldest first,
   and only when deleting them can bring the total under the cap. `0` turns the
   byte cap off.

The archive the daemon has just written is never removed by any pass, and the
newest archive is never removed by the age or byte caps. Neither cap ever
deletes recovered text, so the folder can stay over `archive_max_bytes` when
the recovered archives alone exceed it. The count cap (`archive_retention`)
still deletes the oldest archives, recovered or not.

Pruning is best effort: if an archive cannot be removed (for example it was
deleted from the menu bar app at the same moment), the daemon logs it and moves
on; it never fails the recovery that triggered the prune.

The byte cap counts **allocated** blocks (`st_blocks`), not logical file size.
A compacted archive counts for its few KB and holds the only copy of its
recovered text, so the cap removes full clones before it. A `chat.db` clone counts in full even while it still shares
blocks with the live database (see [Clone semantics](#clone-semantics-why-one-archive-is-cheaper-than-it-looks)), so the cap can delete archives a
little earlier than strictly needed. It never lets the folder grow past the cap
because of shared-block accounting.

## Reclaiming space

In order of effort:

1. **Compact all** (menu bar app, History). Removes the `chat.db` family and
   WAL history from archives that already have recovered text, keeping the text
   and reports. With `auto_compact_recovered = true` (the default) the daemon
   already does this for new recovered archives, so this mostly matters for
   archives from older builds or with the setting off. Failed archives are skipped unless you confirm a second time
   that you want to force-compact them, because for those the clone may be the
   only remaining source.
2. **Lower `archive_retention`, `archive_max_bytes` or `archive_max_age_days`.**
   See [Retention caps](#retention-caps). The `archive_retention` default is 25
   (it was 100 in earlier builds).
3. **Set `keep_failed_snapshots = false`** (the default) so failed events do
   not keep a clone.
4. **Delete archives by hand**, as below.

### Deleting by hand

Quit the menu bar app, or at least do not delete during an active recovery.
Only touch directories inside the `archives/` folder.

Safe to delete, per archive:

- the whole `<timestamp>-<id>/` directory, if you no longer need that event;
- `chat.db` and `chat.db-shm` inside it, if you only want the space back (you
  lose the ability to re-run database-based vectors on that archive);
- `wal-history/` inside it.

Do not delete:

- anything under `~/Library/Messages`, ever. That is the live database, and
  this tool never writes to it;
- `~/Library/Application Support/imessage-unsent/wal-history/` (the daemon's
  rolling buffer) while the daemon runs;
- `manifest.json` inside an archive you want to keep. The History view reads
  it;
- `daemon.lock` and `daemon.sock` while the daemon runs.

Prefer Compact all over deleting files by hand, since it also updates the
archive's `manifest.json`.

## Configuration keys

Set in `~/.config/imessage-unsent/config.toml` (also editable in Settings).
Restart the daemon after hand edits.

| Key | Default | Meaning |
| --- | --- | --- |
| `archive_retention` | `25` | Number of archives to keep; older ones are deleted. |
| `keep_failed_snapshots` | `false` | Keep the `chat.db`/`-shm` copies of events that finally failed. |
| `auto_compact_recovered` | `true` | Compact an archive once its text is recovered (keeps only the manifest, `recovery.json`, `recovery.stderr.txt` and `report.txt`). `false` keeps the full archive. |
| `min_free_disk_gb` | `5` | Skip the `chat.db` clone when free space is below this many GB. |
| `archive_max_bytes` | `5368709120` (5 GiB) | Delete the oldest archives while all archives together occupy more than this many allocated bytes. Archives holding recovered text, and failed ones still due a retry (not yet final: retries left), only lose their `chat.db` clone. `0` disables. |
| `archive_max_age_days` | `30` | Delete archives taken more than this many days ago. Archives holding recovered text are kept (only their `chat.db` clone is dropped). `0` disables. |

## Troubleshooting: "my disk filled up"

1. Check the logical size of the archives:
   `du -sh ~/Library/Application\ Support/imessage-unsent/archives`
   This is **logical size** and overstates what deleting them frees (APFS
   clones share blocks; see above). Measure the real effect with `df -h /`
   before and after.
2. Count archives: `ls ~/Library/Application\ Support/imessage-unsent/archives | wc -l`.
   Many archives with near-identical timestamps point to the retry bug in old
   daemon builds.
3. Open App Doctor in the menu bar app (or run `make doctor`). It reports the
   storage state and whether the running daemon is older than the app.
   `archives.size` warns when archives take more than 5 GiB allocated;
   `disk.free` warns under 15 GB and fails under 5 GB free on the volume
   holding `~/Library/Application Support/imessage-unsent`.
4. Run Compact all, then lower `archive_retention` or `archive_max_bytes`.
5. Upgrade the daemon if it is old (below).

### Upgrading the daemon

The menu bar app and the daemon are installed separately, and the daemon does
not update itself. From a checkout of this repo:

```bash
make daemon-install
```

macOS tracks Full Disk Access per binary, and the rebuilt `imu-watcher` is a new
binary. After installing, open System Settings, Privacy & Security, Full Disk
Access, toggle `imu-watcher` off and on, then restart it:

```bash
launchctl kickstart -k gui/$(id -u)/com.imu.watcher
```
