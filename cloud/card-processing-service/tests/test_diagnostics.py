from __future__ import annotations

import base64
import json
from io import BytesIO

import numpy as np
from PIL import Image

from app.main import safe_path_component, write_diagnostic_bundle
from app.models import CloudProcessRequest, CloudQualityPolicy, CloudSideRequest
from app.pipeline import process_capture


def encode_jpeg(image: np.ndarray) -> str:
    buffer = BytesIO()
    Image.fromarray(image).save(buffer, format="JPEG", quality=95)
    return base64.b64encode(buffer.getvalue()).decode("ascii")


def test_write_diagnostic_bundle_persists_frames_outputs_and_report(tmp_path) -> None:
    image = np.full((780, 960, 3), 210, dtype=np.uint8)
    image[160:620, 315:645] = np.array([80, 120, 200], dtype=np.uint8)
    request = CloudProcessRequest(
        version=1,
        captureID="user scan/001",
        captureMode="frontOnly",
        holderType="raw",
        front=CloudSideRequest(
            side="FRONT",
            framesJPEGBase64=[encode_jpeg(image)],
            qualityReport={},
        ),
        back=None,
        policy=CloudQualityPolicy(),
    )
    response = process_capture(request)

    bundle_dir = write_diagnostic_bundle(tmp_path, request, response)

    assert bundle_dir.name == "user-scan-001"
    assert (bundle_dir / "front/frames/frame_00.jpg").is_file()
    assert (bundle_dir / "front/rectified.jpg").is_file()
    assert (bundle_dir / "front/cutout.png").is_file()
    assert (bundle_dir / "front/cutout_checkerboard.png").is_file()
    assert (bundle_dir / "front/overlay.jpg").is_file()

    payload = json.loads((bundle_dir / "response.json").read_text())
    assert payload["front"]["report"]["textureHeight"] == 2100
    assert payload["front"]["report"]["candidateSource"]


def test_safe_path_component_blocks_path_traversal() -> None:
    assert safe_path_component("../a weird/id") == "a-weird-id"
