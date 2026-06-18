---
type: checklist
domain: capture-3d
status: active
sensitivity: internal
source_path: calibration/run.sh
owner: Noble
last_verified: 2026-06-18
aliases: [quality gates, known issues]
tags: [qa, capture, calibration]
---

# Known Issues And Quality Gates

## Known Issues

- Front side is more failure-prone than back side because internal art/text rectangles can attract detectors and border contrast may be lower.
- Slight angle, curvature and perspective can cause rectangular crops to cut physical side borders.
- Background/table slivers can remain when the crop expands to preserve the full card.
- Aggressive texture enhancement can make a card look aged.
- Multi-frame merge can ghost text/logos if registration is weak.

## Quality Gates

- Aspect final for standard card: approximately `0.716 ± 0.01`.
- Auto-accepted skew after rectification: `<= 0.75°`.
- `borderLossPx` should be zero for good captures.
- No opaque table/background pixels outside the card boundary in final cutout.
- No front/back color leakage.
- No visible ghosting in text/logos.
- Texture height target around 2100 px for high-quality viewer assets.

## Routing

- Incomplete card, severe blur, extreme glare, missing edge: retake.
- Border/corner uncertainty, mild sliver, questionable skew: Studio Review/manual rescue.
- Clean mask/polygon, strong corners, low sliver, faithful texture: auto-accept.
