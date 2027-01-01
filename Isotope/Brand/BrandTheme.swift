import AppKit
import CoreText
import SwiftUI

// The 2026 brand system for Isotope (docs/DESIGN.md §5a, docs/redesign-2026.md).
//
// Every app-owned surface draws from here: colours, Archivo type, and the
// handful of controls the page rules (SahilUX/sahil-design design.md §1e) need.
// System-owned surfaces keep their platform look: menus, title bars, the open
// panel, the administrator prompt.

// MARK: - Colour

/// Brand colours. Light and dark are both brand palettes: there is no "system
/// colours" mode (design.md §1e.4), only the appearance macOS is in.
enum Brand {
    /// Pure white in light, #111111 in dark. Rows and tiles sit straight on it.
    static let ground = dynamic(light: 0xFFFFFF, dark: 0x111111)
    /// The sidebar: a quiet grey that reads as window chrome, not a new ground.
    static let sidebar = dynamic(light: 0xF2F2F2, dark: 0x1A1A1A)
    /// A functional surface: text fields, sheet footers, menus' resting state.
    static let surface = dynamic(light: 0xF2F2F2, dark: 0x282828)
    /// Text and icons.
    static let ink = dynamic(light: 0x111111, dark: 0xFFFFFF)
    /// Secondary text: metadata, captions, help. 4.5:1 or better on ground.
    static let muted = dynamic(light: 0x5E5E5E, dark: 0xA6A6A6)
    /// Hairline separators, used sparingly between groups.
    static let hairline = dynamic(light: 0xE6E6E6, dark: 0x2C2C2C)

    /// The one product accent, from the icon's centre. Never behind white text.
    static let lime = Color(hex: 0xC6E33A)
    /// Ink that sits on lime or amber, in both appearances.
    static let onAccent = Color(hex: 0x111111)
    /// Warnings: amber fills carry #111 text.
    static let amber = Color(hex: 0xF5B82E)
    static let amberFill = dynamic(light: 0xFFF1C7, dark: 0x3A3018)
    /// Destructive actions and failures.
    static let red = dynamic(light: 0xD92D20, dark: 0xF04438)
    static let redFill = dynamic(light: 0xFDE7E5, dark: 0x3A1C1A)
    /// Success is lime-dark in light so it stays legible on white.
    static let good = dynamic(light: 0x4F7A00, dark: 0xC6E33A)

    /// The filled primary button: ink with white text in light, flipped to
    /// white with #111 text in dark (design.md §1a.4).
    static let primaryFill = dynamic(light: 0x111111, dark: 0xFFFFFF)
    static let onPrimary = dynamic(light: 0xFFFFFF, dark: 0x111111)

    /// The selected sidebar row and the progress bar.
    static let selection = lime

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light)
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }
}

extension Color {
    init(hex: UInt32) { self.init(nsColor: NSColor(hex: hex)) }
}

// MARK: - Type

/// Archivo, bundled (SIL OFL, `Resources/Fonts`). Headings use the condensed
/// width (62) at weight 900; everything else uses the regular width.
enum BrandFont {
    /// Registers the bundled font for this process. Call once at launch;
    /// calling again is harmless.
    static func register() {
        _ = registered
    }

    private static let registered: Bool = {
        guard let url = Bundle.main.url(forResource: "Archivo", withExtension: "ttf") else { return false }
        return CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }()

    private static let baseDescriptor: CTFontDescriptor? = {
        register()
        guard let url = Bundle.main.url(forResource: "Archivo", withExtension: "ttf"),
              let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
        else { return nil }
        return descriptors.first
    }()

    private static let wdth = 0x7764_7468   // 'wdth'
    private static let wght = 0x7767_6874   // 'wght'

    private static var cache: [String: NSFont] = [:]
    private static let lock = NSLock()

    /// An Archivo instance, or the system font if the bundle lacks it.
    static func nsFont(size: CGFloat, weight: CGFloat, width: CGFloat) -> NSFont {
        let key = "\(size)-\(weight)-\(width)"
        lock.lock(); defer { lock.unlock() }
        if let font = cache[key] { return font }
        let font: NSFont
        if let base = baseDescriptor {
            let variation: [Int: CGFloat] = [wdth: width, wght: weight]
            let descriptor = CTFontDescriptorCreateCopyWithAttributes(
                base, [kCTFontVariationAttribute: variation] as CFDictionary)
            font = CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
        } else {
            font = .systemFont(ofSize: size, weight: weight >= 800 ? .black : weight >= 600 ? .semibold : .regular)
        }
        cache[key] = font
        return font
    }
}

extension Font {
    /// Condensed black headings: page titles (40), sheet titles (28), hero numbers.
    static func display(_ size: CGFloat) -> Font {
        Font(BrandFont.nsFont(size: size, weight: 900, width: 62) as CTFont)
    }

    /// Regular-width Archivo for app-owned labels and values.
    static func brand(_ size: CGFloat, weight: BrandWeight = .regular) -> Font {
        Font(BrandFont.nsFont(size: size, weight: weight.rawValue, width: 100) as CTFont)
    }

    /// The type scale. Body 14, metadata 12, group headings 16.
    static let pageTitle = display(40)
    static let sheetTitle = display(28)
    static let heroNumber = display(30)
    static let groupHeading = brand(16, weight: .bold)
    static let rowTitle = brand(15, weight: .semibold)
    static let body = brand(14)
    static let bodyStrong = brand(14, weight: .semibold)
    static let meta = brand(12)
    static let metaStrong = brand(12, weight: .semibold)
}

enum BrandWeight: CGFloat {
    case regular = 400
    case medium = 500
    case semibold = 600
    case bold = 700
}

// MARK: - Spacing

/// The 8 pt rhythm.
enum Space {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
    /// Page side margin.
    static let page: CGFloat = 32
}
