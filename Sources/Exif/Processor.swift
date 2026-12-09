import AppKit
import Combine

enum FileStatus { case pending, reading, processing, complete, noMetadata, error }
enum Outcome { case alreadyClean, unchanged, cleaned, refused, failed }

/// Precomputed metadata diff row/group (built off the main thread in `Job.run` so expanding a row
/// with hundreds of EXIF tags does zero grouping/allocation on the UI thread).
struct MetadataField: Identifiable, Sendable, Equatable {
    let id: Int
    let name: String
    let value: String
    let removed: Bool
}

struct MetadataGroup: Identifiable, Sendable, Equatable {
    let id: String
    let raw: String
    let title: String
    let fields: [MetadataField]
    let removedCount: Int

    private static let friendly: [String: String] = [
        "Camera": "metaGroupCamera", "GPS": "metaGroupLocation", "Location": "metaGroupLocation", "Time": "metaGroupTime",
        "Author": "metaGroupAuthor", "Image": "metaGroupImage", "Video": "metaGroupVideo", "XMP": "metaGroupDocument",
        "Document": "metaGroupDocument", "IPTC": "metaGroupPublishing", "ICC_Profile": "metaGroupColorProfile",
        "MakerNotes": "metaGroupCameraInternals",
    ]

    static func build(before: Metadata, after: Metadata) -> [MetadataGroup] {
        let afterKeys = Set(after.fields.map(\.key))
        let beforeKeys = Set(before.fields.map(\.key))
        var order: [String] = []
        var map: [String: [MetadataField]] = [:]
        var nextID = 0
        func add(_ key: String, _ value: String, _ removed: Bool) {
            let (g, f): (String, String) = key.firstIndex(of: ":").map {
                (String(key[..<$0]), String(key[key.index(after: $0)...]))
            } ?? ("Other", key)
            if map[g] == nil { order.append(g); map[g] = [] }
            map[g]!.append(MetadataField(id: nextID, name: f, value: value, removed: removed))
            nextID += 1
        }
        for (k, v) in before.fields { add(k, v, !afterKeys.contains(k)) }
        for (k, v) in after.fields where !beforeKeys.contains(k) { add(k, v, false) }
        return order.map { raw in
            let fields = map[raw]!
            let removed = fields.filter(\.removed).count
            let groupLabel = t(Self.friendly[raw] ?? "metaGroupOther")
                + (Self.friendly[raw] == nil && raw != "Other" ? " · \(raw)" : "")
            let title = t("metadataGroupHeader", ["groupName": groupLabel, "removed": removed, "total": fields.count])
            return MetadataGroup(id: raw, raw: raw, title: title, fields: fields, removedCount: removed)
        }
    }
}

/// Flat row model for `FileTable`'s single `LazyVStack`: keeps folders with thousands of files
/// and expanded files with hundreds of EXIF tags fully virtualized.
enum TableRow: Identifiable, Equatable {
    enum RowID: Hashable {
        case folder(UUID)
        case file(UUID)
        case metaSummary(UUID)
        case metaGroup(UUID, String)
        case metaField(UUID, Int)
    }

    case folder(FolderGroup, isExpanded: Bool, isOdd: Bool)
    case file(FileEntry, isExpanded: Bool, indent: CGFloat, isOdd: Bool)
    case metaSummary(FileEntry, indent: CGFloat)
    case metaGroupHeader(fileID: UUID, group: MetadataGroup, isFirst: Bool, indent: CGFloat)
    case metaField(fileID: UUID, field: MetadataField, isLast: Bool, indent: CGFloat)

    var id: RowID {
        switch self {
        case .folder(let g, _, _): .folder(g.id)
        case .file(let f, _, _, _): .file(f.id)
        case .metaSummary(let f, _): .metaSummary(f.id)
        case .metaGroupHeader(let fid, let g, _, _): .metaGroup(fid, g.raw)
        case .metaField(let fid, let field, _, _): .metaField(fid, field.id)
        }
    }

