"""Overflow-chain following in `scripts/lib/wal_extract.py` (roadmap 51/52).

A ~5.8K-character message makes a ~12 KB record: on a 4 KB page only the local
prefix stays on the leaf and the rest sits on a chain of overflow pages. These
tests build real SQLite WALs with lorem filler (synthetic_overflow_wal.py) and
check the chain is reassembled, and that a chain that can't be completed is
reported as overflow_unfollowed instead of producing text or a wrong label.
"""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import synthetic_overflow_wal as builder  # noqa: E402

GUID = "00000000-0000-0000-0000-0000000000F1"


def _load_module(repo_root: Path):
    script = repo_root / "scripts" / "lib" / "wal_extract.py"
    spec = importlib.util.spec_from_file_location("imu_wal_extract_overflow", script)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules["imu_wal_extract_overflow"] = module
    spec.loader.exec_module(module)
    return module


def _long_row(tmp_path: Path, text_chars: int = 5800, body_chars: int = 5800):
    text = builder.filler(text_chars, "inline")
    body = builder.filler(body_chars, "body")
    wal, db = builder.build(tmp_path / "w", GUID, text, body)
    return text, body, wal, db


def test_text_and_body_spanning_overflow_chain_fully_recovered(repo_root, tmp_path):
    mod = _load_module(repo_root)
    text, body, wal, _db = _long_row(tmp_path)
    chain = builder.overflow_chain(wal.read_bytes(), GUID)
    assert len(chain) >= 2

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, stats=stats)

    assert [(c.text, c.text_source) for c in results] == [
        (text, "text"),
        (body, "attributedBody"),
    ]
    assert stats["overflow_followed"] >= 1
    assert stats["overflow_unfollowed"] == 0
    assert stats["overflow_db_pages"] == 0


def test_body_only_row_on_overflow_chain_recovered(repo_root, tmp_path):
    """Modern macOS leaves `text` NULL; the whole body is attributedBody."""
    mod = _load_module(repo_root)
    body = builder.filler(9000, "body")
    wal, _db = builder.build(tmp_path / "w", GUID, None, body)
    assert len(builder.overflow_chain(wal.read_bytes(), GUID)) >= 2

    results = mod.extract_candidates(wal, GUID)

    assert [(c.text, c.text_source) for c in results] == [(body, "attributedBody")]


def test_missing_chain_page_reports_overflow_unfollowed(repo_root, tmp_path, capsys):
    mod = _load_module(repo_root)
    _text, _body, wal, _db = _long_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    wal.write_bytes(builder.drop_page(data, chain[1]))

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, stats=stats)

    assert results == []
    assert stats["overflow_unfollowed"] >= 1
    assert stats["overflow_followed"] == 0
    assert "overflow_unfollowed" in capsys.readouterr().err


def test_missing_chain_page_read_from_fallback_db(repo_root, tmp_path):
    mod = _load_module(repo_root)
    text, body, wal, db = _long_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    wal.write_bytes(builder.drop_page(data, chain[1]))

    stats: dict[str, int] = {}
    results = mod.extract_candidates(wal, GUID, fallback_db=db, stats=stats)

    assert [c.text for c in results] == [text, body]
    assert stats["overflow_db_pages"] >= 1
    assert stats["overflow_unfollowed"] == 0


def test_fallback_db_with_other_page_size_ignored(repo_root, tmp_path):
    mod = _load_module(repo_root)
    _text, _body, wal, _db = _long_row(tmp_path)
    data = wal.read_bytes()
    wal.write_bytes(builder.drop_page(data, builder.overflow_chain(data, GUID)[0]))
    other = tmp_path / "other.db"
    other.write_bytes(b"SQLite format 3\x00" + (8192).to_bytes(2, "big") + b"\x00" * (8192 * 4 - 18))

    stats: dict[str, int] = {}
    assert mod.extract_candidates(wal, GUID, fallback_db=other, stats=stats) == []
    assert stats["overflow_unfollowed"] >= 1


