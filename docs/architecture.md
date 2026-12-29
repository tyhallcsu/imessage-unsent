# Architecture

`imessage-unsent` recovers retracted iMessage text by snapshotting `chat.db` and forensically reading the WAL before SQLite checkpoints away the original bytes. The system is three components — a shell-based CLI, a Swift daemon, and a SwiftUI menu bar app — all of which read from the same Messages database and converge on a single on-disk archive layout.

The diagrams below render natively on GitHub. They're the ground truth for "how does a retraction become an archive on disk?". For per-vector implementation detail (what `recover.sh` actually does inside its six recovery vectors), see [`docs/recovery-vectors.md`](recovery-vectors.md).

## 1. System diagram

How the components fit together. The dashed arrows are *read-only* (especially `chat.db` — the project's Notify-only invariant means **no component ever writes to the live database**, codified by [`tests/bats/60-guardrail-no-chatdb-writes.bats`](../tests/bats/60-guardrail-no-chatdb-writes.bats) and [`RestoreModeGuard.swift`](../daemon/Sources/IMUCore/RestoreModeGuard.swift)).

```mermaid
flowchart LR
    subgraph macOS["macOS user session"]
        Messages["Messages.app"]
        ChatDB[("~/Library/Messages/<br/>chat.db + chat.db-wal + chat.db-shm")]
        Notify["Notification Center"]
        Contacts[("Contacts<br/>(CNContactStore)")]
    end

    subgraph Project["imessage-unsent"]
        CLI["scripts/recover.sh<br/>(one-shot CLI)"]
        Daemon["imu-watcher<br/>(LaunchAgent)"]
        GUI["iMessage Unsent.app<br/>(menu bar UI)"]
    end

    subgraph Storage["~/Library/Application Support/imessage-unsent/"]
        Archives[("archives/<br/>YYYY-MM-DDTHHMMSSZ-rowid/<br/>├── manifest.json<br/>├── recovery.json<br/>└── chat.db* snapshot")]
        Sock[("daemon.sock<br/>(control socket: status read-only;<br/>archive delete/compact/rerun)")]
        Cfg[("~/.config/imessage-unsent/<br/>config.toml")]
    end

    Webhook["Optional outbound<br/>webhook URL"]

    Messages -.writes.-> ChatDB
    ChatDB -.read.-> CLI
    ChatDB -.FSEvents.-> Daemon
    ChatDB -.snapshot read.-> Daemon

    CLI -->|stdout / --json| User1["operator terminal"]

    Daemon -->|writes| Archives
    Daemon -->|exposes| Sock
    GUI -->|posts| Notify
    Daemon -->|HMAC-signed POST| Webhook
    Daemon -->|reads| Cfg

    GUI -->|status / recent / delete / compact / rerun| Sock
    GUI -->|reads manifest+recovery| Archives
    GUI -->|writes config| Cfg
    GUI -->|read-only lookup| Contacts

    classDef readonly stroke-dasharray: 5 5;
    class ChatDB readonly
```

Key invariants the diagram encodes:
- **`chat.db` is read-only to every component.** The CLI, daemon, and GUI all open it `read-only` (the daemon never even opens it write-mode at the file-handle level — see [`FSWatcher.swift`](../daemon/Sources/IMUCore/FSWatcher.swift)). This is enforced by [`60-guardrail-no-chatdb-writes.bats`](../tests/bats/60-guardrail-no-chatdb-writes.bats), which sha256s the live database before and after a recovery run.
- **The control socket never writes to `chat.db`.** [`ControlServer.swift`](../daemon/Sources/IMUCore/ControlServer.swift) allows `ping`, `status`, `recent` (read-only), plus `delete`, `compact` and `rerun` — these mutate only the daemon's own archive directories (delete removes an archive; compact drops the bulky `chat.db` snapshot family from an archive, and refuses one that recovered no text unless the request carries `"force": true`; rerun re-runs `recover.sh` against one archive's saved `chat.db` clone, or in `--wal-only` mode against its `chat.db-wal` + `wal-history/` when the clone is gone, and rewrites `recovery.json`/`report.txt`/the manifest in place — never a new archive, never the live `~/Library/Messages`). A per-archive lock (`ArchiveRecoveryLocks`) keeps a rerun and a pipeline retry of the same archive from running together: a second rerun, `delete` or `compact` of a busy archive gets `"code":"busy"`, and the pipeline waits. All are validated against an anchored archive-id regex so they cannot traverse out. All other ops return `{"ok": false, "error": {"code": "read_only"}}`.
- **The GUI never talks directly to `chat.db`.** It reads archive contents from disk (the daemon already wrote them) and uses the control socket for live state. This keeps the GUI usable without Full Disk Access.

