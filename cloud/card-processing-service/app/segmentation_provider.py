from __future__ import annotations

import base64
import os
from dataclasses import dataclass
from io import BytesIO
from pathlib import Path
from typing import Any

import cv2
import httpx
import numpy as np
from PIL import Image


def load_local_env() -> None:
    path = Path(__file__).resolve().parents[1] / ".env.local"
    if not path.is_file():
        return
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip().strip('"').strip("'")
        if key and key not in os.environ:
            os.environ[key] = value


load_local_env()


@dataclass(frozen=True)
class SegmentationResult:
    source: str
    confidence: float
    polygon: np.ndarray


class SegmentationProvider:
    def __init__(
        self,
        endpoint_url: str,
        api_key: str | None = None,
        timeout_seconds: float = 24.0,
        accepted_classes: set[str] | None = None,
        transport: httpx.BaseTransport | None = None,
    ) -> None:
        self.endpoint_url = endpoint_url
        self.api_key = api_key
        self.timeout_seconds = timeout_seconds
        self.accepted_classes = accepted_classes
        self.transport = transport

    @classmethod
    def configured(cls) -> "SegmentationProvider | None":
        accepted_classes = parse_class_filter(os.getenv("NOBLE_SEGMENTATION_ACCEPT_CLASSES", ""))
        chain = parse_provider_chain(os.getenv("NOBLE_SEGMENTATION_PROVIDERS", ""))
        if chain:
            return ChainedSegmentationProvider.configured(chain, accepted_classes=accepted_classes)

        provider = os.getenv("NOBLE_SEGMENTATION_PROVIDER", "generic").strip().lower()
        return configured_provider_by_name(provider, accepted_classes=accepted_classes)

    def segment_card(
        self,
        image: np.ndarray,
        side: str,
        initial_corners: np.ndarray | None,
    ) -> SegmentationResult | None:
        payload: dict[str, Any] = base_segmentation_payload(image, side, initial_corners)

        headers = {"Content-Type": "application/json"}
        if self.api_key:
            headers["Authorization"] = f"Bearer {self.api_key}"

        with httpx.Client(timeout=self.timeout_seconds, transport=self.transport) as client:
            response = client.post(self.endpoint_url, json=payload, headers=headers)
            response.raise_for_status()
            data = response.json()
        return parse_segmentation_response(data, accepted_classes=self.accepted_classes)


class ChainedSegmentationProvider(SegmentationProvider):
    def __init__(self, providers: list[SegmentationProvider]) -> None:
        super().__init__(endpoint_url="chain://segmentation-providers")
        self.providers = providers

    @classmethod
    def configured(
        cls,
        provider_names: list[str],
        accepted_classes: set[str] | None = None,
    ) -> "ChainedSegmentationProvider | None":
        providers: list[SegmentationProvider] = []
        for name in provider_names:
            provider = configured_provider_by_name(name, accepted_classes=accepted_classes)
            if provider is not None:
                providers.append(provider)
        return cls(providers) if providers else None

    def segment_card(
        self,
        image: np.ndarray,
        side: str,
        initial_corners: np.ndarray | None,
    ) -> SegmentationResult | None:
        for provider in self.providers:
            try:
                result = provider.segment_card(image, side, initial_corners)
            except httpx.HTTPError:
                continue
            if result is not None:
                return result
        return None


def configured_provider_by_name(
    provider: str,
    accepted_classes: set[str] | None = None,
) -> SegmentationProvider | None:
    provider = provider.strip().lower()
    if provider == "roboflow":
        return RoboflowSegmentationProvider.configured(accepted_classes=accepted_classes)
    if provider in {"prompted", "sam", "sam2", "sam3"}:
        return PromptedSegmentationProvider.configured(accepted_classes=accepted_classes)

    endpoint_url = os.getenv("NOBLE_SEGMENTATION_ENDPOINT_URL", "").strip()
    if not endpoint_url:
        return None
    api_key = os.getenv("NOBLE_SEGMENTATION_API_KEY", "").strip() or None
    timeout = float(os.getenv("NOBLE_SEGMENTATION_TIMEOUT_SECONDS", "24"))
    return SegmentationProvider(
        endpoint_url=endpoint_url,
        api_key=api_key,
        timeout_seconds=timeout,
        accepted_classes=accepted_classes,
    )


