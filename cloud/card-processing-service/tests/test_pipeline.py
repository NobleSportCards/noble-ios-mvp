from __future__ import annotations

import base64
from io import BytesIO
from pathlib import Path

import cv2
import numpy as np
import pytest
from PIL import Image

from app.models import CloudProcessRequest, CloudQualityPolicy, CloudSideRequest
from app.segmentation_provider import SegmentationResult
from app.pipeline import decode_image, process_capture
import app.pipeline as pipeline_module


@pytest.fixture(autouse=True)
def isolate_runtime_env(monkeypatch) -> None:
    monkeypatch.delenv("NOBLE_REQUIRE_SEGMENTATION_FOR_AUTO_ACCEPT", raising=False)
    monkeypatch.delenv("NOBLE_SEGMENTATION_PROVIDER", raising=False)
    monkeypatch.delenv("NOBLE_SEGMENTATION_PROVIDERS", raising=False)
    monkeypatch.delenv("NOBLE_SEGMENTATION_ENDPOINT_URL", raising=False)
    monkeypatch.delenv("NOBLE_ROBOFLOW_API_KEY", raising=False)


def encode_jpeg(image: np.ndarray) -> str:
    buffer = BytesIO()
    Image.fromarray(image).save(buffer, format="JPEG", quality=95)
    return base64.b64encode(buffer.getvalue()).decode("ascii")


def decode_png_rgba(value: str) -> np.ndarray:
    return np.array(Image.open(BytesIO(base64.b64decode(value))).convert("RGBA"))


def synthetic_card(angle_degrees: float = -12, clipped: bool = False) -> np.ndarray:
    height, width = 900, 1200
    image = np.zeros((height, width, 3), dtype=np.uint8)
    image[:] = np.array([183, 138, 83], dtype=np.uint8)
    for x in range(0, width, 31):
        cv2.line(image, (x, 0), (x + 120, height), (105, 77, 42), 2)

    center = (155, 430) if clipped else (610, 455)
    card_size = (360, 505)
    rect = (center, card_size, angle_degrees)
    box = cv2.boxPoints(rect).astype(np.int32)
    cv2.fillConvexPoly(image, box, (232, 232, 224))

    inner = (center, (255, 345), angle_degrees)
    inner_box = cv2.boxPoints(inner).astype(np.int32)
    cv2.fillConvexPoly(image, inner_box, (44, 98, 185))

    art = (center, (205, 205), angle_degrees)
    art_box = cv2.boxPoints(art).astype(np.int32)
    cv2.fillConvexPoly(image, art_box, (248, 214, 67))
    cv2.polylines(image, [box], True, (180, 180, 172), 16, lineType=cv2.LINE_AA)
    cv2.polylines(image, [inner_box], True, (19, 42, 110), 8, lineType=cv2.LINE_AA)
    return image


def request_for(image: np.ndarray) -> CloudProcessRequest:
    side = CloudSideRequest(
        side="FRONT",
        framesJPEGBase64=[encode_jpeg(image)],
        selectedFrameIndex=0,
        liveQuadHint=None,
        videoFieldOfView=None,
        qualityReport={},
    )
    return CloudProcessRequest(
        version=1,
        captureID="test-capture",
        captureMode="frontOnly",
        holderType="raw",
        front=side,
        back=None,
        policy=CloudQualityPolicy(),
    )


def manual_quad_for_synthetic(angle_degrees: float = -12) -> dict[str, dict[str, float]]:
    box = cv2.boxPoints(((610, 455), (360, 505), angle_degrees)).astype(np.float32)
    rect = np.zeros((4, 2), dtype=np.float32)
    sums = box.sum(axis=1)
    diffs = np.diff(box, axis=1).reshape(-1)
    rect[0] = box[np.argmin(sums)]
    rect[2] = box[np.argmax(sums)]
    rect[1] = box[np.argmin(diffs)]
    rect[3] = box[np.argmax(diffs)]
    return {
        "topLeft": {"x": float(rect[0][0]), "y": float(rect[0][1])},
        "topRight": {"x": float(rect[1][0]), "y": float(rect[1][1])},
        "bottomRight": {"x": float(rect[2][0]), "y": float(rect[2][1])},
        "bottomLeft": {"x": float(rect[3][0]), "y": float(rect[3][1])},
    }


