import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Exif's window in the Studio Matte style: a 40 pt top bar on `window`, a 1 pt hairline, and the
/// content page (`page`) holding either the empty drop zone or the file table with status bar.
struct ContentView: View {
    @ObservedObject var model = AppModel.shared
    #if DEBUG
    @Environment(\.openSettings) private var openSettings
    #endif
    @State private var fullScreen = false

    private static let statusBarHeight: CGFloat = 30

    var body: some View {
        VStack(spacing: 0) {
            TopBar(model: model, fullScreen: fullScreen)
            Hairline()
            ZStack {
                if model.hasFiles {
                    FileTable(table: model.table)
                } else {
                    EmptyState(model: model)
                }
                if model.dragActive && model.hasFiles {
                    let dropShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                    dropShape
                        .strokeBorder(Color.white.opacity(0.30), lineWidth: 1.5)
                        .background(dropShape.fill(Color.white.opacity(0.03)))
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.page)
            .onDrop(of: [.fileURL], isTargeted: $model.dragActive) { providers in
                Intake.load(providers) { model.add($0) }
                return true
            }
            if model.hasFiles {
                Hairline()
                StatusBar(model: model, height: Self.statusBarHeight)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Color.window)
        .background(WindowHook(onWindow: { WindowChrome.configure($0) }, onFullScreen: { fs in
            withAnimation(Motion.anim(Motion.standard)) { fullScreen = fs }
        }))
        .preferredColorScheme(.dark)
        .tint(.white)
        .focusEffectDisabled()
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                Text(toast)
                    .font(.system(size: TypeScale.body, weight: .medium))
                    .foregroundStyle(Color.strong)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .raised(Capsule(), strong: true)
                    .padding(.bottom, (model.hasFiles ? Self.statusBarHeight : 0) + 14)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(Motion.anim(Motion.standard), value: model.toast)
        #if DEBUG
        .task {
            // Development aid: EXIF_SNAPSHOT_SETTINGS=1 opens the settings window 1.5 s after launch.
            guard ProcessInfo.processInfo.environment["EXIF_SNAPSHOT_SETTINGS"] != nil else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            openSettings()
        }
        #endif
        .frame(minWidth: 560, minHeight: 360)
        .onAppear {
            LaunchTrace.mark("window content appeared")
            DispatchQueue.main.async { LaunchTrace.mark("first frame done") }
        }
    }
}

// MARK: Top bar

/// The 40 pt bar in place of the title bar (§4): file/folder intake on the left after the traffic
/// lights, Undo/Panic on the right, and the empty middle drags the window.
struct TopBar: View {
    @ObservedObject var model: AppModel
    let fullScreen: Bool

    var body: some View {
        HStack(spacing: 4) {
            IconButton(symbol: "plus", size: 32, symbolSize: 15, weight: .medium, label: t("intake.chooseFiles")) {
                Intake.chooseFiles()
            }
            IconButton(symbol: "folder.badge.plus", size: 32, symbolSize: 15, weight: .medium, label: t("intake.chooseFolder")) {
                Intake.chooseFolder()
            }
            DragArea().frame(maxWidth: .infinity, maxHeight: .infinity)
            UndoPanicButton(model: model)
        }
        .padding(.leading, fullScreen ? WindowChrome.fullScreenInset : WindowChrome.lightsWidth)
        .padding(.trailing, 10)
        .frame(height: WindowChrome.barHeight)
        .background(DragArea())
    }
}

@MainActor
enum Intake {
    static func chooseFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.allowedContentTypes = FileTypes.supported.compactMap { UTType(filenameExtension: String($0.dropFirst())) }
        guard p.runModal() == .OK else { return }
        AppModel.shared.add(p.urls)
    }

    static func chooseFolder() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = true
        p.canChooseFiles = false
        guard p.runModal() == .OK else { return }
        AppModel.shared.add(p.urls)
    }

