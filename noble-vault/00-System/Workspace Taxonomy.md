---
type: reference
domain: project
status: active
sensitivity: internal
source_path: workspace-core/manifest.json
owner: Noble
last_verified: 2026-06-18
aliases: [taxonomy]
tags: [workspace, map]
---

# Workspace Taxonomy

## Layers

- `NobleApp/`: iOS app runtime.
- `NobleTests/`: XCTest validation.
- `docs/`: human technical/product documentation.
- `agent-docs/`: compact navigation for AI agents.
- `noble-vault/`: durable memory, decisions, workflows, source maps.
- `artifacts/`: generated reports, evidence and handovers.
- `scripts/ai-tooling/`: workspace validation and retrieval tooling.
- `search-indexes/`: derived SQLite FTS indexes.
- `calibration/`: capture processing calibration harness.
- `/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616`: external ML dataset and training scripts.

## Rule

Do not move runtime files into agent folders just to satisfy workspace structure. Use maps and links.
