import Foundation
import OSLog
import SwiftData
import UIKit

/// Persistence for the user's real collection: SwiftData for metadata,
/// JPEG files on disk for images (never blobs in the DB — see plan §4.2).
@MainActor
enum CardStore {
    private static let logger = Logger(subsystem: "com.nobleinnovations.noble", category: "store")

    // MARK: — Container

    static let container: ModelContainer = {
        do {
            return try ModelContainer(for: CardEntity.self)
        } catch {
            // A corrupt store on a prototype shouldn't brick the app: start fresh.
            assertionFailure("SwiftData container failed: \(error)")
            let config = ModelConfiguration(isStoredInMemoryOnly: true)
            return try! ModelContainer(for: CardEntity.self, configurations: config)
        }
    }()

    static var context: ModelContext {
        container.mainContext
    }

    // MARK: — Queries

    static func fetchAll() -> [CardEntity] {
        let descriptor = FetchDescriptor<CardEntity>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        return (try? self.context.fetch(descriptor)) ?? []
    }

    static func count() -> Int {
        (try? self.context.fetchCount(FetchDescriptor<CardEntity>())) ?? 0
    }

    static func insert(_ entity: CardEntity) {
        self.context.insert(entity)
        try? self.context.save()
    }

    /// Capture ids already persisted this session. `CardStore` is
    /// `@MainActor`, so the contains/insert check below is atomic (no
    /// `await` splits it) — two `.task` invocations for the same capture
    /// produce exactly one row. This survives SwiftUI view re-mounts
    /// (unlike a `@State` flag, which resets with the new view identity).
    private static var persistedCaptureIDs: Set<UUID> = []

    /// True once `persistCapture` has saved this capture — lets the caller
    /// skip the heavy processing work entirely on a re-fired `.task`.
    static func hasPersisted(captureID: UUID) -> Bool {
        self.persistedCaptureIDs.contains(captureID)
    }

    /// Idempotent persistence for one capture. The `build` closure creates
    /// the entity (and writes its image files); it runs only on the first
    /// call for a given `captureID`. Returns the persisted entity, or `nil`
    /// if this capture was already saved (caller should not re-run completion
    /// — the winning call already did). Rethrows whatever `build` throws,
    /// without marking the capture persisted, so a failed save can retry.
    @discardableResult
    static func persistCapture(captureID: UUID, build: () throws -> CardEntity) rethrows -> CardEntity? {
        guard !self.persistedCaptureIDs.contains(captureID) else {
            self.logger.info("persistCapture: skipped duplicate for capture \(captureID, privacy: .public)")
            return nil
        }
        let entity = try build()
        self.persistedCaptureIDs.insert(captureID)
        self.context.insert(entity)
        try? self.context.save()
        self.logger.info(
            "persistCapture: inserted card \(entity.id, privacy: .public) (total \(self.count(), privacy: .public))"
        )
        return entity
    }

    static func delete(_ entity: CardEntity) {
        let assetDir = self.assetsDirectory(for: entity.id)
        self.context.delete(entity)
        try? self.context.save()
        try? FileManager.default.removeItem(at: assetDir)
    }

    // MARK: — Image files

    /// `Application Support/CardAssets/<uuid>/` — survives app restarts,
    /// excluded from iCloud device backups of the prototype is fine for now.
    static func assetsDirectory(for id: UUID) -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        return base
            .appendingPathComponent("CardAssets", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Saves a JPEG and returns the path RELATIVE to Application Support,
    /// so the store survives container path changes between launches.
    @discardableResult
    static func saveImage(_ image: UIImage, name: String, cardID: UUID, quality: CGFloat = 0.88) throws -> String {
        let dir = self.assetsDirectory(for: cardID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = image.jpegData(compressionQuality: quality) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let url = dir.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        return "CardAssets/\(cardID.uuidString)/\(name)"
    }

    /// Saves a PNG (alpha preserved — used for the transparent card cutout)
    /// and returns its path relative to Application Support.
    @discardableResult
    static func saveImagePNG(_ image: UIImage, name: String, cardID: UUID) throws -> String {
        let dir = self.assetsDirectory(for: cardID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = image.pngData() else {
            throw CocoaError(.fileWriteUnknown)
        }
        let url = dir.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        return "CardAssets/\(cardID.uuidString)/\(name)"
    }

    @discardableResult
    static func saveData(_ data: Data, name: String, cardID: UUID) throws -> String {
        let dir = self.assetsDirectory(for: cardID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        return "CardAssets/\(cardID.uuidString)/\(name)"
    }

    static func imageURL(forRelativePath path: String) -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        return base.appendingPathComponent(path)
    }

    static func loadImage(relativePath: String?) -> UIImage? {
        guard let relativePath else { return nil }
        return UIImage(contentsOfFile: self.imageURL(forRelativePath: relativePath).path)
    }

    static func loadImageData(relativePath: String?) -> Data? {
        guard let relativePath else { return nil }
        return try? Data(contentsOf: self.imageURL(forRelativePath: relativePath))
    }
}
