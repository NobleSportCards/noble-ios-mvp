from __future__ import annotations

import argparse
import base64
import json
from dataclasses import dataclass
from io import BytesIO
from pathlib import Path
from typing import Iterable

from PIL import Image, ImageDraw, ImageFont

from .main import checkerboard, decode_base64_image, write_diagnostic_bundle
from .models import CloudProcessRequest, CloudQualityPolicy, CloudSideRequest, ProcessingQualityReport
from .pipeline import process_capture


@dataclass(frozen=True)
class CloudCalibrationGates:
    min_texture_height: int = 2100
    min_aspect: float = 0.706
    max_aspect: float = 0.726
    max_rgb_contamination: float = 0.020
    max_opaque_background_pixels: int = 1200
    min_edge_completeness: float = 0.97
    max_border_loss_px: float = 2.0
    max_transparent_border_error_px: float = 6.0
    max_boundary_expansion_ratio: float = 0.026


def run_calibration(
    fixtures: Iterable[Path],
    output_dir: Path,
    *,
    strict: bool = False,
    policy: CloudQualityPolicy | None = None,
) -> dict[str, object]:
    output_dir.mkdir(parents=True, exist_ok=True)
    gates = CloudCalibrationGates()
    policy = policy or CloudQualityPolicy()
    entries: list[dict[str, object]] = []
    failures: list[str] = []
    warnings: list[str] = []

    for fixture in fixtures:
        request = request_for_fixture(fixture, policy)
        response = process_capture(request)
        bundle_dir = write_diagnostic_bundle(output_dir / "bundles", request, response)
        contact_sheet = output_dir / "contact_sheets" / f"{fixture.stem}.png"
        write_contact_sheet(contact_sheet, fixture.stem, request.front.framesJPEGBase64[0], response.front)

        report = response.front.report
        hard, soft = evaluate_report(report, gates)
        if strict:
            hard = hard + soft
            soft = []

        entries.append(
            {
                "fixture": str(fixture),
                "captureID": request.captureID,
                "bundle": str(bundle_dir),
                "contactSheet": str(contact_sheet),
                "state": report_state(report),
                "report": report.model_dump(mode="json"),
                "failures": hard,
                "warnings": soft,
            }
        )
        failures.extend([f"{fixture.stem}: {item}" for item in hard])
        warnings.extend([f"{fixture.stem}: {item}" for item in soft])

    summary = {
        "strict": strict,
        "fixtureCount": len(entries),
        "pass": not failures,
        "failureCount": len(failures),
        "warningCount": len(warnings),
        "failures": failures,
        "warnings": warnings,
        "entries": entries,
    }
    (output_dir / "summary.json").write_text(
        json.dumps(summary, indent=2, sort_keys=True),
        encoding="utf-8",
    )
    return summary


def request_for_fixture(fixture: Path, policy: CloudQualityPolicy) -> CloudProcessRequest:
    side = "BACK" if "back" in fixture.stem.lower() else "FRONT"
    return CloudProcessRequest(
        version=1,
        captureID=fixture.stem,
        captureMode="frontOnly",
        holderType="raw",
        front=CloudSideRequest(
            side=side,
            framesJPEGBase64=[base64.b64encode(fixture.read_bytes()).decode("ascii")],
            qualityReport={},
        ),
        back=None,
        policy=policy,
    )


def evaluate_report(
    report: ProcessingQualityReport,
    gates: CloudCalibrationGates = CloudCalibrationGates(),
) -> tuple[list[str], list[str]]:
    failures: list[str] = []
    warnings: list[str] = []

    if report.retakeReason:
        failures.append(f"retakeReason={report.retakeReason}")
    if report.usedCropFallback:
        failures.append("usedCropFallback=true")
    if not report.cutoutSucceeded:
        failures.append("cutoutSucceeded=false")
    if report.textureHeight < gates.min_texture_height:
        failures.append(f"textureHeight={report.textureHeight} < {gates.min_texture_height}")
    if not gates.min_aspect <= report.aspect <= gates.max_aspect:
        failures.append(f"aspect={report.aspect:.4f} outside {gates.min_aspect:.3f}...{gates.max_aspect:.3f}")
    if report.alphaBBoxAspect > 0 and not gates.min_aspect <= report.alphaBBoxAspect <= gates.max_aspect:
        warnings.append(
            f"alphaBBoxAspect={report.alphaBBoxAspect:.4f} outside {gates.min_aspect:.3f}...{gates.max_aspect:.3f}"
        )
    if report.manualRescueRequired:
        warnings.append("manualRescueRequired=true")
    if report.rgbContaminationScore > gates.max_rgb_contamination:
        warnings.append(f"rgbContaminationScore={report.rgbContaminationScore:.4f} > {gates.max_rgb_contamination:.4f}")
    if report.opaqueBackgroundPixelCount > gates.max_opaque_background_pixels:
        warnings.append(
            f"opaqueBackgroundPixelCount={report.opaqueBackgroundPixelCount} > {gates.max_opaque_background_pixels}"
        )
    if report.edgeCompletenessScore < gates.min_edge_completeness:
        warnings.append(f"edgeCompletenessScore={report.edgeCompletenessScore:.4f} < {gates.min_edge_completeness:.4f}")
    if report.borderLossPx > gates.max_border_loss_px:
        warnings.append(f"borderLossPx={report.borderLossPx:.2f} > {gates.max_border_loss_px:.2f}")
    if report.boundaryExpansionRatio > gates.max_boundary_expansion_ratio:
        warnings.append(
            f"boundaryExpansionRatio={report.boundaryExpansionRatio:.4f} > {gates.max_boundary_expansion_ratio:.4f}"
        )
    if report.transparentBorderErrorPx > gates.max_transparent_border_error_px:
        warnings.append(
            f"transparentBorderErrorPx={report.transparentBorderErrorPx:.2f} > {gates.max_transparent_border_error_px:.2f}"
        )
    return failures, warnings


