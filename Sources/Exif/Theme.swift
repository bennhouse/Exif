// Studio Matte ("linee_guida_estetica_studio_matte.md"): one dark, opaque theme of neutral greys
// (R = G = B), white text, never the system blue. Colour only for a minimal functional state.
import AppKit
import SwiftUI

enum TypeScale {
    static let title: CGFloat = 18
    static let popup: CGFloat = 18
    static let large: CGFloat = 14
    static let body: CGFloat = 13
    static let small: CGFloat = 11
    static let micro: CGFloat = 10
}

extension Color {
    /// Titles, main items, active values.
    static let strong = Color(white: 0.94)
    /// Secondary text, symbols of buttons at rest, labels.
    static let soft = Color(white: 0.68)
    /// Secondary metadata, placeholders, counters.
    static let quiet = Color(white: 0.44)
    /// The one colour of every 1 pt line in the app.
    static let line = Color.white.opacity(0.09)
    static let edge = Color.line
    /// Focused field, active frame.
    static let lineStrong = Color.white.opacity(0.18)
    /// Recessed wells, empty tracks.
    static let well = Color(white: 0.06)
    /// Top bar and outer frame.
    static let window = Color(white: 0.09)
    /// Main work area: the file table.
    static let page = Color(white: 0.12)
    /// Odd rows and the stripes continuing into the empty space (2 % white over `page`).
    static let stripe = Color.white.opacity(0.02)
    /// Selected row: flat, square, edge to edge.
    static let selection = Color.white.opacity(0.12)
    /// Raised controls: fields, secondary buttons, pills, toasts.
    static let raised = Color(white: 0.165)
    static let raisedHover = Color(white: 0.20)
    static let shadow = Color.black.opacity(0.5)

    // Functional states, desaturated (cleaning result only).
    static let positive = Color(hex: 0x6BA38A)
    static let caution = Color(hex: 0xC9A45C)
    static let danger = Color(hex: 0xC96A63)

    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}

extension NSColor {
    static let matteWindow = NSColor(white: 0.09, alpha: 1)
}

extension View {
    /// A raised control surface: `raised` fill and a 1 pt edge, no 3D shadow.
    func raised<S: InsettableShape>(_ shape: S, strong: Bool = false) -> some View {
        background(
            shape.fill(strong ? Color.raisedHover : Color.raised)
                .overlay(shape.strokeBorder(Color.edge, lineWidth: 1))
        )
    }
}

enum Motion {
    static let standard = Animation.timingCurve(0.3, 0, 0.2, 1, duration: 0.22)
    static var hover: Animation { reduceMotion ? .easeInOut(duration: 0.15) : .easeOut(duration: 0.10) }
    static let enter = Animation.timingCurve(0.3, 0, 0.2, 1, duration: 0.22)

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// With Reduce Motion every animation becomes a 0.15 s fade.
    static func anim(_ normal: Animation) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : normal
    }
}

struct Hairline: View {
    var vertical = false
    var body: some View {
        Rectangle().fill(Color.line)
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }
}

/// Text button: `soft`, `strong` on 7 % white when hovered.
struct QuietButton: View {
    let title: String
    var size: CGFloat = TypeScale.body
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(!isEnabled ? Color.white.opacity(0.28) : (hover ? Color.strong : Color.soft))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(isEnabled && hover ? 0.07 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(Motion.hover) { hover = h } }
    }
}

/// Primary button: `strong` fill with near-black text, pure white when hovered. Never system blue.
struct RaisedButton: View {
    let title: String
    var size: CGFloat = TypeScale.body
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: action) {
            Text(title)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(Color(hex: 0x121212).opacity(isEnabled ? 1 : 0.6))
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(shape.fill(!isEnabled ? Color.strong.opacity(0.35) : (hover ? Color.white : Color.strong)))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(Motion.hover) { hover = h } }
    }
}

