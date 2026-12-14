import AppKit
import SwiftUI

/// Native adapter for the pinned Pretty design. Only explicitly tagged fixed
/// coordinates use it. The canonical string never comes from rendered text.
@MainActor enum VersionDisplay {
    struct Design: Decodable {
        struct Tint: Decodable { let segments: [String]; let mix: Double }
        struct Pretty: Decodable {
            struct Separator: Decodable {
                let text, color: String
                let paddingLeft: Double
            }
            let separators: [String: Separator]
        }
        let schema, scheme: String
        let design_revision: Int
        let segments: [String]
        let weights: [String: Double]
        let tint: Tint
        let pretty: Pretty
    }

    static let design: Design = {
        guard let url = NuncidBrand.resourceURL(named: "VersioningBundle/display", extension: "json"),
              let data = try? Data(contentsOf: url),
              let design = try? JSONDecoder().decode(Design.self, from: data),
              design.schema == "inspr.calver-display.v3",
              design.scheme == VersionScheme.calVer3.rawValue, design.design_revision == 4 else {
            preconditionFailure("Missing or invalid pinned calendar display data")
        }
        return design
    }()

    static func label(_ version: String, scheme: VersionScheme?) -> String {
        guard scheme?.usesFixedCoordinate == true, let date = CalendarVersionV2(version)?.date else { return version }
        return version + String(format: " · %04d-%02d-%02d %02d:%02d:%02d UTC",
                                date.year, date.month, date.day, date.hour, date.minute, date.second)
    }

    @discardableResult
    static func copy(_ version: String, to board: NSPasteboard = .general) -> Bool {
        board.clearContents()
        return board.setString(version, forType: .string)
    }

    private static func separatorColor(_ hex: String, fallback: NSColor) -> NSColor {
        guard hex.hasPrefix("#"), let rgb = UInt32(hex.dropFirst(), radix: 16) else { return fallback }
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    static func attributed(_ version: String, scheme: VersionScheme?, prefix: String = "",
                           font: NSFont, color: NSColor = .labelColor, appearance: NSAppearance? = nil,
                           reveal: Double = 0, menuHighlight: Bool = false) -> NSAttributedString {
        // The menu selection already uses the accent as its background.
        // Match AppKit's selected foreground for both digits and separators.
        let foreground: NSColor = menuHighlight ? .selectedMenuItemTextColor : color
        var inherited = foreground
        var accent = NSColor.controlAccentColor
        (appearance ?? NSApplication.shared.effectiveAppearance).performAsCurrentDrawingAppearance {
            inherited = foreground.usingColorSpace(.sRGB) ?? foreground
            accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .controlAccentColor
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: inherited]
        guard scheme?.usesFixedCoordinate == true, CalendarVersionV2(version) != nil else {
            return NSAttributedString(string: prefix + version, attributes: attributes)
        }
        let result = NSMutableAttributedString(string: prefix == "v" ? "" : prefix, attributes: attributes)
        let tinted = menuHighlight ? inherited : mix(inherited, accent, amount: design.tint.mix)
        let visible = design.segments.enumerated().filter { reveal > 0 || design.weights[$0.element] != 0 }
        for (index, key) in visible {
            let digits = String(version.dropFirst(index * 2).prefix(2))
            let base = design.tint.segments.contains(key) ? tinted : inherited
            let weight = design.weights[key] ?? 1
            let opacity = weight + reveal * 0.7 * (1 - weight)
            result.append(NSAttributedString(string: digits, attributes: [
                .font: font, .foregroundColor: base.withAlphaComponent(base.alphaComponent * opacity)
            ]))
            guard index != visible.last?.offset, let separator = design.pretty.separators[key] else { continue }
            let ink = menuHighlight ? inherited : separatorColor(separator.color, fallback: accent)
            let fading = design.segments.dropFirst(index + 1).allSatisfy { design.weights[$0] == 0 }
            if separator.paddingLeft > 0 {
                result.addAttribute(.kern, value: font.pointSize * separator.paddingLeft,
                                    range: NSRange(location: result.length - 1, length: 1))
            }
            result.append(NSAttributedString(string: separator.text, attributes: [
                .font: font, .foregroundColor: fading ? ink.withAlphaComponent(ink.alphaComponent * reveal) : ink
            ]))
        }
        return result
    }

    /// Oklab color mixing, matching the doctrine's color-mix(in oklab, ...).
    nonisolated private static func mix(_ base: NSColor, _ accent: NSColor, amount: Double) -> NSColor {
        func lab(_ color: NSColor) -> (Double, Double, Double) {
            let c = color.usingColorSpace(.sRGB) ?? .black
            func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            let r = linear(c.redComponent), g = linear(c.greenComponent), b = linear(c.blueComponent)
            let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
            let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
            let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
            return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                    1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                    0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
        }
        let a = lab(base), b = lab(accent)
        let l = a.0 * (1 - amount) + b.0 * amount
        let x = a.1 * (1 - amount) + b.1 * amount
        let y = a.2 * (1 - amount) + b.2 * amount
        let ll = pow(l + 0.3963377774 * x + 0.2158037573 * y, 3)
        let mm = pow(l - 0.1055613458 * x - 0.0638541728 * y, 3)
        let ss = pow(l - 0.0894841775 * x - 1.2914855480 * y, 3)
        func encoded(_ v: Double) -> Double {
            min(1, max(0, v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055))
        }
        return NSColor(srgbRed: encoded(4.0767416621 * ll - 3.3077115913 * mm + 0.2309699292 * ss),
                       green: encoded(-1.2684380046 * ll + 2.6097574011 * mm - 0.3413193965 * ss),
                       blue: encoded(-0.0041960863 * ll - 0.7034186147 * mm + 1.7076147010 * ss), alpha: base.alphaComponent)
    }
}

struct VersionText: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @FocusState private var focused: Bool
    @State private var copied = false
    let version: String
    let scheme: VersionScheme?
    var prefix = ""
    var size: CGFloat = 13
    var weight: NSFont.Weight = .regular
    var color: NSColor = .labelColor
    // A row that already opens history owns activation. Avoid nested buttons
    // and never replace the clipboard as a side effect of navigating.
    var navigationLabel = false
    var navigationFocused = false

