import XCTest
import UIKit
import ZIPFoundation
@testable import HotCards

/// The .passthm archive: file names per language and weight, and the round trip
/// through the reader.
final class PasscodeThemeArchiveTests: XCTestCase {

    private func keyImage(_ color: UIColor) -> UIImage {
        let size = CGSize(width: 30, height: 30)
        return UIGraphicsImageRenderer(size: size).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    func testKeypadFileNames() {
        XCTAssertEqual(PasscodeThemePackager.keypadFileNames(digit: "1", language: "en", boldSuffix: "", universal: false),
                       ["en-1---white.png"])
        XCTAssertEqual(PasscodeThemePackager.keypadFileNames(digit: "0", language: "en", boldSuffix: "-bold", universal: false),
                       ["en-0---white-bold.png", "en-0-+--white-bold.png"])
        XCTAssertEqual(PasscodeThemePackager.keypadFileNames(digit: "2", language: "en", boldSuffix: "", universal: false),
                       ["en-2---white.png", "en-2-A B C--white.png", "en-2-ABC--white.png"])
        XCTAssertEqual(PasscodeThemePackager.keypadFileNames(digit: "2", language: "ru", boldSuffix: "", universal: false),
                       ["ru-2---white.png", "ru-2-A B C--white.png", "ru-2-ABC--white.png", "ru-2-А Б В Г--white.png"])
        XCTAssertEqual(PasscodeThemePackager.keypadFileNames(digit: "2", language: "uk", boldSuffix: "", universal: false),
                       ["uk-2---white.png", "uk-2-A B C--white.png", "uk-2-ABC--white.png", "uk-2-А Б В Г--white.png"])
        // Universal mode gives every language both Cyrillic subtexts.
        XCTAssertEqual(PasscodeThemePackager.keypadFileNames(digit: "2", language: "en", boldSuffix: "", universal: true),
                       ["en-2---white.png", "en-2-A B C--white.png", "en-2-ABC--white.png",
                        "en-2-А Б В Г--white.png", "en-2-А Б В Г--white.png"])
    }

    func testTargetVersionsLanguagesAndWeights() {
        XCTAssertEqual(PasscodeThemePackager.targetVersions("all"), ["TelephonyUI-10", "TelephonyUI-9", "TelephonyUI-8"])
        XCTAssertEqual(PasscodeThemePackager.targetVersions("TelephonyUI-9"), ["TelephonyUI-9"])
        XCTAssertEqual(PasscodeThemePackager.languages(for: .en), ["en", "other"])
        XCTAssertEqual(PasscodeThemePackager.languages(for: .other), ["other"])
        XCTAssertEqual(PasscodeThemePackager.languages(for: .all), KeypadLocales.all)
        XCTAssertEqual(PasscodeThemePackager.boldSuffixes(for: .both), ["", "-bold"])
        XCTAssertEqual(PasscodeThemePackager.boldSuffixes(for: .boldOnly), ["-bold"])
        XCTAssertEqual(PasscodeThemePackager.boldSuffixes(for: .regularOnly), [""])
    }

    func testArchiveLayout() throws {
        let keys = ["0": keyImage(.red), "1": keyImage(.green), "2": keyImage(.blue)]
        let data = try PasscodeThemePackager.buildPassthm(
            keys: keys, telephonyVersion: "TelephonyUI-10", language: .en, bold: .both)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).passthm")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let extracted = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: extracted) }
        try FileManager.default.unzipItem(at: url, to: extracted)

        let files = Set((FileManager.default.subpaths(atPath: extracted.path) ?? []).filter { relative in
            var isDirectory: ObjCBool = false
            let full = extracted.appendingPathComponent(relative).path
            return FileManager.default.fileExists(atPath: full, isDirectory: &isDirectory) && !isDirectory.boolValue
        })
        let expected: Set<String> = [
            "TelephonyUI-10/_big",
            "TelephonyUI-10/en-0---white.png",
            "TelephonyUI-10/en-0-+--white-bold.png",
            "TelephonyUI-10/en-1---white.png",
            "TelephonyUI-10/en-2-A B C--white.png",
            "TelephonyUI-10/en-2-ABC--white-bold.png",
            "TelephonyUI-10/other-2---white.png",
        ]
        for name in expected {
            XCTAssertTrue(files.contains(name), "missing \(name)")
        }
        // _big, plus per language (en, other) and weight (regular, bold):
        // key 0 has 2 names, key 1 has 1, key 2 has 3.
        XCTAssertEqual(files.count, 1 + 2 * 2 * (2 + 1 + 3), "unexpected files: \(files.subtracting(expected))")
    }

