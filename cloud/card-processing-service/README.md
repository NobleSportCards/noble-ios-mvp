# Noble cloud card processing service

This service is the cloud authority for high-precision card reconstruction. The
iOS app still owns capture, local storage, the viewer, and offline fallback. The
cloud service owns the expensive/replaceable part: selecting the best frame,
finding the complete outer physical card, rectifying it to a faithful texture,
building a clean RGBA cutout, and returning objective quality metrics.

## Why cloud

Cards are thin planar objects. A premium result comes from an exact texture and
a precise 2.5D/PBR render, not from photogrammetry. The local pipeline remains
useful, but the hard cases need more compute and a model iteration loop:

- OpenCV provides deterministic geometry (`findContours`, `warpPerspective`).
- SAM 2 can be added as a prompted outer-boundary refiner.
- Roboflow/Vertex/SageMaker can host a custom "trading-card outer boundary"
  detector trained on Noble's golden set.

Primary references:

- Meta SAM 2: https://ai.meta.com/research/sam2/
- Roboflow hosted inference: https://docs.roboflow.com/deploy/serverless-hosted-api-v2/use-with-the-rest-api
- OpenCV contours: https://docs.opencv.org/4.x/d3/dc0/group__imgproc__shape.html
- OpenCV perspective warp: https://docs.opencv.org/4.x/da/d54/group__imgproc__transform.html
- AWS SageMaker real-time endpoints: https://docs.aws.amazon.com/sagemaker/latest/dg/realtime-endpoints.html

## Run locally

```sh
python3 -m venv .venv
. .venv/bin/activate
pip install -r requirements.txt
uvicorn app.main:app --reload --port 8787
```

Then set `Config/Secrets.xcconfig`:

```xcconfig
NOBLE_CLOUD_PROCESSING_URL = http://127.0.0.1:8787/v1/card-processing/process
NOBLE_CLOUD_PROCESSING_API_KEY =
```

If `NOBLE_CLOUD_PROCESSING_API_KEY` is set in the service environment, the iOS
client must send the same value as a Bearer token.

## Optional segmentation refinement

OpenCV remains the deterministic baseline. For hard cases where it detects an
inner printed rectangle, leaves a table sliver, or cannot prove the full outer
card boundary, configure an external segmentation endpoint:

```sh
export NOBLE_SEGMENTATION_PROVIDER=generic
export NOBLE_SEGMENTATION_ENDPOINT_URL=https://your-model.example.com/segment-card
export NOBLE_SEGMENTATION_API_KEY=...
export NOBLE_SEGMENTATION_TIMEOUT_SECONDS=24
export NOBLE_SEGMENTATION_ACCEPT_CLASSES=card,trading_card,outer_card
```

The endpoint receives:

```json
{
  "target": "trading_card_outer_boundary",
  "side": "FRONT",
  "imageJPEGBase64": "...",
  "initialQuad": [[100, 80], [420, 90], [410, 540], [90, 530]]
}
```

It should return either a top-level polygon/mask or a `predictions` array:

```json
{
  "source": "sam2/card-boundary",
  "confidence": 0.94,
  "polygon": [[96, 77], [424, 86], [414, 544], [88, 533]]
}
```

Accepted polygon keys are `polygon`, `points`, or `maskPolygon`; points can be
`[x, y]` pairs or `{ "x": 0, "y": 0 }` objects. SAM-style mask responses are
also accepted with `maskPNGBase64`, `maskBase64`, `maskImageBase64`, or
`segmentationMaskBase64`; the service extracts the largest external contour and
validates it as the physical card boundary.

The service tries segmentation before the blind fallback when OpenCV cannot find
an outer card candidate. When OpenCV does find a candidate, the service only
swaps in the segmentation result when its post-warp quality report beats the
OpenCV result. This is intentionally conservative: a model output that looks
clean but moves deeper into the photo, shrinks the physical card, worsens alpha
aspect, adds edge background, or loses edge completeness is rejected and the
scan remains in manual rescue instead of producing a polished-but-cropped 3D
asset.

Every cloud report includes `boundaryCorners`, `boundaryAreaRatio`,
`boundaryInsetFraction`, and `boundaryExpansionPx`. Diagnostic overlays draw
those corners on the original frame so QA can verify whether the machine chose
the true physical card boundary or an internal artwork/text rectangle.

### Prompted SAM-style refinement

