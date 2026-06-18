from __future__ import annotations

from typing import Any

from pydantic import BaseModel, ConfigDict, Field


class CloudSideRequest(BaseModel):
    model_config = ConfigDict(extra="allow")

    side: str
    framesJPEGBase64: list[str] = Field(min_length=1)
    selectedFrameIndex: int = 0
    liveQuadHint: dict[str, Any] | None = None
    manualQuadHint: dict[str, Any] | None = None
    videoFieldOfView: float | None = None
    qualityReport: dict[str, Any] = Field(default_factory=dict)


class CloudQualityPolicy(BaseModel):
    model_config = ConfigDict(extra="allow")

    outputHeight: int = 2100
    canonicalAspect: float = 63.0 / 88.0
    maxAutoAcceptedSkewDegrees: float = 0.75
    maxRetakeSkewDegrees: float = 2.0
    maxRGBContaminationScore: float = 0.035
    minEdgeCompletenessScore: float = 0.97
    preserveCompleteOuterBorder: bool = True


class CloudProcessRequest(BaseModel):
    model_config = ConfigDict(extra="allow")

    version: int
    captureID: str
    captureMode: str
    holderType: str
    front: CloudSideRequest
    back: CloudSideRequest | None = None
    policy: CloudQualityPolicy = Field(default_factory=CloudQualityPolicy)


class ProcessingQualityReport(BaseModel):
    usedCropFallback: bool
    skewDegrees: float
    cornerRadiusFraction: float
    aspect: float
    cutoutSucceeded: bool
    fallbackReason: str | None = None
    candidateSource: str = "cloud/unknown"
    candidateScore: float = 0.0
    manualRescueRequired: bool = False
    retakeReason: str | None = None
    textureWidth: int = 0
    textureHeight: int = 0
    borderLossPx: float = 0.0
    transparentBorderErrorPx: float = 0.0
    selectedFrameIndex: int = 0
    frameSharpness: float = 0.0
    homographyResidual: float = 0.0
    mergeUsed: bool = False
    mergeRejectedFrameCount: int = 0
    edgePreservationScore: float = 0.0
    backgroundSliverScore: float = 0.0
    outerBoundaryConfidence: float = 0.0
    ghostingScore: float = 0.0
    edgeCompletenessScore: float = 0.0
    opaqueBackgroundPixelCount: int = 0
    rgbContaminationScore: float = 0.0
    alphaBBoxAspect: float = 63.0 / 88.0
    frontBackLeakScore: float = 0.0
    boundaryCorners: list[list[float]] = Field(default_factory=list)
    boundaryAreaRatio: float = 0.0
    boundaryInsetFraction: float = 0.0
    boundaryExpansionPx: float = 0.0
    boundaryExpansionRatio: float = 0.0


class CloudProcessedSide(BaseModel):
    side: str
    originalJPEGBase64: str | None = None
    rectifiedJPEGBase64: str
    cutoutPNGBase64: str | None = None
    report: ProcessingQualityReport


class CloudProcessResponse(BaseModel):
    version: int = 1
    source: str
    front: CloudProcessedSide
    back: CloudProcessedSide | None = None
    diagnostic: dict[str, str] = Field(default_factory=dict)
