import UIKit
import CoreGraphics
import SwiftUI
import PhotosUI
import CoreTransferable
import ZIPFoundation

// MARK: - Models

/// Whether a `.pkpass` bundle in Apple Wallet is a payment/transit/access card
/// or a standard barcode pass (boarding pass, ticket, coupon, store/generic pass).
enum WalletItemKind: String, Codable, Equatable {
    case card
    case pass
}

/// Filter for the Wallet Cards tab. Defaults to `.cards` so barcode passes do
/// not clutter payment and transit cards.
enum WalletCardFilter: String, CaseIterable, Identifiable {
    case cards = "Cards"
    case passes = "Passes"
    case all = "All"

    var id: String { rawValue }

    func matches(_ kind: WalletItemKind) -> Bool {
        switch self {
        case .cards: return kind == .card
        case .passes: return kind == .pass
        case .all: return true
        }
    }
}

/// Classifies Apple Wallet `.pkpass` bundles into payment/access cards vs
/// standard barcode passes and lists the artwork filenames to look up.
enum WalletPassClassifier {
    private static let cardTypePrefixes = [
        "paymentpass.",
        "secureelementpass.",
        "accesspass.",
        "identitypass.",
    ]

    private static let cardJSONKeys: Set<String> = [
        "paymentNetwork",
        "paymentCard",
        "primaryAccountIdentifier",
        "primaryAccountNumberSuffix",
        "deviceAccountIdentifier",
        "deviceAccountNumberSuffix",
        "fpanIdentifier",
        "associatedApplicationIdentifiers",
        "cardType",
        "secureElementPass",
    ]

    private static let barcodePassStyleKeys: Set<String> = [
        "boardingPass",
        "coupon",
        "eventTicket",
        "generic",
        "storeCard",
    ]

    /// Artwork filenames specific to Apple Wallet cards, in descending quality order.
    static let cardFaceAssetNames: [String] = [
        "cardBackgroundCombined@3x.png",
        "cardBackgroundCombined@2x.png",
        "cardBackgroundCombined.png",
        "cardBackgroundCombined.pdf",
        "diffuse@3x.png",
        "diffuse@2x.png",
    ]

    /// Fallback artwork filenames that may appear on standard passes or older cards.
    static let fallbackAssetNames: [String] = [
        "background@3x.png",
        "background@2x.png",
        "background.png",
        "background.pdf",
        "strip@3x.png",
        "strip@2x.png",
        "strip.png",
        "strip.pdf",
    ]

    static let allArtworkAssetNames: [String] = cardFaceAssetNames + fallbackAssetNames

    /// Returns whether `pass.json` alone conclusively classifies the pass without
    /// needing to inspect artwork files on disk.
    static func classifyFromJSON(_ json: [String: Any]) -> WalletItemKind? {
        if let typeId = (json["passTypeIdentifier"] as? String)?.lowercased(),
           cardTypePrefixes.contains(where: { typeId.hasPrefix($0) }) {
            return .card
        }

        for key in cardJSONKeys where json[key] != nil {
            return .card
        }

        // Standard PassKit barcode pass styles (boarding pass, coupon, event ticket,
        // generic pass, store card). Checked before asset filenames so flashing a
        // custom skin onto a pass does not reclassify it as a card.
        for key in barcodePassStyleKeys where json[key] != nil {
            return .pass
        }

        return nil
    }

    /// Classifies a `.pkpass` from its `pass.json` dictionary and whether
    /// card-face artwork (`cardBackgroundCombined*` or `diffuse*`) is present.
    static func classify(json: [String: Any]?, hasCardFaceAsset: Bool) -> WalletItemKind {
        if let json {
            if let decided = classifyFromJSON(json) {
                return decided
            }

            if hasCardFaceAsset {
                return .card
            }

            if let typeId = (json["passTypeIdentifier"] as? String)?.lowercased(),
               typeId.hasPrefix("pass.") {
                return .pass
            }

            return .card
        }

        return .card
    }
}

