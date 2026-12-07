import AppKit
import SwiftUI

struct DragSurface: NSViewRepresentable {
    let controller: ClipController
    let entry: ClipEntry
    var thumbnail: NSImage?
    var onClick: Bool = true

    func makeNSView(context: Context) -> DragSourceView {
        DragSourceView()
    }

    func updateNSView(_ view: DragSourceView, context: Context) {
        view.controller = controller
        view.entry = entry
        view.thumbnail = thumbnail
        view.pastesOnClick = onClick
    }
}

final class DragSourceView: NSView, NSDraggingSource {
    weak var controller: ClipController?
    var entry: ClipEntry?
    var thumbnail: NSImage?
    var pastesOnClick = true
    private var press: NSEvent?
    private var payload: DragPayload?
    private var tracking: NSTrackingArea?

    override func isAccessibilityElement() -> Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.openHand.set() }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
            return
        }
        press = event
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
    }

    override func mouseUp(with event: NSEvent) {
        guard press != nil else { return }
        press = nil
        guard pastesOnClick, let controller, let entry,
              bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        controller.paste(entry)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = press, let controller, let entry else { return }
        let delta = NSPoint(x: event.locationInWindow.x - start.locationInWindow.x,
                            y: event.locationInWindow.y - start.locationInWindow.y)
        guard hypot(delta.x, delta.y) >= 5 else { return }
        // Once the pointer crossed the threshold, releasing it can never activate the row.
        press = nil
        guard let payload = controller.prepareDrag(entry) else { return }
        self.payload = payload
        let image = dragPreview(for: entry)
        let origin = convert(start.locationInWindow, from: nil)
        let frame = NSRect(x: origin.x - image.size.width / 2, y: origin.y - image.size.height / 2,
                           width: image.size.width, height: image.size.height)
        let items = payload.writers.enumerated().map { index, writer in
            let item = NSDraggingItem(pasteboardWriter: writer)
            item.setDraggingFrame(frame, contents: index == 0 ? image : nil)
            return item
        }
        let session = beginDraggingSession(with: items, event: start, source: self)
        session.draggingFormation = .none
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        let file = payload?.exportedFile
        payload = nil
        press = nil
        controller?.finishDrag(exportedFile: file, accepted: operation.contains(.copy))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let entry, let controller else { return nil }
        let menu = NSMenu()
        func add(_ title: String, _ action: @escaping () -> Void) {
            let item = DragMenuItem(title: title, action: action)
            menu.addItem(item)
        }
        add(tr("Insert", "Вставить")) { [weak controller] in controller?.paste(entry) }
        add(entry.pinned ? tr("Unpin", "Открепить") : tr("Pin", "Закрепить")) { [weak controller] in
            controller?.history.pin(entry.id)
        }
        if entry.kind != .photo && entry.kind != .files {
            add(tr("Edit", "Редактировать")) { [weak controller] in controller?.beginEditing(entry) }
        }
        add(tr("Delete", "Удалить")) { [weak controller] in controller?.delete(entry) }
        return menu
    }

    private func dragPreview(for entry: ClipEntry) -> NSImage {
        let fileIcon = entry.files.first.map { NSWorkspace.shared.icon(forFile: $0.path) }
        let visual = thumbnail ?? fileIcon
        let text = if entry.files.count > 1 {
            tr("\(entry.files.count) items", "Объектов: \(entry.files.count)")
        } else if entry.kind == .photo || entry.kind == .files {
            entry.title
        } else {
            String(entry.value.prefix(160).split(separator: "\n", maxSplits: 3).prefix(3).joined(separator: "\n"))
        }
        let size = NSSize(width: 224, height: 66)
        return NSImage(size: size, flipped: true) { rect in
            NSColor(srgbRed: 0.21, green: 0.10, blue: 0.15, alpha: 0.95).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12).fill()
            let margin: CGFloat = 10
            if let visual {
                let ratio = min(58 / max(visual.size.width, 1), 46 / max(visual.size.height, 1))
                let width = visual.size.width * ratio
                let height = visual.size.height * ratio
                visual.draw(in: NSRect(x: margin + (58 - width) / 2, y: (size.height - height) / 2,
                                       width: width, height: height),
                            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let x = visual == nil ? margin : 77
            let font = entry.kind == .code ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
                : NSFont.systemFont(ofSize: 13, weight: .medium)
            (text as NSString).draw(with: NSRect(x: x, y: margin, width: size.width - x - margin, height: size.height - 2 * margin),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: [.font: font, .foregroundColor: NSColor.white, .paragraphStyle: paragraph])
            return true
        }
    }
}

private final class DragMenuItem: NSMenuItem {
    private let perform: () -> Void

    init(title: String, action: @escaping () -> Void) {
        perform = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("DragMenuItem is created programmatically") }

    @objc private func invoke() { perform() }
}
