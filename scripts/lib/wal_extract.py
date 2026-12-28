#!/usr/bin/env python3
"""Extract GUID-adjacent UTF-8 candidates from an iMessage SQLite WAL.

Each byte occurrence of the message GUID is examined two ways:

1. **Record-header path (exact).** A `message` row is a SQLite table-leaf
   cell: `[payload-size][rowid][record header][body]`. The record header is a
   run of varint serial types that sits immediately before the body, and the
   body starts with the GUID (ROWID is an alias column stored as NULL). We
   scan backwards from the GUID for a header whose column sizes place a
   36-byte TEXT value exactly at the GUID offset. When found, the serial type
   of the *next* column (`text`) gives its exact byte length — no terminator
   search, no over-capture into `handle_id`/`replace` integer bytes — and the
   first BLOB column starting with `streamtyped` is `attributedBody`.

2. **Heuristic path (fallback).** When no header can be located (synthetic
   buffers, a header split from its body), the bytes between the GUID and the
   `streamtyped` marker are taken as the inline text, decoded as the longest
   valid UTF-8 prefix, and trailing non-printable bytes are trimmed.

Either way, the NSString inside `attributedBody` is decoded too and emitted as
a second candidate: modern macOS often leaves `message.text` NULL and keeps
the body only in that typedstream blob.

GUID hits that are not message rows are skipped: a header-located record whose
column after the GUID is not TEXT/NULL (an index entry `[guid, rowid]`, or a
GUID in another table) never yields candidates, and on the heuristic path a
hit followed within `_INDEX_LOOKAHEAD` bytes by another GUID-shaped ASCII run
is treated as a GUID-index page (adjacent sorted index cells are only a few
bytes apart). A hit embedded mid-value in a longer TEXT column (a tapback's
`associated_message_guid` "p:0/<GUID>") is a reference, not the row, and is
skipped before the heuristic can read a neighbouring row's bytes. In a real WAL the heuristic scan also stops at the end of the
page holding the GUID, so it never reads into the next frame.

A record too big for its leaf page keeps only a local prefix on the page;
the rest of the payload sits on a chain of overflow pages (each: a 4-byte
big-endian next-page number, then `usable - 4` payload bytes; 0 ends the
chain). The record-header path follows that chain through the other frames of
the same WAL (and, optionally, a fallback database file), so long messages are
reassembled and decoded like short ones. Only frames of the record's own
WAL generation (salt pair, valid checksum chain) at or before its commit are
used, never a later image of a page the unsend freed and another message
reused. A chain that cannot be completed — a page absent from the WAL, a
cycle, a chain longer than the record declares, reassembled text that is not
clean UTF-8 — yields nothing for that value and is counted as
`overflow_unfollowed`. A chain completed with fallback-database pages is
reported at low confidence.

`extract_candidates` still returns `(offset, text)` pairs; each pair is a
`Candidate` carrying extra `text_source` (`"text"` or `"attributedBody"`) and
`confidence` (`"high"` or `"low"`) attributes that tuple-unpacking callers
never see.
"""

from __future__ import annotations

import argparse
import base64
import bisect
import json
import os
import re
import struct
import sys
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from typedstream_text import TYPEDSTREAM_MARKER, decode_nsstring_strict  # noqa: E402

# Bytes after a GUID hit to scan for the next-column `streamtyped` marker that
# terminates the inline `text` value on the heuristic path. The original
# 512-byte window silently dropped any message whose terminator landed further
# out — i.e. exactly the long messages the tool most wants to recover (F-H4 /
# #110). 8 KB comfortably covers any message stored inline in a SQLite leaf
# cell while staying bounded and fast. The record-header path does not need a
# window: it slices exactly the declared column length.
DEFAULT_WINDOW = 8192

# Minimum fraction of a full window that must decode to printable text before we
# treat a marker-less hit as a *truncated long message* worth reporting (rather
# than an incidental GUID hit in an index/join with only binary bytes after it).
_TRUNCATION_PRINTABLE_RATIO = 0.8

# How far before a GUID to look for the start of its record header. The real
# `message` table has ~100 columns, so its header is ~100-200 bytes.
_MAX_HEADER_SCAN = 1024

