import AppKit
import ImageIO
import SwiftUI

private let cream = Color(red: 244/255, green: 235/255, blue: 221/255)
private let muted = Color(red: 181/255, green: 163/255, blue: 168/255)
private let wine = Color(red: 40/255, green: 21/255, blue: 28/255)
private let burgundy = Color(red: 120/255, green: 45/255, blue: 67/255)
private let active = Color(red: 150/255, green: 60/255, blue: 85/255)

private struct Blur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct Shell<S: Shape>: View {
    var shape: S
    var round = false

    var body: some View {
        shape.fill(.clear)
            .background {
                if #available(macOS 26, *) {
                    shape.fill(wine.opacity(round ? 0.53 : 0.72))
                        .glassEffect(.regular.tint(wine.opacity(0.55)), in: shape)
                } else {
                    Blur().overlay(wine.opacity(round ? 0.56 : 0.76)).clipShape(shape)
                }
            }
            .overlay {
                shape.fill(LinearGradient(colors: [cream.opacity(0.07), .clear, burgundy.opacity(0.18)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay {
                shape.fineStroke(
                    LinearGradient(colors: [cream.opacity(0.34), cream.opacity(0.08), cream.opacity(0.20)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
            }
            .shadow(color: .black.opacity(0.44), radius: 11, x: 0, y: 7)
            .allowsHitTesting(false)
    }
}

private extension Shape {
    func fineStroke(_ gradient: LinearGradient) -> some View {
        stroke(gradient, lineWidth: 0.8).padding(0.5)
    }
}

struct ClipRoot: View {
    @ObservedObject var controller: ClipController
    @ObservedObject var history: History
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch controller.surface {
            case .history: HistoryView(controller: controller, history: history)
            case .radial: RadialView(controller: controller)
            case .settings: SettingsView(controller: controller, history: history)
            case .editor: editor
            case .confirm: confirmation
            case .feedback: feedback
            }
        }
        .padding(16)
        .foregroundStyle(cream)
        .tint(active)
        .preferredColorScheme(.dark)
        .opacity(controller.shown ? 1 : 0)
        .scaleEffect(controller.shown || reduceMotion ? 1 : (controller.surface == .radial ? 0.86 : 0.97))
        .allowsHitTesting(controller.shown)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: controller.shown)
        .onReceive(history.$entries) { _ in
            if controller.shown, controller.surface == .history {
                DispatchQueue.main.async { controller.resize() }
            }
        }
    }

    private var feedback: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(controller.feedback, systemImage: "info.circle")
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            if controller.accessibilityFeedback {
                Button(tr("Open System Settings", "Открыть Системные настройки")) {
                    controller.openAccessibilitySettings()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background { Shell(shape: RoundedRectangle(cornerRadius: 23)) }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(tr("Edit item", "Редактирование")).font(.title2.bold())
            TextEditor(text: $controller.draft)
                .font(.system(size: 13, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Spacer()
                Button(tr("Cancel", "Отмена")) { controller.hide() }
                Button(tr("Save", "Сохранить")) { controller.saveEdit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.draft.isEmpty || controller.draft.utf8.count > 1024 * 1024)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Shell(shape: RoundedRectangle(cornerRadius: 23)) }
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "trash").font(.title2)
            Text(controller.confirmationTitle).font(.headline)
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button(tr("Cancel", "Отмена")) { controller.cancelConfirmation() }
                Button(tr("Delete", "Удалить"), role: .destructive) { controller.confirmDeletion() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Shell(shape: RoundedRectangle(cornerRadius: 23)) }
    }
}

private struct HistoryView: View {
    @ObservedObject var controller: ClipController
    @ObservedObject var history: History
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 12) {
            header
            search
            filters
            list
            footer
        }
        .padding(15)
        .background { Shell(shape: RoundedRectangle(cornerRadius: 23)) }
        .onChange(of: controller.focusSearch) { searching = true }
        .onChange(of: controller.query) { resetSelection() }
        .onChange(of: controller.kind) { resetSelection() }
        .onChange(of: controller.pinnedOnly) { resetSelection() }
    }

    private var header: some View {
        HStack(spacing: 3) {
            Text("Clip").font(.system(size: 32, weight: .semibold)).tracking(-1.7)
            Circle().fill(active).frame(width: 6, height: 6).padding(.top, 16)
                .accessibilityHidden(true)
            HStack(spacing: 3) {
                ForEach(0..<4) { index in
                    Rectangle().fill(cream.opacity(0.08 + Double(index) * 0.018)).frame(width: 0.7, height: 18)
                }
            }
            .padding(.leading, 9)
            .accessibilityHidden(true)
            Spacer()
            icon(controller.pinnedOnly ? "pin.fill" : "pin", tr("Pinned only", "Только закреплённые")) {
                controller.pinnedOnly.toggle()
            }
            .foregroundStyle(controller.pinnedOnly ? cream : muted)
            icon("gearshape", tr("Settings", "Настройки")) { controller.show(.settings) }
        }
        .frame(height: 40)
    }

    private var search: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(muted)
            TextField(tr("Search clipboard…", "Поиск в буфере…"), text: $controller.query)
                .textFieldStyle(.plain)
                .focused($searching)
                .accessibilityLabel(tr("Search clipboard", "Поиск в буфере"))
            if controller.query.isEmpty {
                Text("⌘ F").font(.system(size: 11, design: .monospaced)).foregroundStyle(muted)
            } else {
                icon("xmark.circle.fill", tr("Clear search", "Очистить поиск")) { controller.query = "" }
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 12)
        .frame(height: 37)
        .background(cream.opacity(0.06), in: RoundedRectangle(cornerRadius: 13))
        .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(cream.opacity(0.09), lineWidth: 0.7) }
    }

