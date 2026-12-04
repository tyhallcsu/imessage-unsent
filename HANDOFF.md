# HANDOFF — imessage-unsent

Crash-safe state-of-record. If a session died mid-flight, start here, then **re-verify
everything** — this file is a lead, not a fact.

- **Last updated:** 2026-08-04
- **Verified position:** `main` @ `53e7462`, clean, 0 open PRs, 9 open issues
- **Status:** IN PROGRESS — v0.5.0 shipped; post-v0.5 forensics vectors landed
- **Full detail:** [`docs/PROGRESS.md`](docs/PROGRESS.md) ·
  [`docs/handoffs/IMESSAGE-UNSENT_COMPLETION_TRACKER_2026-08-04.md`](docs/handoffs/IMESSAGE-UNSENT_COMPLETION_TRACKER_2026-08-04.md)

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

**M1 — #127:** add actionlint to `.github/workflows/ci.yml`, fix what it flags, open a PR.

## Do not do these without a human

1. Merge anything labelled `ethics-review-required` (#22, #16, #15, #88) — needs a second
   human reviewer.
2. Unflag Restore mode (#16) — needs a consent-flow UI decision; breaks the Notify-only
   invariant in `SECURITY.md`.
3. Cut or publish a release tag.
4. Write to `~/Library/Messages/chat.db`. The shipped behavior is read-only, enforced by
   `tests/bats/60-guardrail-no-chatdb-writes.bats`.
