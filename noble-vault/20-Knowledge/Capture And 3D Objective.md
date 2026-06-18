---
type: memory
domain: capture-3d
status: active
sensitivity: internal
source_path: chat-and-docs
owner: Noble
last_verified: 2026-06-18
aliases: [capture objective, 3d objective]
tags: [capture, 3d, product]
---

# Capture And 3D Objective

## Objective

Capture front-only or front+back of a physical sport card and generate a professional 2.5D/PBR preview that preserves the real card, removes background, corrects perspective and mild curvature, and uses faithful texture.

## Non-Goals For Current Phase

- Card identification.
- Pricing.
- Marketplace flow.
- AI grading.
- Real photogrammetry, Object Capture or gaussian splatting.

## Product Rules

- Bbox is ROI only.
- Final crop requires outer visible physical boundary.
- Preserve full card before removing background.
- If confidence is low, route to Studio Review/manual corners or retake.
- Never save a bad asset automatically.

## Acceptance Direction

Good captures should show no card border loss, no opaque table sliver, no front/back color leakage, no ghosting, no artificial aging and no geometry deformation in the viewer.
