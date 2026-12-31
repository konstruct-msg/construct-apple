//
//  ConstructTheme.swift
//  Construct Messenger
//
//  Terminal design system — single source of truth.
//  iOS · macOS Desktop · TUI share the same aesthetic.
//
//
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Color Palette

extension Color {
    /// Terminal design palette. All new CT* views use these exclusively.
    /// Colors are dynamic: dark variant is the classic terminal aesthetic,
    /// light variant uses a very light gray base with dark ink.
    struct CT {
        // MARK: Backgrounds
        /// Main background. Dark: #090909 / Light: #F2F2F2
        static let bg         = Color(dark: 0x090909, light: 0xF2F2F2)
        /// Message bubble background (incoming). Dark: #333333 / Light: #E2E2E2
        static let bgMsg      = Color(dark: 0x202020, light: 0xE2E2E2)
        /// Outgoing message background. Dark: #111111 / Light: #CECECE
        static let outMsgBg   = Color(dark: 0x111111, light: 0xE9E9E9)

        // MARK: Accent
        /// Primary accent. Dark: #008CFF / Light: #0057E0.
        ///
        /// Adaptive, and it has to be: a single hex cannot clear 4.5:1 as text in both themes.
        /// #008CFF reads 5.87 on the dark background and 4.81 on a `bgMsg` card, but only 3.03 on
        /// the light background; #0057E0 is 5.45 / 4.71 on the light pair. The old #0062FF was
        /// 3.97 on dark — below the bar for text, and accent *is* text on action rows inside
        /// `CTSectionGroup`. It was also below the bar under `CTButton`'s own label, which draws
        /// in `Color.CT.bg` on this fill: 3.97 before, 5.87 now.
        ///
        /// Hue moved 294° → 280° and perceptual chroma 91.8 → 66.6. That trade is not avoidable:
        /// blue contributes 7% of luminance, so any brighter blue takes its brightness from green
        /// and red. #008CFF is the last step that still passes on a card without reading cyan.
        /// Measurements and the candidates considered: construct-docs
        /// `client/ios/NATIVE_AFFORDANCE_MIGRATION.md` §Stage 1.
        static let accent     = Color(dark: 0x008CFF, light: 0x0057E0)
        /// Pressed / hover partner of `accent`. Dark: #0077DB / Light: #0047B3.
        ///
        /// **Fill and hover only — never text.** No dim partner of this accent reaches 4.5:1 on
        /// the dark background (#0077DB peaks at 4.42), so text that used to be `accentDim` is
        /// `accent` instead.
        static let accentDim  = Color(dark: 0x0077DB, light: 0x0047B3)

        // MARK: Text
        /// Primary text. Dark: #E8E8E8 / Light: #111111
        static let text       = Color(dark: 0xE8E8E8, light: 0x111111)
        /// Timestamps, metadata, inactive. Dark: #8A8A8A / Light: #333333.
        ///
        /// The dark value was #818181, which is 5.11 on the background but **4.18 on a `bgMsg`
        /// card** — below the bar, on the surface most secondary text actually sits on. OpenMono
        /// Mono's heavier stems hid it; the system face in the chrome does not.
        static let textDim    = Color(dark: 0x8A8A8A, light: 0x333333)
        /// Text/icons inside outgoing bubbles. Dark: #FFFFFF (on #111111) /
        /// Light: #111111 (on #E9E9E9). Adaptive — never hardcode `.white` here,
        /// or it becomes unreadable on the light outgoing background.
        static let outMsgText = Color(dark: 0xFFFFFF, light: 0x111111)

        // MARK: Structure
        /// ASCII noise chars, dividers. Dark: #1E1E1E / Light: #C8C8C8
        static let noise      = Color(dark: 0x1E1E1E, light: 0xC8C8C8)
        /// Destructive actions: #DC3C3C (unchanged)
        static let danger     = Color(hex: 0xDC3C3C)

        // MARK: Status
        /// Connected and holding: the connection dot and the network status. Dark: #30D158 /
        /// Light: #248A3D — the platform's green and its high-contrast variant, since a status is
        /// the platform's to colour. The light value is the accessible one because a dot on #F2F2F2
        /// needs 3:1 and #34C759 gives about 2.0 (#248A3D: 3.9). **Status only — never a control or text.**
        static let online     = Color(dark: 0x30D158, light: 0x248A3D)
        /// The delivered tick on an outgoing message: a status, so the same green as `online`.
        /// Named apart as on Android (`delivered`), where the two already differ in use.
        static let delivered  = online

        // MARK: Over media
        /// On a camera picture or a photo the theme's ground is not underneath, so these do not
        /// follow dark/light: they are for whatever the picture is. Call screens, the media
        /// viewer, play and download overlays (TODO 122).
        /// Text and symbols over a picture.
        static let onMedia        = Color.white
        /// Secondary text over a picture (a status under a name).
        static let onMediaDim     = Color.white.opacity(0.8)
        /// The gradient or veil that keeps text over a picture readable.
        static let mediaScrim     = Color.black.opacity(0.45)
        /// A round control's fill over a picture, off state.
        static let mediaControl   = Color.white.opacity(0.14)
        /// The same control on — inverted, as in FaceTime: the unusual state stands out.
        static let mediaControlOn = Color.white
        /// The answer button of an incoming call: the platform's green, a control by convention.
        static let answer         = Color(hex: 0x30D158)
        /// What a picture sits on before it loads, and around it in the viewer.
        static let mediaGround    = Color.black
        /// A small label or button pinned over a picture (duration, download, close).
        static let mediaBadge     = Color.black.opacity(0.55)

