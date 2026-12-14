import XCTest
@testable import AirCardHotdog

/// The bookmark surgery hotd0g relies on: replacing one record of an NSURL
/// bookmark while every other record and the table of contents stay intact.
final class HotdogBookmarkTests: XCTestCase {

    /// The volume name, a string record every file bookmark on the data volume carries.
    private let volumeNameKey: UInt32 = 0x2010
    private let fileProviderKey: UInt32 = 0x2070
    private let stringRecordType: UInt32 = 0x0101

    private func makeFile(_ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("hotdog".utf8).write(to: url)
        return url
    }

    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func resolvedPath(_ bookmark: Data) throws -> String {
        var stale = false
        return try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale).standardizedFileURL.path
    }

    func testKeysOfAFileBookmark() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeFile("a.txt", in: dir)
        let bookmark = try URL(fileURLWithPath: file.path).bookmarkData()

        let keys = HDBookmarkKeys(bookmark).map(\.uint32Value)
        XCTAssertTrue(keys.contains(volumeNameKey), "keys: \(keys)")
        XCTAssertEqual(HDBookmarkRecord(bookmark, volumeNameKey), Data("Data".utf8))
        XCTAssertNil(HDBookmarkRecord(bookmark, fileProviderKey), "a plain file bookmark has no FileProvider identifier")
        XCTAssertNil(HDBookmarkRecord(bookmark, 0x2071))
    }

    func testRebuildKeepsEveryOtherRecord() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeFile("a.txt", in: dir)
        let bookmark = try URL(fileURLWithPath: file.path).bookmarkData()
        let record = try XCTUnwrap(HDBookmarkRecord(bookmark, volumeNameKey))

        let rebuilt = try XCTUnwrap(HDBookmarkRebuild(bookmark, volumeNameKey, record, stringRecordType))
        XCTAssertEqual(HDBookmarkKeys(rebuilt), HDBookmarkKeys(bookmark))
        for key in HDBookmarkKeys(bookmark) {
            XCTAssertEqual(HDBookmarkRecord(rebuilt, key.uint32Value), HDBookmarkRecord(bookmark, key.uint32Value),
                           "record 0x\(String(key.uint32Value, radix: 16)) changed")
        }
        XCTAssertEqual(try resolvedPath(rebuilt), file.standardizedFileURL.path)
    }

    func testRebuildWithALongerRecord() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeFile("a.txt", in: dir)
        let bookmark = try URL(fileURLWithPath: file.path).bookmarkData()

        let replacement = Data("DataWithALongerName".utf8)
        let rebuilt = try XCTUnwrap(HDBookmarkRebuild(bookmark, volumeNameKey, replacement, stringRecordType))
        XCTAssertGreaterThan(rebuilt.count, bookmark.count)
        XCTAssertEqual(HDBookmarkRecord(rebuilt, volumeNameKey), replacement)
        // The array records hold child offsets, which are rewritten for the new
        // layout: same record, same number of children, different offsets.
        XCTAssertEqual(HDBookmarkRecord(rebuilt, 0x1004)?.count, HDBookmarkRecord(bookmark, 0x1004)?.count)
        XCTAssertEqual(HDBookmarkRecord(rebuilt, 0x1005)?.count, HDBookmarkRecord(bookmark, 0x1005)?.count)
        XCTAssertEqual(try resolvedPath(rebuilt), file.standardizedFileURL.path)
    }

    func testRebuildRefusesAnAbsentKey() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeFile("a.txt", in: dir)
        let bookmark = try URL(fileURLWithPath: file.path).bookmarkData()
        XCTAssertNil(HDBookmarkRebuild(bookmark, fileProviderKey, Data("fp:/x".utf8), stringRecordType))
    }

    func testWithoutExtensionsKeepsABookmarkThatHasNone() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeFile("a.txt", in: dir)
        let bookmark = try URL(fileURLWithPath: file.path).bookmarkData()
        XCTAssertEqual(HDBookmarkWithoutExtensions(bookmark), bookmark)
    }

    /// When the app's Documents folder is served by a FileProvider, its
    /// bookmark carries the identifier hotd0g forges, and the forged bookmark
    /// must still be a well-formed bookmark with only that record changed.
    func testFileProviderIdentifierForge() throws {
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let bookmark = try URL(fileURLWithPath: documents.path).bookmarkData()
        guard let identifier = HDBookmarkRecord(bookmark, fileProviderKey),
              let text = String(data: identifier, encoding: .utf8),
              text.hasPrefix("fp:/") else {
            throw XCTSkip("the Documents folder is not served by a FileProvider here")
        }
        let forgedIdentifier = text + "/forged-item"
        let forged = try XCTUnwrap(HDBookmarkRebuild(bookmark, fileProviderKey,
                                                     Data(forgedIdentifier.utf8), stringRecordType))
        XCTAssertEqual(HDBookmarkRecord(forged, fileProviderKey), Data(forgedIdentifier.utf8))
        XCTAssertEqual(HDBookmarkKeys(forged), HDBookmarkKeys(bookmark))
        for key in HDBookmarkKeys(bookmark) where key.uint32Value != fileProviderKey {
            XCTAssertEqual(HDBookmarkRecord(forged, key.uint32Value), HDBookmarkRecord(bookmark, key.uint32Value))
        }
    }

    func testSupportedRoots() {
        XCTAssertTrue(HDSupportsPath("/var/mobile/Library/Passes/Cards"))
        XCTAssertTrue(HDSupportsPath("/private/var/mobile/Library/Caches/TelephonyUI-10"))
        XCTAssertTrue(HDSupportsPath("/private/var/mobile/Containers/Data/Application"))
        XCTAssertTrue(HDSupportsPath("/private/var/mobile/Media/DCIM"))
        XCTAssertTrue(HDSupportsPath("/private/var/mobile"))
        XCTAssertFalse(HDSupportsPath("/private/var/root/Library"))
        XCTAssertFalse(HDSupportsPath("/System/Library"))
        XCTAssertFalse(HDSupportsPath("/private/var/mobile/Libraryx"))
    }

    func testCanonicalPath() {
        XCTAssertEqual(HotdogFS.canonical("/var/mobile/Library/"), "/private/var/mobile/Library")
        XCTAssertEqual(HotdogFS.canonical("/private/var/mobile/Media/../Library"), "/private/var/mobile/Library")
        XCTAssertEqual(HotdogFS.canonical("/private/var/mobile/Library/Passes/Cards"), "/private/var/mobile/Library/Passes/Cards")
    }
}
