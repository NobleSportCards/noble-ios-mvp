from __future__ import annotations

import base64
import math
import os
from dataclasses import dataclass
from io import BytesIO

import cv2
import numpy as np
from PIL import Image, ImageDraw, ImageOps

from .models import (
    CloudProcessedSide,
    CloudProcessRequest,
    CloudProcessResponse,
    CloudQualityPolicy,
    CloudSideRequest,
    ProcessingQualityReport,
)
from .segmentation_provider import SegmentationProvider, SegmentationResult


SERVICE_SOURCE = "noble-cloud-card-processing/opencv-outer-boundary"
BACKGROUND_MATTE_DISTANCE = 40.0
BACKGROUND_CONTAMINATION_DISTANCE = 64.0
MAX_BACKGROUND_SLIVER_DEPTH_FRACTION = 0.035
MAX_BACKGROUND_SLIVER_AREA_FRACTION = 0.045


@dataclass(frozen=True)
class BoundaryCandidate:
    corners: np.ndarray
    contour: np.ndarray
    score: float
    area_ratio: float
    min_inset_fraction: float
    aspect_error: float
    source: str
    perimeter_support: float = 0.0
    outside_in_expansion_px: float = 0.0


@dataclass(frozen=True)
class FrameAnalysis:
    index: int
    image: np.ndarray
    sharpness: float
    candidate: BoundaryCandidate | None


def process_capture(request: CloudProcessRequest) -> CloudProcessResponse:
    front = process_side(request.front, request.policy)
    back = process_side(request.back, request.policy) if request.back else None
    return CloudProcessResponse(
        source=SERVICE_SOURCE,
        front=front,
        back=back,
        diagnostic={
            "provider": "opencv",
            "refiner": "outer-boundary-contour",
            "badCaptureSemantics": "HTTP 200 with retakeReason",
        },
    )


def process_side(side: CloudSideRequest, policy: CloudQualityPolicy) -> CloudProcessedSide:
    frames = [decode_image(data) for data in side.framesJPEGBase64[:5]]
    analyses = [analyze_frame(i, image, policy) for i, image in enumerate(frames)]
    best = max(analyses, key=lambda item: frame_score(item))
    output_width = int(round(policy.outputHeight * policy.canonicalAspect))
    output_height = int(policy.outputHeight)

    manual_index = max(0, min(int(side.selectedFrameIndex), len(frames) - 1))
    manual_candidate = candidate_from_quad_hint(
        side.manualQuadHint,
        frames[manual_index].shape[:2],
        policy,
    )
    if manual_candidate is not None:
        manual_selected = FrameAnalysis(
            index=manual_index,
            image=frames[manual_index],
            sharpness=laplacian_sharpness(frames[manual_index]),
            candidate=manual_candidate,
        )
        return render_candidate_side(side.side, manual_selected, policy, output_width, output_height)

    if best.candidate is None:
        segmented = try_render_segmentation_side(
            side.side,
            best,
            policy,
            output_width,
            output_height,
        )
        if segmented is not None:
            return segmented

        rectified = fallback_resize(best.image, output_width, output_height)
        cutout = make_rounded_cutout(rectified, policy)
        report = make_report(
            policy=policy,
            selected=best,
            rectified=rectified,
            cutout_rgba=cutout,
            retake_reason="noOuterBoundary",
            fallback_reason="noOuterBoundary",
        )
        return CloudProcessedSide(
            side=side.side,
            originalJPEGBase64=encode_jpeg(best.image),
            rectifiedJPEGBase64=encode_jpeg(rectified),
            cutoutPNGBase64=encode_png(cutout),
            report=report,
        )

    primary = enforce_segmentation_launch_gate(render_candidate_side(side.side, best, policy, output_width, output_height))
    refined = maybe_render_segmentation_refinement(side.side, best, policy, output_width, output_height, primary)
    return refined or primary


def render_candidate_side(
    side_name: str,
    selected: FrameAnalysis,
    policy: CloudQualityPolicy,
    output_width: int,
    output_height: int,
) -> CloudProcessedSide:
    assert selected.candidate is not None
    warp_corners, edge_guard_pixels = edge_preserving_warp_corners(selected.candidate, selected.image.shape[:2])
    rectified, matrix = warp_outer_card(selected.image, warp_corners, output_width, output_height)
    if edge_guard_pixels > 0:
        rectified = seal_texture_edges(rectified, edge_guard_pixels)
    cutout = make_cutout(
        rectified,
        policy,
        selected.candidate,
        matrix,
        selected.image.shape[:2],
        source_image=selected.image,
        use_contour_alpha=edge_guard_pixels == 0 and "MinAreaOuter" not in selected.candidate.source,
    )
    cutout = normalize_cutout_canvas(cutout, output_width, output_height)
    rectified = cutout[:, :, :3]
    retake_reason = retake_reason_for(selected, policy)
    report = make_report(
        policy=policy,
        selected=selected,
        rectified=rectified,
        cutout_rgba=cutout,
        retake_reason=retake_reason,
        fallback_reason=None,
    )
    return CloudProcessedSide(
        side=side_name,
        originalJPEGBase64=encode_jpeg(selected.image),
        rectifiedJPEGBase64=encode_jpeg(rectified),
        cutoutPNGBase64=encode_png(cutout),
        report=report,
    )


def maybe_render_segmentation_refinement(
    side_name: str,
    selected: FrameAnalysis,
    policy: CloudQualityPolicy,
    output_width: int,
    output_height: int,
    primary: CloudProcessedSide,
) -> CloudProcessedSide | None:
    if not should_try_segmentation(primary.report):
        return None
    refined = try_render_segmentation_side(side_name, selected, policy, output_width, output_height)
    if refined is None:
        return None
    return refined if should_replace_with_segmentation(primary.report, refined.report, policy) else None


def try_render_segmentation_side(
    side_name: str,
    selected: FrameAnalysis,
    policy: CloudQualityPolicy,
    output_width: int,
    output_height: int,
) -> CloudProcessedSide | None:
    provider = SegmentationProvider.configured()
    if provider is None:
        return None
    try:
        result = provider.segment_card(
            selected.image,
            side_name,
            selected.candidate.corners if selected.candidate is not None else None,
        )
    except Exception:
        return None
    if result is None:
        return None
    candidate = candidate_from_segmentation_result(
        result,
        selected.image.shape[:2],
        policy,
        initial_candidate=selected.candidate,
    )
    if candidate is None:
        return None
    return render_candidate_side(
        side_name,
        FrameAnalysis(
            index=selected.index,
            image=selected.image,
            sharpness=selected.sharpness,
            candidate=candidate,
        ),
        policy,
        output_width,
        output_height,
    )


def enforce_segmentation_launch_gate(side: CloudProcessedSide) -> CloudProcessedSide:
    if not require_segmentation_for_auto_accept():
        return side
    report = side.report
    if report.retakeReason is not None or report.manualRescueRequired:
        return side
    if is_external_segmentation_source(report.candidateSource):
        return side
    report.manualRescueRequired = True
    report.fallbackReason = "segmentationProviderRequiredForAutoAccept"
    return side


