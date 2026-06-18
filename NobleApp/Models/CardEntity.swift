import Foundation
import SwiftData

/// How the physical card is held/protected. Drives viewer geometry and
/// future slab-label OCR (S6). Raw values are persisted — do not rename.
enum HolderType: String, Codable, CaseIterable {
    case raw
    case toploader
    case oneTouch
    case gradedSlab

    var displayName: String {
        switch self {
        case .raw: "Raw Card"
        case .toploader: "Toploader"
        case .oneTouch: "One-Touch"
        case .gradedSlab: "Graded Slab"
        }
    }

    var pillLabel: String {
        switch self {
        case .raw: "RAW"
        case .toploader: "TOPLOADER"
        case .oneTouch: "ONE-TOUCH"
        case .gradedSlab: "GRADED SLAB"
        }
    }
}

/// Surface finish preset — drives the viewer's PBR material (S4 foil v1,
/// manual; photometric-stereo estimation is a v2 upgrade, plan §11).
/// Raw values are persisted — do not rename.
enum CardFinish: String, Codable, CaseIterable {
    case base
    case chrome
    case prizm
    case refractor
    case holo

    var displayName: String {
        switch self {
        case .base: "BASE"
        case .chrome: "CHROME"
        case .prizm: "PRIZM"
        case .refractor: "REFRACTOR"
        case .holo: "HOLO"
        }
    }
}

/// Identification lifecycle (Ximilar arrives in S5; until then everything
/// stays `.pending` or `.manual`).
enum IdentificationStatus: String, Codable {
    case pending
    case suggested
    case confirmed
    case manual
    case failed
}

/// The user's REAL collection. `CardMock` keeps feeding all mock/showcase
/// content; the two must never mix (see CLAUDE.md).
@Model
final class CardEntity {
    // Identity & lifecycle
    @Attribute(.unique) var id: UUID
    var createdAt: Date

    // Capture
    var captureModeRaw: String = CaptureMode.frontAndBack.rawValue
    var holderTypeRaw: String
    var frontImagePath: String
    var backImagePath: String?
    var rectifiedFrontPath: String
    var rectifiedBackPath: String?
    /// True when rectification fell back to a center crop (no quad found
    /// on the still) — surfaced in UI as a "recapture suggested" hint.
    var usedCropFallback: Bool
    /// Surface finish preset chosen by the user (S4). Defaults to `base`;
    /// stored with a default so existing rows migrate automatically.
    var finishRaw: String = CardFinish.base.rawValue

    /// Background-free RGBA cutouts (PNG) from `CardMatteService` — drive the
    /// viewer's transparent, rounded silhouette. nil when the matte couldn't
    /// run (viewer falls back to the opaque rectified image). Optional/default
    /// so existing rows migrate automatically.
    var cutoutFrontPath: String?
    var cutoutBackPath: String?
    /// Estimated card corner radius as a fraction of the short side
    /// (0…~0.06); drives the rounded-rect geometry. 0 = sharp/vintage.
    var cornerRadiusFraction: Double = 0
    /// Objective reports from live capture + processing. JSON keeps this v1
    /// calibration surface flexible without schema churn for every threshold.
    var frontCaptureQualityJSON: Data?
    var backCaptureQualityJSON: Data?
    var frontProcessingQualityJSON: Data?
    var backProcessingQualityJSON: Data?
    var qualityStateRaw: String = CaptureQualityState.accepted.rawValue

    /// Identification (S5)
    var identificationStatusRaw: String
    /// Raw Ximilar response (S5) — reused by S6 pricing without spending
    /// credits, and kept for parser-drift debugging. Optional + default so
    /// existing rows migrate.
    var identificationRawJSON: Data?
    var playerName: String?
    var setName: String?
    var year: Int?
    var cardNumber: String?
    var parallel: String?
    var sport: String?

    // Grading (S6 — PSA cert lookup)
    var gradeCompany: String?
    var gradeValue: String?
    var certNumber: String?

    // Pricing (S6). D4: nil means "not priced" — UI must say so, never invent.
    var valueLow: Decimal?
    var valueHigh: Decimal?
    var valueCurrency: String
    var lastPricedAt: Date?

    init(
        id: UUID = UUID(),
        createdAt: Date = .now,
        holderType: HolderType,
        frontImagePath: String,
        backImagePath: String? = nil,
        rectifiedFrontPath: String,
        rectifiedBackPath: String? = nil,
        usedCropFallback: Bool = false
    ) {
        self.id = id
        self.createdAt = createdAt
        self.holderTypeRaw = holderType.rawValue
        self.frontImagePath = frontImagePath
        self.backImagePath = backImagePath
        self.rectifiedFrontPath = rectifiedFrontPath
        self.rectifiedBackPath = rectifiedBackPath
        self.usedCropFallback = usedCropFallback
        self.identificationStatusRaw = IdentificationStatus.pending.rawValue
        self.valueCurrency = "USD"
    }

    var holderType: HolderType {
        get { HolderType(rawValue: self.holderTypeRaw) ?? .raw }
        set { self.holderTypeRaw = newValue.rawValue }
    }

    var captureMode: CaptureMode {
        get { CaptureMode(rawValue: self.captureModeRaw) ?? .frontAndBack }
        set { self.captureModeRaw = newValue.rawValue }
    }

    var identificationStatus: IdentificationStatus {
        get { IdentificationStatus(rawValue: self.identificationStatusRaw) ?? .pending }
        set { self.identificationStatusRaw = newValue.rawValue }
    }

    var finish: CardFinish {
        get { CardFinish(rawValue: self.finishRaw) ?? .base }
        set { self.finishRaw = newValue.rawValue }
    }

    var qualityState: CaptureQualityState {
        get { CaptureQualityState(rawValue: self.qualityStateRaw) ?? .accepted }
        set { self.qualityStateRaw = newValue.rawValue }
    }

    /// Display name for headers while identification is pending.
    var displayPlayerName: String {
        self.playerName ?? "YOUR CARD"
    }

    var displayTitle: String {
        if let setName, let year { return "\(year) \(setName)" }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, yyyy"
        return "Scanned \(formatter.string(from: self.createdAt))"
    }
}

// MARK: — Display adapter

extension CardEntity {
    /// Bridges a real scan into the `CardMock`-driven views (CardDetailView
    /// still takes a mock for its shared layout). Values follow D4: zeroed
    /// market data, never invented prices — the entity-aware sections of
    /// the detail view replace anything money-related.
    @MainActor
    func makeDisplayMock() -> CardMock {
        CardMock(
            title: self.displayTitle,
            year: self.year ?? Calendar.current.component(.year, from: self.createdAt),
            brand: self.setName ?? "Noble Scan",
            playerName: self.displayPlayerName,
            cardNumber: self.cardNumber ?? "—",
            position: "—",
            team: "Your Collection",
            teamColorPrimary: 0xFF4F1F,
            teamColorSecondary: 0xFFB800,
            grade: self.gradeValue,
            sport: self.sport ?? "Sports",
            style: .chrome,
            isRookie: false,
            estimatedValue: 0,
            trend30d: 0,
            hasSplat: true,
            ownerHandle: "@you",
            note: nil,
            imageAssetName: nil,
            capturedImageData: CardStore.loadImageData(relativePath: self.rectifiedFrontPath),
            market: MockDataProvider.makeMarket(
                currentValue: 0,
                trend30d: 0,
                grade: nil,
                isVintage: false
            )
        )
    }
}
