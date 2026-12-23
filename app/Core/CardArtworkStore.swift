//
//  CardArtworkStore.swift
//  HotCards
//
//  Lazy thumbnail loading/caching for Wallet cards and full-resolution export
//  of official Apple Wallet card artwork to Photos or Files/Share Sheet.
//

import Foundation
import Photos
import UIKit
import ZIPFoundation

// MARK: - Official Card Artwork

struct OfficialCardArtwork {
    let assetName: String
    let rawData: Data
    let isPDF: Bool
    let image: UIImage

    /// Lossless PNG bytes suitable for saving to Photos or exporting as `.png`.
    func pngData() -> Data? {
        if !isPDF, assetName.lowercased().hasSuffix(".png") {
            return rawData
        }
        return image.pngData()
    }
}

enum CardArtworkSaveError: LocalizedError {
    case artworkUnavailable
    case photoLibraryDenied
    case encodingFailed
    case invalidPDF
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .artworkUnavailable:
            return localized("Official artwork is not available for this card on the device.")
        case .photoLibraryDenied:
            return localized("Photo Library access was denied. Enable Add Photos Only permission in Settings, or use Share / Save to Files.")
        case .encodingFailed:
            return localized("Failed to encode card artwork as PNG.")
        case .invalidPDF:
            return localized("Choose a readable, single-page PDF that opens without a password.")
        case .saveFailed(let detail):
            return localized("Failed to save card artwork: %@", detail)
        }
    }
}

// MARK: - Custom card artwork

enum CardSkinSource {
    case photo(UIImage)
    case pdf(Data)

    func prepare() throws -> (data: Data, isPDF: Bool, thumbnail: UIImage) {
        switch self {
        case .photo(let image):
            guard let png = ImageEngine.prepareCardImage(from: image) else {
                throw CardArtworkSaveError.encodingFailed
            }
            return (png, false, ImageEngine.normalizeAndDownsample(image, maxDimension: 512))
        case .pdf(let data):
            guard let thumbnail = ImageEngine.renderPDF(data, maxDimension: 512, asCard: true) else {
                throw CardArtworkSaveError.invalidPDF
            }
            return (data, true, thumbnail)
        }
    }
}

/// A card has one source file. The PNG path is shared with earlier versions.
struct CardSkinFiles {
    let png: URL
    let pdf: URL

    init(for cardId: String) {
        let safeId = cardId.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WalletCards", isDirectory: true)
            .appendingPathComponent("card_\(safeId)")
        png = base.appendingPathExtension("png")
        pdf = base.appendingPathExtension("pdf")
    }

    var source: URL? {
        [pdf, png].first { FileManager.default.fileExists(atPath: $0.path) }
    }

    func load(maxDimension: CGFloat) -> (image: UIImage, originalPDF: Data?)? {
        guard let url = source, let data = try? Data(contentsOf: url) else { return nil }
        if url == pdf {
            return ImageEngine.renderPDF(data, maxDimension: maxDimension, asCard: true).map { ($0, data) }
        }
        return ImageEngine.safeImageFromData(data, maxDimension: maxDimension).map { ($0, nil) }
    }

    func save(_ data: Data, isPDF: Bool) throws {
        let (target, old) = isPDF ? (pdf, png) : (png, pdf)
        let manager = FileManager.default
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
        if manager.fileExists(atPath: old.path) {
            do {
                try manager.removeItem(at: old)
            } catch {
                try? manager.removeItem(at: target)
                throw error
            }
        }
    }

    func remove() {
        for url in [png, pdf] {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

// MARK: - Pure Export & Reader Helpers

enum CardArtworkExporter {

    /// Builds a clean, filesystem-safe export filename such as
    /// `Visa Card - M6nDwZrk.png`.
    static func sanitizedFileName(title: String, cardId: String, fileExtension: String = "png") -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
            .union(.newlines)
            .union(.controlCharacters)
        let cleaned = title
            .components(separatedBy: forbidden)
            .joined(separator: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))

        let base = cleaned.isEmpty ? "Wallet Card" : String(cleaned.prefix(48))
        let shortId = String(
            cardId
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "+", with: "-")
                .prefix(8)
        )
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let stem = shortId.isEmpty ? base : "\(base) - \(shortId)"
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }

    /// Reads the best available official artwork asset inside `<passDir>` at full
    /// resolution (or downsampled when `maxDimension` is provided).
    static func readOfficialArtwork(
        passDir: String,
        maxDimension: CGFloat? = nil,
        exists: (String) -> Bool,
        read: (String) -> Data?
    ) -> OfficialCardArtwork? {
        for assetName in WalletPassClassifier.allArtworkAssetNames {
            let fullPath = "\(passDir)/\(assetName)"
            guard exists(fullPath), let data = read(fullPath), !data.isEmpty else { continue }
            let isPDF = assetName.lowercased().hasSuffix(".pdf")
            let image: UIImage?
            if isPDF {
                image = ImageEngine.renderPDF(data, maxDimension: maxDimension ?? 1536)
            } else if let maxDimension {
                image = ImageEngine.safeImageFromData(data, maxDimension: maxDimension)
            } else {
                image = UIImage(data: data)
            }
            if let image {
                return OfficialCardArtwork(assetName: assetName, rawData: data, isPDF: isPDF, image: image)
            }
        }
        return nil
    }

