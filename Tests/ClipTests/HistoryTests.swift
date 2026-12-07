import AppKit
import ImageIO
import UniformTypeIdentifiers

private struct TestFailure: Error, CustomStringConvertible {
    var description: String
}

private func equal<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) throws {
    guard actual == expected else { throw TestFailure(description: "Values differ at line \(line)") }
}

private func unwrap<T>(_ value: T?, line: UInt = #line) throws -> T {
    guard let value else { throw TestFailure(description: "Missing value at line \(line)") }
    return value
}

@main
struct HistoryTests {
    @MainActor static func main() async throws {
        let suite = Self()
        try suite.testClassificationAndExclusions()
        print("PASS classification and exclusions")
        try await suite.testHistoryLifecycleAndClipboardPrivacy()
        print("PASS history lifecycle and private/pause markers")
        try await suite.testImageAndMultiFileRoundTrip()
        print("PASS image and multi-file round trip")
        try await suite.testImageFormats()
        try await suite.testRepresentations()
        try await suite.testStorageAndLegacyCompatibility()
        print("PASS limits, corrupted image fallback and legacy compatibility")
        try await suite.testDragRepresentations()
        print("PASS drag payloads, original bytes, file grouping, clipboard isolation and export cleanup")
    }
    func testClassificationAndExclusions() throws {
        try equal(Kind.classify("https://example.test/a"), .link)
        try equal(Kind.classify("https://example.test and more"), .text)
        try equal(Kind.classify("const clip = new Clipboard();"), .code)
        try equal(Kind.classify("Встреча в пятницу"), .text)
        try equal(Preferences.isExcluded("COM.1PASSWORD.1PASSWORD", custom: ""), true)
        try equal(Preferences.isExcluded("net.example.private", custom: "com.example, net.example.PRIVATE"), true)
        try equal(Preferences.isExcluded("com.example.editor", custom: ""), false)
    }

    @MainActor
    func testHistoryLifecycleAndClipboardPrivacy() async throws {
        let defaults = Preferences.defaults
        let savedLimit = defaults.object(forKey: "limit")
        let savedPause = defaults.object(forKey: "paused")
        let board = NSPasteboard(name: .init(UUID().uuidString))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
            defaults.set(savedLimit, forKey: "limit")
            defaults.set(savedPause, forKey: "paused")
        }
        let history = History(folder: folder, pasteboard: board)
        history.paused = false
        history.setLimit(2)

        func copy(_ text: String, concealed: Bool = false) async {
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            if concealed { item.setString("", forType: .init("org.nspasteboard.ConcealedType")) }
            board.clearContents()
            board.writeObjects([item])
            await history.poll()?.value
        }

        await copy("keep")
        let original = try unwrap(history.entries.first?.id)
        history.pin(original)
        await copy("keep")
        try equal(history.entries.count, 1)
        try equal(history.entries.first?.id, original)
        await copy("older")
        await copy("newer")
        await copy("latest")
        await copy("hidden", concealed: true)
        history.paused = true
        await copy("paused")
        history.paused = false
        try equal(history.entries.map(\.value), ["latest", "newer", "keep"])
        try equal(history.entries.filter(\.pinned).map(\.id), [original])

