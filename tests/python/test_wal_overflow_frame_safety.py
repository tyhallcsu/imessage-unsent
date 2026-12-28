"""Overflow chains must only use page images from the record's own state.

`wal_extract.py` reassembles a long `message` row from its leaf cell plus a
chain of overflow pages. An unsend frees those pages and a later message can
reuse them; a WAL restart leaves an older generation's frames after newer
ones. Either way a page image from the wrong point in time can still satisfy
the chain-length check and splice another message's tail onto the real start
of this one. These tests build such WALs from synthetic lorem rows
(synthetic_overflow_wal.py) and check that wrong text is never presented as
recovered: the chain is reported `overflow_unfollowed`, or read from the
fallback database and marked low confidence.
"""

from __future__ import annotations

import importlib.util
import json
import struct
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import synthetic_overflow_wal as builder  # noqa: E402

GUID = "00000000-0000-0000-0000-0000000000F2"


def _load_module(repo_root: Path):
    script = repo_root / "scripts" / "lib" / "wal_extract.py"
    spec = importlib.util.spec_from_file_location("imu_wal_extract_frame_safety", script)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules["imu_wal_extract_frame_safety"] = module
    spec.loader.exec_module(module)
    return module


def _text_row(tmp_path: Path, chars: int = 9000):
    """A row whose whole overflow chain holds inline `text` (no body)."""
    text = builder.filler(chars, "inline")
    wal, db = builder.build(tmp_path / "w", GUID, text, None)
    return text, wal, db


def _no_foreign_text(results) -> bool:
    return all("foreign" not in candidate.text for candidate in results)


# --- P1: no frame at or before the record's commit -------------------------


def _reused_last_page(tmp_path: Path):
    """The chain's last page has no image at or before the row's commit;
    the only WAL image is a later one written when another message reused
    the page (its link is 0 too, so the chain-length check passes)."""
    text, wal, db = _text_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    data = builder.drop_page(data, chain[-1])
    data = builder.append_frame(data, chain[-1], builder.foreign_overflow_page(), commit=8)
    wal.write_bytes(data)
    return text, wal, db


def test_post_commit_reuse_is_never_spliced_in(repo_root, tmp_path):
    mod = _load_module(repo_root)
    _text, wal, _db = _reused_last_page(tmp_path)

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, stats=stats)

    assert _no_foreign_text(results)
    assert results == []
    assert stats["overflow_unfollowed"] >= 1
    assert stats["overflow_followed"] == 0


def test_post_commit_reuse_falls_back_to_db_with_low_confidence(repo_root, tmp_path):
    mod = _load_module(repo_root)
    text, wal, db = _reused_last_page(tmp_path)

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, fallback_db=db, stats=stats)

    assert [(c.text, c.confidence) for c in results] == [(text, "low")]
    assert stats["overflow_db_pages"] >= 1
    assert stats["overflow_low_confidence"] >= 1
    assert stats["overflow_unfollowed"] == 0


def test_newer_image_after_commit_does_not_shadow_committed_one(repo_root, tmp_path):
    """A pre-commit image exists AND a later reuse was appended: the
    committed image wins and the candidate keeps full confidence."""
    mod = _load_module(repo_root)
    text, wal, _db = _text_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    wal.write_bytes(builder.append_frame(data, chain[-1], builder.foreign_overflow_page(), commit=8))

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, stats=stats)

    assert [(c.text, c.confidence) for c in results] == [(text, "high")]
    assert stats["overflow_low_confidence"] == 0


# --- P2: salts and checksums ----------------------------------------------


def test_restarted_wal_never_mixes_generations(repo_root, tmp_path):
    """After a WAL restart the new generation's frames sit at the top of the
    file, before the old generation holding the row. A new-generation image
    of an overflow page is in file order "before the commit" of the old row,
    but belongs to a later database state and must not be used."""
    mod = _load_module(repo_root)
    _text, wal, _db = _text_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    data = builder.drop_page(data, chain[1])
    data = builder.restart_generation(data, [(chain[1], builder.foreign_overflow_page(), 8)])
    wal.write_bytes(data)

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, stats=stats)

    assert _no_foreign_text(results)
    assert results == []
    assert stats["overflow_unfollowed"] >= 1


def test_restarted_wal_old_generation_chain_still_recovered(repo_root, tmp_path):
    mod = _load_module(repo_root)
    text, wal, _db = _text_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    wal.write_bytes(builder.restart_generation(data, [(chain[1], builder.foreign_overflow_page(), 8)]))

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, stats=stats)

    assert [(c.text, c.confidence) for c in results] == [(text, "high")]
    assert stats["overflow_followed"] >= 1


