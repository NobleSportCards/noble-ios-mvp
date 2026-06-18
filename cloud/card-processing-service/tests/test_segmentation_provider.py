from __future__ import annotations

import base64
from io import BytesIO

import numpy as np
import httpx
from PIL import Image, ImageDraw

from app.models import CloudQualityPolicy
from app.pipeline import BoundaryCandidate, candidate_from_segmentation_result
from app.segmentation_provider import (
    ChainedSegmentationProvider,
    PromptedSegmentationProvider,
    RoboflowSegmentationProvider,
    SegmentationProvider,
    SegmentationResult,
    parse_segmentation_response,
)


def test_parse_segmentation_response_accepts_prediction_points() -> None:
    result = parse_segmentation_response(
        {
            "source": "roboflow/card-boundary",
            "predictions": [
                {
                    "confidence": 0.91,
                    "points": [
                        {"x": 100, "y": 80},
                        {"x": 420, "y": 90},
                        {"x": 410, "y": 540},
                        {"x": 90, "y": 530},
                    ],
                }
            ],
        }
    )

    assert result is not None
    assert result.confidence == 0.91
    assert result.polygon.shape == (4, 2)


def test_parse_segmentation_response_filters_non_card_classes() -> None:
    result = parse_segmentation_response(
        {
            "source": "roboflow/card-boundary",
            "predictions": [
                {
                    "class": "table",
                    "confidence": 0.99,
                    "points": [[0, 0], [1000, 0], [1000, 900], [0, 900]],
                },
                {
                    "class": "card",
                    "confidence": 0.82,
                    "points": [[100, 80], [420, 90], [410, 540], [90, 530]],
                },
            ],
        },
        accepted_classes={"card"},
    )

    assert result is not None
    assert result.confidence == 0.82
    assert result.polygon[:, 0].max() == 420


def test_parse_segmentation_response_accepts_roboflow_hyphenated_outer_card_class() -> None:
    result = parse_segmentation_response(
        {
            "source": "roboflow/card-boundary",
            "predictions": [
                {
                    "class": "outer-card",
                    "confidence": 0.91,
                    "points": [[100, 80], [420, 90], [410, 540], [90, 530]],
                }
            ],
        },
        accepted_classes={"outer-card"},
    )

    assert result is not None
    assert result.confidence == 0.91


def test_parse_segmentation_response_accepts_mask_png_base64() -> None:
    image = Image.new("L", (320, 448), 0)
    draw = ImageDraw.Draw(image)
    draw.rounded_rectangle((48, 34, 272, 414), radius=18, fill=255)
    buffer = BytesIO()
    image.save(buffer, format="PNG")

    result = parse_segmentation_response(
        {
            "source": "sam2/card-mask",
            "confidence": 0.96,
            "maskPNGBase64": base64.b64encode(buffer.getvalue()).decode("ascii"),
        }
    )

    assert result is not None
    assert result.source == "sam2/card-mask"
    assert result.confidence == 0.96
    assert result.polygon.shape[0] >= 4
    assert result.polygon[:, 0].min() <= 50
    assert result.polygon[:, 0].max() >= 270


def test_parse_segmentation_response_accepts_sam_masks_array() -> None:
    image = Image.new("L", (320, 448), 0)
    draw = ImageDraw.Draw(image)
    draw.rounded_rectangle((48, 34, 272, 414), radius=18, fill=255)
    buffer = BytesIO()
    image.save(buffer, format="PNG")

    result = parse_segmentation_response(
        {
            "source": "sam3/prompted-card-mask",
            "masks": [
                {
                    "score": 0.97,
                    "mask": "data:image/png;base64," + base64.b64encode(buffer.getvalue()).decode("ascii"),
                }
            ],
        }
    )

    assert result is not None
    assert result.confidence == 0.97
    assert result.polygon.shape[0] >= 4


