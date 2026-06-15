# calibration — offline harness for the capture→3D pipeline

The capture pipeline uses **Vision** (`VNDetectDocumentSegmentation`) + **CoreImage**.
Those don't run in the iOS Simulator (no Neural Engine) and on-device runs need
Xcode — which makes tuning the geometry/colour slow. But **macOS has Vision and
CoreImage**, so `cardpipe.swift` runs the *real* pipeline on still photos offline.

It compiles the app's **UIKit-free** detection/geometry code directly
(`CaptureGeometry.swift`, `CardBoundaryRefiner.swift`, `RectangleDetector.swift`)
so there is **zero divergence** on the hard CV parts, and ports the three
CGImage/CoreImage stages (rectify, cutout, colour) with byte-identical
constants/math. **Any fix found here must be mirrored into the app's Swift**
(`PerspectiveRectifier`, `CardMatteService`, `TextureEnhancer`) — the harness is
the proving ground, the app is what ships.

## Run

```sh
./calibration/run.sh          # builds + runs on the golden set → /tmp/cal_out
```

Outputs per image: `<name>_rect.png` (rectified + graded 3D texture) and
`<name>_cut.png` (the cutout composited over a checkerboard; gray = transparent).
The stdout line reports `aspect`, `radius`, whether precise `corners` were found,
the residual `skewDeg`, and whether the `cutout` succeeded.

Run on arbitrary images:

```sh
swiftc -O calibration/cardpipe.swift \
  NobleApp/Features/Capture/{CaptureGeometry,CardBoundaryRefiner,RectangleDetector}.swift \
  -o /tmp/cardpipe
/tmp/cardpipe /tmp/out  path/to/*.jpg
```

## Golden set

The 10 real captures live as asset fixtures (`NobleApp/Assets.xcassets/golden01…10`)
so they're **also** loadable on device via `--mock-hard-1`…`--mock-hard-10`
(`MockCapture.mockHard`), letting Ryan validate the real device pipeline on the
exact same images. `run.sh` reads those committed JPGs — one source of truth.

The set is deliberately diverse: toploader / raw / graded-slab holders, fronts +
coloured backs, steep angles, **sideways** captures, holo glare, and a frame with
a 2nd card.

## What it validated (rounds 2.3–2.4)

- aspect snap to 0.716 + portrait orientation (no foreshortening distortion);
- gutter rectify → re-detect precise edge on clean image → square → rounded-quad
  cutout hugging the card with a transparent margin (no clipping, no holder/table).

## Known limits (next rounds)

- corner radius pinned at 0.05 (the 144×256 seg mask is too coarse for the
  bisector-walk radius estimate);
- a card inside an **opaque** holder / graded slab: detection may grab the holder
  (the gutter+hug mitigates but it's not true inner-card detection);
- 180° "upside-down" is not resolved (needs a content heuristic).