def require_segmentation_for_auto_accept() -> bool:
    value = os.getenv("NOBLE_REQUIRE_SEGMENTATION_FOR_AUTO_ACCEPT", "").strip().lower()
    return value in {"1", "true", "yes", "on"}


def is_external_segmentation_source(source: str) -> bool:
    return source.startswith("cloud/") and not source.startswith(
        (
            "cloud/opencv",
            "cloud/manual",
            "cloud/noOuterBoundary",
        )
    )


def should_try_segmentation(report: ProcessingQualityReport) -> bool:
    return (
        report.manualRescueRequired
        or report.retakeReason in {"noOuterBoundary", "lowOuterBoundaryConfidence", "badAspect"}
        or report.rgbContaminationScore > 0.015
        or report.edgeCompletenessScore < 0.985
    )


def should_replace_with_segmentation(
    primary: ProcessingQualityReport,
    refined: ProcessingQualityReport,
    policy: CloudQualityPolicy,
) -> bool:
    """Accept cloud segmentation only when it improves quality safely."""

    if refined.usedCropFallback:
        return False
    if refined.retakeReason is not None and primary.retakeReason is None:
        return False

    aspect_tolerance = 0.018
    if abs(refined.alphaBBoxAspect - policy.canonicalAspect) > aspect_tolerance:
        return False

    if primary.retakeReason is None:
        if refined.borderLossPx > primary.borderLossPx + 1.5:
            return False
        if (
            refined.edgeCompletenessScore < primary.edgeCompletenessScore - 0.025
            and primary.edgeCompletenessScore >= 0.96
        ):
            return False
        if (
            refined.opaqueBackgroundPixelCount > primary.opaqueBackgroundPixelCount + 800
            and refined.rgbContaminationScore > primary.rgbContaminationScore + 0.008
        ):
            return False

    primary_penalty = quality_penalty(primary, policy)
    refined_penalty = quality_penalty(refined, policy)
    if primary.retakeReason is not None:
        return refined.retakeReason is None and refined_penalty < primary_penalty
    if primary.manualRescueRequired:
        if not refined.manualRescueRequired and refined.retakeReason is None:
            return True
        return refined_penalty <= primary_penalty - 1.0
    return refined_penalty <= primary_penalty - 2.0


def quality_penalty(report: ProcessingQualityReport, policy: CloudQualityPolicy) -> float:
    penalty = 0.0
    if report.retakeReason is not None:
        penalty += 100.0
    if report.manualRescueRequired:
        penalty += 20.0
    if report.usedCropFallback:
        penalty += 60.0
    penalty += report.rgbContaminationScore * 100.0
    penalty += min(24.0, report.opaqueBackgroundPixelCount / 120.0)
    penalty += max(0.0, 0.99 - report.edgeCompletenessScore) * 80.0
    penalty += max(0.0, 0.82 - report.candidateScore) * 28.0
    penalty += abs(report.alphaBBoxAspect - policy.canonicalAspect) * 90.0
    penalty += report.borderLossPx * 0.5
    penalty += report.transparentBorderErrorPx * 0.25
    return penalty


def analyze_frame(index: int, image: np.ndarray, policy: CloudQualityPolicy) -> FrameAnalysis:
    sharpness = laplacian_sharpness(image)
    candidate = detect_outer_boundary(image, policy)
    return FrameAnalysis(index=index, image=image, sharpness=sharpness, candidate=candidate)


def frame_score(analysis: FrameAnalysis) -> float:
    boundary_score = analysis.candidate.score if analysis.candidate else -1.0
    sharpness_score = min(1.0, analysis.sharpness / 0.0025)
    return boundary_score * 0.78 + sharpness_score * 0.22


def detect_outer_boundary(image: np.ndarray, policy: CloudQualityPolicy) -> BoundaryCandidate | None:
    height, width = image.shape[:2]
    scale = min(1.0, 1600.0 / max(height, width))
    work = cv2.resize(image, None, fx=scale, fy=scale, interpolation=cv2.INTER_AREA) if scale < 1 else image
    gray = cv2.cvtColor(work, cv2.COLOR_RGB2GRAY)
    gray = cv2.bilateralFilter(gray, 7, 60, 60)

    raw_candidates: list[BoundaryCandidate] = []
    for lower, upper in ((18, 54), (28, 86), (44, 132), (70, 180), (90, 200), (100, 220)):
        edges = cv2.Canny(gray, lower, upper)
        kernel = cv2.getStructuringElement(cv2.MORPH_RECT, (7, 7))
        edges = cv2.morphologyEx(edges, cv2.MORPH_CLOSE, kernel, iterations=2)
        edges = cv2.dilate(edges, kernel, iterations=1)
        contours, _ = cv2.findContours(edges, cv2.RETR_LIST, cv2.CHAIN_APPROX_SIMPLE)
        for contour in contours:
            candidate = candidate_from_contour(contour, width, height, scale, policy)
            if candidate is not None:
                raw_candidates.append(candidate)

    if not raw_candidates:
        return None
    raw_candidates.sort(key=lambda candidate: candidate.score, reverse=True)
    candidates = [
        refine_candidate_outside_in(image, candidate, policy)
        for candidate in raw_candidates[:18]
    ]
    candidates.sort(key=lambda candidate: candidate.score, reverse=True)
    return candidates[0]


def candidate_from_contour(
    contour: np.ndarray,
    image_width: int,
    image_height: int,
    scale: float,
    policy: CloudQualityPolicy,
) -> BoundaryCandidate | None:
    area = cv2.contourArea(contour) / (scale * scale)
    image_area = float(image_width * image_height)
    area_ratio = area / image_area
    if area_ratio < 0.055 or area_ratio > 0.92:
        return None

    perimeter = cv2.arcLength(contour, True)
    approx = cv2.approxPolyDP(contour, 0.025 * perimeter, True)
    if len(approx) == 4 and cv2.isContourConvex(approx):
        points = approx.reshape(4, 2).astype(np.float32) / scale
        source = "cloud/opencvContourQuad"
    else:
        rect = cv2.minAreaRect(contour)
        points = cv2.boxPoints(rect).astype(np.float32) / scale
        source = "cloud/opencvMinAreaOuter"

    points = orient_card_points(order_points(points))
    if not is_reasonable_quad(points, image_width, image_height):
        return None

    top = distance(points[0], points[1])
    right = distance(points[1], points[2])
    short_side = max(1.0, min(top, right))
    long_side = max(top, right)
    physical_aspect = short_side / long_side
    aspect_error = abs(physical_aspect - policy.canonicalAspect)
    if aspect_error > 0.16:
        return None

    min_inset = min(
        float(points[:, 0].min()),
        float(points[:, 1].min()),
        float(image_width - points[:, 0].max()),
        float(image_height - points[:, 1].max()),
    )
    min_inset_fraction = min_inset / float(min(image_width, image_height))
    if min_inset_fraction < 0.001:
        return None
    touch_penalty = 0.38 if min_inset_fraction < 0.012 else 0.0

    score = score_candidate_geometry(area_ratio, aspect_error, min_inset_fraction) - touch_penalty
    if area_ratio < 0.16:
        score -= 0.18

    return BoundaryCandidate(
        corners=points,
        contour=contour.reshape(-1, 2).astype(np.float32) / scale,
        score=max(0.0, min(1.0, score)),
        area_ratio=area_ratio,
        min_inset_fraction=min_inset_fraction,
        aspect_error=aspect_error,
        source=source,
    )