    func testReaderRoundTrip() throws {
        let keys = ["0": keyImage(.red), "1": keyImage(.green), "5": keyImage(.blue), "9": keyImage(.yellow)]
        let data = try PasscodeThemePackager.buildPassthm(
            keys: keys, telephonyVersion: "all", language: .all, bold: .both)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).passthm")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        guard let result = PasscodeThemeReader.inspect(url: url) else {
            return XCTFail("the reader rejected an archive the packager wrote")
        }
        XCTAssertEqual(Set(result.keys.keys), Set(keys.keys))
        XCTAssertEqual(Set(result.rawData.keys), Set(keys.keys))
        XCTAssertGreaterThan(result.fileCount, 0)
    }

    func testReaderRejectsSomethingThatIsNotAnArchive() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).passthm")
        try Data("not a zip".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(PasscodeThemeReader.inspect(url: url))
    }

    func testExtractDigit() {
        XCTAssertEqual(PasscodeThemeReader.extractDigit(from: "en-2-A B C--white.png"), "2")
        XCTAssertEqual(PasscodeThemeReader.extractDigit(from: "other-0-+--white-bold.png"), "0")
        XCTAssertEqual(PasscodeThemeReader.extractDigit(from: "ru-9-Ь Э Ю Я--white.png"), "9")
        XCTAssertNil(PasscodeThemeReader.extractDigit(from: "_big"))
    }

    func testClearKeypadCachesDeletesFilesAndPreservesDirectories() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CachesReset_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let v10 = root.appendingPathComponent("TelephonyUI-10", isDirectory: true)
        let v9 = root.appendingPathComponent("TelephonyUI-9", isDirectory: true)
        let nestedDir = v10.appendingPathComponent("KeepSubdir", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v9, withIntermediateDirectories: true)

        try Data().write(to: v10.appendingPathComponent("_big"))
        try Data("png".utf8).write(to: v10.appendingPathComponent("en-1---white.png"))
        try Data("png".utf8).write(to: v9.appendingPathComponent("en-2-A B C--white-bold.png"))

        let result = try PasscodeThemePackager.clearKeypadCaches(
            in: root.path,
            isDirectory: { path in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
            },
            list: { dir in
                try FileManager.default.contentsOfDirectory(atPath: dir).map { name in
                    let full = (dir as NSString).appendingPathComponent(name)
                    var isDir: ObjCBool = false
                    FileManager.default.fileExists(atPath: full, isDirectory: &isDir)
                    return HotdogEntry(name: name, path: full, isDirectory: isDir.boolValue, isSymbolicLink: false, size: 0)
                }
            },
            remove: { try FileManager.default.removeItem(atPath: $0) }
        )

        XCTAssertEqual(result, PasscodeCacheResetResult(inspectedDirectories: 2, removedFiles: 3, failedFiles: 0))
        XCTAssertTrue(FileManager.default.fileExists(atPath: v10.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: v9.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: nestedDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: v10.appendingPathComponent("_big").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: v10.appendingPathComponent("en-1---white.png").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: v9.appendingPathComponent("en-2-A B C--white-bold.png").path))
    }
}
