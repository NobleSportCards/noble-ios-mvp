---
type: reference
domain: tools
status: active
sensitivity: internal
source_path: scripts
owner: Noble
last_verified: 2026-06-18
aliases: [tools map]
tags: [tools, commands]
---

# Source Map - Tools And Commands

## Workspace Tooling

```bash
python3 scripts/ai-tooling/validate_workspace_core.py --check
python3 scripts/ai-tooling/validate_obsidian_vault.py --check
python3 scripts/ai-tooling/obsidian_fts.py rebuild
python3 scripts/ai-tooling/obsidian_fts.py recall "capture 3d" --limit 12 --format json
```

## App Validation

```bash
xcodebuild test -scheme Noble -destination 'platform=iOS Simulator,name=iPhone 17' CODE_SIGNING_ALLOWED=NO
./calibration/run.sh
```

## Dataset Validation

```bash
python3 /Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/tools/validate_yolo_detection_dataset.py \
  --data /Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616/data.yaml
```

Segmentation validation is documented in [[Capture Model Training Runbook]].
