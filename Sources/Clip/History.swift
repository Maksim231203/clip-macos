import AppKit
import CryptoKit
import ImageIO
import OSLog
import UniformTypeIdentifiers

enum Kind: String, Codable, CaseIterable {
    case text, photo, code, link, files

    var symbol: String {
        switch self {
        case .text: "text.alignleft"
        case .photo: "photo"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .link: "link"
        case .files: "doc.on.doc"
        }
    }

    var title: String {
        switch self {
        case .text: tr("Text", "Текст")
        case .photo: tr("Photos", "Фото")
        case .code: tr("Code", "Код")
        case .link: tr("Links", "Ссылки")
        case .files: tr("Files", "Файлы")
        }
    }

    static func classify(_ text: String) -> Self {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           url.host != nil, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil {
            return .link
        }
        let code = #"^(?:\s*)(?:```|#!|import\s|func\s|(?:let|var|const)\s+\w+\s*=|class\s+\w+|def\s+\w+|<[/!?]?\w+[^>]*>|SELECT\s.+\sFROM\s)|(?:=>|\{\s*\n)"#
        if let first = trimmed.first, first == "{" || first == "[",
           let data = trimmed.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil { return .code }
        if trimmed.range(of: #"^(?:[$%>]\s+|(?:cd|ls|grep|rg|curl|git|npm|pip|swift|python3?|node|chmod|mkdir|docker|brew)\s+\S|(?:[.#][\w-]+|[a-z][\w-]*)\s*\{\s*[\w-]+\s*:|(?:export\s+)?(?:interface|type|struct|enum|protocol)\s+\w+)"#,
                         options: .regularExpression) != nil { return .code }
        return trimmed.range(of: code, options: [.regularExpression, .caseInsensitive]) == nil ? .text : .code
    }
}

struct ClipEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: Kind
    var value: String
    var files: [URL] = []
    var imageType: String? = nil
    var imageDigest: Data? = nil
    var pixelWidth: Int? = nil
    var pixelHeight: Int? = nil
    var date = Date()
    var pinned = false
    var payloadID: UUID? = nil
    var payloadBytes: Int? = nil
    var payloadDigest: Data? = nil
    var linkAddress: String? = nil

    var title: String {
        switch kind {
        case .photo:
            let label = imageType.map(ClipboardImage.format) ?? tr("Image", "Изображение")
            return if let pixelWidth, let pixelHeight { "\(label) · \(pixelWidth) × \(pixelHeight)" } else { label }
        case .files:
            let name = files.first?.lastPathComponent ?? value
            return files.count > 1 ? "\(name) +\(files.count - 1)" : name
        default:
            return String(value.prefix(300)).split(whereSeparator: \.isNewline).joined(separator: " ")
        }
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || value.localizedStandardContains(query)
            || title.localizedStandardContains(query)
            || linkAddress?.localizedStandardContains(query) == true
            || files.contains { $0.path.localizedStandardContains(query) }
    }

    func duplicates(_ other: Self) -> Bool {
        if kind == .photo || other.kind == .photo {
            return kind == other.kind && imageDigest != nil && imageDigest == other.imageDigest
        }
        if !files.isEmpty || !other.files.isEmpty { return files == other.files }
        return value == other.value && payloadDigest == other.payloadDigest
    }
}

private struct Representation: Codable {
    let type: String
    var data: Data? // nil references this entry's main image file.
}

enum ClipboardImage {
    static let log = Logger(subsystem: "io.github.maksim231203.clip", category: "clipboard")

    static func type(_ identifier: String) -> UTType? {
        switch identifier.lowercased() {
        case "image/svg+xml": .svg
        case "image/webp": .webP
        case "image/gif": .gif
        case "image/heic": .heic
        case "image/heif": .heif
        case "image/png": .png
        case "image/jpeg": .jpeg
        case "image/tiff": .tiff
        case "image/bmp": .bmp
        default: UTType(identifier)
        }
    }

    static func isImage(_ identifier: String) -> Bool { type(identifier)?.conforms(to: .image) == true }

