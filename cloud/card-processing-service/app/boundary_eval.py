from __future__ import annotations

import argparse
import base64
import json
import math
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable

import cv2
import numpy as np
from PIL import Image, ImageDraw, ImageOps

from .models import CloudProcessRequest, CloudQualityPolicy, CloudSideRequest
from .pipeline import detect_outer_boundary, process_capture
from .training_export import find_label_path, fixtures_from_calibration_summary, load_polygon_label


@dataclass(frozen=True)
class BoundaryEvalGates:
    min_iou: float = 0.985
    max_corner_rmse_px: float = 8.0
    max_corner_error_px: float = 16.0
    require_auto_accept: bool = True


@dataclass(frozen=True)
class BoundaryEvalResult:
    fixture: Path
    label_path: Path
    pass_: bool
    iou: float
    corner_rmse_px: float
    max_corner_error_px: float
    state: str
    candidate_source: str
    failures: list[str]


def evaluate_fixtures(
    fixtures: Iterable[Path],
    labels_dir: Path | None,
    output_dir: Path,
    *,
    gates: BoundaryEvalGates = BoundaryEvalGates(),
    policy: CloudQualityPolicy | None = None,
) -> dict[str, object]:
    policy = policy or CloudQualityPolicy()
    output_dir.mkdir(parents=True, exist_ok=True)
    results: list[BoundaryEvalResult] = []
    missing_labels: list[str] = []

    for fixture in sorted(Path(item) for item in fixtures):
        label_path = find_label_path(fixture, labels_dir)
        if label_path is None:
            missing_labels.append(str(fixture))
            continue
        result = evaluate_fixture(fixture, label_path, output_dir, gates=gates, policy=policy)
        results.append(result)

    failures = [f"{result.fixture.stem}: {item}" for result in results for item in result.failures]
    if missing_labels:
        failures.extend([f"missingLabel={item}" for item in missing_labels])

    summary = {
        "pass": not failures,
        "fixtureCount": len(results) + len(missing_labels),
        "evaluatedCount": len(results),
        "missingLabelCount": len(missing_labels),
        "failureCount": len(failures),
        "failures": failures,
        "missingLabels": missing_labels,
        "gates": {
            "minIoU": gates.min_iou,
            "maxCornerRMSEPx": gates.max_corner_rmse_px,
            "maxCornerErrorPx": gates.max_corner_error_px,
            "requireAutoAccept": gates.require_auto_accept,
        },
        "results": [
            {
                "fixture": str(result.fixture),
                "label": str(result.label_path),
                "pass": result.pass_,
                "iou": result.iou,
                "cornerRMSEPx": result.corner_rmse_px,
                "maxCornerErrorPx": result.max_corner_error_px,
                "state": result.state,
                "candidateSource": result.candidate_source,
                "failures": result.failures,
            }
            for result in results
        ],
    }
    (output_dir / "boundary_eval_summary.json").write_text(
        json.dumps(summary, indent=2, sort_keys=True),
        encoding="utf-8",
    )
    return summary


def evaluate_fixture(
    fixture: Path,
    label_path: Path,
    output_dir: Path,
    *,
    gates: BoundaryEvalGates,
    policy: CloudQualityPolicy,
) -> BoundaryEvalResult:
    image = ImageOps.exif_transpose(Image.open(fixture)).convert("RGB")
    width, height = image.size
    expected_polygon = load_polygon_label(label_path, width, height)
    image_np = np.array(image)
    candidate = detect_outer_boundary(image_np, policy)
    predicted_polygon = [tuple(point) for point in candidate.corners.tolist()] if candidate is not None else []

    request = request_for_fixture(fixture, policy)
    response = process_capture(request)
    report = response.front.report
    state = "retake" if report.retakeReason or report.usedCropFallback else "rescue" if report.manualRescueRequired else "accepted"

    if not predicted_polygon:
        iou = 0.0
        rmse = math.inf
        max_error = math.inf
    else:
        iou = polygon_iou(expected_polygon, predicted_polygon, width, height)
        rmse, max_error = corner_errors(expected_polygon, predicted_polygon)

    failures: list[str] = []
    if iou < gates.min_iou:
        failures.append(f"iou={iou:.4f} < {gates.min_iou:.4f}")
    if rmse > gates.max_corner_rmse_px:
        failures.append(f"cornerRMSEPx={rmse:.2f} > {gates.max_corner_rmse_px:.2f}")
    if max_error > gates.max_corner_error_px:
        failures.append(f"maxCornerErrorPx={max_error:.2f} > {gates.max_corner_error_px:.2f}")
    if gates.require_auto_accept and state != "accepted":
        failures.append(f"state={state} != accepted")

    write_eval_overlay(
        output_dir / "overlays" / f"{fixture.stem}.jpg",
        image,
        expected_polygon,
        predicted_polygon,
        failures,
    )
    return BoundaryEvalResult(
        fixture=fixture,
        label_path=label_path,
        pass_=not failures,
        iou=iou,
        corner_rmse_px=rmse,
        max_corner_error_px=max_error,
        state=state,
        candidate_source=report.candidateSource,
        failures=failures,
    )


def request_for_fixture(fixture: Path, policy: CloudQualityPolicy) -> CloudProcessRequest:
    side = "BACK" if "back" in fixture.stem.lower() else "FRONT"
    return CloudProcessRequest(
        version=1,
        captureID=fixture.stem,
        captureMode="frontOnly",
        holderType="raw",
        front=CloudSideRequest(
            side=side,
            framesJPEGBase64=[base64.b64encode(fixture.read_bytes()).decode("ascii")],
            qualityReport={},
        ),
        back=None,
        policy=policy,
    )