        /// Text and symbols on a filled control (accent, danger, answer) — white in both themes.
        static let onFill         = Color.white

        // MARK: Paper
        /// A QR code is read by a camera, so it is black on white in both themes. The black is
        /// the `CIQRCodeGenerator` image itself (`QRCodeGenerator`); this is the margin around it.
        static let qrPaper        = Color.white

        // MARK: Caution
        /// Something the person should weigh before going on — a contact at risk, a flood, a phrase
        /// shown on screen. Not an error (`danger`) and not a status. The platform's orange, as it
        /// was at each site before it had a name (2026-10-19).
        static let warning        = Color.orange
        /// Debug-only surfaces (`#if DEBUG`, diagnostics). Same orange as `warning` today; named
        /// apart so the two can part without a search through every site.
        static let debug          = Color.orange
    }
}

// MARK: - Dynamic color helper (dark/light)

private extension Color {
    /// Creates a `Color` from a 24-bit RGB hex value.
    init(rgb hex: UInt32) {
        self.init(
            red:   Double((hex >> 16) & 0xff) / 255,
            green: Double((hex >>  8) & 0xff) / 255,
            blue:  Double( hex        & 0xff) / 255
        )
    }

    /// Creates a `Color` that adapts to the system's user interface style.
    /// - Parameters:
    ///   - dark:  24-bit RGB hex used in dark mode (e.g. `0x090909`)
    ///   - light: 24-bit RGB hex used in light mode (e.g. `0xF2F2F2`)
    init(dark: UInt32, light: UInt32) {
        #if os(iOS)
        self.init(uiColor: UIColor(dynamicProvider: { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(rgb: dark)
                : UIColor(rgb: light)
        }))
        #else
        // macOS: honour the effective appearance of the current NSApp
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(rgb: dark)
                : NSColor(rgb: light)
        })
        #endif
    }
}

#if os(iOS)
private extension UIColor {
    convenience init(rgb hex: UInt32) {
        self.init(
            red:   CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >>  8) & 0xff) / 255,
            blue:  CGFloat( hex        & 0xff) / 255,
            alpha: 1
        )
    }
}
#else
private extension NSColor {
    convenience init(rgb hex: UInt32) {
        self.init(
            red:   CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >>  8) & 0xff) / 255,
            blue:  CGFloat( hex        & 0xff) / 255,
            alpha: 1
        )
    }
}
#endif

// MARK: - Typography

/// Thin wrapper around ConstructFont so CT* views need no direct dependency on UIConstants.
enum CTFont {
    // The pre-split names `regular` / `medium` / `bold` (fixed size, no Dynamic Type) are gone
    // since 2026-10-06, when the last call site moved to a role (TODO 122). Chrome is `ui` or a
    // role, machine output is `mono`.

    // MARK: - The chrome / technical split

    /// Chrome: nav bars, labels, section headers, buttons — anything a person reads to operate
    /// the app rather than to read machine output.
    ///
    /// Monospace, and it scales: `relativeTo` carries Apple's Dynamic Type curve while the size
    /// stays ours. Our scale sits below Apple's defaults on purpose — density is the identity —
    /// so the pair is "our size, their curve", not "their size".
    ///
    /// The chrome was the system face for one day (2026-09-20 → 21). Seen on a device the
    /// monospace chrome was the identity worth keeping, and the reader's text is where the
    /// system face belongs — `message` below. `ui` and `mono` resolve to the same family today;
    /// the split stays because it says *why* a site is monospace, and because it is what lets
    /// the chrome move again without the fingerprints moving with it.
    ///
    /// Do not hand-roll `.system(…)` at a call site — use this, or a role below.
    static func ui(
        _ size: CGFloat,
        weight: Font.Weight = .regular,
        relativeTo: Font.TextStyle? = nil
    ) -> Font {
        ConstructFont.mono(size, weight: weight, relativeTo: relativeTo ?? inferredStyle(for: size))
    }

    /// The Dynamic Type curve a bare size should follow when the call site names none.
    /// Bands, not a table: what matters is that 13pt scales like a footnote and 48pt like a
    /// large title, not that every size has its own entry.
    private static func inferredStyle(for size: CGFloat) -> Font.TextStyle {
        switch size {
        case ..<12:  return .caption2
        case ..<13:  return .caption
        case ..<15:  return .footnote
        case ..<18:  return .headline
        case ..<28:  return .title3
        default:     return .largeTitle
        }
    }

    // MARK: - Roles

    // The chrome's type scale as names. 685 call sites used 38 (weight, size) pairs and eleven
    // of them covered 90%; these are those pairs, so that a change to "what body text is"
    // happens here once. A role keeps the size it replaced — the migration onto it is a
    // rename, not a redesign. Sizes not in this list are `ui(size, weight:)` directly.
    //
    // `.mono` is deliberately absent: monospace is `CTFont.mono(size)` at the site, because it
    // is a decision about the content (this is a fingerprint) rather than a slot in the scale.

