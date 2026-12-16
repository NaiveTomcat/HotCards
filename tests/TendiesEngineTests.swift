import XCTest
import UIKit
import ZIPFoundation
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
}