    static func format(_ identifier: String) -> String {
        if type(identifier) == .jpeg { return "JPEG" }
        return type(identifier)?.preferredFilenameExtension?.uppercased() ?? tr("Image", "Изображение")
    }

    static func priority(_ identifier: String) -> Int {
        switch type(identifier) {
        case .svg, .gif: 0
        case .heic, .heif, .webP, .jpeg: 1
        case .png: 2
        case .tiff: 4
        default: 3
        }
    }

    static func properties(_ bytes: Data, type: String) -> (width: Int?, height: Int?)? {
        if self.type(type) == .svg {
            // Keep the vector source opaque. No XML entities, scripts, or external resources are evaluated.
            let prefix = String(decoding: bytes.prefix(8192), as: UTF8.self)
            guard prefix.range(of: #"<svg(?:\s|>)"#, options: .regularExpression) != nil else { return nil }
            return (nil, nil)
        }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
        return (width, height)
    }

    static func thumbnail(at url: URL, alternatives: URL? = nil, maxPixels: Int = 128) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithURL(url as CFURL, options),
           let image = thumbnail(from: source, maxPixels: maxPixels) { return image }
        guard let alternatives,
              let payload = try? Data(contentsOf: alternatives, options: .mappedIfSafe),
              let groups = try? PropertyListDecoder().decode([[Representation]].self, from: payload) else { return nil }
        for rep in groups.joined() where isImage(rep.type) && type(rep.type) != .svg {
            if let bytes = rep.data, let source = CGImageSourceCreateWithData(bytes as CFData, options),
               let image = thumbnail(from: source, maxPixels: maxPixels) { return image }
        }
        return nil
    }

    private static func thumbnail(from source: CGImageSource, maxPixels: Int) -> CGImage? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 32_768, height <= 32_768, width * height <= 100_000_000 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary)
    }
}

enum Preferences {
    static let defaults = UserDefaults.standard
    static let excludedByDefault: Set<String> = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.agilebits.onepassword",
        "com.bitwarden.desktop", "com.lastpass.lastpassmacdesktop", "org.keepassxc.keepassxc",
        "com.dashlane.dashlanephonefinal", "com.apple.passwords", "com.apple.keychainaccess",
        "com.enpass.enpass-desktop", "com.twofas.2faspass"
    ]

    static func isExcluded(_ bundleID: String?, custom: String) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        let configured = custom.lowercased().split { $0.isWhitespace || $0 == "," }
        return excludedByDefault.contains(id) || configured.contains { $0 == id }
    }
}

func tr(_ english: String, _ russian: String) -> String {
    let choice = Preferences.defaults.string(forKey: "language") ?? "system"
    let useRussian = choice == "ru" || (choice == "system" && Locale.preferredLanguages.first?.hasPrefix("ru") == true)
    return useRussian ? russian : english
}

@MainActor
final class History: ObservableObject {
    @Published private(set) var entries: [ClipEntry] = []
    @Published private(set) var storageError = false
    @Published private(set) var captureWarning: String?
    private var capture: Task<Void, Never>?
    private var captureGeneration = 0
    private var canWriteIndex = true
    private let entryByteLimit: Int
    private let storageByteLimit: Int
    @Published var paused: Bool {
        didSet {
            Preferences.defaults.set(paused, forKey: "paused")
            seen = pasteboard.changeCount
            captureGeneration += 1
        }
    }

    private let folder: URL
    private let pasteboard: NSPasteboard
    private var seen: Int
    private var timer: Timer?
    private var sourceID: String?
    private var excludedAtActivation = Set<Int>()
    private var activation: NSObjectProtocol?

    static let privateTypes: Set<String> = [
        "org.nspasteboard.concealedtype", "org.nspasteboard.transienttype",
        "org.nspasteboard.autogeneratedtype", "org.nspasteboard.confidentialtype",
        "com.agilebits.onepassword", "de.petermaurer.transientpasteboardtype",
        "com.typeit4me.clipping", "pasteboard generator type", "com.runningwithcrayons.alfred-clipboard.ignore"
    ]

    var limit: Int {
        let saved = Preferences.defaults.integer(forKey: "limit")
        return saved > 0 ? min(saved, 1000) : 100
    }