    static func load(_ providers: [NSItemProvider], _ done: @escaping @MainActor ([URL]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [(Int, URL)] = []
        for (i, p) in providers.enumerated() {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { lock.lock(); urls.append((i, url)); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let sorted = urls.sorted { $0.0 < $1.0 }.map(\.1)
            MainActor.assumeIsolated { done(sorted) }
        }
    }
}

/// One place, two buttons, aligned to the 40 pt bar: PANIC (solid muted red pill, dark red text) while cleaning,
/// which stops and undoes the run; a round 32 pt undo icon button once done (same as ⌘Z).
struct UndoPanicButton: View {
    @ObservedObject var model: AppModel
    @State private var hover = false
    /// PANIC's text: a dull dark red on the solid `danger` fill.
    private static let panicInk = Color(hex: 0x4A1E1B)

    var body: some View {
        let panic = model.isBusy
        let shown = panic || model.canUndo || model.restoring
        let enabled = !model.stopping && !model.restoring

        Button { panic ? model.panic() : model.undo() } label: {
            ZStack {
                if panic {
                    if model.stopping {
                        Spinner(size: 11, color: Self.panicInk)
                    } else {
                        Text("PANIC")
                            .font(.system(size: TypeScale.small, weight: .heavy))
                            .kerning(1.0)
                            .foregroundStyle(Self.panicInk)
                    }
                } else if model.restoring {
                    Spinner(size: 12, color: .soft)
                } else {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(hover ? Color.strong : Color.soft)
                }
            }
            .frame(width: panic ? 72 : 32, height: panic ? 28 : 32)
            .background {
                if panic {
                    Capsule()
                        .fill(hover ? Color(hex: 0xD47A73) : Color.danger)
                } else {
                    Circle().fill(Color.white.opacity(hover && enabled ? 0.10 : 0))
                }
            }
            .contentShape(Capsule())
            .opacity(enabled ? 1 : 0.55)
            .scaleEffect(shown ? 1 : 0.8)
            .opacity(shown ? 1 : 0)
        }
        .buttonStyle(.plain)
        .disabled(!enabled || !shown)
        .allowsHitTesting(shown)
        .help(panic ? t("panic.help") : t("undo.help"))
        .accessibilityLabel(panic ? "Panic" : "Undo")
        .onHover { h in withAnimation(Motion.hover) { hover = h } }
        .frame(width: 72, alignment: .trailing)
        .animation(Motion.anim(Motion.standard), value: panic)
        .animation(Motion.anim(Motion.standard), value: shown)
    }
}

// MARK: Empty state

/// Recessed drop well (Studio Matte §10): 3 % white fill, 1 pt `line` edge, radius 10,
/// no dashed line, left-aligned copy and neutral controls.
struct EmptyState: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings = AppSettings.shared

    var body: some View {
        let well = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(model.dragActive ? Color.strong : Color.quiet)
            VStack(alignment: .leading, spacing: 5) {
                Text(t("empty.title"))
                    .font(.system(size: TypeScale.title, weight: .semibold))
                    .foregroundStyle(Color.strong)
                Text(model.dragActive ? t("empty.dropActive") : t("empty.subtitle"))
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(Color.soft)
            }
            HStack(spacing: 8) {
                RaisedButton(title: t("intake.chooseFiles")) { Intake.chooseFiles() }
                QuietButton(title: t("intake.chooseFolder")) { Intake.chooseFolder() }
            }
            .padding(.top, 2)
            Text(settings.saveAsCopy ? t("intake.outputCopy") : t("intake.outputOverwrite"))
                .font(.system(size: TypeScale.small))
                .foregroundStyle(Color.quiet)
        }
        .padding(24)
        .frame(maxWidth: 440, alignment: .leading)
        .background(well.fill(Color.white.opacity(model.dragActive ? 0.06 : 0.03)))
        .overlay(well.strokeBorder(model.dragActive ? Color.lineStrong : Color.line, lineWidth: 1))
        .padding(.horizontal, 28)
        .animation(Motion.hover, value: model.dragActive)
    }
}

// MARK: Table

enum Col {
    static let rowHeight: CGFloat = 28
    static let status: CGFloat = 26
    static let type: CGFloat = 68
    static let size: CGFloat = 116
    static let before: CGFloat = 64
    static let after: CGFloat = 96
}