    static func == (lhs: TableRow, rhs: TableRow) -> Bool {
        switch (lhs, rhs) {
        case (.folder(let a, let ae, let ao), .folder(let b, let be, let bo)):
            return a === b && ae == be && ao == bo
        case (.file(let a, let ae, let ai, let ao), .file(let b, let be, let bi, let bo)):
            return a === b && ae == be && ai == bi && ao == bo
        case (.metaSummary(let a, let ai), .metaSummary(let b, let bi)):
            return a === b && ai == bi
        case (.metaGroupHeader(let af, let ag, let aFirst, let ai), .metaGroupHeader(let bf, let bg, let bFirst, let bi)):
            return af == bf && ag.id == bg.id && ag.title == bg.title && aFirst == bFirst && ai == bi
        case (.metaField(let af, let aField, let aLast, let ai), .metaField(let bf, let bField, let bLast, let bi)):
            return af == bf && aField == bField && aLast == bLast && ai == bi
        default:
            return false
        }
    }
}

/// Isolated observable store for the table's flattened rows so ticks (`elapsed`), toasts, and
/// drag hover never trigger a full-table rebuild.
@MainActor
final class TableStore: ObservableObject {
    @Published private(set) var rows: [TableRow] = []
    @Published private(set) var stripeStartIndex = 0

    func rebuild(items: [ListItem], expandedFiles: Set<UUID>) {
        var out: [TableRow] = []
        out.reserveCapacity(items.count * 2)
        var stripeIndex = 0

        func appendFile(_ f: FileEntry, indent: CGFloat) {
            let isExpanded = expandedFiles.contains(f.id) && f.isExpandable
            out.append(.file(f, isExpanded: isExpanded, indent: indent, isOdd: stripeIndex % 2 == 1))
            stripeIndex += 1
            guard isExpanded else { return }
            out.append(.metaSummary(f, indent: indent))
            let groups = f.metadataGroups
            for (gi, g) in groups.enumerated() {
                out.append(.metaGroupHeader(fileID: f.id, group: g, isFirst: gi == 0, indent: indent))
                let lastGroup = gi == groups.count - 1
                for (fi, field) in g.fields.enumerated() {
                    let isLast = lastGroup && fi == g.fields.count - 1
                    out.append(.metaField(fileID: f.id, field: field, isLast: isLast, indent: indent))
                }
            }
        }

        for item in items {
            switch item {
            case .file(let f):
                appendFile(f, indent: 0)
            case .folder(let g):
                out.append(.folder(g, isExpanded: g.expanded, isOdd: stripeIndex % 2 == 1))
                stripeIndex += 1
                if g.expanded {
                    for f in g.files {
                        appendFile(f, indent: 22)
                    }
                }
            }
        }
        rows = out
        stripeStartIndex = stripeIndex
    }
}

/// One file in the list (ExifCleaner's FileEntry).
@MainActor
final class FileEntry: ObservableObject, Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let ext: String
    let size: Int64
    let formattedSize: String
    weak var folder: FolderGroup?
    @Published var status = FileStatus.pending
    @Published var before = Metadata()
    @Published var after = Metadata()
    @Published var outcome: Outcome?
    @Published var removed = 0
    @Published var output: URL?
    @Published var outputSize: Int64?
    @Published var sizeText: String
    @Published var error: String?
    @Published var failureSummary: String?
    /// Shown under the name when the file was cleaned with a reservation (a PDF ExifTool cleaned
    /// but Exif couldn't write again from scratch).
    @Published var note: String?
    /// Precomputed diff groups ready to render with zero main-thread grouping work.
    var metadataGroups: [MetadataGroup] = []
    /// The original as it was before cleaning in place, kept for Undo and Panic.
    var backup: URL?

    init(url: URL, size: Int64, formattedSize: String? = nil, folder: FolderGroup? = nil) {
        self.url = url
        self.name = url.lastPathComponent
        self.ext = url.pathExtension.uppercased()
        self.size = size
        let fmt = formattedSize ?? ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        self.formattedSize = fmt
        self.sizeText = fmt
        self.folder = folder
    }

    var isDone: Bool { status == .complete || status == .noMetadata || status == .error }
    var isExpandable: Bool { isDone }
    /// Cleaning changed something on disk that Undo takes back.
    var touched: Bool { backup != nil || (output != nil && output != url) }
    var wroteCopy: Bool { status == .complete && output != nil && output != url }
}

