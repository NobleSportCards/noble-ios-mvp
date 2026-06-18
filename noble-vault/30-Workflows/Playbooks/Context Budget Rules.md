---
type: playbook
domain: workflows
status: active
sensitivity: internal
source_path: workspace-setup-core
owner: Noble
last_verified: 2026-06-18
aliases: [context budget]
tags: [agents, retrieval]
---

# Context Budget Rules

- Use FTS snippets to select paths.
- Read targeted notes before long documents.
- Use exact search for file names, paths, dates, classes, test names and model names.
- Use semantic reasoning only after exact/local retrieval is insufficient.
- Avoid all-source sweeps except for ownership ambiguity, high-risk investigations or source conflicts.
- Stop reading when the current decision is grounded enough to act.
