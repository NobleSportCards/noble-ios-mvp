import Foundation

/// One identification hypothesis shown to the user (best match or
/// alternative). The user ALWAYS confirms — we never auto-apply (plan §4.5).
struct IdentificationCandidate: Identifiable, Equatable {
    let id: UUID
    let fullName: String
    let playerName: String?
    let year: Int?
    let setName: String?
    let cardNumber: String?
    let subSet: String?
    let company: String?
    let sport: String?
    /// Embedding distance from Ximilar — LOWER is better. Display only;
    /// never converted into a fake "percent sure".
    let distance: Double?
    /// Marketplace search links provided by the API (eBay/COMC/Beckett).
    let links: [String: String]

    init(
        id: UUID = UUID(),
        fullName: String,
        playerName: String? = nil,
        year: Int? = nil,
        setName: String? = nil,
        cardNumber: String? = nil,
        subSet: String? = nil,
        company: String? = nil,
        sport: String? = nil,
        distance: Double? = nil,
        links: [String: String] = [:]
    ) {
        self.id = id
        self.fullName = fullName
        self.playerName = playerName
        self.year = year
        self.setName = setName
        self.cardNumber = cardNumber
        self.subSet = subSet
        self.company = company
        self.sport = sport
        self.distance = distance
        self.links = links
    }
}

/// Full result of one identification call. `rawJSON` is persisted on the
/// entity for S6 (the response may already carry `price_stats` — reusing
/// it later costs zero extra credits) and for debugging parser drift.
struct IdentificationResult {
    let candidates: [IdentificationCandidate]
    let rawJSON: Data
    let fromCache: Bool
}

enum IdentificationError: LocalizedError, Equatable {
    case notConfigured
    case badImage
    case quotaExceeded
    case authFailed
    case network(String)
    case server(Int)
    case noMatch

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "Identification isn't configured. Add XIMILAR_API_KEY to Config/Secrets.xcconfig and rebuild."
        case .badImage:
            "This image couldn't be processed. Try recapturing the card."
        case .quotaExceeded:
            "Identification credits exhausted. Top up your Ximilar plan and try again."
        case .authFailed:
            "Identification was refused (401). Your token is valid for your account, but the Collectibles Recognition service may be inactive on your Ximilar plan, or credits are out."
        case .network(let message):
            "Network problem: \(message)"
        case .server(let code):
            "Identification service error (\(code)). Try again in a moment."
        case .noMatch:
            "No confident match found. You can enter the card details manually."
        }
    }
}

/// Abstraction required by D2 — the UI must never know the vendor.
/// Swapping Ximilar means writing one new conformer, nothing else.
protocol CardIdentificationService {
    /// Identifies a sports card from its rectified FRONT JPEG.
    /// Implementations must cache by image hash: re-identifying the same
    /// capture must not spend credits (plan §4.5).
    func identify(frontJPEG: Data) async throws -> IdentificationResult
}
