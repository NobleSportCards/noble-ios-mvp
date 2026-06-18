from __future__ import annotations

import base64
import json
import os
import re
from io import BytesIO
from pathlib import Path

from fastapi import FastAPI, Header, HTTPException
from PIL import Image, ImageDraw

from .models import CloudProcessedSide, CloudProcessRequest, CloudProcessResponse, CloudSideRequest
from .pipeline import process_capture


app = FastAPI(title="Noble Card Processing Service", version="0.1.0")


@app.get("/healthz")
def healthz() -> dict[str, str]:
    return {"status": "ok"}


@app.post("/v1/card-processing/process", response_model=CloudProcessResponse)
def process_card(
    request: CloudProcessRequest,
    authorization: str | None = Header(default=None),
) -> CloudProcessResponse:
    expected_key = os.getenv("NOBLE_CLOUD_PROCESSING_API_KEY", "").strip()
    if expected_key:
        expected = f"Bearer {expected_key}"
        if authorization != expected:
            raise HTTPException(status_code=401, detail="invalid API key")
    response = process_capture(request)
    maybe_write_diagnostic_bundle(request, response)
    return response


def maybe_write_diagnostic_bundle(
    request: CloudProcessRequest,
    response: CloudProcessResponse,
) -> None:
    output_dir = os.getenv("NOBLE_CLOUD_DIAGNOSTIC_DIR", "").strip()
    if not output_dir:
        return
    try:
        write_diagnostic_bundle(Path(output_dir), request, response)
    except Exception:
        # Diagnostics are best-effort and must never turn a valid scan into a
        # transport failure. The response quality report remains authoritative.
        return


def write_diagnostic_bundle(
    root: Path,
    request: CloudProcessRequest,
    response: CloudProcessResponse,
) -> Path:
    capture_id = safe_path_component(request.captureID or "capture")
    capture_dir = root / capture_id
    capture_dir.mkdir(parents=True, exist_ok=True)

    (capture_dir / "response.json").write_text(
        json.dumps(response.model_dump(mode="json"), indent=2, sort_keys=True),
        encoding="utf-8",
    )
    write_side_bundle(capture_dir / "front", request.front, response.front)
    if request.back is not None and response.back is not None:
        write_side_bundle(capture_dir / "back", request.back, response.back)
    return capture_dir


def write_side_bundle(
    side_dir: Path,
    request_side: CloudSideRequest,
    response_side: CloudProcessedSide,
) -> None:
    frames_dir = side_dir / "frames"
    frames_dir.mkdir(parents=True, exist_ok=True)
    for index, frame in enumerate(request_side.framesJPEGBase64):
        write_base64(frames_dir / f"frame_{index:02d}.jpg", frame)
    if response_side.originalJPEGBase64:
        write_base64(side_dir / "original.jpg", response_side.originalJPEGBase64)
    write_base64(side_dir / "rectified.jpg", response_side.rectifiedJPEGBase64)
    if response_side.cutoutPNGBase64:
        write_base64(side_dir / "cutout.png", response_side.cutoutPNGBase64)
        write_checkerboard_png(side_dir / "cutout_checkerboard.png", response_side.cutoutPNGBase64)
    if response_side.originalJPEGBase64:
        write_overlay_jpeg(side_dir / "overlay.jpg", response_side.originalJPEGBase64, response_side.report)


def safe_path_component(value: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9_.-]+", "-", value).strip(".-")
    return cleaned[:80] or "capture"


def write_base64(path: Path, value: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = value.split(",", 1)[1] if value.lstrip().startswith("data:") and "," in value else value
    path.write_bytes(base64.b64decode(payload))


def decode_base64_image(value: str) -> Image.Image:
    payload = value.split(",", 1)[1] if value.lstrip().startswith("data:") and "," in value else value
    return Image.open(BytesIO(base64.b64decode(payload)))


def write_checkerboard_png(path: Path, cutout_base64: str) -> None:
    cutout = decode_base64_image(cutout_base64).convert("RGBA")
    board = checkerboard(cutout.size)
    board.alpha_composite(cutout)
    path.parent.mkdir(parents=True, exist_ok=True)
    board.save(path, format="PNG")


def checkerboard(size: tuple[int, int], tile: int = 32) -> Image.Image:
    width, height = size
    image = Image.new("RGBA", size, (255, 255, 255, 255))
    draw = ImageDraw.Draw(image)
    for y in range(0, height, tile):
        for x in range(0, width, tile):
            color = (215, 215, 215, 255) if ((x // tile) + (y // tile)) % 2 else (248, 248, 248, 255)
            draw.rectangle((x, y, min(width, x + tile), min(height, y + tile)), fill=color)
    return image


def write_overlay_jpeg(path: Path, original_base64: str, report: object) -> None:
    image = decode_base64_image(original_base64).convert("RGB")
    draw = ImageDraw.Draw(image, "RGBA")
    draw_report_boundary(draw, report)
    label = "\n".join(
        [
            f"source: {getattr(report, 'candidateSource', 'unknown')}",
            f"state: {'retake' if getattr(report, 'retakeReason', None) else 'rescue' if getattr(report, 'manualRescueRequired', False) else 'accepted'}",
            f"score: {getattr(report, 'candidateScore', 0):.3f}",
            f"rgb: {getattr(report, 'rgbContaminationScore', 0):.3f}",
            f"opaqueBg: {getattr(report, 'opaqueBackgroundPixelCount', 0)}",
        ]
    )
    margin = max(18, min(image.size) // 80)
    bbox = draw.multiline_textbbox((margin, margin), label, spacing=4)
    draw.rounded_rectangle(
        (bbox[0] - 10, bbox[1] - 8, bbox[2] + 10, bbox[3] + 8),
        radius=10,
        fill=(0, 0, 0, 170),
    )
    draw.multiline_text((margin, margin), label, fill=(255, 255, 255, 255), spacing=4)
    path.parent.mkdir(parents=True, exist_ok=True)
    image.save(path, format="JPEG", quality=92, optimize=True)


def draw_report_boundary(draw: ImageDraw.ImageDraw, report: object) -> None:
    corners = getattr(report, "boundaryCorners", None)
    if not isinstance(corners, list) or len(corners) < 4:
        return
    points: list[tuple[float, float]] = []
    for point in corners[:4]:
        if (
            isinstance(point, list)
            and len(point) >= 2
            and isinstance(point[0], (int, float))
            and isinstance(point[1], (int, float))
        ):
            points.append((float(point[0]), float(point[1])))
    if len(points) == 4:
        draw.line(points + [points[0]], fill=(35, 255, 135, 230), width=10, joint="curve")
        radius = 16
        for index, (x, y) in enumerate(points):
            draw.ellipse((x - radius, y - radius, x + radius, y + radius), fill=(35, 255, 135, 220))
            draw.text((x + radius + 4, y - radius - 4), str(index), fill=(0, 0, 0, 255))