struct CardItem: Identifiable, Equatable {
    let id: String
    var kind: WalletItemKind = .card
    var isSelected: Bool = true
    var displayName: String? = nil
    var paymentNetwork: String? = nil
    var isVerified: Bool = true
    var hasCustomSkinFile: Bool = false
    var customSkinRevision: Int = 0
    var customImageData: Data? = nil  // Optional in-memory PNG data (1536x969)
    var customImage: UIImage? = nil   // Optional in-memory UIImage
    var installedImage: UIImage? = nil // Optional in-memory installed artwork

    init(
        id: String,
        kind: WalletItemKind = .card,
        displayName: String? = nil,
        paymentNetwork: String? = nil,
        isSelected: Bool = true,
        isVerified: Bool = true,
        hasCustomSkinFile: Bool = false,
        customSkinRevision: Int = 0,
        customImageData: Data? = nil,
        customImage: UIImage? = nil,
        installedImage: UIImage? = nil
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.paymentNetwork = paymentNetwork
        self.isSelected = isSelected
        self.isVerified = isVerified
        self.hasCustomSkinFile = hasCustomSkinFile
        self.customSkinRevision = customSkinRevision
        self.customImageData = customImageData
        self.customImage = customImage
        self.installedImage = installedImage
    }

    var uiImage: UIImage? {
        customImage ?? (customImageData.flatMap { UIImage(data: $0) }) ?? installedImage
    }

    /// Whether a skin has been chosen for this card in the app.
    var hasCustomSkin: Bool {
        hasCustomSkinFile || customImage != nil || customImageData != nil
    }

    var title: String {
        if let name = displayName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        if let net = paymentNetwork, !net.isEmpty {
            let network = localized(net)
            return net.hasSuffix("Card") ? network : localized("%@ Card", network)
        }
        return kind == .pass ? localized("Wallet Pass") : localized("Payment Card")
    }

    /// Normalizes and cleans a card identifier, stripping paths, extensions (.pkpass, .cache),
    /// quotes, and whitespace. Validates length and format.
    static func cleanCardId(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "'\",()<>;[]{}"))
        if s.contains("/") {
            s = (s as NSString).lastPathComponent
        }
        for ext in [".pkpass", ".cache", ".pkcache"] {
            if s.hasSuffix(ext) {
                s = String(s.dropLast(ext.count))
            }
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "'\",()<>;[]{}. "))
        if s.count >= 20 && s.count <= 64 && !s.contains("/") {
            if s.count == 36 && s.filter({ $0 == "-" }).count == 4 {
                return nil // UUID format, not a card hash
            }
            return s
        }
        return nil
    }

    static func == (lhs: CardItem, rhs: CardItem) -> Bool {
        lhs.id == rhs.id &&
        lhs.kind == rhs.kind &&
        lhs.isSelected == rhs.isSelected &&
        lhs.displayName == rhs.displayName &&
        lhs.paymentNetwork == rhs.paymentNetwork &&
        lhs.isVerified == rhs.isVerified &&
        lhs.hasCustomSkinFile == rhs.hasCustomSkinFile &&
        lhs.customSkinRevision == rhs.customSkinRevision &&
        lhs.customImage === rhs.customImage &&
        lhs.installedImage === rhs.installedImage &&
        (lhs.customImageData?.count == rhs.customImageData?.count)
    }
}


enum AppTab: String, CaseIterable, Identifiable {
    case access = "Access"
    case walletCards = "Wallet Cards"
    case passcodeThemes = "Passcode"
    case wallpapers = "Wallpapers"
    var id: String { rawValue }
}

enum PaymentNetwork: String, CaseIterable, Codable {
    case visa = "Visa"
    case mastercard = "Mastercard"
    case amex = "American Express"
    case unionPay = "UnionPay"
    case discover = "Discover"
    case jcb = "JCB"
    case appleCard = "Apple Card"
    case transit = "Transit Card"
    case unknown = "Payment Card"

    var displayName: String { rawValue }
}

struct PasscodeThemeInfo: Identifiable {
    var id: String { filePath }
    let name: String
    let filePath: String
    let fileCount: Int
    let keysPreview: [String: UIImage]
    var rawKeyData: [String: Data] = [:]
}

enum CreatorMode: String, CaseIterable, Identifiable {
    case applyTheme = "Apply .passthm"
    case themeCreator = "Create Theme"
    var id: String { rawValue }
}

