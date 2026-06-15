#!/bin/zsh
# Builds the macOS calibration harness against the REAL (UIKit-free) detection
# + geometry code, then runs the capture→rectify→cutout→color pipeline on the
# golden set (the committed asset fixtures). Outputs PNGs to /tmp/cal_out.
set -e
cd "$(dirname "$0")/.."
swiftc -O \
  calibration/cardpipe.swift \
  NobleApp/Features/Capture/CaptureGeometry.swift \
  NobleApp/Features/Capture/CardBoundaryRefiner.swift \
  NobleApp/Features/Capture/CardEdgeRefiner.swift \
  NobleApp/Features/Capture/RectangleDetector.swift \
  -o /tmp/cardpipe
rm -rf /tmp/cal_out
/tmp/cardpipe /tmp/cal_out NobleApp/Assets.xcassets/golden*.imageset/*.jpg
echo "outputs in /tmp/cal_out"
