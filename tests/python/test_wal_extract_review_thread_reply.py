"""Review proof (PR #204): a threaded reply row stores the target message's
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
    spec = importlib.util.spec_from_file_location("imu_wal_extract_rv", repo_root / "scripts" / "lib" / "wal_extract.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["imu_wal_extract_rv"] = mod
    spec.loader.exec_module(mod)
    return mod


def _insert(conn, **kw):
    conn.execute(f"INSERT INTO message ({','.join(kw)}) VALUES ({','.join('?' * len(kw))})", tuple(kw.values()))
    conn.commit()


def test_thread_reply_part_string_not_emitted_as_recovered_text(repo_root, tmp_path):
    mod = _load(repo_root)
    conn = sqlite3.connect(tmp_path / "chat.db")
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA wal_autocheckpoint=0;")
    conn.executescript(_ddl())
    common = dict(service="iMessage", account="e:test@example.com",
                  account_guid="11111111-2222-3333-4444-555555555555")
    _insert(conn, guid=TARGET, text="synthetic original", date=797000000000000000, **common)
    _insert(conn, guid=REPLY, text="synthetic threaded reply", date=797000000000000001,
            reply_to_guid=TARGET, thread_originator_guid=TARGET, thread_originator_part="0:0:18", **common)
    try:
        results = mod.extract_candidates(Path(f"{tmp_path}/chat.db-wal"), TARGET)
    finally:
        conn.close()
    texts = [c[1] for c in results]
    # The reply's thread_originator_part must never be reported as the
    # target message's recovered body (recovery_selection would pick it
    # whenever it is the only or closest-length candidate).
    assert "0:0:18" not in texts, texts
    assert texts == ["synthetic original"], texts