    var body: some View {
        let label = VersionDisplay.label(version, scheme: scheme)
        let expanded = hovering || focused || navigationFocused
        let content = VersionGlyphs(version: version, scheme: scheme, prefix: prefix,
                                    font: .monospacedDigitSystemFont(ofSize: size, weight: weight),
                                    color: color, dark: colorScheme == .dark, reveal: expanded ? 1 : 0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 1), value: expanded)
            .onHover { hovering = $0 }
            .accessibilityLabel(label)
        if navigationLabel {
            content.help(label)
        } else {
            Button {
                copied = VersionDisplay.copy(version)
            } label: {
                content.overlay(alignment: .trailing) {
                    if copied {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green).background(.background, in: Circle())
                            .accessibilityHidden(true)
                    }
                }
            }
            .buttonStyle(.plain)
            .focused($focused)
            .help("Copy version · " + label)
            .accessibilityLabel("Copy version " + label)
            .accessibilityValue(copied ? "Copied" : "")
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                if !Task.isCancelled { copied = false }
            }
        }
    }
}

/// Keep the date fixed while the trailing separator and seconds unfold.
private struct VersionGlyphs: View, Animatable {
    let version: String
    let scheme: VersionScheme?
    let prefix: String
    let font: NSFont
    let color: NSColor
    let dark: Bool
    var reveal: Double
    var animatableData: Double {
        get { reveal }
        set { reveal = newValue }
    }

    var body: some View {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let text = VersionDisplay.attributed(version, scheme: scheme, prefix: prefix, font: font,
                                             color: color, appearance: appearance, reveal: reveal)
        let rest = reveal > 0 && reveal < 1 ? VersionDisplay.attributed(version, scheme: scheme,
            prefix: prefix, font: font, color: color, appearance: appearance).size().width : nil
        Text(AttributedString(text))
            .lineLimit(1).fixedSize()
            .frame(width: rest.map { $0 + (text.size().width - $0) * reveal }, alignment: .leading)
            .clipped()
    }
}