        history.edit(original, text: "latest")
        try equal(history.entries.count, 2)
        let pinned = try unwrap(history.entries.first(where: \.pinned))
        try equal(pinned.value, "latest")
        try equal(history.write(pinned), true)
        await history.poll()?.value
        try equal(board.string(forType: .string), "latest")
        try equal(History(folder: folder, pasteboard: board).entries, history.entries)
        history.clear()
        try equal(history.entries.isEmpty, true)
        try equal(FileManager.default.fileExists(atPath: folder.path), false)
    }

    @MainActor
    func testImageAndMultiFileRoundTrip() async throws {
        let savedPause = Preferences.defaults.object(forKey: "paused")
        let board = NSPasteboard(name: .init(UUID().uuidString))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
            Preferences.defaults.set(savedPause, forKey: "paused")
        }
        let history = History(folder: folder, pasteboard: board)
        history.paused = false
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 3,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        let data = try unwrap(bitmap?.representation(using: .png, properties: [:]))
        board.clearContents()
        board.setData(data, forType: .png)
        await history.poll()?.value
        let photo = try unwrap(history.entries.first)
        try equal(photo.kind, .photo)
        try equal(photo.pixelWidth, 2)
        try equal(photo.pixelHeight, 3)
        try equal(history.write(photo), true)
        try equal(board.data(forType: .png), data)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = [folder.appending(path: "sample.pdf"), folder.appending(path: "sample-folder")]
        try Data("%PDF-1.4".utf8).write(to: urls[0])
        try FileManager.default.createDirectory(at: urls[1], withIntermediateDirectories: true)
        board.clearContents()
        board.writeObjects(urls.map { $0 as NSURL })
        await history.poll()?.value
        let files = try unwrap(history.entries.first)
        try equal(files.kind, .files)
        try equal(files.files.map(\.path), urls.map(\.path))
        try equal(history.write(files), true)
        let copied = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        try equal(copied?.map(\.path), urls.map(\.path))
        history.remove(photo.id)
        try equal(FileManager.default.fileExists(atPath: history.imageURL(for: photo).path), false)
    }

    @MainActor
    private func isolated(entryLimit: Int = 96 * 1024 * 1024, storageLimit: Int = 512 * 1024 * 1024,
                          test: (History, NSPasteboard, URL) async throws -> Void) async throws {
        let savedPause = Preferences.defaults.object(forKey: "paused")
        let board = NSPasteboard(name: .init(UUID().uuidString))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
            Preferences.defaults.set(savedPause, forKey: "paused")
        }
        let history = History(folder: folder, pasteboard: board, entryByteLimit: entryLimit, storageByteLimit: storageLimit)
        history.paused = false
        try await test(history, board, folder)
    }

    private func fixture(_ ext: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: "Tests/ClipTests/Fixtures/sample.\(ext)"))
    }

    @MainActor
    private func copy(_ values: [(String, Data)], to board: NSPasteboard, history: History) async {
        let item = NSPasteboardItem()
        for (type, data) in values { item.setData(data, forType: .init(type)) }
        board.clearContents()
        board.writeObjects([item])
        await history.poll()?.value
    }

    @MainActor
    func testImageFormats() async throws {
        let formats: [(String, UTType)] = [
            ("png", .png), ("jpeg", .jpeg), ("heic", .heic), ("heic", .heif),
            ("tiff", .tiff), ("webp", .webP), ("gif", .gif), ("bmp", .bmp)
        ]
        for (ext, type) in formats {
            try await isolated { history, board, folder in
                let original = try fixture(ext)
                let reps = [(type.identifier, original)]
                await copy(reps, to: board, history: history)
                let entry = try unwrap(history.entries.first)
                try equal(entry.kind, .photo)
                try equal(entry.imageType, type.identifier)
                try equal(entry.pixelWidth, 64)
                try equal(entry.pixelHeight, 48)
                try equal(entry.title.contains("64 × 48"), true)
                let preview = try unwrap(ClipboardImage.thumbnail(at: history.imageURL(for: entry)))
                try equal(preview.width * 48, preview.height * 64)
                if type == .gif {
                    let source = try unwrap(CGImageSourceCreateWithData(original as CFData, nil))
                    try equal(CGImageSourceGetCount(source), 2)
                }
                history.pin(entry.id)
                await copy(reps, to: board, history: history)
                try equal(history.entries.count, 1)
                let pinned = try unwrap(history.entries.first)
                try equal(pinned.id, entry.id)
                try equal(pinned.pinned, true)
                try equal(FileManager.default.fileExists(atPath: history.imageURL(for: entry).path), false)
                let reloaded = History(folder: folder, pasteboard: board)
                try equal(reloaded.entries, history.entries)
                try equal(reloaded.write(pinned), true)
                try equal(board.pasteboardItems?.first?.data(forType: .init(type.identifier)), original)
                print("PASS \(type.identifier): capture, preview, same bytes, restart and pinned dedup")
            }
        }
        try await isolated { history, board, folder in
            let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="64" height="48"><rect width="64" height="48"/></svg>"#.utf8)
            let png = try fixture("png")
            await copy([(UTType.svg.identifier, svg)], to: board, history: history)
            let vector = try unwrap(history.entries.first)
            try equal(vector.kind, .photo)
            try equal(ClipboardImage.thumbnail(at: history.imageURL(for: vector)) == nil, true)
            await copy([(UTType.svg.identifier, svg), (UTType.png.identifier, png)], to: board, history: history)
            let entry = try unwrap(history.entries.first)
            try equal(entry.id, vector.id)
            try equal(entry.imageType, UTType.svg.identifier)
            try equal(ClipboardImage.thumbnail(at: history.imageURL(for: entry), alternatives: history.previewAlternatives(for: entry))?.width, 64)
            try equal(History(folder: folder, pasteboard: board).write(entry), true)
            try equal(board.pasteboardItems?.first?.data(forType: .init(UTType.svg.identifier)), svg)
            try equal(board.pasteboardItems?.first?.data(forType: .png), png)
            print("PASS SVG original with raster preview fallback")
        }
    }

    @MainActor
    func testRepresentations() async throws {
        try await isolated { history, board, folder in
            let plain = NSPasteboard.PasteboardType.string.rawValue
            let formats: [(Kind, [(String, Data)])] = [
                (.text, [(plain, Data("Кириллица, café, 🤖\nВторая строка".utf8))]),
                (.text, [("public.utf16-external-plain-text", try unwrap("Unicode 💻".data(using: .utf16)))]),
                (.text, [(plain, Data("Hello".utf8)), ("public.html", Data("<b>Hello</b>".utf8)),
                         ("public.rtf", Data(#"{\rtf1\ansi \b Hello}"#.utf8))]),
                (.link, [(plain, Data("Example picture".utf8)), ("public.url-name", Data("Example picture".utf8)),
                         ("public.url", Data("https://example.test/a.webp?q=1#anchor".utf8))]),
                (.text, [(plain, Data("#782D43".utf8))]),
                (.text, [(plain, Data("rgb(120, 45, 67)".utf8))])
            ]
            let code = [
                "struct Example { let value: Int }", "const value = () => 1;",
                "interface Example { value: string }", "def example():\n    return 1",
                "<strong>Example</strong>", ".clip { color: red; }",
                #"{"name":"clip"}"#, #"<?xml version="1.0"?><clip/>"#, "git status --short"
            ]
            for (kind, reps) in formats + code.map({ (.code, [(plain, Data($0.utf8))]) }) {
                await copy(reps, to: board, history: history)
                let entry = try unwrap(history.entries.first)
                guard entry.kind == kind else {
                    throw TestFailure(description: "Expected \(kind) for fixture \(entry.value), got \(entry.kind)")
                }
                let reloaded = History(folder: folder, pasteboard: board)
                try equal(reloaded.write(entry), true)
                for (type, bytes) in reps { try equal(board.pasteboardItems?.first?.data(forType: .init(type)), bytes) }
                if kind == .link { try equal(entry.matches("q=1"), true) }
            }
            print("PASS Unicode, multiline, code, HEX/RGB, rich text and URL representations")
        }

        try await isolated { history, board, folder in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let types = ["pdf", "docx", "xlsx", "txt", "zip", "dmg", "png", "mp3", "mp4"]
            let files = types.map { folder.appending(path: "reference.\($0)") }
            for file in files { try Data([0]).write(to: file) }
            let directory = folder.appending(path: "sample folder", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let urls = files + [directory]
            for _ in 0..<2 {
                board.clearContents()
                board.writeObjects(urls.map { $0 as NSURL })
                await history.poll()?.value
            }
            let entry = try unwrap(history.entries.first)
            try equal(history.entries.count, 1)
            try equal(entry.kind, .files)
            try equal(entry.payloadID, nil)
            try equal(History(folder: folder, pasteboard: board).write(entry), true)
            try equal((board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.map(\.path), urls.map(\.path))
            try FileManager.default.removeItem(at: files[0])
            try equal(history.write(entry), false)

            let png = try fixture("png")
            let fileURL = Data(files[6].absoluteString.utf8)
            await copy([("public.file-url", fileURL), ("public.png", png)], to: board, history: history)
            try equal(history.entries.first?.kind, .photo)
            await copy([("public.file-url", fileURL), ("public.png", png),
                        ("org.nspasteboard.source", Data("com.apple.finder".utf8))], to: board, history: history)
            try equal(history.entries.first?.kind, .files)
            print("PASS files, folder, batch, missing path and Finder/image precedence")
        }
    }

    @MainActor
    func testStorageAndLegacyCompatibility() async throws {
        try await isolated(entryLimit: 700, storageLimit: 1200) { history, board, folder in
            await copy([("public.png", Data(repeating: 0, count: 701))], to: board, history: history)
            try equal(history.entries.isEmpty, true)
            try equal(history.captureWarning != nil, true)
            await copy([("public.png", Data("broken".utf8)), ("public.utf8-plain-text", Data("fallback".utf8))],
                       to: board, history: history)
            try equal(history.entries.first?.kind, .text)
            try equal(history.entries.first?.value, "fallback")
            let png = try fixture("png")
            await copy([("public.png", png)], to: board, history: history)
            history.pin(try unwrap(history.entries.first?.id))
            for i in 0..<4 {
                await copy([("public.utf8-plain-text", Data((String(repeating: "A", count: 260) + String(i)).utf8))],
                           to: board, history: history)
            }
            try equal(history.entries.count < 6, true)
            try equal(history.entries.filter(\.pinned).map(\.kind), [.photo])
            let stored = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
                .filter { ["image", "payload"].contains($0.pathExtension) }
                .reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
            try equal(stored <= 1200, true)
        }

        try await isolated { _, board, folder in
            let id = UUID()
            let old: [[String: Any]] = [[
                "id": id.uuidString, "kind": "photo", "value": "", "files": [], "imageType": "public.png",
                "imageDigest": Data([1]), "pixelWidth": 64, "pixelHeight": 48, "date": Date(), "pinned": true
            ]]
            let png = try fixture("png")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let bytes = try PropertyListSerialization.data(fromPropertyList: old, format: .binary, options: 0)
            try bytes.write(to: folder.appending(path: "History.plist"))
            try png.write(to: folder.appending(path: "\(id.uuidString).image"))
            let reloaded = History(folder: folder, pasteboard: board)
            let entry = try unwrap(reloaded.entries.first)
            try equal(entry.id, id)
            try equal(entry.pinned, true)
            try equal(reloaded.write(entry), true)
            try equal(board.data(forType: .png), png)
        }
    }


    @MainActor
    func testDragRepresentations() async throws {
        try await isolated { history, board, folder in
            let root = folder.appending(path: "drag-exports", directoryHint: .isDirectory)
            let exports = DragExports(root: root)
            let imageTypes: [(String, UTType)] = [
                ("png", .png), ("jpeg", .jpeg), ("heic", .heic), ("tiff", .tiff),
                ("webp", .webP), ("gif", .gif), ("bmp", .bmp)
            ]
            for (ext, type) in imageTypes + [("svg", .svg)] {
                let bytes = ext == "svg"
                    ? Data(#"<svg xmlns="http://www.w3.org/2000/svg"><rect width="8" height="8"/></svg>"#.utf8)
                    : try fixture(ext)
                await copy([(type.identifier, bytes)], to: board, history: history)
                let entry = try unwrap(history.entries.first)
                let clipboardCount = NSPasteboard.general.changeCount
                let isolatedCount = board.changeCount
                let payload = try unwrap(exports.prepare(entry, history: history))
                let item = try unwrap(payload.writers.first as? NSPasteboardItem)
                let file = try unwrap(payload.exportedFile)
                try equal(payload.writers.count, 1)
                try equal(NSPasteboard.general.changeCount, clipboardCount)
                try equal(board.changeCount, isolatedCount)
                try equal(item.data(forType: .init(type.identifier)), bytes)
                try equal(item.string(forType: .fileURL), file.absoluteString)
                try equal(file.pathExtension, type.preferredFilenameExtension)
                try equal(try Data(contentsOf: file), bytes)
                try equal(file == history.imageURL(for: entry), false)

                let future = Date().addingTimeInterval(48 * 3600)
                exports.cleanExpired(now: future)
                try equal(FileManager.default.fileExists(atPath: file.path), true)
                exports.finish(file)
                try equal(FileManager.default.fileExists(atPath: file.path), true)
                exports.cleanExpired(now: future)
                try equal(FileManager.default.fileExists(atPath: file.path), false)
                try equal(FileManager.default.fileExists(atPath: history.imageURL(for: entry).path), true)
            }

            let url = "https://example.test/clip?q=104"
            let rtf = Data(#"{\rtf1\ansi \b Drag}"#.utf8)
            let html = Data("<b>Drag</b>".utf8)
            await copy([("public.utf8-plain-text", Data(url.utf8)), ("public.rtf", rtf), ("public.html", html)],
                       to: board, history: history)
            let link = try unwrap(history.entries.first)
            let linkDrag = try unwrap(exports.prepare(link, history: history))
            let linkItem = try unwrap(linkDrag.writers.first as? NSPasteboardItem)
            try equal(linkItem.string(forType: .URL), url)
            try equal(linkItem.data(forType: .init("public.rtf")), rtf)
            try equal(linkItem.data(forType: .init("public.html")), html)
            try equal(linkDrag.exportedFile, nil)

            let text = "Код 🧪\nстрока"
            await copy([("public.utf8-plain-text", Data(text.utf8))], to: board, history: history)
            let textEntry = try unwrap(history.entries.first)
            let textDrag = try unwrap(exports.prepare(textEntry, history: history))
            try equal((textDrag.writers.first as? NSPasteboardItem)?.string(forType: .string), text)

            let source = folder.appending(path: "original.pdf")
            let directory = folder.appending(path: "original-folder", directoryHint: .isDirectory)
            let sourceData = Data("%PDF-1.4 fixture".utf8)
            try sourceData.write(to: source)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            board.clearContents()
            board.writeObjects([source as NSURL, directory as NSURL])
            await history.poll()?.value
            let files = try unwrap(history.entries.first)
            let batch = try unwrap(exports.prepare(files, history: history))
            try equal(batch.writers.count, 2)
            try equal(batch.writers.compactMap { ($0 as? NSURL)?.path }, [source.path, directory.path])
            try equal(batch.exportedFile, nil)
            try equal(try Data(contentsOf: source), sourceData)
            try equal(FileManager.default.fileExists(atPath: directory.path), true)
            let reloaded = History(folder: folder, pasteboard: board)
            try equal(reloaded.entries, history.entries)
            try FileManager.default.removeItem(at: source)
            try equal(exports.prepare(files, history: history) == nil, true)

            // Startup cleanup only touches old, app-owned export directories.
            let unrelated = root.appending(path: "marker", directoryHint: .isDirectory)
            let expired = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: expired, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -48 * 3600)],
                                                  ofItemAtPath: expired.path)
            DragExports(root: root).cleanExpired()
            try equal(FileManager.default.fileExists(atPath: expired.path), false)
            try equal(FileManager.default.fileExists(atPath: unrelated.path), true)
        }
    }

}
