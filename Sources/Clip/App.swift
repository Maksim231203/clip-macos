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

/// A paste target captured before the nonactivating panel takes keyboard focus.
@MainActor
private struct PasteDestination {
    let application: NSRunningApplication
    let element: AXUIElement
    let window: AXUIElement
    private let appElement: AXUIElement
    private let selectionRange: CFTypeRef?

    init?() {
        guard AXIsProcessTrusted(), let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.15)
        guard let window = Self.elementAttribute(appElement, kAXFocusedWindowAttribute),
              let element = Self.elementAttribute(appElement, kAXFocusedUIElementAttribute),
              Self.isEditable(element) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == application.processIdentifier,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        if let elementWindow = Self.elementAttribute(element, kAXWindowAttribute), !CFEqual(window, elementWindow) { return nil }
        self.application = application
        self.element = element
        self.window = window
        self.appElement = appElement
        selectionRange = Self.attribute(element, kAXSelectedTextRangeAttribute)
    }

    var pid: pid_t { application.processIdentifier }

    func restore() -> Bool {
        guard !application.isTerminated, AXIsProcessTrusted(), isOriginalWindowFocused else { return false }
        let focused = Self.elementAttribute(appElement, kAXFocusedUIElementAttribute)
        // Never replace a different field that is already focused in the original window.
        if let focused, !CFEqual(focused, element) { return false }
        guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
        if front == pid { return true }
        guard front == ProcessInfo.processInfo.processIdentifier else { return false }
        return application.activate()
    }

    func hasVerifiedFocus() -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              isOriginalWindowFocused else { return false }
        if Self.elementAttribute(appElement, kAXFocusedUIElementAttribute) == nil {
            AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        guard let focused = Self.elementAttribute(appElement, kAXFocusedUIElementAttribute),
              CFEqual(focused, element), Self.isEditable(element) else { return false }
        if let selectionRange {
            guard let current = Self.attribute(element, kAXSelectedTextRangeAttribute),
                  CFEqual(current, selectionRange) else { return false }
        }
        return isOriginalWindowFocused && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private var isOriginalWindowFocused: Bool {
        guard let focused = Self.elementAttribute(appElement, kAXFocusedWindowAttribute) else { return false }
        return CFEqual(focused, window)
    }

    private static func isEditable(_ element: AXUIElement) -> Bool {
        let role = attribute(element, kAXRoleAttribute) as? String
        let subrole = attribute(element, kAXSubroleAttribute) as? String
        guard subrole != kAXSecureTextFieldSubrole, role != kAXSecureTextFieldSubrole else { return false }
        if let editable = attribute(element, kAXIsEditableAttribute) as? Bool { return editable }
        guard role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole else { return false }
        return isSettable(element, kAXValueAttribute) || isSettable(element, kAXSelectedTextAttribute)
    }

    private static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}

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
    private var pasteDestination: PasteDestination?
    private var statusMenuDestination: PasteDestination?
    private var anchor = NSPoint.zero
    private var visibleScreen = NSRect.zero
    private var scrollTime: TimeInterval = 0
    private var visibilityGeneration = 0
    private var shownAt: TimeInterval = 0
    private static let mouseDownEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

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
        panel.title = "Clip."
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.hasShadow = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: ClipRoot(controller: self, history: history))

        hotKeys = HotKeys { [weak self] id in self?.toggle(id == 1 ? .history : .radial) }
        registerShortcuts()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.mouseDownEvents.union([.keyDown, .scrollWheel])) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        history.start()
    }

    @objc private func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            statusMenuDestination = shown ? pasteDestination : PasteDestination()
            let menu = NSMenu()
            let actions: [(String, Selector, String)] = [
                (tr("History", "История"), #selector(menuHistory), ""),
                (tr("Open circular menu", "Открыть круговое меню"), #selector(menuRadial), ""),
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
            statusMenuDestination = nil
        } else {
            toggle(.history)
        }
    }

    @objc private func menuHistory() { showAfterMenu(.history) }
    @objc private func menuRadial() { showAfterMenu(.radial) }

    private func showAfterMenu(_ mode: Surface) {
        let destination = statusMenuDestination
        // AppKit still owns menu tracking while the action is dispatched.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let wasShown = self.shown
            self.show(mode, captureDestination: false)
            if !wasShown { self.pasteDestination = destination }
        }
    }
    @objc private func menuSettings() { show(.settings) }
    @objc private func menuPause() { history.paused.toggle() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    func toggle(_ mode: Surface) {
        if shown && surface == mode { hide() } else { show(mode) }
    }

    func show(_ mode: Surface, preserveSelection: Bool = false, captureDestination: Bool = true) {
        if !shown, captureDestination { pasteDestination = PasteDestination() }
        if !shown || (!preserveSelection && (mode == .radial || mode == .history)) {
            let pointer = NSEvent.mouseLocation
            visibleScreen = (NSScreen.screens.first { $0.frame.contains(pointer) } ?? panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            anchor = mode == .radial ? pointer
                : NSPoint(x: visibleScreen.midX, y: visibleScreen.maxY - min(130, visibleScreen.height * 0.18))
        }
        if !preserveSelection && (mode == .history || mode == .radial) {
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
            shownAt = ProcessInfo.processInfo.systemUptime
            shown = true
            installOutsideMonitor()
        }
        panel.orderFrontRegardless()
        panel.makeKey()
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
        pasteDestination = nil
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
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.mouseDownEvents) { [weak self] event in
            MainActor.assumeIsolated { self?.dismissIfOutside(event) }
        }
    }

    private func dismissIfOutside(_ event: NSEvent) {
        guard shown, event.timestamp >= shownAt else { return }
        // Window-backed events use window coordinates. Windowless events already use screen coordinates.
        let location = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        if panel.frame.contains(location) { return }
        if let statusWindow = statusItem.button?.window, statusWindow.frame.contains(location) { return }
        hide()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard shown else { return event }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            dismissIfOutside(event)
            return event
        default:
            break
        }
        guard event.window === panel || (event.window == nil && panel.isKeyWindow) else { return event }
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
        guard shown else { return }
        guard history.write(entry) else {
            notice = tr("Could not copy this item.", "Не удалось скопировать запись.")
            return
        }
        let clipboardChange = NSPasteboard.general.changeCount
        let destination = pasteDestination
        hide(immediately: destination != nil)
        guard let destination, destination.restore() else { return }
        let generation = visibilityGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self] in
            guard self?.visibilityGeneration == generation, destination.hasVerifiedFocus(),
                  NSPasteboard.general.changeCount == clipboardChange,
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.postToPid(destination.pid)
            up.postToPid(destination.pid)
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
                self?.cancelConfirmation()
            }
        } else {
            history.remove(entry.id)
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
        show(confirmationReturn, preserveSelection: true)
    }

    private func registerShortcuts() {
        let historyStatus = hotKeys.register(historyShortcut, id: 1)
        let radialStatus = hotKeys.register(radialShortcut, id: 2)
        if radialStatus != noErr, radialShortcut == .radial,
           hotKeys.register(.radialAlternate, id: 2) == noErr {
            radialShortcut = .radialAlternate
            notice = tr("⇧⌥V is unavailable (\(radialStatus)). Use ⇧⌃⌥V or the menu bar.",
                        "⇧⌥V недоступно (\(radialStatus)). Используйте ⇧⌃⌥V или строку меню.")
        } else if historyStatus != noErr || radialStatus != noErr {
            notice = tr("Shortcut registration failed (history: \(historyStatus), circular: \(radialStatus)). Choose another in Settings.",
                        "Ошибка регистрации сочетаний (история: \(historyStatus), круговое меню: \(radialStatus)). Измените их в настройках.")
        }
    }

    private func changeShortcut(_ shortcut: Shortcut, id: UInt32) {
        let status = hotKeys.register(shortcut, id: id)
        guard status == noErr else {
            notice = status == eventHotKeyExistsErr
                ? tr("That shortcut is already in use.", "Это сочетание уже используется.")
                : tr("macOS rejected this shortcut (\(status)).", "macOS отклонила сочетание (\(status)).")
            return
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
