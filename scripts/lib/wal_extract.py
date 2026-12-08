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

`extract_candidates` still returns `(offset, text)` pairs; each pair is a
`Candidate` carrying an extra `text_source` attribute (`"text"` or
`"attributedBody"`) that tuple-unpacking callers never see.
"""

from __future__ import annotations

import argparse
import base64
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

TEXT_SOURCE_INLINE = "text"
TEXT_SOURCE_ATTRIBUTED_BODY = "attributedBody"


class Candidate(tuple):
    """An `(offset, text)` pair that also records which column it came from.

    Subclassing tuple keeps every existing `for offset, text in ...` caller and
    `== [(offset, text)]` comparison working unchanged.
    """

    def __new__(cls, offset: int, text: str, text_source: str = TEXT_SOURCE_INLINE):
        obj = super().__new__(cls, (offset, text))
        obj.text_source = text_source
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
) -> list[Candidate]:
    data = wal_path.read_bytes()
    needle = guid.encode("utf-8")
    page_size = _wal_page_size(data)
    hits: list[int] = []
    start = 0
    while True:
        offset = data.find(needle, start)
        if offset < 0:
            break
        hits.append(offset)
        start = offset + 1

    seen: set[str] = set()
    results: list[Candidate] = []
    truncated_hits = 0
    eof_hits = 0
    overflow_hits = 0

    def emit(offset: int, text: str | None, text_source: str) -> None:
        if not text or not any(char.isprintable() for char in text):
            return
        # Dedup on the FULL text: two pre-retract page versions of a long
        # message can share a 120-char prefix and differ after it — the
        # prefix key silently discarded one of them (F-L8), potentially the
        # candidate whose exact length matches the retraction metadata.
        # An attributedBody copy identical to the inline text collapses too.
        if text in seen:
            return
        seen.add(text)
        results.append(Candidate(offset, text, text_source))

    for offset in hits:
        guid_end = offset + len(needle)
        record = _locate_record(data, offset, len(needle))
        if record is not None:
            columns, guid_index, header_start = record
            if not _is_message_shaped(columns, guid_index):
                continue
            record_size = columns[-1][1] + columns[-1][2] - header_start
            limit = min(len(data), header_start + _local_payload_size(record_size, page_size))

            text_type, text_start, text_size = columns[guid_index + 1]
            if text_type != 0 and text_size > 0:
                text_end = text_start + text_size
                if text_end > limit:
                    if text_end > len(data) and limit == len(data):
                        eof_hits += 1
                    else:
                        overflow_hits += 1
                else:
                    emit(offset, _decode_exact(data[text_start:text_end]), TEXT_SOURCE_INLINE)

            for col_type, col_start, col_size in columns[guid_index + 2 :]:
                if col_type < 12 or col_type % 2 or col_size < len(TYPEDSTREAM_MARKER):
                    continue
                if data[col_start : col_start + len(TYPEDSTREAM_MARKER)] != TYPEDSTREAM_MARKER:
                    continue
                blob_end = col_start + col_size
                body = decode_nsstring_strict(data[col_start : min(blob_end, limit)])
                if body is None and blob_end > limit:
                    overflow_hits += 1
                emit(offset, body, TEXT_SOURCE_ATTRIBUTED_BODY)
                break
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
    return results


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
    parser.add_argument("wal_path", type=Path)
    parser.add_argument("guid")
    args = parser.parse_args()

    if args.window <= 0:
        parser.error("--window must be a positive integer")

    results = extract_candidates(args.wal_path, args.guid, window=args.window)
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
