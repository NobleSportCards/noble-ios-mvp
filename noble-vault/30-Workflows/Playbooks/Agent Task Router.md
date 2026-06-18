---
type: playbook
domain: workflows
status: active
sensitivity: internal
source_path: workspace-setup-core
owner: Noble
last_verified: 2026-06-18
aliases: [task router]
tags: [agents, workflow]
---

# Agent Task Router

## Route

1. Classify request: code, capture QA, ML/dataset, docs/vault, design, external system, or handoff.
2. Search vault with a specific query.
3. Read one source map plus one to three atomic notes.
4. Confirm owner path in `agent-docs/repo-map.yaml`.
5. Apply [[Evidence Hierarchy]] if sources disagree.
6. Apply [[Context Budget Rules]] before expanding context.
7. Run relevant validations before final handoff.

## Minimal Context Bundles

- Capture bug: `Capture And 3D Objective`, `Capture Pipeline Architecture`, `Known Issues And Quality Gates`, relevant code.
- ML training: `Dataset And Training Map`, `Models And ML Artifacts`, `Capture Model Training Runbook`.
- Workspace setup: `Agent Operating Manual`, `Workspace Taxonomy`, validation scripts.
