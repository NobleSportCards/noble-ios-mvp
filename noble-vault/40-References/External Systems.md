---
type: reference
domain: external-systems
status: active
sensitivity: internal
source_path: chat-and-docs
owner: Noble
last_verified: 2026-06-18
aliases: [external systems]
tags: [roboflow, APIs]
---

# External Systems

## Roboflow

- Workspace: `ryans-workspace-geojd`
- Project: `noble-card-boundary`
- URL: https://app.roboflow.com/ryans-workspace-geojd/noble-card-boundary
- Purpose: manual instance-segmentation polygon annotation for `card_visible_outer_boundary`.
- Secret: use `secret-label:roboflow-api-key`; never store value.

## Ximilar

- Purpose in broader product: card identification, not current Capture + 3D scope.
- Secret: use `secret-label:ximilar-api-key`; never store value.

## Cloud Processing Service

- Local source exists under `cloud/card-processing-service`.
- Treat cloud writes/deploys as explicitly approved actions only.