# A GUID-index leaf page stores `[guid, rowid]` cells back to back: after one
# GUID come 1-4 rowid bytes, the next cell's payload-size varint and a 3-byte
# record header, then the next GUID. A GUID-shaped run starting within this
# many bytes of the hit's end marks it as an index entry, not a message row.
_INDEX_LOOKAHEAD = 16
_GUID_SHAPED = re.compile(
    rb"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
)

# A tapback/reaction row stores its target as `associated_message_guid`
# "p:<part>/<GUID>" (or "bp:<GUID>"): the GUID sits mid-value, not at a column
# start. Such a hit is a reference to the message, never the message row.
_ASSOCIATED_GUID_PREFIX = re.compile(rb"(?:p:\d+/|bp:)$")

_WAL_MAGICS = (0x377F0682, 0x377F0683)
_WAL_HEADER_SIZE = 32
_WAL_FRAME_HEADER_SIZE = 24
_SQLITE_DB_MAGIC = b"SQLite format 3\x00"

# Upper bound on overflow pages followed for one record (16 MiB of payload at
# 4 KB pages). The hop count is also capped by the record's declared payload
# size; this only stops a corrupt header from declaring an absurd one.
_MAX_OVERFLOW_PAGES = 4096

TEXT_SOURCE_INLINE = "text"
TEXT_SOURCE_ATTRIBUTED_BODY = "attributedBody"

# "low" marks a value whose overflow chain was completed with pages from the
# fallback database: those pages are the last checkpointed state, which may
# postdate the unsend (a freed page reused by a later message).
CONFIDENCE_HIGH = "high"
CONFIDENCE_LOW = "low"


class Candidate(tuple):
    """An `(offset, text)` pair that also records which column it came from.

    Subclassing tuple keeps every existing `for offset, text in ...` caller and
    `== [(offset, text)]` comparison working unchanged.
    """

    def __new__(
        cls,
        offset: int,
        text: str,
        text_source: str = TEXT_SOURCE_INLINE,
        confidence: str = CONFIDENCE_HIGH,
    ):
        obj = super().__new__(cls, (offset, text))
        obj.text_source = text_source
        obj.confidence = confidence
        return obj

    @property
    def offset(self) -> int:
        return self[0]

    @property
    def text(self) -> str:
        return self[1]


