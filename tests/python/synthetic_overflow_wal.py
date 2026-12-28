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


def wal_checksum(data: bytes, seed: tuple[int, int], big_endian: bool) -> tuple[int, int]:
    """SQLite's WAL checksum of `data` (a multiple of 8 bytes) from `seed`."""
    words = struct.unpack(("<" if not big_endian else ">") + f"{len(data) // 4}I", data)
    s0, s1 = seed
    for i in range(0, len(words), 2):
        s0 = (s0 + words[i] + s1) & 0xFFFFFFFF
        s1 = (s1 + words[i + 1] + s0) & 0xFFFFFFFF
    return s0, s1


def rechecksum(data: bytes) -> bytes:
    """Recompute the header and frame checksums after a test edits the WAL.

    Frames carrying the header's salts chain from the header checksum, as
    SQLite writes them. A run of frames from an older generation (other
    salts) keeps its first frame's stored checksum (its seed, the older
    header, is gone) and the rest of the run chains from it.
    """
    out = bytearray(data)
    big = struct.unpack(">I", out[:4])[0] & 1 == 1
    out[24:32] = struct.pack(">II", *wal_checksum(bytes(out[:24]), (0, 0), big))
    header_salts = bytes(out[16:24])
    state: dict[bytes, tuple[int, int]] = {}
    for at in range(32, len(out) - FRAME_SIZE + 1, FRAME_SIZE):
        salts = bytes(out[at + 8 : at + 16])
        seed = state.get(salts)
        if seed is None and salts == header_salts:
            seed = struct.unpack(">II", out[24:32])
        if seed is None:
            state[salts] = struct.unpack(">II", out[at + 16 : at + 24])
            continue
        frame = bytes(out[at : at + 8]) + bytes(out[at + 24 : at + FRAME_SIZE])
        state[salts] = wal_checksum(frame, seed, big)
        out[at + 16 : at + 24] = struct.pack(">II", *state[salts])
    return bytes(out)


def drop_page(data: bytes, pgno: int, replacement: int = 0x7FFFFFF0) -> bytes:
    """Renumber every frame of `pgno` so the page is absent from the WAL."""
    out = bytearray(data)
    for at in frames_for(data, pgno):
        out[at : at + 4] = struct.pack(">I", replacement)
    return rechecksum(bytes(out))


def set_next(data: bytes, pgno: int, next_pgno: int) -> bytes:
    """Overwrite the next-page link of every image of overflow page `pgno`."""
    out = bytearray(data)
    for at in frames_for(data, pgno):
        out[at + 24 : at + 28] = struct.pack(">I", next_pgno)
    return rechecksum(bytes(out))


def poke_page(data: bytes, pgno: int, at: int, payload: bytes, checksum: bool = True) -> bytes:
    """Overwrite bytes at offset `at` of every image of page `pgno`.

    With checksum=False the frame checksums are left stale, as in a torn or
    garbled frame.
    """
    out = bytearray(data)
    for frame in frames_for(data, pgno):
        start = frame + 24 + at
        out[start : start + len(payload)] = payload
    return rechecksum(bytes(out)) if checksum else bytes(out)


def foreign_overflow_page(tag: str = "foreign") -> bytes:
    """An overflow page image of another message: link 0, then lorem text."""
    return struct.pack(">I", 0) + filler(PAGE_SIZE - 4, tag).encode("ascii")


def append_frame(data: bytes, pgno: int, image: bytes, commit: int = 0) -> bytes:
    """Append a frame (same salts as the header) holding `image` for `pgno`.

    `commit` > 0 marks it a commit frame (the db size in pages after it).
    """
    assert len(image) == PAGE_SIZE
    header = struct.pack(">II", pgno, commit) + data[16:24] + b"\x00" * 8
    return rechecksum(data + header + image)


def restart_generation(data: bytes, new_frames: list[tuple[int, bytes, int]]) -> bytes:
    """Simulate a WAL restart: a new header with new salts, then `new_frames`
    ((pgno, image, commit) each) written over the start of the file, while
    the old generation's frames survive after them.

    Real restarts overwrite old frames in place; inserting instead keeps the
    original frames intact, which is the same as an old generation that was
    longer by len(new_frames) frames.
    """
    header = bytearray(data[:32])
    salt1, salt2 = struct.unpack(">II", header[16:24])
    header[16:24] = struct.pack(">II", (salt1 + 1) & 0xFFFFFFFF, salt2 ^ 0x5A5A5A5A)
    out = bytes(header)
    for pgno, image, commit in new_frames:
        assert len(image) == PAGE_SIZE
        out += struct.pack(">II", pgno, commit) + bytes(header[16:24]) + b"\x00" * 8 + image
    return rechecksum(out + data[32:])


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