    /// Screen and sheet titles. Was `bold(18)`.
    static var title: Font        { ui(18, weight: .bold, relativeTo: .title3) }
    /// Section titles and emphasised labels. Was `bold(14)`.
    static var headline: Font     { ui(14, weight: .bold, relativeTo: .headline) }
    /// Row labels and the ordinary text of the chrome. Was `regular(13)` — 208 sites.
    static var body: Font         { ui(13, relativeTo: .footnote) }
    /// Body with emphasis. Was `bold(13)`.
    static var bodyEmphasis: Font { ui(13, weight: .bold, relativeTo: .footnote) }
    /// Row values, secondary lines. Was `regular(12)`.
    static var secondary: Font    { ui(12, relativeTo: .caption) }
    /// Captions, timestamps, footers. Was `regular(11)` — 135 sites.
    static var caption: Font      { ui(11, relativeTo: .caption2) }
    /// The smallest text the chrome sets. Was `regular(10)`.
    static var micro: Font        { ui(10, relativeTo: .caption2) }
    /// Chips and tiny tags. Was `bold(11)`.
    static var badge: Font        { ui(11, weight: .bold, relativeTo: .caption2) }

    /// Technical content: hex ids, fingerprints, safety numbers, device ids, counters, logs,
    /// diagnostics. Monospace here is a decision about what the content *is*, not a house style —
    /// it is what makes a fingerprint stay a fingerprint whatever the chrome around it is set in.
    static func mono(
        _ size: CGFloat,
        weight: Font.Weight = .regular,
        relativeTo: Font.TextStyle? = nil
    ) -> Font {
        ConstructFont.mono(size, weight: weight, relativeTo: relativeTo)
    }

    // MARK: - Message body

    /// The text of a message — in a bubble, and in the composer that produces it.
    ///
    /// The only font in the app the reader chooses, and the scope is the point. `ui` sets
    /// everything: nav bars, `> TITLE` headers, badges, separators. A preference read there would
    /// turn the whole product into a different product, and that is not what anyone asked for.
    /// Monospace is the language of the **chrome**; what a person writes and reads is content, and
    /// its typeface belongs to them — which is why the default here is the system face, the one
    /// the OS's own reading and accessibility settings are tuned for.
    ///
    /// The composer follows the bubble deliberately: typing in one face and watching it land in
    /// another is a mismatch on every single send.
    ///
    /// Note that "always OpenMono" was never quite true where it mattered most — the family
    /// ships no CJK glyphs, so Japanese has always been rendered in a substituted face inside
    /// bubbles. This makes a choice out of what was already a fallback.
    ///
    /// Both faces scale with the `.body` curve: a person who enlarged text at the OS level gets
    /// it here whichever face they picked.
    ///
    /// A view sets it with `.messageFont()`, which follows the choice while the text is on screen.
    static func message(_ size: CGFloat, style: ChatTextPreference.Style = .current) -> Font {
        let base = size * style.sizeMultiplier
        switch style.face {
        case .system: return .system(size: ConstructFont.scaled(base, relativeTo: .body), weight: .regular)
        case .mono:   return ConstructFont.mono(base, weight: .regular, relativeTo: .body)
        }
    }

    #if os(macOS)
    /// `message(_:style:)` for text AppKit lays out (`SelectableMessageText`).
    static func messagePlatformFont(_ size: CGFloat, style: ChatTextPreference.Style) -> NSFont {
        let base = size * style.sizeMultiplier
        switch style.face {
        case .system: return .systemFont(ofSize: base)
        case .mono:   return NSFont(name: "OpenMono-Regular", size: base) ?? .monospacedSystemFont(ofSize: base, weight: .regular)
        }
    }
    #endif
}

/// What the reader chose for message text: which face, and how large.
///
/// Read from `UserDefaults` in one place, `Style.current`; `@AppStorage` in the settings screen
/// writes the same keys. Views take it through `.messageFont()`. A screen that stays open beside
/// Settings — the Mac's chat — puts the choice into the environment, and its text changes at once;
/// elsewhere the value is read when the screen is drawn.
enum ChatTextPreference {

    enum Face: String, CaseIterable {
        /// The platform's own text face — the default. It is what the OS's reading and
        /// accessibility settings are tuned for, and message text is the reader's, not ours.
        case system
        /// The chrome's monospace, for a person who wants the whole screen in one voice.
        case mono
    }

    static let faceKey = "chatTextFace"
    static let sizeKey = "textSize"

    /// `.system` unless the reader said otherwise. Was `.mono` until 2026-09-21; a stored value
    /// wins either way, so a person who had already chosen keeps their choice.
    static let defaultFace: Face = .system

    static var face: Face {
        Face(rawValue: UserDefaults.standard.string(forKey: faceKey) ?? "") ?? defaultFace
    }

    /// Multiplier for the base message size.
    ///
    /// The `textSize` control has been in Appearance since the settings screen was written and
    /// nothing has ever read it — the bubble used a hard-coded 15. It is wired here rather than
    /// left for later because the two settings are one question ("can I read this comfortably")
    /// and shipping a second control beside a dead one would be the wrong half of an apology.
    static var sizeMultiplier: CGFloat {
        sizeMultiplier(for: UserDefaults.standard.string(forKey: sizeKey))
    }

    static func sizeMultiplier(for size: String?) -> CGFloat {
        switch size {
        case "compact": return 0.88
        case "large":   return 1.18
        default:        return 1.0
        }
    }

    /// Both answers together.
    struct Style: Equatable {
        var face: Face
        var sizeMultiplier: CGFloat