    private var filters: some View {
        HStack(spacing: 2) {
            filter(nil, tr("All", "Всё"))
            ForEach(Kind.allCases, id: \.self) { kind in filter(kind, kind.title) }
        }
        .frame(height: 28)
    }

    private func filter(_ kind: Kind?, _ title: String) -> some View {
        Button {
            controller.kind = kind
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: controller.kind == kind ? .medium : .regular))
                .foregroundStyle(controller.kind == kind ? cream : muted)
                .frame(maxWidth: .infinity)
                .frame(height: 27)
                .background(controller.kind == kind ? burgundy.opacity(0.74) : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(controller.kind == kind ? .isSelected : [])
    }

    private var list: some View {
        let entries = controller.filtered
        let selected = controller.selection.flatMap { id in entries.first { $0.id == id } } ?? entries.first
        return Group {
            if entries.isEmpty {
                Text(history.paused ? tr("Capture is paused", "Запись приостановлена")
                     : history.entries.isEmpty ? tr("Copy something to start", "Скопируйте что-нибудь, чтобы начать")
                     : tr("No matching items", "Нет подходящих записей"))
                    .font(.system(size: 13))
                    .foregroundStyle(muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                                HistoryRow(controller: controller, entry: entry, index: index,
                                           imageURL: history.imageURL(for: entry), alternatives: history.previewAlternatives(for: entry), selected: selected?.id == entry.id)
                                    .id(entry.id)
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    .onChange(of: controller.selection) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if history.storageError || history.captureWarning != nil || !controller.notice.isEmpty {
                let message = history.storageError ? tr("Could not save local history", "Не удалось сохранить историю")
                    : history.captureWarning ?? controller.notice
                Label(message, systemImage: "exclamationmark.circle").lineLimit(1).help(message)
            } else {
                hint("↑↓", tr("Navigate", "Навигация"))
                hint("↵", tr("Insert", "Вставить"))
                Spacer()
                hint("esc", tr("Close", "Закрыть"))
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(muted)
        .frame(height: 18)
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) { keycap(key); Text(label) }
    }

    private func resetSelection() {
        controller.selection = controller.filtered.first?.id
        controller.resize()
    }
}

private struct HistoryRow: View {
    @ObservedObject var controller: ClipController
    var entry: ClipEntry
    var index: Int
    var imageURL: URL
    var alternatives: URL?
    var selected: Bool
    @State private var hovering = false
    @State private var dragThumbnail: NSImage?

    private func relativeTime(at date: Date) -> String {
        if date.timeIntervalSince(entry.date) < 60 { return tr("Just now", "Только что") }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: tr("en", "ru"))
        formatter.unitsStyle = .short
        return formatter.localizedString(for: entry.date, relativeTo: date)
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                controller.paste(entry)
            } label: {
                HStack(spacing: 11) {
                    if entry.kind == .photo {
                        Thumbnail(url: imageURL, alternatives: alternatives, didLoad: { dragThumbnail = $0 })
                            .frame(width: 51, height: 38)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                    } else {
                        Image(systemName: entry.kind.symbol)
                            .font(.system(size: 17, weight: .regular))
                            .frame(width: 39, height: 39)
                            .background(cream.opacity(0.065), in: Circle())
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.title)
                            .font(.system(size: 13, design: entry.kind == .code ? .monospaced : .default))
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            if entry.pinned { Image(systemName: "pin.fill").font(.system(size: 8)) }
                            TimelineView(.periodic(from: .now, by: 60)) { context in
                                Text(relativeTime(at: context.date))
                            }
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(muted)
                    }
                    Spacer(minLength: 0)
                    if hovering {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(muted)
                            .accessibilityHidden(true)
                    } else if index < 9 {
                        keycap("⌘\(index + 1)")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .overlay { DragSurface(controller: controller, entry: entry, thumbnail: dragThumbnail).accessibilityHidden(true) }
            if hovering {
                icon(entry.pinned ? "pin.slash" : "pin", tr("Toggle pin", "Закрепить или открепить"), size: 23) {
                    controller.history.pin(entry.id)
                }
                if entry.kind != .photo && entry.kind != .files {
                    icon("square.and.pencil", tr("Edit", "Редактировать"), size: 23) { controller.beginEditing(entry) }
                }
                icon("trash", tr("Delete", "Удалить"), size: 23) { controller.delete(entry) }
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 57)
        .background {
            RoundedRectangle(cornerRadius: 13)
                .fill(selected ? burgundy.opacity(0.27) : cream.opacity(hovering ? 0.05 : 0.025))
                .overlay {
                    RoundedRectangle(cornerRadius: 13)
                        .strokeBorder(selected ? active.opacity(0.86) : cream.opacity(0.075), lineWidth: 0.8)
                }
        }
        .onHover { hovering = $0 }
        .contextMenu {
            Button(tr("Insert", "Вставить")) { controller.paste(entry) }
            Button(entry.pinned ? tr("Unpin", "Открепить") : tr("Pin", "Закрепить")) { controller.history.pin(entry.id) }
            if entry.kind != .photo && entry.kind != .files {
                Button(tr("Edit", "Редактировать")) { controller.beginEditing(entry) }
            }
            Button(tr("Delete", "Удалить"), role: .destructive) { controller.delete(entry) }
        }
    }
}

private actor ThumbnailLoader {
    static let shared = ThumbnailLoader()

    func load(_ url: URL, alternatives: URL?) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return ClipboardImage.thumbnail(at: url, alternatives: alternatives)
    }
}

private struct Thumbnail: View {
    var url: URL
    var alternatives: URL?
    var didLoad: ((NSImage?) -> Void)? = nil
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(cream.opacity(0.07))
        .accessibilityHidden(true)
        .task(id: url) {
            image = nil
            didLoad?(nil)
            let thumbnail = await ThumbnailLoader.shared.load(url, alternatives: alternatives)
            guard !Task.isCancelled else { return }
            if let thumbnail { image = NSImage(cgImage: thumbnail, size: .zero) }
            didLoad?(image)
            ClipboardImage.log.debug("thumbnail_completed success=\(thumbnail != nil)")
        }
    }
}

private struct WheelSector: Shape {
    var quarter: Int

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let start = Angle.degrees(Double(quarter) * 90 - 135)
        let end = Angle.degrees(start.degrees + 90)
        var path = Path()
        path.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: 33, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }
}

