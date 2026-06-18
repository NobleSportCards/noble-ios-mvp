# Dataset And Model Map

Last verified: 2026-06-18.

## Main Dataset

Path: `/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616`

Default detector data:

```text
data.yaml
train: yolo_gold_clean/images/train
val: yolo_gold_clean/images/val
test: yolo_gold_clean/images/test
class: 0 card
```

Current local README reports the active baseline as strict62: 49 train, 5 val, 8 test, 62 images with reviewed detection boxes. Older manifests preserve a 71-image gold-clean state; always inspect current `data.yaml` and validator output before relying on older summaries.

## Segmentation Dataset

Approved target:

```text
/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/segmentation_outer_card_approved
class: card_visible_outer_boundary
```

Status as of 2026-06-18: approved segmentation dataset is empty; Roboflow has uploaded images pending manual polygon annotation.

## Roboflow

- Workspace: `ryans-workspace-geojd`
- Project: `noble-card-boundary`
- Type: instance segmentation
- URL: https://app.roboflow.com/ryans-workspace-geojd/noble-card-boundary
- Secret handling: API key is local only; do not read or store it in notes.

## Local Models

- Baseline detector installed in `NobleApp/Resources/ML`.
- Segmenter target name: `NobleOuterCardSegmenter.mlpackage`.
- Export YOLO-seg CoreML with `nms=False` so app parser can combine raw detection attributes and prototype masks.

## Review Evidence

Primary contact sheets and reviews live under:

```text
/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/review
/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/segmentation_outer_card_candidates/review
/Users/larissamiyoshi/Documents/Noble/datasets/*/review
```

Do not train from candidate labels. Candidate polygons are review aids only.
