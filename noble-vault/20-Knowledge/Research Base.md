---
type: reference
domain: research
status: active
sensitivity: internal
source_path: docs/scanner-3d-analise-e-roadmap.md
owner: Noble
last_verified: 2026-06-18
aliases: [research]
tags: [research, capture, 3d]
---

# Research Base

## Core Decision

Cards should be rendered as 2.5D/PBR assets, not reconstructed with photogrammetry or gaussian splatting. Flat, thin, glossy objects are poor targets for true 3D reconstruction; product quality comes from accurate texture capture, segmentation, geometry and material rendering.

## Technical Anchors

- Apple Vision rectangle, tracking and segmentation APIs.
- AVFoundation still/burst capture, focus/exposure control and zoom.
- OpenCV perspective transforms, contour refinement, corner refinement and homography.
- Three.js PBR materials and texture filtering.
- Instance segmentation for exact visible outer boundary.

## Competitive Context

Collectors already have utility scanners for identification/pricing. Noble's opportunity is the premium visual twin/showcase flow: self-serve 3D asset generation from the user's own card.