/// A dropped folder: its supported files, shown under one collapsible row.
@MainActor
final class FolderGroup: ObservableObject, Identifiable {
    let id = UUID()
    let url: URL
    @Published var files: [FileEntry] = []
    @Published var expanded = true
    @Published var scanning = true
    @Published var found = 0
    @Published var pendingCount = 0
    init(url: URL) { self.url = url }
    var name: String { url.lastPathComponent }
}

enum ListItem: Identifiable {
    case file(FileEntry)
    case folder(FolderGroup)
    var id: UUID { switch self { case .file(let f): f.id; case .folder(let g): g.id } }
}

/// The list and the processing queue. Files are cleaned by a few ExifTool processes at once
/// (ExifCleaner 3.4's "multi-core speed boost"), each kept open between files.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var items: [ListItem] = []
    @Published private(set) var elapsed = 0
    @Published var toast: String?
    @Published var dragActive = false
    /// Panic was pressed: no new file starts, the run is undone once the files in flight finish.
    @Published private(set) var stopping = false
    /// Undo is putting files back (on a background thread).
    @Published private(set) var restoring = false

    /// Isolated row store for `FileTable` so timer ticks, toasts, and drag hover never rebuild the list.
    let table = TableStore()
    private var expandedFiles: Set<UUID> = []

    func toggleExpanded(_ id: UUID) {
        if expandedFiles.contains(id) { expandedFiles.remove(id) } else { expandedFiles.insert(id) }
        rebuildTable()
    }

    func setExpanded(_ id: UUID, _ isExpanded: Bool) {
        let changed = isExpanded ? expandedFiles.insert(id).inserted : (expandedFiles.remove(id) != nil)
        if changed { rebuildTable() }
    }

    func toggleFolder(_ group: FolderGroup) {
        group.expanded.toggle()
        rebuildTable()
    }

    private func rebuildTable() {
        table.rebuild(items: items, expandedFiles: expandedFiles)
    }

    /// What one drop or Open added: Undo takes the last one back, Panic every one of the run.
    private struct Batch { let run: Int; var ids: [UUID] }
    private var batches: [Batch] = []
    /// A run lasts from the first file added while idle until the queue is empty again.
    private var run = 0
    private var cancel = CancelFlag()

    private var queue: [FileEntry] = []
    private var running = 0
    private var preparing = 0
    private var startedAt: Date?
    private var timer: Timer?
    private let pool = ToolPool()

    var allFiles: [FileEntry] {
        items.flatMap { item -> [FileEntry] in
            switch item { case .file(let f): [f]; case .folder(let g): g.files }
        }
    }

    /// Single-pass summary without allocating intermediate arrays.
    var stats: (total: Int, cleaned: Int, tagsRemoved: Int) {
        var total = 0, cleaned = 0, tags = 0
        func tally(_ f: FileEntry) {
            total += 1
            if f.outcome == .cleaned { cleaned += 1 }
            tags += f.removed
        }
        for item in items {
            switch item {
            case .file(let f): tally(f)
            case .folder(let g): for f in g.files { tally(f) }
            }
        }
        return (total, cleaned, tags)
    }

    var hasFiles: Bool { !items.isEmpty }
    var totalCount: Int { stats.total }
    var cleanedCount: Int { stats.cleaned }
    var tagsRemoved: Int { stats.tagsRemoved }
    var isProcessing: Bool { running > 0 || !queue.isEmpty }
    /// Cleaning, preparing intake, or a dropped folder still being scanned: Panic is offered.
    var isBusy: Bool {
        preparing > 0 || isProcessing || stopping || items.contains {
            if case .folder(let g) = $0 { g.scanning } else { false }
        }
    }
    var canUndo: Bool { !isBusy && !restoring && !batches.isEmpty }

    /// Starts one ExifTool right after launch so the first file doesn't wait for Perl, and
    /// clears any orphaned Undo backups left behind by an earlier crash.
    func warmUp() {
        pool.warmUp()
        DispatchQueue.global(qos: .utility).async { Undo.cleanupOrphans() }
    }

    func shutdown() {
        pool.shutdown()
        for f in allFiles { discardBackup(f) }
    }

    func clear() {
        guard !isBusy, !restoring else { return }
        // Cleared rows can't be undone any more: their backups go.
        for f in allFiles { discardBackup(f) }
        batches.removeAll()
        items.removeAll()
        expandedFiles.removeAll()
        elapsed = 0
        startedAt = nil
        rebuildTable()
    }

    // MARK: Intake

    private enum ProbedURL: Sendable {
        case folder(URL)
        case file(URL, Int64, String)
        case unsupported
    }

    func add(_ urls: [URL]) {
        guard !stopping, !restoring, !urls.isEmpty else { return }
        if !isBusy { run += 1; cancel = CancelFlag() }
        let targetRun = run
        preparing += 1
        objectWillChange.send()
        DispatchQueue.global(qos: .userInitiated).async {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            var probed: [ProbedURL] = []
            probed.reserveCapacity(urls.count)
            for url in urls {
                guard let rv = try? url.resourceValues(forKeys: keys) else { continue }
                // Skip symlinks so dropping one can never overwrite an unintended target.
                if rv.isSymbolicLink == true { probed.append(.unsupported); continue }
                if rv.isDirectory == true {
                    probed.append(.folder(url))
                } else if rv.isRegularFile == true, FileTypes.isSupported(url) {
                    let sz = Int64(rv.fileSize ?? 0)
                    let fmt = ByteCountFormatter.string(fromByteCount: sz, countStyle: .file)
                    probed.append(.file(url, sz, fmt))
                } else {
                    probed.append(.unsupported)
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.preparing = max(0, self.preparing - 1)
                    guard !self.stopping, !self.restoring else {
                        self.objectWillChange.send()
                        if self.stopping && self.running == 0 && self.preparing == 0 { self.pump() }
                        return
                    }
                    let firstNew = self.items.count
                    var files: [FileEntry] = []
                    var skipped = 0
                    for entry in probed {
                        switch entry {
                        case .folder(let url):
                            let group = FolderGroup(url: url)
                            self.items.append(.folder(group))
                            self.scan(group)
                        case .file(let url, let size, let fmt):
                            let f = FileEntry(url: url, size: size, formattedSize: fmt)
                            self.items.append(.file(f))
                            files.append(f)
                        case .unsupported:
                            skipped += 1
                        }
                    }
                    if skipped > 0 { self.show(t("intake.unsupportedSkipped", ["count": skipped])) }
                    let ids = self.items[firstNew...].map(\.id)
                    if !ids.isEmpty { self.batches.append(Batch(run: targetRun, ids: ids)) }
                    self.rebuildTable()
                    self.enqueue(files)
                }
            }
        }
    }

    /// Folder recursion: every supported file inside (and its size), found on a background thread.
    private func scan(_ group: FolderGroup) {
        let root = group.url
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [(url: URL, size: Int64, fmt: String)] = []
            let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            if let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                for case let u as URL in e where FileTypes.isSupported(u) {
                    guard let rv = try? u.resourceValues(forKeys: Set(keys)),
                          rv.isSymbolicLink != true, rv.isRegularFile == true else { continue }
                    let sz = Int64(rv.fileSize ?? 0)
                    let fmt = ByteCountFormatter.string(fromByteCount: sz, countStyle: .file)
                    found.append((u, sz, fmt))
                }
            }
            found.sort { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Undone or stopped while scanning: nothing to add.
                    guard !self.stopping, self.items.contains(where: { $0.id == group.id }) else {
                        group.scanning = false; self.objectWillChange.send(); return
                    }
                    let files = found.map { FileEntry(url: $0.url, size: $0.size, formattedSize: $0.fmt, folder: group) }
                    group.files = files
                    group.found = files.count
                    group.pendingCount = files.count
                    group.scanning = false
                    if files.isEmpty, let i = self.items.firstIndex(where: { $0.id == group.id }) {
                        self.items.remove(at: i)
                        self.show(t("folder.supportedFiles", ["count": 0]))
                        self.forget(group.id)
                    }
                    self.rebuildTable()
                    self.objectWillChange.send()
                    self.enqueue(files)
                }
            }
        }
    }

    func show(_ message: String) {
        toast = message
        let m = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if self.toast == m { self.toast = nil } }
    }

    // MARK: Processing

    private func enqueue(_ files: [FileEntry]) {
        guard !files.isEmpty else {
            objectWillChange.send()
            return
        }
        if timer == nil {
            // A new batch keeps counting from where the last one stopped, until Clear.
            startedAt = Date().addingTimeInterval(-Double(elapsed))
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
                MainActor.assumeIsolated { self.tick() }
            }
        }
        queue += files
        pump()
    }

    private func tick() {
        if let s = startedAt {
            let next = Int(Date().timeIntervalSince(s))
            if next != elapsed { elapsed = next }
        }
        updateBadge()
    }

    private func updateBadge() {
        let left = queue.count + running
        NSApp.dockTile.badgeLabel = left > 0 ? "\(left)" : nil
    }

    private func pump() {
        let settings = AppSettings.shared
        while !queue.isEmpty, running < pool.size {
            let f = queue.removeFirst()
            running += 1
            f.status = .reading
            let job = Job(url: f.url, options: settings.options, copy: settings.saveAsCopy, removeXattrs: settings.removeXattrs, cancel: cancel)
            pool.run(job) { [weak self] step in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply(step, to: f) } }
            }
        }
        updateBadge()
        if queue.isEmpty && running == 0 && preparing == 0 {
            timer?.invalidate(); timer = nil
            if let s = startedAt {
                let final = Int(Date().timeIntervalSince(s))
                if final != elapsed { elapsed = final }
            }
            startedAt = nil
            NSApp.dockTile.badgeLabel = nil
            if stopping { finishPanic() } else if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
        objectWillChange.send()
    }

    private func apply(_ step: Job.Step, to f: FileEntry) {
        switch step {
        case .processing:
            f.status = .processing
        case .done(let r):
            f.before = r.before
            f.after = r.after
            f.metadataGroups = r.groups
            f.output = r.output
            f.outputSize = r.outputSize
            if let o = r.outputSize, o != f.size, let fmt = r.outputSizeText {
                f.sizeText = "\(f.formattedSize) → \(fmt)"
            }
            f.error = r.error
            f.failureSummary = r.failureSummary
            f.note = r.note
            f.outcome = r.outcome
            f.removed = r.removed
            f.backup = r.backup
            switch r.outcome {
            case .alreadyClean: f.status = .noMetadata
            case .refused, .failed: f.status = .error
            default: f.status = .complete
            }
            if expandedFiles.contains(f.id) { rebuildTable() }
            if let g = f.folder { g.pendingCount = max(0, g.pendingCount - 1) }
            running -= 1
            objectWillChange.send()
            pump()
        }
    }

    // MARK: Undo and Panic

    /// ⌘Z or the back button: the last batch goes back as it was before cleaning (originals
    /// restored, cleaned copies deleted) and leaves the list.
    func undo() {
        guard canUndo, let b = batches.popLast() else { return }
        restoring = true
        revert([b]) { n, failed in
            self.remove(b)
            self.restoring = false
            self.show(failed > 0 ? t("undo.someFailed", ["count": failed]) : t("undo.done", ["count": n]))
        }
    }

    /// Stops the run: queued files never start, the ones in flight finish (a file is never left
    /// half written), then the whole run is undone.
    func panic() {
        guard isBusy, !stopping else { return }
        stopping = true
        cancel.set()
        for f in queue {
            if let g = f.folder { g.pendingCount = max(0, g.pendingCount - 1) }
        }
        queue.removeAll()
        if running == 0 && preparing == 0 { pump() } else { updateBadge() }
    }

    private func finishPanic() {
        let mine = batches.filter { $0.run == run }
        revert(mine) { n, failed in
            for b in mine { self.remove(b) }
            self.stopping = false
            self.show(failed > 0 ? t("undo.someFailed", ["count": failed]) : t("panic.done", ["count": n]))
        }
    }

    private func files(of b: Batch) -> [FileEntry] {
        items.filter { b.ids.contains($0.id) }.flatMap { item -> [FileEntry] in
            switch item { case .file(let f): [f]; case .folder(let g): g.files }
        }
    }

    /// Puts every file of the batches back on a background thread, newest first (a file in a
    /// batch twice gets its first backup, the true original, last), then reports how many were
    /// changed and how many couldn't be put back.
    private func revert(_ bs: [Batch], done: @escaping @MainActor (Int, Int) -> Void) {
        let fs = bs.flatMap { files(of: $0) }
        let n = fs.filter(\.touched).count
        let jobs = fs.reversed().map { (url: $0.url, backup: $0.backup, output: $0.output) }
        for f in fs { f.backup = nil }
        DispatchQueue.global(qos: .userInitiated).async {
            var failed = 0
            for j in jobs where !Undo.revert(j.url, backup: j.backup, output: j.output) { failed += 1 }
            for j in jobs { if let b = j.backup { Undo.discard(b) } }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(n, failed) } }
        }
    }

    private func remove(_ b: Batch) {
        let removedIDs = Set(files(of: b).map(\.id))
        expandedFiles.subtract(removedIDs)
        items.removeAll { b.ids.contains($0.id) }
        batches.removeAll { $0.ids == b.ids }
        if items.isEmpty { elapsed = 0; startedAt = nil }
        rebuildTable()
    }

    private func forget(_ id: UUID) {
        for i in batches.indices { batches[i].ids.removeAll { $0 == id } }
        batches.removeAll { $0.ids.isEmpty }
    }

    private func discardBackup(_ f: FileEntry) {
        if let b = f.backup { Undo.discard(b); f.backup = nil }
    }
}

