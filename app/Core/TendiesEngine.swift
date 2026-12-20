//
//  TendiesEngine.swift
//  Ported from AirCard-iOS
//
//  Engine for parsing, extracting, and flashing PosterBoard .tendies wallpapers.
//

import UIKit
import Foundation
import ZIPFoundation
import SQLite3

public final class TendiesEngine {
    public static let shared = TendiesEngine()

    public static var tendiesStorageDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Tendies", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    // MARK: - Import & Parse

    public func importTendie(from sourceURL: URL) async throws -> TendieItem {
        let isSecurityScoped = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if isSecurityScoped {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let fileName = sourceURL.lastPathComponent
        let baseName = (fileName as NSString).deletingPathExtension
        let destinationURL = Self.tendiesStorageDirectory.appendingPathComponent(fileName)

        if sourceURL.standardizedFileURL.path != destinationURL.standardizedFileURL.path {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try? FileManager.default.removeItem(at: destinationURL)
            }
            do {
                try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
            } catch {
                let fileData = try Data(contentsOf: sourceURL)
                try fileData.write(to: destinationURL, options: .atomic)
            }
        }

        guard FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw NSError(
                domain: "TendiesEngine",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: localized("Failed to store wallpaper file at %@", destinationURL.path)]
            )
        }

        // Staging extraction to inspect contents
        let tempExtractDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tendie_inspect_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempExtractDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempExtractDir)
        }

        try FileManager.default.unzipItem(at: destinationURL, to: tempExtractDir)

        // Analyze file structure
        var isContainer = false
        var unsafeContainer = false
        var descriptorCount = 0
        var posterType: TendiePosterType = .collections

        let fileManager = FileManager.default
        let enumerator = fileManager.enumerator(
            at: tempExtractDir,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )

        var candidateImages: [(url: URL, score: Int)] = []

        while let itemURL = enumerator?.nextObject() as? URL {
            let pathLower = itemURL.path.lowercased()
            let nameLower = itemURL.lastPathComponent.lowercased()

            if pathLower.contains("__macosx") || nameLower == ".ds_store" {
                continue
            }

            if pathLower.contains("/container/") || pathLower.hasSuffix("/container") {
                isContainer = true
                if nameLower.contains("pbfposterextensiondatastoresqlitedatabase.sqlite3") {
                    unsafeContainer = true
                }
            }

            // Image discovery
            let ext = itemURL.pathExtension.lowercased()
            if ["heic", "png", "jpg", "jpeg"].contains(ext) {
                var score = 10
                if pathLower.contains("proxy") || pathLower.contains("adjusted") {
                    score += 90
                } else if pathLower.contains("background") || pathLower.contains("settling") {
                    score += 70
                } else if pathLower.contains("preview") || pathLower.contains("thumb") {
                    score += 50
                } else if pathLower.contains("asset.resource") {
                    score += 40
                }
                candidateImages.append((itemURL, score))
            }
        }

        // Use findDescriptorsWithExtensions to get accurate descriptor count and poster type
        let foundDescriptors = findDescriptorsWithExtensions(in: tempExtractDir, defaultExt: "com.apple.WallpaperKit.CollectionsPoster")
        descriptorCount = foundDescriptors.count

        if let first = foundDescriptors.first {
            if first.ext == "com.apple.MercuryPoster" || first.ext == "com.apple.Posters.MercuryPosterApp" {
                posterType = .mercury
            } else if first.ext == "com.apple.PhotosUIPrivate.PhotosPosterProvider" {
                posterType = .suggestedPhotos
            } else {
                posterType = isContainer ? .container : .collections
            }
        } else {
            posterType = isContainer ? .container : .collections
        }

        // Pick best preview image
        candidateImages.sort { $0.score > $1.score }
        var previewData: Data? = nil

        for candidate in candidateImages {
            if let img = UIImage(contentsOfFile: candidate.url.path) {
                let thumb = self.downsample(image: img, maxDimension: 600)
                if let jpeg = thumb.jpegData(compressionQuality: 0.85) {
                    previewData = jpeg
                    break
                }
            }
        }

        return TendieItem(
            name: baseName,
            fileName: fileName,
            relativePath: fileName,
            isContainer: isContainer,
            unsafeContainer: unsafeContainer,
            descriptorCount: descriptorCount,
            posterType: posterType,
            previewImageData: previewData,
            dateImported: Date(),
            isSelected: true
        )
    }

    // MARK: - Downsample Thumbnail

    private func downsample(image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let maxSide = max(size.width, size.height)
        guard maxSide > maxDimension else { return image }

        let scale = maxDimension / maxSide
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)

        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    // MARK: - Auto-detect PosterBoard Container

    /// Finds the data container of `com.apple.PosterBoard`.
    /// Blocks until done; call it off the main thread.
    ///
    /// On iOS, `.com.apple.mobile_container_manager.metadata.plist` is usually
    /// root-only (`0600`) and unreadable from a `mobile` process, so detection
    /// prefers PosterBoard's own files and directories (`PRBPosterExtensionDataStore`,
    /// preferences and caches) and falls back to readable metadata plists.
    public func detectPosterBoardContainer() throws -> String {
        let primaryRoot = "\(HotdogFS.containersRoot)/Data/Application"
        if let found = try Self.findPosterBoardContainer(
            in: primaryRoot,
            list: { try HotdogFS.shared.list($0) },
            isDirectory: { HotdogFS.shared.isDirectory($0) },
            pathExists: { HotdogFS.shared.pathExists($0) },
            readFile: { path in
                guard HotdogFS.shared.isReadable(path) else { return nil }
                return try? HotdogFS.shared.read(path)
            }
        ) {
            return found
        }

        let fallbackRoots = [
            "\(HotdogFS.containersRoot)/Data/System",
            "\(HotdogFS.containersRoot)/Data/InternalDaemon",
        ]
        for root in fallbackRoots where HotdogFS.shared.isDirectory(root) {
            if let found = try? Self.findPosterBoardContainer(
                in: root,
                list: { try HotdogFS.shared.list($0) },
                isDirectory: { HotdogFS.shared.isDirectory($0) },
                pathExists: { HotdogFS.shared.pathExists($0) },
                readFile: { path in
                    guard HotdogFS.shared.isReadable(path) else { return nil }
                    return try? HotdogFS.shared.read(path)
                }
            ) {
                return found
            }
        }

        throw NSError(
            domain: "TendiesEngine",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: localized("No container of com.apple.PosterBoard was found under %@.", primaryRoot)]
        )
    }

    static func findPosterBoardContainer(
        in root: String,
        list: (String) throws -> [HotdogEntry],
        isDirectory: (String) -> Bool,
        pathExists: (String) -> Bool,
        readFile: (String) -> Data?
    ) throws -> String? {
        let directories = try list(root).filter(\.isDirectory)

        // 1. Highest-confidence structural signature unique to com.apple.PosterBoard.
        for entry in directories {
            if isDirectory("\(entry.path)/Library/Application Support/PRBPosterExtensionDataStore") {
                return entry.path
            }
        }

        // 2. Secondary PosterBoard-specific preference/cache paths.
        let secondaryFiles = [
            "Library/Preferences/com.apple.PosterBoard.plist",
            "Library/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist",
        ]
        let secondaryDirs = [
            "Library/Caches/com.apple.PosterBoard",
            "Library/Application Support/com.apple.PosterBoard",
        ]
        for entry in directories {
            if secondaryFiles.contains(where: { pathExists("\(entry.path)/\($0)") }) ||
               secondaryDirs.contains(where: { isDirectory("\(entry.path)/\($0)") }) {
                return entry.path
            }
        }

        // 3. Fallback to container manager metadata when readable.
        for entry in directories {
            let metadata = "\(entry.path)/.com.apple.mobile_container_manager.metadata.plist"
            guard let data = readFile(metadata),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let identifier = plist["MCMMetadataIdentifier"] as? String else { continue }
            if identifier == "com.apple.PosterBoard" {
                return entry.path
            }
        }

        return nil
    }

    // MARK: - Flash Tendies to Device

    public func flashTendies(
        items: [TendieItem],
        containerPath: String,
        resetProtections: Bool,
        log: @escaping (String) -> Void,
        progress: @escaping (Double) -> Void
    ) async throws {
        guard !items.isEmpty else {
            log(localized("⚠️ No wallpapers selected to flash"))
            return
        }

        let normalizedContainer = try Self.normalizedContainerPath(containerPath)

        let majorVer = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        let defaultStructureVersion = (majorVer <= 16) ? "59" : "61"
        let useConfigurations = majorVer >= Self.configurationMinimumMajorVersion
        let storeRoot = "\(normalizedContainer)/Library/Application Support/PRBPosterExtensionDataStore"
        // Every structure version the device already has receives the
        // descriptors; a device without any gets the default for its iOS release.
        let structureVersions: [String]
        if HotdogFS.shared.pathExists(storeRoot) {
            let versions = try HotdogFS.shared.list(storeRoot)
                .filter { $0.isDirectory && Int($0.name) != nil }
                .map(\.name)
            structureVersions = versions.isEmpty ? [defaultStructureVersion] : versions
        } else {
            structureVersions = [defaultStructureVersion]
        }

        // PosterBoard indexes every poster by UUID while it loads the data
        // store and traps when it meets the same UUID twice. Earlier versions
        // wrote a second copy of every descriptor into the modern extension
        // folders, and PosterBoard cannot start with those in place.
        let duplicates = try Self.findDuplicateDescriptors(
            in: storeRoot,
            list: { try HotdogFS.shared.list($0) },
            isDirectory: { HotdogFS.shared.isDirectory($0) }
        )
        guard duplicates.isEmpty else {
            throw NSError(
                domain: "TendiesEngine",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: localized("PosterBoard still holds %lld duplicate descriptor(s) from an earlier flash; remove them before flashing again.", duplicates.count)]
            )
        }

        log(localized("🚀 Starting PosterBoard injection into %@", normalizedContainer))
        log(localized("ℹ️ Target PosterBoard structure version(s): %@ (iOS %lld)", structureVersions.joined(separator: ", "), majorVer))
        if useConfigurations {
            log(localized("ℹ️ Installing as user configurations (iOS %lld)", majorVer))
        }

        let templates = useConfigurations ? try Self.instanceTemplates() : []
        let destinationFolder = useConfigurations ? "configurations" : "descriptors"
        var registrations: [PosterRegistration] = []
        let totalItems = Double(items.count)

        for (itemIndex, item) in items.enumerated() {
            log(localized("\n📦 [%lld/%lld] Processing '%@'…", itemIndex + 1, items.count, item.name))

            let tempStageDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tendie_flash_\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempStageDir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: tempStageDir)
            }

            do {
                try FileManager.default.unzipItem(at: item.fileURL, to: tempStageDir)
            } catch {
                log(localized("❌ Failed to extract '%@'", item.name))
                continue
            }

            log(localized("  🖼 Locating wallpaper descriptors…"))
            let descriptors = findDescriptorsWithExtensions(in: tempStageDir, defaultExt: item.posterType.extensionBundleId)
            guard !descriptors.isEmpty else {
                throw NSError(
                    domain: "TendiesEngine",
                    code: 7,
                    userInfo: [NSLocalizedDescriptionKey: localized("No wallpaper descriptors found in '%@'", item.name)]
                )
            }
            log(localized("  ✨ Found %lld descriptor(s) to install", descriptors.count))

            for (descIndex, descItem) in descriptors.enumerated() {
                let targetUUID = UUID().uuidString.uppercased()
                let randomizedID = Int.random(in: 10000...99999)
                log(localized("  [%lld/%lld] Descriptor %@ for %@…", descIndex + 1, descriptors.count, targetUUID, descItem.ext))

                // Update plist identifiers for templates/videos without suggestionMetadata
                updatePlistIdentifiers(in: descItem.url, randomizedID: randomizedID)

                // The descriptor goes into the extension folder it was packaged
                // for, and nowhere else: a wallpaper UUID exists once per data
                // store, and a second copy under another extension folder makes
                // PosterBoard trap in +[PFPosterCollection postersByUUID:].
                for version in structureVersions {
                    let parentDir = "\(storeRoot)/\(version)/Extensions/\(descItem.ext)/\(destinationFolder)"
                    try injectDescriptorFolder(
                        folderURL: descItem.url,
                        targetParentDir: parentDir,
                        destName: targetUUID,
                        log: log
                    )
                    if useConfigurations {
                        try addInstanceTemplates(templates, toConfigurationAt: "\(parentDir)/\(targetUUID)")
                    }
                }

                if useConfigurations {
                    registrations.append(PosterRegistration(
                        uuid: targetUUID,
                        providerID: descItem.ext,
                        roleID: Self.roleID(ofDescriptorAt: descItem.url)
                    ))
                }
            }

            progress(Double(itemIndex + 1) / (totalItems + 1))
        }

        if useConfigurations {
            for version in structureVersions {
                let databasePath = "\(storeRoot)/\(version)/\(Self.dataStoreDatabaseName)"
                try Self.registerPosters(registrations, inDatabaseAt: databasePath)
                log(localized("  🗂 Registered %lld wallpaper(s) in %@", registrations.count, databasePath))
            }
        }

        if resetProtections {
            // Force a PosterBoard cache refresh and a file protections reset.
            log(localized("\n🔄 Forcing PosterBoard cache refresh and file protections reset…"))
            let containerPref = "\(normalizedContainer)/Library/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist"
            try Self.stageFileProtectionReset(in: containerPref)
            log(localized("  Written %@", containerPref))

            // The system daemon looks the same preferences up in the global domain.
            let mobilePref = "\(HotdogFS.libraryRoot)/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist"
            try Self.stageFileProtectionReset(in: mobilePref)
            log(localized("  Written %@", mobilePref))
            log(localized("✅ PosterBoard preferences staged for reload"))
        }

        progress(1.0)
        log(localized("\n🎉 All wallpapers injected successfully! Open Lock Screen settings or long-press lockscreen to choose your new wallpaper."))
    }

    // MARK: - Duplicate Descriptors

    /// The extension folder a descriptor is packaged for, and the folder
    /// earlier versions wrote a second copy of it into.
    static let mirroredExtensions: [(own: String, mirror: String)] = [
        ("com.apple.WallpaperKit.CollectionsPoster", "com.apple.Posters.CollectionsPosterApp"),
        ("com.apple.MercuryPoster", "com.apple.Posters.MercuryPosterApp"),
    ]

    static func normalizedContainerPath(_ containerPath: String) throws -> String {
        var normalized = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasSuffix("/") {
            normalized = String(normalized.dropLast())
        }
        guard !normalized.isEmpty else {
            throw NSError(
                domain: "TendiesEngine",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: localized("PosterBoard Container path is required.")]
            )
        }
        return normalized
    }

    /// Finds descriptors that exist twice under one structure version: once in
    /// the extension folder they belong to and once in its mirror. Returns the
    /// paths of the mirrored copies.
    static func findDuplicateDescriptors(
        in storeRoot: String,
        list: (String) throws -> [HotdogEntry],
        isDirectory: (String) -> Bool,
        mirroredExtensions: [(own: String, mirror: String)] = TendiesEngine.mirroredExtensions
    ) throws -> [String] {
        guard isDirectory(storeRoot) else { return [] }
        let versions = try list(storeRoot)
            .filter { $0.isDirectory && Int($0.name) != nil }
            .map(\.name)
        var duplicates: [String] = []
        for version in versions {
            for pair in mirroredExtensions {
                let ownDir = "\(storeRoot)/\(version)/Extensions/\(pair.own)/descriptors"
                let mirrorDir = "\(storeRoot)/\(version)/Extensions/\(pair.mirror)/descriptors"
                guard isDirectory(ownDir), isDirectory(mirrorDir) else { continue }
                let own = Set(try list(ownDir).filter(\.isDirectory).map(\.name))
                for entry in try list(mirrorDir) where entry.isDirectory && own.contains(entry.name) {
                    duplicates.append(entry.path)
                }
            }
        }
        return duplicates
    }

    /// Removes the second copies earlier versions wrote next to a descriptor,
    /// so PosterBoard can load its data store again. Returns how many were
    /// removed.
    @discardableResult
    public func removeDuplicateDescriptors(containerPath: String, log: @escaping (String) -> Void) throws -> Int {
        let normalizedContainer = try Self.normalizedContainerPath(containerPath)
        let storeRoot = "\(normalizedContainer)/Library/Application Support/PRBPosterExtensionDataStore"
        log(localized("🔍 Looking for duplicate descriptors in %@", storeRoot))
        let duplicates = try Self.findDuplicateDescriptors(
            in: storeRoot,
            list: { try HotdogFS.shared.list($0) },
            isDirectory: { HotdogFS.shared.isDirectory($0) }
        )
        for path in duplicates {
            try HotdogFS.shared.remove(path)
            log(localized("  🗑 Removed %@", path))
        }
        if duplicates.isEmpty {
            log(localized("✅ No duplicate descriptors found"))
        } else {
            log(localized("✅ Removed %lld duplicate descriptor(s)", duplicates.count))
        }
        return duplicates.count
    }

    // MARK: - User Configurations

    /// The first iOS release that rebuilds the `descriptors` folders whenever
    /// PosterBoard refreshes an extension, which discards injected wallpapers.
    /// From there on a wallpaper only survives as something the user owns: a
    /// configuration folder plus its rows in the data store's database.
    static let configurationMinimumMajorVersion = 26

    static let dataStoreDatabaseName = "PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3"

    static let defaultRoleID = "PRPosterRoleLockScreen"

    /// The instance files every configuration carries. They are bundled with
    /// the app so a wallpaper that was packaged without them still loads.
    static let instanceTemplateNames = [
        "com.apple.posterkit.provider.instance.quickActions.plist",
        "com.apple.posterkit.provider.instance.renderingConfiguration.plist",
        "com.apple.posterkit.provider.instance.titleStyleConfiguration.plist",
    ]

    /// A wallpaper the user owns: a configuration folder and the rows that
    /// name it in the data store's database.
    struct PosterRegistration: Equatable {
        let uuid: String
        let providerID: String
        let roleID: String
    }

    enum SQLiteValue {
        case integer(Int)
        case text(String)
    }

    /// The role a descriptor plays, read from its role identifier file.
    static func roleID(ofDescriptorAt url: URL) -> String {
        let file = url.appendingPathComponent("com.apple.posterkit.role.identifier")
        guard let content = try? String(contentsOf: file, encoding: .utf8) else {
            return defaultRoleID
        }
        let role = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return role.isEmpty ? defaultRoleID : role
    }

    /// The instance files as they ship with the app.
    static func instanceTemplates(in bundle: Bundle = .main) throws -> [(name: String, data: Data)] {
        try instanceTemplateNames.map { name in
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            guard let url = bundle.url(forResource: base, withExtension: ext) else {
                throw NSError(
                    domain: "TendiesEngine",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: localized("Missing bundled file %@", name)]
                )
            }
            return (name, try Data(contentsOf: url))
        }
    }

    /// Puts the instance files into every version of a configuration that was
    /// just copied into the data store.
    private func addInstanceTemplates(_ templates: [(name: String, data: Data)], toConfigurationAt path: String) throws {
        let versionsPath = "\(path)/versions"
        guard HotdogFS.shared.isDirectory(versionsPath) else {
            throw NSError(
                domain: "TendiesEngine",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: localized("Configuration %@ has no versions folder", path)]
            )
        }
        for version in try HotdogFS.shared.list(versionsPath) where version.isDirectory {
            for template in templates {
                try HotdogFS.shared.write("\(version.path)/\(template.name)", data: template.data)
            }
        }
    }

    private static func databaseError(path: String, message: String) -> NSError {
        NSError(
            domain: "TendiesEngine",
            code: 5,
            userInfo: [NSLocalizedDescriptionKey: localized("PosterBoard database %@: %@", path, message)]
        )
    }

    /// Makes the posters the user's own wallpapers in the data store's SQLite
    /// database, and leaves the last poster of each role as the selected one,
    /// which is the wallpaper PosterBoard shows.
    static func registerPosters(_ posters: [PosterRegistration], inDatabaseAt path: String) throws {
        guard !posters.isEmpty else { return }

        var database: OpaquePointer?
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(database)
            throw databaseError(path: path, message: message)
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 5000)

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        /// Runs one statement and returns the first column of its first row.
        func run(_ sql: String, _ parameters: [SQLiteValue] = []) throws -> Int? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
                throw databaseError(path: path, message: String(cString: sqlite3_errmsg(database)))
            }
            defer { sqlite3_finalize(statement) }
            for (index, parameter) in parameters.enumerated() {
                let position = Int32(index + 1)
                switch parameter {
                case .integer(let value):
                    sqlite3_bind_int64(statement, position, sqlite3_int64(value))
                case .text(let value):
                    sqlite3_bind_text(statement, position, value, -1, transient)
                }
            }
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                return Int(sqlite3_column_int64(statement, 0))
            case SQLITE_DONE:
                return nil
            default:
                throw databaseError(path: path, message: String(cString: sqlite3_errmsg(database)))
            }
        }

        try run("BEGIN IMMEDIATE")
        do {
            guard let sequence = try run("SELECT seq FROM sqlite_sequence WHERE name = 'poster'") else {
                throw databaseError(path: path, message: "no poster sequence")
            }
            var nextPosterID = sequence
            for poster in posters {
                // PosterBoard keeps one selected poster per role.
                try run("DELETE FROM posterAttributes WHERE roleId = ? AND attributeIdentifier = 'SELECTED' AND attributePayload = 1",
                        [.text(poster.roleID)])
                nextPosterID += 1
                try run("INSERT INTO poster (posterId, UUID, providerId) VALUES (?, ?, ?)",
                        [.integer(nextPosterID), .text(poster.uuid), .text(poster.providerID)])

                let now = Date().timeIntervalSince1970
                let usage = "{\"creationDate\":\(now),\"extensionAvailable\":true,\"attributeType\":\"PRPosterRoleAttributeTypeUsageMetadata\",\"lastActivatedDate\":\(now + 0.0001),\"lastSelectedDate\":\(now + 0.00001)}"
                try run("INSERT INTO posterAttributes (posterUUID, roleId, attributeIdentifier, attributePayload) VALUES (?, ?, ?, ?)",
                        [.text(poster.uuid), .text(poster.roleID), .text("SELECTED"), .text("1")])
                try run("INSERT INTO posterAttributes (posterUUID, roleId, attributeIdentifier, attributePayload) VALUES (?, ?, ?, ?)",
                        [.text(poster.uuid), .text(poster.roleID), .text("PRPosterRoleAttributeTypeUsageMetadata"), .text(usage)])

                let highestSortKey = try run("SELECT MAX(roleSortKey) FROM posterRoleMembership WHERE roleId = ?",
                                             [.text(poster.roleID)]) ?? nextPosterID
                try run("INSERT INTO posterRoleMembership (posterUUID, roleId, roleSortKey) VALUES (?, ?, ?)",
                        [.text(poster.uuid), .text(poster.roleID), .integer(highestSortKey + 1)])
            }
            try run("UPDATE sqlite_sequence SET seq = ? WHERE name = 'poster'", [.integer(nextPosterID)])
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    // MARK: - PosterBoard Preferences

    /// The preferences file with `PBF_RESET_FILE_PROTECTIONS` set, leaving
    /// every other key as the device has it. `existing` is the file's current
    /// contents, or nil when the device has no such file yet.
    static func preferencesBySettingFileProtectionReset(in existing: Data?, path: String) throws -> Data {
        var preferences: [String: Any] = [:]
        if let existing {
            guard let plist = try PropertyListSerialization.propertyList(from: existing, options: [], format: nil) as? [String: Any] else {
                throw NSError(
                    domain: "TendiesEngine",
                    code: 8,
                    userInfo: [NSLocalizedDescriptionKey: localized("%@ is not a preferences dictionary", path)]
                )
            }
            preferences = plist
        }
        preferences["PBF_RESET_FILE_PROTECTIONS"] = true
        return try PropertyListSerialization.data(fromPropertyList: preferences, format: .binary, options: 0)
    }

    /// Sets `PBF_RESET_FILE_PROTECTIONS` in a PosterBoard preferences file on
    /// the device.
    static func stageFileProtectionReset(in path: String) throws {
        let existing: Data?
        if HotdogFS.shared.pathExists(path) {
            guard HotdogFS.shared.isReadable(path) else {
                throw NSError(
                    domain: "TendiesEngine",
                    code: 9,
                    userInfo: [NSLocalizedDescriptionKey: localized("Cannot read %@", path)]
                )
            }
            existing = try HotdogFS.shared.read(path)
        } else {
            existing = nil
        }
        try HotdogFS.shared.write(path, data: try preferencesBySettingFileProtectionReset(in: existing, path: path))
    }

    // MARK: - Plist Identifier Randomization (Matches Nugget implementation)

    func updatePlistIdentifiers(in folderURL: URL, randomizedID: Int) {
        // If suggestion metadata exists, the descriptor is pre-packaged with matching
        // descriptorIdentifier and wallpaper identifiers (e.g. 7400.DYNAMIC <-> 7400).
        // Randomizing only Wallpaper.plist desynchronizes PosterKit's suggestion lookup!
        let suggestionMetadataURL = folderURL.appendingPathComponent("com.apple.posterkit.provider.identifierURL.suggestionMetadata.plist")
        if FileManager.default.fileExists(atPath: suggestionMetadataURL.path) {
            return
        }

        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        while let fileURL = enumerator.nextObject() as? URL {
            let fileName = fileURL.lastPathComponent

            if fileName == "com.apple.posterkit.provider.descriptor.identifier" {
                // IMPORTANT: ONLY randomize if the file content is a pure integer!
                // For extensions like Mercury, Unity, Kaleidoscope, descriptor identifiers are
                // required string symbols (e.g. "v6x.colorA", "Unity2025")!
                // Overwriting them breaks extension lookup!
                if let content = try? String(contentsOf: fileURL, encoding: .utf8),
                   let _ = Int(content.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    try? "\(randomizedID)".data(using: .utf8)?.write(to: fileURL)
                }
            } else if fileName == "com.apple.posterkit.provider.contents.userInfo" {
                if let data = try? Data(contentsOf: fileURL),
                   var plist = (try? PropertyListSerialization.propertyList(from: data, options: .mutableContainers, format: nil)) as? [String: Any],
                   plist["wallpaperRepresentingIdentifier"] != nil {
                    plist["wallpaperRepresentingIdentifier"] = randomizedID
                    if let updated = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0) {
                        try? updated.write(to: fileURL)
                    }
                }
            } else if fileName.hasSuffix("Wallpaper.plist") {
                if let data = try? Data(contentsOf: fileURL),
                   var plist = (try? PropertyListSerialization.propertyList(from: data, options: .mutableContainers, format: nil)) as? [String: Any] {
                    plist["identifier"] = randomizedID
                    if let updated = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0) {
                        try? updated.write(to: fileURL)
                    }
                }
            }
        }
    }

    // MARK: - Folder Injector Helper

    private func injectDescriptorFolder(
        folderURL: URL,
        targetParentDir: String,
        destName: String,
        log: @escaping (String) -> Void
    ) throws {
        log(localized("  📦 Injecting '%@' into %@…", destName, targetParentDir))
        try HotdogFS.shared.copyTree(from: folderURL, to: "\(targetParentDir)/\(destName)", skipping: Self.isArchiveLitter)
    }

    /// Entries an archive carries for the Mac that made it. They belong to no
    /// descriptor, and PosterBoard reaps them from the data store anyway.
    static func isArchiveLitter(_ name: String) -> Bool {
        name == "__MACOSX" || name == ".DS_Store" || name.hasPrefix("._")
    }

    // MARK: - Find Descriptors With Targeted Extensions

    func isDescriptorFolder(_ url: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return false }
        let name = url.lastPathComponent
        if name.hasPrefix(".") || name == "__MACOSX" { return false }

        // Must not be the container root or Library itself
        let ignoredNames: Set<String> = [
            "container", "library", "application support", "prbposterextensiondatastore",
            "extensions", "descriptors", "ordered-descriptors",
            "mercury-descriptors", "mercurydescriptors", "video-descriptors", "videodescriptors"
        ]
        if ignoredNames.contains(name.lowercased()) {
            return false
        }

        // 1. Has "versions" directory
        let versions = url.appendingPathComponent("versions")
        if fm.fileExists(atPath: versions.path) { return true }

        // 2. Has "providerInfo.plist"
        let providerInfo = url.appendingPathComponent("providerInfo.plist")
        if fm.fileExists(atPath: providerInfo.path) { return true }

        // 3. Has "com.apple.posterkit.provider.descriptor.identifier"
        let descId = url.appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier")
        if fm.fileExists(atPath: descId.path) { return true }

        // 4. Has "Wallpaper.plist"
        let wallpaper = url.appendingPathComponent("Wallpaper.plist")
        if fm.fileExists(atPath: wallpaper.path) { return true }

        // 5. Ends with .wallpaper
        if url.pathExtension.lowercased() == "wallpaper" { return true }

        return false
    }

    func determineExtension(for folderURL: URL, defaultExt: String) -> String {
        let pathLower = folderURL.path.lowercased()

        // 1. Check path components for .../Extensions/<bundleID>/descriptors/<desc>
        let components = folderURL.pathComponents
        for i in 0..<components.count {
            if components[i].lowercased() == "extensions", i + 1 < components.count {
                let cand = components[i + 1]
                if cand.contains(".") {
                    return cand
                }
            }
            if components[i].lowercased() == "descriptors", i > 0 {
                let cand = components[i - 1]
                if cand.contains(".") && !cand.lowercased().contains("store") {
                    return cand
                }
            }
        }

        // 2. Check metadata inside suggestionMetadata.plist if present
        let metadataURL = folderURL.appendingPathComponent("com.apple.posterkit.provider.identifierURL.suggestionMetadata.plist")
        if let data = try? Data(contentsOf: metadataURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let objects = plist["$objects"] as? [Any] {
            for obj in objects {
                if let str = obj as? String {
                    if str.hasPrefix("com.apple.") && str.contains("Poster") {
                        return str
                    }
                }
            }
        }

        // 3. Check descriptor identifier content (e.g. "v6x.colorA" or "v5..." -> Mercury)
        let descIdURL = folderURL.appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier")
        if let descId = try? String(contentsOf: descIdURL, encoding: .utf8) {
            let trimmed = descId.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("v6") || trimmed.hasPrefix("v5") || trimmed.hasPrefix("v4") || trimmed.contains(".color") {
                return "com.apple.MercuryPoster"
            }
        }

        // 4. Path string hints
        if pathLower.contains("mercury") {
            return "com.apple.MercuryPoster"
        }
        if pathLower.contains("video") || pathLower.contains("photo") {
            return "com.apple.PhotosUIPrivate.PhotosPosterProvider"
        }
        if pathLower.contains("collection") || pathLower.contains("wallpaperkit") {
            return "com.apple.WallpaperKit.CollectionsPoster"
        }
        if pathLower.contains("kaleidoscope") {
            return "com.apple.Posters.KaleidoscopePosterApp.KaleidoscopePoster"
        }
        if pathLower.contains("unity") {
            return "com.apple.Posters.UnityPosterApp.UnityPosterExtension"
        }

        return defaultExt
    }

    public func findDescriptorsWithExtensions(in rootURL: URL, defaultExt: String) -> [(ext: String, url: URL)] {
        let fileManager = FileManager.default
        var results: [(ext: String, url: URL)] = []

        if isDescriptorFolder(rootURL) {
            let ext = determineExtension(for: rootURL, defaultExt: defaultExt)
            return [(ext: ext, url: rootURL)]
        }

        // Recursive traversal to discover all descriptor directories
        guard let enumerator = fileManager.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        while let itemURL = enumerator.nextObject() as? URL {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: itemURL.path, isDirectory: &isDir), isDir.boolValue else { continue }
            if itemURL.lastPathComponent.hasPrefix(".") || itemURL.lastPathComponent == "__MACOSX" {
                enumerator.skipDescendants()
                continue
            }

            if isDescriptorFolder(itemURL) {
                let ext = determineExtension(for: itemURL, defaultExt: defaultExt)
                results.append((ext: ext, url: itemURL))
                enumerator.skipDescendants() // Do not look for nested descriptors inside a descriptor folder
            }
        }

        return results
    }
}
