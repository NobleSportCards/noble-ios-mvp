---
type: runbook
domain: project
status: active
sensitivity: internal
source_path: AGENTS.md
owner: Noble
last_verified: 2026-06-18
aliases: [agent manual, operating manual]
tags: [agents, workspace]
---

# Agent Operating Manual

## Purpose

This vault is the durable memory and operating layer for Noble agents. It does not replace runtime code, tests, or current user instructions. It helps agents find the smallest reliable context bundle before acting.

## Start Every Session

1. Confirm the cwd is inside the Noble repo.
2. Read `AGENTS.md`.
3. Search the FTS index for the task topic.
4. Read one map note plus one to three atomic notes.
5. Inspect current code/tests only after source ownership is clear.
6. State assumptions when evidence is incomplete.

## Do Not Read Or Store Secrets

Never read or index `Config/Secrets.xcconfig`, `.env*`, `.secrets/`, API keys, token caches, private keys or credentials. Use labels such as `secret-label:roboflow-api-key` instead.

## Noble-Specific Default

For Capture + 3D work, the target is exact visible outer-card boundary segmentation and geometric refinement. Detection boxes are ROI seeds only and must not become crop authority.

## Validation Before Handoff

Use the smallest relevant checks. For workspace changes:

```bash
python3 scripts/ai-tooling/validate_workspace_core.py --check
python3 scripts/ai-tooling/validate_obsidian_vault.py --check
python3 scripts/ai-tooling/obsidian_fts.py rebuild
python3 scripts/ai-tooling/obsidian_fts.py check
```

For app changes, prefer existing XCTest and calibration commands documented in `AGENTS.md`.