def test_process_selects_outer_card_over_inner_art() -> None:
    response = process_capture(request_for(synthetic_card()))
    report = response.front.report

    assert report.retakeReason is None
    assert report.candidateSource.startswith(("cloud/opencvContourQuad", "cloud/opencvMinAreaOuter"))
    assert report.textureWidth == 1503
    assert report.textureHeight == 2100
    assert abs(report.aspect - (63 / 88)) < 0.01
    assert report.outerBoundaryConfidence >= 0.68
    assert report.edgeCompletenessScore >= 0.97
    assert report.opaqueBackgroundPixelCount == 0

    cutout = decode_image(response.front.rectifiedJPEGBase64)
    assert cutout.shape[:2] == (2100, 1503)


def test_manual_quad_hint_is_authoritative_outer_boundary() -> None:
    image = synthetic_card()
    request = request_for(image)
    request.front.manualQuadHint = manual_quad_for_synthetic()

    response = process_capture(request)
    report = response.front.report

    assert report.retakeReason is None
    assert report.candidateSource == "cloud/manualOuterCard"
    assert report.textureWidth == 1503
    assert report.textureHeight == 2100
    assert abs(report.aspect - (63 / 88)) < 0.01
    assert report.outerBoundaryConfidence >= 0.72
    assert report.opaqueBackgroundPixelCount == 0


def test_production_gate_requires_segmentation_provider_for_auto_accept(monkeypatch) -> None:
    monkeypatch.setenv("NOBLE_REQUIRE_SEGMENTATION_FOR_AUTO_ACCEPT", "true")
    monkeypatch.setattr(
        pipeline_module.SegmentationProvider,
        "configured",
        classmethod(lambda cls: None),
    )

    response = process_capture(request_for(synthetic_card()))
    report = response.front.report

    assert report.retakeReason is None
    assert report.manualRescueRequired is True
    assert report.fallbackReason == "segmentationProviderRequiredForAutoAccept"
    assert report.candidateSource.startswith("cloud/opencv")


def test_segmentation_provider_runs_before_no_boundary_fallback(monkeypatch) -> None:
    class FakeSegmentationProvider:
        def segment_card(self, image, side, initial_corners):
            assert initial_corners is None
            return SegmentationResult(
                source="fake-mask",
                confidence=0.93,
                polygon=np.array(
                    [
                        [310, 150],
                        [650, 150],
                        [650, 630],
                        [310, 630],
                    ],
                    dtype=np.float32,
                ),
            )

    monkeypatch.setattr(
        pipeline_module.SegmentationProvider,
        "configured",
        classmethod(lambda cls: FakeSegmentationProvider()),
    )
    image = np.full((780, 960, 3), 128, dtype=np.uint8)

    response = process_capture(request_for(image))
    report = response.front.report

    assert report.candidateSource == "cloud/fake-mask"
    assert report.usedCropFallback is False
    assert report.fallbackReason is None


def test_process_marks_clipped_card_for_retake() -> None:
    response = process_capture(request_for(synthetic_card(clipped=True)))
    report = response.front.report

    assert report.retakeReason in {"sourceBorderTouch", "lowOuterBoundaryConfidence", "noOuterBoundary"}
    assert report.outerBoundaryConfidence < 0.95


def test_response_is_deterministic_for_same_input() -> None:
    request = request_for(synthetic_card(angle_degrees=8))
    first = process_capture(request)
    second = process_capture(request)

    assert first.front.rectifiedJPEGBase64 == second.front.rectifiedJPEGBase64
    assert first.front.cutoutPNGBase64 == second.front.cutoutPNGBase64
    assert first.front.report == second.front.report


def test_real_golden_user_front_routes_to_rescue_when_background_sliver_remains() -> None:
    repo = Path(__file__).resolve().parents[3]
    front_path = repo / "NobleApp/Assets.xcassets/golden_user_front.imageset/golden_user_front.jpg"
    back_path = repo / "NobleApp/Assets.xcassets/golden_user_back.imageset/golden_user_back.jpg"

    front = CloudSideRequest(
        side="FRONT",
        framesJPEGBase64=[base64.b64encode(front_path.read_bytes()).decode("ascii")],
        qualityReport={},
    )
    back = CloudSideRequest(
        side="BACK",
        framesJPEGBase64=[base64.b64encode(back_path.read_bytes()).decode("ascii")],
        qualityReport={},
    )
    response = process_capture(
        CloudProcessRequest(
            version=1,
            captureID="real-golden-user",
            captureMode="frontAndBack",
            holderType="raw",
            front=front,
            back=back,
            policy=CloudQualityPolicy(),
        )
    )

    front_report = response.front.report
    assert front_report.retakeReason is None
    assert front_report.textureWidth == 1503
    assert front_report.textureHeight == 2100
    assert front_report.outerBoundaryConfidence >= 0.75
    assert front_report.candidateSource.startswith("cloud/opencvMinAreaOuter")
    assert front_report.manualRescueRequired is True
    assert front_report.candidateScore < 0.82
    assert front_report.opaqueBackgroundPixelCount > 1200
    assert front_report.rgbContaminationScore >= 0.020
    front_cutout = decode_png_rgba(response.front.cutoutPNGBase64)
    assert front_cutout[1450, 1460, 3] > 220, "rescue texture must preserve the right-side card content"

    back_report = response.back.report
    assert back_report.retakeReason is None
    assert back_report.textureWidth == 1503
    assert back_report.textureHeight == 2100
    assert back_report.outerBoundaryConfidence >= 0.75
    assert back_report.edgeCompletenessScore >= 0.98
    assert back_report.manualRescueRequired is False
    assert back_report.opaqueBackgroundPixelCount == 0
    assert back_report.rgbContaminationScore < 0.012