def extract_candidates(
    wal_path: Path,
    guid: str,
    window: int = DEFAULT_WINDOW,
    warn: bool = True,
    fallback_db: Path | None = None,
    stats: dict[str, int] | None = None,
) -> list[Candidate]:
    """GUID-adjacent text candidates in `wal_path`.

    `fallback_db` (optional) is a database file, e.g. the archived chat.db
    snapshot, read for overflow pages that no WAL frame holds. `stats`
    (optional) is filled with per-scan counters; see `_new_stats`.
    """
    data = wal_path.read_bytes()
    needle = guid.encode("utf-8")
    page_size = _wal_page_size(data)
    pages: _PageSource | None = None
    hits: list[int] = []
    start = 0
    while True:
        offset = data.find(needle, start)
        if offset < 0:
            break
        hits.append(offset)
        start = offset + 1

    seen: dict[str, int] = {}
    results: list[Candidate] = []
    truncated_hits = 0
    eof_hits = 0
    overflow_hits = 0
    counts = _new_stats()

    def emit(offset: int, text: str | None, text_source: str, confidence: str = CONFIDENCE_HIGH) -> None:
        if not text or not any(char.isprintable() for char in text):
            return
        # Dedup on the FULL text: two pre-retract page versions of a long
        # message can share a 120-char prefix and differ after it — the
        # prefix key silently discarded one of them (F-L8), potentially the
        # candidate whose exact length matches the retraction metadata.
        # An attributedBody copy identical to the inline text collapses too.
        # A high-confidence copy of a low-confidence text replaces it.
        if text in seen:
            index = seen[text]
            if results[index].confidence == CONFIDENCE_LOW and confidence == CONFIDENCE_HIGH:
                results[index] = Candidate(results[index].offset, text, results[index].text_source)
            return
        seen[text] = len(results)
        results.append(Candidate(offset, text, text_source, confidence))

    for offset in hits:
        guid_end = offset + len(needle)
        record = _locate_record(data, offset, len(needle))
        if record is not None:
            columns, guid_index, header_start = record
            if not _is_message_shaped(columns, guid_index):
                continue
            counts["message_hits"] += 1
            record_size = columns[-1][1] + columns[-1][2] - header_start
            local = _local_payload_size(record_size, page_size)
            limit = min(len(data), header_start + local)

            # Full payload (local part + overflow chain) when the record
            # spills off its leaf page and the chain can be followed.
            payload: bytes | None = None
            db_pages = 0
            unfollowed = False
            if local < record_size and header_start + local + 4 <= len(data):
                if pages is None:
                    pages = _PageSource(data, page_size, fallback_db)
                assembled = _reassemble_payload(data, offset, header_start, local, record_size, pages)
                if assembled is None:
                    unfollowed = True
                else:
                    payload, db_pages = assembled

            row = _read_row(data, columns, guid_index, header_start, limit, payload)
            if row is None:
                # A value read off the chain is not text (control characters
                # or invalid UTF-8 in an exact-length slice): the chain holds
                # foreign bytes. Treat it as unfollowed; keep local values.
                payload, db_pages, unfollowed = None, 0, True
                row = _read_row(data, columns, guid_index, header_start, limit, None)
                assert row is not None
            if unfollowed:
                counts["overflow_unfollowed"] += 1
            elif payload is not None:
                counts["overflow_followed"] += 1
                counts["overflow_db_pages"] += db_pages
                if db_pages:
                    counts["overflow_low_confidence"] += 1
            values, row_overflow, row_eof = row
            overflow_hits += row_overflow
            eof_hits += row_eof
            for text, text_source, spilled in values:
                confidence = CONFIDENCE_LOW if spilled and db_pages else CONFIDENCE_HIGH
                emit(offset, text, text_source, confidence)
            if db_pages and warn:
                print(
                    f"wal_extract: overflow_low_confidence: GUID hit at offset {offset} "
                    f"completed its overflow chain with {db_pages} page(s) from the "
                    f"fallback database; those pages may postdate the unsend, so the "
                    f"text is low confidence.",
                    file=sys.stderr,
                )
            if unfollowed and warn:
                print(
                    f"wal_extract: overflow_unfollowed: GUID hit at offset {offset} "
                    f"spills onto an overflow chain that could not be completed "
                    f"from this WAL (page missing, cyclic or reused).",
                    file=sys.stderr,
                )
            continue

        if _ASSOCIATED_GUID_PREFIX.search(data, max(0, offset - 16), offset) or _embedded_in_text(
            data, offset, len(needle)
        ):
            continue
        page_end = _page_end(offset, page_size)
        after = data[guid_end : min(guid_end + window, page_end)]
        if _looks_like_index_entry(after):
            continue
        end = after.find(TYPEDSTREAM_MARKER)
        if end < 0 and guid_end + len(after) == page_end < len(data):
            # Ran into the end of the page: anything longer lives on an
            # overflow page this byte scan cannot follow.
            if _looks_like_text(after):
                overflow_hits += 1
                # No record header, so no overflow pointer to follow.
                counts["overflow_unfollowed"] += 1
            continue
        if end < 0:
            # No next-column marker within the window. Distinguish a real
            # long-message truncation (the window is full and looks like text)
            # from an incidental non-text GUID hit, so the drop is reported
            # rather than silent.
            if len(after) >= window and _looks_like_text(after):
                truncated_hits += 1
            elif after and _looks_like_text(after):
                # Text runs to end-of-file inside the window: a torn final
                # frame. Was the last silent-drop path after #110/#121.
                eof_hits += 1
            continue

        # end == 0: marker sits immediately after the GUID, no inline text.
        candidate = after[:end]
        while candidate and candidate[0] < 0x20 and candidate[0] not in (0x09, 0x0A, 0x0D):
            candidate = candidate[1:]
        if candidate:
            emit(offset, _decode_prefix(candidate), TEXT_SOURCE_INLINE)

        marker_at = guid_end + end
        emit(
            offset,
            decode_nsstring_strict(data[marker_at : min(marker_at + window, page_end)]),
            TEXT_SOURCE_ATTRIBUTED_BODY,
        )

    if warn and truncated_hits:
        print(
            f"wal_extract: {truncated_hits} GUID hit(s) had text extending past "
            f"the {window}-byte scan window; a longer message may be truncated. "
            f"Re-run with --window to widen the scan.",
            file=sys.stderr,
        )
    if warn and eof_hits:
        print(
            f"wal_extract: {eof_hits} GUID hit(s) had text running to the end "
            f"of the file (torn final WAL frame?); that text was not "
            f"extractable.",
            file=sys.stderr,
        )
    if warn and overflow_hits:
        print(
            f"wal_extract: {overflow_hits} GUID hit(s) had a text/attributedBody "
            f"value spilling onto a SQLite overflow page; that value was not "
            f"extractable from this frame.",
            file=sys.stderr,
        )
    counts["truncated"] = truncated_hits
    counts["eof"] = eof_hits
    if stats is not None:
        stats.update(counts)
    return results


