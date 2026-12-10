import json
import plistlib
import subprocess
import sys
from pathlib import Path


def _json_report_args(repo_root: Path, work: Path, failure_category: str = "") -> list[str]:
    msi = work / "msi.bin"
    ab = work / "ab.bin"
    wal_json = work / "wal-candidates.json"
    iphone_json = work / "iphone-backup.json"
    if not msi.exists():
        msi.write_bytes(b"")
    if not ab.exists():
        ab.write_bytes(b"")
    if not wal_json.exists():
        wal_json.write_text("[]")
    if not iphone_json.exists():
        iphone_json.write_text(json.dumps({"enabled": False, "hit": False, "reason": "not requested"}))

    return [
        sys.executable,
        str(repo_root / "scripts" / "lib" / "json_report.py"),
        "--ran-at", "2026-05-04T00:00:00Z",
        "--handle", "+15555550100",
        "--chat-rowid", "12",
        "--rowid", "200",
        "--guid", "00000000-0000-0000-0000-000000000001",
        "--sent-at", "2026-05-04 00:00:00",
        "--edited-at", "2026-05-04 00:00:01",
        "--msi", str(msi),
        "--ab", str(ab),
        "--wal-json", str(wal_json),
        "--iphone-json", str(iphone_json),
        "--failure-category", failure_category,
    ]


def _run_json_report(repo_root: Path, work: Path, failure_category: str = "") -> dict:
    completed = subprocess.run(
        _json_report_args(repo_root, work, failure_category=failure_category),
        check=True,
        capture_output=True,
        text=True,
    )
    return json.loads(completed.stdout)


def test_emits_explicit_failure_category(repo_root, tmp_path):
    payload = _run_json_report(repo_root, tmp_path, failure_category="unknown_handle")
    assert payload["recovered"]["text_b64"] is None
    assert payload["recovered"]["failure_category"] == "unknown_handle"


def test_defaults_to_wal_checkpointed_when_empty(repo_root, tmp_path):
    payload = _run_json_report(repo_root, tmp_path, failure_category="")
    assert payload["recovered"]["failure_category"] == "wal_checkpointed"


def test_omits_failure_category_when_text_recovered(repo_root, tmp_path):
    msi = tmp_path / "msi.bin"
    ab = tmp_path / "ab.bin"
    wal_json = tmp_path / "wal-candidates.json"
    iphone_json = tmp_path / "iphone-backup.json"
    msi.write_bytes(b"")
    ab.write_bytes(b"")
    wal_json.write_text(json.dumps([{
        "offset": 4096,
        "length": 5,
        "text": "hello",
        "text_b64": "aGVsbG8=",
    }]))
    iphone_json.write_text(json.dumps({"enabled": False, "hit": False, "reason": "not requested"}))

    completed = subprocess.run(
        _json_report_args(repo_root, tmp_path, failure_category="wal_checkpointed"),
        check=True,
        capture_output=True,
        text=True,
    )
    payload = json.loads(completed.stdout)
    assert payload["recovered"]["text_b64"] == "aGVsbG8="
    assert "failure_category" not in payload["recovered"]


def test_trims_selected_wal_text_to_msi_length(repo_root, tmp_path):
    msi = tmp_path / "msi.bin"
    wal_json = tmp_path / "wal-candidates.json"
    msi.write_bytes(plistlib.dumps({"otr": {"0": {"le": 7}}}))
    wal_json.write_text(json.dumps([{
        "offset": 512,
        "length": 8,
        "text": "SENDING<",
        "text_b64": "U0VORElORzw=",
    }]))

    payload = _run_json_report(repo_root, tmp_path, failure_category="")
    assert payload["candidate"]["msi_otr_le"] == 7
    assert payload["recovered"]["length"] == 7
    assert payload["recovered"]["trimmed_to_msi_length"] is True
    assert payload["recovered"]["text_b64"] == "U0VORElORw=="
    assert payload["vectors"]["wal"]["candidates"][0]["trimmed_to_msi_length"] is True


def test_placeholder_only_wal_hit_is_not_recovered(repo_root, tmp_path):
    wal_json = tmp_path / "wal-candidates.json"
    wal_json.write_text(json.dumps([{
        "offset": 1024,
        "length": 1,
        "text": "\uFFFC",
        "text_b64": "77+8",
    }]))

    payload = _run_json_report(repo_root, tmp_path, failure_category="")
    assert payload["vectors"]["wal"]["hit"] is True
    assert payload["vectors"]["wal"]["candidates"][0]["human_readable"] is False
    assert payload["recovered"]["text_b64"] is None
    # A U+FFFC-only body is an attachment-only message, not an unexplained miss.
    assert payload["recovered"]["failure_category"] == "attachment_only"


def test_uses_iphone_backup_when_wal_hit_is_not_human_readable(repo_root, tmp_path):
    wal_json = tmp_path / "wal-candidates.json"
    iphone_json = tmp_path / "iphone-backup.json"
    wal_json.write_text(json.dumps([{
        "offset": 1024,
        "length": 1,
        "text": "\uFFFC",
        "text_b64": "77+8",
    }]))
    iphone_json.write_text(json.dumps({
        "enabled": True,
        "hit": True,
        "reason": "matched backup",
        "text_b64": "aGVsbG8=",
        "length": 5,
    }))

    payload = _run_json_report(repo_root, tmp_path, failure_category="")
    assert payload["recovered"]["source"] == "iphone_backup"
    assert payload["recovered"]["text_b64"] == "aGVsbG8="
    assert "failure_category" not in payload["recovered"]


