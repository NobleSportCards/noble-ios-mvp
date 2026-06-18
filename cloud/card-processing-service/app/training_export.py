from __future__ import annotations

import argparse
import hashlib
import json
import math
import shutil
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable

from PIL import Image, ImageOps


CATEGORY_ID = 1
CATEGORY_NAME = "outer_card"


@dataclass(frozen=True)
class TrainingRecord:
    image_path: Path
    label_path: Path | None
    polygon: list[tuple[float, float]] | None
    width: int
    height: int
    split: str


@dataclass(frozen=True)
class TrainingExportSummary:
    output_dir: Path
    image_count: int
    labeled_count: int
    unlabeled_count: int
    split_counts: dict[str, int]
    missing_labels: list[str]


def export_training_dataset(
    fixtures: Iterable[Path],
    output_dir: Path,
    *,
    labels_dir: Path | None = None,
    split_spec: str = "train=0.8,val=0.2,test=0.0",
    include_unlabeled: bool = True,
    include_preannotations: bool = False,
    preannotation_min_score: float = 0.35,
) -> TrainingExportSummary:
    fixture_list = [Path(item) for item in fixtures]
    splits = parse_split_spec(split_spec)
    output_dir.mkdir(parents=True, exist_ok=True)

    records = [
        build_record(path, labels_dir=labels_dir, split=assign_split(path, splits))
        for path in sorted(fixture_list)
    ]

    for record in records:
        split_dir = output_dir / "images" / record.split
        split_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(record.image_path, split_dir / image_output_name(record.image_path))

    annotations_dir = output_dir / "annotations"
    annotations_dir.mkdir(parents=True, exist_ok=True)
    for split in splits:
        coco = coco_for_split([record for record in records if record.split == split])
        (annotations_dir / f"instances_{split}.json").write_text(
            json.dumps(coco, indent=2, sort_keys=True),
            encoding="utf-8",
        )

    missing = [str(record.image_path) for record in records if record.polygon is None]
    if include_unlabeled:
        (output_dir / "labeling_tasks.json").write_text(
            json.dumps(
                labeling_tasks(
                    records,
                    include_preannotations=include_preannotations,
                    preannotation_min_score=preannotation_min_score,
                ),
                indent=2,
                sort_keys=True,
            ),
            encoding="utf-8",
        )

    split_counts = {split: sum(1 for record in records if record.split == split) for split in splits}
    summary = TrainingExportSummary(
        output_dir=output_dir,
        image_count=len(records),
        labeled_count=sum(1 for record in records if record.polygon is not None),
        unlabeled_count=len(missing),
        split_counts=split_counts,
        missing_labels=missing,
    )
    (output_dir / "manifest.json").write_text(
        json.dumps(
            {
                "category": CATEGORY_NAME,
                "imageCount": summary.image_count,
                "labeledCount": summary.labeled_count,
                "unlabeledCount": summary.unlabeled_count,
                "splitCounts": summary.split_counts,
                "missingLabels": summary.missing_labels,
            },
            indent=2,
            sort_keys=True,
        ),
        encoding="utf-8",
    )
    return summary


def build_record(path: Path, *, labels_dir: Path | None, split: str) -> TrainingRecord:
    image = ImageOps.exif_transpose(Image.open(path))
    width, height = image.size
    label_path = find_label_path(path, labels_dir)
    polygon = load_polygon_label(label_path, width, height) if label_path else None
    return TrainingRecord(
        image_path=path,
        label_path=label_path,
        polygon=polygon,
        width=width,
        height=height,
        split=split,
    )


def parse_split_spec(value: str) -> dict[str, float]:
    splits: dict[str, float] = {}
    for part in value.split(","):
        if not part.strip():
            continue
        name, raw_fraction = part.split("=", 1)
        name = name.strip()
        fraction = float(raw_fraction)
        if not name or fraction < 0:
            raise ValueError(f"invalid split: {part}")
        splits[name] = fraction
    if not splits:
        raise ValueError("at least one split is required")
    total = sum(splits.values())
    if total <= 0:
        raise ValueError("split fractions must sum above zero")
    return {name: fraction / total for name, fraction in splits.items()}


def assign_split(path: Path, splits: dict[str, float]) -> str:
    digest = hashlib.sha256(path.name.encode("utf-8")).hexdigest()
    bucket = int(digest[:8], 16) / 0xFFFFFFFF
    cumulative = 0.0
    last = next(reversed(splits))
    for name, fraction in splits.items():
        cumulative += fraction
        if bucket <= cumulative:
            return name
    return last


