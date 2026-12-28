#!/usr/bin/env python3
"""Merge GUID-adjacent candidates from a live chat.db-wal and the rolling
wal-history/ buffer (issue #67) into a single JSON array on stdout.

Each candidate is tagged with the source filename so the recovery report can
distinguish "found in the live WAL" from "found in a snapshot taken N seconds
before the retract", with `text_source` ("text" or "attributedBody") naming
the message column it was decoded from, and with `confidence` ("low" when an
overflow chain was completed from the fallback database). Identical text
payloads are deduped (first source wins, unless a later source has the same
text at high confidence and the first only at low).
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import sys
from pathlib import Path

# Re-use the existing extractor.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from wal_extract import _new_stats, extract_candidates  # noqa: E402


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--guid", required=True)
    parser.add_argument("--live", type=Path, required=True,
                        help="Path to chat.db-wal copied into the archive")
    parser.add_argument("--history-dir", type=Path, required=True,
                        help="Directory of *.db-wal snapshots (may be empty)")
    parser.add_argument("--db", type=Path, default=None,
                        help="Fallback database (archived chat.db) for overflow pages missing from a WAL")
    parser.add_argument("--stats-json", type=Path, default=None,
                        help="Write wal_extract scan counters summed over every source to this file")
    args = parser.parse_args()
    fallback_db = args.db if args.db is not None and args.db.is_file() else None
    totals = _new_stats()

    sources: list[tuple[Path, str]] = []
    if args.live.is_file():
        sources.append((args.live, "chat.db-wal"))
    if args.history_dir.is_dir():
        for name in sorted(os.listdir(args.history_dir)):
            if name.endswith(".db-wal"):
                sources.append((args.history_dir / name, name))

    seen: dict[str, int] = {}
    merged: list[dict] = []
    for path, label in sources:
        try:
            stats: dict[str, int] = {}
            candidates = extract_candidates(path, args.guid, fallback_db=fallback_db, stats=stats)
            for key, count in stats.items():
                totals[key] = totals.get(key, 0) + count
            for candidate in candidates:
                offset, text = candidate
                # Full-text dedup (F-L8): a live-WAL candidate must not
                # suppress a DIFFERENT history-buffer text sharing its
                # 120-char prefix. A high-confidence copy replaces a
                # low-confidence one of the same text.
                if text in seen:
                    previous = merged[seen[text]]
                    if previous["confidence"] == "low" and candidate.confidence == "high":
                        previous.update(offset=offset, source=label, confidence="high")
                    continue
                seen[text] = len(merged)
                merged.append({
                    "offset": offset,
                    "length": len(text),
                    "text": text,
                    "text_b64": base64.b64encode(text.encode("utf-8")).decode("ascii"),
                    "source": label,
                    # Which message column the text came from: "text" or
                    # "attributedBody". Additive; older readers ignore it.
                    "text_source": candidate.text_source,
                    # "low" when an overflow chain was completed from the
                    # fallback database (pages may postdate the unsend).
                    "confidence": candidate.confidence,
                })
        except OSError:
            continue

    if args.stats_json is not None:
        args.stats_json.write_text(json.dumps(totals, sort_keys=True) + "\n")
    json.dump(merged, sys.stdout, ensure_ascii=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