def test_frame_with_bad_checksum_not_used(repo_root, tmp_path):
    """A garbled (torn) overflow frame fails the checksum chain: the row is
    reported unfollowed instead of returned with altered text."""
    mod = _load_module(repo_root)
    text, wal, _db = _text_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    wal.write_bytes(builder.poke_page(data, chain[1], 100, b"X", checksum=False))

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, stats=stats)

    assert results == []
    assert stats["overflow_unfollowed"] >= 1


# --- P3: content checks and confidence ------------------------------------


def test_control_characters_in_reassembled_text_rejected(repo_root, tmp_path):
    mod = _load_module(repo_root)
    _text, wal, _db = _text_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    wal.write_bytes(builder.poke_page(data, chain[1], 100, b"\x01\x02"))

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, stats=stats)

    assert results == []
    assert stats["overflow_unfollowed"] >= 1
    assert stats["overflow_followed"] == 0


def test_invalid_utf8_in_reassembled_text_not_truncated_to_prefix(repo_root, tmp_path):
    """The exact-length value is known, so invalid UTF-8 means foreign bytes;
    returning the valid prefix would present a truncated message as whole."""
    mod = _load_module(repo_root)
    _text, wal, _db = _text_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    wal.write_bytes(builder.poke_page(data, chain[1], 100, b"\xff"))

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, stats=stats)

    assert results == []
    assert stats["overflow_unfollowed"] >= 1


def test_tab_and_newline_in_reassembled_text_allowed(repo_root, tmp_path):
    mod = _load_module(repo_root)
    text, wal, _db = _text_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    wal.write_bytes(builder.poke_page(data, chain[1], 100, b"\t\n\r"))

    results = mod.extract_candidates(wal, GUID)

    assert len(results) == 1
    assert "\t\n\r" in results[0].text
    assert len(results[0].text) == len(text)


def test_wal_only_chain_is_high_confidence(repo_root, tmp_path):
    mod = _load_module(repo_root)
    text, wal, db = _text_row(tmp_path)

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, fallback_db=db, stats=stats)

    assert [(c.text, c.confidence) for c in results] == [(text, "high")]
    assert stats["overflow_low_confidence"] == 0


def test_cli_json_carries_confidence(repo_root, tmp_path):
    text, wal, db = _reused_last_page(tmp_path)
    script = repo_root / "scripts" / "lib" / "wal_extract.py"
    stats_path = tmp_path / "stats.json"

    result = subprocess.run(
        [sys.executable, str(script), "--json", "--db", str(db), "--stats-json", str(stats_path), str(wal), GUID],
        check=True, capture_output=True, text=True,
    )
    payload = json.loads(result.stdout)
    assert [(p["text"], p["confidence"]) for p in payload] == [(text, "low")]
    assert json.loads(stats_path.read_text())["overflow_low_confidence"] >= 1
    assert "low confidence" in result.stderr


def test_merge_candidates_carries_confidence(repo_root, tmp_path):
    text, wal, db = _reused_last_page(tmp_path)
    history = tmp_path / "wal-history"
    history.mkdir()

    result = subprocess.run(
        [
            sys.executable, str(repo_root / "scripts" / "lib" / "wal_merge_candidates.py"),
            "--guid", GUID, "--live", str(wal), "--history-dir", str(history), "--db", str(db),
        ],
        check=True, capture_output=True, text=True,
    )
    merged = json.loads(result.stdout)
    assert [(m["text"], m["confidence"]) for m in merged] == [(text, "low")]


def test_rechecksum_matches_sqlite(tmp_path):
    """The test builder's checksum code agrees with what SQLite wrote."""
    _text, wal, _db = _text_row(tmp_path)
    data = wal.read_bytes()
    assert builder.rechecksum(data) == data
    assert struct.unpack(">I", data[:4])[0] in (0x377F0682, 0x377F0683)


def test_merge_prefers_high_confidence_copy_of_same_text(repo_root, tmp_path):
    """The live WAL needs the fallback db (low); a history snapshot still has
    the committed page (high). The merged candidate is the high one."""
    text, wal, db = _text_row(tmp_path)
    original = wal.read_bytes()
    chain = builder.overflow_chain(original, GUID)
    reused = builder.drop_page(original, chain[-1])
    wal.write_bytes(builder.append_frame(reused, chain[-1], builder.foreign_overflow_page(), commit=8))
    history = tmp_path / "wal-history"
    history.mkdir()
    (history / "1.db-wal").write_bytes(original)

    result = subprocess.run(
        [
            sys.executable, str(repo_root / "scripts" / "lib" / "wal_merge_candidates.py"),
            "--guid", GUID, "--live", str(wal), "--history-dir", str(history), "--db", str(db),
        ],
        check=True, capture_output=True, text=True,
    )
    merged = json.loads(result.stdout)
    assert [(m["text"], m["confidence"], m["source"]) for m in merged] == [(text, "high", "1.db-wal")]