def test_segmentation_polygon_becomes_boundary_candidate() -> None:
    polygon = np.array(
        [
            [400, 100],
            [730, 110],
            [720, 570],
            [390, 560],
        ],
        dtype=np.float32,
    )
    result = SegmentationResult(
        source="sam2/card-mask",
        confidence=0.94,
        polygon=polygon,
    )

    candidate = candidate_from_segmentation_result(result, (700, 1000), CloudQualityPolicy())

    assert candidate is not None
    assert candidate.source == "cloud/sam2/card-mask"
    assert candidate.score > 0.85
    assert candidate.area_ratio > 0.20


def test_segmentation_candidate_rejects_internal_rectangle_when_initial_outer_exists() -> None:
    initial = BoundaryCandidate(
        corners=np.array(
            [
                [250, 70],
                [760, 80],
                [745, 790],
                [235, 780],
            ],
            dtype=np.float32,
        ),
        contour=np.array(
            [
                [250, 70],
                [760, 80],
                [745, 790],
                [235, 780],
            ],
            dtype=np.float32,
        ),
        score=0.82,
        area_ratio=0.35,
        min_inset_fraction=0.07,
        aspect_error=0.02,
        source="cloud/opencvMinAreaOuter",
    )
    internal = SegmentationResult(
        source="roboflow/card-boundary",
        confidence=0.97,
        polygon=np.array(
            [
                [365, 190],
                [650, 195],
                [640, 590],
                [355, 585],
            ],
            dtype=np.float32,
        ),
    )

    candidate = candidate_from_segmentation_result(
        internal,
        (900, 1000),
        CloudQualityPolicy(),
        initial_candidate=initial,
    )

    assert candidate is None


def test_segmentation_candidate_rejects_modestly_inset_border_crop() -> None:
    initial = BoundaryCandidate(
        corners=np.array(
            [
                [250, 70],
                [760, 80],
                [745, 790],
                [235, 780],
            ],
            dtype=np.float32,
        ),
        contour=np.array(
            [
                [250, 70],
                [760, 80],
                [745, 790],
                [235, 780],
            ],
            dtype=np.float32,
        ),
        score=0.76,
        area_ratio=0.35,
        min_inset_fraction=0.07,
        aspect_error=0.02,
        source="cloud/opencvMinAreaOuter",
    )
    inset_border = SegmentationResult(
        source="sam2/prompted-card-mask",
        confidence=0.98,
        polygon=np.array(
            [
                [285, 105],
                [720, 112],
                [708, 748],
                [273, 740],
            ],
            dtype=np.float32,
        ),
    )

    candidate = candidate_from_segmentation_result(
        inset_border,
        (900, 1000),
        CloudQualityPolicy(),
        initial_candidate=initial,
    )

    assert candidate is None


def test_roboflow_provider_posts_base64_image_and_parses_card_points() -> None:
    requests: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        requests.append(request)
        assert request.url.path == "/noble-card-boundary/3"
        assert request.url.params["api_key"] == "rf-test"
        assert request.url.params["image_type"] == "base64"
        assert request.url.params["mask_decode_mode"] == "accurate"
        assert len(request.content) > 100
        return httpx.Response(
            200,
            json={
                "source": "roboflow/card-boundary",
                "predictions": [
                    {
                        "class": "card",
                        "confidence": 0.93,
                        "points": [
                            {"x": 100, "y": 80},
                            {"x": 420, "y": 90},
                            {"x": 410, "y": 540},
                            {"x": 90, "y": 530},
                        ],
                    }
                ],
            },
        )

    provider = RoboflowSegmentationProvider(
        dataset_id="noble-card-boundary",
        version_id="3",
        api_key="rf-test",
        base_url="https://serverless.roboflow.com",
        accepted_classes={"card"},
        transport=httpx.MockTransport(handler),
    )
    image = np.full((160, 120, 3), 210, dtype=np.uint8)

    result = provider.segment_card(image, "FRONT", None)

    assert result is not None
    assert result.confidence == 0.93
    assert result.polygon.shape == (4, 2)
    assert len(requests) == 1


