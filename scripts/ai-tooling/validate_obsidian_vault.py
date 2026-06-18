#!/usr/bin/env python3
"""Validate basic Obsidian note hygiene for Noble's vault."""

from __future__ import annotations

import argparse
import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
VAULT = ROOT / "noble-vault"
REQUIRED_FRONTMATTER_KEYS = {
    "type",
    "domain",
    "status",
    "sensitivity",
    "source_path",
    "owner",
    "last_verified",
    "aliases",
    "tags",
}
ALLOWED_TYPES = {
    "index",
    "moc",
    "memory",
    "runbook",
    "playbook",
    "checklist",
    "reference",
    "decision",
    "incident-pattern",
    "template",
    "archive-manifest",
}
WIKILINK_RE = re.compile(r"\[\[([^\]|#]+)")


def parse_frontmatter(text: str) -> dict[str, str] | None:
    if not text.startswith("---\n"):
        return None
    end = text.find("\n---", 4)
    if end == -1:
        return None
    result: dict[str, str] = {}
    for line in text[4:end].splitlines():
        if ":" not in line:
            continue
        key, value = line.split(":", 1)
        result[key.strip()] = value.strip()
    return result


def note_stems() -> set[str]:
    return {path.stem for path in VAULT.rglob("*.md")}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if not args.check:
        parser.error("use --check")

    failures: list[str] = []
    if not VAULT.exists():
        print(f"FAIL missing vault: {VAULT}")
        return 1

    stems = note_stems()
    notes = sorted(path for path in VAULT.rglob("*.md") if ".obsidian" not in path.parts)
    for path in notes:
        rel = path.relative_to(ROOT)
        text = path.read_text(encoding="utf-8")
        fm = parse_frontmatter(text)
        if fm is None:
            failures.append(f"{rel}: missing frontmatter")
            continue
        missing = REQUIRED_FRONTMATTER_KEYS - set(fm)
        if missing:
            failures.append(f"{rel}: missing frontmatter keys {sorted(missing)}")
        note_type = fm.get("type", "")
        if note_type not in ALLOWED_TYPES:
            failures.append(f"{rel}: unsupported type {note_type!r}")
        for link in WIKILINK_RE.findall(text):
            if link not in stems:
                failures.append(f"{rel}: unresolved wikilink [[{link}]]")

    if failures:
        for item in failures:
            print(f"FAIL {item}")
        print(f"\n{len(failures)} vault validation failure(s)")
        return 1

    print(f"vault validation passed ({len(notes)} notes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
