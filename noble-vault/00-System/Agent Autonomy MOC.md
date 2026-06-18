---
type: moc
domain: project
status: active
sensitivity: internal
source_path: AGENTS.md
owner: Noble
last_verified: 2026-06-18
aliases: [autonomy moc]
tags: [agents, autonomy]
---

# Agent Autonomy MOC

- [[Agent Operating Manual]]
- [[Workspace Taxonomy]]
- [[Security And Secrets]]
- [[Agent Quality Contract]]
- [[Agent Task Router]]
- [[Evidence Hierarchy]]
- [[Context Budget Rules]]
- [[Vault Maintenance Runbook]]

## Autonomy Boundaries

Agents may inspect local non-secret files, run non-destructive validators, and create workspace documentation requested by the user. Agents may not mutate external systems, publish, commit, deploy, change credentials, or rewrite user work without explicit current-turn approval.