    init(folder: URL? = nil, pasteboard: NSPasteboard = .general,
         entryByteLimit: Int = 96 * 1024 * 1024, storageByteLimit: Int = 512 * 1024 * 1024) {
        self.entryByteLimit = entryByteLimit
        self.storageByteLimit = storageByteLimit
        self.folder = folder ?? URL.applicationSupportDirectory.appending(path: "Clip", directoryHint: .isDirectory)
        self.pasteboard = pasteboard
        seen = pasteboard.changeCount
        paused = Preferences.defaults.bool(forKey: "paused")
        let index = self.folder.appending(path: "History.plist")
        if FileManager.default.fileExists(atPath: index.path) {
            do {
                entries = try PropertyListDecoder().decode([ClipEntry].self, from: Data(contentsOf: index))
            } catch {
                storageError = true
                canWriteIndex = false
            }
        }
        if canWriteIndex { removeUnusedPayloads() }
    }

    func start() {
        sourceID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.sourceExcluded(self.sourceID) {
                    self.excludedAtActivation.insert(self.pasteboard.changeCount)
                }
                self.sourceID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            }
        }
        let ticker = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.poll() }
        }
        ticker.tolerance = 0.15
        RunLoop.main.add(ticker, forMode: .common)
        timer = ticker
    }

    private func sourceExcluded(_ id: String?) -> Bool {
        Preferences.isExcluded(id, custom: Preferences.defaults.string(forKey: "excluded") ?? "")
    }

    @discardableResult
    func poll() -> Task<Void, Never>? {
        let count = pasteboard.changeCount
        guard count != seen, capture == nil else { return nil }
        seen = count
        let excluded = excludedAtActivation.contains(count)
        excludedAtActivation.removeAll()
        guard !paused, !excluded, !sourceExcluded(sourceID),
              !sourceExcluded(pasteboard.name == .general ? NSWorkspace.shared.frontmostApplication?.bundleIdentifier : nil),
              let items = pasteboard.pasteboardItems else { return nil }
        let types = Set(items.flatMap(\.types).map { $0.rawValue.lowercased() })
        guard types.isDisjoint(with: Self.privateTypes),
              !items.contains(where: { sourceExcluded($0.string(forType: .init("org.nspasteboard.source"))) })
        else { return nil }
        let foreground = pasteboard.name == .general ? NSWorkspace.shared.frontmostApplication?.bundleIdentifier : nil
        let source = items.lazy.compactMap { $0.string(forType: .init("org.nspasteboard.source")) }.first
            ?? sourceID ?? foreground
        let files = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .filter(\.isFileURL)
        let hasImage = items.contains { $0.types.contains { ClipboardImage.isImage($0.rawValue) } }
        if !files.isEmpty, source == "com.apple.finder" || !hasImage {
            save(ClipEntry(kind: .files, value: "", files: files))
            return nil
        }

        // Snapshot supported representations while the pasteboard still belongs to this copy.
        // Load promising image formats before optional fallbacks so a TIFF alternative cannot exhaust the cap.
        var remaining = entryByteLimit
        var omitted = false
        let representations = items.prefix(128).map { item in
            item.types.filter { Self.isSupported($0.rawValue) && $0 != .fileURL }
                .sorted { Self.capturePriority($0.rawValue) < Self.capturePriority($1.rawValue) }
                .compactMap { type -> Representation? in
                    guard let bytes = item.data(forType: type), !bytes.isEmpty else { return nil }
                    guard bytes.count <= remaining else {
                        omitted = true
                        ClipboardImage.log.notice("representation_skipped type=\(type.rawValue, privacy: .public) bytes=\(bytes.count) reason=entry_limit")
                        return nil
                    }
                    remaining -= bytes.count
                    return Representation(type: type.rawValue, data: bytes)
                }
        }
        guard count == pasteboard.changeCount else { return nil }
        let fileFallback = files.isEmpty ? nil : ClipEntry(kind: .files, value: "", files: files)
        let generation = captureGeneration
        let worker = Task.detached(priority: .utility) { Self.prepare(representations) }
        let task = Task { [weak self] in
            let prepared = await worker.value
            guard let self else { return }
            self.capture = nil
            guard generation == self.captureGeneration else { return }
            if let prepared {
                self.save(prepared.entry, image: prepared.image, representations: prepared.items)
            } else if let fileFallback {
                self.save(fileFallback)
            } else {
                ClipboardImage.log.notice("capture_skipped reason=no_supported_valid_representation")
            }
            if omitted, self.captureWarning == nil {
                self.captureWarning = tr("A clipboard representation exceeded the 96 MiB limit.",
                                         "Одно из представлений превысило лимит 96 МиБ.")
            }
        }
        capture = task
        return task
    }

    private nonisolated static func capturePriority(_ type: String) -> Int {
        if type == NSPasteboard.PasteboardType.string.rawValue { return -1 }
        return ClipboardImage.isImage(type) ? ClipboardImage.priority(type) : 5
    }

    private nonisolated static func isSupported(_ identifier: String) -> Bool {
        if ClipboardImage.isImage(identifier) { return true }
        if let type = UTType(identifier), type.conforms(to: .text) { return true }
        return [
            "public.url", "public.url-name", "public.pdf", "com.apple.rtfd", "com.apple.flat-rtfd",
            "com.apple.cocoa.pasteboard.color", "com.apple.webarchive",
            "WebURLsWithTitlesPboardType", "Apple URL pasteboard type", "NSStringPboardType"
        ].contains(identifier)
    }

    private nonisolated static func prepare(_ groups: [[Representation]]) -> (entry: ClipEntry, image: Data?, items: [[Representation]])? {
        var items = groups.map { group in
            group.filter { rep in
                guard ClipboardImage.isImage(rep.type), let data = rep.data else { return true }
                let valid = ClipboardImage.properties(data, type: rep.type) != nil
                if !valid {
                    ClipboardImage.log.notice("representation_skipped type=\(rep.type, privacy: .public) bytes=\(data.count) reason=invalid_image")
                }
                return valid
            }
        }.filter { !$0.isEmpty }
        let candidates = items.indices.flatMap { i in items[i].indices.map { (i, $0) } }
            .filter { ClipboardImage.isImage(items[$0.0][$0.1].type) }
        if let (i, j) = candidates.min(by: {
            ClipboardImage.priority(items[$0.0][$0.1].type) < ClipboardImage.priority(items[$1.0][$1.1].type)
        }), let bytes = items[i][j].data {
            let type = items[i][j].type
            let properties = ClipboardImage.properties(bytes, type: type)
            items[i][j].data = nil
            let entry = ClipEntry(kind: .photo, value: "", imageType: type, imageDigest: Data(SHA256.hash(data: bytes)),
                                  pixelWidth: properties?.width, pixelHeight: properties?.height)
            return (entry, bytes, items)
        }

        let all = items.flatMap { $0 }
        func string(_ types: [String]) -> String? {
            for type in types {
                guard let data = all.first(where: { $0.type == type })?.data, data.count <= 1024 * 1024 else { continue }
                if let value = String(data: data, encoding: .utf8), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return value
                }
            }
            return nil
        }
        let plain = string(["public.utf8-plain-text", "public.plain-text", "NSStringPboardType"])
            ?? all.first(where: { ["public.utf16-plain-text", "public.utf16-external-plain-text"].contains($0.type) })?.data
                .flatMap { $0.count <= 1024 * 1024 ? String(data: $0, encoding: .utf16) : nil }
        let meaningfulPlain = plain.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let url = string(["public.url"])
        let html = string(["public.html"])
        let code = all.first { $0.type != "public.html" && UTType($0.type)?.conforms(to: .sourceCode) == true }
        let plainCode = code?.data.flatMap { $0.count <= 1024 * 1024 ? String(data: $0, encoding: .utf8) : nil }
        let format = all.first { ["public.rtf", "com.apple.rtfd", "com.apple.flat-rtfd", "com.apple.cocoa.pasteboard.color"].contains($0.type) }
        let pdf = all.contains { $0.type == "public.pdf" && $0.data?.starts(with: Data("%PDF-".utf8)) == true }
        let richLabel = format.map { $0.type == "com.apple.cocoa.pasteboard.color" ? tr("Color", "Цвет") : "RTF" }
        guard let value = meaningfulPlain ?? string(["public.url-name"]) ?? url ?? plainCode ?? html.map({ String($0.prefix(300)) }) ?? richLabel ?? (pdf ? "PDF" : nil)
        else { return nil }
        let kind: Kind = url.map { Kind.classify($0) == .link } == true ? .link
            : pdf && meaningfulPlain == nil ? .files
            : code != nil || (html != nil && meaningfulPlain == nil) ? .code : Kind.classify(value)
        let canonicalPlain = all.allSatisfy { ["public.utf8-plain-text", "public.plain-text", "NSStringPboardType"].contains($0.type) }
        var entry = ClipEntry(kind: kind, value: value)
        entry.linkAddress = url
        if !canonicalPlain {
            var digest = SHA256()
            for group in items {
                for rep in group.sorted(by: { $0.type < $1.type }) {
                    digest.update(data: Data(rep.type.utf8))
                    if let data = rep.data { digest.update(data: Data(SHA256.hash(data: data))) }
                }
                digest.update(data: Data([0]))
            }
            entry.payloadDigest = Data(digest.finalize())
        }
        return (entry, nil, items)
    }

    private func save(_ incoming: ClipEntry, image: Data? = nil, representations: [[Representation]]? = nil) {
        guard canWriteIndex else { return }
        var entry = incoming
        var updated = entries
        if let index = updated.firstIndex(where: { $0.duplicates(entry) }) {
            let previous = updated.remove(at: index)
            entry.id = previous.id
            entry.pinned = previous.pinned || entry.pinned
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        do {
            let blob = try representations.map { try encoder.encode($0) }
            if blob != nil || image != nil { entry.payloadID = UUID() }
            entry.payloadBytes = (image?.count ?? 0) + (blob?.count ?? 0) + entry.value.utf8.count
            let pinnedBytes = updated.filter(\.pinned).reduce(0) { $0 + payloadSize($1) }
            guard (entry.payloadBytes ?? 0) <= max(0, storageByteLimit - pinnedBytes) else {
                captureWarning = tr("Clipboard storage is full. Unpin or remove entries to free space.",
                                    "Хранилище буфера заполнено. Открепите или удалите записи.")
                ClipboardImage.log.notice("capture_skipped reason=storage_limit")
                return
            }
            updated.insert(entry, at: 0)
            if let payloadID = entry.payloadID {
                try prepareFolder()
                if let image { try image.write(to: imageURL(payloadID), options: .atomic) }
                if let blob { try blob.write(to: payloadURL(payloadID), options: .atomic) }
            }
            if commit(trimmed(updated)) {
                captureWarning = nil
                ClipboardImage.log.info("capture_saved category=\(entry.kind.rawValue, privacy: .public) bytes=\(entry.payloadBytes ?? 0)")
            } else {
                removeUnusedPayloads()
            }
        } catch {
            storageError = true
            removeUnusedPayloads()
        }
    }

    func setLimit(_ value: Int) {
        Preferences.defaults.set(max(1, min(1000, value)), forKey: "limit")
        commit(trimmed(entries))
    }

    func pin(_ id: UUID) {
        var updated = entries
        guard let index = updated.firstIndex(where: { $0.id == id }) else { return }
        updated[index].pinned.toggle()
        commit(trimmed(updated))
    }

    func edit(_ id: UUID, text: String) {
        guard !text.isEmpty, text.utf8.count <= 1024 * 1024,
              var entry = entries.first(where: { $0.id == id }),
              entry.kind != .photo, entry.kind != .files else { return }
        entry.kind = Kind.classify(text)
        entry.value = text
        entry.payloadID = nil
        entry.payloadDigest = nil
        entry.payloadBytes = nil
        entry.linkAddress = nil
        var updated = entries.filter { $0.id != id }
        if let duplicate = updated.firstIndex(where: { $0.duplicates(entry) }) {
            let previous = updated.remove(at: duplicate)
            entry.pinned = entry.pinned || previous.pinned
        }
        let index = updated.firstIndex { $0.date < entry.date } ?? updated.endIndex
        updated.insert(entry, at: index)
        commit(updated)
    }

    func remove(_ id: UUID) { commit(entries.filter { $0.id != id }) }

    func clear() {
        do {
            if FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.removeItem(at: folder)
            }
            entries = []
            canWriteIndex = true
            captureGeneration += 1
            captureWarning = nil
            seen = pasteboard.changeCount
            storageError = false
        } catch {
            storageError = true
        }
    }

    func pasteboardWriters(for entry: ClipEntry) -> [any NSPasteboardWriting]? {
        let objects: [any NSPasteboardWriting]
        if let id = entry.payloadID {
            guard let data = try? Data(contentsOf: payloadURL(id), options: .mappedIfSafe),
                  let groups = try? PropertyListDecoder().decode([[Representation]].self, from: data) else { return nil }
            var restored: [NSPasteboardItem] = []
            for group in groups {
                let item = NSPasteboardItem()
                for representation in group {
                    guard let data = representation.data ?? (try? Data(contentsOf: imageURL(id), options: .mappedIfSafe)),
                          item.setData(data, forType: .init(representation.type)) else { return nil }
                }
                restored.append(item)
            }
            objects = restored
        } else {
            switch entry.kind {
            case .photo:
                guard let type = entry.imageType,
                      let data = try? Data(contentsOf: imageURL(entry.id), options: .mappedIfSafe) else { return nil }
                let item = NSPasteboardItem()
                guard item.setData(data, forType: .init(type)) else { return nil }
                objects = [item]
            case .files:
                guard !entry.files.isEmpty, entry.files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
                    ClipboardImage.log.notice("restore_failed reason=missing_file")
                    return nil
                }
                objects = entry.files.map { $0 as NSURL }
            default:
                objects = [entry.value as NSString]
            }
        }
        return objects.isEmpty ? nil : objects
    }

    func write(_ entry: ClipEntry) -> Bool {
        guard let objects = pasteboardWriters(for: entry) else { return false }
        pasteboard.clearContents()
        let success = pasteboard.writeObjects(objects)
        seen = pasteboard.changeCount
        ClipboardImage.log.info("restore_completed category=\(entry.kind.rawValue, privacy: .public) success=\(success)")
        return success
    }

    func imageURL(for entry: ClipEntry) -> URL { imageURL(entry.payloadID ?? entry.id) }

    func previewAlternatives(for entry: ClipEntry) -> URL? { entry.payloadID.map(payloadURL) }

    private func imageURL(_ id: UUID) -> URL { folder.appending(path: "\(id.uuidString).image") }

    private func payloadURL(_ id: UUID) -> URL { folder.appending(path: "\(id.uuidString).payload") }

    private func payloadSize(_ entry: ClipEntry) -> Int {
        entry.payloadBytes ?? (entry.kind == .photo
            ? ((try? imageURL(for: entry).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) : entry.value.utf8.count)
    }

    private func trimmed(_ input: [ClipEntry]) -> [ClipEntry] {
        var remaining = limit
        var available = max(0, storageByteLimit - input.filter(\.pinned).reduce(0) { $0 + payloadSize($1) })
        return input.filter { entry in
            if entry.pinned { return true }
            let size = payloadSize(entry)
            guard remaining > 0, size <= available else { return false }
            remaining -= 1
            available -= size
            return true
        }
    }

    private func prepareFolder() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    @discardableResult
    private func commit(_ updated: [ClipEntry]) -> Bool {
        guard canWriteIndex else { return false }
        do {
            try prepareFolder()
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(updated).write(to: folder.appending(path: "History.plist"), options: .atomic)
            entries = updated
            removeUnusedPayloads()
            storageError = false
            return true
        } catch {
            storageError = true
            return false
        }
    }

    private func removeUnusedPayloads() {
        let retained = Set(entries.flatMap { entry -> [String] in
            var names: [String] = []
            if entry.kind == .photo { names.append(imageURL(for: entry).lastPathComponent) }
            if let id = entry.payloadID { names.append(payloadURL(id).lastPathComponent) }
            return names
        })
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for url in files where ["image", "payload"].contains(url.pathExtension) && !retained.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
