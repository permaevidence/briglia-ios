import SwiftUI
import UIKit

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
    }
}

/// Colours taken from the mascot: chestnut coat, cream muzzle, dark hooves.
/// Used as accents on calm neutral surfaces.
enum Palette {
    static let paper = Color(light: 0xFBFAF7, dark: 0x141211)       // screen background
    static let surface = Color(light: 0xFFFFFF, dark: 0x1F1C1A)     // cards, fields
    static let sunken = Color(light: 0xF3F0EA, dark: 0x262220)      // code, quiet fills
    static let line = Color(light: 0xE7E2D9, dark: 0x322D2A)
    static let ink = Color(light: 0x211B17, dark: 0xF3EEE8)
    static let inkSoft = Color(light: 0x6F665F, dark: 0xA69D95)
    static let inkFaint = Color(light: 0xA39A92, dark: 0x6E665F)

    static let chestnut = Color(light: 0xA6532A, dark: 0xDD8D58)    // accent, Send
    static let onChestnut = Color(light: 0xFFFFFF, dark: 0x1B120C)
    static let cream = Color(light: 0xF3E7D5, dark: 0x3A2C22)       // user bubbles, mascot halo
    static let sage = Color(light: 0x5F8466, dark: 0x8DB695)
    static let stop = Color(light: 0xC0392B, dark: 0xEA6A58)        // Stop, destructive
    static let ok = Color(light: 0x4E8A5A, dark: 0x7FBF8C)
    static let warn = Color(light: 0xB7791F, dark: 0xE0A64A)
}

extension Font {
    /// Display titles: the system serif, for warmth next to the mascot.
    static func display(_ style: Font.TextStyle, weight: Font.Weight = .semibold) -> Font {
        .system(style, design: .serif).weight(weight)
    }
}

extension AssistantAccent {
    var color: Color { self == .chestnut ? Palette.chestnut : Palette.sage }
    /// The disc behind the mascot's face, so two assistants look different at a glance.
    var halo: Color { self == .chestnut ? Palette.cream : Color(light: 0xDCE8DC, dark: 0x27382B) }
}

/// The mascot's face in a circle. The ring colour tells assistants apart.
struct Avatar: View {
    var accent: AssistantAccent = .chestnut
    var size: CGFloat = 36
    var ring = false

    var body: some View {
        Image("MascotHead")
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .background(accent.halo)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(ring ? accent.color : Palette.line, lineWidth: ring ? 2 : 0.5))
            .accessibilityHidden(true)
    }
}

/// A plain card: surface colour, hairline border, no shadow.
struct Card<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.line, lineWidth: 0.5))
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    var color: Color = Palette.chestnut
    var foreground: Color = Palette.onChestnut

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(color.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(Palette.chestnut)
            .frame(maxWidth: .infinity, minHeight: 44)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

extension Date {
    var clock: String { formatted(date: .omitted, time: .shortened) }
}

func elapsed(since date: Date) -> String {
    let seconds = max(0, Int(Date().timeIntervalSince(date)))
    if seconds < 60 { return String(format: L("%d s"), seconds) }
    if seconds < 3600 { return String(format: L("%d min %d s"), seconds / 60, seconds % 60) }
    return String(format: L("%d h %d min"), seconds / 3600, (seconds % 3600) / 60)
}