def test_cyclic_chain_rejected(repo_root, tmp_path):
    mod = _load_module(repo_root)
    _text, _body, wal, _db = _long_row(tmp_path, 9000, 9000)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    assert len(chain) >= 4
    # Third page links back to the first: a cycle inside the hop budget, so
    # only the seen-page guard (not the terminator check) can catch it.
    wal.write_bytes(builder.set_next(data, chain[2], chain[0]))

    stats: dict[str, int] = {}
    assert mod.extract_candidates(wal, GUID, stats=stats) == []
    assert stats["overflow_unfollowed"] >= 1


def test_self_loop_on_last_page_hits_hop_limit(repo_root, tmp_path):
    """A last page that links on (here to itself) makes the chain longer than
    the record declares; the hop limit stops it and the value is dropped."""
    mod = _load_module(repo_root)
    _text, _body, wal, _db = _long_row(tmp_path)
    data = wal.read_bytes()
    chain = builder.overflow_chain(data, GUID)
    wal.write_bytes(builder.set_next(data, chain[-1], chain[-1]))

    stats: dict[str, int] = {}
    assert mod.extract_candidates(wal, GUID, stats=stats) == []
    assert stats["overflow_unfollowed"] >= 1


def test_declared_size_over_page_cap_not_followed(repo_root, tmp_path, monkeypatch):
    mod = _load_module(repo_root)
    _text, _body, wal, _db = _long_row(tmp_path)
    monkeypatch.setattr(mod, "_MAX_OVERFLOW_PAGES", 1)

    stats: dict[str, int] = {}
    assert mod.extract_candidates(wal, GUID, stats=stats) == []
    assert stats["overflow_unfollowed"] >= 1


def test_cli_stats_json_and_db_flag(repo_root, tmp_path):
    text, body, wal, db = _long_row(tmp_path)
    data = wal.read_bytes()
    wal.write_bytes(builder.drop_page(data, builder.overflow_chain(data, GUID)[0]))
    script = repo_root / "scripts" / "lib" / "wal_extract.py"
    stats_path = tmp_path / "stats.json"

    missing = subprocess.run(
        [sys.executable, str(script), "--json", "--stats-json", str(stats_path), str(wal), GUID],
        check=True, capture_output=True, text=True,
    )
    assert json.loads(missing.stdout) == []
    assert json.loads(stats_path.read_text())["overflow_unfollowed"] >= 1

    found = subprocess.run(
        [sys.executable, str(script), "--json", "--db", str(db), "--stats-json", str(stats_path), str(wal), GUID],
        check=True, capture_output=True, text=True,
    )
    assert [p["text"] for p in json.loads(found.stdout)] == [text, body]
    assert json.loads(stats_path.read_text())["overflow_unfollowed"] == 0


def test_merge_candidates_aggregates_stats(repo_root, tmp_path):
    text, _body, wal, _db = _long_row(tmp_path)
    data = wal.read_bytes()
    history = tmp_path / "wal-history"
    history.mkdir()
    (history / "1.db-wal").write_bytes(data)
    wal.write_bytes(builder.drop_page(data, builder.overflow_chain(data, GUID)[0]))
    stats_path = tmp_path / "stats.json"

    result = subprocess.run(
        [
            sys.executable, str(repo_root / "scripts" / "lib" / "wal_merge_candidates.py"),
            "--guid", GUID, "--live", str(wal), "--history-dir", str(history),
            "--stats-json", str(stats_path),
        ],
        check=True, capture_output=True, text=True,
    )
    merged = json.loads(result.stdout)
    assert merged[0]["text"] == text and merged[0]["source"] == "1.db-wal"
    stats = json.loads(stats_path.read_text())
    assert stats["overflow_unfollowed"] >= 1
    assert stats["overflow_followed"] >= 1