enum SliceMode: String, CaseIterable, Identifiable {
    case posterSlice = "Poster Slice"
    case individualKeys = "Individual Keys"
    var id: String { rawValue }
}

enum PasscodeLanguageTarget: String, CaseIterable, Identifiable {
    case all = "All Languages (Universal)"
    case uk = "Ukrainian (uk)"
    case ru = "Russian (ru)"
    case en = "English (en)"
    case other = "Other / Fallback"
    case es = "Spanish (es)"
    case de = "German (de)"
    case fr = "French (fr)"
    case pl = "Polish (pl)"
    case it = "Italian (it)"
    case pt = "Portuguese (pt)"
    case tr = "Turkish (tr)"
    case ja = "Japanese (ja)"
    case ko = "Korean (ko)"
    case zh = "Chinese (zh)"
    case ar = "Arabic (ar)"
    case he = "Hebrew (he)"

    var id: String { rawValue }

    var code: String {
        switch self {
        case .all: return "all"
        case .uk: return "uk"
        case .ru: return "ru"
        case .en: return "en"
        case .other: return "other"
        case .es: return "es"
        case .de: return "de"
        case .fr: return "fr"
        case .pl: return "pl"
        case .it: return "it"
        case .pt: return "pt"
        case .tr: return "tr"
        case .ja: return "ja"
        case .ko: return "ko"
        case .zh: return "zh"
        case .ar: return "ar"
        case .he: return "he"
        }
    }
}

enum PasscodeBoldTarget: String, CaseIterable, Identifiable {
    case both = "Universal (Regular + Bold)"
    case boldOnly = "Bold Text Only (Fast)"
    case regularOnly = "Regular Font Only (Fast)"

    var id: String { rawValue }

    var code: String {
        switch self {
        case .both: return "both"
        case .boldOnly: return "bold"
        case .regularOnly: return "regular"
        }
    }
}

enum KeypadLocales {
    static let all: [String] = [
        "en", "other", "ru", "uk", "es", "fr", "de", "it", "pt", "tr", "pl", "nl", "ja", "ko", "zh", "ar", "he"
    ]

    static let cyrillicRU: [String: String] = [
        "2": "А Б В Г",
        "3": "Д Е Ж З",
        "4": "И Й К Л",
        "5": "М Н О П",
        "6": "Р С Т У",
        "7": "Ф Х Ц Ч",
        "8": "Ш Щ Ъ Ы",
        "9": "Ь Э Ю Я",
    ]

    static let cyrillicUK: [String: String] = [
        "2": "А Б В Г",
        "3": "Д Е Ж З",
        "4": "І Ї Й К",
        "5": "Л М Н О",
        "6": "П Р С Т",
        "7": "У Ф Х Ц",
        "8": "Ч Ш Щ Ь",
        "9": "Ю Я",
    ]
}

// MARK: - Keypad Layout (matching AirCard exactly)

struct KeypadButtonGeometry: Identifiable {
    var id: String { digit }
    let digit: String
    let letters: String
    let row: Int
    let col: Int
}

enum KeypadLayout {
    static let buttonDiameter: CGFloat = 75.0
    static let gridWidth: CGFloat = 305.0
    static let gridHeight: CGFloat = 1148.0 / 3.0   // ≈382.67
    static let colWidth: CGFloat = 305.0 / 3.0        // ≈101.67
    static let rowHeight: CGFloat = 1148.0 / 12.0     // ≈95.67

    static let allButtons: [KeypadButtonGeometry] = [
        KeypadButtonGeometry(digit: "1", letters: "",        row: 0, col: 0),
        KeypadButtonGeometry(digit: "2", letters: "A B C",  row: 0, col: 1),
        KeypadButtonGeometry(digit: "3", letters: "D E F",  row: 0, col: 2),
        KeypadButtonGeometry(digit: "4", letters: "G H I",  row: 1, col: 0),
        KeypadButtonGeometry(digit: "5", letters: "J K L",  row: 1, col: 1),
        KeypadButtonGeometry(digit: "6", letters: "M N O",  row: 1, col: 2),
        KeypadButtonGeometry(digit: "7", letters: "P Q R S",row: 2, col: 0),
        KeypadButtonGeometry(digit: "8", letters: "T U V",  row: 2, col: 1),
        KeypadButtonGeometry(digit: "9", letters: "W X Y Z",row: 2, col: 2),
        KeypadButtonGeometry(digit: "0", letters: "+",      row: 3, col: 1),
    ]