struct FileTable: View {
    @ObservedObject var table: TableStore

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            GeometryReader { geo in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(table.rows) { row in
                            switch row {
                            case .folder(let g, let isExpanded, let isOdd):
                                FolderRowView(group: g, isExpanded: isExpanded, isOdd: isOdd)
                            case .file(let f, let isExpanded, let indent, let isOdd):
                                FileRowView(file: f, isExpanded: isExpanded, indent: indent, isOdd: isOdd)
                            case .metaSummary(let f, let indent):
                                MetadataSummaryRow(file: f, indent: indent)
                            case .metaGroupHeader(_, let g, let isFirst, let indent):
                                MetadataGroupHeaderRow(title: g.title, isFirst: isFirst, indent: indent)
                            case .metaField(_, let field, let isLast, let indent):
                                MetadataFieldRow(field: field, isLast: isLast, indent: indent)
                            }
                        }
                        let estimatedContent = CGFloat(table.rows.count) * Col.rowHeight
                        if estimatedContent < geo.size.height {
                            EmptyStripes(startIndex: table.stripeStartIndex, rowHeight: Col.rowHeight)
                                .frame(maxWidth: .infinity)
                                .frame(height: geo.size.height - estimatedContent)
                        }
                    }
                    .overlayScroller()
                }
                .scrollIndicators(.automatic)
            }
        }
        #if DEBUG
        .task {
            // Development aid: EXIF_SNAPSHOT_EXPAND=<n> opens the n-th file's details once it is done.
            guard let v = ProcessInfo.processInfo.environment["EXIF_SNAPSHOT_EXPAND"], let n = Int(v) else { return }
            while !Task.isCancelled {
                let files = AppModel.shared.allFiles
                if n < files.count, files[n].isDone { AppModel.shared.setExpanded(files[n].id, true); return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        #endif
    }

    /// Header sits directly on `page` (never `.bar`, §9) with a single `Hairline` below.
    private var header: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: Col.status)
            h(t("table.header.name")).frame(maxWidth: .infinity, alignment: .leading)
            h(t("table.header.type")).frame(width: Col.type)
            h(t("table.header.size")).frame(width: Col.size)
            h(t("table.header.before")).frame(width: Col.before)
            h(t("table.header.after")).frame(width: Col.after)
        }
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(Color.page)
    }

    private func h(_ s: String) -> some View {
        Text(s)
            .font(.system(size: TypeScale.small, weight: .medium))
            .foregroundStyle(Color.quiet)
    }
}

/// Continues the faint 2 % alternating stripes below the last row (§9).
struct EmptyStripes: View {
    let startIndex: Int
    let rowHeight: CGFloat

    var body: some View {
        Canvas { ctx, size in
            guard rowHeight > 4 else { return }
            var i = startIndex
            var y: CGFloat = 0
            while y < size.height {
                if i % 2 == 1 {
                    ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: rowHeight)),
                             with: .color(Color.stripe))
                }
                y += rowHeight
                i += 1
            }
        }
        .allowsHitTesting(false)
    }
}

struct FolderRowView: View {
    @ObservedObject var group: FolderGroup
    let isExpanded: Bool
    let isOdd: Bool
    @State private var hover = false

    var body: some View {
        Button { AppModel.shared.toggleFolder(group) } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .animation(Motion.hover, value: isExpanded)
                    .foregroundStyle(Color.quiet)
                    .frame(width: Col.status)
                Image(systemName: "folder")
                    .font(.system(size: TypeScale.body, weight: .medium))
                    .foregroundStyle(Color.soft)
                Text(group.name)
                    .font(.system(size: TypeScale.body, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Color.strong)
                Text(group.scanning ? t("folder.scanning") : t("folder.supportedFiles", ["count": group.files.count]))
                    .font(.system(size: TypeScale.small))
                    .monospacedDigit()
                    .foregroundStyle(Color.quiet)
                Spacer()
                if group.scanning || group.pendingCount > 0 {
                    Spinner(size: 11)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: Col.rowHeight)
            .background(hover ? Color.white.opacity(0.04) : (isOdd ? Color.stripe : Color.page))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(Motion.hover) { hover = h } }
        .help(isExpanded ? t("folder.collapse", ["folder": group.name]) : t("folder.expand", ["folder": group.name]))
    }
}

struct FileRowView: View {
    @ObservedObject var file: FileEntry
    let isExpanded: Bool
    let indent: CGFloat
    let isOdd: Bool
    @State private var hover = false