    /// Convenience overload for reading a local `.pkpass` directory URL (used in tests).
    static func readOfficialArtwork(in passDirectoryURL: URL, maxDimension: CGFloat? = nil) -> OfficialCardArtwork? {
        readOfficialArtwork(
            passDir: passDirectoryURL.path,
            maxDimension: maxDimension,
            exists: { FileManager.default.fileExists(atPath: $0) },
            read: { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
        )
    }

    /// Writes a single exported artwork file to a fresh temporary subdirectory
    /// so `UIActivityViewController` preserves the exact human-readable filename.
    static func writeTemporaryExportFile(fileName: String, data: Data) throws -> URL {
        let manager = FileManager.default
        let dir = manager.temporaryDirectory
            .appendingPathComponent("HotCardsExport_\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(fileName)
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// Packages multiple artwork files into a `.zip` archive in the temporary directory,
    /// automatically deduplicating any colliding filenames.
    static func buildArtworkArchive(
        entries: [(fileName: String, data: Data)],
        archiveName: String = "WalletCardsArtwork.zip"
    ) throws -> URL {
        let manager = FileManager.default
        let stageDir = manager.temporaryDirectory
            .appendingPathComponent("HotCardsArtworkStage_\(UUID().uuidString)", isDirectory: true)
        let outDir = manager.temporaryDirectory
            .appendingPathComponent("HotCardsArtworkZip_\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: stageDir, withIntermediateDirectories: true)
        try manager.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: stageDir) }

        var usedLowerNames: Set<String> = []
        for entry in entries {
            let uniqueName = deduplicatedFileName(entry.fileName, usedLowerNames: &usedLowerNames)
            let dest = stageDir.appendingPathComponent(uniqueName)
            try entry.data.write(to: dest, options: .atomic)
        }

        let zipURL = outDir.appendingPathComponent(archiveName)
        try manager.zipItem(at: stageDir, to: zipURL, shouldKeepParent: false, compressionMethod: .deflate)
        return zipURL
    }

    private static func deduplicatedFileName(_ name: String, usedLowerNames: inout Set<String>) -> String {
        if usedLowerNames.insert(name.lowercased()).inserted {
            return name
        }
        let ns = name as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            if usedLowerNames.insert(candidate.lowercased()).inserted {
                return candidate
            }
            counter += 1
        }
    }
}

// MARK: - Lazy Thumbnail Store & Cache

final class CardArtworkStore: @unchecked Sendable {

    static let shared = CardArtworkStore()

    private let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 48
        cache.totalCostLimit = 32 * 1024 * 1024 // 32 MB
        return cache
    }()

    private let stateLock = NSLock()
    private var installedAvailability: [String: Bool] = [:]
    private let accessLock = NSLock()
    private var didAttemptPassiveGrant = false

    private init() {}

    // MARK: - Synchronous Cache Reads (Zero-Flicker Scroll)

    func cachedThumbnail(cardId: String, hasCustomSkin: Bool) -> UIImage? {
        // A custom cache miss must trigger a disk read, even if the original is cached.
        thumbnailCache.object(forKey: hasCustomSkin ? customKey(cardId) : installedKey(cardId))
    }

