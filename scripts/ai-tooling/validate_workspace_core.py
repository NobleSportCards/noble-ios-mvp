#!/usr/bin/env python3
"""Validate Noble's agent workspace layer without reading secret values."""

from __future__ import annotations

import argparse
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]

REQUIRED_PATHS = [
    "AGENTS.md",
    "CLAUDE.md",
    "agent-docs/README.md",
    "agent-docs/repo-map.yaml",
    "workspace-core/manifest.json",
    "noble-vault/00-System/Agent Operating Manual.md",
    "noble-vault/10-Agent-Memory/Memory Index.md",
    "scripts/ai-tooling/validate_workspace_core.py",
    "scripts/ai-tooling/validate_obsidian_vault.py",
    "scripts/ai-tooling/obsidian_fts.py",
    "artifacts",
    "search-indexes",
    ".secrets",
]

SECRET_LIKE_NAMES = {
    ".env",
    ".env.local",
    "Secrets.xcconfig",
    "id_rsa",
    "id_ed25519",
}


def fail(message: str, failures: list[str]) -> None:
    failures.append(message)
    print(f"FAIL {message}")


def ok(message: str) -> None:
    print(f"OK   {message}")


def validate_required_paths(failures: list[str]) -> None:
    for rel in REQUIRED_PATHS:
        path = ROOT / rel
        if path.exists():
            ok(f"exists: {rel}")
        else:
            fail(f"missing: {rel}", failures)


def validate_secret_directory(failures: list[str]) -> None:
    path = ROOT / ".secrets"
    if not path.exists():
        return
    mode = path.stat().st_mode & 0o777
    if mode == 0o700:
        ok(".secrets mode is 700")
    else:
        fail(f".secrets mode is {oct(mode)}, expected 0o700", failures)


def validate_gitignore(failures: list[str]) -> None:
    gitignore = ROOT / ".gitignore"
    if not gitignore.exists():
        fail("missing .gitignore", failures)
        return
    text = gitignore.read_text(encoding="utf-8")
    for needle in ["Config/Secrets.xcconfig", ".secrets/", "search-indexes/"]:
        if needle in text:
            ok(f".gitignore contains {needle}")
        else:
            fail(f".gitignore missing {needle}", failures)


def warn(message: str) -> None:
    print(f"WARN {message}")


def validate_no_unapproved_secret_like_files(failures: list[str]) -> None:
    for path in ROOT.rglob("*"):
        if ".git" in path.parts or ".secrets" in path.parts:
            continue
        if path.name in SECRET_LIKE_NAMES and path.name != "Secrets.example.xcconfig":
            rel = path.relative_to(ROOT)
            # Existing repo-local secret files may be required by local tooling. The
            # validator must not read them. They are acceptable only as off-limits
            # files covered by .gitignore and workspace rules.
            if path.name.startswith(".env") or str(rel) == "Config/Secrets.xcconfig":
                warn(f"secret-like off-limits file present: {rel}")
            else:
                fail(f"secret-like file present outside approved storage: {rel}", failures)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true", help="Run validation checks")
    args = parser.parse_args()
    if not args.check:
        parser.error("use --check")

    failures: list[str] = []
    validate_required_paths(failures)
    validate_secret_directory(failures)
    validate_gitignore(failures)
    validate_no_unapproved_secret_like_files(failures)

    if failures:
        print(f"\n{len(failures)} workspace validation failure(s)")
        return 1
    print("\nworkspace validation passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