def test_merge_keeps_distinct_texts_sharing_prefix_across_sources(repo_root, tmp_path):
    """F-L8 in wal_merge_candidates (#150): a live-WAL candidate must not
    suppress a DIFFERENT history-buffer text sharing its 120-char prefix."""
    import importlib.util
    import json
    import subprocess
    import sys

    script = repo_root / "scripts" / "lib" / "wal_extract.py"
    spec = importlib.util.spec_from_file_location("imu_wal_extract_m", script)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["imu_wal_extract_m"] = mod
    spec.loader.exec_module(mod)

    guid = "00000000-0000-0000-0000-0000000000AA"
    prefix = "B" * 120

    def record(text: str) -> bytes:
        return b"\x00\x10" + guid.encode() + b"\x06" + text.encode() + mod.TYPEDSTREAM_MARKER + b"\xff"

    live = tmp_path / "chat.db-wal"
    live.write_bytes(record(prefix + "live-tail"))
    hist_dir = tmp_path / "wal-history"
    hist_dir.mkdir()
    (hist_dir / "2026-04-30T120000.000Z-1024.db-wal").write_bytes(record(prefix + "hist-tail"))

    merge = repo_root / "scripts" / "lib" / "wal_merge_candidates.py"
    out = subprocess.run(
        [sys.executable, str(merge), "--live", str(live), "--history-dir", str(hist_dir), "--guid", guid],
        capture_output=True,
        text=True,
        check=True,
    )
    merged = json.loads(out.stdout)
    texts = sorted(entry["text"] for entry in merged)
    assert texts == [prefix + "hist-tail", prefix + "live-tail"]


def _run_with_history(repo_root: Path, work: Path, candidates: list, history_scanned: int,
                      failure_category: str = "") -> dict:
    (work / "wal-candidates.json").write_text(json.dumps(candidates))
    args = _json_report_args(repo_root, work, failure_category=failure_category)
    args += ["--wal-history-scanned", str(history_scanned)]
    completed = subprocess.run(args, check=True, capture_output=True, text=True)
    return json.loads(completed.stdout)


def test_reports_history_scanned_count(repo_root, tmp_path):
    payload = _run_with_history(repo_root, tmp_path, [], 3)
    assert payload["vectors"]["wal"]["history_scanned"] == 3


def test_history_scanned_defaults_to_zero(repo_root, tmp_path):
    payload = _run_json_report(repo_root, tmp_path)
    assert payload["vectors"]["wal"]["history_scanned"] == 0
    assert payload["recovered"]["failure_category"] == "wal_checkpointed"


def test_wal_buffer_miss_when_history_scanned_and_nothing_found(repo_root, tmp_path):
    payload = _run_with_history(repo_root, tmp_path, [], 2, failure_category="wal_checkpointed")
    assert payload["recovered"]["failure_category"] == "wal_buffer_miss"


def test_specific_diagnosis_survives_history_scan(repo_root, tmp_path):
    payload = _run_with_history(repo_root, tmp_path, [], 2, failure_category="not_in_local_wal")
    assert payload["recovered"]["failure_category"] == "not_in_local_wal"


def test_overflow_unfollowed_survives_history_scan(repo_root, tmp_path):
    """recover.sh's overflow_unfollowed must not be refined into wal_buffer_miss."""
    payload = _run_with_history(repo_root, tmp_path, [], 2, failure_category="overflow_unfollowed")
    assert payload["recovered"]["failure_category"] == "overflow_unfollowed"
    payload = _run_with_history(repo_root, tmp_path, [], 0, failure_category="overflow_unfollowed")
    assert payload["recovered"]["failure_category"] == "overflow_unfollowed"


def test_object_replacement_only_candidates_are_attachment_only(repo_root, tmp_path):
    payload = _run_with_history(
        repo_root, tmp_path,
        [{"offset": 10, "text": "￼￼"}, {"offset": 20, "text": " ￼\n"}],
        1,
    )
    assert payload["recovered"]["text_b64"] is None
    assert payload["recovered"]["failure_category"] == "attachment_only"
    assert payload["vectors"]["wal"]["hit"] is True
    assert all(not c["human_readable"] for c in payload["vectors"]["wal"]["candidates"])
    assert all(not c["selected_for_recovery"] for c in payload["vectors"]["wal"]["candidates"])


def test_mixed_placeholder_and_junk_is_not_attachment_only(repo_root, tmp_path):
    payload = _run_with_history(
        repo_root, tmp_path, [{"offset": 10, "text": "￼"}, {"offset": 20, "text": "�"}], 0
    )
    assert payload["recovered"]["failure_category"] == "unknown"


def test_unusable_candidate_without_history_stays_unknown(repo_root, tmp_path):
    payload = _run_with_history(repo_root, tmp_path, [{"offset": 10, "text": "�"}], 0)
    assert payload["recovered"]["failure_category"] == "unknown"


def test_is_attachment_placeholder_only():
    sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts" / "lib"))
    from recovery_selection import is_attachment_placeholder_only

    assert is_attachment_placeholder_only("￼￼")
    assert is_attachment_placeholder_only("\x01￼ \n")
    assert not is_attachment_placeholder_only("")
    assert not is_attachment_placeholder_only("  ")
    assert not is_attachment_placeholder_only("￼hi")
