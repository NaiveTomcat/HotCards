import XCTest
import UIKit
@testable import AirCardHotdog

/// The image pipeline behind card skins and keypad tiles.
final class ImageEngineTests: XCTestCase {

    private func gradientImage(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            let colors = [UIColor.red.cgColor, UIColor.blue.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero,
                                                     end: CGPoint(x: width, y: height), options: [])
            }
        }
    }

    private func pixelSize(_ data: Data) -> CGSize? {
        guard let image = UIImage(data: data), let cg = image.cgImage else { return nil }
        return CGSize(width: cg.width, height: cg.height)
    }

    func testCardSkinsCoverEveryPassAsset() throws {
        let skins = ImageEngine.prepareAllCardSkins(from: gradientImage(width: 2000, height: 3000))
        let expected: Set<String> = [
            "cardBackgroundCombined@3x.png", "diffuse@3x.png", "background@3x.png", "strip@3x.png",
            "cardBackgroundCombined@2x.png", "diffuse@2x.png", "background@2x.png", "strip@2x.png",
            "cardBackgroundCombined.pdf", "background.pdf", "strip.pdf",
        ]
        XCTAssertEqual(Set(skins.keys), expected)
        XCTAssertEqual(pixelSize(skins["cardBackgroundCombined@3x.png"]!), CGSize(width: 1536, height: 969))
        XCTAssertEqual(pixelSize(skins["cardBackgroundCombined@2x.png"]!), CGSize(width: 1024, height: 646))
        for pdf in ["cardBackgroundCombined.pdf", "background.pdf", "strip.pdf"] {
            XCTAssertEqual(String(data: skins[pdf]!.prefix(5), encoding: .ascii), "%PDF-", "\(pdf) is not a PDF")
        }
    }

    func testPrimaryCardImage() throws {
        let data = try XCTUnwrap(ImageEngine.prepareCardImage(from: gradientImage(width: 800, height: 800)))
        XCTAssertEqual(pixelSize(data), CGSize(width: 1536, height: 969))
    }

    func testSeamlessPosterSlices() {
        let tiles = ImageEngine.slicePoster(image: gradientImage(width: 1200, height: 2000))
        XCTAssertEqual(Set(tiles.keys), Set(KeypadLayout.allButtons.map(\.digit)))
        for (digit, tile) in tiles {
            let expected = digit == "0" ? CGSize(width: 915, height: 287) : CGSize(width: 305, height: 287)
            XCTAssertEqual(tile.size, expected, "key \(digit)")
        }
    }

    func testCircleButtonSlices() {
        let tiles = ImageEngine.slicePoster(image: gradientImage(width: 1200, height: 2000), maskToCircles: true)
        XCTAssertEqual(tiles.count, 10)
        for (digit, tile) in tiles {
            XCTAssertEqual(tile.size, CGSize(width: 225, height: 225), "key \(digit)")
        }
    }

    func testCropToCircle() throws {
        let tile = try XCTUnwrap(ImageEngine.cropToCircle(image: gradientImage(width: 900, height: 700), zoom: 1.5))
        XCTAssertEqual(tile.size, CGSize(width: 225, height: 225))
    }

    func testSafeImageFromDataDownsamples() throws {
        let source = gradientImage(width: 3000, height: 2000)
        let data = try XCTUnwrap(source.pngData())
        let small = try XCTUnwrap(ImageEngine.safeImageFromData(data, maxDimension: 512))
        XCTAssertLessThanOrEqual(max(small.size.width, small.size.height), 512)
    }

    func testKeypadLayoutCoversTenKeys() {
        XCTAssertEqual(KeypadLayout.allButtons.count, 10)
        XCTAssertEqual(Set(KeypadLayout.allButtons.map(\.digit)), Set("0123456789".map(String.init)))
    }

    func testCleanCardId() {
        XCTAssertEqual(CardItem.cleanCardId("M6nDwZrkYbFlsodLgCbvyFZQ1cc="), "M6nDwZrkYbFlsodLgCbvyFZQ1cc=")
        XCTAssertEqual(CardItem.cleanCardId("/var/mobile/Library/Passes/Cards/M6nDwZrkYbFlsodLgCbvyFZQ1cc=.pkpass"),
                       "M6nDwZrkYbFlsodLgCbvyFZQ1cc=")
        XCTAssertNil(CardItem.cleanCardId("short"))
        XCTAssertNil(CardItem.cleanCardId("12345678-ABCD-1234-ABCD-1234567890AB"), "a UUID is not a card hash")
    }
}