def candidate_from_segmentation_result(
    result: SegmentationResult,
    image_shape: tuple[int, int],
    policy: CloudQualityPolicy,
    initial_candidate: BoundaryCandidate | None = None,
) -> BoundaryCandidate | None:
    image_height, image_width = image_shape
    polygon = result.polygon.astype(np.float32)
    if polygon.shape[0] < 4:
        return None
    polygon[:, 0] = np.clip(polygon[:, 0], 0, image_width - 1)
    polygon[:, 1] = np.clip(polygon[:, 1], 0, image_height - 1)

    area = abs(cv2.contourArea(polygon))
    area_ratio = area / float(image_width * image_height)
    if area_ratio < 0.055 or area_ratio > 0.92:
        return None

    perimeter = cv2.arcLength(polygon.reshape(-1, 1, 2), True)
    approx = cv2.approxPolyDP(polygon.reshape(-1, 1, 2), 0.018 * perimeter, True)
    if len(approx) == 4 and cv2.isContourConvex(approx):
        points = approx.reshape(4, 2).astype(np.float32)
    else:
        rect = cv2.minAreaRect(polygon)
        points = cv2.boxPoints(rect).astype(np.float32)

    points = orient_card_points(order_points(points))
    if not is_reasonable_quad(points, image_width, image_height):
        return None

    top = distance(points[0], points[1])
    right = distance(points[1], points[2])
    physical_aspect = min(top, right) / max(top, right)
    aspect_error = abs(physical_aspect - policy.canonicalAspect)
    if aspect_error > 0.16:
        return None

    min_inset = min(
        float(points[:, 0].min()),
        float(points[:, 1].min()),
        float(image_width - points[:, 0].max()),
        float(image_height - points[:, 1].max()),
    )
    min_inset_fraction = min_inset / float(min(image_width, image_height))
    if min_inset_fraction < 0.001:
        return None
    if initial_candidate is not None and is_probably_inner_segmentation(
        area_ratio,
        min_inset_fraction,
        initial_candidate,
    ):
        return None

    geometry_score = score_candidate_geometry(area_ratio, aspect_error, min_inset_fraction)
    confidence = max(0.0, min(1.0, result.confidence))
    score = max(0.0, min(1.0, geometry_score * 0.45 + confidence * 0.55))
    return BoundaryCandidate(
        corners=points,
        contour=polygon,
        score=score,
        area_ratio=area_ratio,
        min_inset_fraction=min_inset_fraction,
        aspect_error=aspect_error,
        source=f"cloud/{result.source}",
        perimeter_support=confidence,
        outside_in_expansion_px=0.0,
    )


def is_probably_inner_segmentation(
    area_ratio: float,
    min_inset_fraction: float,
    initial_candidate: BoundaryCandidate,
) -> bool:
    if initial_candidate.area_ratio < 0.10:
        return False
    much_smaller = area_ratio < initial_candidate.area_ratio * 0.72
    much_more_inset = min_inset_fraction > initial_candidate.min_inset_fraction + 0.045
    if much_smaller and much_more_inset:
        return True

    # High-confidence promptable masks can lock onto the printed face or art
    # window. That may be only modestly smaller than a weak OpenCV quad, but it
    # is still a product failure because it removes the physical border.
    smaller = area_ratio < initial_candidate.area_ratio * 0.92
    more_inset = min_inset_fraction > initial_candidate.min_inset_fraction + 0.018
    if smaller and more_inset and initial_candidate.score >= 0.62:
        return True

    # If every plausible boundary has moved deeper into the photo while gaining
    # only modest area, the mask is usually following a printed interior edge.
    significantly_more_inset = min_inset_fraction > initial_candidate.min_inset_fraction + 0.030
    not_enough_outer_gain = area_ratio < initial_candidate.area_ratio * 1.28
    return significantly_more_inset and not_enough_outer_gain and initial_candidate.score >= 0.62


def candidate_from_quad_hint(
    hint: dict[str, object] | None,
    image_shape: tuple[int, int],
    policy: CloudQualityPolicy,
) -> BoundaryCandidate | None:
    if not hint:
        return None
    image_height, image_width = image_shape
    points = points_from_quad_hint(hint)
    if points is None:
        return None

    if float(np.nanmax(points)) <= 1.5:
        points[:, 0] *= image_width
        points[:, 1] *= image_height

    points[:, 0] = np.clip(points[:, 0], 0, image_width - 1)
    points[:, 1] = np.clip(points[:, 1], 0, image_height - 1)
    points = orient_card_points(order_points(points.astype(np.float32)))
    if not is_reasonable_quad(points, image_width, image_height):
        return None

    top = distance(points[0], points[1])
    right = distance(points[1], points[2])
    physical_aspect = min(top, right) / max(top, right)
    aspect_error = abs(physical_aspect - policy.canonicalAspect)
    if aspect_error > 0.18:
        return None

    area = abs(cv2.contourArea(points.astype(np.float32)))
    area_ratio = area / float(image_width * image_height)
    min_inset = min(
        float(points[:, 0].min()),
        float(points[:, 1].min()),
        float(image_width - points[:, 0].max()),
        float(image_height - points[:, 1].max()),
    )
    min_inset_fraction = min_inset / float(min(image_width, image_height))
    if min_inset_fraction < 0.001 or area_ratio < 0.055 or area_ratio > 0.92:
        return None

    score = score_candidate_geometry(area_ratio, aspect_error, min_inset_fraction)
    return BoundaryCandidate(
        corners=points,
        contour=points.reshape(-1, 2).astype(np.float32),
        score=max(0.72, min(0.98, score + 0.08)),
        area_ratio=area_ratio,
        min_inset_fraction=min_inset_fraction,
        aspect_error=aspect_error,
        source="cloud/manualOuterCard",
        perimeter_support=1.0,
        outside_in_expansion_px=0.0,
    )


def points_from_quad_hint(hint: dict[str, object]) -> np.ndarray | None:
    named = ["topLeft", "topRight", "bottomRight", "bottomLeft"]
    if all(key in hint for key in named):
        parsed = [point_from_value(hint[key]) for key in named]
        if all(point is not None for point in parsed):
            return np.array(parsed, dtype=np.float32)

    for key in ("corners", "points", "polygon"):
        value = hint.get(key)
        if isinstance(value, list) and len(value) >= 4:
            parsed = [point_from_value(item) for item in value[:4]]
            if all(point is not None for point in parsed):
                return np.array(parsed, dtype=np.float32)
    return None


def point_from_value(value: object) -> list[float] | None:
    if isinstance(value, dict):
        x = value.get("x")
        y = value.get("y")
        if isinstance(x, (int, float)) and isinstance(y, (int, float)):
            return [float(x), float(y)]
    if isinstance(value, (list, tuple)) and len(value) >= 2:
        x, y = value[0], value[1]
        if isinstance(x, (int, float)) and isinstance(y, (int, float)):
            return [float(x), float(y)]
    return None