## 2. Detection data flow (one retraction → one archive)

What happens, end-to-end, when someone you're chatting with unsends a message:

```mermaid
flowchart TD
    A[Sender taps Unsend in Messages.app] --> B[Messages.app updates chat.db<br/>SQLite writes via WAL: pre-image survives until checkpoint]
    B --> C{FSEvents}
    C -->|chat.db-wal mtime change| D[FSWatcher.swift fires callback]
    D --> E[RetractionDetector.swift<br/>queries snapshot for rows where<br/>is_from_me=0 AND date_edited!=0 AND is_empty=1]
    E --> F{New retracted rows<br/>since last_seen?}
    F -- no --> Z[Update last_seen, exit]
    F -- yes --> G[ArchivePipeline.swift<br/>create archives/&lt;timestamp&gt;-&lt;rowid&gt;/]
    G --> H[Snapshot chat.db family<br/>cp -p with mtime preserved]
    H --> I[Write manifest.json<br/>handle, rowid, guid, snap_files, read_receipt]
    I --> J[Spawn scripts/recover.sh<br/>against the snapshot, --json output]
    J --> K{recover.sh exit code}
    K -- 0, text recovered --> L[Write recovery.json<br/>with text_b64 of original message]
    K -- non-zero --> M[Write recovery.json<br/>with error string]
    L --> N[Update manifest.json:<br/>recovery.recovered=true]
    M --> O[Update manifest.json:<br/>recovery.recovered=false]
    N --> P[GUI RecoveryWatcher<br/>UNUserNotificationCenter banner<br/>daemon never posts natively]
    O --> P
    P --> Q[RecoveryNotifier.swift<br/>HMAC-signed webhook POST<br/>retried 3x with backoff]
    Q --> R[ControlServer recent op<br/>now returns this entry to GUI]
```

Code references for the boxes above:
- `FSWatcher` — [`daemon/Sources/IMUCore/FSWatcher.swift`](../daemon/Sources/IMUCore/FSWatcher.swift), tested in [`FSWatcherTests.swift`](../daemon/Tests/IMUCoreTests/FSWatcherTests.swift)
- `RetractionDetector` — [`daemon/Sources/IMUCore/RetractionDetector.swift`](../daemon/Sources/IMUCore/RetractionDetector.swift), tested in [`RetractionDetectorTests.swift`](../daemon/Tests/IMUCoreTests/RetractionDetectorTests.swift)
- `ArchivePipeline` — [`daemon/Sources/IMUCore/ArchivePipeline.swift`](../daemon/Sources/IMUCore/ArchivePipeline.swift), tested in [`ArchivePipelineTests.swift`](../daemon/Tests/IMUCoreTests/ArchivePipelineTests.swift)
- `RecoveryNotifier` — [`daemon/Sources/IMUCore/RecoveryNotifier.swift`](../daemon/Sources/IMUCore/RecoveryNotifier.swift), tested in [`RecoveryNotifierTests.swift`](../daemon/Tests/IMUCoreTests/RecoveryNotifierTests.swift)
- `ControlServer` — [`daemon/Sources/IMUCore/ControlServer.swift`](../daemon/Sources/IMUCore/ControlServer.swift), tested in [`ControlServerTests.swift`](../daemon/Tests/IMUCoreTests/ControlServerTests.swift)
- End-to-end test that proves the whole loop: [`DaemonBinaryE2ETests.swift`](../daemon/Tests/IMUCoreTests/DaemonBinaryE2ETests.swift)

## 3. Sequence diagram (a retraction in real time)

The relative timing between subsystems. Times are illustrative — actual latencies depend on macOS load and disk speed; the watcher-to-detector latency is asserted under 500 ms by [`testWatcherToDetectorLatencyIsUnderFiveHundredMilliseconds`](../daemon/Tests/IMUCoreTests/RetractionDetectorTests.swift).

