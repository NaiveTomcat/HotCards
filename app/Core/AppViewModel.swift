//
//  AppViewModel.swift
//  HotCards
//
//  State and orchestration for the three features: Apple Wallet card skins,
//  passcode dialer themes and PosterBoard wallpapers. Every file operation goes
//  through HotdogFS, which obtains its access from the hotd0g sandbox escape
//  instead of a pairing record and a loopback VPN.
//

import Foundation
import Photos
import UIKit
import SwiftUI

// MARK: - AppViewModel

@MainActor
final class AppViewModel: ObservableObject {

    static weak var shared: AppViewModel? = nil

    // MARK: - Access (hotd0g)

    @Published var accessStatus: String = ""
    @Published var accessReady: Bool = false
    @Published var hasCarrier: Bool = false
    @Published var isProbingAccess: Bool = false
    @Published var accessProbeLog: [String] = []

    // MARK: - Tab

    @Published var selectedTab: AppTab = .access

    // MARK: - Wallet Cards tab

    @Published var cards: [CardItem] = []
    @Published var cardFilter: WalletCardFilter = .cards
    @Published var cardArtworkEpoch: Int = 0
    @Published var isExportingCardArtwork: Bool = false
    @Published var cardFlashPhase: FlashPhase = .idle
    @Published var cardFlashProgress: Double = 0
    @Published var cardFlashLog: [String] = []

    var visibleCards: [CardItem] {
        cards.filter { cardFilter.matches($0.kind) }
    }

    var cardKindCount: Int {
        cards.reduce(0) { $0 + ($1.kind == .card ? 1 : 0) }
    }

    var passKindCount: Int {
        cards.reduce(0) { $0 + ($1.kind == .pass ? 1 : 0) }
    }

    private var cardScanTask: Task<Void, Never>?

    enum FlashPhase: Equatable {
        case idle, running, done(ok: Bool)
    }

    // MARK: - Passcode Themes tab

    @Published var passcodeMode: CreatorMode = .applyTheme
    @Published var loadedTheme: PasscodeThemeInfo? = nil
    @Published var documentsThemes: [String] = []
    @Published var sliceMode: SliceMode = .posterSlice

    // Poster slice
    @Published var posterImage: UIImage? = nil
    @Published var posterZoom: CGFloat = 1.0
    @Published var posterOffset: CGPoint = .zero
    @Published var maskToCircles: Bool = false
    @Published var slicedKeys: [String: UIImage] = [:]

    // Individual keys
    @Published var customKeys: [String: UIImage] = [:]
    @Published var rawIndividualImages: [String: UIImage] = [:]
    @Published var individualOffsets: [String: CGPoint] = [:]
    @Published var individualZooms: [String: CGFloat] = [:]
    @Published var selectedKeyDigit: String? = nil

    @Published var passthmFlashPhase: FlashPhase = .idle
    @Published var passthmFlashProgress: Double = 0
    @Published var passthmFlashLog: [String] = []
    @Published var isResettingPasscodeKeypad: Bool = false

    // MARK: - Tendies / Wallpapers tab

    @Published var tendieItems: [TendieItem] = []
    @Published var posterBoardContainer: String = ""
    @Published var isDetectingContainer: Bool = false
    @Published var resetPBProtections: Bool = true
    @Published var tendiesFlashPhase: FlashPhase = .idle
    @Published var tendiesFlashProgress: Double = 0
    @Published var tendiesFlashLog: [String] = []
    @Published var isNeoSpringing: Bool = false

    // MARK: - Shared

    @Published var errorMessage: String? = nil
    @Published var log: [String] = []
    @Published var showSuccessAlert: Bool = false
    @Published var successAlertMessage: String = ""
    @Published var exportedThemeURL: URL? = nil
    @Published var showShareSheet: Bool = false

    static var detectedDeviceLanguage: PasscodeLanguageTarget {
        let code = Locale.preferredLanguages.first?.components(separatedBy: "-").first?.lowercased() ?? "en"
        for target in PasscodeLanguageTarget.allCases {
            if target.code == code { return target }
        }
        return .en
    }

    @Published var targetTelephonyVersion: String = "TelephonyUI-10"
    @Published var passcodeLanguageTarget: PasscodeLanguageTarget = AppViewModel.detectedDeviceLanguage
    @Published var passcodeBoldTarget: PasscodeBoldTarget = .both

    /// Where Apple Wallet keeps its payment passes.
    nonisolated static let passesCardsRoot = HotdogFS.libraryRoot + "/Passes/Cards"

    private let storageKeys = ["hotcards.cards"]

    init() {
        Self.shared = self
        HDSetLogger { line in
            DispatchQueue.main.async { AppViewModel.shared?.log.append(line) }
        }
        loadSavedCards()
        scanDocumentsDirectory()
        posterBoardContainer = UserDefaults.standard.string(forKey: "hotcards.posterboard_container") ?? ""
        loadSavedTendies()
        refreshAccessStatus()
        // Launch argument for unattended device runs: start the access check.
        if ProcessInfo.processInfo.arguments.contains("-hotdog-selftest") {
            runAccessProbe()
        }
    }

    // MARK: - Access (hotd0g)

    /// Refreshes the service and carrier state. The XPC probe runs off the main
    /// thread because it waits for the Siri Shortcuts service to answer.
    func refreshAccessStatus() {
        hasCarrier = HDHasCarrier()
        accessStatus = HDStatus()
        Task.detached { [weak self] in
            guard let self else { return }
            let answering = HDServiceAnswering()
            let carrier = HDHasCarrier()
            let status = HDStatus()
            await MainActor.run {
                self.hasCarrier = carrier
                self.accessStatus = status
                self.accessReady = answering && carrier
            }
        }
    }

