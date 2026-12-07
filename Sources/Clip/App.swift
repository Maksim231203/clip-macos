import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

@main
struct ClipApplication {
    @MainActor static func main() {
        let app = NSApplication.shared
        let controller = ClipController()
        app.delegate = controller
        app.setActivationPolicy(.accessory)
        app.run()
        withExtendedLifetime(controller) {}
    }
}

final class ClipPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

enum Surface { case history, radial, settings, editor, confirm }

@MainActor
final class ClipController: NSObject, NSApplicationDelegate, ObservableObject {
    let history = History()
    @Published var surface: Surface = .history
    @Published var shown = false
    @Published var query = ""
    @Published var kind: Kind?
    @Published var pinnedOnly = false
    @Published var selection: UUID?
    @Published var focusSearch = 0
    @Published var draft = ""
    @Published var recording: UInt32?
    @Published var notice = ""
    @Published var language = Preferences.defaults.string(forKey: "language") ?? "system"
    @Published var historyShortcut = Shortcut.load("historyShortcut", fallback: .history)
    @Published var radialShortcut = Shortcut.load("radialShortcut", fallback: .radial)
    @Published var loginStatus = SMAppService.mainApp.status

    private var editedID: UUID?
    private var confirmation: (() -> Void)?
    private var confirmationReturn: Surface = .history
    @Published var confirmationTitle = ""
    private var statusItem: NSStatusItem!
    private var panel: ClipPanel!
    private var hotKeys: HotKeys!
    private var eventMonitor: Any?
    private var outsideMonitor: Any?
    private var previousApp: NSRunningApplication?
    private var anchor = NSPoint.zero
    private var visibleScreen = NSRect.zero
    private var scrollTime: TimeInterval = 0
    private var visibilityGeneration = 0

    var filtered: [ClipEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return history.entries.filter {
            (kind == nil || $0.kind == kind) && (!pinnedOnly || $0.pinned) && $0.matches(needle)
        }
    }

    var activeEntries: [ClipEntry] { surface == .radial ? history.entries : filtered }