        static var current: Style {
            Style(face: ChatTextPreference.face, sizeMultiplier: ChatTextPreference.sizeMultiplier)
        }
    }
}

// MARK: - Corner Radii

/// Canonical corner radii. Prefer these over magic numbers.
///
/// | Token   | Value | Use |
/// |---------|-------|-----|
/// | badge   | 6     | Unread counts, tiny tags |
/// | card    | 8     | Settings groups, form fields, toasts, QR frames |
/// | control | 10    | CTButton, text message bubbles, small interactive surfaces |
/// | pill    | 999   | Full capsule ends — floating glass, circular peers, voice chrome |
///
/// **Do not invent 16 / 18 / 22** for “almost pill” — that is how the composer
/// circle vs field mismatch happened. Floating glass always uses `pill`.
enum CTRadius {
    static let badge: CGFloat = 6
    static let card: CGFloat = 8
    static let control: CGFloat = 10
    /// Large enough that any reasonable height becomes a true stadium/capsule.
    static let pill: CGFloat = 999
}

/// Continuous rounded rectangles keyed by ``CTRadius`` (preferred clip/overlay shapes).
enum CTShape {
    static func badge(style: RoundedCornerStyle = .continuous) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: CTRadius.badge, style: style)
    }
    static func card(style: RoundedCornerStyle = .continuous) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: CTRadius.card, style: style)
    }
    static func control(style: RoundedCornerStyle = .continuous) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: CTRadius.control, style: style)
    }
    static func pill(style: RoundedCornerStyle = .continuous) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: CTRadius.pill, style: style)
    }
}

// MARK: - Layout Constants

/// Canonical sizing tokens for nav bars, action icons, content rows, and composer chrome.
///
/// All icon sizes are derived from the line height of 13 pt bold chrome text (~16 pt) so that
/// a nav bar containing only an SF Symbol is the same height as one containing text.
enum CTLayout {
    /// Horizontal edge inset shared by nav bars, section headers, and content rows.
    static let edgePad: CGFloat = CTSpace.m

    /// Vertical padding for navigation bar rows.
    static let navVPad: CGFloat = 11

    /// Fixed height for every navigation bar. Using frame(height:) instead of
    /// padding ensures the title sits at the same absolute vertical position
    /// regardless of whether the bar has a back button, trailing icon, or text only.
    static let navBarHeight: CGFloat = 44

    /// Circular call control (mute / speaker / secondary).
    static let callControlSize: CGFloat = 56

    /// Hang-up control diameter (slightly larger than secondary controls).
    static let callEndSize: CGFloat = 64

    // MARK: Controls & spacing

    /// Composer family: attach, send, mic, scroll-to-bottom peer height.
    static let controlHeight: CGFloat = 42

    /// Minimum tappable side length (Apple HIG).
    static let hitTarget: CGFloat = 44

    /// Gap between related floating chrome pieces (attach ↔ field).
    static let chromeGap: CGFloat = 10

    /// Vertical gap before a settings section header / between major blocks.
    static let sectionGap: CGFloat = CTSpace.l

    /// Tight inset inside cards / preview chips.
    static let inlinePad: CGFloat = CTSpace.s

    /// Above and below a settings section's title. The Mac's window has the room, and its rows are
    /// shorter than a phone's, so the sections need more between them to read apart.
    #if os(macOS)
    static let sectionTitleTop: CGFloat = CTSpace.xl
    static let sectionTitleBottom: CGFloat = CTSpace.s
    #else
    static let sectionTitleTop: CGFloat = CTSpace.l
    static let sectionTitleBottom: CGFloat = CTSpace.xs
    #endif
}

/// SF Symbol sizes (TODO 122). Before this scale existed, 157 call sites wrote
/// `.font(.system(size: n))` beside an `Image(systemName:)`, with twenty different values from
/// 9 to 64. A symbol takes its size from here, through `CTIcon.font(_:weight:)`; a size between two
/// steps rounds to the nearer one.
enum CTIcon {
    /// Beside caption text: badges, inline status, a lock on a row (was 9–13).
    static let caption: CGFloat = 12
    /// In a list row or beside body text (was 14–17).
    static let row: CGFloat = 16
    /// Nav-bar actions: QR, search, dismiss (was 18–20).
    static let nav: CGFloat = 20
    /// An elevated nav action, the chat header's button (22).
    static let navLg: CGFloat = 22
    /// Inside a round control: call buttons, the media viewer's bar (24–26).
    static let control: CGFloat = 24
    /// Over media: play, download, retry on a bubble (28–34).
    static let overlay: CGFloat = 32
    /// An empty state or a screen's one symbol (48–64).
    static let hero: CGFloat = 48

    static func font(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight)
    }
}

/// Spacing (TODO 122): padding and stack spacing take a step, not a number. Six steps cover what
/// the layout uses; the `CTLayout` insets are named members of this scale.
enum CTSpace {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

// MARK: - Cross-platform helpers

extension Color {
    /// System background color — `systemBackground` on iOS, `windowBackgroundColor` on macOS.
    static var platformBackground: Color {
        #if os(iOS)
        Color(.systemBackground)
        #else
        Color(.windowBackgroundColor)
        #endif
    }
}

// MARK: - Symbol Table

enum CTSymbol {

