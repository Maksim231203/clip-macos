import AppKit
import UniformTypeIdentifiers

struct DragPayload {
    let writers: [any NSPasteboardWriting]
    let exportedFile: URL?
}

/// A receiving app may open a dragged file after AppKit reports the drop.
@MainActor
final class DragExports {
    private let root: URL
    private let retention: TimeInterval = 24 * 60 * 60
    private let byteLimit = 512 * 1024 * 1024
    private var activeDirectories = Set<String>()

    init(root: URL = FileManager.default.temporaryDirectory.appending(path: "io.github.maksim231203.clip-drag")) {
        self.root = root
    }

    func prepare(_ entry: ClipEntry, history: History) -> DragPayload? {
        guard var writers = history.pasteboardWriters(for: entry) else { return nil }

        if entry.kind == .link, let first = writers.first {
            let item = (first as? NSPasteboardItem) ?? NSPasteboardItem()
            if item.string(forType: .URL) == nil {
                let address = entry.linkAddress ?? entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if Kind.classify(address) == .link { item.setString(address, forType: .URL) }
            }
            if item.string(forType: .string) == nil { item.setString(entry.value, forType: .string) }
            writers[0] = item
        }

        // Put the file alternative on the same item as the image data so a drop yields one object.
        guard entry.kind == .photo, let type = entry.imageType.flatMap(ClipboardImage.type),
              let ext = type.preferredFilenameExtension,
              let item = writers.compactMap({ $0 as? NSPasteboardItem }).first(where: {
                  $0.types.contains(.init(entry.imageType ?? ""))
              }),
              let file = export(source: history.imageURL(for: entry), identifier: entry.payloadID ?? entry.id,
                                extension: ext) else {
            return DragPayload(writers: writers, exportedFile: nil)
        }
        item.setString(file.absoluteString, forType: .fileURL)
        return DragPayload(writers: writers, exportedFile: file)
    }

    func finish(_ exportedFile: URL?, now: Date = Date()) {
        guard let directory = exportedFile?.deletingLastPathComponent(),
              activeDirectories.remove(directory.standardizedFileURL.path) != nil else { return }
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: directory.path)
    }

    func cleanExpired(now: Date = Date()) {
        for directory in directories() where !activeDirectories.contains(directory.standardizedFileURL.path) {
            guard let modified = try? directory.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) >= retention else { continue }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func export(source: URL, identifier: UUID, extension ext: String) -> URL? {
        cleanExpired()
        let manager = FileManager.default
        let directory = root.appending(path: identifier.uuidString, directoryHint: .isDirectory)
        let file = directory.appending(path: "Clip Image").appendingPathExtension(ext)
        do {
            if !manager.fileExists(atPath: file.path) {
                guard let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= byteLimit - storedBytes() else { return nil }
                try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
                try manager.copyItem(at: source, to: file)
            }
            activeDirectories.insert(directory.standardizedFileURL.path)
            return file
        } catch {
            return nil
        }
    }

    private func directories() -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let candidates = (try? FileManager.default.contentsOfDirectory(at: root,
                                                                        includingPropertiesForKeys: Array(keys))) ?? []
        return candidates.filter {
            guard UUID(uuidString: $0.lastPathComponent) != nil,
                  let metadata = try? $0.resourceValues(forKeys: keys) else { return false }
            return metadata.isDirectory == true && metadata.isSymbolicLink == false
        }
    }

    private func storedBytes() -> Int {
        directories().flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        }.reduce(0) { total, file in
            total + ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }
}