    static let subtexts: [String: String] = [
        "0": "+",  "1": "",      "2": "A B C",  "3": "D E F",
        "4": "G H I", "5": "J K L", "6": "M N O",
        "7": "P Q R S", "8": "T U V", "9": "W X Y Z"
    ]
}

// MARK: - Safe Image Engine (iOS: UIGraphicsImageRenderer with automatic orientation and downsampling)

enum ImageEngine {

    /// Decodes image data directly at reduced dimensions using ImageIO.
    /// Never loads the full uncompressed 48MP bitmap into memory, preventing Jetsam OOM crashes.
    static func safeImageFromData(_ data: Data, maxDimension: CGFloat = 2048) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else {
            return UIImage(data: data).map { normalizeAndDownsample($0, maxDimension: maxDimension) }
        }
        let downsampleOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension
        ] as CFDictionary
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(data: data).map { normalizeAndDownsample($0, maxDimension: maxDimension) }
    }

    /// Official artwork uses the first page. Custom cards require one page and
    /// draw it directly into the card bounds so even a narrow crop stays crisp.
    static func renderPDF(_ data: Data, maxDimension: CGFloat = 1536, asCard: Bool = false) -> UIImage? {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider),
              document.isUnlocked,
              !asCard || document.numberOfPages == 1,
              let page = document.page(at: 1) else {
            return nil
        }
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0, box.width.isFinite, box.height.isFinite else { return nil }
        let pageSize = page.rotationAngle % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        let size = asCard ? CGSize(width: 1536, height: 969) : pageSize
        let scale = maxDimension / max(size.width, size.height)
        let targetSize = CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded())
        )
        let drawRect = asCard ? aspectFillRect(pageSize, in: targetSize) : CGRect(origin: .zero, size: targetSize)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false

        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            cg.interpolationQuality = .high
            cg.translateBy(x: 0, y: targetSize.height)
            cg.scaleBy(x: 1, y: -1)
            let transform = page.getDrawingTransform(
                .cropBox,
                rect: drawRect,
                rotate: 0,
                preserveAspectRatio: true
            )
            cg.concatenate(transform)
            cg.drawPDFPage(page)
        }
    }

    /// Normalizes image orientation and downsamples huge camera images (48MP/RAW)
    /// to avoid Jetsam OOM crashes on iOS.
    static func normalizeAndDownsample(_ image: UIImage, maxDimension: CGFloat = 2048) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }

        let scale = min(1.0, maxDimension / max(size.width, size.height))
        let targetSize = CGSize(width: max(1, floor(size.width * scale)),
                                height: max(1, floor(size.height * scale)))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false

        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    private static func aspectFillRect(_ imgSize: CGSize, in targetSize: CGSize) -> CGRect {
        let scale = max(targetSize.width / imgSize.width, targetSize.height / imgSize.height)
        let scaledSize = CGSize(width: imgSize.width * scale, height: imgSize.height * scale)
        let origin = CGPoint(x: (targetSize.width - scaledSize.width) / 2,
                             y: (targetSize.height - scaledSize.height) / 2)
        return CGRect(origin: origin, size: scaledSize)
    }

    /// Resize image to specific size.
    static func resizeImage(_ image: UIImage, targetSize: CGSize) -> Data? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let out = renderer.image { _ in
            image.draw(in: aspectFillRect(image.size, in: targetSize))
        }
        return out.pngData()
    }

    /// Resize image to exactly 1536×969 PNG — for Wallet card skin preview and primary storage.
    static func prepareCardImage(from image: UIImage) -> Data? {
        let normalized = normalizeAndDownsample(image, maxDimension: 2560)
        return resizeImage(normalized, targetSize: CGSize(width: 1536, height: 969))
    }

    /// Prepares all exact resolution files for Apple Wallet pass skins.
    /// Perfectly fits standard, Plus, Pro, and Pro Max screens.
    /// Emits cardBackgroundCombined, diffuse, background, and strip so all Apple Pay passes are covered.
    static func prepareAllCardSkins(from image: UIImage, originalPDF: Data? = nil) -> [String: Data] {
        let normalized = normalizeAndDownsample(image, maxDimension: 2560)
        var skins: [String: Data] = [:]

        let bg3x = resizeImage(normalized, targetSize: CGSize(width: 1536, height: 969))
        let bg2x = resizeImage(normalized, targetSize: CGSize(width: 1024, height: 646))

        if let data3x = bg3x {
            skins["cardBackgroundCombined@3x.png"] = data3x
            skins["diffuse@3x.png"] = data3x
            skins["background@3x.png"] = data3x
            skins["strip@3x.png"] = data3x
        }
        if let data2x = bg2x {
            skins["cardBackgroundCombined@2x.png"] = data2x
            skins["diffuse@2x.png"] = data2x
            skins["background@2x.png"] = data2x
            skins["strip@2x.png"] = data2x
        }

        let pdfData: Data
        if let originalPDF {
            pdfData = originalPDF
        } else {
            let pdfRect = CGRect(x: 0, y: 0, width: 1536, height: 969)
            pdfData = UIGraphicsPDFRenderer(bounds: pdfRect).pdfData { ctx in
                ctx.beginPage()
                normalized.draw(in: pdfRect)
            }
        }
        skins["cardBackgroundCombined.pdf"] = pdfData
        skins["background.pdf"] = pdfData
        skins["strip.pdf"] = pdfData

        return skins
    }


    /// Slice a poster image into per-button tiles safely using UIGraphicsImageRenderer.
    /// Never crashes on color spaces, orientations, or memory limits.
    static func slicePoster(
        image: UIImage,
        zoom: CGFloat = 1.0,
        offset: CGPoint = .zero,
        maskToCircles: Bool = false
    ) -> [String: UIImage] {
        let normalized = normalizeAndDownsample(image, maxDimension: 2048)
        let imgW = normalized.size.width
        let imgH = normalized.size.height
        guard imgW > 0, imgH > 0 else { return [:] }

        let gridW: CGFloat = 915.0
        let gridH: CGFloat = 1148.0
        let colW: CGFloat  = 305.0
        let rowH: CGFloat  = 287.0

        let imgAspect  = imgW / imgH
        let gridAspect = gridW / gridH

        let safeZoom = max(0.2, min(5.0, zoom))
        let scaledW: CGFloat
        let scaledH: CGFloat
        if imgAspect > gridAspect {
            scaledH = gridH * safeZoom
            scaledW = scaledH * imgAspect
        } else {
            scaledW = gridW * safeZoom
            scaledH = scaledW / imgAspect
        }

        let imageX = (gridW - scaledW) / 2.0 + offset.x * 3.0
        let imageY = (gridH - scaledH) / 2.0 + offset.y * 3.0

        var results: [String: UIImage] = [:]

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false

        for btn in KeypadLayout.allButtons {
            if maskToCircles {
                // Circle Buttons mode: Exact circular button tile (225×225) matching button diameter exactly
                let cellX: CGFloat = CGFloat(btn.col) * colW
                let cellY: CGFloat = CGFloat(btn.row) * rowH
                let btnCenterX = cellX + colW / 2.0
                let btnCenterY = cellY + rowH / 2.0
                let d: CGFloat = 225.0
                let circleOriginX = btnCenterX - d / 2.0
                let circleOriginY = btnCenterY - d / 2.0

                let tileSize = CGSize(width: d, height: d)
                let destX = imageX - circleOriginX
                let destY = imageY - circleOriginY

                let renderer = UIGraphicsImageRenderer(size: tileSize, format: format)
                let tile = autoreleasepool {
                    renderer.image { _ in
                        let circlePath = UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: d, height: d))
                        circlePath.addClip()
                        normalized.draw(in: CGRect(x: destX, y: destY, width: scaledW, height: scaledH))
                    }
                }
                results[btn.digit] = tile
            } else {
                // Seamless Poster mode: Unclipped cell tile (305×287 or 915×287 for key 0)
                let isZeroSeamless = (btn.digit == "0")
                let tileW: CGFloat = isZeroSeamless ? gridW : colW
                let tileH: CGFloat = rowH
                let tileSize = CGSize(width: tileW, height: tileH)

                let cellX: CGFloat = isZeroSeamless ? 0.0 : CGFloat(btn.col) * colW
                let cellY: CGFloat = CGFloat(btn.row) * rowH

                let destX = imageX - cellX
                let destY = imageY - cellY

                let renderer = UIGraphicsImageRenderer(size: tileSize, format: format)
                let tile = autoreleasepool {
                    renderer.image { _ in
                        normalized.draw(in: CGRect(x: destX, y: destY, width: scaledW, height: scaledH))
                    }
                }
                results[btn.digit] = tile
            }
        }

        return results
    }

    /// Crop image into a circle safely (for individual key mode).
    static func cropToCircle(
        image: UIImage,
        targetSize: CGSize = CGSize(width: 225, height: 225),
        circleDiameter: CGFloat = 222.0,
        zoom: CGFloat = 1.0,
        offset: CGPoint = .zero
    ) -> UIImage? {
        let normalized = normalizeAndDownsample(image, maxDimension: 1024)
        let imgW = normalized.size.width
        let imgH = normalized.size.height
        guard imgW > 0, imgH > 0 else { return nil }

        let safeZoom = max(0.2, min(5.0, zoom))
        let baseScale = max(circleDiameter / imgW, circleDiameter / imgH) * safeZoom
        let scaledW = imgW * baseScale
        let scaledH = imgH * baseScale

        let circleX = (targetSize.width  - circleDiameter) / 2.0
        let circleY = (targetSize.height - circleDiameter) / 2.0

        let destX = circleX + (circleDiameter - scaledW) / 2.0 + offset.x * 3.0
        let destY = circleY + (circleDiameter - scaledH) / 2.0 + offset.y * 3.0

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false

        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { ctx in
            let circlePath = UIBezierPath(ovalIn: CGRect(x: circleX, y: circleY,
                                                         width: circleDiameter, height: circleDiameter))
            circlePath.addClip()
            normalized.draw(in: CGRect(x: destX, y: destY, width: scaledW, height: scaledH))
        }
    }

    static func pngData(from image: UIImage) -> Data? {
        image.pngData()
    }
}