def test_prompted_provider_posts_box_and_point_prompts() -> None:
    requests: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        requests.append(request)
        data = request.read()
        assert b'"boxPrompt"' in data
        assert b'"pointPrompts"' in data
        assert b'"initialBox"' in data
        assert request.headers["authorization"] == "Bearer sam-test"
        return httpx.Response(
            200,
            json={
                "source": "sam2/prompted-card-mask",
                "confidence": 0.95,
                "polygon": [[96, 77], [424, 86], [414, 544], [88, 533]],
            },
        )

    provider = PromptedSegmentationProvider(
        endpoint_url="https://sam.example.test/segment",
        api_key="sam-test",
        transport=httpx.MockTransport(handler),
    )
    image = np.full((700, 1000, 3), 210, dtype=np.uint8)
    initial = np.array([[250, 70], [760, 80], [745, 790], [235, 780]], dtype=np.float32)

    result = provider.segment_card(image, "FRONT", initial)

    assert result is not None
    assert result.source == "sam2/prompted-card-mask"
    assert result.confidence == 0.95
    assert len(requests) == 1


def test_chained_provider_falls_back_to_next_provider() -> None:
    class EmptyProvider(SegmentationProvider):
        def __init__(self) -> None:
            super().__init__("https://empty.example.test")

        def segment_card(self, image, side, initial_corners):
            return None

    class WorkingProvider(SegmentationProvider):
        def __init__(self) -> None:
            super().__init__("https://working.example.test")

        def segment_card(self, image, side, initial_corners):
            return SegmentationResult(
                source="sam2/fallback",
                confidence=0.88,
                polygon=np.array([[10, 10], [100, 10], [100, 140], [10, 140]], dtype=np.float32),
            )

    provider = ChainedSegmentationProvider([EmptyProvider(), WorkingProvider()])

    result = provider.segment_card(np.full((160, 120, 3), 210, dtype=np.uint8), "BACK", None)

    assert result is not None
    assert result.source == "sam2/fallback"


def test_configured_selects_roboflow_provider(monkeypatch) -> None:
    monkeypatch.setenv("NOBLE_SEGMENTATION_PROVIDER", "roboflow")
    monkeypatch.setenv("NOBLE_ROBOFLOW_DATASET_ID", "noble-card-boundary")
    monkeypatch.setenv("NOBLE_ROBOFLOW_VERSION_ID", "3")
    monkeypatch.setenv("NOBLE_ROBOFLOW_API_KEY", "rf-test")
    monkeypatch.setenv("NOBLE_SEGMENTATION_ACCEPT_CLASSES", "card,graded_card")

    provider = SegmentationProvider.configured()

    assert isinstance(provider, RoboflowSegmentationProvider)
    assert provider.endpoint_url == "https://serverless.roboflow.com/noble-card-boundary/3"
    assert provider.api_key == "rf-test"
    assert provider.accepted_classes == {"card", "graded_card"}


def test_configured_selects_prompted_provider(monkeypatch) -> None:
    monkeypatch.setenv("NOBLE_SEGMENTATION_PROVIDER", "sam2")
    monkeypatch.setenv("NOBLE_PROMPT_SEGMENTATION_ENDPOINT_URL", "https://sam.example.test/segment")
    monkeypatch.setenv("NOBLE_PROMPT_SEGMENTATION_API_KEY", "sam-test")

    provider = SegmentationProvider.configured()

    assert isinstance(provider, PromptedSegmentationProvider)
    assert provider.endpoint_url == "https://sam.example.test/segment"
    assert provider.api_key == "sam-test"


def test_configured_selects_provider_chain(monkeypatch) -> None:
    monkeypatch.setenv("NOBLE_SEGMENTATION_PROVIDERS", "roboflow,sam2")
    monkeypatch.setenv("NOBLE_ROBOFLOW_DATASET_ID", "noble-card-boundary")
    monkeypatch.setenv("NOBLE_ROBOFLOW_VERSION_ID", "3")
    monkeypatch.setenv("NOBLE_ROBOFLOW_API_KEY", "rf-test")
    monkeypatch.setenv("NOBLE_PROMPT_SEGMENTATION_ENDPOINT_URL", "https://sam.example.test/segment")

    provider = SegmentationProvider.configured()

    assert isinstance(provider, ChainedSegmentationProvider)
    assert len(provider.providers) == 2
    assert isinstance(provider.providers[0], RoboflowSegmentationProvider)
    assert isinstance(provider.providers[1], PromptedSegmentationProvider)
