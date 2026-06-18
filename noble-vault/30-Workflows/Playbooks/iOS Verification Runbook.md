---
type: runbook
domain: ios
status: active
sensitivity: internal
source_path: CLAUDE.md
owner: Noble
last_verified: 2026-06-18
aliases: [ios verification]
tags: [ios, xcode, qa]
---

# iOS Verification Runbook

## Project Generation

`project.yml` is the XcodeGen source of truth. After adding app resources or source files:

```bash
xcodegen generate
```

## Simulator Tests

```bash
xcodebuild test -scheme Noble -destination 'platform=iOS Simulator,name=iPhone 17' CODE_SIGNING_ALLOWED=NO
```

Simulator tests verify logic, parsing, image processing and viewer plumbing, but not camera behavior.

## Calibration

```bash
./calibration/run.sh
```

Calibration failures are evidence. Do not hide them with aggressive image cleanup that cuts card edges.

## Physical Device

Real capture requires iPhone. Verify front/back capture, manual rescue, cutout, saved asset and 3D preview on device before claiming capture quality.