// MARK: - PhotosPickerItem Universal Image Loader

extension PhotosPickerItem {
    /// Loads a UIImage from the photo picker item, handling HEIC, Live Photos, ProRAW, and iCloud downloads safely.
    func loadUIImage(maxDimension: CGFloat = 2048) async -> UIImage? {
        // 1. Transferable DataRepresentation (automatic conversion to standard format)
        struct ImageTransferable: Transferable {
            let data: Data
            static var transferRepresentation: some TransferRepresentation {
                DataRepresentation(importedContentType: .image) { data in
                    ImageTransferable(data: data)
                }
            }
        }
        if let result = try? await self.loadTransferable(type: ImageTransferable.self) {
            if let img = ImageEngine.safeImageFromData(result.data, maxDimension: maxDimension) {
                return img
            }
        }

        // 2. Direct raw data
        if let data = try? await self.loadTransferable(type: Data.self) {
            if let img = ImageEngine.safeImageFromData(data, maxDimension: maxDimension) {
                return img
            }
        }

        // 3. File representation fallback (ideal for large camera roll photos)
        struct FileImageTransferable: Transferable {
            let url: URL
            static var transferRepresentation: some TransferRepresentation {
                FileRepresentation(importedContentType: .image) { received in
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString + "_" + received.file.lastPathComponent)
                    try? FileManager.default.copyItem(at: received.file, to: tmp)
                    return FileImageTransferable(url: tmp)
                }
            }
        }
        if let fileResult = try? await self.loadTransferable(type: FileImageTransferable.self) {
            defer { try? FileManager.default.removeItem(at: fileResult.url) }
            if let data = try? Data(contentsOf: fileResult.url),
               let img = ImageEngine.safeImageFromData(data, maxDimension: maxDimension) {
                return img
            }
        }

