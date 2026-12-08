"""Review proof (PR #204, round 2): a tapback/reaction row stores the target's
GUID inside `associated_message_guid` as "p:0/<GUID>", so the GUID is not at a
column start and the record-header path cannot locate it. The heuristic path
then scans forward to the next `streamtyped` marker in the page -- which is the
attributedBody of a DIFFERENT, physically adjacent message row -- and emits that
message's body as a recovered candidate for the target.

Formerly (round 1): a threaded reply row stores the target message's
GUID in `thread_originator_guid`, which in the real chat.db column order is
followed by `thread_originator_part` (TEXT, e.g. "0:0:18"). The record-header
path treats any TEXT(36)-then-TEXT/NULL pair as a message row, so the reply's
part-range string is emitted as recovered text for the unsent message.

All data is synthetic.
"""
from __future__ import annotations

import importlib.util
import sqlite3
import sys
from pathlib import Path

# Real Sequoia `message` column order up to date_edited (ROWID first).
_COLS = (
    "guid,text,replace,service_center,handle_id,subject,country,attributedBody,version,type,"
    "service,account,account_guid,error,date,date_read,date_delivered,is_delivered,is_finished,"
    "is_emote,is_from_me,is_empty,is_delayed,is_auto_reply,is_prepared,is_read,is_system_message,"
    "is_sent,has_dd_results,is_service_message,is_forward,was_downgraded,is_archive,"
    "cache_has_attachments,cache_roomnames,was_data_detected,was_deduplicated,is_audio_message,"
    "is_played,date_played,item_type,other_handle,group_title,group_action_type,share_status,"
    "share_direction,is_expirable,expire_state,message_action_type,message_source,"
    "associated_message_guid,associated_message_type,balloon_bundle_id,payload_data,"
    "expressive_send_style_id,associated_message_range_location,associated_message_range_length,"
    "time_expressive_send_played,message_summary_info,ck_sync_state,ck_record_id,"
    "ck_record_change_tag,destination_caller_id,is_corrupt,reply_to_guid,sort_id,is_spam,"
    "has_unseen_mention,thread_originator_guid,thread_originator_part,syndication_ranges,"
    "synced_syndication_ranges,was_delivered_quietly,did_notify_recipient,date_retracted,date_edited"
).split(",")
_TEXT = {
    "guid", "text", "service_center", "subject", "country", "service", "account", "account_guid",
    "cache_roomnames", "group_title", "associated_message_guid", "balloon_bundle_id",
    "expressive_send_style_id", "ck_record_id", "ck_record_change_tag", "destination_caller_id",
    "reply_to_guid", "thread_originator_guid", "thread_originator_part",
}
_BLOB = {"attributedBody", "payload_data", "message_summary_info", "syndication_ranges", "synced_syndication_ranges"}

TARGET = "00000000-0000-0000-0000-0000000000AA"
REPLY = "00000000-0000-0000-0000-0000000000BB"


def _ddl() -> str:
    cols = []
    for c in _COLS:
        kind = "TEXT" if c in _TEXT else "BLOB" if c in _BLOB else "INTEGER DEFAULT 0"
        cols.append(f"{c} {kind}" + (" UNIQUE NOT NULL" if c == "guid" else ""))
    return "CREATE TABLE message (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, " + ", ".join(cols) + ");"


def _load(repo_root: Path):
    spec = importlib.util.spec_from_file_location("imu_wal_extract_rv2", repo_root / "scripts" / "lib" / "wal_extract.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["imu_wal_extract_rv2"] = mod
    spec.loader.exec_module(mod)
    return mod


def _insert(conn, **kw):
    conn.execute(f"INSERT INTO message ({','.join(kw)}) VALUES ({','.join('?' * len(kw))})", tuple(kw.values()))
    conn.commit()
OTHER = "00000000-0000-0000-0000-0000000000CC"
TAPBACK = "00000000-0000-0000-0000-0000000000DD"


def _body(text: str) -> bytes:
    raw = text.encode("utf-8")
    return (
        b"\x04\x0bstreamtyped\x81\xe8\x03\x84\x01@\x84\x84\x84\x12NSAttributedString\x00"
        b"\x84\x84\x08NSObject\x00\x85\x92\x84\x84\x84\x08NSString\x01"
        b"\x94\x84\x01\x2b" + bytes([len(raw)]) + raw + b"\x86\x84\x02iI\x01" + bytes([len(raw)]) + b"\x86\x86"
    )


def test_tapback_row_does_not_leak_neighbouring_message_body(repo_root, tmp_path):
    mod = _load(repo_root)
    conn = sqlite3.connect(tmp_path / "chat.db")
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA wal_autocheckpoint=0;")
    conn.executescript(_ddl())
    common = dict(service="iMessage", account="e:test@example.com",
                  account_guid="11111111-2222-3333-4444-555555555555")
    _insert(conn, guid=TARGET, text="synthetic original", attributedBody=_body("synthetic original"),
            date=797000000000000000, **common)
    _insert(conn, guid=OTHER, text="synthetic unrelated", attributedBody=_body("synthetic unrelated"),
            date=797000000000000001, **common)
    # A "Loved" reaction to TARGET: associated_message_guid = "p:0/<TARGET>".
    _insert(conn, guid=TAPBACK, text=None, attributedBody=None, associated_message_guid="p:0/" + TARGET,
            associated_message_type=2000, date=797000000000000002, **common)
    try:
        results = mod.extract_candidates(Path(f"{tmp_path}/chat.db-wal"), TARGET)
    finally:
        conn.close()
    texts = [c[1] for c in results]
    # Only the target row's own body may be reported for TARGET.
    assert texts == ["synthetic original"], texts