def find_label_path(image_path: Path, labels_dir: Path | None) -> Path | None:
    candidates: list[Path] = []
    if labels_dir is not None:
        candidates.extend(
            [
                labels_dir / f"{image_path.stem}.json",
                labels_dir / f"{image_path.parent.name}.json",
            ]
        )
    candidates.extend(
        [
            image_path.with_suffix(".json"),
            image_path.parent / f"{image_path.stem}.label.json",
            image_path.parent / f"{image_path.parent.name}.json",
        ]
    )
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    return None


def load_polygon_label(path: Path, width: int, height: int) -> list[tuple[float, float]]:
    data = json.loads(path.read_text(encoding="utf-8"))
    points = parse_points(data)
    if points is None:
        raise ValueError(f"{path}: missing polygon/points/corners label")

    if max(max(abs(x), abs(y)) for x, y in points) <= 1.5:
        points = [(x * width, y * height) for x, y in points]

    polygon = [(float(x), float(y)) for x, y in points]
    validate_polygon(polygon, width, height, path)
    return polygon


def parse_points(data: dict[str, Any]) -> list[tuple[float, float]] | None:
    for key in ("outerCardPolygon", "polygon", "points", "maskPolygon", "corners"):
        raw = data.get(key)
        points = points_from_value(raw)
        if points:
            return points

    named = ["topLeft", "topRight", "bottomRight", "bottomLeft"]
    if all(key in data for key in named):
        points = [point_from_value(data[key]) for key in named]
        if all(point is not None for point in points):
            return [(float(point[0]), float(point[1])) for point in points if point is not None]
    return None


def points_from_value(value: Any) -> list[tuple[float, float]] | None:
    if not isinstance(value, list):
        return None
    points: list[tuple[float, float]] = []
    for item in value:
        point = point_from_value(item)
        if point is None:
            return None
        points.append(point)
    return points if len(points) >= 4 else None


def point_from_value(value: Any) -> tuple[float, float] | None:
    if isinstance(value, dict):
        x = value.get("x")
        y = value.get("y")
        if isinstance(x, (int, float)) and isinstance(y, (int, float)):
            return (float(x), float(y))
    if isinstance(value, (list, tuple)) and len(value) >= 2:
        x, y = value[0], value[1]
        if isinstance(x, (int, float)) and isinstance(y, (int, float)):
            return (float(x), float(y))
    return None


def validate_polygon(polygon: list[tuple[float, float]], width: int, height: int, source: Path) -> None:
    if len(polygon) < 4:
        raise ValueError(f"{source}: polygon needs at least 4 points")
    for x, y in polygon:
        if x < -1 or y < -1 or x > width + 1 or y > height + 1:
            raise ValueError(f"{source}: point ({x:.1f}, {y:.1f}) outside image {width}x{height}")
    area = polygon_area(polygon)
    if area < width * height * 0.025:
        raise ValueError(f"{source}: polygon area too small for an outer card")


def polygon_area(points: list[tuple[float, float]]) -> float:
    total = 0.0
    for index, (x0, y0) in enumerate(points):
        x1, y1 = points[(index + 1) % len(points)]
        total += x0 * y1 - x1 * y0
    return abs(total) / 2.0


def coco_for_split(records: list[TrainingRecord]) -> dict[str, Any]:
    images: list[dict[str, Any]] = []
    annotations: list[dict[str, Any]] = []
    annotation_id = 1
    for image_id, record in enumerate(records, start=1):
        images.append(
            {
                "id": image_id,
                "file_name": f"../images/{record.split}/{image_output_name(record.image_path)}",
                "width": record.width,
                "height": record.height,
            }
        )
        if record.polygon is None:
            continue
        flat = [coordinate for point in record.polygon for coordinate in point]
        x_values = [point[0] for point in record.polygon]
        y_values = [point[1] for point in record.polygon]
        x0, y0 = min(x_values), min(y_values)
        bbox_width = max(x_values) - x0
        bbox_height = max(y_values) - y0
        annotations.append(
            {
                "id": annotation_id,
                "image_id": image_id,
                "category_id": CATEGORY_ID,
                "segmentation": [flat],
                "bbox": [x0, y0, bbox_width, bbox_height],
                "area": polygon_area(record.polygon),
                "iscrowd": 0,
            }
        )
        annotation_id += 1
    return {
        "info": {"description": "Noble trading-card outer boundary training dataset"},
        "licenses": [],
        "categories": [{"id": CATEGORY_ID, "name": CATEGORY_NAME, "supercategory": "card"}],
        "images": images,
        "annotations": annotations,
    }


def image_output_name(path: Path) -> str:
    suffix = path.suffix.lower() if path.suffix else ".jpg"
    return f"{path.parent.name}__{path.stem}{suffix}"