/// Set once by Panic, read by the pool threads before a file is touched.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// The originals kept for Undo: a clone in a hidden folder on the file's own volume (instant and
/// free on APFS), else in the app's caches.
enum Undo {
    static func keep(_ url: URL) throws -> URL {
        let fm = FileManager.default
        var last: Error = CocoaError(.fileWriteUnknown)
        let places: [() -> URL?] = [
            { try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true) },
            {
                guard let c = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
                let d = c.appendingPathComponent("local.exif.Exif/Undo/\(UUID().uuidString)")
                return (try? fm.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])).map { d }
            },
        ]
        for place in places {
            guard let d = place() else { continue }
            let b = d.appendingPathComponent(url.lastPathComponent)
            do { try fm.copyItem(at: url, to: b); return b } catch { last = error; try? fm.removeItem(at: d) }
        }
        throw last
    }

    /// Removes any Undo backup folders left in Caches after an unclean termination.
    static func cleanupOrphans() {
        let fm = FileManager.default
        guard let c = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let root = c.appendingPathComponent("local.exif.Exif/Undo")
        guard fm.fileExists(atPath: root.path) else { return }
        try? fm.removeItem(at: root)
    }

    /// The original back in place (backup) or the cleaned copy deleted (output elsewhere).
    static func revert(_ url: URL, backup: URL?, output: URL?) -> Bool {
        let fm = FileManager.default
        if let backup {
            if rename(backup.path, url.path) == 0 { return true }
            do { _ = try fm.replaceItemAt(url, withItemAt: backup, options: .usingNewMetadataOnly); return true } catch { return false }
        }
        if let output, output != url, fm.fileExists(atPath: output.path) {
            return (try? fm.removeItem(at: output)) != nil
        }
        return true
    }

    static func discard(_ backup: URL) {
        try? FileManager.default.removeItem(at: backup.deletingLastPathComponent())
    }
}