        return nil
    }
}

struct PasscodeCacheResetResult: Equatable {
    let inspectedDirectories: Int
    let removedFiles: Int
    let failedFiles: Int
}

// MARK: - PasscodeThemePackager (.passthm archive and its file names)

enum PasscodeThemePackager {

    static let allCacheVersions: [String] = ["TelephonyUI-10", "TelephonyUI-9", "TelephonyUI-8"]

    /// Clears cached keypad files inside existing `TelephonyUI-*` directories
    /// (preserving the directories themselves) so iOS regenerates the default
    /// passcode keypad on next lock or restart.
    static func clearKeypadCaches(
        in cachesRoot: String,
        versions: [String] = allCacheVersions,
        isDirectory: (String) -> Bool,
        list: (String) throws -> [HotdogEntry],
        remove: (String) throws -> Void,
        log: (String) -> Void = { _ in }
    ) throws -> PasscodeCacheResetResult {
        var inspectedDirectories = 0
        var removedFiles = 0
        var failedFiles = 0

        for version in versions {
            let dir = "\(cachesRoot)/\(version)"
            guard isDirectory(dir) else { continue }
            inspectedDirectories += 1
            let entries = try list(dir)
            var dirRemoved = 0
            for entry in entries where !entry.isDirectory {
                do {
                    try remove(entry.path)
                    removedFiles += 1
                    dirRemoved += 1
                } catch {
                    failedFiles += 1
                    log(localized("  ⚠️ Could not remove %@: %@", entry.name, error.localizedDescription))
                }
            }
            if dirRemoved > 0 {
                log(localized("  ✅ Cleared %lld cached file(s) from %@", dirRemoved, version))
            }
        }

        return PasscodeCacheResetResult(
            inspectedDirectories: inspectedDirectories,
            removedFiles: removedFiles,
            failedFiles: failedFiles
        )
    }