def write_contact_sheet(
    path: Path,
    title: str,
    original_base64: str,
    processed_side: object,
) -> None:
    original = decode_base64_image(original_base64).convert("RGB")
    rectified = decode_base64_image(processed_side.rectifiedJPEGBase64).convert("RGB")
    cutout = decode_base64_image(processed_side.cutoutPNGBase64).convert("RGBA") if processed_side.cutoutPNGBase64 else None
    cutout_view = checkerboard(cutout.size if cutout else rectified.size)
    if cutout:
        cutout_view.alpha_composite(cutout)

    report = processed_side.report
    panels = [
        ("original", original),
        ("rectified", rectified),
        ("cutout checker", cutout_view.convert("RGB")),
    ]
    panel_width = 420
    label_height = 42
    gutter = 20
    scaled = [(label, fit_image(image, panel_width, 560)) for label, image in panels]
    height = max(image.height for _, image in scaled) + label_height + 150
    width = panel_width * len(scaled) + gutter * (len(scaled) + 1)

    sheet = Image.new("RGB", (width, height), (245, 245, 245))
    draw = ImageDraw.Draw(sheet)
    draw.text((gutter, 14), title, fill=(20, 20, 20), font=default_font())
    metric = (
        f"{report_state(report)}  source={report.candidateSource}  "
        f"rgb={report.rgbContaminationScore:.3f}  opaqueBg={report.opaqueBackgroundPixelCount}  "
        f"edge={report.edgeCompletenessScore:.3f}"
    )
    draw.text((gutter, 42), metric, fill=(60, 60, 60), font=default_font())
    y = 104
    for index, (label, image) in enumerate(scaled):
        x = gutter + index * (panel_width + gutter)
        draw.text((x, y - 30), label, fill=(20, 20, 20), font=default_font())
        sheet.paste(image, (x + (panel_width - image.width) // 2, y))
    path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(path, format="PNG")


def fit_image(image: Image.Image, max_width: int, max_height: int) -> Image.Image:
    copy = image.copy()
    copy.thumbnail((max_width, max_height), Image.Resampling.LANCZOS)
    return copy


def default_font() -> ImageFont.ImageFont:
    return ImageFont.load_default()


def report_state(report: ProcessingQualityReport) -> str:
    if report.retakeReason or report.usedCropFallback:
        return "retake"
    if report.manualRescueRequired:
        return "rescue"
    return "accepted"


def default_fixture_paths(repo_root: Path) -> list[Path]:
    return sorted(repo_root.glob("NobleApp/Assets.xcassets/golden*.imageset/*.jpg"))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run Noble cloud calibration on golden fixtures.")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[3])
    parser.add_argument("--output", type=Path, default=Path("/tmp/noble-cloud-calibration"))
    parser.add_argument("--strict", action="store_true", help="Treat rescue/contamination warnings as failures.")
    parser.add_argument("fixtures", nargs="*", type=Path)
    args = parser.parse_args(argv)

    fixtures = args.fixtures or default_fixture_paths(args.repo_root)
    summary = run_calibration(fixtures, args.output, strict=args.strict)
    print(json.dumps({k: summary[k] for k in ("pass", "fixtureCount", "failureCount", "warningCount")}, indent=2))
    for item in summary["failures"]:
        print(f"FAIL {item}")
    for item in summary["warnings"]:
        print(f"WARN {item}")
    return 0 if summary["pass"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