/// Round symbol button: top bar (32 pt, 15 pt symbol) and inline actions (22-26 pt). `soft` at
/// rest, `strong` on 10 % white when hovered.
struct IconButton: View {
    let symbol: String
    var size: CGFloat = 26
    var symbolSize: CGFloat = 12
    var weight: Font.Weight = .medium
    var rotation: Double = 0
    let label: String
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbolSize, weight: weight))
                .rotationEffect(.degrees(rotation))
                .foregroundStyle(!isEnabled ? Color.white.opacity(0.22) : (hover ? Color.strong : Color.soft))
                .frame(width: size, height: size)
                .background(Circle().fill(Color.white.opacity(isEnabled && hover ? 0.10 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .onHover { h in withAnimation(Motion.hover) { hover = h } }
    }
}

/// One spinner per zone: 11-12 pt, stroke 1.6, `soft`, one turn in 0.9 s (never the system one).
struct Spinner: View {
    var size: CGFloat = 12
    var color: Color = .soft
    @State private var turning = false

    var body: some View {
        Circle()
            .trim(from: 0.15, to: 0.85)
            .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            .frame(width: size, height: size)
            .rotationEffect(.degrees(turning ? 360 : 0))
            .onAppear {
                guard !Motion.reduceMotion else { return }
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { turning = true }
            }
    }
}

/// Tones of the small state marks. In Studio Matte only three carry colour (positive, caution,
/// error, desaturated); the others are neutral grey.
enum Cardboard: CaseIterable {
    case red, yellow, ochre, blue, plum, teal

    /// Colour of the state (dot, symbol); `soft` for the neutral tones.
    var ink: Color {
        switch self {
        case .red: .danger
        case .yellow, .ochre: .caution
        case .teal: .positive
        case .blue, .plum: .soft
        }
    }

    /// Whether the tone is a real state (gets a coloured dot).
    var isState: Bool { self != .blue && self != .plum }

    /// The pill's surface: always the matte `raised`.
    var paper: Color { .raised }
}

/// Compact matte badge: `raised` capsule, 1 pt edge, `strong` text and a small state dot.
struct CardboardPill: View {
    let text: String
    let tone: Cardboard
    var cornerRadius: CGFloat = 5

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        HStack(spacing: 5) {
            if tone.isState {
                Circle().fill(tone.ink).frame(width: 5, height: 5)
            }
            Text(text)
                .font(.system(size: TypeScale.small, weight: .medium))
                .foregroundStyle(tone.isState ? Color.strong : Color.soft)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(shape.fill(Color.raised))
        .overlay(shape.strokeBorder(Color.line, lineWidth: 1))
    }
}

/// Compact round state mark: the symbol in the state colour on a `raised` disc with a 1 pt edge.
struct CardboardDot: View {
    let symbol: String
    let tone: Cardboard
    var size: CGFloat = 17

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.48, weight: .bold))
            .foregroundStyle(tone.ink)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.raised))
            .overlay(Circle().strokeBorder(Color.line, lineWidth: 1))
    }
}

/// Neutral switch: white and greys, never the accent colour.
struct NeutralSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        Button {
            withAnimation(Motion.anim(Motion.hover)) { configuration.isOn.toggle() }
        } label: {
            ZStack(alignment: on ? .trailing : .leading) {
                Capsule()
                    .fill(on ? Color.white.opacity(0.62) : Color.well)
                    .overlay(Capsule().strokeBorder(Color.line, lineWidth: 1))
                Circle()
                    .fill(on ? Color(white: 0.10) : Color.soft)
                    .frame(width: 12, height: 12)
                    .padding(3)
            }
            .frame(width: 30, height: 18)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(on ? "On" : "Off")
    }
}

/// The scroll bar floats over the content as a bare knob (no track), whatever the system's
/// "show scroll bars" setting: a bar that takes room would narrow the table and reflow it.
struct OverlayScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ v: Probe, context: Context) { v.apply() }

    final class Probe: NSView {
        private var observers: [Any] = []
        private var styleWatch: NSKeyValueObservation?
        private weak var watched: NSScrollView?

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            apply()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let sv = enclosingScrollView else { return }
            if sv.scrollerStyle != .overlay { sv.scrollerStyle = .overlay }
            sv.autohidesScrollers = true
            if sv.hasHorizontalScroller { sv.hasHorizontalScroller = false }
            if sv.borderType != .noBorder { sv.borderType = .noBorder }
            guard watched !== sv else { return }
            watched = sv
            styleWatch = sv.observe(\.scrollerStyle, options: [.new]) { [weak self] sv, _ in
                guard sv.scrollerStyle != .overlay else { return }
                DispatchQueue.main.async { self?.apply() }
            }
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.async { self?.apply() }
            })
            if let doc = sv.documentView {
                doc.postsFrameChangedNotifications = true
                observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: doc, queue: nil) { [weak sv] _ in
                    MainActor.assumeIsolated {
                        if let sv, sv.scrollerStyle != .overlay { sv.scrollerStyle = .overlay }
                    }
                })
            }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}

extension View {
    /// Put inside a ScrollView's content: see OverlayScroller.
    func overlayScroller() -> some View { background(OverlayScroller().frame(width: 0, height: 0)) }
}
