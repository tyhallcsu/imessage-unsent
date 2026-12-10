"""Tests for `scripts/lib/wal_extract.py` — the WAL byte-forensics core.

These exercise the GUID-adjacent text scan against fully synthetic byte
buffers (no real SQLite WAL, no real message content). The layout mirrors the
real one documented in docs/recovery-vectors.md § Vector 4:

    [pad] [36-byte GUID] [record-header control bytes] [inline UTF-8 text]
    [\\x04\\x0bstreamtyped = next column's marker] [pad]

The focus is the long-message window regression (#110): the original 512-byte
scan window silently dropped any message whose terminator landed further out.
"""
from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

GUID = "00000000-0000-0000-0000-0000000000AA"  # 36 bytes, synthetic
# One control byte stands in for the SQLite record header between the GUID and
# the inline text; extract_candidates strips leading control bytes.
HEADER = b"\x06"


def _load_module(repo_root: Path):
    script = repo_root / "scripts" / "lib" / "wal_extract.py"
    spec = importlib.util.spec_from_file_location("imu_wal_extract", script)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules["imu_wal_extract"] = module
    spec.loader.exec_module(module)
    return module


def _record(mod, text: str, *, pad_before: bytes = b"\x00\x10", pad_after: bytes = b"\xff\xff") -> bytes:
    return pad_before + GUID.encode("ascii") + HEADER + text.encode("utf-8") + mod.TYPEDSTREAM_MARKER + pad_after


def _write(tmp_path: Path, data: bytes) -> Path:
    wal = tmp_path / "chat.db-wal"
    wal.write_bytes(data)
    return wal


def test_short_message_recovered(repo_root, tmp_path):
    mod = _load_module(repo_root)
    wal = _write(tmp_path, _record(mod, "hello world"))
    results = mod.extract_candidates(wal, GUID)
    assert [text for _, text in results] == ["hello world"]


def test_message_near_old_boundary_recovered(repo_root, tmp_path):
    """~480 chars — around where record overhead pushed the terminator past 512."""
    mod = _load_module(repo_root)
    text = "N" * 480
    wal = _write(tmp_path, _record(mod, text))
    results = mod.extract_candidates(wal, GUID)
    assert [t for _, t in results] == [text]


def test_long_message_beyond_old_window_recovered(repo_root, tmp_path):
    """The core #110 regression: 600 chars was dropped by the 512 window."""
    mod = _load_module(repo_root)
    text = "B" * 600
    wal = _write(tmp_path, _record(mod, text))

    # Old behavior (explicit 512 window): terminator beyond window -> dropped.
    old = mod.extract_candidates(wal, GUID, window=512, warn=False)
    assert old == []

    # New default window recovers the full message.
    new = mod.extract_candidates(wal, GUID)
    assert [t for _, t in new] == [text]
    assert len(new[0][1]) == 600


def test_marker_beyond_window_is_reported_not_silent(repo_root, tmp_path, capsys):
    mod = _load_module(repo_root)
    text = "C" * 300
    wal = _write(tmp_path, _record(mod, text))
    # Window too small for this message's terminator.
    results = mod.extract_candidates(wal, GUID, window=100)
    assert results == []
    err = capsys.readouterr().err
    assert "scan window" in err and "truncated" in err


def test_binary_after_guid_is_not_a_false_positive(repo_root, tmp_path, capsys):
    """A GUID hit followed by binary (no marker) must not extract text, and must
    not be misreported as a truncated long message."""
    mod = _load_module(repo_root)
    binary_tail = bytes(range(256)) * 40  # 10 KB of non-text bytes, no marker
    wal = _write(tmp_path, b"\x00" + GUID.encode("ascii") + binary_tail)
    results = mod.extract_candidates(wal, GUID)
    assert results == []
    assert "truncated" not in capsys.readouterr().err


def test_empty_text_between_guid_and_marker_skipped(repo_root, tmp_path):
    mod = _load_module(repo_root)
    wal = _write(tmp_path, b"\x00" + GUID.encode("ascii") + mod.TYPEDSTREAM_MARKER + b"\xff")
    assert mod.extract_candidates(wal, GUID) == []


def test_duplicate_frames_deduplicated(repo_root, tmp_path):
    mod = _load_module(repo_root)
    # Same GUID + text appearing in two WAL frames collapses to one candidate.
    data = _record(mod, "unsent secret") + b"\x00" * 8 + _record(mod, "unsent secret")
    results = mod.extract_candidates(_write(tmp_path, data), GUID)
    assert [t for _, t in results] == ["unsent secret"]


