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

    // MARK: - Custom card import

    @MainActor
    func testPDFImportReplacesPhotoAndSurvivesReload() async throws {
        let vm = AppViewModel(cards: [])
        let suffix = UUID().uuidString
        let id = "Test+\(suffix)"
        let files = CardSkinFiles(for: id)
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "hotcards.cards")
        defer {
            defaults.set(saved, forKey: "hotcards.cards")
            vm.clearCardImage(for: id)
        }
        defaults.set([id], forKey: "hotcards.cards")
        vm.loadSavedCards()
        let photo = try XCTUnwrap(UIImage(data: solidPNGData(width: 100, height: 60, color: .blue)))
        await vm.setCardSkin(.photo(photo), for: .singleCard(id))
        XCTAssertEqual(files.source?.lastPathComponent, "card_Test-\(suffix).png")
        vm.loadSavedCards()
        XCTAssertTrue(try XCTUnwrap(vm.cards.first).hasCustomSkin)

        let pdf = samplePDFData(width: 600, height: 900)
        vm.setCardSelected(id: id, selected: false)
        await vm.setCardSkin(.pdf(pdf), for: .singleCard(id))
        XCTAssertNil(vm.errorMessage)
        XCTAssertTrue(vm.canFlashCards)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.png.path))
        XCTAssertEqual(try Data(contentsOf: files.pdf), pdf)
        let cached = CardArtworkStore.shared.cachedThumbnail(cardId: id, hasCustomSkin: true)
        XCTAssertEqual(cached?.size, CGSize(width: 512, height: 323))

        CardArtworkStore.shared.invalidateCustom(for: id)
        vm.loadSavedCards()
        XCTAssertTrue(vm.canFlashCards)
        XCTAssertEqual(files.load(maxDimension: 512)?.image.size, cached?.size)
        let source = try XCTUnwrap(files.load(maxDimension: 1536))
        XCTAssertEqual(source.originalPDF, pdf)
        XCTAssertEqual(source.image.size, CGSize(width: 1536, height: 969))

        await vm.setCardSkin(.photo(photo), for: .singleCard(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.pdf.path))
        XCTAssertEqual(files.source, files.png)
        XCTAssertNil(try XCTUnwrap(files.load(maxDimension: 1536)).originalPDF)
        vm.clearCardImage(for: id)
        XCTAssertNil(files.source)
        XCTAssertFalse(vm.canFlashCards)
    }

    @MainActor
    func testRejectedPDFKeepsPreviousArtwork() async throws {
        let id = "Test\(UUID().uuidString)"
        let vm = AppViewModel(cards: [CardItem(id: id)])
        defer { vm.clearCardImage(for: id) }
        let pdf = samplePDFData()
        await vm.setCardSkin(.pdf(pdf), for: .singleCard(id))
        let before = vm.cards
        let multiPage = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 100, height: 100)).pdfData {
            $0.beginPage()
            $0.beginPage()
        }
        for invalid in [multiPage, Data("invalid".utf8)] {
            vm.errorMessage = nil
            await vm.setCardSkin(.pdf(invalid), for: .singleCard(id))
            XCTAssertEqual(vm.errorMessage, CardArtworkSaveError.invalidPDF.localizedDescription)
            XCTAssertEqual(vm.cards, before)
            XCTAssertEqual(try Data(contentsOf: CardSkinFiles(for: id).pdf), pdf)
            XCTAssertTrue(vm.canFlashCards)
        }
        vm.clearCardImage(for: id)
        XCTAssertNil(CardSkinFiles(for: id).source)
        XCTAssertFalse(vm.canFlashCards)
    }

    @MainActor
    func testBulkPDFOnlyChangesVisibleSelectedCardsAndCleansUp() async throws {
        let defaults = UserDefaults.standard
        let keys = ["hotcards.cards", "hotcards.cardDisplayNames", "hotcards.cardPaymentNetworks", "hotcards.cardKinds"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        let ids = (0..<4).map { _ in "Test\(UUID().uuidString)" }
        let files = ids.map { CardSkinFiles(for: $0) }
        defer {
            files.forEach { $0.remove() }
            for (key, value) in saved { defaults.set(value, forKey: key) }
        }
        let vm = AppViewModel(cards: [
            CardItem(id: ids[0]), CardItem(id: ids[1]), CardItem(id: ids[2], isSelected: false),
            CardItem(id: ids[3], kind: .pass, isSelected: true)
        ])
        let pdf = samplePDFData()
        await vm.setCardSkin(.pdf(pdf), for: .bulkAll)
        XCTAssertEqual(vm.cards.map(\.hasCustomSkin), [true, true, false, false])
        for file in files.prefix(2) { XCTAssertEqual(try Data(contentsOf: file.pdf), pdf) }
        for file in files.suffix(2) { XCTAssertNil(file.source) }

        vm.deleteCard(id: ids[0])
        XCTAssertNil(files[0].source)
        XCTAssertNotNil(files[1].source)
        vm.clearAllCards()
        XCTAssertNil(files[1].source)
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