    var body: some View {
        let selected = isExpanded && file.isExpandable
        let rowFill: Color = selected
            ? Color.selection
            : (hover && file.isExpandable ? Color.white.opacity(0.04) : (isOdd ? Color.stripe : Color.page))
        HStack(spacing: 8) {
            statusCell.frame(width: Col.status)
            nameCell.frame(maxWidth: .infinity, alignment: .leading)
            TypePill(ext: file.ext).frame(width: Col.type)
            sizeCell.frame(width: Col.size)
            Text(file.status == .pending || file.status == .reading ? "-" : "\(file.before.count)")
                .font(.system(size: TypeScale.body))
                .monospacedDigit()
                .foregroundStyle(file.status == .pending || file.status == .reading ? Color.quiet : Color.strong)
                .frame(width: Col.before)
            afterCell.frame(width: Col.after)
        }
        .padding(.leading, 14 + indent)
        .padding(.trailing, 14)
        .frame(minHeight: Col.rowHeight)
        .background(rowFill)
        .animation(Motion.hover, value: selected)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(Motion.hover) { hover = h } }
        .onTapGesture {
            if file.isExpandable { AppModel.shared.toggleExpanded(file.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(file.isExpandable ? .isButton : [])
        .accessibilityAction {
            if file.isExpandable { AppModel.shared.toggleExpanded(file.id) }
        }
        .accessibilityAction(named: Text(file.wroteCopy ? t("reveal.cleanedCopy") : t("reveal.original"))) {
            if file.isDone, file.status != .error {
                NSWorkspace.shared.activateFileViewerSelecting([file.output ?? file.url])
            }
        }
        .contextMenu {
            if file.isExpandable {
                Button(selected ? "Hide Details" : "Show Details") {
                    AppModel.shared.toggleExpanded(file.id)
                }
            }
            if file.isDone, file.status != .error {
                Button(file.wroteCopy ? t("reveal.cleanedCopy") : t("reveal.original")) {
                    NSWorkspace.shared.activateFileViewerSelecting([file.output ?? file.url])
                }
            }
        }
        .help(file.status == .error ? (file.error ?? "") : "")
    }

    @ViewBuilder private var statusCell: some View {
        if file.status == .error {
            CardboardDot(symbol: "exclamationmark", tone: .red, size: 17)
        } else if file.isExpandable {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .bold))
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .animation(Motion.hover, value: isExpanded)
                .foregroundStyle(Color.quiet)
        } else {
            Spinner(size: 11)
        }
    }

    private var nameCell: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(file.name)
                .font(.system(size: TypeScale.body))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(Color.strong)
            if file.wroteCopy {
                Text(t("writtenToCopy"))
                    .font(.system(size: TypeScale.small))
                    .foregroundStyle(Color.quiet)
                    .lineLimit(1)
            }
            if let n = file.note {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    CardboardDot(symbol: "exclamationmark", tone: .ochre, size: 13)
                    Text(n)
                        .font(.system(size: TypeScale.small))
                        .foregroundStyle(Color.soft)
                        .lineLimit(2)
                }
            }
            if let s = summary {
                Text(s)
                    .font(.system(size: TypeScale.small))
                    .foregroundStyle(file.status == .error ? Color.soft : Color.quiet)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 6)
    }

    private var summary: String? {
        switch file.outcome {
        case .alreadyClean: return t("outcome.alreadyClean")
        case .unchanged: return t("outcome.unchanged")
        case .refused, .failed: return file.failureSummary ?? file.error
        default: return nil
        }
    }

    private var sizeCell: some View {
        Text(file.sizeText)
            .font(.system(size: TypeScale.body))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(Color.soft)
    }

    /// Count and status centred in the column; reveal button at the trailing edge on hover.
    private var afterCell: some View {
        HStack(spacing: 5) {
            switch file.status {
            case .pending, .reading, .processing:
                Text("-")
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(Color.quiet)
            case .error:
                CardboardPill(text: t("status.error"), tone: .red)
            case .complete, .noMetadata:
                Text("\(file.after.count)")
                    .font(.system(size: TypeScale.body))
                    .monospacedDigit()
                    .foregroundStyle(Color.strong)
                if file.outcome == .cleaned {
                    CardboardDot(symbol: "checkmark", tone: .teal, size: 16)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.quiet)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .trailing) {
            if file.isDone, file.status != .error, hover {
                IconButton(symbol: "arrow.up.right", size: 22, symbolSize: 10, weight: .semibold,
                           label: file.wroteCopy ? t("reveal.cleanedCopy") : t("reveal.original")) {
                    NSWorkspace.shared.activateFileViewerSelecting([file.output ?? file.url])
                }
            }
        }
    }
}

