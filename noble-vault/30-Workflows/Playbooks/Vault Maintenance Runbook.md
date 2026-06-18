---
type: runbook
domain: workflows
status: active
sensitivity: internal
source_path: scripts/ai-tooling
owner: Noble
last_verified: 2026-06-18
aliases: [vault maintenance]
tags: [vault, maintenance]
---

# Vault Maintenance Runbook

## After Meaningful Vault Edits

```bash
python3 scripts/ai-tooling/validate_obsidian_vault.py --check
python3 scripts/ai-tooling/obsidian_fts.py rebuild
python3 scripts/ai-tooling/obsidian_fts.py check
```

## Note Rules

- Keep one note per durable topic.
- Update existing notes instead of duplicating.
- Use exact dates.
- Link source evidence.
- Separate observed facts from inferences.
- Never store secrets or raw sensitive payloads.
