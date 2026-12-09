import AppKit

/// Development aid: with EXIF_SNAPSHOT=<folder> in the environment, Exif writes a PNG of each of
/// its windows (toolbar included) every second, so the layout can be checked without screen
/// recording permission. Does nothing otherwise.
@MainActor
enum Snapshots {
    private static var timer: Timer?

    static func startIfRequested() {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if let a = env["EXIF_APPEARANCE"] {
            NSApp.appearance = NSAppearance(named: a == "dark" ? .darkAqua : .aqua)
        }
        if let dir = env["EXIF_FRAMES"] { recordToolbar(dir) }
        guard let dir = env["EXIF_SNAPSHOT"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                // Which window has the focus (to check that nothing steals it).
                let key = NSApp.keyWindow.map { $0.title.isEmpty ? "main window" : $0.title } ?? "none"
                try? (key + "\n").write(toFile: "\(dir)/key.txt", atomically: true, encoding: .utf8)
                for (i, w) in NSApp.windows.enumerated() where w.isVisible {
                    guard let frameView = w.contentView?.superview else { continue }
                    let b = frameView.bounds
                    guard let rep = frameView.bitmapImageRepForCachingDisplay(in: b) else { continue }
                    frameView.cacheDisplay(in: b, to: rep)
                    let name = w.title.isEmpty ? "window\(i)" : w.title.replacingOccurrences(of: " ", with: "-")
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
                    // The window as the window server composites it (materials, vibrancy), which
                    // cacheDisplay doesn't draw. An app may capture its own windows without permission.
                    if let img = WindowCapture.image(w.windowNumber) {
                        try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
                            .write(to: URL(fileURLWithPath: "\(dir)/\(name)-screen.png"))
                    }
                }
            }
        }
        #endif
    }
}

extension Snapshots {
    private static var frameTimer: Timer?

    /// EXIF_FRAMES=<folder>: the right end of the toolbar every 30 ms, written only when it
    /// changed (frame-<ms since launch>.png), to check the PANIC / back pill animation.
    static func recordToolbar(_ dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let t0 = Date()
        var last: Data?
        frameTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let w = NSApp.windows.first(where: { $0.isVisible && $0.title == "Exif" }),
                      let img = WindowCapture.image(w.windowNumber) else { return }
                let s = CGFloat(img.width) / w.frame.width
                let r = CGRect(x: CGFloat(img.width) - 300 * s, y: 0, width: 300 * s, height: 52 * s)
                guard let crop = img.cropping(to: r) else { return }
                let rep = NSBitmapImageRep(cgImage: crop)
                guard let png = rep.representation(using: .png, properties: [:]), png != last else { return }
                last = png
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                try? png.write(to: URL(fileURLWithPath: String(format: "%@/frame-%06d.png", dir, ms)))
            }
        }
    }
}

/// CGWindowListCreateImage, looked up at run time: the macOS 15 SDK marks it unavailable, but it
/// still works for an app's own windows, which is all the snapshots need.
enum WindowCapture {
    private typealias Fn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private static let fn: Fn? = {
        guard let h = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let sym = dlsym(h, "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(sym, to: Fn.self)
    }()

    static func image(_ windowNumber: Int, nominal: Bool = false) -> CGImage? {
        // includingWindow = 1 << 3; boundsIgnoreFraming = 1, bestResolution = 1 << 3, nominal = 1 << 4
        fn?(.null, 1 << 3, UInt32(windowNumber), 1 | (nominal ? 1 << 4 : 1 << 3))?.takeRetainedValue()
    }
}