def _new_stats() -> dict[str, int]:
    """Counters reported through `stats` / `--stats-json`.

    - message_hits: GUID hits that located a `message` row header.
    - overflow_followed: rows whose overflow chain was reassembled.
    - overflow_unfollowed: rows (or header-less hits) whose value spilled onto
      overflow pages that could not be followed. recover.sh turns a scan with
      no candidates and a non-zero count into `overflow_unfollowed`.
    - overflow_db_pages: overflow pages read from the fallback database.
    - overflow_low_confidence: followed rows whose chain used fallback-database
      pages; their candidates carry confidence "low".
    - truncated / eof: the existing scan-window and torn-frame drops.
    """
    return {
        "message_hits": 0,
        "overflow_followed": 0,
        "overflow_unfollowed": 0,
        "overflow_db_pages": 0,
        "overflow_low_confidence": 0,
        "truncated": 0,
        "eof": 0,
    }


def _read_row(
    data: bytes,
    columns: list[tuple[int, int, int]],
    guid_index: int,
    header_start: int,
    limit: int,
    payload: bytes | None,
) -> tuple[list[tuple[str | None, str, bool]], int, int] | None:
    """Decode the `text` and `attributedBody` values of a located message row.

    Returns ([(text, text_source, spilled), ...], overflow_hits, eof_hits),
    where `spilled` marks a value read past the leaf's local part (off the
    overflow chain in `payload`). Returns None when such a value is not
    clean text — the chain carries foreign bytes — so the caller can retry
    without the payload.
    """
    values: list[tuple[str | None, str, bool]] = []
    overflow_hits = 0
    eof_hits = 0

    def value(start: int, size: int) -> tuple[bytes, bool, bool]:
        """(bytes, complete, spilled) of a column starting at file offset `start`."""
        end = start + size
        if payload is not None and end > limit:
            rel = start - header_start
            return payload[rel : rel + size], True, True
        return data[start : min(end, limit)], end <= limit, False

    text_type, text_start, text_size = columns[guid_index + 1]
    if text_type != 0 and text_size > 0:
        raw, complete, spilled = value(text_start, text_size)
        if not complete:
            if text_start + text_size > len(data) and limit == len(data):
                eof_hits += 1
            else:
                overflow_hits += 1
        elif spilled:
            # Exact length is known: invalid UTF-8 means foreign bytes, and
            # the longest-valid-prefix fallback would pass a truncated
            # message off as whole.
            try:
                text = raw.decode("utf-8")
            except UnicodeDecodeError:
                return None
            if not _clean_text(text):
                return None
            values.append((text, TEXT_SOURCE_INLINE, True))
        else:
            values.append((_decode_exact(raw), TEXT_SOURCE_INLINE, False))

    for col_type, col_start, col_size in columns[guid_index + 2 :]:
        if col_type < 12 or col_type % 2 or col_size < len(TYPEDSTREAM_MARKER):
            continue
        raw, complete, spilled = value(col_start, col_size)
        if raw[: len(TYPEDSTREAM_MARKER)] != TYPEDSTREAM_MARKER:
            continue
        body = decode_nsstring_strict(raw)
        if body is None and not complete:
            overflow_hits += 1
        if spilled and body is not None and not _clean_text(body):
            return None
        values.append((body, TEXT_SOURCE_ATTRIBUTED_BODY, spilled))
        break
    return values, overflow_hits, eof_hits


def _clean_text(text: str) -> bool:
    """No C0 control characters other than tab, CR and LF."""
    return not any(char < " " and char not in "\t\r\n" for char in text)


def _wal_checksum(chunk: bytes, seed: tuple[int, int], big_endian: bool) -> tuple[int, int]:
    """SQLite's cumulative WAL checksum of `chunk` (a multiple of 8 bytes)."""
    words = struct.unpack((">" if big_endian else "<") + f"{len(chunk) // 4}I", chunk)
    s0, s1 = seed
    for i in range(0, len(words), 2):
        s0 = (s0 + words[i] + s1) & 0xFFFFFFFF
        s1 = (s1 + words[i + 1] + s0) & 0xFFFFFFFF
    return s0, s1


