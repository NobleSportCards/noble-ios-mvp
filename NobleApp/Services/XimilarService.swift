import CryptoKit
import Foundation
import os
import UIKit

/// Ximilar Collectibles `sport_id` integration (D2). Sports cards only (D3).
/// Docs: https://docs.ximilar.com/collectibles/recognition (§/v2/sport_id).
///
/// Credit discipline (plan §4.5):
/// - response cached on disk by SHA-256 of the input image — re-running
///   identification on the same capture is free;
/// - NO automatic retry on quota/auth errors;
/// - image downscaled to ≤1000px before upload;
/// - `price_stats` stays OFF in S5 (each call would cost double). The raw
///   response is persisted so S6 can reuse whatever this call returned.
final class XimilarService: CardIdentificationService {
    static let shared = XimilarService()

    private let endpoint = URL(string: "https://api.ximilar.com/collectibles/v2/sport_id")!
    private let session: URLSession
    private let logger = Logger(subsystem: "com.nobleinnovations.noble", category: "ximilar")

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// Key injected at build time: Config/Secrets.xcconfig (NOT in git) →
    /// build setting → Info.plist `XimilarAPIKey`.
    private var apiKey: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "XimilarAPIKey") as? String
        else { return nil }
        // Defensive: an xcconfig value can carry stray surrounding whitespace
        // or a trailing newline that would silently break the bearer token.
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty,
              !key.hasPrefix("$(") // unresolved build setting
        else { return nil }
        return key
    }

    /// Masks a secret for logs: length + first/last 4 chars only. Lets us see
    /// on-device whether the build injected the key WITHOUT leaking it.
    private static func masked(_ key: String) -> String {
        guard key.count > 8 else { return "len=\(key.count) ****" }
        return "len=\(key.count) \(key.prefix(4))…\(key.suffix(4))"
    }

    // MARK: — CardIdentificationService

    func identify(frontJPEG: Data) async throws -> IdentificationResult {
        guard let apiKey else { throw IdentificationError.notConfigured }
        self.logger.info("identify: key resolved (\(Self.masked(apiKey), privacy: .public))")

        // Crop to the card face + normalize lighting/colour + resize, so the
        // image reaching Ximilar is robust to holders, glare and clutter.
        // Deterministic → the SHA-256 cache key stays stable for a capture.
        let upload = IdentificationImagePrep.prepare(frontJPEG)
            ?? Self.downscaledJPEG(frontJPEG)
            ?? frontJPEG
        let cacheKey = Self.sha256(upload)

        if let cached = IdentificationCache.read(key: cacheKey) {
            let candidates = try Self.parse(responseData: cached)
            self.logger.info("identify: cache hit (\(candidates.count) candidates, 0 credits)")
            return IdentificationResult(candidates: candidates, rawJSON: cached, fromCache: true)
        }

        // Don't spend a credit on an unusable (very blurry / blown-out)
        // capture — surface a retake instead. Cached results above are still
        // served; the user keeps the manual-entry fallback.
        guard IdentificationImagePrep.isUsable(frontJPEG) else {
            self.logger.info("identify: blocked low-quality image (0 credits)")
            throw IdentificationError.badImage
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 40
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")

        let body: [String: Any] = [
            "records": [["_base64": upload.base64EncodedString()]]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await self.session.data(for: request)
        } catch {
            throw IdentificationError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            // Log the body, not just the status: Ximilar returns a JSON
            // `{"detail": "..."}` explaining WHY (invalid token vs. plan vs.
            // quota). `.public` so it's readable in Console during validation.
            let body = String(String(data: data, encoding: .utf8)?.prefix(500) ?? "<non-utf8 body>")
            self.logger.error("identify: HTTP \(http.statusCode) — \(body, privacy: .public)")
            switch http.statusCode {
            case 401, 403: throw IdentificationError.authFailed
            case 402, 429: throw IdentificationError.quotaExceeded
            default: throw IdentificationError.server(http.statusCode)
            }
        }

        // First device runs: log the raw shape so parser drift against the
        // documented schema is caught immediately. `.public` so the JSON is
        // actually readable in Console during device validation.
        let rawPreview = String(String(data: data, encoding: .utf8)?.prefix(1200) ?? "<binary>")
        self.logger.debug("identify: raw response \(rawPreview, privacy: .public)")

        let candidates = try Self.parse(responseData: data)
        IdentificationCache.write(key: cacheKey, data: data)
        self.logger.info("identify: \(candidates.count) candidates (network)")
        return IdentificationResult(candidates: candidates, rawJSON: data, fromCache: false)
    }

    // MARK: — Parsing (static + defensive; locked by fixture tests)

    /// Parses the documented `sport_id` response. Tolerant to missing
    /// fields: anything absent becomes nil; an empty/missing
    /// `_identification` throws `.noMatch`.
    static func parse(responseData: Data) throws -> [IdentificationCandidate] {
        guard
            let root = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
            let records = root["records"] as? [[String: Any]],
            let record = records.first
        else { throw IdentificationError.server(0) }

        if let status = record["_status"] as? [String: Any],
           let code = status["code"] as? Int, code != 200
        {
            throw IdentificationError.server(code)
        }

        guard let objects = record["_objects"] as? [[String: Any]] else {
            throw IdentificationError.noMatch
        }

        // Use the first object carrying an identification (the API returns
        // the most prominent card first).
        guard let identified = objects.first(where: { $0["_identification"] != nil }),
              let identification = identified["_identification"] as? [String: Any],
              let bestMatch = identification["best_match"] as? [String: Any]
        else { throw IdentificationError.noMatch }

        let alternatives = identification["alternatives"] as? [[String: Any]] ?? []
        let distances = identification["distances"] as? [Double] ?? []

        var candidates: [IdentificationCandidate] = []
        for (index, raw) in ([bestMatch] + alternatives).enumerated() {
            guard let candidate = candidate(from: raw, distance: index < distances.count ? distances[index] : nil)
            else { continue }
            // The API sometimes lists the best match again as alternative 0
            // — drop exact duplicates by full name + number.
            if candidates
                .contains(where: { $0.fullName == candidate.fullName && $0.cardNumber == candidate.cardNumber })
            {
                continue
            }
            candidates.append(candidate)
        }

        guard !candidates.isEmpty else { throw IdentificationError.noMatch }
        return Array(candidates.prefix(3))
    }

    private static func candidate(from raw: [String: Any], distance: Double?) -> IdentificationCandidate? {
        // `year` arrives as a string in the documented schema; accept Int too.
        let year: Int? = (raw["year"] as? Int) ?? Int(raw["year"] as? String ?? "")
        let name = raw["name"] as? String
        let setName = raw["set_name"] as? String
        let cardNumber = raw["card_number"] as? String
        let company = raw["company"] as? String

        // `full_name` is the documented display string, but don't hard-require
        // it: if it's absent for some card, compose one from the parts so a
        // real match is never silently dropped (it would surface as .noMatch).
        let fullName: String = {
            if let fn = (raw["full_name"] as? String)?.trimmingCharacters(in: .whitespaces), !fn.isEmpty {
                return fn
            }
            return [
                name,
                year.map(String.init),
                cardNumber.map { "#\($0)" },
                company,
                setName
            ].compactMap { $0 }.joined(separator: " ")
        }()
        guard !fullName.isEmpty else { return nil }

        let links = (raw["links"] as? [String: String]) ?? [:]
        return IdentificationCandidate(
            fullName: fullName,
            playerName: name,
            year: year,
            setName: setName,
            cardNumber: cardNumber,
            subSet: raw["sub_set"] as? String,
            company: company,
            sport: raw["subcategory"] as? String,
            distance: distance,
            links: links
        )
    }

    // MARK: — Helpers

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Downscale to ≤1000px on the long side before upload.
    static func downscaledJPEG(_ jpeg: Data, maxDimension: CGFloat = 1000) -> Data? {
        guard let image = UIImage(data: jpeg) else { return nil }
        let longSide = max(image.size.width, image.size.height)
        guard longSide > maxDimension else { return jpeg }
        let scale = maxDimension / longSide
        let target = CGSize(
            width: (image.size.width * scale).rounded(),
            height: (image.size.height * scale).rounded()
        )
        return image.scaled(to: target)?.jpegData(compressionQuality: 0.85)
    }
}

// MARK: — Disk cache (raw responses, keyed by image hash)

enum IdentificationCache {
    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("IdentificationCache", isDirectory: true)
    }

    static func read(key: String) -> Data? {
        try? Data(contentsOf: self.directory.appendingPathComponent("\(key).json"))
    }

    static func write(key: String, data: Data) {
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        try? data.write(to: self.directory.appendingPathComponent("\(key).json"), options: .atomic)
    }
}