def polygon_iou(
    expected: list[tuple[float, float]],
    predicted: list[tuple[float, float]],
    width: int,
    height: int,
) -> float:
    scale = min(1.0, 900.0 / max(width, height))
    mask_size = (max(1, int(round(width * scale))), max(1, int(round(height * scale))))
    expected_mask = polygon_mask(expected, mask_size, scale)
    predicted_mask = polygon_mask(predicted, mask_size, scale)
    intersection = np.logical_and(expected_mask, predicted_mask).sum()
    union = np.logical_or(expected_mask, predicted_mask).sum()
    return float(intersection / union) if union else 0.0


def polygon_mask(points: list[tuple[float, float]], size: tuple[int, int], scale: float) -> np.ndarray:
    width, height = size
    image = Image.new("L", (width, height), 0)
    draw = ImageDraw.Draw(image)
    draw.polygon([(x * scale, y * scale) for x, y in points], fill=255)
    return np.array(image) > 0


def corner_errors(
    expected: list[tuple[float, float]],
    predicted: list[tuple[float, float]],
) -> tuple[float, float]:
    expected_ordered = order_four_points(expected)
    predicted_ordered = order_four_points(predicted)
    distances = [
        math.hypot(px - ex, py - ey)
        for (ex, ey), (px, py) in zip(expected_ordered, predicted_ordered)
    ]
    rmse = math.sqrt(sum(value * value for value in distances) / len(distances))
    return rmse, max(distances)


def order_four_points(points: list[tuple[float, float]]) -> list[tuple[float, float]]:
    if len(points) != 4:
        return min_area_rect_points(points)
    arr = np.array(points, dtype=np.float32)
    sums = arr.sum(axis=1)
    diffs = np.diff(arr, axis=1).reshape(-1)
    return [
        tuple(arr[int(np.argmin(sums))]),
        tuple(arr[int(np.argmin(diffs))]),
        tuple(arr[int(np.argmax(sums))]),
        tuple(arr[int(np.argmax(diffs))]),
    ]


def min_area_rect_points(points: list[tuple[float, float]]) -> list[tuple[float, float]]:
    arr = np.array(points, dtype=np.float32)
    rect = cv2.minAreaRect(arr)
    return order_four_points([tuple(point) for point in cv2.boxPoints(rect)])


def write_eval_overlay(
    path: Path,
    image: Image.Image,
    expected: list[tuple[float, float]],
    predicted: list[tuple[float, float]],
    failures: list[str],
) -> None:
    overlay = image.copy()
    draw = ImageDraw.Draw(overlay, "RGBA")
    draw.line(expected + [expected[0]], fill=(0, 220, 70, 230), width=max(3, min(image.size) // 180))
    if predicted:
        draw.line(predicted + [predicted[0]], fill=(255, 60, 50, 230), width=max(3, min(image.size) // 180))
    label = "PASS" if not failures else "FAIL " + "; ".join(failures[:3])
    draw.rectangle((14, 14, min(image.width - 14, 14 + len(label) * 8 + 24), 50), fill=(0, 0, 0, 170))
    draw.text((26, 24), label, fill=(255, 255, 255, 255))
    path.parent.mkdir(parents=True, exist_ok=True)
    overlay.save(path, format="JPEG", quality=92, optimize=True)


def default_fixture_paths(repo_root: Path) -> list[Path]:
    return sorted(repo_root.glob("NobleApp/Assets.xcassets/golden*.imageset/*.jpg"))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Evaluate Noble boundary reconstruction against manual labels.")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[3])
    parser.add_argument("--labels-dir", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--calibration-summary", type=Path)
    parser.add_argument("--states", default="", help="Comma-separated calibration states to include.")
    parser.add_argument("--min-iou", type=float, default=BoundaryEvalGates.min_iou)
    parser.add_argument("--max-corner-rmse-px", type=float, default=BoundaryEvalGates.max_corner_rmse_px)
    parser.add_argument("--max-corner-error-px", type=float, default=BoundaryEvalGates.max_corner_error_px)
    parser.add_argument("--allow-rescue", action="store_true", help="Do not fail solely because the pipeline routes to rescue.")
    parser.add_argument("fixtures", nargs="*", type=Path)
    args = parser.parse_args(argv)

    if args.calibration_summary:
        states = {item.strip() for item in args.states.split(",") if item.strip()} or None
        fixtures = fixtures_from_calibration_summary(args.calibration_summary, states=states)
    else:
        fixtures = args.fixtures or default_fixture_paths(args.repo_root)

    gates = BoundaryEvalGates(
        min_iou=args.min_iou,
        max_corner_rmse_px=args.max_corner_rmse_px,
        max_corner_error_px=args.max_corner_error_px,
        require_auto_accept=not args.allow_rescue,
    )
    summary = evaluate_fixtures(fixtures, args.labels_dir, args.output, gates=gates)
    print(
        json.dumps(
            {
                "pass": summary["pass"],
                "fixtureCount": summary["fixtureCount"],
                "evaluatedCount": summary["evaluatedCount"],
                "missingLabelCount": summary["missingLabelCount"],
                "failureCount": summary["failureCount"],
            },
            indent=2,
            sort_keys=True,
        )
    )
    for failure in summary["failures"]:
        print(f"FAIL {failure}")
    return 0 if summary["pass"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