    func cachedHasInstalledArtwork(cardId: String) -> Bool? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return installedAvailability[cardId]
    }

    func cacheCustomThumbnail(_ image: UIImage, for cardId: String) {
        thumbnailCache.setObject(image, forKey: customKey(cardId), cost: imageCost(image))
    }

    func invalidateCustom(for cardId: String) {
        thumbnailCache.removeObject(forKey: customKey(cardId))
    }

    func invalidateInstalled(for cardId: String) {
        thumbnailCache.removeObject(forKey: installedKey(cardId))
        stateLock.lock()
        installedAvailability.removeValue(forKey: cardId)
        stateLock.unlock()
    }

    func invalidateAllInstalled() {
        thumbnailCache.removeAllObjects()
        stateLock.lock()
        installedAvailability.removeAll()
        stateLock.unlock()
        accessLock.lock()
        didAttemptPassiveGrant = false
        accessLock.unlock()
    }

    func invalidateAll() {
        invalidateAllInstalled()
    }

    // MARK: - Async Lazy Display Loader

    /// Loads the thumbnail to display for a card off the main thread.
    /// Respects Swift concurrency cancellation when a card scrolls offscreen.
    func loadCardDisplay(
        cardId: String,
        hasCustomSkin: Bool,
        passRoot: String
    ) async -> (image: UIImage?, hasInstalledArtwork: Bool) {
        let task = Task.detached(priority: .utility) { () -> (UIImage?, Bool) in
            if Task.isCancelled { return (nil, false) }

            let hasInstalled = self.resolveInstalledAvailability(cardId: cardId, passRoot: passRoot)
            if Task.isCancelled { return (nil, hasInstalled) }

            if hasCustomSkin {
                if let cached = self.thumbnailCache.object(forKey: self.customKey(cardId)) {
                    return (cached, hasInstalled)
                }
                if let image = CardSkinFiles(for: cardId).load(maxDimension: 512)?.image,
                   !Task.isCancelled {
                    self.thumbnailCache.setObject(image, forKey: self.customKey(cardId), cost: self.imageCost(image))
                    return (image, hasInstalled)
                }
            }

            if Task.isCancelled { return (nil, hasInstalled) }

            if let cachedInstalled = self.thumbnailCache.object(forKey: self.installedKey(cardId)) {
                return (cachedInstalled, true)
            }

            guard hasInstalled else {
                return (nil, false)
            }

            let passDir = "\(passRoot)/\(cardId).pkpass"
            if let artwork = CardArtworkExporter.readOfficialArtwork(
                passDir: passDir,
                maxDimension: 512,
                exists: { HotdogFS.shared.pathExists($0) },
                read: { try? HotdogFS.shared.read($0) }
            ) {
                if !Task.isCancelled {
                    self.thumbnailCache.setObject(
                        artwork.image,
                        forKey: self.installedKey(cardId),
                        cost: self.imageCost(artwork.image)
                    )
                }
                return (artwork.image, true)
            }

            self.setInstalledAvailability(false, for: cardId)
            return (nil, false)
        }

        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Full-Resolution Official Artwork Read & Save

    /// Reads the untouched full-resolution official card artwork from the device's
    /// `.pkpass` bundle for downloading/exporting.
    func loadFullResolutionOfficialArtwork(cardId: String, passRoot: String) async -> OfficialCardArtwork? {
        await Task.detached(priority: .userInitiated) {
            _ = try? HotdogFS.shared.ensureAccess(passRoot)
            let passDir = "\(passRoot)/\(cardId).pkpass"
            guard HotdogFS.shared.isDirectory(passDir) else { return nil }
            let artwork = CardArtworkExporter.readOfficialArtwork(
                passDir: passDir,
                maxDimension: nil,
                exists: { HotdogFS.shared.pathExists($0) },
                read: { try? HotdogFS.shared.read($0) }
            )
            self.setInstalledAvailability(artwork != nil, for: cardId)
            return artwork
        }.value
    }

    /// Saves lossless PNG bytes directly to the user's Photo Library using
    /// `.addOnly` authorization so no full library read permission is requested.
    func savePNGToPhotoLibrary(_ pngData: Data) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw CardArtworkSaveError.photoLibraryDenied
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: pngData, options: nil)
            }, completionHandler: { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: CardArtworkSaveError.saveFailed(
                        error?.localizedDescription ?? localized("Unknown error")
                    ))
                }
            })
        }
    }

    // MARK: - Private Helpers

    private func resolveInstalledAvailability(cardId: String, passRoot: String) -> Bool {
        if let cached = cachedHasInstalledArtwork(cardId: cardId) {
            return cached
        }
        guard ensurePassiveAccessIfPossible(passRoot: passRoot) else {
            return false
        }
        let passDir = "\(passRoot)/\(cardId).pkpass"
        guard HotdogFS.shared.isDirectory(passDir) else {
            setInstalledAvailability(false, for: cardId)
            return false
        }
        let found = WalletPassClassifier.allArtworkAssetNames.contains { asset in
            HotdogFS.shared.pathExists("\(passDir)/\(asset)")
        }
        setInstalledAvailability(found, for: cardId)
        return found
    }

    private func ensurePassiveAccessIfPossible(passRoot: String) -> Bool {
        if HotdogFS.shared.isCovered(passRoot) {
            return true
        }
        accessLock.lock()
        defer { accessLock.unlock() }
        if HotdogFS.shared.isCovered(passRoot) {
            return true
        }
        guard !didAttemptPassiveGrant else { return false }
        didAttemptPassiveGrant = true
        guard HDHasCarrier() else { return false }
        return (try? HotdogFS.shared.ensureAccess(passRoot)) != nil
    }

    private func setInstalledAvailability(_ available: Bool, for cardId: String) {
        stateLock.lock()
        installedAvailability[cardId] = available
        stateLock.unlock()
    }

    private func customKey(_ cardId: String) -> NSString {
        "custom:\(cardId)" as NSString
    }

    private func installedKey(_ cardId: String) -> NSString {
        "installed:\(cardId)" as NSString
    }

    private func imageCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage {
            return cg.bytesPerRow * cg.height
        }
        return Int(image.size.width * image.size.height * 4)
    }
}
