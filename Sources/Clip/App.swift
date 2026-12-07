import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OSLog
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

enum Surface { case history, radial, settings, editor, confirm, feedback }

enum ClipDiagnostics {
    private static let logger = Logger(subsystem: "io.github.maksim231203.clip", category: "interaction")

    // Callers supply only fixed reason codes, numeric IDs and panel geometry.
    static func event(_ name: String, _ detail: String = "") {
        logger.notice("\(name, privacy: .public) \(detail, privacy: .public)")
    }
}

/// A paste target captured before the nonactivating panel takes keyboard focus.
@MainActor
private struct PasteDestination {
    let application: NSRunningApplication
    let element: AXUIElement
    let window: AXUIElement
    private let appElement: AXUIElement
    enum FocusState { case waiting, verified, changed }

    init?() {
        guard let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            ClipDiagnostics.event("TARGET_NOT_FOUND", "reason=no_previous_application")
            return nil
        }
        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.06)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.06)
        guard let element = Self.elementAttribute(appElement, kAXFocusedUIElementAttribute)
                ?? Self.elementAttribute(system, kAXFocusedUIElementAttribute) else {
            ClipDiagnostics.event("TARGET_NOT_FOUND", "reason=no_focused_element")
            return nil
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == application.processIdentifier,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            ClipDiagnostics.event("TARGET_NOT_FOUND", "reason=application_changed")
            return nil
        }
        guard Self.isEditable(element) else {
            ClipDiagnostics.event("TARGET_NOT_FOUND", "reason=field_not_editable")
            return nil
        }
        let windowFromApp = Self.elementAttribute(appElement, kAXFocusedWindowAttribute)
        let windowFromField = Self.windowOf(element)
        guard let window = windowFromApp ?? windowFromField else {
            ClipDiagnostics.event("TARGET_NOT_FOUND", "reason=no_window")
            return nil
        }
        if let windowFromField, !CFEqual(window, windowFromField) {
            ClipDiagnostics.event("TARGET_NOT_FOUND", "reason=window_mismatch")
            return nil
        }
        self.application = application
        self.element = element
        self.window = window
        self.appElement = appElement
    }

    var pid: pid_t { application.processIdentifier }

    func restoreIfNeeded() -> Bool {
        guard !application.isTerminated else { return false }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if front == pid { return true }
        guard front == nil || front == ProcessInfo.processInfo.processIdentifier else { return false }
        application.activate()
        return true
    }

    func focusState() -> FocusState {
        guard !application.isTerminated else { return .changed }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard front == pid else {
            return front == nil || front == ProcessInfo.processInfo.processIdentifier ? .waiting : .changed
        }
        let focusedWindow = Self.elementAttribute(appElement, kAXFocusedWindowAttribute)
        if let focusedWindow, !CFEqual(window, focusedWindow) { return .changed }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.06)
        guard let focused = Self.elementAttribute(appElement, kAXFocusedUIElementAttribute)
                ?? Self.elementAttribute(system, kAXFocusedUIElementAttribute) else {
            if focusedWindow != nil {
                AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            return .waiting
        }
        guard CFEqual(focused, element) else { return .waiting }
        if let elementWindow = Self.windowOf(focused) {
            guard CFEqual(window, elementWindow) else { return .changed }
        } else if focusedWindow == nil {
            return .waiting
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid ? .verified : .changed
    }

    private static func windowOf(_ element: AXUIElement) -> AXUIElement? {
        if let window = elementAttribute(element, kAXWindowAttribute) { return window }
        guard let top = elementAttribute(element, kAXTopLevelUIElementAttribute),
              attribute(top, kAXRoleAttribute) as? String == kAXWindowRole else { return nil }
        return top
    }

    private static func isEditable(_ element: AXUIElement) -> Bool {
        let role = attribute(element, kAXRoleAttribute) as? String
        let subrole = attribute(element, kAXSubroleAttribute) as? String
        guard subrole != kAXSecureTextFieldSubrole, role != kAXSecureTextFieldSubrole else { return false }
        if let editable = attribute(element, kAXIsEditableAttribute) as? Bool { return editable }
        if isSettable(element, kAXSelectedTextAttribute) { return true }
        return (role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole)
            && isSettable(element, kAXValueAttribute)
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
    @Published var radialShortcut = Shortcut.loadRadial()
    @Published private(set) var accessibilityFeedback = false
    @Published private(set) var feedback = ""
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
    private let dragExports = DragExports()
    private var dragInProgress = false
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
        dragExports.cleanExpired()
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.dragExports.cleanExpired() }
        }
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
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        ClipDiagnostics.event("STARTUP", "version=\(version) axTrusted=\(AXIsProcessTrusted())")
    }

    @objc private func statusClicked() {
        let event = NSApp.currentEvent
        if (event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true),
           let button = statusItem.button {
            ClipDiagnostics.event("STATUS_MENU_OPEN")
            statusMenuDestination = shown && surface != .feedback ? pasteDestination : captureDestination()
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
            menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: button.bounds.minY), in: button)
            statusMenuDestination = nil
        } else {
            toggle(.history)
        }
    }

    @objc private func menuHistory() { showAfterMenu(.history) }
    @objc private func menuRadial() {
        ClipDiagnostics.event("RADIAL_MENU_SELECTED")
        showAfterMenu(.radial)
    }

    private func showAfterMenu(_ mode: Surface) {
        let destination = statusMenuDestination
        // AppKit still owns menu tracking while the action is dispatched.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let wasShown = self.shown && self.surface != .feedback
            self.show(mode, captureDestination: false)
            if !wasShown { self.pasteDestination = destination }
        }
    }
    @objc private func menuSettings() { show(.settings) }
    @objc private func menuPause() { history.paused.toggle() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    func toggle(_ mode: Surface) {
        guard !dragInProgress else { return }
        if mode == .radial { ClipDiagnostics.event("RADIAL_TOGGLE", "alreadyShown=\(shown && surface == .radial)") }
        if shown && surface == mode { hide() } else { show(mode) }
    }

    func show(_ mode: Surface, preserveSelection: Bool = false, captureDestination: Bool = true) {
        if mode == .radial { ClipDiagnostics.event("RADIAL_SHOW") }
        if (!shown || surface == .feedback), captureDestination, mode == .history || mode == .radial {
            pasteDestination = self.captureDestination()
        }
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
        if mode != .feedback { panel.makeKey() }
        if mode == .radial {
            let frame = panel.frame
            ClipDiagnostics.event("RADIAL_OPENED", "visible=\(panel.isVisible) key=\(panel.isKeyWindow) x=\(Int(frame.minX)) y=\(Int(frame.minY)) width=\(Int(frame.width)) height=\(Int(frame.height))")
        }
    }

    func resize() {
        let size: NSSize
        switch surface {
        case .radial: size = NSSize(width: 336, height: 276)
        case .history: size = NSSize(width: 432, height: CGFloat(224 + min(max(filtered.count, 1), 4) * 62))
        case .editor: size = NSSize(width: 432, height: 300)
        case .settings: size = NSSize(width: 462, height: 548)
        case .confirm: size = NSSize(width: 412, height: 206)
        case .feedback: size = NSSize(width: 432, height: accessibilityFeedback ? 150 : 103)
        }
        let margin: CGFloat = 4
        let x = min(max(anchor.x - size.width / 2, visibleScreen.minX + margin), visibleScreen.maxX - size.width - margin)
        let top = surface == .radial ? anchor.y + size.height / 2 + 25 : anchor.y
        let y = min(max(top - size.height, visibleScreen.minY + margin), visibleScreen.maxY - size.height - margin)
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
    }

    func hide(immediately: Bool = false) {
        guard shown, !dragInProgress else { return }
        if surface == .radial { ClipDiagnostics.event("RADIAL_HIDDEN") }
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
        guard shown, !dragInProgress, event.timestamp >= shownAt else { return }
        // Window-backed events use window coordinates. Windowless events already use screen coordinates.
        let location = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        if panel.frame.contains(location) { return }
        if let statusWindow = statusItem.button?.window, statusWindow.frame.contains(location) { return }
        if surface == .radial { ClipDiagnostics.event("RADIAL_DISMISS", "reason=outside_click") }
        hide()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard shown, !dragInProgress else { return event }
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

    private func captureDestination() -> PasteDestination? {
        guard AXIsProcessTrusted() else {
            ClipDiagnostics.event("ACCESSIBILITY_DENIED", "stage=capture")
            return nil
        }
        let target = PasteDestination()
        if target != nil { ClipDiagnostics.event("TARGET_CAPTURED") }
        return target
    }

    func prepareDrag(_ entry: ClipEntry) -> DragPayload? {
        guard shown, !dragInProgress else { return nil }
        guard let payload = dragExports.prepare(entry, history: history) else {
            notice = tr("This item is unavailable for dragging.", "Эта запись недоступна для перетаскивания.")
            return nil
        }
        visibilityGeneration += 1
        dragInProgress = true
        ClipDiagnostics.event("DRAG_STARTED", "items=\(payload.writers.count)")
        return payload
    }

    func finishDrag(exportedFile: URL?, accepted: Bool) {
        dragExports.finish(exportedFile)
        guard dragInProgress else { return }
        dragInProgress = false
        ClipDiagnostics.event(accepted ? "DRAG_ACCEPTED" : "DRAG_CANCELLED")
        if accepted {
            hide()
        } else if shown {
            shownAt = ProcessInfo.processInfo.systemUptime
            panel.orderFrontRegardless()
            panel.makeKey()
        }
    }

    func paste(_ entry: ClipEntry) {
        guard shown, !dragInProgress else { return }
        ClipDiagnostics.event("PASTE_REQUESTED")
        guard history.write(entry) else {
            showFeedback(tr("Couldn't copy the item.", "Не удалось скопировать запись."))
            return
        }
        let clipboardChange = NSPasteboard.general.changeCount
        let destination = pasteDestination
        hide(immediately: true)
        guard AXIsProcessTrusted() else {
            ClipDiagnostics.event("ACCESSIBILITY_DENIED", "stage=paste")
            copyOnly("accessibility", needsAccessibility: true)
            return
        }
        guard let destination else {
            copyOnly("no_target")
            return
        }
        guard destination.restoreIfNeeded() else {
            ClipDiagnostics.event("FOCUS_RESTORE_FAILED", "reason=application_changed")
            copyOnly("application_changed")
            return
        }
        waitForPasteFocus(destination, clipboardChange: clipboardChange, generation: visibilityGeneration,
                          deadline: ProcessInfo.processInfo.systemUptime + 0.5)
    }

    private func waitForPasteFocus(_ destination: PasteDestination, clipboardChange: Int,
                                   generation: Int, deadline: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            guard let self, self.visibilityGeneration == generation else { return }
            guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
                ClipDiagnostics.event("ACCESSIBILITY_DENIED", "stage=restore")
                self.copyOnly("accessibility", needsAccessibility: true)
                return
            }
            guard NSPasteboard.general.changeCount == clipboardChange else {
                ClipDiagnostics.event("FOCUS_RESTORE_FAILED", "reason=clipboard_changed")
                self.copyOnly("clipboard_changed")
                return
            }
            if ProcessInfo.processInfo.systemUptime < deadline {
                switch destination.focusState() {
                case .verified:
                    if ProcessInfo.processInfo.systemUptime <= deadline,
                       NSPasteboard.general.changeCount == clipboardChange, self.dispatchPaste(to: destination.pid) { return }
                case .waiting:
                    self.waitForPasteFocus(destination, clipboardChange: clipboardChange, generation: generation, deadline: deadline)
                    return
                case .changed:
                    ClipDiagnostics.event("FOCUS_RESTORE_FAILED", "reason=window_or_application_changed")
                    self.copyOnly("window_or_application_changed")
                    return
                }
            }
            ClipDiagnostics.event("FOCUS_RESTORE_FAILED", "reason=timeout_or_dispatch_unavailable")
            self.copyOnly("timeout_or_dispatch_unavailable")
        }
    }

    private func dispatchPaste(to pid: pid_t) -> Bool {
        guard CGPreflightPostEventAccess(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return false }
        ClipDiagnostics.event("FOCUS_RESTORED")
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        ClipDiagnostics.event("PASTE_DISPATCHED")
        return true
    }

    private func copyOnly(_ reason: String, needsAccessibility: Bool = false) {
        ClipDiagnostics.event("COPY_ONLY", "reason=\(reason)")
        if needsAccessibility {
            showFeedback(tr("Copied. Allow Accessibility access to paste automatically.",
                            "Скопировано. Разрешите «Универсальный доступ» для автовставки."),
                         needsAccessibility: true)
        } else if reason == "clipboard_changed" {
            showFeedback(tr("Clipboard changed before Clip could paste.", "Буфер изменился до вставки."))
        } else {
            showFeedback(tr("Copied. Clip couldn't paste into the original field.",
                            "Скопировано. Вставить в исходное поле не удалось."))
        }
    }

    private func showFeedback(_ message: String, needsAccessibility: Bool = false) {
        feedback = message
        accessibilityFeedback = needsAccessibility
        show(.feedback, captureDestination: false)
        let generation = visibilityGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + (needsAccessibility ? 8 : 4)) { [weak self] in
            guard let self, self.visibilityGeneration == generation else { return }
            self.hide()
        }
    }

    func openAccessibilitySettings() {
        hide()
        requestAccessibility()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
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
        ClipDiagnostics.event("HOTKEY_REGISTRATION", "history=\(historyStatus) radial=\(radialStatus)")
        if historyStatus != noErr || radialStatus != noErr {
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