    // Separators — call as functions for custom length
    static func thin(_ count: Int = 25)  -> String { String(repeating: "- ", count: count) }
    static func thick(_ count: Int = 25) -> String { String(repeating: "= ", count: count) }
}

// MARK: - CTRowIcon

/// A fixed-width icon column for use in list rows (settings, devices, etc).
/// Handles the lineLimit + fixedSize + frame pattern that prevents CT bracket
/// symbols from wrapping across lines in narrow containers.
///
/// Usage:
///   CTRowIcon(CTSymbol.biometric)
///   CTRowIcon(CTSymbol.key, color: .CT.accent)
///   CTRowIcon(sf: "moon.fill", color: .CT.accent)   // SF Symbol variant
struct CTRowIcon: View {
    private enum Content {
        case ascii(String)
        case sfSymbol(String)
    }

    private let content: Content
    var color: Color  = Color.CT.textDim
    var size: CGFloat = 14

    // ASCII / CTSymbol init
    init(_ symbol: String, color: Color = Color.CT.textDim, size: CGFloat = 14) {
        self.content = .ascii(symbol)
        self.color   = color
        self.size    = size
    }

    // SF Symbol init
    init(sf symbolName: String, color: Color = Color.CT.textDim, size: CGFloat = 16) {
        self.content = .sfSymbol(symbolName)
        self.color   = color
        self.size    = size
    }

    var body: some View {
        Group {
            switch content {
            case .ascii(let symbol):
                Text(symbol)
                    .font(CTFont.mono(size, weight: .bold))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .fixedSize()
            case .sfSymbol(let name):
                Image(systemName: name)
                    .font(.system(size: size, weight: .medium))
                    .foregroundStyle(color)
            }
        }
        .frame(minWidth: 36, alignment: .leading)
    }
}


// MARK: - Avatar sizes

/// Every avatar is one of these (TODO 130). Each screen used to pick its own number — 28, 36, 40,
/// 44, 52, 56, 72, 80, 96, 100 — so the same person changed size from screen to screen.
enum CTAvatarSize {
    /// Inside a bar's button (the Desktop chat toolbar).
    static let bar: CGFloat = 26
    /// A secondary row (the Desktop mini call bar).
    static let compact: CGFloat = 32
    /// A list row: chats, recents, people, requests.
    static let row: CGFloat = 40
    /// The person at the top of a card: the settings profile row, a shared profile.
    static let header: CGFloat = 56
    /// The one person a screen is about: a contact profile, the account, a call.
    static let hero: CGFloat = 96
}

// MARK: - CTHexAvatar

struct CTHexAvatar: View {
    var initials: String
    var image: Image? = nil
    var size: CGFloat = CTAvatarSize.row
    /// Seed for deterministic color (pass userId or username). Defaults to initials.
    var colorSeed: String? = nil

    private var accentColor: Color {
        Color.hexagonAccent(for: colorSeed ?? initials)
    }

    var body: some View {
        ZStack {
            if let image {
                image
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                Circle()
                    .stroke(accentColor, lineWidth: 1)
            } else {
                IdenticonView(seed: colorSeed ?? initials)
                    .clipShape(Circle())
                Circle()
                    .stroke(accentColor, lineWidth: 1)
            }
        }
        .frame(width: size, height: size)
        // The dots take no taps and nothing is behind them, so the circle says what does.
        .contentShape(Circle())
    }
}

// MARK: - ASCII Noise Background

private let _ctNoiseChars: [Character] = [
    "@", "%", "#", "+", "-", "=", ":", ".", "*", "/", "\\", "(", ")", "|", "~", "^", "<", ">"
]

private struct _CTNoiseRNG {
    var state: Int
    init(seed: Int) { state = seed }
    mutating func next() -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return abs(state) % _ctNoiseChars.count
    }
}

/// Fullscreen ASCII noise texture layer. Place behind content with `.ignoresSafeArea()`.
/// Use via `.ctBackground()` modifier instead of composing manually.
struct CTNoise: View {
    var rows: Int    = 40
    var cols: Int    = 22
    var opacity: Double = 0.10

    private let grid: [[Character]]

    init(rows: Int = 40, cols: Int = 22, opacity: Double = 0.10) {
        self.rows    = rows
        self.cols    = cols
        self.opacity = opacity
        var rng = _CTNoiseRNG(seed: 42)
        grid = (0..<rows).map { _ in (0..<cols).map { _ in _ctNoiseChars[rng.next()] } }
    }

