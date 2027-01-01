# HANDOFF — imessage-unsent

Crash-safe state-of-record. If a session died mid-flight, start here, then **re-verify
everything** — this file is a lead, not a fact.

- **Last updated:** 2026-12-28
- **Verified position:** `main` @ `38a8941` (latest tag `v0.6.5`, installed)
- **Status:** v0.6.5 released and installed; #236 (timeout fix) merged after it, unreleased
- **Full detail:** [`docs/PROGRESS.md`](docs/PROGRESS.md) ·
  [`docs/handoffs/IMESSAGE-UNSENT_COMPLETION_TRACKER_2026-08-04.md`](docs/handoffs/IMESSAGE-UNSENT_COMPLETION_TRACKER_2026-08-04.md)

## Status 2027-01-01 — v0.6.8 installed; new-release check works

- **v0.6.8** (#249 `fc29d70`, tag published 2026-12-29 11:37Z as Latest; first macOS job cancelled for runner capacity, re-run green): ships #247 (kqueue WAL watch).
- **#250 (`d411090`, merged 2026-12-31 by another session):** menu-bar new-release check (GitHub `releases/latest`, unauthenticated, launch + daily, Settings toggle default on, documented in SECURITY.md) and App Doctor `daemon.version` warns on a mismatch in either direction plus a new `app.latest` row.
- **#251 (`84c3d54`):** on a real install every launch recorded `failed` — a local firewall (Little Snitch) was blocking the app's connection, while the same code succeeded from a test process. Two defects hid it: a failed check blocked retries for 24 h, and the error text was dropped. Now: retry after 55 min on failure (24 h after ok/noRelease; rate limits honour Retry-After/X-RateLimit-Reset, capped 24 h); `failureReason`/`connectionFailure`/`retryAt` persisted (old records still decode) and shown in "Check for Updates…" and Doctor, with a firewall hint for connection-level URLErrors.
- **Installed here:** daemon v0.6.8 (from the tag); app built locally from main with `scripts/build-release.sh v0.6.8-main.84c3d54` (unreleased #250/#251). Update check recorded `ok` (latest v0.6.8). Full Disk Access was never saved after the 2026-12-29 install, so the daemon logged permission errors until 2027-01-01 03:18:13Z (`auth_value=2`); restarted 03:18:19Z, 0 errors, `make doctor` no WARN/FAIL.
- **Still to verify:** one real unsend to confirm ~250 ms detection with the kqueue watch.

## Status 2026-12-29 (midday) — detection no longer poll-driven (#247, unreleased)

- **#247 (`fc73fe0`), roadmap 73:** real unsend detection was poll-driven. FSEvents reports a content change only when the writing fd closes; Messages keeps one SQLite connection (and its `chat.db-wal` fd) open, so FSEvents saw 0/50 synthetic open-writer writes in every variant. A kqueue vnode source (`DispatchSource.makeFileSystemObjectSource`, `.write/.extend/.attrib/.delete/.rename/.revoke`) on the WAL caught 50/50 (median 1 ms); the 1 Hz poll alone has median 498 ms. FSWatcher now uses the kqueue watch as the primary signal, re-arms it when the WAL is replaced, and keeps FSEvents and the 1 Hz poll. Expected daemon detection ~250 ms (coalesce delay) instead of 0.75–1.25 s. 4 new tests (open-writer median < 300 ms; poll-only fallback; rename-over re-arm; truncation). CLAUDE.md gotcha and `docs/architecture.md` updated.
- **Gate:** review PASS; GitHub daemon job green; bats 92/92 locally (GitHub bats queued).
- **Not yet verified on real Messages:** needs a release + install + Full Disk Access toggle, then one real unsend.

## Status 2026-12-29 (morning) — v0.6.7 released and installed

- **#245 (`6447443`):** `Version.swift` → 0.6.7. GitHub macOS jobs queued; local gate on the PR head: bats 0 failures, daemon 301 tests 0 failures. Tag `v0.6.7`; release run 52490913374 green first try; published 09:29Z as Latest with 6 assets. Ad-hoc signed.
- **v0.6.7 vs v0.6.6:** #242 (pid start-time check before kill/killpg, D-12 closed) and #243 (latency test, test only).
- **Installed here:** daemon from the `v0.6.7` tag; app from the release zip (sha256 OK, 0.6.7); 0.6.6 app moved to the session scratchpad. Full Disk Access: the first toggle again did not save (TCC `auth_value=0` for the new cdhash); granted 09:56:21Z after re-enabling with authentication and reopening System Settings. Daemon restarted 09:56:28Z, `version=0.6.7`, 0 permission errors; `make doctor` no WARN/FAIL.
- **Note for next install:** after `make daemon-install`, check `auth_value` in `/Library/Application Support/com.apple.TCC/TCC.db` (`service='kTCCServiceSystemPolicyAllFiles'`, client = the imu-watcher path); `2` = allowed. A toggle without the password/Touch ID prompt does not save.

## Status 2026-12-29 (later) — D-12 closed, latency test reliable (unreleased)

- **#242 (`df129b4`), audit D-12 pid-reuse half:** Foundation reaps the child before `isRunning`/`terminationHandler` change (153/200 probes saw the pid gone while `isRunning` was still true), so no in-process flag can prove a pid is ours. The runner now records the child's start time (`proc_pidinfo`) after `run()` and signals only while the pid is alive, not a zombie, same start time and still our child; `killpg` only while the leader passes that check or the group still has live members in our session. New `Signaller` seam; 5 tests. Residual: microseconds between check and signal. D-12 marked fixed in `docs/V0.5-AUDIT-REPORT.md`.
- **#243 (`bd05b2a`), latency test flake (roadmap 65):** the old test counted spawning `/usr/bin/sqlite3` (65–291 ms) as detection latency. Now an in-process insert, median of 5 samples, 500 ms limit unchanged, no load-based skip. Still fails with FSEvents off (963–1123 ms) or a 0.5 s coalesce window. Review fixer made a no-detection case fail instead of trapping.
- **Gate:** #242 CI green. #243 daemon job queued; local gate on main + #243: bats 92/92, 5 full daemon runs 301 tests, 0 unexpected failures.
- **Open lead (not proven):** with a writer holding the DB connection open, FSEvents reported none of the WAL writes in the #243 test, so every detection waited for the 1 s poll. Messages keeps `chat.db-wal` open, so real detection is probably mostly poll-driven. Worth measuring on a real unsend before changing FSWatcher.
- Both shipped in v0.6.7.

## Status 2026-12-29 — v0.6.6 released and installed

- **#239 (`5511e80`), found while gating the release:** two `FirstRunSeedingTests` timed out (~130 s each) in the full daemon suite at host load 140–270, passing alone in 6 s. Root cause (worker imu-seedhang): `BoundedProcessRunner` waited with `Process.waitUntilExit()` on a GCD thread, which under heavy load sometimes never returned although the child had exited (`isRunning == false`); the run then sat out the 120 s timeout and was reported as `script_error`. Present since #120, not caused by #236. Fix: exit is signalled by `terminationHandler` (set before `run()`), waited in 50 ms slices that also check `isRunning`. 5 full runs 296/0 after the fix (load 72–148; the hang was seen only at 170+).
- **#238 (`7da90df`):** `Version.swift` → 0.6.6. GitHub cancelled its macOS jobs; local gate on main + bump: bats 92/92, daemon 296 tests 0 failures twice. Tag `v0.6.6`; release run 52467591552 (macOS job cancelled once for runner capacity, re-run green); published 07:18Z as Latest with 6 assets. Ad-hoc signed.
- **v0.6.6 vs v0.6.5:** #236 (kill the hung script's whole process group on timeout) and #239 (never miss a finished script's exit).
- **Installed here:** `make daemon-install` from the `v0.6.6` tag; app replaced with the release zip (sha256 OK, 0.6.6). The 0.6.5 app was moved to the session scratchpad. Full Disk Access granted at 08:16:54Z (first toggle did not save: TCC still had `auth_value=0` for the new cdhash until the user re-enabled it with authentication). Daemon restarted 08:17:20Z, `version=0.6.6`, 0 permission errors; `make doctor` no WARN/FAIL.

## Status 2026-12-28 (evening) — v0.6.5 released and installed

- **#234 (`f42d257`):** `Version.swift` → 0.6.5. Tag `v0.6.5` pushed; Release workflow green; published 00:31Z (2026-12-29) as Latest with 6 assets. Still ad-hoc signed (no Apple signing secrets).
- **Installed here:** `make daemon-install` from the `v0.6.5` tag; menu-bar app replaced with the release zip (sha256 OK, 0.6.5). The previous app (`0.6.4-main.137fd79`, built by another session) was moved to the session scratchpad, not deleted. User re-toggled Full Disk Access; daemon restarted 00:45:01Z, `version=0.6.5`, 0 permission errors since. `make doctor`: all PASS except `disk.free` (10.8 GB, under 15 GB).
- **Known flake:** `BoundedProcessRunnerTests.testHangingChildTimesOutIsKilledAndRunnerStaysUsable` (and once `ArchivePipelineTests.testArchivePipelineTimesOutHungRecoveryAndReportsScriptError`) fails about 3 runs in 5 at host load 300–500: the hung script's `done` marker appears after 3–5 s, so the child outlives the kill. Unrelated to the version bump (identical code on main). **Fixed by #236 (`38a8941`):** `Process.terminate()` signalled the whole process group, so `sleep` could die first and bash ran its next line; the runner now SIGTERMs the script pid, then SIGKILLs the group after the grace period (also kills grandchildren that ignore SIGTERM). 20/20 on both tests. Shipped in v0.6.6.

## Status 2026-12-28 — audit fixes, re-run recovery, deterministic fixtures

A read-only audit of v0.6.4 (worker imu-audit) found 8 defects (2 P1, 2 P2, 4 P3). All are fixed and merged:

| PR | Change | Merge |
|---|---|---|
| #224 | ArchivePipeline tests inject a nil free-space probe (no real-disk probing); flaky low-disk test fixed; BoundedProcessRunner timeout 1 s → 3 s | `e69f55d` |
| #227 | #25 slice: envelope bound to its record (AES-GCM AAD = `archiveID/relativePath`); staging leaf made atomically with mkdir(2) | `2a544f7` |
| #226 | CLAUDE.md in-flight refresh, docs/PROGRESS.md, `make ci-local` | `ed2451c` |
| #228 | **P1:** age/byte caps and due-retry pruning slim archives with recovered text instead of deleting them; a failed delete no longer throws out of `archive()` | `d0f0933` |
| #229 | Overflow chains never use post-commit or foreign-generation (salt) frames; C0 control chars rejected; DB-filled chains marked `confidence: "low"` | `c527c1b` |
| #230 | `build-fixture.sh` pins the WAL page-1 change counter, so fixtures are byte-identical under load (8/30 mismatches → 0/30) | `fb5f1af` |
| #225 | Socket op `rerun` + GUI "Re-run recovery"; per-archive recovery lock, so a busy archive is never deleted or slimmed | `985a317` |

- **CI note:** GitHub's macOS runners were short on capacity all day; cancelled jobs were run locally on each PR head SHA as the gate (daemon 272 tests / 0 failures on #230, etc.).
- **Needs you:**
  - OK to cut **v0.6.5** (everything above is unreleased; installed build is still 0.6.4).
  - #25 keychain backend decision (bundle vs file-based ACL).
  - Apple signing secrets for notarized releases.
  - #15/#16/#88 Restore mode stays ethics-gated.
- **Author note:** commit `ef89f73` (first #25 slice, already on main) carries a workstation author identity rather than `tyhallcsu`. Not rewritten (history rewrite + force-push is off-limits); flagging for your call.
- **Open follow-up:** latency perf test is flaky under heavy load (roadmap 65); no issue filed yet.

## Status 2026-12-11 — v0.6.4 released and installed

- **#219 (`2df07cc`):** `Version.swift` → 0.6.4. Tag `v0.6.4` pushed; Release workflow green; published 10:28Z as Latest with 6 assets. Signing secrets absent, so artifacts are ad-hoc signed (`spctl` rejects; runs fine when not quarantined).
- **Installed here:** `make daemon-install` from `v0.6.4`; user re-toggled Full Disk Access; daemon restarted 10:23:20Z, `version=0.6.4`, 0 permission errors since. Menu-bar app replaced with the release zip (sha256 OK, 0.6.4); the old 0.6.3 app was moved to the session scratchpad, not deleted. `make doctor`: all PASS (archives 65.6 MB, 19.2 GB free).

## Status 2026-12-10 — round 3: long messages (overflow chains)

- **#217 merged (`bf57930`):** `wal_extract.py` now follows SQLite overflow-page chains (newest frame at/before the message's commit, then newest in WAL, then the archived `chat.db` as fallback; hop limit + cycle guard). New failure category `overflow_unfollowed` when a chain can't be completed, recognised by daemon + GUI and treated as terminal. README + `docs/recovery-vectors.md` disclose the limit. Review gate passed round 1; all 8 CI jobs green.
- **Verified on the real failed archive (rowid 440485):** the new extractor returned 1 candidate of 5,784 chars (matches `otr.0.le`) from the archived WAL and from both wal-history snapshots, `overflow_followed=2`, no fallback DB needed. Only lengths were printed, never text.
- Workers: imu-overflow (tyler2), imu-overflow-swift (apbpa), reviewer (tyler2).

## Status 2026-12-10 — round 2: archive caps, Doctor disk checks, overflow root cause

| PR | Change | Merge |
|---|---|---|
| #211 | Test: one recovered unsend leaves exactly one compacted archive; fixed a duplicate-archive bug when dedup state is lost | `b9956ef` |
| #213 | Research: WhatsApp delete-for-everyone (GO for a controlled test, NO-GO on code yet) | `69b3c81` |
| #214 | App Doctor: `archives.size` (allocated > 5 GiB) and `disk.free` (warn < 15 GB, fail < 5 GB) | `1352a92` |
| #215 | #189: `archive_max_bytes` (5 GiB) + `archive_max_age_days` (30) caps; review fixed 3 proven defects | `df317b8` |
| #212 | #190: measure reclaimed space with `df`, not `du` | `98bb1ec` |

- **Open:** #210 legal & ethics doc (#22). Merged main in, corrected the "no outbound data" claim (the optional webhook sends recovery JSON). `ethics-review-required`: needs a second human reviewer before merge.
- **Item 29 root cause (rowid 440485):** not a checkpoint. The message was ~5.8K chars, so its record spilled onto SQLite overflow pages, and `wal_extract.py` stops at the local payload (`overflow_hits`, ~L156–198). `recover.sh:588` then defaults the label to `wal_checkpointed`. The archived WAL + both wal-history snapshots still hold the frames, so a chain-following fix should recover it retroactively. Next work: progress items 51–53.
- **Repo:** delete-branch-on-merge turned on 2026-12-10.
- **CI note:** macOS jobs (bats, gui) were cancelled several times after ~20 min with no steps run (runner never assigned). Reruns passed; local gates were also green.
- **Disk:** a read-only sweep found 72 GB of stale Chrome `code_sign_clone.*` dirs under `/private/var/folders/…/X/`. Left in place by the user's choice.
- **Installed daemon is still 0.6.3 (a2b323b):** the #211/#215 changes are not installed. Reinstall needs the Full Disk Access re-toggle.

## Status 2026-12-09 — verified end to end, v0.6.3

**Verified on the user's machine (2026-12-09):**
- Full Disk Access re-granted; clean daemon restart at 17:11:41Z with 0 permission errors; wal-history capturing.
- Menu-bar app replaced with a build of `1bd1680` (`0.6.3-dev.1bd1680`); the v0.5.0 app was moved to the session scratchpad, not deleted.
- Real unsend test: rowid 441588 arrived 03:01:29Z, detected 03:01:58Z, recovery finished 03:02:00Z, `recovered=true`, exactly **1** archive. The archive still held a 1.1 GB `chat.db` clone (only failed archives were slimmed); compacted by hand over the socket (1,137,410,787 bytes logical; recovered text kept in recovery.json/report.txt).
- #174 (log redaction) and #127 (actionlint) were already closed; the live log has 0 cleartext handles since the 03:57 install.

**Merged 2026-12-09:** #206 stop mirroring every log line into the unrotated `watcher.err.log` (`d2f77e1`), #207 auto-compact archives after a successful recovery, setting `auto_compact_recovered` (`bca6f41`), #208 daemon version 0.6.3 (`501772c`). Combined daemon suite on main: 227 tests, 0 failures.

**Repo hygiene:** deleted local `reconcile/20261205-uncommitted` (junk fixture churn; PR #196 closed; recoverable at `refs/pull/196/head`). Archived 5 merged remote branches as `archive/2026-12-09/*` tags, then deleted them. `fix/imu-a-daemon`, `fix/imu-b-gui-compact`, `fix/imu-f-recover-diag`, `fix/imu-g-wal-extract` were removed outside this session; their tips remain at `refs/pull/{200,201,203,204}/head`.

**Gotcha:** comparing `date/1e9+978307200 > strftime('%s', …)` in sqlite compares an integer to TEXT and is always false. CAST the strftime result to INTEGER.

**Next:** tag `v0.6.3` once main CI is green, publish the draft release, then `make daemon-install` + reinstall the app from the release and re-toggle Full Disk Access. Free disk was 9.7 GB on 2026-12-09, below the 15 GB worker threshold.

## Status 2026-12-08 — failed-unsend archive bloat

**Trigger:** History showed 6 "text not recoverable" rows totalling 6.76 GB; the Mac had 835 MB free.

**Verified on the user's machine:**
- Only 2 real unsends (rowids 440485, 440862), each archived 3× one second apart.
- Each archive held a full 1.11 GB `chat.db` clone. recover.sh exited 0 with `wal_checkpointed`, but the detector retried it as a failure (`defaultMaxAttempts = 3`). Each retry created a new timestamped archive dir.
- "Compact all" couldn't help: the socket `compact` op has no `force`, and the compactor refuses archives with no text.
- The installed `imu-watcher` was built Jul 20, older than v0.6.2.
- Done by hand (user-approved): deleted `chat.db` + `chat.db-shm` from the 6 archives. The archives dir went from 6.3 GB to 63 MB, but only ~1 GB was freed, because the copies were APFS clones. Manifests, recovery.json, reports, WAL and wal-history were kept.

**In flight (cli-subagents lanes, branches `fix/imu-*`):**
| Lane | Scope | Account |
|---|---|---|
| imu-a-daemon | no retry on clean diagnosis, one dir per event, auto-slim failed archives, low-disk guard, retention 100→25 (#189) | tyler2 |
| imu-b-gui-compact | socket `force`, Compact all for failed archives, reason text, group duplicate retries | xinfantry |
| imu-c-gui-size | allocated-size Disk stat (#190), App Doctor storage/daemon-version/free-disk checks | xinfantry |
| imu-d-docs | `docs/disk-usage.md` | tyler2 |
| imu-e-wal-investigate | read-only: why wal-history missed both events | xinfantry |

**Recovery re-run (2026-12-08, current main recover.sh on scratch copies):**
- Event 440485: GUID appears in the 17:32:40 snapshot only inside GUID index pages; the message table row (with text) is in no snapshot. Not recoverable from captured data.
- Event 440862: WAL row frame holds `U+FFFC U+FFFC` — two attachments, no text. recover.sh reported `unknown`; should be `attachment_only` (item 27).
- Side effect to avoid: running recover.sh with an empty `--work` dir quits Messages.app to snapshot. It was reopened immediately.
- Merged: #198 docs/disk-usage.md (`14f47e7`).

**Merged 2026-12-08:** #200 daemon fix (`2b91305`), #199 disk usage + App Doctor (`f6f174b`). #201 replaced by #202 (cherry-pick onto main, no force-push), merged `2cf3f72`. Wave 2 merged: #203 recover.sh diagnosis (`ae6211d`), #204 WAL extractor attributedBody + exact-length (`f0c8069`, review found and fixed thread-reply and tapback false positives). #202 x #203 broke the GUI build on main (non-exhaustive switch); fixed by #205 (`9a0a2c0`).
**Reinstalled daemon from `f0c8069` at 03:57** — Full Disk Access must be re-toggled again. Menu-bar app in /Applications is still v0.5.0 (Jul 20) and lacks #199/#202.
**Open follow-up:** item 29 — why the 17:32 message's table row was absent from the snapshot taken 1 s after arrival.
**Installed:** `make daemon-install` from `f6f174b`. imu-watcher 0.6.2, built 02:39. Full Disk Access re-toggled; 09:43 UTC restart shows no authorization errors and a fresh wal-history snapshot.

**After merge:** run `make daemon-install`, re-toggle Full Disk Access for `imu-watcher`, then unsend a test message and expect exactly 1 small archive. Dashboard source: `docs/dashboard/index.html`. Machine-readable state: `progress.json`.

## Status 2026-12-03

Refresh; the 2026-08-04 state below is kept as written and is partly stale. Source: README, git log and `gh` lists on `origin/main`.

**Since 2026-08-04:**
- Daemon releases after v0.5.0: `imuDaemonVersion` bumped to 0.6.0 (#178), 0.6.1 (#181) and 0.6.2 (#183). Included: contact names resolved from the address book (#180), contact names made unloggable by type (#182), handle redaction and a size-bounded log (#176), log permission tightening (#177), a single "recovered readable text" predicate (#173), the WAL rolling-buffer fix (#171), and no full-history excavation on first run (#170).
- Signing docs and fixes: paid-requirement and local signing notes (#184), entitlements plist made parseable by codesign (#186).
- #168 (actionlint + zizmor workflow gates) is merged, so the "Current next action" below (M1, #127) is done. Inferred: pick the next item from `docs/PROGRESS.md`.
- Minor: #187 ruff PATH note, #188 gitignore `artifacts/evidence.log`, #194 (2026-11-03) chapter headers and reading paths in README.

**Open PRs:** none.

**Open issues (9):** #192 WhatsApp "Delete for everyone" WAL research; #190 `du` overstates reclaimable space for clonefile'd archives; #189 archive pruning is count-only (no byte/age cap); #88 phase 4 restore-mode research and ethics gate; #26 roadmap; #25 per-archive encryption; #22 legal and ethics statement; #16 experimental Restore mode; #15 safe writes to live `chat.db`.

**Still applies:** the "Do not do these without a human" list below (ethics-review-required items #22, #16, #15, #88).

**Next steps (inferred):** #189 archive pruning cap is a concrete daemon fix; #25 encryption and #192 research are the larger features.

---

## Resume in one command

```bash
/project-completion-loop resume
```

It rebuilds the live dashboard from git, GitHub, the test runners, and the installed
daemon. No prior transcript needed.

## Restart the dashboard

```bash
node scripts/progress-server.mjs    # prints its URL; last run http://127.0.0.1:8766/
```

`artifacts/progress/progress.json` and `events.jsonl` are gitignored runtime state. If
they are missing, the viewer falls back to `progress.seed.json` and badges itself
"seed / template" — that is the signal to run `resume`.

## Current next action

v0.6.4 is out and installed. Optionally re-run `recover.sh` on archive `2026-12-07T003325Z-440485` with the installed build so History shows the recovered text. #210 waits for a second human reviewer.

## Do not do these without a human

1. Merge anything labelled `ethics-review-required` (#22, #16, #15, #88) — needs a second
   human reviewer.
2. Unflag Restore mode (#16) — needs a consent-flow UI decision; breaks the Notify-only
   invariant in `SECURITY.md`.
3. Cut or publish a release tag.
4. Write to `~/Library/Messages/chat.db`. The shipped behavior is read-only, enforced by
   `tests/bats/60-guardrail-no-chatdb-writes.bats`.
