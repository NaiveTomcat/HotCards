import XCTest
import UIKit
import ZIPFoundation
import SQLite3
@testable import HotCards

/// .tendies parsing: descriptor discovery, identifier randomisation and import.
final class TendiesEngineTests: XCTestCase {

    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workDir)
    }

    private func makeDescriptor(at url: URL, identifier: String = "1234", withWallpaperPlist: Bool = true) throws {
        try FileManager.default.createDirectory(at: url.appendingPathComponent("versions/0/contents"),
                                                withIntermediateDirectories: true)
        try identifier.write(to: url.appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier"),
                             atomically: true, encoding: .utf8)
        if withWallpaperPlist {
            let plist: [String: Any] = ["identifier": 1234, "other": "value"]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            try data.write(to: url.appendingPathComponent("Wallpaper.plist"))
        }
    }

    private func makePreview(_ url: URL) throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 800)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 800))
        }
        try image.jpegData(compressionQuality: 0.9)!.write(to: url)
    }

    func testDescriptorFolderDetection() throws {
        let engine = TendiesEngine.shared
        let descriptor = workDir.appendingPathComponent("12345678-ABCD-1234-ABCD-1234567890AB")
        try makeDescriptor(at: descriptor)
        XCTAssertTrue(engine.isDescriptorFolder(descriptor))

        for ignored in ["container", "Library", "Extensions", "descriptors", "__MACOSX"] {
            let url = workDir.appendingPathComponent(ignored)
            try FileManager.default.createDirectory(at: url.appendingPathComponent("versions"),
                                                    withIntermediateDirectories: true)
            XCTAssertFalse(engine.isDescriptorFolder(url), "\(ignored) is not a descriptor")
        }

        let found = engine.findDescriptorsWithExtensions(in: workDir, defaultExt: "default.ext")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.url.lastPathComponent, descriptor.lastPathComponent)
    }

    func testExtensionDetection() throws {
        let engine = TendiesEngine.shared

        let mercury = workDir.appendingPathComponent("Extensions/com.apple.MercuryPoster/descriptors/MERCURY-UUID")
        try makeDescriptor(at: mercury, identifier: "v6x.colorA", withWallpaperPlist: false)
        XCTAssertEqual(engine.determineExtension(for: mercury, defaultExt: "default.ext"), "com.apple.MercuryPoster")

        let collections = workDir.appendingPathComponent("Extensions/com.apple.WallpaperKit.CollectionsPoster/descriptors/UUID")
        try makeDescriptor(at: collections)
        XCTAssertEqual(engine.determineExtension(for: collections, defaultExt: "default.ext"),
                       "com.apple.WallpaperKit.CollectionsPoster")

        let bare = workDir.appendingPathComponent("BARE-UUID")
        try makeDescriptor(at: bare)
        XCTAssertEqual(engine.determineExtension(for: bare, defaultExt: "default.ext"), "default.ext")
    }

    func testIdentifierRandomisation() throws {
        let engine = TendiesEngine.shared
        let descriptor = workDir.appendingPathComponent("DESC")
        try makeDescriptor(at: descriptor)

        engine.updatePlistIdentifiers(in: descriptor, randomizedID: 7400)

        let identifier = try String(contentsOf: descriptor.appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier"),
                                    encoding: .utf8)
        XCTAssertEqual(identifier, "7400")
        let data = try Data(contentsOf: descriptor.appendingPathComponent("Wallpaper.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
        XCTAssertEqual(plist["identifier"] as? Int, 7400)
        XCTAssertEqual(plist["other"] as? String, "value")
    }

    func testSymbolicIdentifiersAreKept() throws {
        let engine = TendiesEngine.shared
        let descriptor = workDir.appendingPathComponent("MERCURY")
        try makeDescriptor(at: descriptor, identifier: "v6x.colorA", withWallpaperPlist: false)

        engine.updatePlistIdentifiers(in: descriptor, randomizedID: 7400)

        let identifier = try String(contentsOf: descriptor.appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier"),
                                    encoding: .utf8)
        XCTAssertEqual(identifier, "v6x.colorA", "Mercury identifiers are symbols, not numbers")
    }

    func testPrepackagedDescriptorsAreNotTouched() throws {
        let engine = TendiesEngine.shared
        let descriptor = workDir.appendingPathComponent("PREPACKAGED")
        try makeDescriptor(at: descriptor)
        let metadata: [String: Any] = ["$objects": ["com.apple.WallpaperKit.CollectionsPoster"]]
        let metadataData = try PropertyListSerialization.data(fromPropertyList: metadata, format: .binary, options: 0)
        try metadataData.write(to: descriptor.appendingPathComponent("com.apple.posterkit.provider.identifierURL.suggestionMetadata.plist"))

        engine.updatePlistIdentifiers(in: descriptor, randomizedID: 7400)

        let identifier = try String(contentsOf: descriptor.appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier"),
                                    encoding: .utf8)
        XCTAssertEqual(identifier, "1234")
    }

    func testImportReadsAnArchive() async throws {
        let stage = workDir.appendingPathComponent("stage")
        let descriptor = stage.appendingPathComponent("Extensions/com.apple.WallpaperKit.CollectionsPoster/descriptors/ABCD")
        try makeDescriptor(at: descriptor)
        try makePreview(descriptor.appendingPathComponent("versions/0/contents/proxy.jpg"))
        let archive = workDir.appendingPathComponent("Sample.tendies")
        try FileManager.default.zipItem(at: stage, to: archive, shouldKeepParent: false)

        let item = try await TendiesEngine.shared.importTendie(from: archive)
        XCTAssertEqual(item.name, "Sample")
        XCTAssertEqual(item.fileName, "Sample.tendies")
        XCTAssertEqual(item.descriptorCount, 1)
        XCTAssertFalse(item.isContainer)
        XCTAssertEqual(item.posterType, .collections)
        XCTAssertNotNil(item.previewImageData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.fileURL.path))
        try? FileManager.default.removeItem(at: item.fileURL)
    }

    func testImportRejectsSomethingThatIsNotAnArchive() async {
        let file = workDir.appendingPathComponent("Broken.tendies")
        try? Data("not a zip".utf8).write(to: file)
        do {
            _ = try await TendiesEngine.shared.importTendie(from: file)
            XCTFail("import accepted a file that is not an archive")
        } catch {
            // The unzip error is what the caller reports.
        }
    }

    private func localEntries(at dir: String) throws -> [HotdogEntry] {
        let names = try FileManager.default.contentsOfDirectory(atPath: dir)
        return names.map { name in
            let full = (dir as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: full, isDirectory: &isDir)
            return HotdogEntry(name: name, path: full, isDirectory: isDir.boolValue, isSymbolicLink: false, size: 0)
        }
    }

    private func isLocalDir(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    func testFindPosterBoardContainerViaDataStoreWithoutMetadata() throws {
        let other = workDir.appendingPathComponent("AAAA-OTHER")
        let poster = workDir.appendingPathComponent("BBBB-POSTER")
        try FileManager.default.createDirectory(at: other.appendingPathComponent("Library/Preferences"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: poster.appendingPathComponent("Library/Application Support/PRBPosterExtensionDataStore/61"),
                                                withIntermediateDirectories: true)

        let found = try TendiesEngine.findPosterBoardContainer(
            in: workDir.path,
            list: localEntries,
            isDirectory: isLocalDir,
            pathExists: { FileManager.default.fileExists(atPath: $0) },
            readFile: { _ in nil } // Simulates root-only 0600 metadata plist on iOS
        )
        XCTAssertEqual(found, poster.path)
    }

    func testFindPosterBoardContainerViaPreferencesFallback() throws {
        let poster = workDir.appendingPathComponent("CCCC-PREFS")
        let prefs = poster.appendingPathComponent("Library/Preferences")
        try FileManager.default.createDirectory(at: prefs, withIntermediateDirectories: true)
        try Data().write(to: prefs.appendingPathComponent("com.apple.PosterBoard.plist"))

        let found = try TendiesEngine.findPosterBoardContainer(
            in: workDir.path,
            list: localEntries,
            isDirectory: isLocalDir,
            pathExists: { FileManager.default.fileExists(atPath: $0) },
            readFile: { _ in nil }
        )
        XCTAssertEqual(found, poster.path)
    }

    func testFindPosterBoardContainerViaReadableMetadataFallback() throws {
        let poster = workDir.appendingPathComponent("DDDD-META")
        try FileManager.default.createDirectory(at: poster, withIntermediateDirectories: true)
        let meta = try PropertyListSerialization.data(
            fromPropertyList: ["MCMMetadataIdentifier": "com.apple.PosterBoard"],
            format: .binary,
            options: 0
        )
        try meta.write(to: poster.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist"))

        let found = try TendiesEngine.findPosterBoardContainer(
            in: workDir.path,
            list: localEntries,
            isDirectory: isLocalDir,
            pathExists: { FileManager.default.fileExists(atPath: $0) },
            readFile: { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
        )
        XCTAssertEqual(found, poster.path)
    }

    private func makeDescriptorFolder(_ root: URL, version: String, extensionID: String, uuid: String) throws {
        let dir = root
            .appendingPathComponent(version)
            .appendingPathComponent("Extensions")
            .appendingPathComponent(extensionID)
            .appendingPathComponent("descriptors")
            .appendingPathComponent(uuid)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("versions/1/contents"),
                                                withIntermediateDirectories: true)
    }

    func testFindDuplicateDescriptorsReturnsTheMirroredCopies() throws {
        let store = workDir.appendingPathComponent("store")
        let own = "com.apple.WallpaperKit.CollectionsPoster"
        let mirror = "com.apple.Posters.CollectionsPosterApp"
        try makeDescriptorFolder(store, version: "61", extensionID: own, uuid: "AAAA")
        try makeDescriptorFolder(store, version: "61", extensionID: own, uuid: "BBBB")
        try makeDescriptorFolder(store, version: "61", extensionID: mirror, uuid: "AAAA")
        try makeDescriptorFolder(store, version: "61", extensionID: mirror, uuid: "CCCC")

        let duplicates = try TendiesEngine.findDuplicateDescriptors(
            in: store.path,
            list: localEntries,
            isDirectory: isLocalDir
        )

        let expected = store
            .appendingPathComponent("61/Extensions/\(mirror)/descriptors/AAAA")
        XCTAssertEqual(duplicates, [expected.path])
    }

    func testFindDuplicateDescriptorsCoversEveryStructureVersion() throws {
        let store = workDir.appendingPathComponent("store")
        let own = "com.apple.MercuryPoster"
        let mirror = "com.apple.Posters.MercuryPosterApp"
        try makeDescriptorFolder(store, version: "59", extensionID: own, uuid: "AAAA")
        try makeDescriptorFolder(store, version: "59", extensionID: mirror, uuid: "AAAA")
        try makeDescriptorFolder(store, version: "61", extensionID: own, uuid: "BBBB")
        try makeDescriptorFolder(store, version: "61", extensionID: mirror, uuid: "BBBB")

        let duplicates = try TendiesEngine.findDuplicateDescriptors(
            in: store.path,
            list: localEntries,
            isDirectory: isLocalDir
        )

        XCTAssertEqual(Set(duplicates), Set([
            store.appendingPathComponent("59/Extensions/\(mirror)/descriptors/AAAA").path,
            store.appendingPathComponent("61/Extensions/\(mirror)/descriptors/BBBB").path,
        ]))
    }

    func testFindDuplicateDescriptorsWithoutAMirrorFolder() throws {
        let store = workDir.appendingPathComponent("store")
        try makeDescriptorFolder(store, version: "61",
                                 extensionID: "com.apple.WallpaperKit.CollectionsPoster", uuid: "AAAA")

        let duplicates = try TendiesEngine.findDuplicateDescriptors(
            in: store.path,
            list: localEntries,
            isDirectory: isLocalDir
        )
        XCTAssertTrue(duplicates.isEmpty)
    }

    func testFindDuplicateDescriptorsWithoutAStore() throws {
        let duplicates = try TendiesEngine.findDuplicateDescriptors(
            in: workDir.appendingPathComponent("missing").path,
            list: localEntries,
            isDirectory: isLocalDir
        )
        XCTAssertTrue(duplicates.isEmpty)
    }

    private func makeDataStoreDatabase() throws -> URL {
        let url = workDir.appendingPathComponent("PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        let schema = """
        CREATE TABLE poster (posterId INTEGER PRIMARY KEY AUTOINCREMENT, UUID TEXT UNIQUE ON CONFLICT ROLLBACK, providerId TEXT NOT NULL ON CONFLICT ROLLBACK);
        CREATE TABLE posterRoles (roleIdentifier TEXT PRIMARY KEY ON CONFLICT ROLLBACK UNIQUE ON CONFLICT ROLLBACK NOT NULL ON CONFLICT ROLLBACK, displayName NOT NULL ON CONFLICT ROLLBACK UNIQUE ON CONFLICT ROLLBACK);
        CREATE TABLE posterRoleMembership (posterUUID TEXT NOT NULL ON CONFLICT ROLLBACK, roleId TEXT NOT NULL ON CONFLICT ROLLBACK, roleSortKey INTEGER NOT NULL);
        CREATE TABLE posterMetadata (key TEXT NOT NULL ON CONFLICT ROLLBACK UNIQUE ON CONFLICT ROLLBACK PRIMARY KEY, value TEXT NOT NULL ON CONFLICT ROLLBACK);
        CREATE TABLE posterAttributes (posterUUID TEXT NOT NULL ON CONFLICT ROLLBACK, roleId TEXT NOT NULL ON CONFLICT ROLLBACK, attributeIdentifier TEXT NOT NULL ON CONFLICT ROLLBACK, attributePayload TEXT NOT NULL ON CONFLICT ROLLBACK, UNIQUE (posterUUID, roleID, attributeIdentifier));
        INSERT INTO poster (posterId, UUID, providerId) VALUES (1, 'OLD-UUID', 'com.apple.MercuryPoster');
        INSERT INTO posterAttributes (posterUUID, roleId, attributeIdentifier, attributePayload) VALUES ('OLD-UUID', 'PRPosterRoleLockScreen', 'SELECTED', 1);
        INSERT INTO posterRoleMembership (posterUUID, roleId, roleSortKey) VALUES ('OLD-UUID', 'PRPosterRoleLockScreen', 1);
        UPDATE sqlite_sequence SET seq = 1 WHERE name = 'poster';
        """
        XCTAssertEqual(sqlite3_exec(database, schema, nil, nil, nil), SQLITE_OK)
        return url
    }

    private func rows(_ sql: String, in database: URL) -> [[String]] {
        var handle: OpaquePointer?
        sqlite3_open(database.path, &handle)
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        var result: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [String] = []
            for column in 0..<sqlite3_column_count(statement) {
                if let text = sqlite3_column_text(statement, column) {
                    row.append(String(cString: text))
                } else {
                    row.append("")
                }
            }
            result.append(row)
        }
        return result
    }

    func testRegisterPostersAddsTheRowsPosterBoardReads() throws {
        let database = try makeDataStoreDatabase()

        try TendiesEngine.registerPosters(
            [.init(uuid: "NEW-UUID",
                   providerID: "com.apple.WallpaperKit.CollectionsPoster",
                   roleID: "PRPosterRoleLockScreen")],
            inDatabaseAt: database.path
        )

        XCTAssertEqual(rows("SELECT posterId, UUID, providerId FROM poster ORDER BY posterId", in: database), [
            ["1", "OLD-UUID", "com.apple.MercuryPoster"],
            ["2", "NEW-UUID", "com.apple.WallpaperKit.CollectionsPoster"],
        ])
        XCTAssertEqual(rows("SELECT posterUUID FROM posterAttributes WHERE attributeIdentifier = 'SELECTED'", in: database),
                       [["NEW-UUID"]])
        XCTAssertEqual(rows("SELECT roleId, roleSortKey FROM posterRoleMembership WHERE posterUUID = 'NEW-UUID'", in: database),
                       [["PRPosterRoleLockScreen", "2"]])
        XCTAssertEqual(rows("SELECT seq FROM sqlite_sequence WHERE name = 'poster'", in: database), [["2"]])

        let usage = rows("SELECT attributePayload FROM posterAttributes WHERE posterUUID = 'NEW-UUID' AND attributeIdentifier = 'PRPosterRoleAttributeTypeUsageMetadata'", in: database)
        let payload = try XCTUnwrap(usage.first?.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        XCTAssertEqual(json["attributeType"] as? String, "PRPosterRoleAttributeTypeUsageMetadata")
        XCTAssertEqual(json["extensionAvailable"] as? Bool, true)
    }

    func testRegisterPostersLeavesTheLastPosterOfARoleSelected() throws {
        let database = try makeDataStoreDatabase()

        try TendiesEngine.registerPosters([
            .init(uuid: "FIRST", providerID: "com.apple.WallpaperKit.CollectionsPoster", roleID: "PRPosterRoleLockScreen"),
            .init(uuid: "SECOND", providerID: "com.apple.WallpaperKit.CollectionsPoster", roleID: "PRPosterRoleLockScreen"),
        ], inDatabaseAt: database.path)

        XCTAssertEqual(rows("SELECT posterUUID FROM posterAttributes WHERE attributeIdentifier = 'SELECTED'", in: database),
                       [["SECOND"]])
        XCTAssertEqual(rows("SELECT UUID FROM poster ORDER BY posterId", in: database),
                       [["OLD-UUID"], ["FIRST"], ["SECOND"]])
    }

    func testInstanceTemplatesAreBundled() throws {
        let templates = try TendiesEngine.instanceTemplates()
        XCTAssertEqual(templates.map(\.name), TendiesEngine.instanceTemplateNames)
        for template in templates {
            XCTAssertFalse(template.data.isEmpty)
            XCTAssertNoThrow(try PropertyListSerialization.propertyList(from: template.data, options: [], format: nil))
        }
    }

    func testRoleIDComesFromTheDescriptor() throws {
        let descriptor = workDir.appendingPathComponent("ROLE")
        try FileManager.default.createDirectory(at: descriptor, withIntermediateDirectories: true)
        try "PRPosterRoleAmbient\n".write(to: descriptor.appendingPathComponent("com.apple.posterkit.role.identifier"),
                                          atomically: true, encoding: .utf8)
        XCTAssertEqual(TendiesEngine.roleID(ofDescriptorAt: descriptor), "PRPosterRoleAmbient")

        let bare = workDir.appendingPathComponent("BARE")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        XCTAssertEqual(TendiesEngine.roleID(ofDescriptorAt: bare), TendiesEngine.defaultRoleID)
    }

    func testFindDescriptorsWithoutAnyReturnsNothing() throws {
        let engine = TendiesEngine.shared
        let root = workDir.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("__MACOSX"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("readme.txt"))

        XCTAssertTrue(engine.findDescriptorsWithExtensions(in: root, defaultExt: "default.ext").isEmpty)
    }

    func testImportCountsAnArchiveWithoutDescriptorsAtZero() async throws {
        let stage = workDir.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: stage.appendingPathComponent("readme.txt"))
        let archive = workDir.appendingPathComponent("Empty.tendies")
        try FileManager.default.zipItem(at: stage, to: archive, shouldKeepParent: false)

        let item = try await TendiesEngine.shared.importTendie(from: archive)
        XCTAssertEqual(item.descriptorCount, 0)
        try? FileManager.default.removeItem(at: item.fileURL)
    }

    func testCopyTreeContentsSkipsArchiveLitter() throws {
        let source = workDir.appendingPathComponent("source")
        let target = workDir.appendingPathComponent("target")
        let contents = source.appendingPathComponent("versions/1/contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("descriptor".utf8).write(to: source.appendingPathComponent("providerInfo.plist"))
        try Data("mac".utf8).write(to: source.appendingPathComponent(".DS_Store"))
        try Data("mac".utf8).write(to: source.appendingPathComponent("._providerInfo.plist"))
        try FileManager.default.createDirectory(at: source.appendingPathComponent("__MACOSX"), withIntermediateDirectories: true)
        try Data("mac".utf8).write(to: source.appendingPathComponent("versions/.DS_Store"))
        try Data("mac".utf8).write(to: contents.appendingPathComponent("._Wallpaper.plist"))
        try Data("options".utf8).write(to: contents.appendingPathComponent(".com.apple.posterkit.provider.contents.configurableOptions.plist"))

        try HotdogFS.copyTreeContents(from: source, to: target.path, skipping: TendiesEngine.isArchiveLitter)

        let copied = FileManager.default.enumerator(atPath: target.path)!
            .compactMap { $0 as? String }
            .sorted()
        XCTAssertEqual(copied, [
            "providerInfo.plist",
            "versions",
            "versions/1",
            "versions/1/contents",
            "versions/1/contents/.com.apple.posterkit.provider.contents.configurableOptions.plist",
        ])
    }

    func testPreferencesKeepEveryKeyOfTheDevice() throws {
        let existing = try PropertyListSerialization.data(
            fromPropertyList: ["PBF_LOCALE_IDENTIFIER": "en_SG", "PBF_RESET_FILE_PROTECTIONS": false],
            format: .binary,
            options: 0
        )
        let updated = try TendiesEngine.preferencesBySettingFileProtectionReset(in: existing, path: "prefs.plist")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: updated, options: [], format: nil) as? [String: Any])
        XCTAssertEqual(plist["PBF_LOCALE_IDENTIFIER"] as? String, "en_SG")
        XCTAssertEqual(plist["PBF_RESET_FILE_PROTECTIONS"] as? Bool, true)

        let fresh = try TendiesEngine.preferencesBySettingFileProtectionReset(in: nil, path: "prefs.plist")
        let freshPlist = try XCTUnwrap(PropertyListSerialization.propertyList(from: fresh, options: [], format: nil) as? [String: Any])
        XCTAssertEqual(freshPlist.keys.sorted(), ["PBF_RESET_FILE_PROTECTIONS"])

        XCTAssertThrowsError(try TendiesEngine.preferencesBySettingFileProtectionReset(in: Data("junk".utf8), path: "prefs.plist"))
    }

    func testArchiveLitterNames() {
        XCTAssertTrue(TendiesEngine.isArchiveLitter("__MACOSX"))
        XCTAssertTrue(TendiesEngine.isArchiveLitter(".DS_Store"))
        XCTAssertTrue(TendiesEngine.isArchiveLitter("._providerInfo.plist"))
        XCTAssertFalse(TendiesEngine.isArchiveLitter(".com.apple.posterkit.provider.contents.configurableOptions.plist"))
        XCTAssertFalse(TendiesEngine.isArchiveLitter("providerInfo.plist"))
    }
}
