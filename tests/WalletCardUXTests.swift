import XCTest
import UIKit
import ZIPFoundation
@testable import HotCards

/// Tests for Wallet pass/card classification, filtering, PDF rendering,
/// and official card artwork export.
final class WalletCardUXTests: XCTestCase {

    private func solidPNGData(width: CGFloat, height: CGFloat, color: UIColor) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let img = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try XCTUnwrap(img.pngData())
    }

    private func samplePDFData(width: CGFloat = 1536, height: CGFloat = 969) -> Data {
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let renderer = UIGraphicsPDFRenderer(bounds: rect)
        return renderer.pdfData { ctx in
            ctx.beginPage()
            UIColor.systemTeal.setFill()
            ctx.fill(rect)
        }
    }

    // MARK: - Classification

    func testClassifierIdentifiesPaymentAndTransitCards() {
        let applePay: [String: Any] = [
            "passTypeIdentifier": "paymentpass.com.apple",
            "organizationName": "Chase",
            "paymentNetwork": "Visa",
        ]
        XCTAssertEqual(WalletPassClassifier.classify(json: applePay, hasCardFaceAsset: false), .card)

        let transit: [String: Any] = [
            "passTypeIdentifier": "paymentpass.com.apple.wallet.transit",
            "primaryAccountIdentifier": "FPAN-1234",
            "organizationName": "Suica",
        ]
        XCTAssertEqual(WalletPassClassifier.classify(json: transit, hasCardFaceAsset: false), .card)

        let accessWithArt: [String: Any] = [
            "passTypeIdentifier": "pass.com.apple.wallet.homekey",
            "organizationName": "Home",
        ]
        XCTAssertEqual(WalletPassClassifier.classify(json: accessWithArt, hasCardFaceAsset: true), .card)
    }

    func testClassifierIdentifiesStandardBarcodePassesEvenAfterFlashing() {
        let styles = ["boardingPass", "coupon", "eventTicket", "generic", "storeCard"]
        for style in styles {
            let json: [String: Any] = [
                "passTypeIdentifier": "pass.com.example.\(style)",
                "organizationName": "Example",
                style: ["primaryFields": []],
            ]
            XCTAssertEqual(
                WalletPassClassifier.classify(json: json, hasCardFaceAsset: false),
                .pass,
                "\(style) should classify as .pass"
            )
            // Flashing writes cardBackgroundCombined@3x.png into the bundle;
            // explicit barcode pass styles must still classify as .pass.
            XCTAssertEqual(
                WalletPassClassifier.classify(json: json, hasCardFaceAsset: true),
                .pass,
                "\(style) with flashed artwork must remain .pass"
            )
        }

        let minimalPass: [String: Any] = [
            "passTypeIdentifier": "pass.com.starbucks.card",
            "organizationName": "Starbucks",
        ]
        XCTAssertEqual(WalletPassClassifier.classify(json: minimalPass, hasCardFaceAsset: false), .pass)
    }

    func testClassifierFallbackWithoutJSON() {
        XCTAssertEqual(WalletPassClassifier.classify(json: nil, hasCardFaceAsset: true), .card)
        XCTAssertEqual(WalletPassClassifier.classify(json: nil, hasCardFaceAsset: false), .card)
    }

    // MARK: - Filter

    func testFilterMatching() {
        XCTAssertTrue(WalletCardFilter.cards.matches(.card))
        XCTAssertFalse(WalletCardFilter.cards.matches(.pass))

        XCTAssertFalse(WalletCardFilter.passes.matches(.card))
        XCTAssertTrue(WalletCardFilter.passes.matches(.pass))

        XCTAssertTrue(WalletCardFilter.all.matches(.card))
        XCTAssertTrue(WalletCardFilter.all.matches(.pass))
    }

    @MainActor
    func testViewModelDefaultsToCardsFilterAndScopesSelectAll() {
        let vm = AppViewModel()
        XCTAssertEqual(vm.cardFilter, .cards)

        vm.cards = [
            CardItem(id: "CardId0000000000000000001=", kind: .card, displayName: "Visa", isSelected: true),
            CardItem(id: "PassId0000000000000000002=", kind: .pass, displayName: "Airline", isSelected: false),
        ]

        XCTAssertEqual(vm.visibleCards.map(\.id), ["CardId0000000000000000001="])
        XCTAssertEqual(vm.cardKindCount, 1)
        XCTAssertEqual(vm.passKindCount, 1)

        // Deselecting all under the Cards filter must not touch hidden passes.
        vm.selectAllCards(false)
        XCTAssertFalse(vm.cards[0].isSelected)
        XCTAssertFalse(vm.cards[1].isSelected)

        // Selecting all under the Cards filter must only select cards, not passes.
        vm.selectAllCards(true)
        XCTAssertTrue(vm.cards[0].isSelected)
        XCTAssertFalse(vm.cards[1].isSelected)

        vm.cardFilter = .passes
        XCTAssertEqual(vm.visibleCards.map(\.id), ["PassId0000000000000000002="])

        vm.cardFilter = .all
        XCTAssertEqual(vm.visibleCards.count, 2)
    }

    // MARK: - PDF Rendering & Official Artwork Export

    func testRenderPDFProducesExpectedDimensions() throws {
        let pdf = samplePDFData(width: 1536, height: 969)
        let image = try XCTUnwrap(ImageEngine.renderPDF(pdf, maxDimension: 512))
        XCTAssertEqual(image.size.width, 512, accuracy: 1)
        XCTAssertEqual(image.size.height, 323, accuracy: 1)
    }

    func testReadOfficialArtworkPrefersHighestResolutionPNGAndPreservesRawBytes() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TestPass_\(UUID().uuidString).pkpass", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let png2x = try solidPNGData(width: 1024, height: 646, color: .blue)
        let png3x = try solidPNGData(width: 1536, height: 969, color: .red)
        try png2x.write(to: dir.appendingPathComponent("cardBackgroundCombined@2x.png"))
        try png3x.write(to: dir.appendingPathComponent("cardBackgroundCombined@3x.png"))

        let artwork = try XCTUnwrap(CardArtworkExporter.readOfficialArtwork(in: dir))
        XCTAssertEqual(artwork.assetName, "cardBackgroundCombined@3x.png")
        XCTAssertFalse(artwork.isPDF)
        XCTAssertEqual(artwork.pngData(), png3x, "PNG official artwork must be exported byte-for-byte losslessly")
    }

    func testReadOfficialArtworkFallsBackToPDF() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TestPassPDF_\(UUID().uuidString).pkpass", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdf = samplePDFData()
        try pdf.write(to: dir.appendingPathComponent("cardBackgroundCombined.pdf"))

        let artwork = try XCTUnwrap(CardArtworkExporter.readOfficialArtwork(in: dir))
        XCTAssertEqual(artwork.assetName, "cardBackgroundCombined.pdf")
        XCTAssertTrue(artwork.isPDF)
        let png = try XCTUnwrap(artwork.pngData())
        XCTAssertFalse(png.isEmpty)
        XCTAssertEqual(UIImage(data: png)?.cgImage?.width, 1536)
    }

    func testSanitizedFileName() {
        XCTAssertEqual(
            CardArtworkExporter.sanitizedFileName(title: "Chase / Sapphire: Reserve", cardId: "M6nDwZrkYbFlsodLgCbvyFZQ1cc="),
            "Chase Sapphire Reserve - M6nDwZrk.png"
        )
        XCTAssertEqual(
            CardArtworkExporter.sanitizedFileName(title: "   ", cardId: "abc/def+ghi"),
            "Wallet Card - abc_def-.png"
        )
    }

    func testBuildArtworkArchiveDeduplicatesNames() throws {
        let png1 = try solidPNGData(width: 64, height: 40, color: .red)
        let png2 = try solidPNGData(width: 64, height: 40, color: .green)
        let zipURL = try CardArtworkExporter.buildArtworkArchive(entries: [
            ("Visa - 12345678.png", png1),
            ("Visa - 12345678.png", png2),
        ])
        defer { try? FileManager.default.removeItem(at: zipURL.deletingLastPathComponent()) }

        let unzipDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UnzipCheck_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: unzipDir) }
        try FileManager.default.unzipItem(at: zipURL, to: unzipDir)

        let files = Set(try FileManager.default.contentsOfDirectory(atPath: unzipDir.path))
        XCTAssertEqual(files, ["Visa - 12345678.png", "Visa - 12345678 (2).png"])
    }
}
