---
type: reference
domain: ml
status: active
sensitivity: internal
source_path: NobleApp/Resources/ML
owner: Noble
last_verified: 2026-06-18
aliases: [model map, ml artifacts]
tags: [ml, coreml, yolo]
---

# Models And ML Artifacts

## App Model Directory

`NobleApp/Resources/ML`

Known roles:

- `NobleOuterCardDetector.mlpackage`: baseline detector for ROI.
- `NobleOuterCardSegmenter.mlpackage`: target production segmenter name after YOLO-seg export.

## External Training Runs

Main dataset run root:

`/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/runs`

## Export Rule

For Ultralytics YOLO-seg CoreML export, use `nms=False`. The app parser must receive raw segmentation tensors, not only object observations or NMS boxes.

## Do Not

- Do not install a detector as a segmenter.
- Do not accept `VNRecognizedObjectObservation` as segmentation.
- Do not store model weights in Obsidian notes.
