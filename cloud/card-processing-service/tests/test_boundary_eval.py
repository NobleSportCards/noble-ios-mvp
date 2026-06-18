from __future__ import annotations

import json
from pathlib import Path

from PIL import Image, ImageDraw

from app.boundary_eval import (
    BoundaryEvalGates,
    corner_errors,
    evaluate_fixtures,
    polygon_iou,
)


def test_polygon_iou_and_corner_errors_are_exact_for_same_quad() -> None:
    quad = [(60.0, 40.0), (340.0, 45.0), (335.0, 520.0), (55.0, 515.0)]

    iou = polygon_iou(quad, quad, 400, 560)
    rmse, max_error = corner_errors(quad, quad)

    assert iou == 1.0
    assert rmse == 0.0
    assert max_error == 0.0


def test_polygon_iou_and_corner_errors_catch_shifted_boundary() -> None:
    expected = [(60.0, 40.0), (340.0, 45.0), (335.0, 520.0), (55.0, 515.0)]
    shifted = [(80.0, 70.0), (360.0, 75.0), (355.0, 550.0), (75.0, 545.0)]

    iou = polygon_iou(expected, shifted, 400, 560)
    rmse, max_error = corner_errors(expected, shifted)

    assert iou < 0.90
    assert rmse > 30
    assert max_error > 30


def test_evaluate_fixtures_reports_missing_labels(tmp_path) -> None:
    image_path = tmp_path / "card.jpg"
    Image.new("RGB", (400, 560), (210, 180, 120)).save(image_path)

    summary = evaluate_fixtures(
        [image_path],
        labels_dir=tmp_path / "labels",
        output_dir=tmp_path / "eval",
        gates=BoundaryEvalGates(require_auto_accept=False),
    )

    assert summary["pass"] is False
    assert summary["missingLabelCount"] == 1
    assert str(image_path) in summary["missingLabels"]


def test_evaluate_fixtures_writes_summary_and_overlay_for_labeled_synthetic_card(tmp_path) -> None:
    image_path = tmp_path / "synthetic.jpg"
    image = Image.new("RGB", (400, 560), (190, 145, 90))
    draw = ImageDraw.Draw(image)
    label = [(70, 50), (330, 50), (330, 510), (70, 510)]
    draw.polygon(label, fill=(235, 235, 225))
    image.save(image_path)

    labels = tmp_path / "labels"
    labels.mkdir()
    (labels / "synthetic.json").write_text(json.dumps({"polygon": label}), encoding="utf-8")

    summary = evaluate_fixtures(
        [image_path],
        labels_dir=labels,
        output_dir=tmp_path / "eval",
        gates=BoundaryEvalGates(
            min_iou=0.80,
            max_corner_rmse_px=40.0,
            max_corner_error_px=60.0,
            require_auto_accept=False,
        ),
    )

    assert summary["evaluatedCount"] == 1
    assert (tmp_path / "eval/boundary_eval_summary.json").is_file()
    assert (tmp_path / "eval/overlays/synthetic.jpg").is_file()