```mermaid
sequenceDiagram
    autonumber
    participant S as Sender (Messages.app)
    participant DB as chat.db / WAL
    participant FS as FSEvents
    participant W as FSWatcher
    participant D as RetractionDetector
    participant AP as ArchivePipeline
    participant R as recover.sh
    participant N as RecoveryNotifier
    participant G as Menu bar GUI

    Note over S,G: T+0.0s — original message arrives, daemon idle
    S->>DB: INSERT message (rowid=N, text="oops wrong chat")
    DB-->>FS: chat.db-wal grows
    FS-->>W: mtime change
    Note over W,D: Daemon archives nothing yet — message has<br/>date_edited=0, fails the retraction predicate

    Note over S,G: T+30.0s — sender taps "Unsend"
    S->>DB: UPDATE message SET date_edited=t, is_empty=1, text=NULL WHERE rowid=N<br/>(written through WAL — pre-image preserved until checkpoint)
    DB-->>FS: chat.db-wal mtime change

    FS-->>W: mtime change<br/>(T+30.05s)
    W->>D: callback(walSize)
    D->>DB: SELECT … WHERE date_edited > last_seen AND is_empty=1<br/>(reads daemon's read-only handle on chat.db)
    DB-->>D: rowid=N, handle=+1555…, guid=…
    D->>AP: handle retraction(rowid=N)

    AP->>DB: cp -p chat.db chat.db-wal chat.db-shm → archives/&lt;ts&gt;-N/<br/>(snapshot is the read-only invariant)
    AP->>AP: write manifest.json (pre-recovery)
    AP->>R: spawn recover.sh --rowid N --json (against snapshot)

    R->>R: Vector 0–4: walk the WAL bytes, decode the streamtyped<br/>NSAttributedString, extract original text
    R-->>AP: stdout JSON: {recovered: {text_b64: "…"}}

    AP->>AP: write recovery.json + update manifest.json
    AP->>N: notifyRecovery(handle, text)
    par Notification + Webhook
        N->>N: GUI RecoveryWatcher posts the banner (≤5s poll; daemon never posts)
    and
        N->>N: HMAC-signed POST to webhook (if configured)
    end

    Note over G: GUI poll interval = 2s
    G->>D: control socket: {"op":"recent","limit":5}
    D-->>G: includes the new archive entry
    G->>G: HistoryWindow row appears (T≤32s)
```

What this tells you to watch for:
- **The WAL is racing checkpoint.** Every second between T+30.0s and the snapshot at T+30.05s is a second SQLite has to checkpoint the WAL and erase the original text. This is why [`FSWatcher`](../daemon/Sources/IMUCore/FSWatcher.swift) is push-driven **with a mandatory 1 Hz polling fallback** (issue #59 / PR #60). The primary push signal is a kqueue vnode watch (`DispatchSource.makeFileSystemObjectSource`, `.write`/`.extend`/`.attrib`) on `chat.db-wal` itself, re-opened when the WAL is deleted, renamed over or recreated. FSEvents stays as a secondary signal, but it only reports a content change when the writing fd is *closed*, and Messages keeps one SQLite connection open for its lifetime. Against a synthetic long-lived writer process (50 inserts), FSEvents reported **0/50** writes whether it watched the directory or the file, with or without `kFSEventStreamCreateFlagFileEvents`, at latency 0, 0.05 or 1.0 s. It reported 50/50 only when the writer closed its connection after each insert. The vnode watch caught **50/50 at median 1 ms (p90 2, max 15)**, while the 1 Hz poll alone took a median of 498 ms (p90 924, max 999). In the open-writer unit test, write→callback went from a median of ~880 ms (vnode off: poll phase-locked) to ~55 ms (vnode on, 50 ms coalesce). Do not remove the poll fallback: it covers a WAL that does not exist yet, a failed `open(2)` and anything kqueue misses. The [`testWatcherToDetectorLatencyIsUnderFiveHundredMilliseconds`](../daemon/Tests/IMUCoreTests/RetractionDetectorTests.swift) assertion guards the latency budget.
- **The webhook is daemon-side; native banners are GUI-side** (the daemon is a non-bundled CLI and never touches `UNUserNotificationCenter` — #65/#87/#94). A slow webhook never blocks the banner because different processes own them.
- **The GUI does not push** — it polls the control socket every 2 s ([`MenuBarModel.swift`](../gui/Sources/IMUMenuBarCore/Stores/MenuBarModel.swift)). Worst-case freshness is ~2 s after the daemon writes the manifest.

## Where to go next

- The README has the [conceptual overview of why each recovery vector exists](../README.md#the-six-recovery-vectors).
- [`docs/recovery-vectors.md`](recovery-vectors.md) is the per-vector implementation reference: code paths, files read/written, failure modes.