private struct RadialView: View {
    @ObservedObject var controller: ClipController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: Int?
    @State private var dragThumbnail: NSImage?
    @State private var hoveringPreview = false
    private let wheelSize: CGFloat = 194

    var body: some View {
        let entry = controller.selected
        VStack(spacing: 11) {
            ZStack {
                Shell(shape: Circle(), round: true)
                sector(0, "clipboard", tr("Insert", "Вставить"), entry != nil) {
                    if let entry { controller.paste(entry) }
                }
                let editable = entry.map { $0.kind != .photo && $0.kind != .files } ?? false
                sector(1, "square.and.pencil", tr("Edit", "Редактировать"), editable) {
                    if let entry { controller.beginEditing(entry) }
                }
                sector(2, "trash", tr("Delete", "Удалить"), entry != nil) {
                    if let entry { controller.delete(entry) }
                }
                sector(3, entry?.pinned == true ? "pin.slash" : "pin",
                       entry?.pinned == true ? tr("Unpin", "Открепить") : tr("Pin", "Закрепить"), entry != nil) {
                    if let entry { controller.history.pin(entry.id) }
                }
                Button { controller.show(.history) } label: {
                    Image(systemName: "list.bullet.clipboard")
                        .font(.system(size: 22, weight: .medium))
                        .frame(width: 62, height: 62)
                        .background(burgundy.opacity(0.62), in: Circle())
                        .overlay { Circle().strokeBorder(active.opacity(0.9), lineWidth: 0.8) }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tr("Open history", "Открыть историю"))
                .help(tr("Open history", "Открыть историю"))
            }
            .frame(width: wheelSize, height: wheelSize)
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    let x = point.x - wheelSize / 2
                    let y = point.y - wheelSize / 2
                    let distance = hypot(x, y)
                    if distance >= 33 && distance <= wheelSize / 2 {
                        let angle = atan2(x, -y)
                        hovered = (Int((angle / (.pi / 2)).rounded()) + 4) % 4
                    } else {
                        hovered = nil
                    }
                case .ended:
                    hovered = nil
                }
            }

            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    Group {
                        if let entry, entry.kind == .photo {
                            Thumbnail(url: controller.history.imageURL(for: entry),
                                      alternatives: controller.history.previewAlternatives(for: entry),
                                      didLoad: { dragThumbnail = $0 })
                        } else {
                            Image(systemName: entry?.kind.symbol ?? "clipboard")
                                .font(.system(size: 14))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(cream.opacity(0.06))
                        }
                    }
                    .frame(width: 31, height: 29)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    Text(entry?.title ?? tr("Clipboard history is empty", "История буфера пуста"))
                        .font(.system(size: 12))
                        .foregroundStyle(entry == nil ? muted : cream)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                    Spacer(minLength: 2)
                    if hoveringPreview && entry != nil {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(muted)
                            .accessibilityHidden(true)
                    }
                }
                .frame(height: 39)
                .contentShape(Rectangle())
                .onHover { hoveringPreview = $0 }
                .overlay {
                    if let entry {
                        DragSurface(controller: controller, entry: entry,
                                    thumbnail: entry.kind == .photo ? dragThumbnail : nil, onClick: false)
                            .accessibilityHidden(true)
                    }
                }
                Button {
                    if let entry { controller.paste(entry) }
                } label: {
                    Image(systemName: "return")
                        .font(.system(size: 12))
                        .frame(width: 32, height: 27)
                        .background(burgundy.opacity(0.72), in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(entry == nil)
                .accessibilityLabel(tr("Insert", "Вставить"))
            }
            .padding(.horizontal, 10)
            .frame(width: 299, height: 39)
            .background { Shell(shape: Capsule(), round: true) }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: entry?.id)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sector(_ index: Int, _ symbol: String, _ label: String, _ enabled: Bool,
                        action: @escaping () -> Void) -> some View {
        let shape = WheelSector(quarter: index)
        let angle = Double(index) * .pi / 2
        return Button(action: action) {
            shape.fill(hovered == index && enabled ? burgundy.opacity(0.68) : .clear)
                .overlay { shape.stroke(cream.opacity(0.13), lineWidth: 0.5) }
                .overlay {
                    Image(systemName: symbol)
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(enabled ? cream : muted.opacity(0.45))
                        .offset(x: sin(angle) * 65, y: -cos(angle) * 65)
                        .allowsHitTesting(false)
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: hovered)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct SettingsView: View {
    @ObservedObject var controller: ClipController
    @ObservedObject var history: History
    @AppStorage("excluded") private var exclusions = ""
    @State private var limitText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(tr("Settings", "Настройки")).font(.title2.bold())
                Spacer()
                icon("xmark", tr("Close", "Закрыть")) { controller.hide() }
            }
            Toggle(tr("Launch at login", "Запускать при входе"), isOn: Binding(
                get: { controller.loginStatus == .enabled || controller.loginStatus == .requiresApproval },
                set: { controller.setLogin($0) }
            ))
            if controller.loginStatus == .requiresApproval {
                Button(tr("Approve in System Settings", "Подтвердить в Системных настройках")) {
                    controller.openLoginSettings()
                }
            }
            Toggle(tr("Pause capture", "Приостановить запись"), isOn: $history.paused)
            Divider()
            shortcut(tr("History", "История"), id: 1, value: controller.historyShortcut.label)
            shortcut(tr("Circular menu", "Круговое меню"), id: 2, value: controller.radialShortcut.label)
            HStack {
                Text(tr("History limit", "Размер истории"))
                Spacer()
                TextField("100", text: $limitText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 54)
                    .onSubmit(applyLimit)
                Button(tr("Apply", "Применить"), action: applyLimit)
                    .disabled(Int(limitText).map { !(1...1000).contains($0) || $0 == history.limit } ?? true)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(tr("Excluded apps", "Исключённые приложения"))
                TextField(tr("Bundle IDs separated by commas", "Bundle ID через запятую"), text: $exclusions)
                    .textFieldStyle(.roundedBorder)
            }
            Picker(tr("Language", "Язык"), selection: $controller.language) {
                Text(tr("System", "Системный")).tag("system")
                Text("English").tag("en")
                Text("Русский").tag("ru")
            }
            .onChange(of: controller.language) { _, language in Preferences.defaults.set(language, forKey: "language") }

            Divider()
            HStack {
                Button(tr("Enable automatic paste", "Разрешить автовставку")) { controller.requestAccessibility() }
                Spacer()
                Button(tr("Clear history", "Очистить историю"), role: .destructive) { controller.clear() }
            }
            if history.storageError || !controller.notice.isEmpty {
                Text(history.storageError ? tr("Could not update local history", "Не удалось обновить историю")
                     : controller.notice)
                    .font(.system(size: 11)).foregroundStyle(muted)
            }
            Spacer(minLength: 0)
            HStack {
                Text("Clip. \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.4")")
                Spacer()
                if let address = Bundle.main.object(forInfoDictionaryKey: "ClipRepository") as? String,
                   let url = URL(string: address) {
                    Link("GitHub", destination: url)
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(muted)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Shell(shape: RoundedRectangle(cornerRadius: 23)) }
        .onAppear { limitText = String(history.limit) }
    }

    private func applyLimit() {
        if let value = Int(limitText), (1...1000).contains(value) {
            history.setLimit(value)
            limitText = String(history.limit)
        }
    }

    private func shortcut(_ title: String, id: UInt32, value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button(controller.recording == id ? tr("Press keys…", "Нажмите клавиши…") : value) {
                controller.recording = controller.recording == id ? nil : id
                controller.notice = ""
            }
            .accessibilityLabel(title + " " + value)
        }
    }
}

private func keycap(_ key: String) -> some View {
    Text(key)
        .font(.system(size: 10, design: .monospaced))
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .foregroundStyle(muted)
        .background(cream.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
}

private func icon(_ symbol: String, _ label: String, size: CGFloat = 30,
                  action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: symbol)
            .font(.system(size: size > 25 ? 16 : 12))
            .frame(width: size, height: size)
            .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
    .help(label)
}