For hard cases before the trained Noble boundary model is strong enough, run a
promptable segmentation endpoint (SAM 2/SAM 3 or a compatible service on
Modal/RunPod/SageMaker). The cloud service derives a box prompt and
positive/negative point prompts from OpenCV's initial quad, so the promptable
model refines the outer physical card instead of guessing from scratch:

```sh
export NOBLE_SEGMENTATION_PROVIDER=sam2
export NOBLE_PROMPT_SEGMENTATION_ENDPOINT_URL=https://your-sam-service.example.com/segment
export NOBLE_PROMPT_SEGMENTATION_API_KEY=...
export NOBLE_SEGMENTATION_ACCEPT_CLASSES=card,trading_card,outer_card
```

The prompted endpoint receives the generic fields plus:

```json
{
  "imageSize": { "width": 3024, "height": 4032 },
  "initialBox": [423.5, 863.6, 2435.0, 3476.4],
  "prompt": {
    "box": [333.0, 746.0, 2525.0, 3594.0],
    "points": [
      { "x": 1429.0, "y": 2170.0, "label": 1 },
      { "x": 1429.0, "y": 518.0, "label": 0 }
    ]
  }
}
```

`boxPrompt` and `pointPrompts` are also sent at top level for simple adapters.
The response contract is the same as the generic provider: return a polygon,
`predictions`, `results`, or `masks` with a polygon or base64 PNG mask.

### Provider chain

Production should usually try the trained instance-segmentation model first,
then fall back to prompted SAM for ambiguous captures:

```sh
export NOBLE_SEGMENTATION_PROVIDERS=roboflow,sam2
export NOBLE_ROBOFLOW_DATASET_ID=noble-card-boundary
export NOBLE_ROBOFLOW_VERSION_ID=3
export NOBLE_ROBOFLOW_API_KEY=...
export NOBLE_PROMPT_SEGMENTATION_ENDPOINT_URL=https://your-sam-service.example.com/segment
export NOBLE_PROMPT_SEGMENTATION_API_KEY=...
```

For beta/production quality gates, require a configured segmentation model
before any automatic accept. OpenCV/manual-rescue paths still return assets and
metrics, but OpenCV-only results are marked `manualRescueRequired=true` so the
app cannot silently save a borderline 3D preview:

```sh
export NOBLE_REQUIRE_SEGMENTATION_FOR_AUTO_ACCEPT=true
```

Leave this disabled only for local development, offline demos, or while building
the first labeled dataset.

### Roboflow hosted segmentation

For the fastest production path, train an instance-segmentation model named
around the physical object, not the artwork: `card`, `trading_card`, or
`outer_card`/`outer-card`. Then configure Roboflow Serverless Hosted API v2:

```sh
export NOBLE_SEGMENTATION_PROVIDER=roboflow
export NOBLE_ROBOFLOW_DATASET_ID=noble-card-boundary
export NOBLE_ROBOFLOW_VERSION_ID=3
export NOBLE_ROBOFLOW_API_KEY=...
export NOBLE_SEGMENTATION_ACCEPT_CLASSES=outer-card,outer_card,card,trading_card
```

Alternatively, pass the full hosted endpoint:

```sh
export NOBLE_SEGMENTATION_PROVIDER=roboflow
export NOBLE_SEGMENTATION_ENDPOINT_URL=https://serverless.roboflow.com/noble-card-boundary/3
export NOBLE_ROBOFLOW_API_KEY=...
```

The service posts the selected frame as base64 with `image_type=base64` and
expects Roboflow `predictions[*].points` or a mask-compatible response. Class
filtering is deliberate: a high-confidence table/hand/sleeve mask must never
replace the physical card boundary.

The current Noble workspace project can be checked or recreated with:

```sh
python scripts/roboflow_bootstrap.py --create --require-trained-version
```

`--require-trained-version` intentionally exits non-zero until the Roboflow
project has at least one trained/deployed version. That is the correct
production gate: without a trained segmentation model, OpenCV remains a fallback
and not the top-tier authority.

## Diagnostic bundles

Enable diagnostics in QA/staging to preserve the evidence for every processed
scan:

```sh
export NOBLE_CLOUD_DIAGNOSTIC_DIR=/tmp/noble-cloud-diagnostics
```

Each request writes:

- `response.json` with the full quality report;
- `front/frames/frame_00.jpg` ... raw frames received from iOS;
- `front/original.jpg`, `front/rectified.jpg`, `front/cutout.png`;
- matching `back/...` files when a back side is present.

