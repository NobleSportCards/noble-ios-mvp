from __future__ import annotations

import base64
from io import BytesIO

import numpy as np
from PIL import Image

from app.calibration import CloudCalibrationGates, evaluate_report, write_contact_sheet
from app.models import CloudProcessedSide, ProcessingQualityReport


def encode_image(image: Image.Image, fmt: str = "PNG") -> str:
    buffer = BytesIO()
    image.save(buffer, format=fmt)
    return base64.b64encode(buffer.getvalue()).decode("ascii")


def accepted_report() -> ProcessingQualityReport:
    return ProcessingQualityReport(
        usedCropFallback=False,
        skewDegrees=0.0,
        cornerRadiusFraction=0.052,
        aspect=63.0 / 88.0,
        cutoutSucceeded=True,
        fallbackReason=None,
        candidateSource="cloud/unit",
        candidateScore=0.95,
        manualRescueRequired=False,
        textureWidth=1503,
        textureHeight=2100,
        edgeCompletenessScore=0.99,
        opaqueBackgroundPixelCount=0,
        rgbContaminationScore=0.0,
        alphaBBoxAspect=63.0 / 88.0,
    )


def test_evaluate_report_separates_hard_failures_from_rescue_warnings() -> None:
    report = accepted_report()
    report.manualRescueRequired = True
    report.rgbContaminationScore = 0.12

    failures, warnings = evaluate_report(report, CloudCalibrationGates())

    assert failures == []
    assert "manualRescueRequired=true" in warnings
    assert any(item.startswith("rgbContaminationScore=") for item in warnings)


def test_evaluate_report_flags_fallback_as_hard_failure() -> None:
    report = accepted_report()
    report.usedCropFallback = True

    failures, warnings = evaluate_report(report, CloudCalibrationGates())

    assert "usedCropFallback=true" in failures
    assert warnings == []


def test_write_contact_sheet_creates_review_png(tmp_path) -> None:
    original = Image.fromarray(np.full((180, 240, 3), 180, dtype=np.uint8), mode="RGB")
    rectified = Image.fromarray(np.full((280, 200, 3), 90, dtype=np.uint8), mode="RGB")
    cutout = Image.new("RGBA", (200, 280), (40, 120, 210, 255))
    report = accepted_report()
    side = CloudProcessedSide(
        side="FRONT",
        originalJPEGBase64=encode_image(original, "JPEG"),
        rectifiedJPEGBase64=encode_image(rectified, "JPEG"),
        cutoutPNGBase64=encode_image(cutout, "PNG"),
        report=report,
    )

    path = tmp_path / "sheet.png"
    write_contact_sheet(path, "unit", side.originalJPEGBase64, side)

    assert path.is_file()
    image = Image.open(path)
    assert image.width > 900
    assert image.height > 300