def score_candidate_geometry(area_ratio: float, aspect_error: float, min_inset_fraction: float) -> float:
    # Large plausible contours beat internal art/text boxes. The cap keeps a
    # near-full holder/slab from winning purely by size.
    outer_size_score = min(1.0, area_ratio / 0.34)
    aspect_score = max(0.0, 1.0 - aspect_error * 5.2)
    inset_score = max(0.0, min(1.0, min_inset_fraction / 0.035))
    return max(0.0, min(1.0, 0.52 * outer_size_score + 0.36 * aspect_score + 0.12 * inset_score))


def refine_candidate_outside_in(
    image: np.ndarray,
    candidate: BoundaryCandidate,
    policy: CloudQualityPolicy,
) -> BoundaryCandidate:
    corners = candidate.corners.astype(np.float32)
    height, width = image.shape[:2]
    short_side = min(distance(corners[0], corners[1]), distance(corners[1], corners[2]))
    if short_side < 80:
        return candidate

    gray = cv2.cvtColor(image, cv2.COLOR_RGB2GRAY).astype(np.float32)
    gray = cv2.GaussianBlur(gray, (5, 5), 0)
    grad_x = cv2.Sobel(gray, cv2.CV_32F, 1, 0, ksize=3)
    grad_y = cv2.Sobel(gray, cv2.CV_32F, 0, 1, ksize=3)

    max_outward = min(short_side * 0.13, safe_outward_search_distance(corners, (height, width)))
    if max_outward < 8:
        return candidate

    center = corners.mean(axis=0)
    offsets: list[float] = []
    supports: list[float] = []
    for index in range(4):
        start = corners[index]
        end = corners[(index + 1) % 4]
        offset, support = outside_in_edge_offset(
            start,
            end,
            center,
            grad_x,
            grad_y,
            max_outward,
        )
        offsets.append(offset)
        supports.append(support)

    if max(offsets) < 2:
        return BoundaryCandidate(
            corners=candidate.corners,
            contour=candidate.contour,
            score=candidate.score,
            area_ratio=candidate.area_ratio,
            min_inset_fraction=candidate.min_inset_fraction,
            aspect_error=candidate.aspect_error,
            source=candidate.source,
            perimeter_support=float(np.mean(supports)) if supports else 0.0,
            outside_in_expansion_px=0.0,
        )

    refined = corners_from_translated_sides(corners, offsets)
    if refined is None or not is_reasonable_quad(refined, width, height):
        return candidate

    top = distance(refined[0], refined[1])
    right = distance(refined[1], refined[2])
    physical_aspect = min(top, right) / max(top, right)
    aspect_error = abs(physical_aspect - policy.canonicalAspect)
    if aspect_error > 0.16:
        return candidate

    area = abs(cv2.contourArea(refined.astype(np.float32)))
    area_ratio = area / float(width * height)
    min_inset = min(
        float(refined[:, 0].min()),
        float(refined[:, 1].min()),
        float(width - refined[:, 0].max()),
        float(height - refined[:, 1].max()),
    )
    min_inset_fraction = min_inset / float(min(width, height))
    if min_inset_fraction < 0.001:
        return candidate

    support = float(np.mean(supports)) if supports else 0.0
    expansion = float(max(offsets))
    refined_score = score_candidate_geometry(area_ratio, aspect_error, min_inset_fraction)
    if expansion > short_side * 0.075 or area_ratio > candidate.area_ratio * 1.45:
        return BoundaryCandidate(
            corners=candidate.corners,
            contour=candidate.contour,
            score=candidate.score,
            area_ratio=candidate.area_ratio,
            min_inset_fraction=candidate.min_inset_fraction,
            aspect_error=candidate.aspect_error,
            source=candidate.source,
            perimeter_support=support,
            outside_in_expansion_px=0.0,
        )
    refined_score += min(0.10, support * 0.12)
    if area_ratio > candidate.area_ratio * 1.06:
        refined_score += 0.06
    if expansion > short_side * 0.03:
        refined_score += 0.04

    return BoundaryCandidate(
        corners=refined.astype(np.float32),
        contour=refined.reshape(-1, 2).astype(np.float32),
        score=max(candidate.score, min(1.0, refined_score)),
        area_ratio=area_ratio,
        min_inset_fraction=min_inset_fraction,
        aspect_error=aspect_error,
        source=f"{candidate.source}+outsideIn",
        perimeter_support=support,
        outside_in_expansion_px=expansion,
    )


def safe_outward_search_distance(corners: np.ndarray, source_shape: tuple[int, int]) -> float:
    height, width = source_shape
    center = corners.mean(axis=0)
    distances: list[float] = []
    for index in range(4):
        start = corners[index]
        end = corners[(index + 1) % 4]
        normal = outward_normal(start, end, center)
        midpoint = (start + end) * 0.5
        if normal[0] > 0:
            distances.append((width - 2 - midpoint[0]) / max(normal[0], 1e-6))
        elif normal[0] < 0:
            distances.append((1 - midpoint[0]) / min(normal[0], -1e-6))
        if normal[1] > 0:
            distances.append((height - 2 - midpoint[1]) / max(normal[1], 1e-6))
        elif normal[1] < 0:
            distances.append((1 - midpoint[1]) / min(normal[1], -1e-6))
    positive = [value for value in distances if value > 0]
    return max(0.0, min(positive) if positive else 0.0)


def outside_in_edge_offset(
    start: np.ndarray,
    end: np.ndarray,
    center: np.ndarray,
    grad_x: np.ndarray,
    grad_y: np.ndarray,
    max_outward: float,
) -> tuple[float, float]:
    normal = outward_normal(start, end, center)
    samples = np.linspace(0.12, 0.88, 96, dtype=np.float32)
    offsets = np.linspace(0, max_outward, 34, dtype=np.float32)
    profile: list[tuple[float, float, float, float]] = []
    for offset in offsets:
        values: list[float] = []
        for sample in samples:
            point = start * (1 - sample) + end * sample + normal * float(offset)
            x = int(round(float(point[0])))
            y = int(round(float(point[1])))
            if 1 <= x < grad_x.shape[1] - 1 and 1 <= y < grad_x.shape[0] - 1:
                values.append(abs(float(grad_x[y, x] * normal[0] + grad_y[y, x] * normal[1])))
        if not values:
            continue
        arr = np.array(values, dtype=np.float32)
        profile.append(
            (
                float(offset),
                float(np.median(arr)),
                float(np.percentile(arr, 75)),
                float(np.mean(arr > 50)),
            )
        )

    if len(profile) < 4:
        return 0.0, 0.0
    base_median = profile[0][1]
    base_p75 = profile[0][2]
    median_threshold = max(10.0, base_median * 1.45)
    p75_threshold = max(32.0, base_p75 * 1.40)
    edge_candidates: list[tuple[float, float, float]] = []
    for offset, median, p75, support in profile[2:]:
        if support >= 0.055 and (median >= median_threshold or p75 >= p75_threshold):
            confidence = min(1.0, support * 2.4 + min(0.4, p75 / 240.0))
            outward_score = float(offset / max(max_outward, 1.0))
            strength_score = p75 * (0.70 + support) + median * 0.28
            edge_candidates.append((strength_score + outward_score * 24.0, float(offset), confidence))
    if not edge_candidates:
        return 0.0, 0.0
    _, offset, confidence = max(edge_candidates, key=lambda item: item[0])
    return offset, confidence