    var body: some View {
        GeometryReader { geo in
            let cw = geo.size.width  / CGFloat(cols)
            let ch = geo.size.height / CGFloat(rows)
            Canvas { ctx, _ in
                ctx.opacity = opacity
                for r in 0..<rows {
                    for c in 0..<cols {
                        ctx.draw(
                            Text(String(grid[r][c]))
                                .font(CTFont.mono(10))
                                .foregroundColor(Color.CT.noise),
                            at: CGPoint(x: CGFloat(c) * cw, y: CGFloat(r) * ch),
                            anchor: .topLeading
                        )
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Separators

// MARK: - Separator

struct CTSep: View {
    enum Style { case thin, thick }
    var style: Style = .thin

    var body: some View {
        Text(style == .thin ? CTSymbol.thin() : CTSymbol.thick())
            .font(CTFont.mono(10))
            .foregroundColor(Color.CT.noise)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
    }
}

// MARK: - Section Group

/// Rounded card container for settings sections that use the flat CTSettingsRow pattern.
/// Wraps rows in a subtle elevated background with ``CTRadius.card``.
/// Usage: wrap the rows of one section (not the CTSettingsSectionHeader) in CTSectionGroup { ... }
/// Remove CTSep(style: .thick) between sections — CTSettingsSectionHeader's top pad provides the gap.
struct CTSectionGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(Color.CT.outMsgBg)
        .clipShape(CTShape.card())
        .overlay(CTShape.card().stroke(Color.CT.noise, lineWidth: 0.5))
        .padding(.horizontal, CTLayout.edgePad)
    }
}

/// The note under a card: what the rows above it do, in the dim caption face. One component so
/// every screen sets it the same way (TODO 130) — each used to carry its own copy with its own
/// padding.
struct CTSectionFooter: View {
    let key: String
    /// Dim by default; the danger colour where the note is a warning about the rows above.
    var color: Color = Color.CT.textDim

    init(_ key: String, color: Color = Color.CT.textDim) {
        self.key = key
        self.color = color
    }

    var body: some View {
        Text(LocalizedStringKey(key))
            .font(CTFont.caption)
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, CTLayout.edgePad + CTLayout.inlinePad)
            .padding(.top, CTLayout.inlinePad / 2)
    }
}

// MARK: - System Message  (> text)

// MARK: - Search Bar

/// Unified search field for list, chat, and graph search.
/// Keeps the CT palette, but uses a familiar platform search-field shape.
///
/// Usage:
///   CTSearchBar(text: $searchQuery)
///   CTSearchBar(text: $searchText, placeholder: LocalizedStringKey("search_prompt"))
struct CTSearchBar: View {
    @Binding var text: String
    var placeholder: LocalizedStringKey = "search_prompt"
    var focused: FocusState<Bool>.Binding? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .regular))
                .foregroundColor(Color.CT.textDim)

            TextField("", text: $text,
                      prompt: Text(placeholder)
                        .font(CTFont.body)
                        .foregroundColor(Color.CT.textDim))
                .font(CTFont.body)
                .foregroundColor(Color.CT.text)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                #endif
                #if os(macOS)
                .textFieldStyle(.plain)
                #endif
                .applyOptionalFocus(focused)
                .tint(Color.CT.accent)

            if !text.isEmpty {
                Button {
                    text = ""
                    // Drop keyboard when clearing — otherwise focus can stick with no dismiss path.
                    focused?.wrappedValue = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(Color.CT.textDim)
                }
                .accessibilityLabel(Text(LocalizedStringKey("local_name_clear")))
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(.ultraThinMaterial)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(.white.opacity(0.15), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.15), radius: 10, x: 0, y: 10)
    }
}


struct CTSystemMessage: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Text(">")
                .font(CTFont.mono(12, weight: .bold))
                .foregroundColor(Color.CT.accent)
            Text(text)
                .font(CTFont.secondary)
                .foregroundColor(Color.CT.accent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
    }
}

// MARK: - Status Badge

/// Semantic status states, replacing the legacy `[ok]` / `[err]` / `[~]` text tokens.
/// Each maps to an SF Symbol + semantic colour so state reads instantly (see design
/// doctrine: terminal glyphs are decorative-only). Render with `CTStatusBadge`.
enum CTStatus {
    case ok        // healthy / connected / authorized   ([ok], [✓])
    case error     // failed / denied                    ([err], [✗])
    case warning   // degraded / needs attention         ([!], [⚠])
    case on        // feature enabled                     ([on], [⊙])
    case off       // feature disabled                    ([off], [ ])
    case busy      // in progress / scheduled / cooldown ([~])
    case unknown   // not determined / no data            ([?], [–])

    var symbol: String {
        switch self {
        case .ok:      return "checkmark.circle.fill"
        case .error:   return "exclamationmark.triangle.fill"
        case .warning: return "exclamationmark.circle.fill"
        case .on:      return "checkmark.circle.fill"
        case .off:     return "circle"
        case .busy:    return "arrow.triangle.2.circlepath"
        case .unknown: return "questionmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .ok:      return Color.CT.accent
        case .error:   return Color.CT.danger
        case .warning: return .orange
        case .on:      return Color.CT.accentDim
        case .off:     return Color.CT.textDim
        case .busy:    return Color.CT.textDim
        case .unknown: return Color.CT.textDim
        }
    }
}

/// Trailing/leading status indicator: SF Symbol in the status's semantic colour.
struct CTStatusBadge: View {
    let status: CTStatus
    var size: CGFloat = 14

    var body: some View {
        Image(systemName: status.symbol)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(status.color)
            .accessibilityHidden(true)
    }
}

/// Compact orange **BETA** chip for Debug and Beta (`INTERNAL_TOOLS`) builds.
/// Renders nothing on App Store Release so production stays clean.
struct CTBetaBadge: View {
    var compact: Bool = false

    var body: some View {
        if AppConstants.isNonProductionBuild {
            Text(NSLocalizedString("build_channel_beta", comment: "").uppercased())
                .font(CTFont.ui(compact ? 9 : 10, weight: .bold))
                .tracking(compact ? 1.5 : 2)
                .foregroundStyle(.orange)
                .padding(.horizontal, compact ? 5 : 7)
                .padding(.vertical, compact ? 2 : 3)
                .overlay(
                    RoundedRectangle(cornerRadius: CTRadius.badge, style: .continuous)
                        .stroke(Color.orange.opacity(0.55), lineWidth: 1)
                )
                .accessibilityLabel(Text(NSLocalizedString("build_channel_beta_a11y", comment: "")))
        }
    }
}