/// What one file goes through, on a pool thread (use_process_files.ts + exif_handlers.ts):
/// read, refuse RAF, clean (in place or to "_cleaned"), read again, clear the xattrs.
struct Job: Sendable {
    let url: URL
    let options: CleanArgs.Options
    let copy: Bool
    let removeXattrs: Bool
    let cancel: CancelFlag

    struct Result: Sendable {
        var before = Metadata()
        var after = Metadata()
        var groups: [MetadataGroup] = []
        var output: URL?
        var outputSize: Int64?
        var outputSizeText: String?
        var outcome = Outcome.failed
        var removed = 0
        var error: String?
        var failureSummary: String?
        var note: String?
        var backup: URL?
    }
    enum Step: Sendable { case processing, done(Result) }

    func run(_ tool: ExifTool, reserve: (URL) -> URL, report: (Step) -> Void) {
        var r = Result()
        func finish() {
            if r.groups.isEmpty && (!r.before.fields.isEmpty || !r.after.fields.isEmpty) {
                r.groups = MetadataGroup.build(before: r.before, after: r.after)
            }
            if let o = r.outputSize, r.outputSizeText == nil {
                r.outputSizeText = ByteCountFormatter.string(fromByteCount: o, countStyle: .file)
            }
            report(.done(r))
        }
        let path = url.standardizedFileURL.path
        // Absolute POSIX paths always start with "/" so ExifTool `-@ -` never parses them as options or comments.
        guard path.hasPrefix("/") else {
            r.outcome = .failed; r.error = "Unsupported file path"; finish(); return
        }
        if cancel.isSet { r.error = "Stopped"; finish(); return }
        guard let read = tool.run(CleanArgs.read + [path]) else {
            r.error = "ExifTool could not be started"; finish(); return
        }
        r.before = Metadata.parse(read.stdout)
        if let e = r.before.error {
            r.outcome = .failed; r.error = e; finish(); return
        }
        if r.before.count == 0 && !removeXattrs {
            r.outcome = .alreadyClean; r.after = r.before; r.output = url
            finish(); return
        }
        if FileTypes.ext(url) == ".raf" {
            r.outcome = .refused; r.failureSummary = t("outcome.refusedRaf"); r.error = r.failureSummary
            r.after = r.before
            finish(); return
        }
        // Panic pressed while this file was being read: it is left untouched.
        if cancel.isSet { r.error = "Stopped"; finish(); return }
        if !copy {
            // The original is kept first, so Undo and Panic can put it back.
            do { r.backup = try Undo.keep(url) } catch {
                r.outcome = .failed; r.failureSummary = t("undo.noBackup"); r.error = error.localizedDescription
                finish(); return
            }
        }
        report(.processing)
        let destination = copy ? reserve(url) : url
        var outPath = destination
        if r.before.count > 0, FileTypes.ext(url) == ".wav" {
            // ExifTool can't write WAV: written again natively with only the audio chunks.
            do {
                try WAVClean.run(source: url, destination: destination, keepDate: options.preserveTimestamps)
            } catch {
                r.outcome = .failed
                r.failureSummary = t("writeFailedSummary")
                r.error = error.localizedDescription
                finish(); return
            }
        } else if r.before.count > 0 {
            let w = tool.run(CleanArgs.sanitize(source: path, destination: copy ? destination.path : nil, s: options))
            let err = w?.stderr.split(separator: "\n").first(where: { $0.hasPrefix("Error") }).map(String.init)
            // "copied": saving as a copy with nothing ExifTool could change; the copy is still made.
            let updated = ["1 image files updated", "1 image files created", "1 image files copied"].contains { w?.stdout.contains($0) == true }
            if w == nil || err != nil || !updated {
                if copy { try? FileManager.default.removeItem(at: destination) }
                // Nothing to change is not a failure: the file stays as it was.
                if let w, w.stdout.contains("1 image files unchanged") {
                    outPath = url
                } else {
                    r.outcome = .failed
                    r.failureSummary = t("writeFailedSummary")
                    r.error = err ?? w?.stderr.trimmingCharacters(in: .whitespacesAndNewlines) ?? "ExifTool stopped"
                    finish(); return
                }
            }
            // PDFs: written again from scratch, so ExifTool's appended update can't be undone. Also
            // when ExifTool found nothing to change: the file may hold an earlier ExifTool update.
            if FileTypes.ext(url) == ".pdf" {
                var target: URL? = outPath
                if outPath != destination {
                    // Unchanged, saving as a copy: the copy is the original's bytes, then rewritten.
                    target = (try? FileManager.default.copyItem(at: url, to: destination)).map { destination }
                }
                if let target {
                    do {
                        if try PDFRewrite.run(target, keepDate: options.preserveTimestamps) == .textChanged {
                            r.note = t("pdf.textChanged")
                        }
                        outPath = target
                    } catch {
                        if target != outPath { try? FileManager.default.removeItem(at: target) }
                        r.note = t(error as? PDFRewrite.Failure == .signed ? "pdf.signed" : "pdf.rewriteFailed")
                    }
                } else {
                    r.note = t("pdf.rewriteFailed")
                }
            }
        } else if copy {
            // Only the attributes to clear: the copy is the original's bytes.
            do { try FileManager.default.copyItem(at: url, to: destination) } catch {
                r.outcome = .failed; r.failureSummary = t("writeFailedSummary"); r.error = error.localizedDescription
                finish(); return
            }
        }
        var failed = false
        if removeXattrs, !Xattr.removeAll(outPath.path) {
            failed = true; r.outcome = .failed; r.failureSummary = t("xattrFailedSummary"); r.error = t("xattrFailedSummary")
        }
        r.output = outPath
        r.outputSize = (try? outPath.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
        if let a = tool.run(CleanArgs.read + [outPath.path]) {
            r.after = Metadata.parse(a.stdout)
            // A PDF written by PDFKit gets a standard sRGB colour space, which ExifTool lists as an
            // ICC profile: colour data, not the file's metadata, so it isn't counted.
            if FileTypes.ext(url) == ".pdf", r.before.icc.isEmpty {
                let icc = r.after.icc
                r.after.fields.removeAll { icc.contains($0.key) }
                r.after.icc = []
            }
        }
        let afterKeys = Set(r.after.fields.map(\.key))
        r.removed = r.before.fields.filter { !afterKeys.contains($0.key) }.count
        if !failed {
            // Only the attributes were cleared on a file with no metadata: "unchanged".
            r.outcome = r.before.count == 0 ? .unchanged : (r.removed == 0 ? .unchanged : .cleaned)
        }
        finish()
    }
}

enum Xattr {
    /// Removes every extended attribute (quarantine, where-from, Finder tags…).
    static func removeAll(_ path: String) -> Bool {
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        if size <= 0 { return size == 0 }
        var buf = [CChar](repeating: 0, count: size)
        guard listxattr(path, &buf, size, XATTR_NOFOLLOW) == size else { return false }
        var ok = true
        var start = 0
        for i in 0..<size where buf[i] == 0 {
            let name = buf[start..<i].withUnsafeBufferPointer { String(decoding: UnsafeRawBufferPointer($0), as: UTF8.self) }
            // com.apple.provenance is kept by macOS itself and can't be removed: not the user's data.
            if name != "com.apple.provenance", removexattr(path, name, XATTR_NOFOLLOW) != 0 { ok = false }
            start = i + 1
        }
        return ok
    }
}

/// A few ExifTool processes, each on its own thread.
final class ToolPool: @unchecked Sendable {
    let size = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    private var tools: [ExifTool] = []
    private var free: [Int] = []
    private let lock = NSLock()
    private var reserved = Set<String>()
    private let queues: [DispatchQueue]

