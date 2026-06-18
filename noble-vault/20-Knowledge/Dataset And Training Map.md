---
type: reference
domain: ml
status: active
sensitivity: internal
source_path: /Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/README.md
owner: Noble
last_verified: 2026-06-18
aliases: [dataset map, training map]
tags: [dataset, yolo, segmentation]
---

# Dataset And Training Map

## Main External Dataset

`/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616`

Current local README states the default `data.yaml` uses a strict62 detector baseline:

- train: 49
- val: 5
- test: 8
- total: 62
- class: `card`

Older manifests mention a 71-image gold-clean state. Treat current `data.yaml` plus validator output as authoritative.

## Detection Baseline

Detection boxes are reviewed for ROI seeding. They are not enough for final crop quality.

## Required Segmentation

Instance segmentation class:

```text
card_visible_outer_boundary
```

Polygon must trace the visible physical card boundary with perspective and rounded corners. Do not include table, hand, sleeve, slab, shadow, glare bloom or inner art rectangles.

## Roboflow State

Roboflow project is created and images are uploaded for manual polygon annotation.

Latest check on 2026-06-18:

- project: `Noble Card Boundary`
- type: instance segmentation
- uploaded rows: 72
- unannotated: 72
- export versions: none

Local approved segmentation dataset is empty until a reviewed Roboflow version export is downloaded and validated.

Current candidate audit for review only:

`/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/segmentation_outer_card_candidates_goal_20260618/review/audit_strict_goal_20260618/audit.csv`

## Training Gate

Do not train YOLO-seg from candidate labels. Training script should run only after approved polygon labels exist and strict validator passes.
