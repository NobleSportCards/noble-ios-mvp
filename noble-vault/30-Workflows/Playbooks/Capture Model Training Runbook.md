---
type: runbook
domain: ml
status: active
sensitivity: internal
source_path: /Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/SEGMENTATION_TRAINING_READINESS.md
owner: Noble
last_verified: 2026-06-18
aliases: [training runbook, segmentation training]
tags: [ml, yolo, roboflow]
---

# Capture Model Training Runbook

## Precondition

Approved polygon labels must exist in:

`/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/segmentation_outer_card_approved`

Do not use candidate labels or detector boxes as segmentation ground truth.

## Sync Roboflow Version

```bash
/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/.venv/bin/python \
  /Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/tools/roboflow_segmentation_sync.py \
  --download-version <VERSION_NUMBER> \
  --format yolov8
```

## Validate Approved Labels

```bash
/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/.venv/bin/python \
  /Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/tools/validate_segmentation_dataset.py \
  /Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/segmentation_outer_card_approved \
  --out-dir /Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/segmentation_outer_card_approved/review
```

## Train And Export

```bash
/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/tools/train_outer_card_segmenter.sh
```

The target model is `NobleOuterCardSegmenter.mlpackage`.

If the Ultralytics CLI is missing, install it only after approved labels exist:

```bash
/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/.venv/bin/python -m pip install ultralytics coremltools
```

## Evaluate

Run visual inference QA on real iPhone images, quarantines and hard cases. Any clipped boundary, polluted mask or bbox-only output blocks installation.