    init() {
        tools = (0..<size).map { _ in ExifTool() }
        free = Array(0..<size)
        queues = (0..<size).map { DispatchQueue(label: "exif.tool.\($0)", qos: .userInitiated) }
    }

    func warmUp() { queues[0].async { [tools] in tools[0].start() } }

    func shutdown() { for (i, q) in queues.enumerated() { q.sync { tools[i].stop() } } }

    func run(_ job: Job, report: @escaping @Sendable (Job.Step) -> Void) {
        lock.lock()
        let leased = !free.isEmpty
        let i = leased ? free.removeFirst() : 0
        lock.unlock()
        let tool = tools[i]
        queues[i].async { [self] in
            var claimed: [String] = []
            job.run(tool, reserve: { url in
                let dest = reserve(url)
                claimed.append(dest.path)
                return dest
            }, report: report)
            lock.lock()
            for p in claimed { reserved.remove(p) }
            if leased { free.append(i) }
            lock.unlock()
        }
    }

    /// A "_cleaned" name no other file in flight has taken.
    private func reserve(_ url: URL) -> URL {
        lock.lock(); defer { lock.unlock() }
        var u = FileTypes.cleanedPath(for: url)
        var n = 2
        while reserved.contains(u.path) || FileManager.default.fileExists(atPath: u.path) {
            let base = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension.isEmpty ? "" : "." + url.pathExtension
            u = url.deletingLastPathComponent().appendingPathComponent("\(base)_cleaned_\(n)\(ext)")
            n += 1
        }
        reserved.insert(u.path)
        return u
    }
}