def outward_normal(start: np.ndarray, end: np.ndarray, center: np.ndarray) -> np.ndarray:
    vector = end - start
    length = float(np.linalg.norm(vector))
    if length <= 1e-6:
        return np.array([0, 0], dtype=np.float32)
    tangent = vector / length
    normal = np.array([-tangent[1], tangent[0]], dtype=np.float32)
    midpoint = (start + end) * 0.5
    if float(np.dot((midpoint + normal) - center, normal)) < 0:
        normal = -normal
    return normal.astype(np.float32)


def corners_from_translated_sides(corners: np.ndarray, offsets: list[float]) -> np.ndarray | None:
    center = corners.mean(axis=0)
    lines: list[tuple[float, float, float]] = []
    for index, offset in enumerate(offsets):
        start = corners[index]
        end = corners[(index + 1) % 4]
        normal = outward_normal(start, end, center)
        shifted_start = start + normal * float(offset)
        shifted_end = end + normal * float(offset)
        line = line_from_points(shifted_start, shifted_end)
        if line is None:
            return None
        lines.append(line)

    refined: list[np.ndarray] = []
    for index in range(4):
        point = intersect_lines(lines[index - 1], lines[index])
        if point is None:
            return None
        refined.append(point)
    return np.array(refined, dtype=np.float32)


def line_from_points(start: np.ndarray, end: np.ndarray) -> tuple[float, float, float] | None:
    x1, y1 = float(start[0]), float(start[1])
    x2, y2 = float(end[0]), float(end[1])
    a = y1 - y2
    b = x2 - x1
    c = x1 * y2 - x2 * y1
    norm = math.hypot(a, b)
    if norm <= 1e-6:
        return None
    return (a / norm, b / norm, c / norm)


def intersect_lines(
    first: tuple[float, float, float],
    second: tuple[float, float, float],
) -> np.ndarray | None:
    a1, b1, c1 = first
    a2, b2, c2 = second
    det = a1 * b2 - a2 * b1
    if abs(det) <= 1e-6:
        return None
    x = (b1 * c2 - b2 * c1) / det
    y = (c1 * a2 - c2 * a1) / det
    return np.array([x, y], dtype=np.float32)


def is_reasonable_quad(points: np.ndarray, width: int, height: int) -> bool:
    if points.shape != (4, 2):
        return False
    if np.any(points[:, 0] < -4) or np.any(points[:, 1] < -4):
        return False
    if np.any(points[:, 0] > width + 4) or np.any(points[:, 1] > height + 4):
        return False
    area = abs(cv2.contourArea(points.astype(np.float32)))
    return area > width * height * 0.055


def order_points(points: np.ndarray) -> np.ndarray:
    rect = np.zeros((4, 2), dtype=np.float32)
    sums = points.sum(axis=1)
    diffs = np.diff(points, axis=1).reshape(-1)
    rect[0] = points[np.argmin(sums)]
    rect[2] = points[np.argmax(sums)]
    rect[1] = points[np.argmin(diffs)]
    rect[3] = points[np.argmax(diffs)]
    return rect


def orient_card_points(points: np.ndarray) -> np.ndarray:
    top = distance(points[0], points[1])
    right = distance(points[1], points[2])
    if top <= right:
        return points
    # The card is sideways in the image. Rotate the source mapping so the
    # target texture is portrait and the short physical edge maps to width.
    return np.array([points[1], points[2], points[3], points[0]], dtype=np.float32)


def edge_preserving_warp_corners(
    candidate: BoundaryCandidate,
    source_shape: tuple[int, int],
) -> tuple[np.ndarray, int]:
    return candidate.corners, 0