    var selected: ClipEntry? {
        let entries = activeEntries
        return entries.first { $0.id == selection } ?? entries.first
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(named: "MenuIcon") ?? NSImage(systemSymbolName: "list.bullet.clipboard", accessibilityDescription: "Clip")
            button.image?.isTemplate = true
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Clip."
        }
        panel = ClipPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.hasShadow = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: ClipRoot(controller: self, history: history))

        hotKeys = HotKeys { [weak self] id in self?.toggle(id == 1 ? .history : .radial) }
        let registeredHistory = hotKeys.register(historyShortcut, id: 1)
        let registeredRadial = hotKeys.register(radialShortcut, id: 2)
        if !registeredHistory || !registeredRadial {
            notice = tr("A global shortcut is unavailable. Choose another in Settings.",
                        "Глобальное сочетание недоступно. Укажите другое в настройках.")
        }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        history.start()
    }

    @objc private func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            let actions: [(String, Selector, String)] = [
                (tr("History", "История"), #selector(menuHistory), ""),
                (tr("Circular menu", "Круговое меню"), #selector(menuRadial), ""),
                (tr("Settings", "Настройки"), #selector(menuSettings), ","),
                (history.paused ? tr("Resume capture", "Возобновить запись") : tr("Pause capture", "Приостановить запись"), #selector(menuPause), ""),
                (tr("Quit Clip", "Завершить Clip"), #selector(menuQuit), "q")
            ]
            for (title, action, key) in actions {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
                item.target = self
            }
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            toggle(.history)
        }
    }

    @objc private func menuHistory() { show(.history) }
    @objc private func menuRadial() { show(.radial) }
    @objc private func menuSettings() { show(.settings) }
    @objc private func menuPause() { history.paused.toggle() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    func toggle(_ mode: Surface) {
        if shown && surface == mode { hide() } else { show(mode) }
    }

    func show(_ mode: Surface) {
        if !shown {
            let front = NSWorkspace.shared.frontmostApplication
            previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
            anchor = NSEvent.mouseLocation
            visibleScreen = (NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main)?.visibleFrame ?? .zero
            if mode != .radial {
                anchor = NSPoint(x: visibleScreen.midX, y: visibleScreen.maxY - min(130, visibleScreen.height * 0.18))
            }
        }
        if mode == .history || mode == .radial {
            query = ""
            kind = nil
            pinnedOnly = false
            selection = history.entries.first?.id
        }
        if mode == .settings { loginStatus = SMAppService.mainApp.status }
        surface = mode
        resize()
        visibilityGeneration += 1
        if !shown {
            panel.makeKeyAndOrderFront(nil)
            installOutsideMonitor()
        }
        shown = true
    }

    func resize() {
        let size: NSSize
        switch surface {
        case .radial: size = NSSize(width: 336, height: 276)
        case .history: size = NSSize(width: 432, height: CGFloat(224 + min(max(filtered.count, 1), 4) * 62))
        case .editor: size = NSSize(width: 432, height: 300)
        case .settings: size = NSSize(width: 462, height: 548)
        case .confirm: size = NSSize(width: 412, height: 206)
        }
        let margin: CGFloat = 4
        let x = min(max(anchor.x - size.width / 2, visibleScreen.minX + margin), visibleScreen.maxX - size.width - margin)
        let top = surface == .radial ? anchor.y + size.height / 2 + 25 : anchor.y
        let y = min(max(top - size.height, visibleScreen.minY + margin), visibleScreen.maxY - size.height - margin)
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
    }

    func hide(immediately: Bool = false) {
        guard shown else { return }
        visibilityGeneration += 1
        let generation = visibilityGeneration
        shown = false
        recording = nil
        if let outsideMonitor { NSEvent.removeMonitor(outsideMonitor) }
        outsideMonitor = nil
        if immediately || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                guard let self, self.visibilityGeneration == generation else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    private func installOutsideMonitor() {
        if let outsideMonitor { NSEvent.removeMonitor(outsideMonitor) }
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard shown else { return event }
        if event.window !== panel {
            if event.window !== statusItem.button?.window && event.type != .keyDown && event.type != .scrollWheel { hide() }
            return event
        }
        if event.type == .scrollWheel && surface == .radial {
            if abs(event.scrollingDeltaY) > 0.6 && event.timestamp - scrollTime > 0.16 && event.momentumPhase.isEmpty {
                scrollTime = event.timestamp
                move(event.scrollingDeltaY < 0 ? 1 : -1, wrap: true)
            }
            return nil
        }
        guard event.type == .keyDown else { return event }
        if event.keyCode == kVK_Escape {
            if recording != nil { recording = nil }
            else if surface == .confirm { cancelConfirmation() }
            else { hide() }
            return nil
        }
        if let recording {
            if let shortcut = Shortcut(event: event) { changeShortcut(shortcut, id: recording) }
            else { notice = tr("Use a letter or number with ⌘, ⌥ or ⌃.", "Используйте букву или цифру с ⌘, ⌥ или ⌃.") }
            return nil
        }
        guard surface == .history || surface == .radial else { return event }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "f", surface == .history {
                focusSearch += 1
                return nil
            }
            if key == ",", surface == .history {
                show(.settings)
                return nil
            }
            if let key, let number = Int(key), (1...9).contains(number) {
                let entries = activeEntries
                if entries.indices.contains(number - 1) { paste(entries[number - 1]) }
                return nil
            }
        }
        guard flags.isEmpty else { return event }
        switch Int(event.keyCode) {
        case kVK_UpArrow: move(-1, wrap: surface == .radial)
        case kVK_DownArrow: move(1, wrap: surface == .radial)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let selected { paste(selected) }
        default: return event
        }
        return nil
    }

    private func move(_ step: Int, wrap: Bool) {
        let entries = activeEntries
        guard !entries.isEmpty else { return }
        let current = entries.firstIndex { $0.id == selection } ?? 0
        let index = wrap ? (current + step + entries.count) % entries.count : min(max(current + step, 0), entries.count - 1)
        selection = entries[index].id
    }

    func paste(_ entry: ClipEntry) {
        guard history.write(entry) else {
            notice = tr("Could not copy this item.", "Не удалось скопировать запись.")
            return
        }
        let destination = previousApp
        let trusted = AXIsProcessTrusted()
        if !trusted || destination == nil {
            hide()
            return
        }
        hide(immediately: true)
        guard let destination, !destination.isTerminated else { return }
        destination.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == destination.processIdentifier,
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.postToPid(destination.processIdentifier)
            up.postToPid(destination.processIdentifier)
        }
    }

    func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    func beginEditing(_ entry: ClipEntry) {
        editedID = entry.id
        draft = entry.value
        show(.editor)
    }

    func saveEdit() {
        if let editedID { history.edit(editedID, text: draft) }
        hide()
    }

    func delete(_ entry: ClipEntry) {
        if entry.pinned {
            confirm(tr("Delete pinned item?", "Удалить закреплённую запись?")) { [weak self] in
                self?.history.remove(entry.id)
                self?.hide()
            }
        } else {
            history.remove(entry.id)
            if surface == .radial { hide() }
        }
    }

    func clear() {
        confirm(tr("Delete all history, including pinned items?", "Удалить всю историю, включая закреплённые записи?")) { [weak self] in
            self?.history.clear()
            self?.show(.settings)
        }
    }

    private func confirm(_ title: String, action: @escaping () -> Void) {
        confirmationTitle = title
        confirmationReturn = surface
        confirmation = action
        show(.confirm)
    }

    func confirmDeletion() {
        let action = confirmation
        confirmation = nil
        action?()
    }

    func cancelConfirmation() {
        confirmation = nil
        show(confirmationReturn)
    }

    private func changeShortcut(_ shortcut: Shortcut, id: UInt32) {
        let previous = id == 1 ? historyShortcut : radialShortcut
        if shortcut.key != previous.key || shortcut.modifiers != previous.modifiers {
            guard hotKeys.register(shortcut, id: id) else {
                notice = tr("That shortcut is already in use.", "Это сочетание уже используется.")
                return
            }
        }
        if id == 1 { historyShortcut = shortcut } else { radialShortcut = shortcut }
        Preferences.defaults.set(try? JSONEncoder().encode(shortcut), forKey: id == 1 ? "historyShortcut" : "radialShortcut")
        recording = nil
        notice = ""
    }

    func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            notice = ""
        } catch {
            notice = tr("Could not change the login item.", "Не удалось изменить объект входа.")
        }
        loginStatus = SMAppService.mainApp.status
    }
}
