# Research: recovering WhatsApp (macOS) "Delete for everyone" messages

Status: **research spike, desk study + schema-only probe.** Refs [#192](https://github.com/tyhallcsu/imessage-unsent/issues/192).
Date: 2026-12-10.

This note asks one question. Can the WAL byte-forensics that recovers unsent iMessages from `chat.db-wal` ([Vector 4](../recovery-vectors.md#vector-4--chatdb-wal-byte-forensics-the-one-that-wins)) also recover a WhatsApp message that the sender revoked with "Delete for everyone", using the native macOS WhatsApp app's `ChatStorage.sqlite`?

**Short answer: plausible, unproven, and worth one controlled test.** The storage layout makes it likely: plaintext SQLite, WAL mode, and body bytes stored inline after the message ID. No public source and no local test has yet shown a pre-revoke body surviving in a WAL frame. The recommendation at the end is **GO for the controlled-revoke spike, NO-GO for writing a vector until that spike passes.**

## How this was researched

- Public sources, cited inline with URLs. Where a source could not be fetched or did not cover a point, this note says so rather than filling the gap.
- A **schema-only** probe on a second Mac (macOS 26.0.1, WhatsApp 26.45.75 Mac App Store build). The issue's own probe was on macOS 15.7.1 with WhatsApp 26.36.74. The probe:
  - copied `ChatStorage.sqlite{,-wal,-shm}` and `fts/ChatSearchV5f.sqlite` into a private `0700` scratch dir;
  - opened the copies with `sqlite3 'file:…?mode=ro'` and read only `PRAGMA`s, `.tables` and `.schema`;
  - read the 16-byte DB header and the 32-byte WAL header with `xxd`;
  - deleted the copies afterwards.
- **No message rows, names, numbers, JIDs or text were selected or printed.** Nothing from the real store is in this repo.

## 1. Where the database lives

| Path | What it is |
|---|---|
| `~/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite{,-wal,-shm}` | **Live message store** (Core Data, `ZWA*` tables). Confirmed on both probe Macs. |
| `…/group.net.whatsapp.WhatsApp.shared/fts/ChatSearchV5f.sqlite` | Full-text search index (FTS4). |
| `…/group.net.whatsapp.WhatsApp.shared/ExtChatDB/ExtChatDatabase.sqlite{,-wal,-shm}` | Secondary store. Purpose not investigated. |
| `~/Library/Group Containers/group.net.whatsapp.WhatsAppSMB.shared/` | WhatsApp Business. Same layout expected; present but not probed. |
| `~/Library/Containers/desktop.WhatsApp/`, `~/Library/Group Containers/57T9237FN3.desktop.WhatsApp/` | Legacy Electron app leftovers (per #192). Not a live store. |

The native app is sandboxed. Its code signature (read with `codesign -d --entitlements - /Applications/WhatsApp.app`) has `com.apple.security.app-sandbox = true` and one app group, `group.net.whatsapp.WhatsApp.shared`.

Public sources agree on the path:
- macfor KB, "WhatsApp Desktop — Chat Database": `~/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite`, a "standard, unencrypted SQLite database using Apple's Core Data persistence framework". <https://kb-macfor-io.pages.dev/docs/communication/whatsapp/chat-database>
- The iOS app uses the same file name and Core Data schema under `/private/var/mobile/Containers/Shared/AppGroup/<GUID>/ChatStorage.sqlite`. Andrea Fortuna, "WhatsApp forensics in 2026", 2026-07-14: <https://andreafortuna.org/2026/07/14/whatsapp-forensics-2026/>. Belkasoft, "Forensic Duel: Exploring Deleted WhatsApp Messages — iOS vs Android": <https://belkasoft.com/exploring-deleted-whatsapp-messages>. That makes iOS WhatsApp forensics the closest published prior art.

## 2. Journal mode, and how to check it

**`ChatStorage.sqlite` is in WAL mode.** Verified on both Macs. Check it on a copy only, because opening the live file can trigger a checkpoint:

```bash
SRC="$HOME/Library/Group Containers/group.net.whatsapp.WhatsApp.shared"
S="$(mktemp -d)"; chmod 700 "$S"
cp -p "$SRC"/ChatStorage.sqlite{,-wal,-shm} "$S"/
head -c 16 "$S/ChatStorage.sqlite" | xxd          # "SQLite format 3\0" => not encrypted
xxd -l 32 "$S/ChatStorage.sqlite-wal"             # WAL header: magic, version, page size, ckpt seq, salts
sqlite3 "file:$S/ChatStorage.sqlite?mode=ro" \
  'PRAGMA journal_mode;' 'PRAGMA page_size;' 'PRAGMA auto_vacuum;' '.schema ZWAMESSAGE'
rm -rf "$S"
```

Observed on the 2026-12-10 probe:

| Property | Value | Why it matters |
|---|---|---|
| `journal_mode` | `wal` | Same mechanism Vector 4 exploits. |
| `page_size` | `4096` | Same as `chat.db`. Bodies longer than about 4 KB, minus the rest of the record, spill to overflow pages. That is the same long-message limit Vector 4 has. |
| `auto_vacuum` | `2` (incremental) | Stored in the DB header, so it is a property of the file. Freed pages can be released by `incremental_vacuum`, which shrinks the freelist carving surface. |
| WAL size | 6,872,192 B = **1,668 frames** | Well past SQLite's default 1,000-page auto-checkpoint. |
| WAL header checkpoint sequence | `0` | The WAL had not been reset since it was created. |
| mtimes | main DB 4 days older than the WAL's last write | Consistent with no checkpoint for days. |
| Running processes | main app not running; only `WhatsApp.app/…/ServiceExtension.appex` was running | See note below. |
| `fts/ChatSearchV5f.sqlite` | `journal_mode = delete` | No WAL for the FTS index. |

**Reading the checkpoint behaviour.** SQLite's documented default is to checkpoint "when the WAL file reaches a threshold size of 1000 pages". It also checkpoints and deletes the WAL "when the last database connection on a database file closes", unless the process exits uncleanly or `SQLITE_FCNTL_PERSIST_WAL` is set ([sqlite.org/wal.html](https://www.sqlite.org/wal.html)). A 1,668-frame WAL with checkpoint sequence 0 that outlived the main app means at least one of these is true:
- WhatsApp raised or disabled `wal_autocheckpoint`;
- a long-lived reader blocked the reset ("If another connection has a read transaction open, then the checkpoint cannot reset the WAL file", same page);
- Core Data or the app keeps a persistent WAL.

The issue's probe saw something different on sibling stores (`Axolotl`, `Labels`, `CallHistory`, …): 0-byte `-wal` files with fresh mtimes. That points to app-driven `TRUNCATE` checkpoints on at least some stores. This probe also saw 0-byte WALs for `CallHistory` and `Labels`, alongside a large, unreset `ChatStorage` WAL.

**This is one observation per Mac, not a measured checkpoint policy.** If it holds, though, WhatsApp's WAL window is far longer than `chat.db`'s, which would favour recovery. The test plan measures it.

**Note on the running `ServiceExtension`.** A notification service extension writing into the shared group container is the usual reason a messaging app puts its store in an app group. Whether WhatsApp's extension writes `ChatStorage.sqlite`, and so receives and revokes messages while the main app is closed, is **unverified**. It matters for the race. It is test T6 below.

## 3. What changes on revoke

### Schema (observed, 2026-12-10)

```
ZWAMESSAGE ( Z_PK, Z_ENT, Z_OPT, ZCHILDMESSAGESDELIVEREDCOUNT, ZCHILDMESSAGESPLAYEDCOUNT,
  ZCHILDMESSAGESREADCOUNT, ZDATAITEMVERSION, ZDOCID, ZENCRETRYCOUNT, ZFILTEREDRECIPIENTCOUNT,
  ZFLAGS, ZGROUPEVENTTYPE, ZISFROMME, ZMESSAGEERRORSTATUS, ZMESSAGESTATUS, ZMESSAGETYPE, ZSORT,
  ZSPOTLIGHTSTATUS, ZSTARRED, ZCHATSESSION, ZGROUPMEMBER, ZLASTSESSION, ZMEDIAITEM, ZMESSAGEINFO,
  ZPARENTMESSAGE, ZMESSAGEDATE TIMESTAMP, ZSENTDATE TIMESTAMP, ZFROMJID, ZMEDIASECTIONID, ZPHASH,
  ZPUSHNAME, ZSTANZAID VARCHAR, ZTEXT VARCHAR, ZTOJID VARCHAR )
ZWAMESSAGEINFO ( Z_PK, Z_ENT, Z_OPT, ZMESSAGE INTEGER, ZRECEIPTINFO BLOB )
```

This matches the column order in #192, byte for byte, across two app versions (26.36.74 and 26.45.75). `ZSTANZAID` is immediately followed by `ZTEXT` in the record. Unlike `chat.db`, there is **no dedicated revoke column** (no `date_retracted`, `date_edited` or `is_empty` equivalent). The macfor KB lists extra columns (`ZSERVERCREATIONDATE`, `ZISFORWARDED`, `ZQUOTEDMESSAGE`, `ZMESSAGEACTIONTYPE`, …) that are **not** in either probed build. Treat third-party column lists as version-specific.

### What public sources say

- **No public source found documents the column-level change for a macOS or iOS revoke.**
- macfor's `ZMESSAGETYPE` table: 0 text, 1 image, 2 video, 3 voice, 4 contact, 5 location, 6 system, 7 link, 8 document, 10 missed call, 13 gif, 15 sticker. On 14 it says only: "Values 9, 11, 12, and 14 have been observed but are not officially documented." <https://kb-macfor-io.pages.dev/docs/communication/whatsapp/chat-database>
- macfor's deleted-messages page covers local deletion only: the row "is removed from the `ZWAMESSAGE` table". It recommends free-page carving and notes "recently deleted messages may still be in the WAL rather than in free pages". It does not mention delete-for-everyone. <https://kb-macfor-io.pages.dev/docs/communication/whatsapp/deleted-messages>
- Belkasoft tested "for Everyone" on iOS. The rows remained as "empty message bubbles", and they "found no freelist or WAL records". In unallocated space they found "a few records, though none of them held any significant information". On Android, by contrast, most deleted messages were recovered, partly from WAL, because "the WAL checkpoint … had not occurred by the time of the acquisition". <https://belkasoft.com/exploring-deleted-whatsapp-messages>

### Working hypothesis (unverified)

A revoke is an **in-place UPDATE** of the existing `ZWAMESSAGE` row, not a DELETE:
- `Z_PK` and `ZSTANZAID` are kept.
- `ZMESSAGETYPE` becomes `14`.
- `ZTEXT` becomes `NULL`.
- Possibly `ZFLAGS`, `ZMEDIAITEM` or `ZMESSAGEINFO` change too.

Evidence for it:
- Belkasoft's "empty bubbles" on iOS: the row survives.
- The aggregate counts in #192: 13 rows with `ZMESSAGETYPE = 14`, all with `ZTEXT IS NULL`.
- macfor's "14 observed but undocumented".

Candidate predicate: `ZMESSAGETYPE = 14 AND ZTEXT IS NULL`. **Test T2 has to confirm it** before any detector is written. The `chat.db` lesson applies here: `date_retracted` exists but is unused on Sequoia, and the predicate that actually works is `date_edited != 0 AND is_empty = 1`. Schema guesses go wrong.

## 4. Does the text linger in `-wal` pages?

Mechanically, it should. An UPDATE writes a new image of the whole leaf page to the WAL, and the previous image of that page survives until something overwrites it. Where the previous image lives depends on **when the message arrived relative to the last checkpoint**, and that is the main difference from iMessage:

| Case | Where the pre-revoke page image is | How to catch it |
|---|---|---|
| **A. Message arrived after the last checkpoint** (still in the WAL when revoked) | An earlier WAL frame for the same page. Same situation as Vector 4. | Byte-scan the WAL snapshot for `ZSTANZAID` followed by the body. |
| **B. Message already checkpointed into the main file** (likely for older messages; revokes are allowed for about 60 h) | The **main `ChatStorage.sqlite` file**. The post-revoke page is only in the WAL until the next checkpoint copies it over the old one. | Byte-scan a snapshot of the **main file** (raw bytes, not SQL; SQL would read the WAL version). Vector 4 only scans the WAL, so this is new. |
| **C. Revoked after the next checkpoint** | Neither. The old image is overwritten. In-page residue depends on `secure_delete` (below). | Probably lost. |
| **D. Revoke arrived before the Mac ever stored the message** | Nowhere locally. | Unrecoverable. Linked-device caveat. |

The time window matters. Apple's unsend window is 2 minutes. WhatsApp's delete-for-everyone window is "up to two days and 12 hours (60 hours in total)" (TechCrunch, 2022-08-09: <https://techcrunch.com/2022/08/09/whatsapp-extends-time-limit-to-delete-a-message-to-60-hours>). Many WhatsApp revokes will therefore be case B, not case A. Snapshotting only the WAL, as the iMessage daemon effectively does after compaction, would miss them. A WhatsApp vector must snapshot and scan the main file too.

**In-page residue (cases B and C).**
- With `secure_delete` off, an UPDATE that shrinks a cell can leave the old bytes in the page's free space.
- With `secure_delete = FAST`, SQLite zeroes deleted content on b-tree pages when that costs no extra I/O, but can leave "forensic traces on freelist pages" ([sqlite.org/pragma.html#pragma_secure_delete](https://www.sqlite.org/pragma.html#pragma_secure_delete); paraphrased from a summarised fetch, so check the exact wording there).
- The stock macOS `sqlite3` CLI on the probe Mac reports `PRAGMA secure_delete` = `2` (FAST) by default. If WhatsApp's Core Data stack links the same system SQLite with the same default, in-page residue is likely zeroed. Older page images (in WAL frames, or in the main file before checkpoint) are not, because they are whole page copies written earlier.
- **Unverified.** This would explain Belkasoft finding nothing useful in iOS unallocated space.

**Empirical status: unproven.**
- Belkasoft's iOS acquisition found no WAL records. That was a post-hoc extraction, long after deletion, not a live race.
- No one has published a live-snapshot test on macOS.
- #192 verified the inline layout on the main file: `ZTEXT` sits directly after `ZSTANZAID` for 1,029 of 1,030 text rows. It did not verify a revoke in the WAL.

**Extractor implications** (from #192, still valid):
- The next column is `ZTOJID`, not iMessage's `\x04\x0bstreamtyped` magic.
- `ZSTANZAID` is variable-length, so the 36-byte GUID arithmetic in `scripts/lib/wal_extract.py` does not carry over.
- A WhatsApp mode needs to parse the SQLite record header's serial types to bound `ZTEXT` exactly.

**FTS index.**
- `fts/ChatSearchV5f.sqlite` (observed schema):
  - `docs USING fts4(text, contact, chat, documentType, tokenize=wa_tokenizer, matchinfo=fts3)`
  - the plaintext shadow table `docs_content(docid, c0text, c1contact, c2chat, c3documentType)`
  - `metadata(docID, date, score, type)`
- SQLite's docs note that FTS shadow tables can keep forensic traces even with `secure_delete` (same pragma page).
- #192 found the shadow table's key does not join cleanly to `ZWAMESSAGE`, and that only a small share of bodies appear in it.
- It is a possible WAL-independent vector. Its coverage is unknown (test T5).

## 5. Sandbox / TCC access

- WhatsApp itself is sandboxed and entitled to `group.net.whatsapp.WhatsApp.shared` (observed in its signature).
- **macOS 15+ protects group containers.**
  - Apple: "In macOS 15 and later, app group containers offer System Integrity Protection for your app's local files even if the app doesn't have the App Sandbox capability", and "Apps not in the app group that attempt to access locations within an app group or app data container, result in a user prompt that requests their authorization." <https://developer.apple.com/documentation/xcode/accessing-app-group-containers>
  - The macOS 15 release notes, quoted in Apple Developer Forums thread 756701: consent "applies only for the duration of that app instance", and for app extensions "the system won't prompt the user for consent but will instead just deny the access." <https://developer.apple.com/forums/thread/756701>
- **Implications for `imu-watcher`** (a non-bundled LaunchAgent binary, not in WhatsApp's group):
  - It falls under this protection.
  - Whether a launchd daemon can even present the consent prompt is unknown.
  - Per-instance consent would not survive a `launchctl kickstart`.
  - Whether a Full Disk Access grant exempts it is **not stated** in either Apple source. macfor says no FDA is needed, but that is likely a pre-macOS-15 or FDA-shell observation.
  - **Test T7 must run from a process without FDA**, as #192 already flagged.
  - Every probe in this note ran from an FDA-capable shell, so it proves nothing about access.
- **Copying is mandatory.** Reading the live file through SQLite can take locks and trigger checkpoints. Use the same snapshot-then-`mode=ro` discipline as Vector 0. Never write into the container (see §8).

## 6. Encryption at rest

- **Not encrypted.** Verified on both Macs: the first 16 bytes are `SQLite format 3\0`, and stock `sqlite3` opens the file.
- WhatsApp's end-to-end encryption protects transport. Delivered messages sit in plaintext at rest, the same as `chat.db`.
- FileVault applies at volume level, as it does for `chat.db`.
- Public corroboration:
  - macfor (above): "unencrypted".
  - The Mysk researchers, 2026-05-24, reported by Cyber Security News on 2026-05-25: "On iOS and macOS, WhatsApp stores chat databases unencrypted in an app group container accessible to apps from the same developer." <https://cybersecuritynews.com/whatsapp-chat-stored-unencrypted-macos-and-ios/>
  - That article names `Axolotl.sqlite` as the chat file. On both probe Macs the message table is in `ChatStorage.sqlite`; `Axolotl.sqlite` is a separate store.
  - One contrary claim: Fortuna's FAQ says the on-device database is "encrypted with a key that must be extracted from the device itself". It doesn't match what either probe observed for macOS.
  - On Android, Rzayeva et al. found "a lack of database encryption in the app-specific internal storage". "Analysis of WhatsApp data-at-rest security and encryption usage", CEUR-WS Vol-4223: <https://ceur-ws.org/Vol-4223/paper1.pdf>
- A 32-byte `enc-key.dat` exists in the container (per #192). Its purpose is unknown, and it does not encrypt `ChatStorage.sqlite`.

## 7. Ethics and legal parallels

The posture should be identical to the iMessage tool ([SECURITY.md](../../SECURITY.md); [README § Privacy and legal](../../README.md#privacy-and-legal)):

- **Own device, own account, messages sent to you.** The recipient already received and stored the text. The tool reads the recipient's own local copy. Reading someone else's Mac or store without consent is out of scope. It may violate the CFAA (<https://www.law.cornell.edu/uscode/text/18/1030>), the ECPA/Wiretap Act (<https://www.law.cornell.edu/uscode/text/18/2511>) and state law, as the README already says for `chat.db`.
- **Notify-only, never write.** Nothing may write to WhatsApp's container. A WhatsApp "Restore" would also round-trip through Meta's multi-device sync to the user's other linked devices. That is worse than the iCloud concern the README raises for `chat.db`. Do not build it.

What differs from iMessage:
- **The sender's expectation is stronger.** A 60-hour window and a visible "This message was deleted" tombstone are a deliberate retraction feature. Recovering a revoked message overrides an explicit choice by the other party more directly than catching a 2-minute "undo send". Group chats widen that to many senders.
- **Meta's Terms of Service.** Not reviewed for this note. Reading one's own local files differs from reverse-engineering the service. A human should still read <https://www.whatsapp.com/legal/terms-of-service> before a vector ships.
- **Third-party exposure.** Group-chat archives would hold other members' revoked text. The archive-retention and log-redaction work (#174, #25) becomes more important.
- **Recommendation:** label any implementation issue or PR `ethics-review-required` (AGENTS.md rule 5). Have `SECURITY.md`'s out-of-scope list name WhatsApp explicitly when a vector lands, as #192 already proposes.

## 8. Recommendation

**GO for the controlled-revoke spike (§9). NO-GO on any code until T1–T3 pass.**

Reasons to expect success:
- Plaintext store.
- WAL mode.
- Body inline after a stable ID.
- Apparently lazy checkpointing (a 1,668-frame, never-reset WAL).
- A revoke that is probably an in-place UPDATE, so a pre-image exists somewhere until the next checkpoint.

Reasons for caution:
- Zero empirical confirmation.
- Belkasoft's iOS null result.
- A probably different, unmeasured checkpoint policy.
- Case B (pre-image in the main file) needs a new main-file scan path.
- The linked-device race (case D).
- Unresolved macOS 15+ group-container access for a launchd binary.

If the spike is negative, close #192 with the measurements. That is a valid outcome, per the issue.

If positive, the build order from #192 stands:
1. CLI (`--source whatsapp`) with a synthetic fixture and a sha256 guardrail test.
2. Daemon: a second `FSWatcher` + `WALSnapshotter` that **also snapshots the main file**, plus a WhatsApp `RetractionDetector` that uses Core Data seconds-since-2001 timestamps.
3. GUI source badge and an App Doctor permission row.

## 9. Test plan

Setup:
- Two **test** WhatsApp accounts. Account S (sender) on a phone. Account R (recipient) on a phone, with the Mac app linked as a companion device.
- Every test message is a unique **canary** such as `IMUCANARY-<16 random hex>`.
- Every check below searches snapshots **only for canary bytes** (`grep -c -a` / `LC_ALL=C grep -boa`). Nothing reads or prints other rows.
- Snapshots go to a `0700` scratch dir outside the repo and are deleted after the run.
- No output with JIDs or names goes into the repo or an issue. Report counts, offsets and integers only.

Snapshot helper, polled at 1 Hz like the daemon's fallback:

```bash
SRC="$HOME/Library/Group Containers/group.net.whatsapp.WhatsApp.shared"
snap() { d="$SCRATCH/$(date +%s)"; mkdir -p "$d"; cp -p "$SRC"/ChatStorage.sqlite{,-wal,-shm} "$d"/;
         xxd -s 12 -l 12 "$d/ChatStorage.sqlite-wal"; }   # checkpoint seq + salts: a change = WAL reset
```

| # | Test | Pass criterion |
|---|---|---|
| T1 | **Case A.** S sends a canary. Snapshot. S revokes within about 10 s. Snapshot every 1 s for 5 min. | Canary bytes are in a post-revoke WAL snapshot, directly after the row's `ZSTANZAID`, while the live row reads as revoked. |
| T2 | **Predicate.** In the pre-revoke snapshot, find the `Z_PK` of the canary row (the only row matching the canary). In the post-revoke snapshot, print **only** the integer columns and NULL-ness for that `Z_PK`: `ZMESSAGETYPE`, `ZFLAGS`, `ZMEDIAITEM`, `ZMESSAGEINFO`, `ZTEXT IS NULL`. Repeat for inbound, outbound, 1:1 and group. | A stable, documented diff. Confirm or refute `ZMESSAGETYPE = 14 AND ZTEXT IS NULL`. Check whether the row is updated (same `Z_PK`) or replaced. |
| T3 | **Race / checkpoint policy.** During T1, plus 1 h of normal use: log WAL size, checkpoint sequence and salts every 1 s; log the main file's mtime; note app quit/launch and Mac sleep/wake. | Measured survival time of the pre-revoke frame. Identify checkpoint triggers (size? app quit? `TRUNCATE`?). |
| T4 | **Case B.** Send a canary. Force a checkpoint by quitting and relaunching the app, until the WAL header salt changes and the canary is gone from the WAL. Then revoke and snapshot at 1 Hz. | Canary bytes found in the **main-file** snapshot after the revoke, and for how long. |
| T5 | **FTS.** After T1 and T4, `grep -c -a` the canary in `fts/ChatSearchV5f.sqlite` copies, before and after the revoke. | Does the shadow table keep the revoked text? Does it get deleted? |
| T6 | **Linked-device race.** (a) Mac app quit, Mac awake: send, then revoke within 5 s. (b) Same with the Mac asleep. (c) Same with the app running. Check whether the `ServiceExtension` writes `ChatStorage` while the main app is closed (WAL mtime/size changes). | Which states write the body locally at all. Documents case D. |
| T7 | **TCC.** From a Terminal or binary **without** FDA, on macOS 15+: `cp` the store. Then from a launchd agent without FDA, then with FDA. | Whether a prompt appears, whether access is denied, and which grant the daemon needs. Becomes an App Doctor check. |
| T8 | **Long message.** Canary padded to more than 4,000 bytes. | Confirms the overflow-page limit (body split across pages). |
| T9 | **Guardrail.** sha256 of `ChatStorage.sqlite{,-wal,-shm}` before and after every probe run, with the app quit. | Hashes are unchanged, so the probes are read-only. |

Write the results into `docs/recovery-vectors.md` as a WhatsApp section with a failure-mode row per case (A–D), as #192 asks. Note them on #192 itself. A negative result closes the issue; a positive one opens the CLI-vector PR.

## Sources

- #192, the issue body: probe data from macOS 15.7.1 / WhatsApp 26.36.74. <https://github.com/tyhallcsu/imessage-unsent/issues/192>
- macfor KB, WhatsApp Desktop chat database: <https://kb-macfor-io.pages.dev/docs/communication/whatsapp/chat-database>
- macfor KB, WhatsApp Desktop deleted-message recovery: <https://kb-macfor-io.pages.dev/docs/communication/whatsapp/deleted-messages>
- Belkasoft, "Forensic Duel: Exploring Deleted WhatsApp Messages — iOS vs Android" (undated): <https://belkasoft.com/exploring-deleted-whatsapp-messages>
- Andrea Fortuna, "WhatsApp forensics in 2026", 2026-07-14: <https://andreafortuna.org/2026/07/14/whatsapp-forensics-2026/>
- Cyber Security News, "WhatsApp Chat Histories Stored Unencrypted on macOS and iOS", 2026-05-25 (citing Mysk): <https://cybersecuritynews.com/whatsapp-chat-stored-unencrypted-macos-and-ios/>
- L. Rzayeva, A. Imanberdi, Y. Yermekov, "Analysis of WhatsApp data-at-rest security and encryption usage", CEUR-WS Vol-4223: <https://ceur-ws.org/Vol-4223/paper1.pdf>
- TechCrunch, "WhatsApp extends time limit to delete a message to 60 hours", 2022-08-09: <https://techcrunch.com/2022/08/09/whatsapp-extends-time-limit-to-delete-a-message-to-60-hours>
- SQLite, Write-Ahead Logging: <https://www.sqlite.org/wal.html>
- SQLite, `PRAGMA secure_delete`: <https://www.sqlite.org/pragma.html#pragma_secure_delete>
- Apple, "Accessing app group containers in your existing macOS app": <https://developer.apple.com/documentation/xcode/accessing-app-group-containers>
- Apple Developer Forums 756701, "SIP & app group containers on macOS Sequoia 15": <https://developer.apple.com/forums/thread/756701>
- U.S. Code, 18 U.S.C. § 1030 (CFAA): <https://www.law.cornell.edu/uscode/text/18/1030>; 18 U.S.C. § 2511 (Wiretap Act): <https://www.law.cornell.edu/uscode/text/18/2511>
- WhatsApp Terms of Service (not reviewed for this note): <https://www.whatsapp.com/legal/terms-of-service>

Not reachable when this was written, so not relied on:
- ForensicFocus, "WhatsApp: discovering timestamps of deleted messages" (HTTP 403)
- TechRepublic's coverage of the Mysk report (HTTP 403)
- the CORE-hosted thesis at <https://core.ac.uk/download/492906451.pdf> (HTTP 403)
- the WhatsApp Help Center (JavaScript-only)
