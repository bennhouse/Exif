import AppKit
import CryptoKit
import SwiftUI

struct ExifApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Exif", id: "main") {
            ContentView()
        }
        .defaultSize(width: 900, height: 580)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { Intake.chooseFiles() }.keyboardShortcut("o")
                Button("Open Folder…") { Intake.chooseFolder() }.keyboardShortcut("o", modifiers: [.command, .shift])
            }
            UndoCommands()
            CommandGroup(replacing: .help) {
                Link("ExifCleaner Website", destination: URL(string: "https://exifcleaner.com")!)
                Link("Source Code", destination: URL(string: "https://github.com/bennhouse/Exif")!)
            }
        }

        // Exif › Settings… (⌘,): a window of its own, as in the other apps of the suite.
        Settings {
            SettingsView()
                .preferredColorScheme(.dark)
                .tint(.white)
                .focusEffectDisabled()
        }
    }
}

/// Edit › Undo Cleaning (⌘Z) and Clear List (⌘⌫). No Redo: cleaning again is a new drop.
struct UndoCommands: Commands {
    @ObservedObject var model = AppModel.shared
    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            Button(t("undo.menu")) { model.undo() }
                .keyboardShortcut("z")
                .disabled(!model.canUndo)
            Divider()
            Button(t("statusBar.clear")) { model.clear() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!model.hasFiles || model.isBusy || model.restoring)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Studio Matte: one dark theme for the window, sheets, alerts, menus and open panels.
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LaunchTrace.mark("didFinishLaunching")
        MainActor.assumeIsolated {
            Snapshots.startIfRequested()
            // ExifTool (Perl) is started once the window is up, so launching never waits for it.
            DispatchQueue.main.async { AppModel.shared.warmUp() }
            #if DEBUG
            if let p = ProcessInfo.processInfo.environment["EXIF_OPEN"] {
                let sep: Character = p.contains("\n") ? "\n" : ":"
                AppModel.shared.add(p.split(separator: sep).map { URL(fileURLWithPath: String($0)) })
            }
            #endif
        }
    }

    /// Files dropped on the Dock icon or opened with "Open With › Exif".
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { AppModel.shared.add(urls) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let model = AppModel.shared
            guard model.isBusy || model.restoring else { return .terminateNow }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = model.restoring ? "Exif is restoring files" : "Exif is still cleaning files"
            alert.informativeText = model.restoring
                ? "Quitting now may leave some files unrestored."
                : "Wait for cleaning to finish, or use Panic to stop and put every file back."
            alert.addButton(withTitle: "Wait")
            alert.addButton(withTitle: "Quit Anyway")
            if alert.runModal() == .alertSecondButtonReturn {
                return .terminateNow
            }
            // If triggered by closing the last window, bring it back so the user can monitor progress.
            if !NSApp.windows.contains(where: \.isVisible) {
                NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
            }
            return .terminateCancel
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.shutdown() }
    }
}

LaunchTrace.mark("main")
// Settings can be overridden for one run before it: `Exif -saveAsCopy NO --clean FILE...`.
if let i = CommandLine.arguments.firstIndex(of: "--clean") {
    MainActor.assumeIsolated { CLI.clean(Array(CommandLine.arguments[(i + 1)...])) }
} else {
    ExifApp.main()
}

/// Command-line test mode, no window: `Exif --clean FILE...` cleans with the saved settings and
/// prints, for each file, the counts before and after and the outcome, then the total time.
/// `--clean --undo FILE...` then undoes it, `--clean --panic MS FILE...` presses Panic after MS ms;
/// both print whether every file is back byte for byte and how many "_cleaned" copies are left.
@MainActor
enum CLI {
    static func clean(_ args: [String]) {
        _ = NSApplication.shared
        var paths = args
        var undo = false
        var panicAfter: Int?
        if paths.first == "--undo" { undo = true; paths.removeFirst() }
        if paths.first == "--panic", paths.count > 1 { panicAfter = Int(paths[1]); paths.removeFirst(2) }
        let urls = paths.map { URL(fileURLWithPath: $0) }
        let before = Dictionary(uniqueKeysWithValues: urls.map { ($0.path, digest($0)) })
        let dirs = Set(urls.map { $0.deletingLastPathComponent() })
        let t0 = Date()
        let model = AppModel.shared
        model.add(urls)
        if let ms = panicAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) {
                print("panic at \(ms) ms: \(model.allFiles.filter(\.isDone).count) of \(model.totalCount) done")
                model.panic()
            }
        }
        Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { timer in
            MainActor.assumeIsolated {
                if panicAfter != nil {
                    guard !model.isBusy, !model.hasFiles || model.allFiles.allSatisfy(\.isDone) else { return }
                } else {
                    let files = model.allFiles
                    guard !files.isEmpty, files.allSatisfy(\.isDone), !model.isBusy else { return }
                }
                timer.invalidate()
                for f in model.allFiles {
                    print("\(f.name)\t\(f.before.count) → \(f.after.count)\t\(f.outcome.map { "\($0)" } ?? "-")\t\(f.output?.lastPathComponent ?? "")\t\(f.error ?? "")\t\(f.note ?? "")")
                }
                print(String(format: "%d files in %.2f s", model.totalCount, Date().timeIntervalSince(t0)))
                if undo || panicAfter != nil {
                    if undo {
                        let changed = urls.filter { digest($0) != before[$0.path] }.count
                        print("changed by cleaning: \(changed) of \(urls.count)")
                        let u0 = Date()
                        model.undo()
                        while model.restoring { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
                        print(String(format: "undo took %.2f s", Date().timeIntervalSince(u0)))
                    }
                    let same = urls.filter { digest($0) == before[$0.path] }.count
                    let copies = dirs.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] }
                        .filter { $0.contains("_cleaned") }.count
                    print("restored identical: \(same) of \(urls.count), cleaned copies left: \(copies), rows left: \(model.totalCount), toast: \(model.toast ?? "-")")
                }
                model.shutdown()
                exit(0)
            }
        }
        RunLoop.main.run()
    }

    private static func digest(_ url: URL) -> String {
        guard let d = try? Data(contentsOf: url) else { return "" }
        return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }
}