    /// Stores the folder the user picked in the document picker as the carrier
    /// whose FileProvider prefix the forged bookmarks reuse.
    func setCarrier(url: URL) {
        if HDSetCarrierURL(url) {
            accessProbeLog.append(localized("✅ Carrier saved from %@", url.lastPathComponent))
        } else {
            accessProbeLog.append(localized("❌ %@ has no FileProvider bookmark; pick a folder under On My iPhone", url.lastPathComponent))
        }
        refreshAccessStatus()
    }

    /// Grants every root the app works in and lists what it finds there.
    func runAccessProbe() {
        guard !isProbingAccess else { return }
        isProbingAccess = true
        accessProbeLog.removeAll()
        Task.detached { [weak self] in
            guard let self else { return }
            var connectError: NSString?
            if HDConnect(&connectError) {
                await self.appendAccessLog(localized("✅ Siri Shortcuts service answered"))
            } else {
                await self.appendAccessLog(localized("❌ Siri Shortcuts service: %@", (connectError as String?) ?? HDStatus()))
            }
            if HDHasCarrier() {
                await self.appendAccessLog(localized("✅ FileProvider carrier available"))
            } else {
                await self.appendAccessLog(localized("⚠️ No FileProvider carrier yet; pick a folder under On My iPhone"))
            }
            let targets = [
                Self.passesCardsRoot,
                HotdogFS.libraryRoot + "/Caches",
                HotdogFS.containersRoot + "/Data/Application",
                HotdogFS.mediaRoot,
            ]
            for target in targets {
                do {
                    let entries = try HotdogFS.shared.list(target)
                    let writable = HotdogFS.shared.isWritable(target)
                    await self.appendAccessLog(localized("✅ %@: %lld entries, writable: %@", target, entries.count, localized(writable ? "yes" : "no")))
                    for entry in entries.prefix(6) {
                        await self.appendAccessLog(localized("    %@ %@", entry.isDirectory ? "d" : "-", entry.name))
                    }
                } catch {
                    await self.appendAccessLog(localized("❌ %@: %@", target, error.localizedDescription))
                }
            }
            let status = HDStatus()
            let carrier = HDHasCarrier()
            await MainActor.run {
                self.isProbingAccess = false
                self.hasCarrier = carrier
                self.accessStatus = status
                self.accessReady = HDServiceAnswering() && carrier
            }
        }
    }

    private func appendAccessLog(_ line: String) {
        accessProbeLog.append(line)
    }

    // MARK: - Documents directory scanner