    /// The TelephonyUI cache file names one keypad image is installed under:
    /// the blank-subtext variant, the Latin subtext and its spaceless spelling,
    /// and the Cyrillic subtexts for Russian and Ukrainian. In universal mode
    /// every language gets both Cyrillic variants.
    static func keypadFileNames(digit: String, language: String, boldSuffix: String, universal: Bool) -> [String] {
        if digit == "1" {
            return ["\(language)-1---white\(boldSuffix).png"]
        }
        let subtext = KeypadLayout.subtexts[digit] ?? ""
        var names = ["\(language)-\(digit)---white\(boldSuffix).png"]
        if !subtext.isEmpty {
            names.append("\(language)-\(digit)-\(subtext)--white\(boldSuffix).png")
            let spaceless = subtext.replacingOccurrences(of: " ", with: "")
            if spaceless != subtext {
                names.append("\(language)-\(digit)-\(spaceless)--white\(boldSuffix).png")
            }
        }
        if (language == "ru" || universal), let ru = KeypadLocales.cyrillicRU[digit] {
            names.append("\(language)-\(digit)-\(ru)--white\(boldSuffix).png")
        }
        if (language == "uk" || universal), let uk = KeypadLocales.cyrillicUK[digit] {
            names.append("\(language)-\(digit)-\(uk)--white\(boldSuffix).png")
        }
        return names
    }

    static func targetVersions(_ telephonyVersion: String) -> [String] {
        (telephonyVersion == "all" || telephonyVersion.isEmpty)
            ? ["TelephonyUI-10", "TelephonyUI-9", "TelephonyUI-8"]
            : [telephonyVersion]
    }

    static func languages(for target: PasscodeLanguageTarget) -> [String] {
        if target == .all { return KeypadLocales.all }
        return target.code == "other" ? ["other"] : [target.code, "other"]
    }

    static func boldSuffixes(for target: PasscodeBoldTarget) -> [String] {
        switch target {
        case .both: return ["", "-bold"]
        case .boldOnly: return ["-bold"]
        case .regularOnly: return [""]
        }
    }