def test_real_golden_user_front_accepts_precise_cloud_boundary(monkeypatch) -> None:
    class FakeSegmentationProvider:
        def segment_card(self, image, side, initial_corners):
            assert side == "FRONT"
            assert initial_corners is not None
            return SegmentationResult(
                source="fake-perfect-boundary",
                confidence=0.98,
                polygon=np.array(
                    [
                        [340, 885],
                        [2468, 820],
                        [2558, 3628],
                        [374, 3696],
                    ],
                    dtype=np.float32,
                ),
            )

    monkeypatch.setattr(
        pipeline_module.SegmentationProvider,
        "configured",
        classmethod(lambda cls: FakeSegmentationProvider()),
    )
    repo = Path(__file__).resolve().parents[3]
    front_path = repo / "NobleApp/Assets.xcassets/golden_user_front.imageset/golden_user_front.jpg"
    front = CloudSideRequest(
        side="FRONT",
        framesJPEGBase64=[base64.b64encode(front_path.read_bytes()).decode("ascii")],
        qualityReport={},
    )

    response = process_capture(
        CloudProcessRequest(
            version=1,
            captureID="real-golden-user-cloud-refined",
            captureMode="frontOnly",
            holderType="raw",
            front=front,
            policy=CloudQualityPolicy(),
        )
    )

    report = response.front.report
    assert report.candidateSource == "cloud/fake-perfect-boundary"
    assert report.manualRescueRequired is False
    assert report.retakeReason is None
    assert report.outerBoundaryConfidence >= 0.94
    assert report.opaqueBackgroundPixelCount == 0
    assert report.rgbContaminationScore < 0.004


def test_real_golden_user_front_rejects_cloud_boundary_that_crops_border(monkeypatch) -> None:
    class CroppingSegmentationProvider:
        def segment_card(self, image, side, initial_corners):
            return SegmentationResult(
                source="sam2/inset-face-mask",
                confidence=0.99,
                polygon=np.array(
                    [
                        [610, 1080],
                        [2130, 1030],
                        [2190, 3200],
                        [670, 3250],
                    ],
                    dtype=np.float32,
                ),
            )

    monkeypatch.setattr(
        pipeline_module.SegmentationProvider,
        "configured",
        classmethod(lambda cls: CroppingSegmentationProvider()),
    )
    repo = Path(__file__).resolve().parents[3]
    front_path = repo / "NobleApp/Assets.xcassets/golden_user_front.imageset/golden_user_front.jpg"
    front = CloudSideRequest(
        side="FRONT",
        framesJPEGBase64=[base64.b64encode(front_path.read_bytes()).decode("ascii")],
        qualityReport={},
    )

    response = process_capture(
        CloudProcessRequest(
            version=1,
            captureID="real-golden-user-cloud-cropped",
            captureMode="frontOnly",
            holderType="raw",
            front=front,
            policy=CloudQualityPolicy(),
        )
    )

    report = response.front.report
    assert report.candidateSource.startswith("cloud/opencvMinAreaOuter")
    assert report.manualRescueRequired is True


def test_real_tilted_back_with_large_expansion_routes_to_rescue() -> None:
    image_path = Path("/Users/larissamiyoshi/Downloads/Noble/IMG_6696.JPG")
    request = request_for(decode_image(base64.b64encode(image_path.read_bytes()).decode("ascii")))

    response = process_capture(request)
    report = response.front.report

    assert report.retakeReason is None
    assert report.boundaryExpansionRatio > 0.026
    assert report.manualRescueRequired is True
