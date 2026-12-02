import AppKit
import Combine

enum FileStatus { case pending, reading, processing, complete, noMetadata, error }
enum Outcome { case alreadyClean, unchanged, cleaned, refused, failed }

/// One file in the list (ExifCleaner's FileEntry).
@MainActor
final class FileEntry: ObservableObject, Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let ext: String
    let size: Int64
    @Published var status = FileStatus.pending
    @Published var before = Metadata()
    @Published var after = Metadata()
    @Published var outcome: Outcome?
    @Published var removed = 0
    @Published var output: URL?
    @Published var outputSize: Int64?
    @Published var error: String?
    @Published var failureSummary: String?
    /// Shown under the name when the file was cleaned with a reservation (a PDF ExifTool cleaned
    /// but Exif couldn't write again from scratch).
    @Published var note: String?
    /// The original as it was before cleaning in place, kept for Undo and Panic.
    var backup: URL?

    init(url: URL) {
        self.url = url
        name = url.lastPathComponent
        ext = url.pathExtension.uppercased()
        size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0 ?? 0) } ?? 0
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

    /// What one drop or Open added: Undo takes the last one back, Panic every one of the run.
    private struct Batch { let run: Int; var ids: [UUID] }
    private var batches: [Batch] = []
    /// A run lasts from the first file added while idle until the queue is empty again.
    private var run = 0
    private var cancel = CancelFlag()

    private var queue: [FileEntry] = []
    private var running = 0
    private var startedAt: Date?
    private var timer: Timer?
    private let pool = ToolPool()

    var allFiles: [FileEntry] {
        items.flatMap { item -> [FileEntry] in
            switch item { case .file(let f): [f]; case .folder(let g): g.files }
        }
    }

    var hasFiles: Bool { !items.isEmpty }
    var totalCount: Int { allFiles.count }
    var cleanedCount: Int { allFiles.filter { $0.outcome == .cleaned }.count }
    var tagsRemoved: Int { allFiles.reduce(0) { $0 + $1.removed } }
    var isProcessing: Bool { running > 0 || !queue.isEmpty }
    /// Cleaning, or a dropped folder still being scanned: Panic is offered.
    var isBusy: Bool { isProcessing || stopping || items.contains { if case .folder(let g) = $0 { g.scanning } else { false } } }
    var canUndo: Bool { !isBusy && !restoring && !batches.isEmpty }

    /// Starts one ExifTool right after launch so the first file doesn't wait for Perl.
    func warmUp() { pool.warmUp() }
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
        elapsed = 0
        startedAt = nil
    }

    // MARK: Intake

    func add(_ urls: [URL]) {
        guard !stopping, !restoring else { return }
        if !isBusy { run += 1; cancel = CancelFlag() }
        let firstNew = items.count
        var files: [FileEntry] = []
        var skipped = 0
        for url in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let group = FolderGroup(url: url)
                items.append(.folder(group))
                scan(group)
            } else if FileTypes.isSupported(url) {
                let f = FileEntry(url: url)
                items.append(.file(f))
                files.append(f)
            } else {
                skipped += 1
            }
        }
        if skipped > 0 { show(t("intake.unsupportedSkipped", ["count": skipped])) }
        let ids = items[firstNew...].map(\.id)
        if !ids.isEmpty { batches.append(Batch(run: run, ids: ids)) }
        enqueue(files)
    }

    /// Folder recursion: every supported file inside, found on a background thread.
    private func scan(_ group: FolderGroup) {
        let root = group.url
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [URL] = []
            let keys: [URLResourceKey] = [.isRegularFileKey]
            if let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                for case let u as URL in e where FileTypes.isSupported(u) {
                    if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { found.append(u) }
                }
            }
            found.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            DispatchQueue.main.async {
                // Undone or stopped while scanning: nothing to add.
                guard !self.stopping, self.items.contains(where: { $0.id == group.id }) else {
                    group.scanning = false; self.objectWillChange.send(); return
                }
                let files = found.map { FileEntry(url: $0) }
                group.files = files
                group.found = files.count
                group.scanning = false
                if files.isEmpty, let i = self.items.firstIndex(where: { $0.id == group.id }) {
                    self.items.remove(at: i)
                    self.show(t("folder.supportedFiles", ["count": 0]))
                    self.forget(group.id)
                }
                self.objectWillChange.send()
                self.enqueue(files)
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
        guard !files.isEmpty else { return }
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
        if let s = startedAt { elapsed = Int(Date().timeIntervalSince(s)) }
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
        if queue.isEmpty && running == 0 {
            timer?.invalidate(); timer = nil
            if let s = startedAt { elapsed = Int(Date().timeIntervalSince(s)) }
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
            f.output = r.output
            f.outputSize = r.outputSize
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
        queue.removeAll()
        if running == 0 { pump() } else { updateBadge() }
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
        items.removeAll { b.ids.contains($0.id) }
        batches.removeAll { $0.ids == b.ids }
        if items.isEmpty { elapsed = 0; startedAt = nil }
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
                return (try? fm.createDirectory(at: d, withIntermediateDirectories: true)).map { d }
            },
        ]
        for place in places {
            guard let d = place() else { continue }
            let b = d.appendingPathComponent(url.lastPathComponent)
            do { try fm.copyItem(at: url, to: b); return b } catch { last = error; try? fm.removeItem(at: d) }
        }
        throw last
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
        var output: URL?
        var outputSize: Int64?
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
        let path = url.path
        if cancel.isSet { r.error = "Stopped"; report(.done(r)); return }
        guard let read = tool.run(CleanArgs.read + [path]) else {
            r.error = "ExifTool could not be started"; report(.done(r)); return
        }
        r.before = Metadata.parse(read.stdout)
        if let e = r.before.error {
            r.outcome = .failed; r.error = e; report(.done(r)); return
        }
        if r.before.count == 0 && !removeXattrs {
            r.outcome = .alreadyClean; r.after = r.before; r.output = url
            report(.done(r)); return
        }
        if FileTypes.ext(url) == ".raf" {
            r.outcome = .refused; r.failureSummary = t("outcome.refusedRaf"); r.error = r.failureSummary
            report(.done(r)); return
        }
        // Panic pressed while this file was being read: it is left untouched.
        if cancel.isSet { r.error = "Stopped"; report(.done(r)); return }
        if !copy {
            // The original is kept first, so Undo and Panic can put it back.
            do { r.backup = try Undo.keep(url) } catch {
                r.outcome = .failed; r.failureSummary = t("undo.noBackup"); r.error = error.localizedDescription
                report(.done(r)); return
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
                report(.done(r)); return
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
                    report(.done(r)); return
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
                report(.done(r)); return
            }
        }
        var failed = false
        if removeXattrs, !Xattr.removeAll(outPath.path) {
            failed = true; r.outcome = .failed; r.failureSummary = t("xattrFailedSummary"); r.error = t("xattrFailedSummary")
        }
        r.output = outPath
        r.outputSize = (try? outPath.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0 ?? 0) }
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
        report(.done(r))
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
        let i = free.isEmpty ? 0 : free.removeFirst()
        lock.unlock()
        let tool = tools[i]
        queues[i].async { [self] in
            job.run(tool, reserve: reserve, report: report)
            lock.lock(); free.append(i); lock.unlock()
        }
    }

    /// A "_cleaned" name no other file in flight has taken.
    private func reserve(_ url: URL) -> URL {
        lock.lock(); defer { lock.unlock() }
        var u = FileTypes.cleanedPath(for: url)
        var n = 2
        while reserved.contains(u.path) {
            let base = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension.isEmpty ? "" : "." + url.pathExtension
            u = url.deletingLastPathComponent().appendingPathComponent("\(base)_cleaned_\(n)\(ext)")
            if !FileManager.default.fileExists(atPath: u.path) && !reserved.contains(u.path) { break }
            n += 1
        }
        reserved.insert(u.path)
        return u
    }
}