class PromptedSegmentationProvider(SegmentationProvider):
    @classmethod
    def configured(
        cls,
        accepted_classes: set[str] | None = None,
    ) -> "PromptedSegmentationProvider | None":
        endpoint_url = (
            os.getenv("NOBLE_PROMPT_SEGMENTATION_ENDPOINT_URL", "").strip()
            or os.getenv("NOBLE_SEGMENTATION_ENDPOINT_URL", "").strip()
        )
        if not endpoint_url:
            return None
        api_key = (
            os.getenv("NOBLE_PROMPT_SEGMENTATION_API_KEY", "").strip()
            or os.getenv("NOBLE_SEGMENTATION_API_KEY", "").strip()
            or None
        )
        timeout = float(os.getenv("NOBLE_PROMPT_SEGMENTATION_TIMEOUT_SECONDS", os.getenv("NOBLE_SEGMENTATION_TIMEOUT_SECONDS", "30")))
        return cls(
            endpoint_url=endpoint_url,
            api_key=api_key,
            timeout_seconds=timeout,
            accepted_classes=accepted_classes,
        )

    def segment_card(
        self,
        image: np.ndarray,
        side: str,
        initial_corners: np.ndarray | None,
    ) -> SegmentationResult | None:
        payload = base_segmentation_payload(image, side, initial_corners)
        payload.update(prompt_payload(image, initial_corners))

        headers = {"Content-Type": "application/json"}
        if self.api_key:
            headers["Authorization"] = f"Bearer {self.api_key}"

        with httpx.Client(timeout=self.timeout_seconds, transport=self.transport) as client:
            response = client.post(self.endpoint_url, json=payload, headers=headers)
            response.raise_for_status()
            data = response.json()
        return parse_segmentation_response(data, accepted_classes=self.accepted_classes)


def parse_provider_chain(value: str) -> list[str]:
    return [item.strip().lower() for item in value.split(",") if item.strip()]


def base_segmentation_payload(
    image: np.ndarray,
    side: str,
    initial_corners: np.ndarray | None,
) -> dict[str, Any]:
    height, width = image.shape[:2]
    payload: dict[str, Any] = {
        "target": "trading_card_outer_boundary",
        "side": side,
        "imageJPEGBase64": encode_jpeg(image),
        "imageSize": {"width": int(width), "height": int(height)},
    }
    if initial_corners is not None:
        payload["initialQuad"] = initial_corners.astype(float).tolist()
        payload["initialBox"] = box_from_corners(initial_corners).tolist()
    return payload


def prompt_payload(
    image: np.ndarray,
    initial_corners: np.ndarray | None,
) -> dict[str, Any]:
    height, width = image.shape[:2]
    if initial_corners is None:
        margin_x = width * 0.16
        margin_y = height * 0.16
        box = np.array([margin_x, margin_y, width - margin_x, height - margin_y], dtype=np.float32)
        center = np.array([width / 2, height / 2], dtype=np.float32)
    else:
        box = expanded_box_from_corners(initial_corners, (height, width), expansion_fraction=0.045)
        center = initial_corners.astype(np.float32).mean(axis=0)

    x0, y0, x1, y1 = [float(v) for v in box]
    positive = [
        {"x": float(center[0]), "y": float(center[1]), "label": 1},
    ]
    negative = negative_points_around_box(box, (height, width))
    points = positive + negative
    return {
        "prompt": {
            "box": [x0, y0, x1, y1],
            "points": points,
        },
        "boxPrompt": [x0, y0, x1, y1],
        "pointPrompts": points,
    }


def box_from_corners(corners: np.ndarray) -> np.ndarray:
    points = corners.astype(np.float32)
    return np.array(
        [
            float(points[:, 0].min()),
            float(points[:, 1].min()),
            float(points[:, 0].max()),
            float(points[:, 1].max()),
        ],
        dtype=np.float32,
    )


def expanded_box_from_corners(
    corners: np.ndarray,
    image_shape: tuple[int, int],
    expansion_fraction: float,
) -> np.ndarray:
    height, width = image_shape
    box = box_from_corners(corners)
    bw = max(1.0, float(box[2] - box[0]))
    bh = max(1.0, float(box[3] - box[1]))
    pad_x = bw * expansion_fraction
    pad_y = bh * expansion_fraction
    return np.array(
        [
            max(0.0, float(box[0] - pad_x)),
            max(0.0, float(box[1] - pad_y)),
            min(float(width - 1), float(box[2] + pad_x)),
            min(float(height - 1), float(box[3] + pad_y)),
        ],
        dtype=np.float32,
    )


