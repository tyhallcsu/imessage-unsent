"""Build synthetic WALs whose `message` row spills onto SQLite overflow pages.

Shared by tests/python/test_wal_overflow.py and tests/bats (run as a script).
Everything is generated: lorem-style filler, an all-zero GUID, a throwaway
database in a caller-supplied directory. Nothing touches ~/Library.

    python3 synthetic_overflow_wal.py --out DIR --guid GUID [--drop-chain-page N]

writes DIR/chat.db-wal (and DIR/chat.db, the checkpointed database).
"""

from __future__ import annotations

import argparse
import importlib.util
import shutil
import sqlite3
import struct
import sys
from pathlib import Path

PAGE_SIZE = 4096
FRAME_SIZE = 24 + PAGE_SIZE

_LOREM = (
    "lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod "
    "tempor incididunt ut labore et dolore magna aliqua "
)

SCHEMA = """
CREATE TABLE message (
  ROWID INTEGER PRIMARY KEY AUTOINCREMENT,
  guid TEXT UNIQUE NOT NULL,
  text TEXT,
  handle_id INTEGER DEFAULT 0,
  attributedBody BLOB,
  is_empty INTEGER DEFAULT 0,
  date_edited INTEGER DEFAULT 0
);
"""


def filler(chars: int, tag: str = "") -> str:
    """Deterministic lorem filler of exactly `chars` characters."""
    base = (tag + " " if tag else "") + _LOREM
    return (base * (chars // len(base) + 1))[:chars]


def attributed_body(text: str) -> bytes:
    """Minimal NSAttributedString typedstream (as in test_wal_extract.py)."""
    raw = text.encode("utf-8")
    if len(raw) < 0x80:
        length = bytes([len(raw)])
    elif len(raw) < 0x10000:
        length = b"\x81" + len(raw).to_bytes(2, "little")
    else:
        length = b"\x82" + len(raw).to_bytes(4, "little")
    return (
        b"\x04\x0bstreamtyped\x81\xe8\x03"
        b"\x84\x01@"
        b"\x84\x84\x84\x12NSAttributedString\x00"
        b"\x84\x84\x08NSObject\x00\x85"
        b"\x92\x84\x84\x84\x08NSString\x01"
        b"\x94\x84\x01\x2b" + length + raw + b"\x86"
        b"\x84\x02iI\x01" + length + b"\x86\x86"
    )


def build(directory: Path, guid: str, text: str | None, body: str | None) -> tuple[Path, Path]:
    """Insert one row into a fresh WAL-mode db; return (wal copy, db).

    The WAL is copied while the connection is open (closing checkpoints and
    deletes it); after close, the db file holds the checkpointed pages, which
    makes it a usable fallback database for the same page numbers.
    """
    directory.mkdir(parents=True, exist_ok=True)
    db = directory / "chat.db"
    work = directory / "build"
    work.mkdir(exist_ok=True)
    live = work / "chat.db"
    conn = sqlite3.connect(live)
    conn.execute(f"PRAGMA page_size={PAGE_SIZE};")
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA wal_autocheckpoint=0;")
    conn.executescript(SCHEMA)
    conn.execute(
        "INSERT INTO message (guid, text, handle_id, attributedBody) VALUES (?, ?, 1, ?)",
        (guid, text, attributed_body(body) if body is not None else None),
    )
    conn.commit()
    wal = directory / "chat.db-wal"
    wal.write_bytes(Path(f"{live}-wal").read_bytes())
    conn.close()
    shutil.copyfile(live, db)
    shutil.rmtree(work)
    return wal, db


def _wal_extract():
    script = Path(__file__).resolve().parents[2] / "scripts" / "lib" / "wal_extract.py"
    spec = importlib.util.spec_from_file_location("imu_wal_extract_builder", script)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules["imu_wal_extract_builder"] = module
    spec.loader.exec_module(module)
    return module


def frames_for(data: bytes, pgno: int) -> list[int]:
    """File offsets of every frame header for page `pgno`."""
    count = (len(data) - 32) // FRAME_SIZE
    return [
        32 + i * FRAME_SIZE
        for i in range(count)
        if struct.unpack(">I", data[32 + i * FRAME_SIZE : 36 + i * FRAME_SIZE])[0] == pgno
    ]


def overflow_chain(data: bytes, guid: str) -> list[int]:
    """Overflow page numbers of the newest message-row image of `guid`."""
    mod = _wal_extract()
    offset = len(data)
    while True:
        # Newest hit that is the message row (the UNIQUE guid index also holds it).
        offset = data.rfind(guid.encode("ascii"), 0, offset)
        assert offset >= 0, "no message row for guid"
        record = mod._locate_record(data, offset, len(guid))
        if record is not None and mod._is_message_shaped(record[0], record[1]):
            break
    columns, _index, header_start = record
    record_size = columns[-1][1] + columns[-1][2] - header_start
    local = mod._local_payload_size(record_size, PAGE_SIZE)
    assert local < record_size, "row does not overflow"
    pointer = header_start + local
    pgno = struct.unpack(">I", data[pointer : pointer + 4])[0]
    chain = []
    while pgno and len(chain) < 64:
        chain.append(pgno)
        at = frames_for(data, pgno)[-1] + 24
        pgno = struct.unpack(">I", data[at : at + 4])[0]
    return chain


def drop_page(data: bytes, pgno: int, replacement: int = 0x7FFFFFF0) -> bytes:
    """Renumber every frame of `pgno` so the page is absent from the WAL."""
    out = bytearray(data)
    for at in frames_for(data, pgno):
        out[at : at + 4] = struct.pack(">I", replacement)
    return bytes(out)


def set_next(data: bytes, pgno: int, next_pgno: int) -> bytes:
    """Overwrite the next-page link of every image of overflow page `pgno`."""
    out = bytearray(data)
    for at in frames_for(data, pgno):
        out[at + 24 : at + 28] = struct.pack(">I", next_pgno)
    return bytes(out)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--guid", required=True)
    parser.add_argument("--chars", type=int, default=5800)
    parser.add_argument(
        "--drop-chain-page",
        type=int,
        default=None,
        help="remove the Nth (0-based) overflow page of the row from the WAL",
    )
    parser.add_argument("--keep-db", action="store_true", help="keep the checkpointed chat.db beside the WAL")
    args = parser.parse_args()

    text = filler(args.chars, "synthetic")
    wal, db = build(args.out, args.guid, text, text)
    data = wal.read_bytes()
    if args.drop_chain_page is not None:
        data = drop_page(data, overflow_chain(data, args.guid)[args.drop_chain_page])
        wal.write_bytes(data)
    if not args.keep_db:
        db.unlink()
    print(text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