def labeling_tasks(
    records: list[TrainingRecord],
    *,
    include_preannotations: bool = False,
    preannotation_min_score: float = 0.35,
) -> list[dict[str, Any]]:
    tasks: list[dict[str, Any]] = []
    for record in records:
        if record.polygon is not None:
            continue
        task = {
            "data": {
                "image": str(record.image_path),
                "target": CATEGORY_NAME,
                "width": record.width,
                "height": record.height,
            },
            "meta": {
                "suggestedLabelPath": str(record.image_path.with_suffix(".label.json")),
                "source": "noble-cloud-calibration",
            },
        }
        if include_preannotations:
            preannotation = build_preannotation(record, min_score=preannotation_min_score)
            if preannotation is not None:
                task["predictions"] = [preannotation["prediction"]]
                task["meta"]["preannotation"] = preannotation["meta"]
        tasks.append(task)
    return tasks


def build_preannotation(record: TrainingRecord, *, min_score: float) -> dict[str, Any] | None:
    """Build a Label Studio compatible prediction from the current detector.

    This is intentionally a review seed, not ground truth. COCO annotations are
    still written only from human label sidecars.
    """

    try:
        import numpy as np

        from .models import CloudQualityPolicy
        from .pipeline import detect_outer_boundary

        image = ImageOps.exif_transpose(Image.open(record.image_path)).convert("RGB")
        candidate = detect_outer_boundary(np.array(image), CloudQualityPolicy())
    except Exception as exc:
        return {
            "prediction": {
                "model_version": "noble-opencv-outer-boundary-seed",
                "score": 0.0,
                "result": [],
            },
            "meta": {
                "status": "error",
                "error": str(exc),
            },
        }

    if candidate is None or candidate.score < min_score:
        return None

    polygon = [(float(x), float(y)) for x, y in candidate.corners.tolist()]
    points_percent = [
        [
            max(0.0, min(100.0, x / max(1, record.width) * 100.0)),
            max(0.0, min(100.0, y / max(1, record.height) * 100.0)),
        ]
        for x, y in polygon
    ]
    return {
        "prediction": {
            "model_version": "noble-opencv-outer-boundary-seed",
            "score": round(float(candidate.score), 6),
            "result": [
                {
                    "from_name": "label",
                    "to_name": "image",
                    "type": "polygonlabels",
                    "value": {
                        "points": points_percent,
                        "polygonlabels": [CATEGORY_NAME],
                    },
                }
            ],
        },
        "meta": {
            "status": "suggested",
            "source": candidate.source,
            "score": round(float(candidate.score), 6),
            "polygon": polygon,
            "pointsPercent": points_percent,
        },
    }


def fixtures_from_calibration_summary(path: Path, states: set[str] | None = None) -> list[Path]:
    data = json.loads(path.read_text(encoding="utf-8"))
    fixtures: list[Path] = []
    for entry in data.get("entries", []):
        if not isinstance(entry, dict):
            continue
        state = str(entry.get("state", ""))
        if states is not None and state not in states:
            continue
        fixture = entry.get("fixture")
        if isinstance(fixture, str):
            fixtures.append(Path(fixture))
    return fixtures


def default_fixture_paths(repo_root: Path) -> list[Path]:
    return sorted(repo_root.glob("NobleApp/Assets.xcassets/golden*.imageset/*.jpg"))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Export Noble outer-card labels as COCO segmentation data.")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[3])
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--labels-dir", type=Path)
    parser.add_argument("--calibration-summary", type=Path)
    parser.add_argument("--states", default="", help="Comma-separated calibration states to include, e.g. rescue,retake")
    parser.add_argument("--splits", default="train=0.8,val=0.2,test=0.0")
    parser.add_argument(
        "--include-preannotations",
        action="store_true",
        help="Add Label Studio prediction seeds from the current detector for unlabeled tasks.",
    )
    parser.add_argument("--preannotation-min-score", type=float, default=0.35)
    parser.add_argument("fixtures", nargs="*", type=Path)
    args = parser.parse_args(argv)

    if args.calibration_summary:
        states = {item.strip() for item in args.states.split(",") if item.strip()} or None
        fixtures = fixtures_from_calibration_summary(args.calibration_summary, states=states)
    else:
        fixtures = args.fixtures or default_fixture_paths(args.repo_root)

    summary = export_training_dataset(
        fixtures,
        args.output,
        labels_dir=args.labels_dir,
        split_spec=args.splits,
        include_preannotations=args.include_preannotations,
        preannotation_min_score=args.preannotation_min_score,
    )
    print(
        json.dumps(
            {
                "imageCount": summary.image_count,
                "labeledCount": summary.labeled_count,
                "unlabeledCount": summary.unlabeled_count,
                "splitCounts": summary.split_counts,
                "output": str(summary.output_dir),
            },
            indent=2,
            sort_keys=True,
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