def test_utf8_multibyte_recovered(repo_root, tmp_path):
    mod = _load_module(repo_root)
    text = "café ☃ 日本語 " * 20  # multibyte, > 100 bytes
    wal = _write(tmp_path, _record(mod, text))
    results = mod.extract_candidates(wal, GUID)
    assert [t for _, t in results] == [text]


def test_no_guid_hit_returns_empty(repo_root, tmp_path):
    mod = _load_module(repo_root)
    wal = _write(tmp_path, b"nothing to see here" * 100)
    assert mod.extract_candidates(wal, GUID) == []


def test_cli_json_path_with_window(repo_root, tmp_path):
    import json
    import subprocess

    mod = _load_module(repo_root)
    text = "D" * 600
    wal = _write(tmp_path, _record(mod, text))
    result = subprocess.run(
        [
            sys.executable,
            str(repo_root / "scripts" / "lib" / "wal_extract.py"),
            "--json",
            str(wal),
            GUID,
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    payload = json.loads(result.stdout)
    assert len(payload) == 1
    assert payload[0]["length"] == 600
    assert payload[0]["text"] == text


def test_cli_rejects_nonpositive_window(repo_root, tmp_path):
    import subprocess

    wal = _write(tmp_path, b"x")
    result = subprocess.run(
        [
            sys.executable,
            str(repo_root / "scripts" / "lib" / "wal_extract.py"),
            "--window",
            "0",
            str(wal),
            GUID,
        ],
        capture_output=True,
        text=True,
    )
    assert result.returncode != 0
    assert "--window" in result.stderr


def test_distinct_texts_sharing_120_char_prefix_both_survive(repo_root, tmp_path):
    """F-L8 regression (#150): dedup must key on the FULL text — two page
    versions of a long message can differ only after char 120."""
    mod = _load_module(repo_root)
    prefix = "A" * 120
    wal = _write(
        tmp_path,
        _record(mod, prefix + "tail-one") + _record(mod, prefix + "tail-two"),
    )
    results = mod.extract_candidates(wal, GUID)
    assert sorted(text for _, text in results) == [prefix + "tail-one", prefix + "tail-two"]


def test_true_duplicates_still_deduped(repo_root, tmp_path):
    mod = _load_module(repo_root)
    wal = _write(tmp_path, _record(mod, "same text") + _record(mod, "same text"))
    results = mod.extract_candidates(wal, GUID)
    assert [text for _, text in results] == ["same text"]


def test_tsv_output_escapes_newlines_into_one_row(repo_root, tmp_path, capsys, monkeypatch):
    """F-L6 regression (#150): a newline-bearing message must stay one TSV row."""
    mod = _load_module(repo_root)
    wal = _write(tmp_path, _record(mod, "line1\nline2\tend"))
    monkeypatch.setattr(sys, "argv", ["wal_extract.py", str(wal), GUID])
    rc = mod.main()
    assert rc == 0
    out_lines = [line for line in capsys.readouterr().out.splitlines() if line]
    assert len(out_lines) == 1
    offset, length, text = out_lines[0].split("\t")
    assert int(length) == len("line1\nline2\tend")
    assert text == "line1\\nline2\\tend"


def test_eof_window_hit_warns_instead_of_silent_drop(repo_root, tmp_path, capsys):
    """R-13 (#150): text running to end-of-file (torn final frame) must be
    reported on stderr, not silently dropped."""
    mod = _load_module(repo_root)
    # No marker, no pad after: the text ends exactly at EOF, inside the window.
    data = b"\x00\x10" + GUID.encode("ascii") + HEADER + b"cut off mid-fra"
    wal = _write(tmp_path, data)
    results = mod.extract_candidates(wal, GUID, warn=True)
    assert results == []
    assert "torn final WAL frame" in capsys.readouterr().err


# --- Real SQLite WAL frames ----------------------------------------------------
#
# The tests above use hand-built byte buffers. These build a genuine WAL-mode
# database whose `message` table mirrors the real chat.db column order —
# guid, text, replace, service_center, handle_id, subject, country,
# attributedBody, ... — so the integer columns between `text` and
# `attributedBody` are present exactly as on disk. All text is synthetic.

REAL_MESSAGE_SCHEMA = """
CREATE TABLE message (
  ROWID INTEGER PRIMARY KEY AUTOINCREMENT,
  guid TEXT UNIQUE NOT NULL,
  text TEXT,
  replace INTEGER DEFAULT 0,
  service_center TEXT,
  handle_id INTEGER DEFAULT 0,
  subject TEXT,
  country TEXT,
  attributedBody BLOB,
  version INTEGER DEFAULT 0,
  type INTEGER DEFAULT 0,
  service TEXT,
  account TEXT,
  account_guid TEXT,
  error INTEGER DEFAULT 0,
  date INTEGER,
  date_read INTEGER,
  date_delivered INTEGER,
  is_delivered INTEGER DEFAULT 0,
  is_finished INTEGER DEFAULT 0,
  is_emote INTEGER DEFAULT 0,
  is_from_me INTEGER DEFAULT 0,
  is_empty INTEGER DEFAULT 0,
  date_edited INTEGER DEFAULT 0,
  date_retracted INTEGER DEFAULT 0,
  message_summary_info BLOB
);
"""


def _attributed_body(text: str) -> bytes:
    """Minimal NSAttributedString typedstream, as in tests/fixtures/build-fixture.sh,
    but with the multi-byte length prefix long messages use."""
    raw = text.encode("utf-8")
    if len(raw) < 0x80:
        length = bytes([len(raw)])
    else:
        length = b"\x81" + len(raw).to_bytes(2, "little")
    return (
        b"\x04\x0bstreamtyped\x81\xe8\x03"
        b"\x84\x01@"
        b"\x84\x84\x84\x12NSAttributedString\x00"
        b"\x84\x84\x08NSObject\x00\x85"
        b"\x92\x84\x84\x84\x08NSString\x01"
        b"\x94\x84\x01\x2b" + length + raw + b"\x86"
        b"\x84\x02iI\x01" + length + b"\x86\x86"
    )


def _guid(n: int) -> str:
    return f"00000000-0000-0000-0000-{n:012X}"


# (guid, text column, handle_id, attributedBody text, expected candidates)
LONG_TEXT = ("synthetic message 4 is long. " * 45).strip()
EMOJI_TEXT = "synthetic message 5 — café 日本語 🎉👍🏽"
REAL_ROWS = [
    (_guid(1), None, 1, "synthetic message 1", ["synthetic message 1"]),
    (_guid(2), "synthetic message 2", 1, "synthetic message 2", ["synthetic message 2"]),
    (_guid(3), "synthetic message 3", 5, None, ["synthetic message 3"]),
    # handle_id 65 is the ASCII byte "A": a printable over-capture risk.
    (_guid(6), "synthetic message 6", 65, None, ["synthetic message 6"]),
    (_guid(4), LONG_TEXT, 7, LONG_TEXT, [LONG_TEXT]),
    (_guid(5), EMOJI_TEXT, 2, EMOJI_TEXT, [EMOJI_TEXT]),
]


def _build_real_wal(tmp_path: Path, rows):
    """Write rows into a WAL-mode db; return (open connection, WAL path).

    The connection must stay open: closing it checkpoints and deletes the WAL.
    """
    import sqlite3

    db = tmp_path / "chat.db"
    conn = sqlite3.connect(db)
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA wal_autocheckpoint=0;")
    conn.executescript(REAL_MESSAGE_SCHEMA)
    for guid, text, handle_id, body, _ in rows:
        conn.execute(
            "INSERT INTO message (guid, text, handle_id, attributedBody, service, account, date)"
            " VALUES (?, ?, ?, ?, 'iMessage', 'e:test@example.com', 797000000000000000)",
            (guid, text, handle_id, _attributed_body(body) if body is not None else None),
        )
        conn.commit()
    wal = Path(f"{db}-wal")
    assert wal.stat().st_size > 0
    return conn, wal


def test_real_wal_each_row_returns_exactly_its_own_text(repo_root, tmp_path):
    mod = _load_module(repo_root)
    conn, wal = _build_real_wal(tmp_path, REAL_ROWS)
    try:
        for guid, _text, _handle, _body, expected in REAL_ROWS:
            results = mod.extract_candidates(wal, guid)
            assert [t for _, t in results] == expected, guid
    finally:
        conn.close()


def test_real_wal_null_text_recovered_from_attributed_body(repo_root, tmp_path):
    mod = _load_module(repo_root)
    conn, wal = _build_real_wal(tmp_path, REAL_ROWS[:1])
    try:
        results = mod.extract_candidates(wal, _guid(1))
    finally:
        conn.close()
    assert len(results) == 1
    assert results[0].text == "synthetic message 1"
    assert results[0].text_source == "attributedBody"


def test_real_wal_inline_text_tagged_as_text(repo_root, tmp_path):
    mod = _load_module(repo_root)
    conn, wal = _build_real_wal(tmp_path, REAL_ROWS[2:3])
    try:
        results = mod.extract_candidates(wal, _guid(3))
    finally:
        conn.close()
    assert [(c.text, c.text_source) for c in results] == [("synthetic message 3", "text")]


def test_real_wal_inline_and_body_differ_both_emitted(repo_root, tmp_path):
    """An edited row can carry different text in the two columns; keep both,
    inline first."""
    mod = _load_module(repo_root)
    rows = [(_guid(7), "synthetic message 7 v2", 3, "synthetic message 7 v1", None)]
    conn, wal = _build_real_wal(tmp_path, rows)
    try:
        results = mod.extract_candidates(wal, _guid(7))
    finally:
        conn.close()
    assert [(c.text, c.text_source) for c in results] == [
        ("synthetic message 7 v2", "text"),
        ("synthetic message 7 v1", "attributedBody"),
    ]


def test_real_wal_overflowing_text_follows_chain_instead_of_garbage(repo_root, tmp_path, capsys):
    """A text value too big for the leaf page spills onto overflow pages; the
    extractor follows the chain instead of splicing the overflow pointer and
    foreign bytes into it (or dropping it). See test_wal_overflow.py."""
    mod = _load_module(repo_root)
    huge = "synthetic message 8 " * 400  # ~8 KB > one 4 KB page
    rows = [(_guid(8), huge, 1, None, None)]
    conn, wal = _build_real_wal(tmp_path, rows)
    try:
        results = mod.extract_candidates(wal, _guid(8))
    finally:
        conn.close()
    assert [c.text for c in results] == [huge]
    assert "overflow" not in capsys.readouterr().err


def test_real_wal_cli_json_reports_text_source(repo_root, tmp_path):
    import json
    import subprocess

    conn, wal = _build_real_wal(tmp_path, REAL_ROWS[:1])
    try:
        result = subprocess.run(
            [sys.executable, str(repo_root / "scripts" / "lib" / "wal_extract.py"), "--json", str(wal), _guid(1)],
            check=True,
            capture_output=True,
            text=True,
        )
    finally:
        conn.close()
    payload = json.loads(result.stdout)
    assert [(p["text"], p["length"], p["text_source"]) for p in payload] == [
        ("synthetic message 1", len("synthetic message 1"), "attributedBody")
    ]


# --- Heuristic (no record header) path -----------------------------------------


def test_trailing_control_byte_trimmed_not_dropped(repo_root, tmp_path):
    """Inline text followed by an integer column byte before the marker must
    yield the text, not vanish (strict decode) or keep a junk char."""
    mod = _load_module(repo_root)
    data = b"\x00\x10" + GUID.encode("ascii") + HEADER + b"synthetic message 9\x05" + mod.TYPEDSTREAM_MARKER
    results = mod.extract_candidates(_write(tmp_path, data), GUID)
    assert [t for _, t in results] == ["synthetic message 9"]


def test_trailing_invalid_utf8_keeps_valid_prefix(repo_root, tmp_path):
    mod = _load_module(repo_root)
    data = b"\x00\x10" + GUID.encode("ascii") + HEADER + b"synthetic message 10\xff\x01" + mod.TYPEDSTREAM_MARKER
    results = mod.extract_candidates(_write(tmp_path, data), GUID)
    assert [t for _, t in results] == ["synthetic message 10"]


def test_marker_then_attributed_body_decoded_on_heuristic_path(repo_root, tmp_path):
    mod = _load_module(repo_root)
    data = b"\x00\x10" + GUID.encode("ascii") + b"\x01" + _attributed_body("synthetic message 11") + b"\xff"
    results = mod.extract_candidates(_write(tmp_path, data), GUID)
    assert [(c.text, c.text_source) for c in results] == [("synthetic message 11", "attributedBody")]


def test_guid_index_entry_skipped(repo_root, tmp_path, capsys):
    """A GUID followed within a few bytes by another GUID is an index page, not
    a message row — even when a marker happens to sit inside the window."""
    mod = _load_module(repo_root)
    other = "00000000-0000-0000-0000-0000000000BB"
    data = (
        b"\x00" + GUID.encode("ascii") + b"\x05"  # rowid
        + b"\x27\x03\x55\x01" + other.encode("ascii") + b"\x06"  # next index cell
        + b"junk" + mod.TYPEDSTREAM_MARKER + b"\xff"
    )
    assert mod.extract_candidates(_write(tmp_path, data), GUID) == []
    assert capsys.readouterr().err == ""


def test_candidates_still_unpack_as_pairs(repo_root, tmp_path):
    mod = _load_module(repo_root)
    results = mod.extract_candidates(_write(tmp_path, _record(mod, "synthetic pair")), GUID)
    assert results == [(2, "synthetic pair")]
    (offset, text), = results
    assert (offset, text) == (2, "synthetic pair")