def negative_points_around_box(
    box: np.ndarray,
    image_shape: tuple[int, int],
) -> list[dict[str, float | int]]:
    height, width = image_shape
    x0, y0, x1, y1 = [float(v) for v in box]
    bw = max(1.0, x1 - x0)
    bh = max(1.0, y1 - y0)
    offset = max(8.0, min(bw, bh) * 0.08)
    raw = [
        ((x0 + x1) / 2, y0 - offset),
        ((x0 + x1) / 2, y1 + offset),
        (x0 - offset, (y0 + y1) / 2),
        (x1 + offset, (y0 + y1) / 2),
    ]
    points: list[dict[str, float | int]] = []
    for x, y in raw:
        points.append(
            {
                "x": float(min(max(x, 0.0), width - 1)),
                "y": float(min(max(y, 0.0), height - 1)),
                "label": 0,
            }
        )
    return points


class RoboflowSegmentationProvider(SegmentationProvider):
    def __init__(
        self,
        dataset_id: str,
        version_id: str,
        api_key: str | None,
        base_url: str = "https://serverless.roboflow.com",
        timeout_seconds: float = 24.0,
        accepted_classes: set[str] | None = None,
        transport: httpx.BaseTransport | None = None,
        confidence: float = 0.25,
        overlap: float = 0.30,
    ) -> None:
        endpoint_url = f"{base_url.rstrip('/')}/{dataset_id.strip('/')}/{version_id.strip('/')}"
        super().__init__(
            endpoint_url=endpoint_url,
            api_key=api_key,
            timeout_seconds=timeout_seconds,
            accepted_classes=accepted_classes,
            transport=transport,
        )
        self.confidence = confidence
        self.overlap = overlap

    @classmethod
    def configured(
        cls,
        accepted_classes: set[str] | None = None,
    ) -> "RoboflowSegmentationProvider | None":
        dataset_id = os.getenv("NOBLE_ROBOFLOW_DATASET_ID", "").strip()
        version_id = os.getenv("NOBLE_ROBOFLOW_VERSION_ID", "").strip()
        endpoint_url = os.getenv("NOBLE_SEGMENTATION_ENDPOINT_URL", "").strip()
        api_key = (
            os.getenv("NOBLE_ROBOFLOW_API_KEY", "").strip()
            or os.getenv("NOBLE_SEGMENTATION_API_KEY", "").strip()
            or None
        )
        timeout = float(os.getenv("NOBLE_SEGMENTATION_TIMEOUT_SECONDS", "24"))
        confidence = float(os.getenv("NOBLE_ROBOFLOW_CONFIDENCE", "0.25"))
        overlap = float(os.getenv("NOBLE_ROBOFLOW_OVERLAP", "0.30"))

        if endpoint_url:
            parts = endpoint_url.rstrip("/").split("/")
            if len(parts) < 2:
                return None
            base_url = "/".join(parts[:-2])
            dataset_id = parts[-2]
            version_id = parts[-1]
        else:
            base_url = os.getenv("NOBLE_ROBOFLOW_BASE_URL", "https://serverless.roboflow.com").strip()

        if not dataset_id or not version_id:
            return None

        return cls(
            dataset_id=dataset_id,
            version_id=version_id,
            api_key=api_key,
            base_url=base_url,
            timeout_seconds=timeout,
            accepted_classes=accepted_classes or {"card", "trading_card", "outer_card", "outer-card"},
            confidence=confidence,
            overlap=overlap,
        )

    def segment_card(
        self,
        image: np.ndarray,
        side: str,
        initial_corners: np.ndarray | None,
    ) -> SegmentationResult | None:
        params: dict[str, str] = {
            "format": "json",
            "image_type": "base64",
            "mask_decode_mode": "accurate",
            "confidence": f"{self.confidence:.4f}",
            "overlap": f"{self.overlap:.4f}",
            "max_detections": "10",
            "disable_active_learning": "true",
            "source": "noble-ios-card-capture",
            "source_info": side,
        }
        if self.api_key:
            params["api_key"] = self.api_key

        headers = {
            "Accept": "application/json",
            "Content-Type": "application/x-www-form-urlencoded",
        }
        with httpx.Client(timeout=self.timeout_seconds, transport=self.transport) as client:
            response = client.post(
                self.endpoint_url,
                params=params,
                content=encode_jpeg(image),
                headers=headers,
            )
            response.raise_for_status()
            data = response.json()
        return parse_segmentation_response(data, accepted_classes=self.accepted_classes)