class _PageSource:
    """Page images by page number: WAL frames first, then a fallback DB file.

    A page number can appear in many frames of one WAL (every transaction that
    touched it appends a new image). For a record found in frame F the chain
    is read from the newest image at or before the first commit frame at or
    after F — the database state the record itself belongs to, since SQLite
    writes a row's overflow pages in the same transaction as its leaf (or an
    earlier one). A later image is never used: an unsend frees the overflow
    pages and a later message can reuse them, and its last page also ends
    the chain with a 0 link, so the chain checks cannot tell it apart. With
    no image at or before the commit the fallback database is tried (its
    pages are reported as low confidence), else the chain is unfollowed.

    Only frames of the record's own WAL generation count. A WAL restart
    rewrites the file from the top with new salts, so an older generation's
    frames can sit after newer ones and file order is not time order. Frames
    are grouped by their salt pair and checked against SQLite's cumulative
    checksum; a frame that fails it (torn or garbled), and every later frame
    of its generation, is ignored, as SQLite itself would. The current
    generation chains from the WAL header's checksum. An older generation's
    header is gone, so its first surviving frame is taken on trust and the
    rest of that generation chain from it.
    """

    def __init__(self, data: bytes, page_size: int | None, fallback_db: Path | None):
        self.data = data
        self.page_size = page_size
        # (salts, pgno) -> indices of valid frames, in file order.
        self.frames: dict[tuple[bytes, int], list[int]] = {}
        # salts -> indices of valid commit frames / last valid frame.
        self.commits: dict[bytes, list[int]] = {}
        self.last: dict[bytes, int] = {}
        # frame index -> salts, for valid frames only.
        self.generation: dict[int, bytes] = {}
        if page_size is not None:
            self._index_frames(data, page_size)
        self.db_path: Path | None = None
        if fallback_db is not None and page_size is not None:
            try:
                with fallback_db.open("rb") as handle:
                    header = handle.read(100)
            except OSError:
                header = b""
            if len(header) >= 100 and header.startswith(_SQLITE_DB_MAGIC):
                db_page_size = struct.unpack(">H", header[16:18])[0]
                if db_page_size == 1:
                    db_page_size = 65536
                if db_page_size == page_size:
                    self.db_path = fallback_db

    def _index_frames(self, data: bytes, page_size: int) -> None:
        big_endian = struct.unpack(">I", data[:4])[0] == 0x377F0683
        header_salts = data[16:24]
        header_seed: tuple[int, int] | None = struct.unpack(">II", data[24:32])
        if _wal_checksum(data[:24], (0, 0), big_endian) != header_seed:
            header_seed = None
        # salts -> checksum of the last valid frame, or None once broken.
        state: dict[bytes, tuple[int, int] | None] = {}
        frame_size = _WAL_FRAME_HEADER_SIZE + page_size
        frame_count = max(0, (len(data) - _WAL_HEADER_SIZE) // frame_size)
        for index in range(frame_count):
            at = _WAL_HEADER_SIZE + index * frame_size
            pgno, commit = struct.unpack(">II", data[at : at + 8])
            salts = data[at + 8 : at + 16]
            stored = struct.unpack(">II", data[at + 16 : at + 24])
            if salts in state:
                seed = state[salts]
                if seed is None:
                    continue
            elif salts == header_salts:
                seed = header_seed
                if seed is None:
                    state[salts] = None
                    continue
            else:
                seed = None  # older generation: its first frame is trusted
            if seed is not None:
                chunk = data[at : at + 8] + data[at + _WAL_FRAME_HEADER_SIZE : at + frame_size]
                if _wal_checksum(chunk, seed, big_endian) != stored:
                    state[salts] = None
                    continue
            state[salts] = stored
            self.generation[index] = salts
            self.last[salts] = index
            if pgno:
                self.frames.setdefault((salts, pgno), []).append(index)
            if commit:
                self.commits.setdefault(salts, []).append(index)

    def horizon(self, offset: int) -> tuple[bytes, int] | None:
        """(generation salts, index of the commit frame closing the transaction
        holding `offset`), or None when that frame is not a valid WAL frame."""
        if self.page_size is None or offset < _WAL_HEADER_SIZE:
            return None
        frame = (offset - _WAL_HEADER_SIZE) // (_WAL_FRAME_HEADER_SIZE + self.page_size)
        salts = self.generation.get(frame)
        if salts is None:
            return None
        commits = self.commits.get(salts, [])
        at = bisect.bisect_left(commits, frame)
        # No commit yet: an open transaction; its frames up to the last one.
        return salts, commits[at] if at < len(commits) else self.last[salts]

    def page(self, pgno: int, horizon: tuple[bytes, int]) -> tuple[bytes | None, bool]:
        """(page image, came_from_fallback_db) for `pgno`, or (None, False)."""
        assert self.page_size is not None
        salts, limit = horizon
        indices = self.frames.get((salts, pgno), [])
        at = bisect.bisect_right(indices, limit)
        if at:
            index = indices[at - 1]
            start = _WAL_HEADER_SIZE + index * (_WAL_FRAME_HEADER_SIZE + self.page_size) + _WAL_FRAME_HEADER_SIZE
            return self.data[start : start + self.page_size], False
        if self.db_path is not None:
            try:
                with self.db_path.open("rb") as handle:
                    handle.seek((pgno - 1) * self.page_size)
                    image = handle.read(self.page_size)
            except OSError:
                return None, False
            if len(image) == self.page_size:
                return image, True
        return None, False


def _reassemble_payload(
    data: bytes,
    offset: int,
    header_start: int,
    local: int,
    record_size: int,
    pages: _PageSource,
) -> tuple[bytes, int] | None:
    """(local payload + overflow chain, pages read from the fallback db), or None.

    The payload is exactly `record_size` bytes. None when the chain cannot be
    completed: the record's frame is not a valid WAL frame, the
    first-overflow pointer lies outside the leaf page, a page is missing, a
    page repeats (cycle), a link is 0 before the declared length is reached,
    or the last page's link is not 0 (the chain is longer than the record
    says — a reused page). The hop count is bounded by the declared length
    and `_MAX_OVERFLOW_PAGES`.
    """
    if pages.page_size is None:
        return None
    pointer_at = header_start + local
    if pointer_at + 4 > _page_end(offset, pages.page_size):
        return None
    per_page = pages.page_size - 4  # usable size; Messages uses 0 reserved bytes
    remaining = record_size - local
    hops = -(-remaining // per_page)
    if hops > _MAX_OVERFLOW_PAGES:
        return None
    horizon = pages.horizon(offset)
    if horizon is None:
        return None
    parts = [data[header_start:pointer_at]]
    pgno = struct.unpack(">I", data[pointer_at : pointer_at + 4])[0]
    seen: set[int] = set()
    db_pages = 0
    for _ in range(hops):
        # Page 1 is the schema root, never an overflow page.
        if pgno < 2 or pgno in seen:
            return None
        seen.add(pgno)
        image, from_db = pages.page(pgno, horizon)
        if image is None:
            return None
        db_pages += from_db
        take = min(per_page, remaining)
        parts.append(image[4 : 4 + take])
        remaining -= take
        pgno = struct.unpack(">I", image[:4])[0]
    if pgno != 0:
        return None
    return b"".join(parts), db_pages


def _varint(data: bytes, pos: int, end: int) -> tuple[int, int] | None:
    """Decode a SQLite varint at `pos` without reading past `end`.

    Returns (value, byte_length) or None if it runs past `end`.
    """
    value = 0
    for i in range(9):
        if pos + i >= end:
            return None
        byte = data[pos + i]
        if i == 8:
            return (value << 8) | byte, 9
        value = (value << 7) | (byte & 0x7F)
        if byte < 0x80:
            return value, i + 1
    return None  # pragma: no cover - loop always returns


_FIXED_SERIAL_SIZES = (0, 1, 2, 3, 4, 6, 8, 8, 0, 0)


def _serial_size(serial_type: int) -> int | None:
    """Content size in bytes of a SQLite record serial type (None = invalid)."""
    if serial_type < len(_FIXED_SERIAL_SIZES):
        return _FIXED_SERIAL_SIZES[serial_type]
    if serial_type < 12:
        return None  # 10, 11 are reserved
    return (serial_type - 12) // 2


def _locate_record(
    data: bytes, guid_offset: int, guid_len: int
) -> tuple[list[tuple[int, int, int]], int, int] | None:
    """Find a record header that places a TEXT(guid_len) column at `guid_offset`.

    Returns (columns, guid_index, header_start) where `columns` is a list of
    (serial_type, body_offset, size), or None if no header lines up. When
    several candidate headers line up, a message-shaped one wins (see
    `_is_message_shaped`); otherwise the nearest one is returned so the caller
    can recognise the hit as a non-message record and skip it.
    """
    guid_type = guid_len * 2 + 13
    low = max(0, guid_offset - _MAX_HEADER_SCAN)
    fallback = None
    for header_start in range(guid_offset - 1, low - 1, -1):
        parsed = _varint(data, header_start, guid_offset)
        if parsed is None:
            continue
        header_size, length = parsed
        header_end = header_start + header_size
        if header_size <= length or header_end > guid_offset:
            continue

        types: list[int] = []
        pos = header_start + length
        while pos < header_end:
            parsed = _varint(data, pos, header_end)
            if parsed is None or _serial_size(parsed[0]) is None:
                break
            types.append(parsed[0])
            pos += parsed[1]
        if pos != header_end:
            continue

        columns: list[tuple[int, int, int]] = []
        guid_index = None
        body_pos = header_end
        for serial_type in types:
            size = _serial_size(serial_type) or 0
            if guid_index is None and body_pos == guid_offset and serial_type == guid_type:
                guid_index = len(columns)
            columns.append((serial_type, body_pos, size))
            body_pos += size
        if guid_index is None:
            continue
        if _is_message_shaped(columns, guid_index):
            return columns, guid_index, header_start
        if fallback is None:
            fallback = (columns, guid_index, header_start)
    return fallback


def _embedded_in_text(data: bytes, guid_offset: int, guid_len: int) -> bool:
    """The GUID lies inside a longer TEXT value of a header-located record.

    E.g. a tapback's `associated_message_guid` "p:0/<GUID>". The bytes from
    the value's start up to the GUID must be printable ASCII, which keeps a
    random header-shaped byte run from swallowing a genuine hit.
    """
    guid_end = guid_offset + guid_len
    low = max(0, guid_offset - _MAX_HEADER_SCAN)
    for header_start in range(guid_offset - 1, low - 1, -1):
        parsed = _varint(data, header_start, guid_offset)
        if parsed is None:
            continue
        header_size, length = parsed
        header_end = header_start + header_size
        if header_size <= length or header_end > guid_offset:
            continue
        pos = header_start + length
        body_pos = header_end
        while pos < header_end and body_pos < guid_offset:
            parsed = _varint(data, pos, header_end)
            if parsed is None or _serial_size(parsed[0]) is None:
                break
            serial_type, size = parsed[0], _serial_size(parsed[0]) or 0
            pos += parsed[1]
            if serial_type >= 13 and serial_type % 2 and body_pos + size >= guid_end > body_pos + guid_len:
                prefix = data[body_pos:guid_offset]
                if all(0x20 <= b < 0x7F for b in prefix):
                    return True
            body_pos += size
    return False


def _is_message_shaped(columns: list[tuple[int, int, int]], guid_index: int) -> bool:
    """The GUID is `message.guid` and `message.text` (TEXT or NULL) follows it.

    `message.guid` is the first column after the `ROWID` alias, which SQLite
    stores as NULL in the record, so it must sit at index 1 behind a NULL.
    That rejects GUID-valued columns later in a message row — a threaded
    reply's `thread_originator_guid` is followed by `thread_originator_part`
    TEXT (e.g. "0:0:18"), which would otherwise pass as the target's text.
    A GUID index entry is `[guid, rowid]` (an integer follows) and other
    GUID-bearing tables put non-text columns next, so this rejects them too.
    """
    if guid_index != 1 or columns[0][0] != 0 or guid_index + 1 >= len(columns):
        return False
    text_type = columns[guid_index + 1][0]
    return text_type == 0 or (text_type >= 13 and text_type % 2 == 1)


def _page_end(offset: int, page_size: int | None) -> int:
    """End offset of the WAL frame page holding `offset` (no bound if unknown)."""
    if page_size is None or offset < 32:
        return sys.maxsize
    frame_size = page_size + 24
    return 32 + ((offset - 32) // frame_size + 1) * frame_size


def _wal_page_size(data: bytes) -> int | None:
    """Page size from a WAL file header, or None if `data` isn't a WAL."""
    if len(data) < 32:
        return None
    magic, _version, page_size = struct.unpack(">III", data[:12])
    if magic not in _WAL_MAGICS:
        return None
    if page_size == 1:  # SQLite encodes 65536 as 1 in this field
        page_size = 65536
    return page_size if 512 <= page_size <= 65536 else None


def _local_payload_size(payload_size: int, page_size: int | None) -> int:
    """Bytes of a table-leaf cell payload stored on the page itself.

    Past this the payload continues on overflow pages (and the 4 bytes after
    the local part are an overflow page number, not record data). Mirrors the
    formula in SQLite's file-format doc; assumes 0 reserved bytes per page,
    which is what Messages uses.
    """
    if page_size is None:
        return payload_size
    usable = page_size
    max_local = usable - 35
    if payload_size <= max_local:
        return payload_size
    min_local = ((usable - 12) * 32 // 255) - 23
    local = min_local + (payload_size - min_local) % (usable - 4)
    return local if local <= max_local else min_local


def _decode_exact(raw: bytes) -> str | None:
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        return _decode_prefix(raw)


def _decode_prefix(raw: bytes) -> str | None:
    """Longest valid UTF-8 prefix, minus trailing non-printable characters.

    Used when the text's exact end is unknown: whatever integer column bytes
    follow the text must not make the whole hit vanish (a strict decode of the
    full slice used to raise and drop it) nor leak a junk trailing character.
    """
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        text = raw[: exc.start].decode("utf-8")
    end = len(text)
    while end and not (text[end - 1].isprintable() or text[end - 1] in "\t\n\r"):
        end -= 1
    return text[:end] or None


def _looks_like_index_entry(after: bytes) -> bool:
    match = _GUID_SHAPED.search(after, 0, _INDEX_LOOKAHEAD + 36)
    return match is not None and match.start() <= _INDEX_LOOKAHEAD


def _looks_like_text(chunk: bytes) -> bool:
    """Heuristic: does a full window decode to mostly-printable UTF-8?

    Used only to decide whether a marker-less GUID hit is a truncated long
    message (report it) versus incidental binary (ignore it). Deliberately
    lenient on encoding — a boundary that splits a multi-byte sequence must not
    flip the verdict.
    """
    if not chunk:
        return False
    probe = chunk.decode("utf-8", errors="ignore")
    if not probe:
        return False
    printable = sum(1 for ch in probe if ch.isprintable() or ch in "\t\n\r")
    return printable >= len(probe) * _TRUNCATION_PRINTABLE_RATIO


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--json", action="store_true")
    parser.add_argument(
        "--window",
        type=int,
        default=DEFAULT_WINDOW,
        help=f"bytes after each GUID hit to scan for the text terminator (default {DEFAULT_WINDOW})",
    )
    parser.add_argument(
        "--db",
        type=Path,
        default=None,
        help="fallback database file (e.g. the archived chat.db) for overflow pages missing from the WAL",
    )
    parser.add_argument(
        "--stats-json",
        type=Path,
        default=None,
        help="write scan counters (overflow_followed, overflow_unfollowed, ...) to this file as JSON",
    )
    parser.add_argument("wal_path", type=Path)
    parser.add_argument("guid")
    args = parser.parse_args()

    if args.window <= 0:
        parser.error("--window must be a positive integer")

    stats: dict[str, int] = {}
    results = extract_candidates(
        args.wal_path, args.guid, window=args.window, fallback_db=args.db, stats=stats
    )
    if args.stats_json is not None:
        args.stats_json.write_text(json.dumps(stats, sort_keys=True) + "\n")
    if args.json:
        print(
            json.dumps(
                [
                    {
                        "offset": candidate.offset,
                        "length": len(candidate.text),
                        "text": candidate.text,
                        "text_b64": base64.b64encode(candidate.text.encode("utf-8")).decode("ascii"),
                        "text_source": candidate.text_source,
                        "confidence": candidate.confidence,
                    }
                    for candidate in results
                ],
                ensure_ascii=False,
            )
        )
        return 0

    for offset, text in results:
        # One physical line per record: raw newlines/tabs in recovered text
        # split the TSV into garbage rows downstream (F-L6). The JSON path
        # carries the exact bytes; this pretty path is for the human report.
        escaped = (
            text.replace("\\", "\\\\")
            .replace("\n", "\\n")
            .replace("\r", "\\r")
            .replace("\t", "\\t")
        )
        print(f"{offset}\t{len(text)}\t{escaped}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
