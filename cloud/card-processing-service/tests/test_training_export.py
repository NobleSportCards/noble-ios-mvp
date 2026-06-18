from __future__ import annotations

import json
from pathlib import Path

import pytest
from PIL import Image, ImageDraw

from app.training_export import (
    export_training_dataset,
    fixtures_from_calibration_summary,
    load_polygon_label,
)


def write_image(path: Path, size: tuple[int, int] = (400, 560)) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    Image.new("RGB", size, (210, 180, 120)).save(path, format="JPEG")


def write_card_image(path: Path, size: tuple[int, int] = (520, 720)) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    image = Image.new("RGB", size, (175, 130, 80))
    draw = ImageDraw.Draw(image)
    draw.rounded_rectangle((110, 70, 410, 650), radius=22, fill=(235, 235, 228), outline=(42, 70, 155), width=12)
    draw.rectangle((155, 145, 365, 395), fill=(40, 110, 190))
    image.save(path, format="JPEG", quality=95)


def test_export_training_dataset_writes_coco_and_labeling_queue(tmp_path) -> None:
    images = tmp_path / "images"
    labels = tmp_path / "labels"
    front = images / "golden_front.imageset" / "golden_front.jpg"
    back = images / "golden_back.imageset" / "golden_back.jpg"
    write_image(front)
    write_image(back)
    labels.mkdir()
    (labels / "golden_front.json").write_text(
        json.dumps({"polygon": [[60, 40], [340, 45], [335, 520], [55, 515]]}),
        encoding="utf-8",
    )

    summary = export_training_dataset(
        [front, back],
        tmp_path / "dataset",
        labels_dir=labels,
        split_spec="train=1,val=0,test=0",
    )

    assert summary.image_count == 2
    assert summary.labeled_count == 1
    assert summary.unlabeled_count == 1
    assert (tmp_path / "dataset/images/train/golden_front.imageset__golden_front.jpg").is_file()
    coco = json.loads((tmp_path / "dataset/annotations/instances_train.json").read_text())
    assert coco["categories"][0]["name"] == "outer_card"
    assert len(coco["images"]) == 2
    assert len(coco["annotations"]) == 1
    assert coco["annotations"][0]["segmentation"][0][:4] == [60.0, 40.0, 340.0, 45.0]
    tasks = json.loads((tmp_path / "dataset/labeling_tasks.json").read_text())
    assert len(tasks) == 1
    assert tasks[0]["data"]["target"] == "outer_card"
    assert "predictions" not in tasks[0]


def test_export_training_dataset_can_write_labeling_preannotations(tmp_path) -> None:
    image = tmp_path / "images" / "golden_user_front.imageset" / "golden_user_front.jpg"
    write_card_image(image)

    summary = export_training_dataset(
        [image],
        tmp_path / "dataset",
        split_spec="train=1,val=0,test=0",
        include_preannotations=True,
        preannotation_min_score=0.10,
    )

    assert summary.labeled_count == 0
    tasks = json.loads((tmp_path / "dataset/labeling_tasks.json").read_text())
    assert len(tasks) == 1
    assert tasks[0]["meta"]["preannotation"]["status"] == "suggested"
    prediction = tasks[0]["predictions"][0]
    assert prediction["model_version"] == "noble-opencv-outer-boundary-seed"
    result = prediction["result"][0]
    assert result["type"] == "polygonlabels"
    assert result["value"]["polygonlabels"] == ["outer_card"]
    assert len(result["value"]["points"]) == 4

    coco = json.loads((tmp_path / "dataset/annotations/instances_train.json").read_text())
    assert coco["annotations"] == [], "preannotations must not be treated as ground-truth COCO labels"


def test_load_polygon_label_accepts_normalized_named_corners(tmp_path) -> None:
    label = tmp_path / "card.json"
    label.write_text(
        json.dumps(
            {
                "topLeft": {"x": 0.10, "y": 0.08},
                "topRight": {"x": 0.90, "y": 0.08},
                "bottomRight": {"x": 0.88, "y": 0.92},
                "bottomLeft": {"x": 0.12, "y": 0.92},
            }
        ),
        encoding="utf-8",
    )

    polygon = load_polygon_label(label, 400, 560)

    assert polygon[0] == (40.0, 44.800000000000004)
    assert polygon[2] == (352.0, 515.2)


def test_load_polygon_label_rejects_tiny_inner_rectangle(tmp_path) -> None:
    label = tmp_path / "inner.json"
    label.write_text(
        json.dumps({"polygon": [[190, 260], [210, 260], [210, 285], [190, 285]]}),
        encoding="utf-8",
    )

    with pytest.raises(ValueError, match="area too small"):
        load_polygon_label(label, 400, 560)


def test_fixtures_from_calibration_summary_filters_states(tmp_path) -> None:
    summary_path = tmp_path / "summary.json"
    summary_path.write_text(
        json.dumps(
            {
                "entries": [
                    {"fixture": "/tmp/a.jpg", "state": "accepted"},
                    {"fixture": "/tmp/b.jpg", "state": "rescue"},
                    {"fixture": "/tmp/c.jpg", "state": "retake"},
                ]
            }
        ),
        encoding="utf-8",
    )

    fixtures = fixtures_from_calibration_summary(summary_path, states={"rescue", "retake"})

    assert fixtures == [Path("/tmp/b.jpg"), Path("/tmp/c.jpg")]
