import AppKit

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
    @MainActor static func main() throws {
        let suite = Self()
        try suite.testClassificationAndExclusions()
        print("PASS classification and exclusions")
        try suite.testHistoryLifecycleAndClipboardPrivacy()
        print("PASS history lifecycle and private/pause markers")
        try suite.testImageAndMultiFileRoundTrip()
        print("PASS image and multi-file round trip")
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
    func testHistoryLifecycleAndClipboardPrivacy() throws {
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

        func copy(_ text: String, concealed: Bool = false) {
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            if concealed { item.setString("", forType: .init("org.nspasteboard.ConcealedType")) }
            board.clearContents()
            board.writeObjects([item])
            history.poll()
        }

        copy("keep")
        let original = try unwrap(history.entries.first?.id)
        history.pin(original)
        copy("keep")
        try equal(history.entries.count, 1)
        try equal(history.entries.first?.id, original)
        copy("older")
        copy("newer")
        copy("latest")
        copy("hidden", concealed: true)
        history.paused = true
        copy("paused")
        history.paused = false
        try equal(history.entries.map(\.value), ["latest", "newer", "keep"])
        try equal(history.entries.filter(\.pinned).map(\.id), [original])

        history.edit(original, text: "latest")
        try equal(history.entries.count, 2)
        let pinned = try unwrap(history.entries.first(where: \.pinned))
        try equal(pinned.value, "latest")
        try equal(history.write(pinned), true)
        history.poll()
        try equal(board.string(forType: .string), "latest")
        try equal(History(folder: folder, pasteboard: board).entries, history.entries)
        history.clear()
        try equal(history.entries.isEmpty, true)
        try equal(FileManager.default.fileExists(atPath: folder.path), false)
    }

    @MainActor
    func testImageAndMultiFileRoundTrip() throws {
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
        history.poll()
        let photo = try unwrap(history.entries.first)
        try equal(photo.kind, .photo)
        try equal(photo.pixelWidth, 2)
        try equal(photo.pixelHeight, 3)
        try equal(history.write(photo), true)
        try equal(board.data(forType: .png), data)

        let urls = [URL(fileURLWithPath: "/tmp/example-a"), URL(fileURLWithPath: "/tmp/example-b")]
        board.clearContents()
        board.writeObjects(urls.map { $0 as NSURL })
        history.poll()
        let files = try unwrap(history.entries.first)
        try equal(files.kind, .files)
        try equal(files.files.map(\.path), urls.map(\.path))
        try equal(history.write(files), true)
        let copied = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        try equal(copied?.map(\.path), urls.map(\.path))
        history.remove(photo.id)
        try equal(FileManager.default.fileExists(atPath: history.imageURL(photo.id).path), false)
    }
}