// MARK: - Settings Components

struct CTSettingsSectionHeader: View {
    let title: String
    var color: Color = Color.CT.accentDim

    var body: some View {
        HStack(spacing: 6) {
            Text(">")
                .font(CTFont.mono(11, weight: .bold))
                .foregroundColor(color)
            Text(title.uppercased())
                .font(CTFont.badge)
                .foregroundColor(color)
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.top, CTLayout.sectionTitleTop)
        .padding(.bottom, CTLayout.sectionTitleBottom)
    }
}

struct CTSettingsRow: View {
    /// Where the hairline between two rows starts: past the row's leading pad (12) and its icon
    /// column (28 + 4), so it lines up under the label, as a system list's separator does.
    static let dividerIndent: CGFloat = 44

    // The Mac's rows are the pointer's size and one weight.
    #if os(macOS)
    private static var labelFont: Font { CTFont.body }
    private static let verticalPadding: CGFloat = CTSpace.m
    #else
    private static var labelFont: Font { CTFont.headline }
    private static let verticalPadding: CGFloat = 18
    #endif

    let label: String
    /// Optional trailing value text (detail). Empty = no value shown.
    var value: String       = ""
    /// Optional trailing status indicator (SF Symbol badge), shown after `value`.
    var status: CTStatus?   = nil
    var icon: String?       = nil
    var labelColor: Color   = Color.CT.text
    var valueColor: Color   = Color.CT.text
    var isAction: Bool      = false
    var isDestructive: Bool = false
    var disclosure: Bool    = false

    private var hasTrailingContent: Bool { !value.isEmpty || status != nil }

    var body: some View {
        HStack(spacing: 0) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundColor(isDestructive ? Color.CT.danger : labelColor)
                    .frame(width: 28, alignment: .center)
                    .padding(.trailing, 4)
            }
            // Label may shrink; trailing value keeps one line (fingerprints, status).
            Text(label)
                .font(Self.labelFont)
                .foregroundColor(isDestructive ? Color.CT.danger : labelColor)
                .lineLimit(1)
                .layoutPriority(0)
            Spacer(minLength: 8)
            if !value.isEmpty {
                Text(value)
                    .font(isAction ? CTFont.bodyEmphasis : CTFont.body)
                    .foregroundColor(
                        isDestructive ? Color.CT.danger :
                        isAction      ? Color.CT.accent : valueColor
                    )
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .layoutPriority(1)
            }
            if let status {
                CTStatusBadge(status: status)
                    .padding(.leading, value.isEmpty ? 0 : 6)
            }
            if disclosure {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(isDestructive ? Color.CT.danger : Color.CT.textDim)
                    .padding(.leading, hasTrailingContent ? 6 : 0)
            }
        }
        .padding(.horizontal, 12)
        // A system list row's height: at 9 the rows of the settings root sat ~36pt apart, tighter
        // than every toggle row beside them (edgePad around the switch).
        .padding(.vertical, Self.verticalPadding)
        .frame(maxWidth: .infinity, minHeight: CTLayout.hitTarget, alignment: .leading)
        .contentShape(Rectangle())
    }
}

// MARK: - Text Field

struct CTTextField: View {
    let placeholder: String
    @Binding var text: String
    var isSecure: Bool = false
    var alignment: TextAlignment = .leading

    var body: some View {
        Group {
            if isSecure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
            }
        }
        .font(CTFont.ui(14))
        .foregroundColor(Color.CT.text)
        .multilineTextAlignment(alignment)
        .ctInputChrome(.standard)
        #if os(macOS)
        .textFieldStyle(.plain)
        #endif
    }
}

// MARK: - Button

/// The three roles a full-width action button can have — the one set every screen draws from
/// (TODO 130, owner 2026-10-08), instead of each wizard drawing its own.
enum CTButtonRole {
    /// The step forward: accent fill.
    case primary
    /// An action beside the step — copy, try again: accent outline, no fill.
    case secondary
    /// Something that destroys or replaces data: danger fill.
    case destructive
}

/// The look of a `CTButtonRole`, as a `ButtonStyle` so a `ShareLink` or a `Menu` can wear it too.
struct CTButtonStyle: ButtonStyle {
    var role: CTButtonRole = .primary
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(CTFont.bodyEmphasis)
            .foregroundColor(foreground)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(background)
            .clipShape(CTShape.control())
            .overlay(CTShape.control().stroke(stroke, lineWidth: role == .secondary ? 1 : 0.5))
            // A clear fill takes no taps: without this a secondary button answers on its words only.
            .contentShape(CTShape.control())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }

    private var foreground: Color {
        guard isEnabled else { return Color.CT.textDim }
        switch role {
        case .primary: return Color.CT.bg
        case .secondary: return Color.CT.accent
        case .destructive: return .white
        }
    }

    private var background: Color {
        switch (role, isEnabled) {
        case (.secondary, _): return .clear
        case (_, false): return Color(dark: 0x1C1C1C, light: 0xD8D8D8)
        case (.primary, true): return Color.CT.accent
        case (.destructive, true): return Color.CT.danger
        }
    }

    private var stroke: Color {
        switch (role, isEnabled) {
        case (.secondary, true): return Color.CT.accent.opacity(0.6)
        case (_, false): return Color.CT.noise
        default: return .clear
        }
    }
}

