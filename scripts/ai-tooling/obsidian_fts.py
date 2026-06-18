#!/usr/bin/env python3
"""SQLite FTS recall for the Noble Obsidian vault."""

from __future__ import annotations

import argparse
import json
import sqlite3
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
VAULT = ROOT / "noble-vault"
INDEX = ROOT / "search-indexes" / "obsidian_fts.sqlite"
EXCLUDED_PARTS = {".obsidian", ".git", ".secrets"}


def iter_notes() -> list[Path]:
    notes: list[Path] = []
    for path in VAULT.rglob("*.md"):
        if any(part in EXCLUDED_PARTS for part in path.parts):
            continue
        notes.append(path)
    return sorted(notes)


def connect() -> sqlite3.Connection:
    INDEX.parent.mkdir(parents=True, exist_ok=True)
    return sqlite3.connect(INDEX)


def rebuild() -> int:
    if not VAULT.exists():
        raise SystemExit(f"missing vault: {VAULT}")
    with connect() as db:
        db.execute("DROP TABLE IF EXISTS notes")
        db.execute("DROP TABLE IF EXISTS notes_fts")
        db.execute("CREATE TABLE notes(path TEXT PRIMARY KEY, title TEXT, body TEXT)")
        db.execute("CREATE VIRTUAL TABLE notes_fts USING fts5(path, title, body)")
        for path in iter_notes():
            rel = str(path.relative_to(ROOT))
            body = path.read_text(encoding="utf-8")
            title = path.stem
            db.execute("INSERT INTO notes(path, title, body) VALUES (?, ?, ?)", (rel, title, body))
            db.execute("INSERT INTO notes_fts(path, title, body) VALUES (?, ?, ?)", (rel, title, body))
        db.commit()
        count = db.execute("SELECT COUNT(*) FROM notes").fetchone()[0]
    print(f"rebuilt {INDEX} with {count} notes")
    return 0


def check() -> int:
    if not INDEX.exists():
        print(f"missing index: {INDEX}")
        return 1
    with connect() as db:
        count = db.execute("SELECT COUNT(*) FROM notes").fetchone()[0]
    print(f"obsidian FTS index ok: {count} notes")
    return 0 if count > 0 else 1


def recall(query: str, limit: int, fmt: str) -> int:
    if not INDEX.exists():
        rebuild()
    sql = """
        SELECT path, title, snippet(notes_fts, 2, '[', ']', ' ... ', 12) AS snippet,
               bm25(notes_fts) AS score
        FROM notes_fts
        WHERE notes_fts MATCH ?
        ORDER BY score
        LIMIT ?
    """
    with connect() as db:
        rows = [
            {"path": path, "title": title, "snippet": snippet, "score": score}
            for path, title, snippet, score in db.execute(sql, (query, limit)).fetchall()
        ]
    if fmt == "json":
        print(json.dumps(rows, indent=2, ensure_ascii=False))
    else:
        for row in rows:
            print(f"{row['path']}: {row['snippet']}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("rebuild")
    sub.add_parser("check")
    recall_parser = sub.add_parser("recall")
    recall_parser.add_argument("query")
    recall_parser.add_argument("--limit", type=int, default=12)
    recall_parser.add_argument("--format", choices=["text", "json"], default="text")
    args = parser.parse_args()

    if args.command == "rebuild":
        return rebuild()
    if args.command == "check":
        return check()
    if args.command == "recall":
        return recall(args.query, args.limit, args.format)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
