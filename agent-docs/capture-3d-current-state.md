# Capture + 3D Current State

Last verified: 2026-06-18.

## Product Target

Noble Capture + 3D must capture front-only or front+back of a physical sport card, recover the exact visible outer boundary, remove table/background, correct perspective and mild curvature, produce faithful textures, and render a professional 2.5D/PBR preview.

## Key Engineering Rule

YOLO detection boxes are ROI seeds only. They must never be treated as final crop, matte, or 3D texture authority. The final crop path is:

```text
still photo
-> detector/segmenter locates ROI
-> instance segmentation mask/polygon finds visible outer boundary
-> OpenCV/Vision geometric refinement
-> external corners/quad + rounded-edge awareness
-> quality gate
-> homography or mild warp
-> RGBA cutout with defringe
-> faithful texture
-> Three.js 2.5D viewer
```

## Current Known State

- App has local detector and ML segmenter plumbing.
- Detector baseline exists and is useful as ROI only.
- Production segmenter CoreML is not complete until Roboflow polygon labels are reviewed, exported, trained and installed.
- Calibration can identify background sliver failures; preserving the card edge takes priority over aggressive cleanup.
- Capture verification requires a physical iPhone.

## Critical Failure Modes

- Front crop cuts silver/gray border.
- Back/front texture leaks, especially blue back edge leaking into front.
- Table sliver remains visible in 3D.
- Texture enhancement makes card look aged or degraded.
- Multi-frame glare merge causes ghosting.
- Live guide oscillates between dashed guide and unstable quad.
- Manual corner adjustment still crops rounded edges if the boundary model is too rectangular.
