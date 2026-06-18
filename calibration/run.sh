#!/bin/zsh
# Builds the macOS calibration harness against the REAL (UIKit-free) detection
# + geometry code, then runs the capture→rectify→cutout→color pipeline on the
# golden set (the committed asset fixtures). Outputs PNGs to /tmp/cal_out.
set -e
cd "$(dirname "$0")/.."
swiftc -O \
  calibration/cardpipe.swift \
  NobleApp/Features/Capture/AspectRecovery.swift \
  NobleApp/Features/Capture/CaptureGeometry.swift \
  NobleApp/Features/Capture/CardBoundaryRefiner.swift \
  NobleApp/Features/Capture/CardEdgeRefiner.swift \
  NobleApp/Features/Capture/RectangleDetector.swift \
  -o /tmp/cardpipe
rm -rf /tmp/cal_out
LOG=/tmp/cal_out.log
/tmp/cardpipe /tmp/cal_out NobleApp/Assets.xcassets/golden*.imageset/*.jpg | tee "$LOG"

# Hard calibration guards. The beta target is 0.75° final skew, but the current
# golden set still contains known hard captures above that; keep the default
# ceiling at the current calibrated envelope and ratchet it down with:
#   NOBLE_CALIBRATION_MAX_SKEW=0.75 ./calibration/run.sh
MAX_SKEW="${NOBLE_CALIBRATION_MAX_SKEW:-4.5}"
TARGET_SKEW="${NOBLE_CALIBRATION_TARGET_SKEW:-0.75}"
MAX_BORDER_LOSS="${NOBLE_CALIBRATION_MAX_BORDER_LOSS:-96}"
TARGET_BORDER_LOSS="${NOBLE_CALIBRATION_TARGET_BORDER_LOSS:-2}"
MAX_SLIVER="${NOBLE_CALIBRATION_MAX_SLIVER:-96}"
MAX_OPAQUE_BG="${NOBLE_CALIBRATION_MAX_OPAQUE_BG:-4}"
MAX_BG_SLIVER_SCORE="${NOBLE_CALIBRATION_MAX_BG_SLIVER_SCORE:-0.0025}"
MAX_RGB_CONTAM="${NOBLE_CALIBRATION_MAX_RGB_CONTAM:-0.035}"
MIN_EDGE_COMPLETE="${NOBLE_CALIBRATION_MIN_EDGE_COMPLETE:-0.970}"
MIN_ALPHA_ASPECT="${NOBLE_CALIBRATION_MIN_ALPHA_ASPECT:-0.706}"
MAX_ALPHA_ASPECT="${NOBLE_CALIBRATION_MAX_ALPHA_ASPECT:-0.728}"
awk \
  -v max_skew="$MAX_SKEW" \
  -v target_skew="$TARGET_SKEW" \
  -v max_border="$MAX_BORDER_LOSS" \
  -v target_border="$TARGET_BORDER_LOSS" \
  -v max_sliver="$MAX_SLIVER" \
  -v max_opaque_bg="$MAX_OPAQUE_BG" \
  -v max_bg_sliver_score="$MAX_BG_SLIVER_SCORE" \
  -v max_rgb_contam="$MAX_RGB_CONTAM" \
  -v min_edge_complete="$MIN_EDGE_COMPLETE" \
  -v min_alpha_aspect="$MIN_ALPHA_ASPECT" \
  -v max_alpha_aspect="$MAX_ALPHA_ASPECT" '
  BEGIN { failed = 0; warned = 0 }
  {
    name = $1
    aspect = ""
    skew = ""
    border = ""
    sliver = ""
    alphaAspect = ""
    opaqueBg = ""
    bgSliver = ""
    rgbContam = ""
    edgeComplete = ""
    rect = ""
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^aspect=/) {
        split($i, parts, "=")
        aspect = parts[2] + 0
      }
      if ($i ~ /^skewDeg=/) {
        split($i, parts, "=")
        skew = parts[2] + 0
      }
      if ($i ~ /^borderLoss=/) {
        split($i, parts, "=")
        border = parts[2] + 0
      }
      if ($i ~ /^sliver=/) {
        split($i, parts, "=")
        sliver = parts[2] + 0
      }
      if ($i ~ /^alphaAspect=/) {
        split($i, parts, "=")
        alphaAspect = parts[2] + 0
      }
      if ($i ~ /^opaqueBg=/) {
        split($i, parts, "=")
        opaqueBg = parts[2] + 0
      }
      if ($i ~ /^bgSliver=/) {
        split($i, parts, "=")
        bgSliver = parts[2] + 0
      }
      if ($i ~ /^rgbContam=/) {
        split($i, parts, "=")
        rgbContam = parts[2] + 0
      }
      if ($i ~ /^edgeComplete=/) {
        split($i, parts, "=")
        edgeComplete = parts[2] + 0
      }
      if ($i ~ /^rect=/) {
        split($i, parts, "=")
        rect = parts[2]
      }
    }
    if ($0 !~ /fallback=no/) {
      print "CALIBRATION FAIL " name " fallback path used" > "/dev/stderr"
      failed = 1
    }
    if ($0 !~ /cutout=ok/) {
      print "CALIBRATION FAIL " name " cutout failed" > "/dev/stderr"
      failed = 1
    }
    if (aspect != "") {
      if (aspect < 0.700 || aspect > 0.730) {
        print "CALIBRATION FAIL " name " aspect=" aspect > "/dev/stderr"
        failed = 1
      }
    } else {
      print "CALIBRATION FAIL " name " missing aspect" > "/dev/stderr"
      failed = 1
    }
    if (skew != "") {
      if (skew > max_skew) {
        print "CALIBRATION FAIL " name " skewDeg=" skew " > " max_skew > "/dev/stderr"
        failed = 1
      } else if (skew > target_skew) {
        print "CALIBRATION WARN " name " skewDeg=" skew " > target " target_skew > "/dev/stderr"
        warned = 1
      }
    } else {
      print "CALIBRATION FAIL " name " missing skewDeg" > "/dev/stderr"
      failed = 1
    }
    if (rect != "") {
      split(rect, dims, "x")
      if ((dims[2] + 0) < 2100) {
        print "CALIBRATION FAIL " name " rect height=" dims[2] " < 2100" > "/dev/stderr"
        failed = 1
      }
    } else {
      print "CALIBRATION FAIL " name " missing rect size" > "/dev/stderr"
      failed = 1
    }
    if (border != "") {
      if (border > max_border) {
        print "CALIBRATION FAIL " name " borderLoss=" border " > " max_border > "/dev/stderr"
        failed = 1
      } else if (border > target_border) {
        print "CALIBRATION WARN " name " borderLoss=" border " > target " target_border > "/dev/stderr"
        warned = 1
      }
    } else {
      print "CALIBRATION FAIL " name " missing borderLoss" > "/dev/stderr"
      failed = 1
    }
    if (sliver != "") {
      if (sliver > max_sliver) {
        print "CALIBRATION FAIL " name " sliver=" sliver " > " max_sliver > "/dev/stderr"
        failed = 1
      }
    } else {
      print "CALIBRATION FAIL " name " missing sliver" > "/dev/stderr"
      failed = 1
    }
    if (alphaAspect != "") {
      if (alphaAspect < min_alpha_aspect || alphaAspect > max_alpha_aspect) {
        print "CALIBRATION FAIL " name " alphaAspect=" alphaAspect > "/dev/stderr"
        failed = 1
      }
    } else {
      print "CALIBRATION FAIL " name " missing alphaAspect" > "/dev/stderr"
      failed = 1
    }
    if (opaqueBg != "") {
      if (opaqueBg > max_opaque_bg) {
        print "CALIBRATION FAIL " name " opaqueBg=" opaqueBg " > " max_opaque_bg > "/dev/stderr"
        failed = 1
      }
    } else {
      print "CALIBRATION FAIL " name " missing opaqueBg" > "/dev/stderr"
      failed = 1
    }
    if (bgSliver != "") {
      if (bgSliver > max_bg_sliver_score) {
        print "CALIBRATION FAIL " name " bgSliver=" bgSliver " > " max_bg_sliver_score > "/dev/stderr"
        failed = 1
      }
    } else {
      print "CALIBRATION FAIL " name " missing bgSliver" > "/dev/stderr"
      failed = 1
    }
    if (rgbContam != "") {
      if (rgbContam > max_rgb_contam) {
        print "CALIBRATION FAIL " name " rgbContam=" rgbContam " > " max_rgb_contam > "/dev/stderr"
        failed = 1
      }
    } else {
      print "CALIBRATION FAIL " name " missing rgbContam" > "/dev/stderr"
      failed = 1
    }
    if (edgeComplete != "") {
      if (edgeComplete < min_edge_complete) {
        print "CALIBRATION FAIL " name " edgeComplete=" edgeComplete " < " min_edge_complete > "/dev/stderr"
        failed = 1
      }
    } else {
      print "CALIBRATION FAIL " name " missing edgeComplete" > "/dev/stderr"
      failed = 1
    }
  }
  END {
    if (failed) exit 1
    if (warned) print "calibration passed with skew warnings; lower NOBLE_CALIBRATION_MAX_SKEW as the pipeline improves" > "/dev/stderr"
  }
' "$LOG"
echo "outputs in /tmp/cal_out"
