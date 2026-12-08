#!/usr/bin/env python3
"""Pull the plain-text NSString out of an NSArchiver "typedstream" blob.

`message.attributedBody` (and every `ec` revision in `message_summary_info`)
is an `NSAttributedString` archived with the legacy NSArchiver format. Its
plain-text payload sits behind a stable byte pattern:

    \\x94\\x84\\x01\\x2b <length> <utf-8 bytes> \\x86

For lengths >= 0x81 the length is multi-byte; see `read_length`.

Shared by `scripts/edit-history.py` (edit chains) and `wal_extract.py`
(attributedBody bodies sitting in WAL frames). No optional `typedstream`
Python module needed.
"""

from __future__ import annotations

import re

# Start of the attributedBody column value.
TYPEDSTREAM_MARKER = b"\x04\x0bstreamtyped"

# typedstream NSString-with-plain-text marker.
NSSTRING_INIT_MARKER = b"\x94\x84\x01\x2b"


def read_length(data: bytes, pos: int) -> tuple[int, int]:
    """Decode a typedstream length prefix. Returns (length, new_pos)."""
    if pos >= len(data):
        return -1, pos
    head = data[pos]
    pos += 1
    if head < 0x81:
        return head, pos
    if head == 0x81:
        if pos + 2 > len(data):
            return -1, pos
        return int.from_bytes(data[pos:pos + 2], "little"), pos + 2
    if head == 0x82:
        if pos + 4 > len(data):
            return -1, pos
        return int.from_bytes(data[pos:pos + 4], "little"), pos + 4
    return -1, pos


def decode_typedstream_string(blob: bytes) -> str | None:
    """Pull the NSString payload out of an NSAttributedString typedstream blob.

    Uses a stable byte pattern (`\\x94\\x84\\x01\\x2b <length> <utf-8> \\x86`)
    that holds for plain-text messages on Sequoia / Darwin 24.x. Returns None
    if the marker isn't present (e.g. attachments, certain rich-text edits).
    """
    if not blob:
        return None
    idx = blob.find(NSSTRING_INIT_MARKER)
    if idx < 0:
        return None
    pos = idx + len(NSSTRING_INIT_MARKER)
    length, pos = read_length(blob, pos)
    if length < 0 or pos + length > len(blob):
        return fallback_extract(blob, idx)
    return blob[pos:pos + length].decode("utf-8", errors="replace")


def fallback_extract(blob: bytes, anchor: int) -> str | None:
    """Last-resort: longest UTF-8 run between NSString marker and \\x86."""
    end = blob.find(b"\x86", anchor)
    if end < 0:
        end = len(blob)
    segment = blob[anchor + len(NSSTRING_INIT_MARKER):end]
    runs = re.findall(rb"[\x20-\x7e\xc2-\xfd][\x20-\x7e\x80-\xfd]{2,}", segment)
    runs = [r for r in runs if b"NSString" not in r and b"NSDictionary" not in r]
    if not runs:
        return None
    longest = max(runs, key=len)
    text = re.sub(rb"^[^A-Za-z\xc0-\xff]+", b"", longest)
    try:
        return text.decode("utf-8", errors="replace")
    except UnicodeDecodeError:
        return None


def decode_nsstring_strict(blob: bytes, search_limit: int = 256) -> str | None:
    """Exact-length, strict-UTF-8 variant for forensic byte scans.

    Unlike `decode_typedstream_string`, this never guesses: the NSString
    marker must appear within `search_limit` bytes of the blob start (the
    class-chain preamble is ~60 bytes; a marker further out belongs to some
    other record), the declared length must fit inside `blob`, and the bytes
    must be valid UTF-8. Anything else returns None.
    """
    if not blob:
        return None
    idx = blob.find(NSSTRING_INIT_MARKER, 0, search_limit + len(NSSTRING_INIT_MARKER))
    if idx < 0:
        return None
    length, pos = read_length(blob, idx + len(NSSTRING_INIT_MARKER))
    if length <= 0 or pos + length > len(blob):
        return None
    try:
        return blob[pos:pos + length].decode("utf-8")
    except UnicodeDecodeError:
        return None