def seal_texture_edges(image: np.ndarray, pixels: int) -> np.ndarray:
    if pixels <= 0:
        return image
    sealed = image.copy()
    p = min(pixels, image.shape[0] // 12, image.shape[1] // 12)
    if p <= 0:
        return sealed
    sealed[:p, :] = sealed[p : p + 1, :]
    sealed[-p:, :] = sealed[-p - 1 : -p, :]
    sealed[:, :p] = sealed[:, p : p + 1]
    sealed[:, -p:] = sealed[:, -p - 1 : -p]
    return sealed


def warp_outer_card(
    image: np.ndarray,
    corners: np.ndarray,
    output_width: int,
    output_height: int,
) -> tuple[np.ndarray, np.ndarray]:
    destination = np.array(
        [[0, 0], [output_width - 1, 0], [output_width - 1, output_height - 1], [0, output_height - 1]],
        dtype=np.float32,
    )
    matrix = cv2.getPerspectiveTransform(corners.astype(np.float32), destination)
    rectified = cv2.warpPerspective(
        image,
        matrix,
        (output_width, output_height),
        flags=cv2.INTER_CUBIC,
        borderMode=cv2.BORDER_REPLICATE,
    )
    return rectified, matrix


def fallback_resize(image: np.ndarray, output_width: int, output_height: int) -> np.ndarray:
    height, width = image.shape[:2]
    target_aspect = output_width / output_height
    source_aspect = width / height
    if source_aspect > target_aspect:
        crop_width = int(height * target_aspect)
        x0 = max(0, (width - crop_width) // 2)
        image = image[:, x0 : x0 + crop_width]
    else:
        crop_height = int(width / target_aspect)
        y0 = max(0, (height - crop_height) // 2)
        image = image[y0 : y0 + crop_height, :]
    return cv2.resize(image, (output_width, output_height), interpolation=cv2.INTER_AREA)


def make_rounded_cutout(rectified: np.ndarray, policy: CloudQualityPolicy) -> np.ndarray:
    height, width = rectified.shape[:2]
    alpha = rounded_alpha(width, height)
    rgb = defringe_rgb(rectified.copy(), alpha)
    return np.dstack([rgb, alpha])


def make_cutout(
    rectified: np.ndarray,
    policy: CloudQualityPolicy,
    candidate: BoundaryCandidate,
    matrix: np.ndarray,
    source_shape: tuple[int, int],
    source_image: np.ndarray | None = None,
    use_contour_alpha: bool = True,
) -> np.ndarray:
    height, width = rectified.shape[:2]
    alpha = rounded_alpha(width, height)
    if use_contour_alpha:
        contour_alpha = contour_alpha_mask(candidate, matrix, source_shape, (width, height))
        if contour_alpha is not None:
            alpha = np.minimum(alpha, contour_alpha)
    if source_image is not None:
        alpha = remove_connected_background_sliver(rectified, alpha, source_image, candidate)
    rgb = defringe_rgb(rectified.copy(), alpha)
    return np.dstack([rgb, alpha])


def rounded_alpha(width: int, height: int) -> np.ndarray:
    radius = int(round(min(width, height) * 0.052))
    alpha_image = Image.new("L", (width, height), 0)
    draw = ImageDraw.Draw(alpha_image)
    draw.rounded_rectangle((0, 0, width - 1, height - 1), radius=radius, fill=255)
    return np.array(alpha_image, dtype=np.uint8)


def contour_alpha_mask(
    candidate: BoundaryCandidate,
    matrix: np.ndarray,
    source_shape: tuple[int, int],
    output_size: tuple[int, int],
) -> np.ndarray | None:
    if candidate.contour.size == 0:
        return None
    source_height, source_width = source_shape
    output_width, output_height = output_size
    source_mask = np.zeros((source_height, source_width), dtype=np.uint8)
    contour = np.round(candidate.contour).astype(np.int32)
    hull = cv2.convexHull(contour)
    cv2.fillPoly(source_mask, [hull], 255)
    warped = cv2.warpPerspective(
        source_mask,
        matrix,
        (output_width, output_height),
        flags=cv2.INTER_LINEAR,
        borderMode=cv2.BORDER_CONSTANT,
        borderValue=0,
    )
    kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (9, 9))
    warped = cv2.morphologyEx(warped, cv2.MORPH_CLOSE, kernel, iterations=2)
    warped = cv2.dilate(warped, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (5, 5)), iterations=1)
    _, warped = cv2.threshold(warped, 96, 255, cv2.THRESH_BINARY)
    fill_ratio = np.count_nonzero(warped) / float(output_width * output_height)
    if fill_ratio < 0.985:
        return None
    return warped.astype(np.uint8)


def remove_connected_background_sliver(
    rectified: np.ndarray,
    alpha: np.ndarray,
    source_image: np.ndarray,
    candidate: BoundaryCandidate,
) -> np.ndarray:
    background = sample_source_background(source_image, candidate)
    if background is None:
        return alpha

    rgb = rectified.astype(np.float32)
    diff = np.linalg.norm(rgb - background.reshape(1, 1, 3), axis=2)
    height, width = alpha.shape
    band = max(32, min(150, int(round(min(width, height) * 0.075))))
    perimeter_band = np.zeros_like(alpha, dtype=bool)
    perimeter_band[:band, :] = True
    perimeter_band[-band:, :] = True
    perimeter_band[:, :band] = True
    perimeter_band[:, -band:] = True
    background_like = (alpha > 0) & perimeter_band & (diff < BACKGROUND_MATTE_DISTANCE)
    if not np.any(background_like):
        return alpha

    count, labels = cv2.connectedComponents(background_like.astype(np.uint8), connectivity=8)
    if count <= 1:
        return alpha

    edge_labels = np.unique(
        np.concatenate(
            [
                labels[0, :],
                labels[-1, :],
                labels[:, 0],
                labels[:, -1],
            ]
        )
    )
    edge_labels = edge_labels[edge_labels > 0]
    if edge_labels.size == 0:
        return alpha

    max_depth = max(18, int(round(min(width, height) * MAX_BACKGROUND_SLIVER_DEPTH_FRACTION)))
    max_auto_area = int(round(height * width * MAX_BACKGROUND_SLIVER_AREA_FRACTION))
    removable = np.zeros_like(alpha, dtype=bool)
    removed_area = 0
    for label in edge_labels:
        component = labels == int(label)
        if not is_thin_edge_sliver(component, width, height, max_depth):
            continue
        area = int(np.count_nonzero(component))
        if area <= 0 or removed_area + area > max_auto_area:
            continue
        removable |= component
        removed_area += area

    if removed_area == 0:
        if "MinAreaOuter" in candidate.source:
            return alpha
        return trim_background_color_edge_slivers(rgb, alpha, background, max_depth)

    removable = cv2.dilate(
        removable.astype(np.uint8),
        cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (3, 3)),
        iterations=1,
    ) > 0
    removable &= alpha > 0
    removable &= perimeter_band
    removable &= edge_distance_grid(width, height) <= (max_depth + 2)

    cleaned = alpha.copy()
    cleaned[removable] = 0
    if "MinAreaOuter" in candidate.source:
        return cleaned
    return trim_background_color_edge_slivers(rgb, cleaned, background, max_depth)