def parse_class_filter(value: str) -> set[str] | None:
    classes = {item.strip().lower() for item in value.split(",") if item.strip()}
    return classes or None


def parse_segmentation_response(
    data: dict[str, Any],
    accepted_classes: set[str] | None = None,
) -> SegmentationResult | None:
    candidates: list[SegmentationResult] = []
    for item in response_items(data):
        if accepted_classes is not None and not item_matches_class_filter(item, accepted_classes):
            continue
        polygon = parse_polygon(item)
        if polygon is None:
            continue
        confidence = float(item.get("confidence", item.get("score", data.get("confidence", 0.0))))
        source = str(item.get("source", data.get("source", "external-segmentation")))
        candidates.append(SegmentationResult(source=source, confidence=confidence, polygon=polygon))
    if not candidates:
        return None
    return max(candidates, key=lambda result: result.confidence)


def item_matches_class_filter(item: dict[str, Any], accepted_classes: set[str]) -> bool:
    raw = item.get("class") or item.get("class_name") or item.get("label") or item.get("name")
    if raw is None:
        return True
    return str(raw).strip().lower() in accepted_classes


def response_items(data: dict[str, Any]) -> list[dict[str, Any]]:
    for key in ("predictions", "masks", "results"):
        items = data.get(key)
        if isinstance(items, list):
            return [item for item in items if isinstance(item, dict)]
    return [data]


def parse_polygon(item: dict[str, Any]) -> np.ndarray | None:
    raw = item.get("polygon") or item.get("points") or item.get("maskPolygon") or item.get("segmentation")
    if raw is not None:
        points: list[list[float]] = []
        if isinstance(raw, list):
            for point in raw:
                if isinstance(point, dict) and "x" in point and "y" in point:
                    points.append([float(point["x"]), float(point["y"])])
                elif isinstance(point, (list, tuple)) and len(point) >= 2:
                    points.append([float(point[0]), float(point[1])])
        if len(points) >= 4:
            return np.array(points, dtype=np.float32)

    return parse_mask_polygon(item)


def parse_mask_polygon(item: dict[str, Any]) -> np.ndarray | None:
    raw = (
        item.get("maskPNGBase64")
        or item.get("maskBase64")
        or item.get("maskImageBase64")
        or item.get("segmentationMaskBase64")
        or item.get("mask")
        or item.get("mask_base64")
    )
    if not isinstance(raw, str) or not raw.strip():
        return None
    try:
        mask = decode_mask(raw)
    except Exception:
        return None

    contours, _ = cv2.findContours(mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    if not contours:
        return None
    contour = max(contours, key=cv2.contourArea)
    if cv2.contourArea(contour) < 32:
        return None
    perimeter = cv2.arcLength(contour, True)
    epsilon = max(1.0, perimeter * 0.004)
    approx = cv2.approxPolyDP(contour, epsilon, True)
    points = approx.reshape(-1, 2).astype(np.float32)
    if points.shape[0] < 4:
        rect = cv2.boxPoints(cv2.minAreaRect(contour)).astype(np.float32)
        return rect
    return points


def decode_mask(value: str) -> np.ndarray:
    payload = value.split(",", 1)[1] if value.lstrip().startswith("data:") and "," in value else value
    raw = base64.b64decode(payload)
    image = Image.open(BytesIO(raw))
    if image.mode == "RGBA":
        gray = np.array(image.getchannel("A"))
        if int(gray.max()) == 0:
            gray = np.array(image.convert("L"))
    else:
        gray = np.array(image.convert("L"))
    _, mask = cv2.threshold(gray.astype(np.uint8), 0, 255, cv2.THRESH_BINARY | cv2.THRESH_OTSU)
    if np.count_nonzero(mask) > mask.size * 0.96:
        _, mask = cv2.threshold(gray.astype(np.uint8), 127, 255, cv2.THRESH_BINARY)
    return mask.astype(np.uint8)


def encode_jpeg(image: np.ndarray) -> str:
    buffer = BytesIO()
    Image.fromarray(np.clip(image, 0, 255).astype(np.uint8), mode="RGB").save(
        buffer,
        format="JPEG",
        quality=94,
        optimize=True,
    )
    return base64.b64encode(buffer.getvalue()).decode("ascii")
