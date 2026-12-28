# PROGRESS — imessage-unsent

Durable, human-readable snapshot of where this project actually stands. The live
dashboard (`artifacts/progress/progress.json`) is gitignored and re-derivable; **this
file is the source of truth** and survives with the repo.

- **Session:** `docs-refresh-v0.6.4`
- **Last verified:** 2026-12-28, `main` @ `a689a3c`
- **Status:** MAINTENANCE — v0.6.4 shipped; remaining work is ethics-gated or blocked on decisions
- **Live dashboard:** `node scripts/progress-server.mjs` (prints its URL)
- **Exhaustive tracker:** [`docs/handoffs/IMESSAGE-UNSENT_COMPLETION_TRACKER_2026-08-04.md`](handoffs/IMESSAGE-UNSENT_COMPLETION_TRACKER_2026-08-04.md) (dated 2026-08-04; historical)

## Where it stands

Latest release is **v0.6.4** (2026-12-11): overflow-chain recovery of long messages
(#217), archive byte/age caps (#215), Doctor disk checks (#214), one archive per
recovered unsend (#211), df-not-du disk docs (#212). The daemon-death cluster (#108,
#109), actionlint in CI (#127), #172, #174 and the legal & ethics statement (#22,
`docs/legal-and-ethics.md`) are closed. Remaining open work is #25 (encryption: first
slice merged in `ef89f73`, not wired in, keychain backend undecided), the
ethics-review-required Restore research (#15, #16, #88), the #26 roadmap and #192
(WhatsApp research).

| Signal | State | Evidence |
| --- | --- | --- |
| Tests (shell + Python) | 92/92 bats, 89/89 pytest passing | `bats tests/bats`, `make python-test`, run 2026-12-28 at `a689a3c` |
| Tests (Swift) | not re-run for this docs refresh | last counted 134 daemon + 156 gui at `53e7462` (2026-08-04) |
| Local CI | all checks passed (actionlint + Swift skipped by design) | `bash scripts/ci_local.sh` (added in #223), run 2026-12-28 |
| Release | v0.6.4 latest | `gh release list` |
| Daemon / installed app | not re-checked | |

## Completed this cycle (verified)

- **#162** — Vector 8 read/delivery-receipt CLI (`scripts/read-receipts.py`), merged `5d174bc`.
  Established that `flagged_only` ("Read" with no timestamp) is **40%** of read-flagged
  outgoing messages on a real 412,924-row `chat.db` — the state Messages.app cannot express.
- **#164** — Read-receipt state recorded on retraction archives + GUI "Read before unsend"
  line, merged `fb5c5ac`. Measured first: **83/83** retracted inbound rows retain `date_read`
  after the unsend; **29** were read *before* the retraction, median gap **1.8s**.
- **#166** — Fixture SQLite version-stamp pinning + CI byte-equality guard, merged `53e7462`.
  Eliminated the dirty-tree churn that had been accidentally committed twice.
- `ruff.toml` — pinned the lint rule selection after an unpinned-ruff upgrade turned main red.
- Daemon rebuilt/reinstalled from the #164 lineage; Full Disk Access verified to have carried
  over despite the new cdhash.
- Local branch + worktree cleanup; `main` fast-forwarded to `53e7462`.

## Milestones

| ID | Issue | Title | Status |
| --- | --- | --- | --- |
| M1 | #127 | Add actionlint (+ consider zizmor) to CI | done (closed) |
| M4 | #25 | Per-archive encryption with keychain-derived key | in progress — IMU1 envelope merged, not wired in; keychain backend undecided |
| M5 | #22 | Legal & ethics statement | done (closed; `docs/legal-and-ethics.md`) |
| M6 | #15 | Research: safe writes to live `chat.db` | **blocked** — ethics review |
| M7 | #16 | Experimental Restore mode (flagged off) | **blocked** — depends on #15 |
| — | #88 | Phase 4 sprint: restore-mode research + ethics gate | **blocked** — ethics review |
| — | #192 | WhatsApp "Delete for everyone" research | open |

## Human-only gates

These are **not** agent decisions and must never be inferred as approved:

1. **Ethics-review-required issues (#16, #15, #88)** — need a second human reviewer
   before merge, per CODEOWNERS + branch protection. An agent may draft; it must not merge.
2. **Unflagging Restore mode (#16)** — requires a consent-flow UI decision and knowingly
   breaks the Notify-only invariant in `SECURITY.md`.
3. **Release tagging** — cutting or publishing a tag is Tyler's call; an agent stops at a
   green `rc-smoke`.

## Next best action

**#25 keychain backend decision** (bundle vs file-based ACL) is the gate for wiring in
encryption; it needs Tyler's call. Everything else open is ethics-gated or research.