/// File format badge: neutral matte (a format is not a state, so no colour).
struct TypePill: View {
    let ext: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Text(ext.isEmpty ? "?" : ext)
            .font(.system(size: TypeScale.small, weight: .medium))
            .foregroundStyle(Color.soft)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(shape.fill(Color.raised))
            .overlay(shape.strokeBorder(Color.line, lineWidth: 1))
            .lineLimit(1)
    }
}

// MARK: Metadata diff rows (virtualized inside FileTable's LazyVStack)

/// Summary line + Copy all button at the top of an expanded file's metadata diff.
struct MetadataSummaryRow: View {
    let file: FileEntry
    let indent: CGFloat

    var body: some View {
        let gs = file.metadataGroups
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if gs.isEmpty {
                    Text(t("noMetadataFound"))
                        .font(.system(size: TypeScale.small))
                        .foregroundStyle(Color.quiet)
                } else {
                    let present = file.before.count - file.removed
                    Text(t("metadata.summary", ["removed": file.removed, "present": present]))
                        .font(.system(size: TypeScale.small))
                        .monospacedDigit()
                        .foregroundStyle(Color.quiet)
                }
                Spacer()
                if !gs.isEmpty {
                    QuietButton(title: t("copyAll"), size: TypeScale.small) { copy(gs) }
                        .padding(.trailing, -8)
                }
            }
            if !gs.isEmpty {
                Hairline()
            }
        }
        .padding(.leading, 14 + indent + Col.status + 8)
        .padding(.trailing, 14)
        .padding(.top, 8)
        .padding(.bottom, gs.isEmpty ? 12 : 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.page)
    }

    private func copy(_ gs: [MetadataGroup]) {
        let text = gs.map { g in
            g.raw + "\n" + g.fields.map {
                "  \($0.name): \($0.value)\($0.removed ? " (\(t("metadata.field.removed")))" : "")"
            }.joined(separator: "\n")
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        AppModel.shared.show(t("toast.copied"))
    }
}

/// Group title row inside an expanded file's metadata diff.
struct MetadataGroupHeaderRow: View {
    let title: String
    let isFirst: Bool
    let indent: CGFloat

    var body: some View {
        Text(title)
            .font(.system(size: TypeScale.small, weight: .semibold))
            .foregroundStyle(Color.soft)
            .padding(.leading, 14 + indent + Col.status + 8)
            .padding(.trailing, 14)
            .padding(.top, isFirst ? 6 : 12)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.page)
    }
}

/// Single metadata tag row: flat HStack instead of multi-pass Grid, lazily instantiated by LazyVStack.
struct MetadataFieldRow: View {
    let field: MetadataField
    let isLast: Bool
    let indent: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(field.name)
                .font(.system(size: TypeScale.small, design: .monospaced))
                .foregroundStyle(field.removed ? Color.quiet : Color.soft)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 148, alignment: .leading)
                .help(field.name)
            Text(field.value)
                .font(.system(size: TypeScale.small))
                .strikethrough(field.removed, color: Color.quiet)
                .foregroundStyle(field.removed ? Color.quiet : Color.strong)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            CardboardPill(text: field.removed ? t("metadata.field.removed") : t("metadata.field.preserved"),
                          tone: field.removed ? .teal : .ochre,
                          cornerRadius: 4)
        }
        .padding(.leading, 14 + indent + Col.status + 8)
        .padding(.trailing, 14)
        .padding(.top, 2)
        .padding(.bottom, isLast ? 14 : 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.page)
    }
}

// MARK: Status bar

struct StatusBar: View {
    @ObservedObject var model: AppModel
    let height: CGFloat

    var body: some View {
        let s = model.stats
        HStack(spacing: 10) {
            Spacer()
            Text([
                t("statusBar.xOfYCleaned", ["completed": s.cleaned, "total": s.total]),
                t("statusBar.tagsRemoved", ["count": s.tagsRemoved]),
                t("statusBar.elapsed", ["seconds": model.elapsed]),
            ].joined(separator: " - "))
                .font(.system(size: TypeScale.small))
                .monospacedDigit()
                .foregroundStyle(Color.quiet)
            QuietButton(title: t("statusBar.clear"), size: TypeScale.small) { model.clear() }
                .disabled(model.isBusy || model.restoring)
        }
        .padding(.horizontal, 14)
        .frame(height: height)
        .background(Color.page)
    }
}