    /// Builds a .passthm archive: one folder per TelephonyUI cache version, the
    /// keypad images for every configured language and weight variant, and the
    /// empty `_big` marker that makes iOS load the high-resolution assets.
    static func buildPassthm(
        keys: [String: UIImage],
        telephonyVersion: String = "all",
        language: PasscodeLanguageTarget = .all,
        bold: PasscodeBoldTarget = .both
    ) throws -> Data {
        let manager = FileManager.default
        let stage = manager.temporaryDirectory
            .appendingPathComponent("passthm_\(UUID().uuidString)", isDirectory: true)
        let archiveURL = manager.temporaryDirectory
            .appendingPathComponent("passthm_\(UUID().uuidString).zip")
        try manager.createDirectory(at: stage, withIntermediateDirectories: true)
        defer {
            try? manager.removeItem(at: stage)
            try? manager.removeItem(at: archiveURL)
        }

        let languages = PasscodeThemePackager.languages(for: language)
        let suffixes = PasscodeThemePackager.boldSuffixes(for: bold)
        for version in PasscodeThemePackager.targetVersions(telephonyVersion) {
            let dir = stage.appendingPathComponent(version, isDirectory: true)
            try manager.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent("_big"))
            for (digit, image) in keys {
                guard let png = image.pngData() else { continue }
                for lang in languages {
                    for suffix in suffixes {
                        for name in PasscodeThemePackager.keypadFileNames(
                            digit: digit, language: lang, boldSuffix: suffix, universal: language == .all) {
                            try png.write(to: dir.appendingPathComponent(name))
                        }
                    }
                }
            }
        }
        // The version folders become the archive's root entries.
        try manager.zipItem(at: stage, to: archiveURL, shouldKeepParent: false, compressionMethod: .none)
        return try Data(contentsOf: archiveURL)
    }
}

// MARK: - PasscodeThemeReader (.passthm → key images)

enum PasscodeThemeReader {

    /// Extract key-button images from a .passthm zip file.
    /// Returns a dict [digit → UIImage], raw data dict [digit → Data], and the total file count.
    static func inspect(url: URL) -> (keys: [String: UIImage], rawData: [String: Data], fileCount: Int)? {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("passthm_inspect_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        do {
            try FileManager.default.unzipItem(at: url, to: tempDir)
        } catch {
            return nil
        }

        let files = (FileManager.default.subpaths(atPath: tempDir.path) ?? [])
        guard !files.isEmpty else { return nil }

        var keys: [String: UIImage] = [:]
        var rawData: [String: Data] = [:]
        var fileCount = 0

        for file in files {
            guard !file.hasPrefix("."), !file.contains("__MACOSX") else { continue }
            let lower = file.lowercased()
            guard lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") else { continue }

            fileCount += 1
            let filename = (file as NSString).lastPathComponent
            if let digit = extractDigit(from: filename) {
                if keys[digit] == nil {
                    let filePath = tempDir.appendingPathComponent(file).path
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)) {
                        rawData[digit] = data
                        if let img = ImageEngine.safeImageFromData(data, maxDimension: 512) {
                            keys[digit] = img
                        }
                    }
                }
            }
        }

        return keys.isEmpty ? nil : (keys, rawData, fileCount)
    }

    /// Extract digit matching AirCard's regex logic for themes
    static func extractDigit(from filename: String) -> String? {
        let stem = (filename as NSString).deletingPathExtension
        let stemClean = stem
            .replacingOccurrences(of: "--white", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "-white", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "@3x", with: "")
            .replacingOccurrences(of: "@2x", with: "")

        // 1. AirCard pattern: (?:^[a-zA-Z]+-)?([0-9*#])(?:-([^-\n]+))?
        if let regex = try? NSRegularExpression(pattern: #"(?:^[a-zA-Z]+-)?([0-9*#])"#, options: .caseInsensitive) {
            let nsString = stemClean as NSString
            let match = regex.firstMatch(in: stemClean, range: NSRange(location: 0, length: nsString.length))
            if let match = match, match.numberOfRanges > 1 {
                let range = match.range(at: 1)
                if range.location != NSNotFound {
                    let d = nsString.substring(with: range)
                    if "0123456789".contains(d) { return d }
                }
            }
        }

        // 2. Fallback: search for single digit in filename
        for ch in stemClean {
            if "0123456789".contains(ch) { return String(ch) }
        }
        return nil
    }
}