    /// Scans the app's Documents folder (visible in Files as "On My iPhone › HotCards")
    /// for .passthm themes and .tendies wallpapers dropped by the user.
    func scanDocumentsDirectory() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: docs.path) else { return }
        documentsThemes = items.filter { $0.lowercased().hasSuffix(".passthm") }.sorted()
        scanDocumentsForTendies()
    }

    func scanDocumentsForTendies() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let tendiesDir = TendiesEngine.tendiesStorageDirectory

        var foundURLs: [URL] = []
        if let rootItems = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) {
            for u in rootItems where u.pathExtension.lowercased() == "tendies" {
                let target = tendiesDir.appendingPathComponent(u.lastPathComponent)
                if u.path != target.path && !FileManager.default.fileExists(atPath: target.path) {
                    try? FileManager.default.copyItem(at: u, to: target)
                }
                foundURLs.append(target)
            }
        }
        if let storedItems = try? FileManager.default.contentsOfDirectory(at: tendiesDir, includingPropertiesForKeys: nil) {
            for u in storedItems where u.pathExtension.lowercased() == "tendies" {
                if !foundURLs.contains(u) {
                    foundURLs.append(u)
                }
            }
        }

        let newURLs = foundURLs.filter { url in
            !tendieItems.contains(where: { $0.fileName == url.lastPathComponent })
        }

        guard !newURLs.isEmpty else { return }

        Task {
            await self.importTendieFiles(urls: newURLs)
        }
    }

    // MARK: - Card management

    @Published var isScanningCards: Bool = false
    @Published var scanStatusText: String = ""

    /// Reads the Wallet card library metadata and merges what it finds into the list.
    /// Card artwork is intentionally NOT decoded here; each visible card loads its
    /// thumbnail lazily on demand via `CardArtworkStore`.
    func scanCards() {
        guard !isScanningCards else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            isScanningCards = true
            scanStatusText = localized("Reading the Wallet card library…")
        }
        log.append(localized("Scanning %@…", Self.passesCardsRoot))

        cardScanTask?.cancel()
        cardScanTask = Task.detached { [weak self] in
            guard let self else { return }
            do {
                let entries = try HotdogFS.shared.list(Self.passesCardsRoot)
                var ids: [String] = []
                var seen: Set<String> = []
                for entry in entries where entry.isDirectory && entry.name.hasSuffix(".pkpass") {
                    let id = String(entry.name.dropLast(".pkpass".count))
                    if !id.isEmpty, seen.insert(id).inserted { ids.append(id) }
                }
                var discovered: [CardItem] = []
                discovered.reserveCapacity(ids.count)
                for id in ids {
                    if Task.isCancelled { return }
                    let passDir = "\(Self.passesCardsRoot)/\(id).pkpass"
                    var displayName: String? = nil
                    var paymentNetwork: String? = nil
                    var jsonObj: [String: Any]? = nil

                    if let data = try? HotdogFS.shared.read("\(passDir)/pass.json"),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        jsonObj = json
                        displayName = Self.passDisplayName(json)
                        paymentNetwork = Self.passPaymentNetwork(json)
                    }

                    let kind: WalletItemKind
                    if let jsonObj, let decided = WalletPassClassifier.classifyFromJSON(jsonObj) {
                        kind = decided
                    } else {
                        let hasCardFace = WalletPassClassifier.cardFaceAssetNames.contains { asset in
                            HotdogFS.shared.pathExists("\(passDir)/\(asset)")
                        }
                        kind = WalletPassClassifier.classify(json: jsonObj, hasCardFaceAsset: hasCardFace)
                    }

                    let item = CardItem(
                        id: id,
                        kind: kind,
                        displayName: displayName,
                        paymentNetwork: paymentNetwork,
                        isSelected: kind == .card,
                        isVerified: true
                    )
                    discovered.append(item)
                }

                if Task.isCancelled { return }
                let found = discovered
                let foundCards = found.filter { $0.kind == .card }.count
                let foundPasses = found.filter { $0.kind == .pass }.count
                await MainActor.run {
                    self.cardScanTask = nil
                    CardArtworkStore.shared.invalidateAllInstalled()
                    self.mergeDiscoveredCards(found)
                    self.cardArtworkEpoch &+= 1
                    self.isScanningCards = false
                    if found.isEmpty {
                        self.scanStatusText = localized("No payment cards are in the Wallet library.")
                    } else if foundPasses > 0 {
                        self.scanStatusText = localized("Found %lld card(s) and %lld pass(es) in the Wallet library.", foundCards, foundPasses)
                    } else {
                        self.scanStatusText = localized("Found %lld card(s) in the Wallet library.", foundCards)
                    }
                    self.log.append(localized("Scan finished: %lld card(s), %lld pass(es).", foundCards, foundPasses))
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    self.cardScanTask = nil
                    self.isScanningCards = false
                    self.scanStatusText = localized("Scan failed: %@", error.localizedDescription)
                    self.log.append(localized("❌ Card scan failed: %@", error.localizedDescription))
                    self.errorMessage = localized("Card scan failed: %@", error.localizedDescription)
                }
            }
        }
    }

    /// The name a pass shows for itself.
    nonisolated private static func passDisplayName(_ json: [String: Any]) -> String? {
        for key in ["organizationName", "description", "logoText"] {
            if let value = json[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }

    /// The payment network a pass declares, when it declares one.
    nonisolated private static func passPaymentNetwork(_ json: [String: Any]) -> String? {
        guard let raw = json["paymentNetwork"] as? String else { return nil }
        switch raw.lowercased() {
        case "visa": return PaymentNetwork.visa.displayName
        case "mastercard", "masterCard": return PaymentNetwork.mastercard.displayName
        case "amex", "americanexpress", "american express": return PaymentNetwork.amex.displayName
        case "unionpay", "union pay": return PaymentNetwork.unionPay.displayName
        case "discover": return PaymentNetwork.discover.displayName
        case "jcb": return PaymentNetwork.jcb.displayName
        default: return raw
        }
    }

    private func mergeDiscoveredCards(_ discovered: [CardItem]) {
        for found in discovered {
            if let index = cards.firstIndex(where: { $0.id == found.id }) {
                let previousKind = cards[index].kind
                cards[index].kind = found.kind
                if previousKind != found.kind && found.kind == .pass && !cards[index].hasCustomSkin {
                    cards[index].isSelected = false
                }
                if cards[index].displayName == nil { cards[index].displayName = found.displayName }
                if cards[index].paymentNetwork == nil { cards[index].paymentNetwork = found.paymentNetwork }
            } else {
                cards.append(found)
            }
        }
        saveCards()
    }

    func stopCardScanning() {
        cardScanTask?.cancel()
        cardScanTask = nil
        isScanningCards = false
        scanStatusText = localized("Scan stopped. Total cards: %lld.", cards.count)
        saveCards()
    }

    nonisolated static func cardImagePath(for cardId: String) -> URL {
        let safeId = cardId.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        let docDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let cardsDir = docDir.appendingPathComponent("WalletCards", isDirectory: true)
        if !FileManager.default.fileExists(atPath: cardsDir.path) {
            try? FileManager.default.createDirectory(at: cardsDir, withIntermediateDirectories: true)
        }
        return cardsDir.appendingPathComponent("card_\(safeId).png")
    }

    func loadSavedCards() {
        var foundHashes: [String] = []
        for key in storageKeys {
            if let saved = UserDefaults.standard.stringArray(forKey: key), !saved.isEmpty {
                foundHashes = saved
                break
            }
        }
        var unique: [String] = []
        var seen: Set<String> = []
        for raw in foundHashes {
            if let clean = CardItem.cleanCardId(raw), seen.insert(clean).inserted {
                unique.append(clean)
            }
        }
        let displayNames = UserDefaults.standard.dictionary(forKey: "hotcards.cardDisplayNames") as? [String: String] ?? [:]
        let networks = UserDefaults.standard.dictionary(forKey: "hotcards.cardPaymentNetworks") as? [String: String] ?? [:]
        let kinds = UserDefaults.standard.dictionary(forKey: "hotcards.cardKinds") as? [String: String] ?? [:]

        cards = unique.map { id in
            let kind = kinds[id].flatMap(WalletItemKind.init(rawValue:)) ?? .card
            let path = Self.cardImagePath(for: id)
            let hasCustomFile = FileManager.default.fileExists(atPath: path.path)
            return CardItem(
                id: id,
                kind: kind,
                displayName: displayNames[id],
                paymentNetwork: networks[id],
                isSelected: kind == .card || hasCustomFile,
                isVerified: true,
                hasCustomSkinFile: hasCustomFile
            )
        }
    }

    func clearAllCards() {
        for card in cards {
            let path = Self.cardImagePath(for: card.id)
            try? FileManager.default.removeItem(at: path)
        }
        cards.removeAll()
        CardArtworkStore.shared.invalidateAll()
        saveCards()
    }

    func saveCards() {
        let hashes = cards.map(\.id)
        UserDefaults.standard.set(hashes, forKey: "hotcards.cards")

        var displayNames: [String: String] = [:]
        var networks: [String: String] = [:]
        var kinds: [String: String] = [:]
        for card in cards {
            if let d = card.displayName, !d.isEmpty {
                displayNames[card.id] = d
            }
            if let n = card.paymentNetwork, !n.isEmpty {
                networks[card.id] = n
            }
            kinds[card.id] = card.kind.rawValue
        }
        UserDefaults.standard.set(displayNames, forKey: "hotcards.cardDisplayNames")
        UserDefaults.standard.set(networks, forKey: "hotcards.cardPaymentNetworks")
        UserDefaults.standard.set(kinds, forKey: "hotcards.cardKinds")
    }

    func updateCardName(id: String, newName: String) {
        guard let idx = cards.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        cards[idx].displayName = trimmed.isEmpty ? nil : trimmed
        saveCards()
    }

    func setSkinForAllCards(image: UIImage) {
        for card in visibleCards where card.isSelected {
            setCardImage(for: card.id, image: image)
        }
    }

    func selectAllCards(_ selected: Bool) {
        guard !visibleCards.isEmpty else { return }
        let filter = cardFilter
        cards = cards.map {
            var c = $0
            if filter.matches(c.kind) {
                c.isSelected = selected
            }
            return c
        }
    }

    func addCardHash(_ raw: String) {
        let parts = raw.components(separatedBy: CharacterSet(charactersIn: " \n\r\t,;"))
        var added = 0
        for p in parts {
            if let clean = CardItem.cleanCardId(p),
               !cards.contains(where: { $0.id == clean }) {
                cards.append(CardItem(id: clean, kind: .card, displayName: nil, paymentNetwork: nil, isSelected: true, isVerified: true))
                added += 1
            }
        }
        if added > 0 { saveCards() }
    }

    func setCardSelected(id: String, selected: Bool) {
        if let idx = cards.firstIndex(where: { $0.id == id }) {
            cards[idx].isSelected = selected
        }
    }

    func deleteCard(id: String) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            cards.removeAll { $0.id == id }
        }
        saveCards()
        CardArtworkStore.shared.invalidateCustom(for: id)
        CardArtworkStore.shared.invalidateInstalled(for: id)
        let path = Self.cardImagePath(for: id)
        try? FileManager.default.removeItem(at: path)
    }

    func clearCardImage(for cardId: String) {
        if let idx = cards.firstIndex(where: { $0.id == cardId }) {
            cards[idx].hasCustomSkinFile = false
            cards[idx].customImage = nil
            cards[idx].customImageData = nil
            cards[idx].customSkinRevision &+= 1
        }
        CardArtworkStore.shared.invalidateCustom(for: cardId)
        let path = Self.cardImagePath(for: cardId)
        try? FileManager.default.removeItem(at: path)
    }

    func setCardImage(for cardId: String, image: UIImage) {
        guard let idx = cards.firstIndex(where: { $0.id == cardId }) else { return }
        let actualId = cards[idx].id
        // Cache a lightweight thumbnail immediately for snappy UI feedback.
        let thumb = ImageEngine.normalizeAndDownsample(image, maxDimension: 512)
        CardArtworkStore.shared.cacheCustomThumbnail(thumb, for: actualId)
        cards[idx].hasCustomSkinFile = true
        cards[idx].isSelected = true
        cards[idx].customSkinRevision &+= 1

        let path = Self.cardImagePath(for: actualId)
        // Generate and persist the full-resolution PNG off the main thread.
        Task.detached(priority: .userInitiated) {
            if let data = ImageEngine.prepareCardImage(from: image) {
                try? data.write(to: path, options: .atomic)
            }
        }
    }

    // MARK: - Official Wallet Card Artwork Download

    /// Saves the full-resolution official Wallet card artwork to the Photo Library.
    func saveOfficialArtworkToPhotos(card: CardItem) async -> Bool {
        do {
            guard let artwork = await CardArtworkStore.shared.loadFullResolutionOfficialArtwork(
                cardId: card.id,
                passRoot: Self.passesCardsRoot
            ) else {
                throw CardArtworkSaveError.artworkUnavailable
            }
            guard let pngData = artwork.pngData() else {
                throw CardArtworkSaveError.encodingFailed
            }
            try await CardArtworkStore.shared.savePNGToPhotoLibrary(pngData)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            log.append(localized("✅ Saved official artwork for %@ to Photos.", card.title))
            return true
        } catch {
            errorMessage = error.localizedDescription
            log.append(localized("❌ Failed to save artwork for %@: %@", card.title, error.localizedDescription))
            return false
        }
    }

    /// Exports the full-resolution official Wallet card artwork via the system Share Sheet.
    func shareOfficialArtwork(card: CardItem) async {
        do {
            guard let artwork = await CardArtworkStore.shared.loadFullResolutionOfficialArtwork(
                cardId: card.id,
                passRoot: Self.passesCardsRoot
            ) else {
                throw CardArtworkSaveError.artworkUnavailable
            }
            guard let pngData = artwork.pngData() else {
                throw CardArtworkSaveError.encodingFailed
            }
            let fileName = CardArtworkExporter.sanitizedFileName(title: card.title, cardId: card.id, fileExtension: "png")
            let url = try CardArtworkExporter.writeTemporaryExportFile(fileName: fileName, data: pngData)
            exportedThemeURL = url
            showShareSheet = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Saves the official artwork of every currently visible card/pass to Photos.
    func saveAllVisibleArtworkToPhotos() {
        guard !isExportingCardArtwork else { return }
        let targets = visibleCards
        guard !targets.isEmpty else { return }
        isExportingCardArtwork = true

        Task {
            defer { isExportingCardArtwork = false }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                errorMessage = CardArtworkSaveError.photoLibraryDenied.localizedDescription
                return
            }

            var savedCount = 0
            for card in targets {
                guard let artwork = await CardArtworkStore.shared.loadFullResolutionOfficialArtwork(
                    cardId: card.id,
                    passRoot: Self.passesCardsRoot
                ), let pngData = artwork.pngData() else { continue }
                do {
                    try await CardArtworkStore.shared.savePNGToPhotoLibrary(pngData)
                    savedCount += 1
                } catch {
                    log.append(localized("❌ Failed to save artwork for %@: %@", card.title, error.localizedDescription))
                }
            }

            if savedCount > 0 {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                successAlertMessage = localized("Saved official artwork for %lld card(s) to Photos.", savedCount)
                showSuccessAlert = true
            } else {
                errorMessage = CardArtworkSaveError.artworkUnavailable.localizedDescription
            }
        }
    }

    /// Packages the official artwork of all currently visible cards/passes into a
    /// `.zip` archive and opens the Share Sheet.
    func exportAllVisibleArtworkZip() {
        guard !isExportingCardArtwork else { return }
        let targets = visibleCards
        guard !targets.isEmpty else { return }
        isExportingCardArtwork = true

        Task {
            defer { isExportingCardArtwork = false }
            var entries: [(fileName: String, data: Data)] = []
            for card in targets {
                guard let artwork = await CardArtworkStore.shared.loadFullResolutionOfficialArtwork(
                    cardId: card.id,
                    passRoot: Self.passesCardsRoot
                ), let pngData = artwork.pngData() else { continue }
                let fileName = CardArtworkExporter.sanitizedFileName(title: card.title, cardId: card.id, fileExtension: "png")
                entries.append((fileName: fileName, data: pngData))
            }

            guard !entries.isEmpty else {
                errorMessage = CardArtworkSaveError.artworkUnavailable.localizedDescription
                return
            }

            do {
                let archiveURL = try CardArtworkExporter.buildArtworkArchive(entries: entries)
                exportedThemeURL = archiveURL
                showShareSheet = true
            } catch {
                errorMessage = localized("Failed to export card artwork: %@", error.localizedDescription)
            }
        }
    }

    // MARK: - Card Flash

    var canFlashCards: Bool {
        cardFlashPhase != .running &&
        cards.contains { $0.isSelected && $0.hasCustomSkin }
    }

    func flashCards() {
        guard canFlashCards else { return }
        let selected = cards.filter { $0.isSelected && $0.hasCustomSkin }
        guard !selected.isEmpty else { return }

        cardFlashPhase    = .running
        cardFlashProgress = 0
        cardFlashLog.removeAll()
        errorMessage = nil

        Task.detached { [weak self] in
            guard let self = self else { return }
            let total = Double(selected.count)
            var successCount = 0
            for (i, card) in selected.enumerated() {
                let cleanId = CardItem.cleanCardId(card.id) ?? card.id

                await MainActor.run {
                    self.cardFlashLog.append(localized("[%lld/%lld] Flashing card %@…", i+1, selected.count, String(cleanId.prefix(12))))
                    self.cardFlashProgress = Double(i) / total
                }

                // The full resolution source is loaded on demand.
                let sourceImg: UIImage? = {
                    if let d = card.customImageData, let img = UIImage(data: d) { return img }
                    let p = Self.cardImagePath(for: cleanId)
                    if let d = try? Data(contentsOf: p), let img = UIImage(data: d) { return img }
                    return card.customImage ?? CardArtworkStore.shared.cachedThumbnail(cardId: cleanId, hasCustomSkin: true)
                }()

                guard let sourceImg = sourceImg else {
                    await MainActor.run { self.cardFlashLog.append(localized("  ⚠️ No image for card %@", String(cleanId.prefix(8)))) }
                    continue
                }

                let allSkins = ImageEngine.prepareAllCardSkins(from: sourceImg)
                guard !allSkins.isEmpty else {
                    await MainActor.run { self.cardFlashLog.append(localized("  ⚠️ Failed to generate card skins")) }
                    continue
                }

                let passDir = "\(Self.passesCardsRoot)/\(cleanId).pkpass"
                guard HotdogFS.shared.isDirectory(passDir) else {
                    await MainActor.run {
                        self.cardFlashLog.append(localized("  ⚠️ %@.pkpass is not in the Wallet library; scan cards first", String(cleanId.prefix(10))))
                    }
                    continue
                }

                do {
                    for (name, data) in allSkins.sorted(by: { $0.key < $1.key }) {
                        try HotdogFS.shared.write("\(passDir)/\(name)", data: data)
                    }
                    await MainActor.run {
                        self.cardFlashLog.append(localized("  ✅ Wrote %lld skin files into %@.pkpass", allSkins.count, String(cleanId.prefix(10))))
                    }
                } catch {
                    await MainActor.run {
                        self.cardFlashLog.append(localized("  ❌ Failed to write card skins: %@", error.localizedDescription))
                    }
                    continue
                }

                // Invalidate the cached faces so Wallet re-renders the card.
                // Releases without a cache folder have nothing to invalidate.
                for ext in [".cache", ".pkcache"] {
                    let cacheDir = "\(Self.passesCardsRoot)/\(cleanId)\(ext)"
                    guard HotdogFS.shared.isDirectory(cacheDir) else { continue }
                    do {
                        for leaf in ["FrontFace", "Preview", "PlaceHolder"] {
                            try HotdogFS.shared.write("\(cacheDir)/\(leaf)", data: Data("corrupted".utf8))
                        }
                        await MainActor.run {
                            self.cardFlashLog.append(localized("  ✅ Invalidated %@%@", String(cleanId.prefix(10)), ext))
                        }
                    } catch {
                        await MainActor.run {
                            self.cardFlashLog.append(localized("  ⚠️ Could not invalidate %@%@: %@", String(cleanId.prefix(10)), ext, error.localizedDescription))
                        }
                    }
                }

                successCount += 1
                CardArtworkStore.shared.invalidateInstalled(for: cleanId)
                await MainActor.run {
                    self.cardFlashProgress = Double(i + 1) / total
                }
            }

            let succeeded = successCount
            await MainActor.run {
                if succeeded > 0 {
                    self.cardArtworkEpoch &+= 1
                    self.cardFlashPhase = .done(ok: true)
                    self.cardFlashProgress = 1.0
                    self.cardFlashLog.append(localized("🎉 %lld/%lld card(s) flashed! Force-close Wallet to see the changes.", succeeded, selected.count))
                    self.successAlertMessage = localized("Skins successfully applied to %lld card(s)!\n\nImportant Notes:\n• Force-close the Wallet app from the App Switcher (or reboot) to refresh the cached card art.\n• Apple Card uses dynamic Metal GPU rendering and cannot have custom static artwork applied.", succeeded)
                    self.showSuccessAlert = true
                } else {
                    self.cardFlashPhase = .done(ok: false)
                    self.cardFlashLog.append(localized("❌ Card flash failed. Check the Access tab and try again."))
                }
            }
        }
    }

    // MARK: - Poster Slice

    var effectiveKeys: [String: UIImage] {
        sliceMode == .posterSlice ? slicedKeys : customKeys
    }

    func setPosterImage(_ img: UIImage) {
        posterImage = img
        posterZoom = 1.0
        posterOffset = .zero
        updatePosterSlicing()
    }

    func updatePosterSlicing() {
        guard let img = posterImage else { slicedKeys = [:]; return }
        slicedKeys = ImageEngine.slicePoster(
            image: img,
            zoom: posterZoom,
            offset: posterOffset,
            maskToCircles: maskToCircles
        )
    }

    func setIndividualKey(digit: String, image: UIImage) {
        rawIndividualImages[digit] = image
        individualOffsets[digit] = .zero
        individualZooms[digit] = 1.0
        selectedKeyDigit = digit
        updateIndividualKey(digit: digit)
    }

    func updateIndividualKey(digit: String) {
        guard let raw = rawIndividualImages[digit] else { return }
        let offset = individualOffsets[digit] ?? .zero
        let zoom   = individualZooms[digit] ?? 1.0
        if let cropped = ImageEngine.cropToCircle(
            image: raw,
            targetSize: CGSize(width: 225, height: 225),
            circleDiameter: 222.0,
            zoom: zoom,
            offset: offset
        ) {
            customKeys[digit] = cropped
        }
    }

    func clearIndividualKey(digit: String) {
        customKeys.removeValue(forKey: digit)
        rawIndividualImages.removeValue(forKey: digit)
        individualOffsets.removeValue(forKey: digit)
        individualZooms.removeValue(forKey: digit)
        if selectedKeyDigit == digit { selectedKeyDigit = nil }
    }

    func clearAllCreator() {
        posterImage = nil
        posterZoom = 1.0
        posterOffset = .zero
        slicedKeys.removeAll()
        customKeys.removeAll()
        rawIndividualImages.removeAll()
        individualOffsets.removeAll()
        individualZooms.removeAll()
        selectedKeyDigit = nil
    }

    // MARK: - Passthm Load

    func loadPassthm(url: URL) {
        Task.detached {
            let result = PasscodeThemeReader.inspect(url: url)
            await MainActor.run {
                if let (keys, rawData, count) = result {
                    self.loadedTheme = PasscodeThemeInfo(
                        name: url.deletingPathExtension().lastPathComponent,
                        filePath: url.path,
                        fileCount: count,
                        keysPreview: keys,
                        rawKeyData: rawData
                    )
                } else {
                    self.errorMessage = localized("Failed to read .passthm — invalid or unsupported format.")
                }
            }
        }
    }

    func loadPassthmFromDocuments(filename: String) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent(filename)
        loadPassthm(url: url)
    }

    func clearLoadedTheme() {
        loadedTheme = nil
        passthmFlashPhase = .idle
        passthmFlashProgress = 0
        passthmFlashLog.removeAll()
    }

    /// Deletes cached keypad assets in TelephonyUI-10, -9, and -8 so iOS
    /// regenerates the stock default passcode keypad.
    func resetPasscodeKeypadToDefault() {
        guard !isResettingPasscodeKeypad, passthmFlashPhase != .running else { return }
        isResettingPasscodeKeypad = true
        passthmFlashLog.removeAll()
        errorMessage = nil
        passthmFlashLog.append(localized("🔄 Clearing custom keypad caches (TelephonyUI-10, -9, -8)…"))

        Task.detached { [weak self] in
            guard let self else { return }
            let cachesRoot = "\(HotdogFS.libraryRoot)/Caches"
            do {
                try HotdogFS.shared.ensureAccess(cachesRoot)
                let result = try PasscodeThemePackager.clearKeypadCaches(
                    in: cachesRoot,
                    isDirectory: { HotdogFS.shared.isDirectory($0) },
                    list: { try HotdogFS.shared.list($0) },
                    remove: { try HotdogFS.shared.remove($0) },
                    log: { line in
                        Task { @MainActor in self.passthmFlashLog.append(line) }
                    }
                )
                await MainActor.run {
                    self.isResettingPasscodeKeypad = false
                    if result.failedFiles > 0 {
                        self.passthmFlashPhase = .done(ok: false)
                        let msg = localized("Cleared %lld file(s), but %lld file(s) could not be removed. Check the Access tab and try again.", result.removedFiles, result.failedFiles)
                        self.passthmFlashLog.append("⚠️ " + msg)
                        self.errorMessage = msg
                    } else if result.removedFiles > 0 {
                        self.passthmFlashPhase = .done(ok: true)
                        self.passthmFlashLog.append(localized("🎉 Cleared %lld cached keypad file(s). Lock or restart your iPhone to regenerate the default keypad.", result.removedFiles))
                        self.successAlertMessage = localized("Cleared %lld cached keypad file(s)!\n\nLock your iPhone (or restart) to regenerate the default iOS passcode keypad.", result.removedFiles)
                        self.showSuccessAlert = true
                    } else {
                        self.passthmFlashPhase = .done(ok: true)
                        self.passthmFlashLog.append(localized("ℹ️ No cached keypad files were found. Your passcode keypad is already clean."))
                        self.successAlertMessage = localized("No custom keypad cache files were found.\n\nIf a previous theme is still visible, restart your iPhone to refresh the system cache.")
                        self.showSuccessAlert = true
                    }
                }
            } catch {
                await MainActor.run {
                    self.isResettingPasscodeKeypad = false
                    self.passthmFlashPhase = .done(ok: false)
                    self.passthmFlashLog.append(localized("❌ Reset failed: %@", error.localizedDescription))
                    self.errorMessage = localized("Failed to reset passcode keypad: %@", error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Passthm Flash

    var canFlashPassthm: Bool {
        guard passthmFlashPhase != .running else { return false }
        switch passcodeMode {
        case .applyTheme:
            return loadedTheme != nil && !(loadedTheme?.keysPreview.isEmpty ?? true)
        case .themeCreator:
            return !effectiveKeys.isEmpty
        }
    }

    func flashPassthm() {
        guard canFlashPassthm else { return }

        let isCreator = (passcodeMode == .themeCreator)
        let keys: [String: UIImage]
        let rawKeys: [String: Data]

        if isCreator {
            keys = effectiveKeys
            rawKeys = [:] // A theme loaded earlier never supplies raw data in creator mode.
        } else if let theme = loadedTheme {
            keys = theme.keysPreview
            rawKeys = theme.rawKeyData
        } else {
            return
        }

        guard !keys.isEmpty else {
            errorMessage = localized("No key images loaded.")
            return
        }

        passthmFlashPhase    = .running
        passthmFlashProgress = 0
        passthmFlashLog.removeAll()
        errorMessage = nil

        let targetVer = targetTelephonyVersion
        let targetLang = passcodeLanguageTarget
        let targetBold = passcodeBoldTarget
        let detected = AppViewModel.detectedDeviceLanguage.code

        Task.detached { [weak self] in
            guard let self = self else { return }

            let langs: [String]
            if targetLang == .all {
                langs = KeypadLocales.all
            } else {
                var l = [targetLang.code]
                if targetLang.code != "other" {
                    l.append("other")
                }
                if targetLang.code != detected && detected != "other" && !l.contains(detected) {
                    l.append(detected)
                }
                langs = l
            }
            let boldSuffixes = PasscodeThemePackager.boldSuffixes(for: targetBold)
            let universal = (targetLang == .all)

            await MainActor.run {
                self.passthmFlashLog.append(localized("⚡ Writing theme assets (%@ · %@ · %@) into the iOS caches…", targetVer, langs.joined(separator: ", ").uppercased(), targetBold.code))
                self.passthmFlashProgress = 0.2
            }

            let targetDirs = PasscodeThemePackager.targetVersions(targetVer)
                .map { "\(HotdogFS.libraryRoot)/Caches/\($0)" }

            var allOk = true
            var writtenFiles = 0

            for (idx, targetPath) in targetDirs.enumerated() {
                let targetName = (targetPath as NSString).lastPathComponent
                await MainActor.run {
                    self.passthmFlashLog.append(localized("  Writing to %@…", targetName))
                }

                do {
                    try HotdogFS.shared.createDirectory(targetPath)
                    // The marker that makes TelephonyUI load the high-resolution assets.
                    try HotdogFS.shared.write("\(targetPath)/_big", data: Data())
                    for (digit, image) in keys.sorted(by: { $0.key < $1.key }) {
                        let imgData: Data
                        if let raw = rawKeys[digit] {
                            imgData = raw
                        } else if let png = image.pngData() {
                            imgData = png
                        } else {
                            continue
                        }
                        for lang in langs {
                            for bld in boldSuffixes {
                                for name in PasscodeThemePackager.keypadFileNames(
                                    digit: digit, language: lang, boldSuffix: bld, universal: universal) {
                                    try HotdogFS.shared.write("\(targetPath)/\(name)", data: imgData)
                                    writtenFiles += 1
                                }
                            }
                        }
                    }
                    await MainActor.run {
                        self.passthmFlashLog.append(localized("  ✅ Injected into %@", targetName))
                    }
                } catch {
                    allOk = false
                    await MainActor.run {
                        self.passthmFlashLog.append(localized("  ⚠️ Write to %@ failed: %@", targetName, error.localizedDescription))
                    }
                }

                await MainActor.run {
                    self.passthmFlashProgress = 0.2 + Double(idx + 1) * (0.8 / Double(targetDirs.count))
                }
            }

            let succeeded = allOk
            let files = writtenFiles
            await MainActor.run {
                if succeeded {
                    self.passthmFlashProgress = 1.0
                    self.passthmFlashPhase = .done(ok: true)
                    self.passthmFlashLog.append(localized("🎉 Passcode theme applied (%lld files)! Lock your iPhone to see it.", files))
                    self.successAlertMessage = localized("Passcode theme successfully applied!\n\nLock your iPhone (or restart) to see your new passcode keypad.")
                    self.showSuccessAlert = true
                } else {
                    self.passthmFlashPhase = .done(ok: false)
                    self.passthmFlashLog.append(localized("❌ One or more theme injections failed."))
                }
            }
        }
    }

    func exportPassthm() -> URL? {
        let keys = effectiveKeys
        guard !keys.isEmpty else {
            errorMessage = localized("Please configure at least one key before exporting.")
            return nil
        }
        do {
            let zipData = try PasscodeThemePackager.buildPassthm(
                keys: keys,
                telephonyVersion: targetTelephonyVersion,
                language: passcodeLanguageTarget,
                bold: passcodeBoldTarget
            )
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("HotCards_Custom_\(Int(Date().timeIntervalSince1970)).passthm")
            try zipData.write(to: tempURL)
            self.exportedThemeURL = tempURL
            self.showShareSheet = true
            return tempURL
        } catch {
            errorMessage = localized("Failed to export theme: %@", error.localizedDescription)
            return nil
        }
    }

    func resetPosterPosition() {
        posterZoom = 1.0
        posterOffset = .zero
        updatePosterSlicing()
    }

    func adoptThemeIntoCreator() {
        guard let theme = loadedTheme else { return }
        for (digit, img) in theme.keysPreview {
            customKeys[digit] = img
            rawIndividualImages[digit] = img
            individualOffsets[digit] = .zero
            individualZooms[digit] = 1.0
        }
        selectedKeyDigit = nil
        sliceMode = .individualKeys
        passcodeMode = .themeCreator
    }

    func appendLog(_ line: String) {
        log.append(line)
    }

    // MARK: - Tendies / Wallpapers

    func loadSavedTendies() {
        if let data = UserDefaults.standard.data(forKey: "hotcards.saved_tendies"),
           let items = try? JSONDecoder().decode([TendieItem].self, from: data) {
            self.tendieItems = items.filter { FileManager.default.fileExists(atPath: $0.fileURL.path) }
        }
    }

    func saveTendieItems() {
        if let data = try? JSONEncoder().encode(tendieItems) {
            UserDefaults.standard.set(data, forKey: "hotcards.saved_tendies")
        }
    }

    func importTendieFiles(urls: [URL]) async {
        guard !urls.isEmpty else { return }
        for url in urls {
            do {
                let item = try await TendiesEngine.shared.importTendie(from: url)
                await MainActor.run {
                    self.tendieItems.removeAll(where: { $0.fileName == item.fileName })
                    self.tendieItems.append(item)
                    self.saveTendieItems()
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = localized("Failed to import %@: %@", url.lastPathComponent, error.localizedDescription)
                }
            }
        }
    }

    func deleteTendie(item: TendieItem) {
        try? FileManager.default.removeItem(at: item.fileURL)
        tendieItems.removeAll(where: { $0.id == item.id })
        saveTendieItems()
    }

    func autoDetectPosterBoardContainer(silent: Bool = false) async {
        isDetectingContainer = true
        defer { isDetectingContainer = false }
        do {
            let container = try await Task.detached {
                try TendiesEngine.shared.detectPosterBoardContainer()
            }.value
            posterBoardContainer = container
            UserDefaults.standard.set(container, forKey: "hotcards.posterboard_container")
        } catch {
            if !silent {
                errorMessage = localized("Auto-detect failed: %@", error.localizedDescription)
            }
        }
    }

    func flashSelectedTendies() async {
        let selected = tendieItems.filter { $0.isSelected }
        guard !selected.isEmpty else {
            errorMessage = localized("No wallpapers selected to flash.")
            return
        }

        let container: String
        do {
            container = try await resolvePosterBoardContainer()
        } catch {
            errorMessage = localized("The PosterBoard container could not be found: %@", error.localizedDescription)
            return
        }

        let resetProtections = resetPBProtections
        tendiesFlashPhase = .running
        tendiesFlashProgress = 0
        tendiesFlashLog = []

        do {
            try await Task.detached { [weak self] in
                guard let self else { return }
                try await TendiesEngine.shared.flashTendies(
                    items: selected,
                    containerPath: container,
                    resetProtections: resetProtections,
                    log: { line in
                        Task { @MainActor in self.tendiesFlashLog.append(line) }
                    },
                    progress: { p in
                        Task { @MainActor in self.tendiesFlashProgress = p }
                    }
                )
            }.value
            tendiesFlashPhase = .done(ok: true)
            tendiesFlashProgress = 1.0
            tendiesFlashLog.append(localized("🎉 Wallpapers applied successfully!"))
            tendiesFlashLog.append(localized("⚡ Triggering NeoSpring respring..."))

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.isNeoSpringing = true
                RespringHelper.triggerNeoSpring()
            }
        } catch {
            tendiesFlashLog.append(localized("❌ Error: %@", error.localizedDescription))
            tendiesFlashPhase = .done(ok: false)
        }
    }

    /// Removes the second copies of descriptors that earlier versions wrote
    /// into the modern extension folders. PosterBoard traps while it loads its
    /// data store while those exist, so the wallpaper picker cannot open.
    func removeDuplicateWallpaperDescriptors() async {
        let container: String
        do {
            container = try await resolvePosterBoardContainer()
        } catch {
            errorMessage = localized("The PosterBoard container could not be found: %@", error.localizedDescription)
            return
        }

        tendiesFlashPhase = .running
        tendiesFlashProgress = 0
        tendiesFlashLog = []

        do {
            let removed = try await Task.detached { [weak self] in
                guard let self else { return 0 }
                return try TendiesEngine.shared.removeDuplicateDescriptors(
                    containerPath: container,
                    log: { line in
                        Task { @MainActor in self.tendiesFlashLog.append(line) }
                    }
                )
            }.value
            tendiesFlashPhase = .done(ok: true)
            tendiesFlashProgress = 1.0
            guard removed > 0 else { return }
            tendiesFlashLog.append(localized("⚡ Triggering NeoSpring respring..."))

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.isNeoSpringing = true
                RespringHelper.triggerNeoSpring()
            }
        } catch {
            tendiesFlashLog.append(localized("❌ Error: %@", error.localizedDescription))
            tendiesFlashPhase = .done(ok: false)
        }
    }

    /// The stored container path when it still exists, otherwise a fresh
    /// detection that is stored for the next time.
    private func resolvePosterBoardContainer() async throws -> String {
        let stored = posterBoardContainer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stored.isEmpty && HotdogFS.shared.pathExists(stored) {
            return stored
        }
        let detected = try await Task.detached {
            try TendiesEngine.shared.detectPosterBoardContainer()
        }.value
        posterBoardContainer = detected
        UserDefaults.standard.set(detected, forKey: "hotcards.posterboard_container")
        return detected
    }

    func respringDevice() {
        tendiesFlashLog.append(localized("⚡ Triggering NeoSpring respring..."))
        isNeoSpringing = true
        RespringHelper.triggerNeoSpring()
    }

    func reset() {
        cardFlashPhase = .idle
        cardFlashProgress = 0
        passthmFlashPhase = .idle
        passthmFlashProgress = 0
        tendiesFlashPhase = .idle
        tendiesFlashProgress = 0
        errorMessage = nil
    }
}