struct CTButton: View {
    let label: String
    /// An SF Symbol before the label, for an action the symbol names on its own (the QR of an
    /// invite).
    var systemImage: String?
    var role: CTButtonRole = .primary
    var isEnabled: Bool = true
    /// Work under way: a spinner beside the label, and the button holds still.
    var isLoading: Bool = false
    let action: () -> Void

    init(
        label: String,
        systemImage: String? = nil,
        role: CTButtonRole = .primary,
        isEnabled: Bool = true,
        isLoading: Bool = false,
        action: @escaping () -> Void
    ) {
        self.label = label
        self.systemImage = systemImage
        self.role = role
        self.isEnabled = isEnabled
        self.isLoading = isLoading
        self.action = action
    }

    /// The pre-role spelling, kept for its call sites.
    init(label: String, isEnabled: Bool = true, isDestructive: Bool, action: @escaping () -> Void) {
        self.init(label: label, role: isDestructive ? .destructive : .primary, isEnabled: isEnabled, action: action)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: CTLayout.inlinePad) {
                if isLoading { ProgressView().tint(Color.CT.textDim) }
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(CTIcon.font(CTIcon.row, weight: .semibold))
                        .accessibilityHidden(true)
                }
                Text(label)
            }
        }
        .buttonStyle(CTButtonStyle(role: role))
        .disabled(!isEnabled || isLoading)
    }
}

// MARK: - CT Background View (adapts noise opacity to theme)

private struct _CTBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Color.CT.bg.ignoresSafeArea()
            // Lower noise opacity in light mode so characters remain barely visible.
            CTNoise(opacity: colorScheme == .dark ? 0.10 : 0.06).ignoresSafeArea()
        }
    }
}

// MARK: - View Extensions

extension View {

    /// Wraps view in terminal background: theme-appropriate fill + ASCII noise.
    func ctBackground() -> some View {
        self.background(_CTBackground())
    }

    /// 0.5pt separator line on the bottom edge of the view's background.
    func ctBorderBottom() -> some View {
        background(
            ZStack(alignment: .bottom) {
                Color.CT.bg
                Rectangle()
                    .frame(height: 0.5)
                    .foregroundColor(Color.CT.noise)
            }
        )
    }

    /// 0.5pt separator line on the top edge of the view's background.
    func ctBorderTop() -> some View {
        background(
            ZStack(alignment: .top) {
                Color.CT.bg
                Rectangle()
                    .frame(height: 0.5)
                    .foregroundColor(Color.CT.noise)
            }
        )
    }

    /// Wraps text content in a terminal-style highlighted block (no border radius).
    /// Outgoing → accent blue background. Incoming → dark background + thin border.
    func ctMessageBlock(outgoing: Bool) -> some View {
        self
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(outgoing ? Color.CT.accent : Color.CT.bgMsg)
            .clipShape(Rectangle())
            .overlay(
                Group {
                    if !outgoing {
                        Rectangle().stroke(Color.CT.noise, lineWidth: 0.5)
                    }
                }
            )
    }

    /// Flat 0.5pt noise-coloured border with no padding. Use after setting your own background.
    func ctNoiseBorder() -> some View {
        self
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.CT.noise, lineWidth: 0.5))
    }

    /// Reusable floating glass capsule for bars, inputs, FABs (Apple capsulization).
    /// Default radius is ``CTRadius.pill`` so peers of a circle (attach, scroll FAB)
    /// always match — do not pass 18/22 “almost pill” values.
    func glassCapsule(cornerRadius: CGFloat = CTRadius.pill) -> some View {
        self
            .background(.ultraThinMaterial)
            .background(Color.CT.bg.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.CT.noise.opacity(0.5), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }

    func ctInputChrome(
        _ style: CTInputChromeStyle = .standard,
        strokeColor: Color? = nil
    ) -> some View {
        modifier(
            CTInputChromeModifier(
                style: style,
                strokeColor: strokeColor ?? style.defaultStrokeColor
            )
        )
    }
}

private extension View {
    @ViewBuilder
    func applyOptionalFocus(_ focused: FocusState<Bool>.Binding?) -> some View {
        if let focused {
            self.focused(focused)
        } else {
            self
        }
    }
}

enum CTInputChromeStyle {
    case standard
    case compact

    fileprivate var horizontalPadding: CGFloat {
        switch self {
        case .standard: return 12
        case .compact: return 10
        }
    }

    fileprivate var verticalPadding: CGFloat {
        switch self {
        case .standard: return 11
        case .compact: return 8
        }
    }

    fileprivate var cornerRadius: CGFloat {
        // Form fields use card radius (solid bgMsg), not floating glass pill.
        CTRadius.card
    }

    fileprivate var defaultStrokeColor: Color {
        Color.CT.noise
    }
}

private struct CTInputChromeModifier: ViewModifier {
    let style: CTInputChromeStyle
    let strokeColor: Color

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, style.horizontalPadding)
            .padding(.vertical, style.verticalPadding)
            .background(Color.CT.bgMsg)
            .clipShape(RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous)
                    .stroke(strokeColor, lineWidth: 0.5)
            )
    }
}