def trim_background_color_edge_slivers(
    rgb: np.ndarray,
    alpha: np.ndarray,
    background: np.ndarray,
    max_depth: int,
) -> np.ndarray:
    """Erase only edge pixels that still look like the sampled table/background."""

    height, width = alpha.shape
    if height < 4 or width < 4:
        return alpha
    diff = np.linalg.norm(rgb.astype(np.float32) - background.reshape(1, 1, 3), axis=2)
    background_like = (alpha > 0) & (diff < BACKGROUND_CONTAMINATION_DISTANCE)
    cleaned = alpha.copy()
    depth = max(3, min(max_depth, height // 12, width // 12))

    def trim_row(y: int) -> None:
        line_alpha = alpha[y, :] > 0
        if not np.any(line_alpha):
            return
        line_bg = background_like[y, :] & line_alpha
        support = np.count_nonzero(line_bg) / float(np.count_nonzero(line_alpha))
        if support >= 0.12 and np.count_nonzero(line_bg) >= 8:
            cleaned[y, line_bg] = 0

    def trim_col(x: int) -> None:
        line_alpha = alpha[:, x] > 0
        if not np.any(line_alpha):
            return
        line_bg = background_like[:, x] & line_alpha
        support = np.count_nonzero(line_bg) / float(np.count_nonzero(line_alpha))
        if support >= 0.12 and np.count_nonzero(line_bg) >= 8:
            cleaned[line_bg, x] = 0

    for pos in range(depth):
        trim_row(pos)
        trim_row(height - 1 - pos)
        trim_col(pos)
        trim_col(width - 1 - pos)
    return cleaned


def is_thin_edge_sliver(component: np.ndarray, width: int, height: int, max_depth: int) -> bool:
    ys, xs = np.where(component)
    if xs.size == 0:
        return False
    depth = np.minimum.reduce([xs, width - 1 - xs, ys, height - 1 - ys])
    if int(depth.max()) > max_depth:
        return False

    span_x = int(xs.max() - xs.min() + 1)
    span_y = int(ys.max() - ys.min() + 1)
    # A real table sliver is long-and-thin along one edge. A component that is
    # both wide and tall is usually card content that merely resembles the table
    # colour under warm light, so never erase it automatically.
    if span_x > max_depth * 2 and span_y > max_depth * 2:
        touches_vertical_edge = xs.min() <= 1 or xs.max() >= width - 2
        touches_horizontal_edge = ys.min() <= 1 or ys.max() >= height - 2
        if touches_vertical_edge and span_x > max_depth:
            return False
        if touches_horizontal_edge and span_y > max_depth:
            return False
    return True


def edge_distance_grid(width: int, height: int) -> np.ndarray:
    y = np.arange(height, dtype=np.int32)[:, None]
    x = np.arange(width, dtype=np.int32)[None, :]
    horizontal = np.minimum(x, width - 1 - x)
    vertical = np.minimum(y, height - 1 - y)
    return np.minimum(horizontal, vertical)


def trim_rectified_edge_slivers(rectified: np.ndarray, alpha: np.ndarray) -> np.ndarray:
    """Remove only straight, shallow desk/table gutters from a rectified card.

    This is intentionally geometric, not semantic: a thin leftover strip outside
    the card creates a long, coherent colour edge close to the canvas edge. Card
    content that merely resembles the table colour does not get erased because
    it is not outside that first edge line.
    """
    height, width = alpha.shape
    limit = max(10, int(round(min(width, height) * 0.040)))
    limit = min(limit, width // 8, height // 8)
    if limit <= 3:
        return alpha

    cleaned = alpha.copy()
    left = detect_rectified_edge_position(rectified, "left", limit)
    right = detect_rectified_edge_position(rectified, "right", limit)
    top = detect_rectified_edge_position(rectified, "top", limit)
    bottom = detect_rectified_edge_position(rectified, "bottom", limit)

    if left is not None and left > 2:
        cleaned[:, :left] = 0
    if right is not None and right > 2:
        cleaned[:, width - right :] = 0
    if top is not None and top > 2:
        cleaned[:top, :] = 0
    if bottom is not None and bottom > 2:
        cleaned[height - bottom :, :] = 0
    return cleaned


def detect_rectified_edge_position(rectified: np.ndarray, side: str, limit: int) -> int | None:
    rgb = rectified.astype(np.int16)
    height, width = rectified.shape[:2]
    if side in {"left", "right"}:
        y0, y1 = int(height * 0.10), int(height * 0.90)
        if y1 <= y0:
            return None
        values: list[tuple[float, int]] = []
        for pos in range(1, limit):
            x = pos if side == "left" else width - 1 - pos
            if x <= 0 or x >= width - 1:
                continue
            diff = np.linalg.norm(rgb[y0:y1, x + 1] - rgb[y0:y1, x - 1], axis=1)
            score = coherent_edge_score(diff, pos)
            if score is not None:
                values.append((score, pos))
    else:
        x0, x1 = int(width * 0.10), int(width * 0.90)
        if x1 <= x0:
            return None
        values = []
        for pos in range(1, limit):
            y = pos if side == "top" else height - 1 - pos
            if y <= 0 or y >= height - 1:
                continue
            diff = np.linalg.norm(rgb[y + 1, x0:x1] - rgb[y - 1, x0:x1], axis=1)
            score = coherent_edge_score(diff, pos)
            if score is not None:
                values.append((score, pos))

    if not values:
        return None
    score, pos = max(values, key=lambda item: item[0])
    return pos if score > 0 else None


def coherent_edge_score(diff: np.ndarray, pos: int) -> float | None:
    if diff.size == 0:
        return None
    p75 = float(np.percentile(diff, 75))
    support = float(np.mean(diff > 34.0))
    if p75 < 30.0 or support < 0.12:
        return None
    # Prefer the first coherent outside edge over deeper internal art/text edges.
    return p75 + support * 95.0 - pos * 0.85


def normalize_cutout_canvas(cutout_rgba: np.ndarray, output_width: int, output_height: int) -> np.ndarray:
    alpha = keep_largest_alpha_component(cutout_rgba[:, :, 3])
    rows, cols = np.where(alpha > 0)
    if rows.size == 0 or cols.size == 0:
        return cutout_rgba

    y0, y1 = int(rows.min()), int(rows.max())
    x0, x1 = int(cols.min()), int(cols.max())
    bbox_width = x1 - x0 + 1
    bbox_height = y1 - y0 + 1
    normalized = cutout_rgba.copy()
    normalized[:, :, 3] = alpha

    if bbox_width >= output_width * 0.985 and bbox_height >= output_height * 0.985:
        normalized[:, :, :3] = defringe_rgb(normalized[:, :, :3].copy(), alpha)
        return normalized

    crop = normalized[y0 : y1 + 1, x0 : x1 + 1]
    rgb = cv2.resize(crop[:, :, :3], (output_width, output_height), interpolation=cv2.INTER_CUBIC)
    resized_alpha = cv2.resize(crop[:, :, 3], (output_width, output_height), interpolation=cv2.INTER_LINEAR)
    resized_alpha = np.where(resized_alpha > 8, resized_alpha, 0).astype(np.uint8)
    rgb = defringe_rgb(rgb, resized_alpha)
    return np.dstack([rgb, resized_alpha])


def keep_largest_alpha_component(alpha: np.ndarray) -> np.ndarray:
    mask = alpha > 0
    count, labels, stats, _ = cv2.connectedComponentsWithStats(mask.astype(np.uint8), connectivity=8)
    if count <= 2:
        return alpha
    areas = stats[1:, cv2.CC_STAT_AREA]
    largest_label = int(np.argmax(areas) + 1)
    kept = np.zeros_like(alpha)
    kept[labels == largest_label] = alpha[labels == largest_label]
    return kept


def defringe_rgb(rgb: np.ndarray, alpha: np.ndarray) -> np.ndarray:
    mask = alpha > 0
    seed = rgb.copy()
    seed[~mask] = 0
    valid = mask.copy()
    kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (3, 3))
    for _ in range(28):
        dilated_rgb = cv2.dilate(seed, kernel)
        dilated_valid = cv2.dilate(valid.astype(np.uint8), kernel) > 0
        update = (~valid) & dilated_valid
        if not np.any(update):
            break
        seed[update] = dilated_rgb[update]
        valid[update] = True
    rgb[~mask] = seed[~mask]
    return rgb


def make_report(
    policy: CloudQualityPolicy,
    selected: FrameAnalysis,
    rectified: np.ndarray,
    cutout_rgba: np.ndarray,
    retake_reason: str | None,
    fallback_reason: str | None,
) -> ProcessingQualityReport:
    height, width = rectified.shape[:2]
    candidate = selected.candidate
    alpha = cutout_rgba[:, :, 3]
    alpha_bbox_aspect = alpha_bbox_aspect_ratio(alpha)
    confidence = candidate.score if candidate else 0.0
    min_inset = candidate.min_inset_fraction if candidate else 0.0
    border_loss = 0.0 if min_inset >= 0.006 else float(round((0.006 - min_inset) * min(width, height), 2))
    source_min_dimension = min(selected.image.shape[:2])
    boundary_expansion_ratio = (
        candidate.outside_in_expansion_px / float(max(1, source_min_dimension))
        if candidate
        else 0.0
    )
    rgb_contamination, opaque_background_pixels = edge_background_contamination(
        selected.image,
        candidate,
        cutout_rgba,
    )
    support_score = candidate.perimeter_support if candidate else 0.0
    edge_completeness = max(
        0.0,
        min(
            1.0,
            0.90 + 0.06 * confidence + 0.06 * support_score - border_loss / 140.0 - rgb_contamination * 0.7,
        ),
    )
    manual_rescue = (
        retake_reason is None
        and (
            confidence < 0.82
            or edge_completeness < policy.minEdgeCompletenessScore
            or rgb_contamination > min(policy.maxRGBContaminationScore, 0.020)
            or opaque_background_pixels > 1200
            or border_loss > 2.0
            or boundary_expansion_ratio > 0.026
        )
    )
    return ProcessingQualityReport(
        usedCropFallback=fallback_reason is not None,
        skewDegrees=0.0 if candidate else 90.0,
        cornerRadiusFraction=0.052,
        aspect=width / height,
        cutoutSucceeded=True,
        fallbackReason=fallback_reason,
        candidateSource=candidate.source if candidate else "cloud/noOuterBoundary",
        candidateScore=confidence,
        manualRescueRequired=manual_rescue,
        retakeReason=retake_reason,
        textureWidth=width,
        textureHeight=height,
        borderLossPx=border_loss,
        transparentBorderErrorPx=0.0,
        selectedFrameIndex=selected.index,
        frameSharpness=selected.sharpness,
        homographyResidual=(candidate.aspect_error if candidate else 1.0),
        mergeUsed=False,
        mergeRejectedFrameCount=0,
        edgePreservationScore=edge_completeness,
        backgroundSliverScore=rgb_contamination,
        outerBoundaryConfidence=confidence,
        ghostingScore=0.0,
        edgeCompletenessScore=edge_completeness,
        opaqueBackgroundPixelCount=opaque_background_pixels if retake_reason is None else 999,
        rgbContaminationScore=rgb_contamination,
        alphaBBoxAspect=alpha_bbox_aspect,
        frontBackLeakScore=0.0,
        boundaryCorners=boundary_corners_for_report(candidate),
        boundaryAreaRatio=candidate.area_ratio if candidate else 0.0,
        boundaryInsetFraction=candidate.min_inset_fraction if candidate else 0.0,
        boundaryExpansionPx=candidate.outside_in_expansion_px if candidate else 0.0,
        boundaryExpansionRatio=boundary_expansion_ratio,
    )


def boundary_corners_for_report(candidate: BoundaryCandidate | None) -> list[list[float]]:
    if candidate is None:
        return []
    return [
        [round(float(point[0]), 2), round(float(point[1]), 2)]
        for point in candidate.corners.astype(np.float32)
    ]


def edge_background_contamination(
    source_image: np.ndarray,
    candidate: BoundaryCandidate | None,
    cutout_rgba: np.ndarray,
) -> tuple[float, int]:
    if candidate is None:
        return 1.0, 999
    background = sample_source_background(source_image, candidate)
    if background is None:
        return 0.0, 0

    rgb = cutout_rgba[:, :, :3].astype(np.float32)
    alpha = cutout_rgba[:, :, 3]
    height, width = alpha.shape
    band = max(6, min(18, width // 90))
    edge_mask = np.zeros_like(alpha, dtype=bool)
    edge_mask[:band, :] = True
    edge_mask[-band:, :] = True
    edge_mask[:, :band] = True
    edge_mask[:, -band:] = True
    edge_mask &= alpha > 248

    if not np.any(edge_mask):
        return 0.0, 0
    diff = np.linalg.norm(rgb[edge_mask] - background.reshape(1, 3), axis=1)
    contaminated = diff < BACKGROUND_CONTAMINATION_DISTANCE
    raw_count = int(np.count_nonzero(contaminated))
    score = float(raw_count / max(1, diff.size))
    count = raw_count if score >= 0.012 else 0
    return score, count


def sample_source_background(source_image: np.ndarray, candidate: BoundaryCandidate) -> np.ndarray | None:
    global_background = sample_dominant_background_outside_polygon(source_image, candidate)
    if global_background is not None:
        return global_background

    corners = candidate.corners.astype(np.float32)
    center = corners.mean(axis=0)
    height, width = source_image.shape[:2]
    samples: list[np.ndarray] = []
    for index in range(4):
        start = corners[index]
        end = corners[(index + 1) % 4]
        normal = outward_normal(start, end, center)
        side_length = distance(start, end)
        offset = min(32.0, max(10.0, side_length * 0.018))
        for sample in np.linspace(0.18, 0.82, 24, dtype=np.float32):
            point = start * (1 - sample) + end * sample + normal * offset
            x = int(round(float(point[0])))
            y = int(round(float(point[1])))
            if 2 <= x < width - 2 and 2 <= y < height - 2:
                patch = source_image[y - 2 : y + 3, x - 2 : x + 3].reshape(-1, 3)
                samples.append(np.median(patch, axis=0))
    if len(samples) < 12:
        return None
    return np.median(np.array(samples, dtype=np.float32), axis=0).astype(np.float32)


def sample_dominant_background_outside_polygon(
    source_image: np.ndarray,
    candidate: BoundaryCandidate,
) -> np.ndarray | None:
    height, width = source_image.shape[:2]
    mask = np.zeros((height, width), dtype=np.uint8)
    poly = np.round(candidate.corners).astype(np.int32)
    cv2.fillConvexPoly(mask, poly, 255)
    dilation = max(12, min(40, int(round(min(width, height) * 0.010))))
    mask = cv2.dilate(
        mask,
        cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (dilation * 2 + 1, dilation * 2 + 1)),
        iterations=1,
    )

    stride = max(3, int(round(max(width, height) / 1100)))
    sampled_image = source_image[::stride, ::stride]
    sampled_mask = mask[::stride, ::stride] == 0
    samples = sampled_image[sampled_mask]
    if samples.shape[0] < 120:
        return None

    samples_i = samples.astype(np.int32)
    quantized = np.clip(samples_i // 32, 0, 7)
    codes = quantized[:, 0] * 64 + quantized[:, 1] * 8 + quantized[:, 2]
    unique, counts = np.unique(codes, return_counts=True)
    winning_code = int(unique[np.argmax(counts)])
    cluster = samples_i[codes == winning_code]
    if cluster.shape[0] < 60:
        return np.median(samples_i, axis=0).astype(np.float32)
    return np.median(cluster, axis=0).astype(np.float32)


def retake_reason_for(selected: FrameAnalysis, policy: CloudQualityPolicy) -> str | None:
    candidate = selected.candidate
    if candidate is None:
        return "noOuterBoundary"
    if selected.sharpness < 0.00018:
        return "blur"
    if candidate.min_inset_fraction < 0.012:
        return "sourceBorderTouch"
    if candidate.score < 0.48:
        return "lowOuterBoundaryConfidence"
    if candidate.aspect_error > 0.11:
        return "badAspect"
    return None


def alpha_bbox_aspect_ratio(alpha: np.ndarray) -> float:
    rows, cols = np.where(alpha > 0)
    if rows.size == 0 or cols.size == 0:
        return 0.0
    width = cols.max() - cols.min() + 1
    height = rows.max() - rows.min() + 1
    return float(width / height) if height else 0.0


def laplacian_sharpness(image: np.ndarray) -> float:
    gray = cv2.cvtColor(image, cv2.COLOR_RGB2GRAY).astype(np.float32) / 255.0
    return float(cv2.Laplacian(gray, cv2.CV_32F).var())


def distance(a: np.ndarray, b: np.ndarray) -> float:
    return float(math.hypot(float(a[0] - b[0]), float(a[1] - b[1])))


def decode_image(value: str) -> np.ndarray:
    raw = base64.b64decode(value)
    image = Image.open(BytesIO(raw))
    image = ImageOps.exif_transpose(image).convert("RGB")
    return np.array(image)


def encode_jpeg(image: np.ndarray) -> str:
    pil = Image.fromarray(np.clip(image, 0, 255).astype(np.uint8), mode="RGB")
    buffer = BytesIO()
    pil.save(buffer, format="JPEG", quality=94, optimize=True)
    return base64.b64encode(buffer.getvalue()).decode("ascii")


def encode_png(image: np.ndarray) -> str:
    pil = Image.fromarray(np.clip(image, 0, 255).astype(np.uint8), mode="RGBA")
    buffer = BytesIO()
    pil.save(buffer, format="PNG", optimize=True)
    return base64.b64encode(buffer.getvalue()).decode("ascii")
