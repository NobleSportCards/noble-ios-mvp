---
type: reference
domain: capture-3d
status: active
sensitivity: internal
source_path: NobleApp/Features/Capture
owner: Noble
last_verified: 2026-06-18
aliases: [capture pipeline]
tags: [capture, architecture]
---

# Capture Pipeline Architecture

## Target Pipeline

```text
capture still or burst
-> best frame selection
-> detector/segmenter ROI
-> outer-card segmentation mask or polygon
-> boundary refinement with OpenCV/Vision
-> corner and curved-edge fit
-> completeness and quality gates
-> crop complete card first
-> deskew/homography or mild warp
-> rounded-corner matte and defringe
-> faithful texture profile
-> Three.js 2.5D viewer
```

## Important Modules

- `NobleApp/Features/Capture/CameraController.swift`
- `NobleApp/Features/Capture/CameraView.swift`
- `NobleApp/Features/Capture/CaptureQualityGate.swift`
- `NobleApp/Features/Capture/CardProcessingPipeline.swift`
- `NobleApp/Features/Capture/PerspectiveRectifier.swift`
- `NobleApp/Features/Capture/CardMatteService.swift`
- `NobleApp/Features/Capture/MLCardDetector.swift`
- `NobleApp/Features/Capture/OpenCVCardPipeline.swift`
- `NobleApp/Features/Viewer/CardViewerView.swift`
- `NobleApp/Features/Viewer/viewer.html`

## Architectural Constraint

The detector may propose location. It does not own final geometry. Trusted final geometry comes from `mlSegOuterCard` or from manual rescue/refined physical boundary evidence.