Diagnostics are best-effort: write failures never turn a valid processing
response into a transport failure. Use the JSON metrics plus the cutout PNG on a
checkerboard/contact sheet to decide auto-accept, manual rescue, or retake.

## Cloud calibration

Run the cloud pipeline against the golden image set without starting an HTTP
server:

```sh
python scripts/cloud_calibration.py --output /tmp/noble-cloud-calibration
```

This writes:

- `summary.json` with pass/fail/warning metrics for every fixture;
- `bundles/<capture-id>/...` diagnostic bundles;
- `contact_sheets/<fixture>.png` with original, rectified, and cutout checkerboard.

Use strict mode as the production gate after a trained segmentation model is
configured:

```sh
python scripts/cloud_calibration.py --strict --output /tmp/noble-cloud-calibration-strict
```

Strict mode treats manual rescue, RGB contamination, opaque background pixels,
edge incompleteness, border loss, and transparent-border errors as failures.
Without `--strict`, those quality misses remain warnings so model iteration can
still generate a full review pack.

## Training dataset export

The production-quality boundary model needs manually reviewed labels for the
physical outer card, especially rescue/retake cases. Use calibration output to
build the review set, label the exact outer boundary, then export COCO
segmentation data:

```sh
# 1) Generate a review pack.
python scripts/cloud_calibration.py --output /tmp/noble-cloud-calibration

# 2) Label selected originals. Sidecar labels can live beside each image or in a
# separate labels folder. Supported keys: polygon, points, outerCardPolygon, or
# topLeft/topRight/bottomRight/bottomLeft. Coordinates may be pixels or 0...1.
cat >/tmp/noble-labels/golden_user_front.json <<'JSON'
{
  "polygon": [[423, 923], [2356, 864], [2435, 3416], [503, 3476]]
}
JSON

# 3) Export COCO. Unlabeled images are copied and listed in labeling_tasks.json
# so the review queue stays explicit.
python scripts/export_training_dataset.py \
  --calibration-summary /tmp/noble-cloud-calibration/summary.json \
  --states rescue,retake \
  --labels-dir /tmp/noble-labels \
  --output /tmp/noble-boundary-dataset
```

For faster review, add detector-generated preannotations to
`labeling_tasks.json`:

```sh
python scripts/export_training_dataset.py \
  --calibration-summary /tmp/noble-cloud-calibration/summary.json \
  --states rescue,retake \
  --labels-dir /tmp/noble-labels \
  --output /tmp/noble-boundary-dataset \
  --include-preannotations
```

These are Label Studio compatible `predictions` only. They are meant as editable
starting points for the human labeler; COCO `annotations` are still emitted only
from reviewed sidecar labels.

The output layout is compatible with common training/import flows:

- `images/<split>/...jpg`;
- `annotations/instances_<split>.json` in COCO segmentation format;
- `labeling_tasks.json` for unlabeled review items;
- `manifest.json` with labeled/unlabeled counts.

After training a model, configure `NOBLE_SEGMENTATION_PROVIDERS=roboflow,sam2`
and rerun `scripts/cloud_calibration.py --strict`. Strict calibration is the
gate for promoting a model into beta.

## Boundary ground-truth evaluation

Once manual labels exist, use the label-aware evaluator to measure the actual
outer-boundary reconstruction instead of relying only on visual review or
indirect contamination metrics:

```sh
python scripts/evaluate_boundary.py \
  --calibration-summary /tmp/noble-cloud-calibration/summary.json \
  --states rescue,retake \
  --labels-dir /tmp/noble-labels \
  --output /tmp/noble-boundary-eval
```

This writes:

- `boundary_eval_summary.json` with IoU, corner RMSE, max corner error, state,
  source, and failures per fixture;
- `overlays/<fixture>.jpg` where green is the manual outer-card label and red is
  the detected/model boundary.

Default gates are deliberately strict for a top-tier capture feature:

- IoU `>= 0.985`;
- corner RMSE `<= 8px`;
- max corner error `<= 16px`;
- pipeline state must be auto-accepted unless `--allow-rescue` is passed.

## Contract

`POST /v1/card-processing/process` accepts the same MVP JSON contract sent by
`CloudCardProcessingService.swift`:

- front frames as JPEG base64, with optional back frames;
- live quad hint and capture metrics as hints only;
- policy thresholds from the app.

The response is always a quality report. A bad capture returns HTTP 200 with
`retakeReason` in the report. Transport/server failures use non-2xx responses
and the app falls back to local processing.
