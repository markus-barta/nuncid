import AppKit
import SwiftUI
import Combine

enum OverlayMetrics {
    static let pinnedReservedChromeHeight: CGFloat = 104
    static let pinnedStatusHeight: CGFloat = 264
    static let outerPadding: CGFloat = 10
    static let sectionSpacing: CGFloat = 8

    static func pinnedBodyHeight(totalHeight: CGFloat) -> CGFloat {
        max(0, totalHeight - pinnedReservedChromeHeight)
    }

    static func temporaryBodyHeight(totalHeight: CGFloat) -> CGFloat {
        max(0, totalHeight - outerPadding * 2 - 28)
    }

    static func preferredHeight(
        lines: [TicketLine],
        sticky: Bool,
        preferences: PresentationPreferences,
        width: CGFloat? = nil
    ) -> CGFloat {
        let resolvedWidth = max(360, width ?? (preferences.width == .custom ? preferences.customWidth : preferences.width.points))
        let primary = stableSlots(lines: lines, preferences: preferences, width: resolvedWidth)
        return preferredHeight(count: lines.count, primary: primary.height, sticky: sticky, preferences: preferences)
    }

    private static func preferredHeight(count: Int, primary: CGFloat, sticky: Bool,
                                        preferences: PresentationPreferences) -> CGFloat {
        guard count > 0 else { return sticky ? pinnedStatusHeight : 208 }
        let alternatives = NeighborRailPolicy.displayedCount(
            fitted: min(preferences.alternativePreviews, max(0, count - 1)),
            lineCount: count
        )
        let rail = alternativeBlockHeight(count: alternatives, sticky: sticky, preferences: preferences)
        let body = primary + (rail > 0 ? sectionSpacing + rail : 0)
        return ceil(body + (sticky ? pinnedReservedChromeHeight : outerPadding * 2 + 28))
    }

    struct Slots: Equatable {
        let height: CGFloat
        let title: CGFloat
    }

    struct InspectionLayout: Equatable {
        let size: CGSize
        var compactNeighbors = false
        // Only measurements at size.width apply to the displayed card.
        let slots: Slots
    }

    /// The standard 80% step lands at exactly 10 pt. Allow half a point
    /// of window rounding. Only a live drag needs a wider exit margin.
    static func needsSummary(natural: CGSize, available: CGSize, idSize: CGFloat,
                             wasSummary: Bool, liveResize: Bool = false) -> Bool {
        let minimumScale = 10 / idSize
        let spare = min(available.width - natural.width * minimumScale,
                        available.height - natural.height * minimumScale)
        return spare < (liveResize && wasSummary ? 2 : -0.5)
    }

    static func compactRowHeight(_ preferences: PresentationPreferences) -> CGFloat {
        ceil(max(24, 23 * preferences.textSize.scale))
    }

    /// Measure against the saved size, independent of zoom. Only Browse
    /// reserves a fixed slot on either side of the current ticket.
    static func inspectionLayout(requested: CGSize, lines: [TicketLine],
                                 preferences: PresentationPreferences, browseResults: Bool = true) -> InspectionLayout {
        let width = max(360, requested.width)
        let slots = stableSlots(lines: lines, preferences: preferences, width: width)
        guard preferences.width == .custom, !lines.isEmpty else {
            let full = preferredHeight(count: lines.count, primary: slots.height, sticky: true, preferences: preferences)
            return InspectionLayout(size: CGSize(width: width, height: max(requested.height, full)), slots: slots)
        }

        let primary = slots.height
        let adjacent = browseResults
            ? sectionSpacing + alternativeBlockHeight(count: 2, sticky: true, preferences: preferences) : 0
        let room = pinnedBodyHeight(totalHeight: requested.height)
        if room >= primary + adjacent {
            // Fit optional rows to the saved frame before shrinking any text.
            return InspectionLayout(size: CGSize(width: width, height: requested.height), slots: slots)
        }

        // If height limits the scale, the spare horizontal space can hold
        // more text per line. Use a single probe to choose the final width.
        let overhead = pinnedReservedChromeHeight + (browseResults ? 2 * (compactRowHeight(preferences) + sectionSpacing) : 0)
        let header = InspectionZoom.headerHeight
        let available = max(1, requested.height - header)
        func fittedWidth(for height: CGFloat) -> CGFloat {
            min(3 * width, max(width, requested.width * (height - header) / available))
        }
        let probe = floor(sqrt(width * fittedWidth(for: primary + overhead)))
        let measured = probe > width ? stableSlots(lines: lines, preferences: preferences, width: probe) : slots
        let height = max(requested.height, measured.height + overhead)
        let finalWidth = max(probe, fittedWidth(for: height))
        let finalSlots = finalWidth == max(probe, width)
            ? measured : stableSlots(lines: lines, preferences: preferences, width: finalWidth)
        return InspectionLayout(size: CGSize(width: finalWidth, height: height), compactNeighbors: browseResults, slots: finalSlots)
    }

    // Presets follow content. A custom window keeps its saved dimensions
    // even if its fitted content needs a wider or taller drawing area.
    static func sizing(lines: [TicketLine], preferences: PresentationPreferences, browseResults: Bool = true) -> (window: CGSize, content: InspectionLayout) {
        let custom = preferences.width == .custom
        let savedWidth = custom ? preferences.customWidth : preferences.width.points
        let width = savedWidth.isFinite ? min(10_000, max(100, savedWidth)) : CardWidth.standard.points
        let savedHeight = preferences.customHeight
        let height = savedHeight.isFinite ? min(10_000, max(InspectionZoom.headerHeight + 1, savedHeight)) : 440
        let requested = CGSize(width: width, height: custom ? height : 0)
        let content = inspectionLayout(requested: requested, lines: lines, preferences: preferences, browseResults: browseResults)
        return (custom ? requested : content.size, content)
    }

    static func size(lines: [TicketLine], sticky: Bool, preferences: PresentationPreferences, visibleFrame: CGRect) -> CGSize {
        if preferences.width == .custom {
            return OverlaySizePolicy.clamped(
                CGSize(width: preferences.customWidth, height: preferences.customHeight),
                visibleFrame: visibleFrame
            )
        }
        let width = min(preferences.width.points, max(OverlaySizePolicy.minimum.width, visibleFrame.width - 24))
        let preferred = preferredHeight(lines: lines, sticky: sticky, preferences: preferences, width: width)
        return OverlaySizePolicy.clampedToVisibleMaximum(
            CGSize(width: width, height: preferred),
            visibleFrame: visibleFrame
        )
    }

    static func visibleAlternativeCount(
        lineCount: Int,
        preferences: PresentationPreferences,
        primary: CGFloat,
        totalHeight: CGFloat,
        sticky: Bool
    ) -> Int {
        let requested = NeighborRailPolicy.displayedCount(
            fitted: min(preferences.alternativePreviews, max(0, lineCount - 1)),
            lineCount: lineCount
        )
        guard requested > 0 else { return 0 }
        let available = sticky
            ? pinnedBodyHeight(totalHeight: totalHeight)
            : temporaryBodyHeight(totalHeight: totalHeight)
        return stride(from: requested, through: 1, by: -1).first { count in
            primary + sectionSpacing + alternativeBlockHeight(
                count: count,
                sticky: sticky,
                preferences: preferences
            ) <= available
        } ?? 0
    }

    static func primaryHeaderHeight(_ preferences: PresentationPreferences) -> CGFloat {
        let font = NSFont.monospacedSystemFont(ofSize: 15 * preferences.textSize.scale, weight: .bold)
        return max(22, lineHeight(for: font))
    }

    /// One heading for both full and abbreviated Single ticket cards.
    /// Only window dimensions and preferences set its position. Wrapping
    /// changes the remaining space for text, never the action's location.
    struct ActionRow {
        let scale: CGFloat
        let height: CGFloat
        let inset: CGFloat
        let top: CGFloat
        let headingBottom: CGFloat
        let bottom: CGFloat
        let bodyInset: CGFloat
        let titleOffset: CGFloat
        let requiresSummary: Bool

        init(preferences: PresentationPreferences, window: CGSize, bodyScale: CGFloat) {
            let density = preferences.density
            let custom = preferences.width == .custom
            let width = custom ? max(360, preferences.customWidth) : preferences.width.points
            let available = max(1, window.height - InspectionZoom.headerHeight)
            let baseline = max(pinnedStatusHeight, preferences.customHeight) - InspectionZoom.headerHeight
            let body = max(1, preferences.customHeight - InspectionZoom.headerHeight)
            let fitted = min(available, window.width / width * body)
            let minimumBody = InspectionZoom.minimumWindow.height - InspectionZoom.headerHeight
            let limit = custom ? fitted / baseline : max(1, available / minimumBody)
            let readable = 10 / (12.5 * preferences.textSize.scale)
            scale = max(readable, min(window.width / width, limit))
            height = primaryHeaderHeight(preferences)
            inset = outerPadding + density.verticalPadding
            top = custom ? (density == .compact ? 12 : 15) : inset
            let half = max(height * scale / 2, 9.5)
            let middle = (top + height / 2) * scale
            headingBottom = middle + half
            bottom = headingBottom + 2
            // Use some lower padding above the title when the body shrinks.
            // If that is still too tight, retain the heading in the summary.
            bodyInset = min(outerPadding, max(0, (middle - half - 1) / bodyScale))
            let spacing: CGFloat = density == .compact ? 6 : 10
            let start = bodyInset + density.verticalPadding + height + spacing
            titleOffset = max(0, bottom / bodyScale - start)
            requiresSummary = titleOffset > density.verticalPadding - 1
        }
    }

    // Summary text stays at its display size even when the heading scales.
    // Retry matches the guidance banner's 24 pt control and 10 pt padding.
    static let bannerHeight: CGFloat = 34

    // At minimum zoom the heading can extend into the banner padding.
    // Keep the controls stationary and start the paint below the heading.
    static func bannerInset(height: CGFloat, row: ActionRow?) -> CGFloat {
        guard let row else { return 0 }
        return min(6, max(0, ceil(row.headingBottom - (height - bannerHeight))))
    }

    static let summaryTitleSize: CGFloat = 12
    private static let summaryLineHeight = lineHeight(for: .systemFont(ofSize: summaryTitleSize, weight: .semibold))

    static func summaryTitleLines(height: CGFloat, row: ActionRow?, hasBanner: Bool) -> Int {
        guard let row else { return height < 105 ? 1 : 2 } // Browse and live resizing
        let room = height - row.bottom - (hasBanner ? bannerHeight : 0)
        // Reserve only the space actually used by the heading and banner.
        if room >= 2 * summaryLineHeight { return 2 }
        return hasBanner && room < summaryLineHeight ? 0 : 1
    }

    static func primarySlots(line: TicketLine, preferences: PresentationPreferences, width: CGFloat) -> Slots {
        let cardPadding = preferences.density.verticalPadding
        let textWidth = max(160, width - outerPadding * 2 - cardPadding * 2)
        let scale = preferences.textSize.scale
        let detailFont = NSFont.systemFont(ofSize: 13 * scale)
        let metadataFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let header = primaryHeaderHeight(preferences)
        let title = primaryTitleHeight(line: line, preferences: preferences, width: width)

        var childHeights = [header, title]
        if preferences.density.showsDetail, !line.detail.isEmpty {
            childHeights.append(boundedTextHeight(line.detail, font: detailFont, width: textWidth, lineLimit: preferences.density.detailLines))
        }
        if preferences.density.showsMetadata, !line.metadata.isEmpty {
            childHeights.append(boundedTextHeight(line.metadata, font: metadataFont, width: textWidth, lineLimit: 1))
        }
        let spacing = preferences.density == .compact ? CGFloat(6) : CGFloat(10)
        let height = ceil(childHeights.reduce(0, +) + CGFloat(childHeights.count - 1) * spacing + cardPadding * 2)
        return Slots(height: height, title: title)
    }

    // The longest title and tallest supporting text can belong to different
    // results. Take both maxima independently in one measurement pass.
    static func stableSlots(lines: [TicketLine], preferences: PresentationPreferences, width: CGFloat) -> Slots {
        var title: CGFloat = 0, rest: CGFloat = 0
        for line in lines {
            let slots = primarySlots(line: line, preferences: preferences, width: width)
            title = max(title, slots.title)
            rest = max(rest, slots.height - slots.title)
        }
        return Slots(height: rest + title, title: title)
    }

    static func primaryTitleHeight(line: TicketLine, preferences: PresentationPreferences, width: CGFloat) -> CGFloat {
        let textWidth = max(160, width - outerPadding * 2 - preferences.density.verticalPadding * 2)
        let titleFont = NSFont.systemFont(ofSize: 17 * preferences.textSize.scale, weight: .semibold)
        let titleLines = preferences.density == .detailed ? 3 : 2
        return boundedTextHeight(line.title, font: titleFont, width: textWidth, lineLimit: titleLines)
    }

    static func alternativeBlockHeight(count: Int, sticky: Bool, preferences: PresentationPreferences) -> CGFloat {
        guard count > 0 else { return 0 }
        let headerCount = min(2, count)
        let header = lineHeight(for: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .bold)) * CGFloat(headerCount)
        let headerSpacing = CGFloat(headerCount) * 4
        let rows = CGFloat(count) * (43 * preferences.textSize.scale) + CGFloat(max(0, count - 1))
        let secondRailSpacing = CGFloat(max(0, headerCount - 1)) * sectionSpacing
        let hint = sticky ? 0 : sectionSpacing + lineHeight(for: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize))
        return ceil(header + headerSpacing + rows + secondRailSpacing + hint)
    }

    static func boundedTextHeight(_ text: String, font: NSFont, width: CGFloat, lineLimit: Int) -> CGFloat {
        guard !text.isEmpty, width > 0, lineLimit > 0 else { return 0 }
        // AppKit can stop once enough lines are laid out. Leave room
        // for taller fallback glyphs to finish the last visible line.
        let row = lineHeight(for: font)
        let limit = row * CGFloat(lineLimit)
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: width, height: limit + 3 * row),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        return min(ceil(bounds.height), limit)
    }

    static func lineHeight(for font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    static func previewScale(
        contentWidth: CGFloat,
        availableWidth: CGFloat,
        contentHeight: CGFloat,
        maximumHeight: CGFloat = 300
    ) -> CGFloat {
        guard contentWidth > 0, contentHeight > 0, availableWidth > 0, maximumHeight > 0 else { return 0 }
        return min(1, availableWidth / contentWidth, maximumHeight / contentHeight)
    }
}

enum OverlaySizePolicy {
    static let minimum = CGSize(width: 420, height: 260)
    static let fallbackMaximum = CGSize(width: 1_100, height: 900)

    static func clamped(_ size: CGSize, visibleFrame: CGRect?) -> CGSize {
        let maximum = visibleFrame.map {
            CGSize(width: max(minimum.width, $0.width - 16), height: max(minimum.height, $0.height - 16))
        } ?? fallbackMaximum
        return CGSize(
            width: min(max(size.width, minimum.width), maximum.width),
            height: min(max(size.height, minimum.height), maximum.height)
        )
    }

    static func clampedToVisibleMaximum(_ size: CGSize, visibleFrame: CGRect) -> CGSize {
        CGSize(
            width: min(size.width, max(1, visibleFrame.width - 16)),
            height: min(size.height, max(1, visibleFrame.height - 16))
        )
    }
}

enum NeighborRailPolicy {
    static func indices(count: Int, selectedIndex: Int, visibleCount: Int) -> (previous: [Int], next: [Int]) {
        guard count > 1, visibleCount > 0 else { return ([], []) }
        let selected = ((selectedIndex % count) + count) % count
        let limit = min(visibleCount, count - 1)
        var previous: [Int] = []
        var next: [Int] = []
        var used = Set([selected])
        for distance in 1..<count where previous.count + next.count < limit {
            let nextIndex = (selected + distance) % count
            if used.insert(nextIndex).inserted, previous.count + next.count < limit {
                next.append(nextIndex)
            }
            let previousIndex = (selected - distance + count) % count
            if used.insert(previousIndex).inserted, previous.count + next.count < limit {
                previous.insert(previousIndex, at: 0)
            }
        }
        return (previous, next)
    }

    /// The scroll wheel moves to the adjacent tickets, so those two ids stay
    /// visible even when a short window cannot fit the full neighbor budget.
    static func displayedCount(fitted: Int, lineCount: Int) -> Int {
        let others = max(0, lineCount - 1)
        return min(others, max(max(0, fitted), min(2, others)))
    }
}

private final class FocusablePanel: NSPanel {
    var onHeaderDrag: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class PointerTrackingHostingView<Content: View>: NSHostingView<Content> {
    var onPointerInside: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?

    override var isOpaque: Bool { false }

    /// The hosting view otherwise paints a square backing behind the rounded card.
    func clearRoundedBacking() {
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    override func layout() {
        super.layout()
        clearRoundedBacking()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard event.trackingArea === tracking else { return }
        onPointerInside?(true)
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard event.trackingArea === tracking else { return }
        onPointerInside?(false)
    }
}

/// SwiftUI hosting views consume background mouse events. Give the header's
/// free space a native drag surface without covering any interactive controls.
struct InspectionWindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        private var dragStart: (pointer: CGPoint, origin: CGPoint)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            dragStart = (window.convertPoint(toScreen: event.locationInWindow), window.frame.origin)
            if window.isVisible { NSCursor.closedHand.set() }
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start = dragStart, let window else { return }
            let pointer = window.convertPoint(toScreen: event.locationInWindow)
            var origin = CGPoint(x: start.origin.x + pointer.x - start.pointer.x,
                                 y: start.origin.y + pointer.y - start.pointer.y)
            // An explicitly selected probe display is a hard boundary so UI
            // automation cannot intrude on the operator's other work displays.
            if let screen = NuncidWindowPlacement.probeScreen ?? NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? window.screen {
                origin = PanelPlacement.clamped(origin: origin, size: window.frame.size, visibleFrame: screen.visibleFrame)
            }
            guard origin != window.frame.origin else { return }
            window.setFrameOrigin(origin)
            (window as? FocusablePanel)?.onHeaderDrag?()
        }
        override func mouseUp(with event: NSEvent) {
            dragStart = nil
            if window?.isVisible == true { NSCursor.openHand.set() }
        }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    }
    var toolTip = "Drag to move the inspection window"
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {
        if nsView.toolTip != toolTip { nsView.toolTip = toolTip }
    }
}

struct StatusPill: View {
    let state: String
    var compact = false
    @Environment(\.colorSchemeContrast) private var contrast

    struct Tone {
        let tint: NSColor
        private let ink: NSColor

        func foreground(increased: Bool) -> NSColor { increased ? .labelColor : ink }

        static let positive = Tone(.systemGreen)
        static let active = Tone(.systemBlue)
        static let negative = Tone(.systemRed)
        static let other = Tone(.secondaryLabelColor)

        // Keep the system tint on the capsule. Resolve the small print and
        // symbols against the view's appearance, even in a forced preview.
        private init(_ tint: NSColor) {
            self.tint = tint
            ink = tint == .secondaryLabelColor ? .labelColor : NSColor(name: nil) { appearance in
                var color = NSColor.labelColor
                appearance.performAsCurrentDrawingAppearance {
                    let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                    color = tint.blended(withFraction: dark ? 0.60 : 0.68, of: dark ? .white : .black) ?? color
                }
                return color
            }
        }
    }

    private var style: (tone: Tone, symbol: String) {
        switch state.lowercased() {
        case "done", "accepted", "merged", "closed", "success": return (.positive, "checkmark.circle.fill")
        case "in-progress", "in_progress": return (.active, "circle.lefthalf.filled")
        case "open": return (.active, "circle")
        case "blocked", "cancelled", "failure", "timed-out", "action-required": return (.negative, "exclamationmark.circle.fill")
        default: return (.other, "ellipsis.circle")
        }
    }

    var body: some View {
        let (tone, symbol) = style
        let ink = Color(nsColor: tone.foreground(increased: contrast == .increased))
        let name = (state.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "unknown" : state)
            .replacingOccurrences(of: "_", with: " ")
        ViewThatFits(in: .horizontal) {
            if compact {
                Text(name).font(.caption2).foregroundStyle(.primary).lineLimit(1).fixedSize()
            } else {
                Text(name.uppercased())
                    .font(.caption2.weight(.bold)).foregroundStyle(ink)
                    .padding(.horizontal, 7).padding(.vertical, 4).background(Color(nsColor: tone.tint).opacity(0.12), in: Capsule())
                    .fixedSize()
            }
            Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(ink)
                .fixedSize().help(name).accessibilityLabel(name)
        }
#if DEBUG
        .background {
            if CardLayoutProbe.enabled && contrast == .increased {
                CardLayoutProbe(name: "increasedStatus").allowsHitTesting(false)
            }
        }
#endif
    }
}

enum TicketKeyMotionStyle: Equatable {
    case matchedFlight
    case opacityOnly
}

enum TicketKeyMotionPolicy {
    static let titleSettleDelay: TimeInterval = 0.38

    static func style(reduceMotion: Bool) -> TicketKeyMotionStyle {
        reduceMotion ? .opacityOnly : .matchedFlight
    }
}

enum TicketTitleSettlePolicy {
    static func nextGeneration(after current: Int) -> Int {
        current + 1
    }

    static func isSettled(
        navigationGeneration: Int,
        settledGeneration: Int,
        reduceMotion: Bool
    ) -> Bool {
        reduceMotion || settledGeneration >= navigationGeneration
    }

    static func completedGeneration(current: Int, callbackGeneration: Int) -> Int {
        max(current, callbackGeneration)
    }
}

enum SpatialRailBoundary: Equatable {
    case top
    case bottom

    var edge: Edge {
        switch self {
        case .top: return .top
        case .bottom: return .bottom
        }
    }
}

enum SpatialRailTransitionPolicy {
    static let directionLeadTime: TimeInterval = 1.0 / 120.0

    static func boundaries(navigationDirection: Int) -> (insertion: SpatialRailBoundary, removal: SpatialRailBoundary) {
        navigationDirection >= 0
            ? (insertion: .bottom, removal: .top)
            : (insertion: .top, removal: .bottom)
    }
}

struct ProjectMatchLabel {
    let query: String?
    let key: String

    init(input: String?, key: String) {
        self.key = key
        query = input.flatMap { $0.isEmpty || $0.lowercased() == key.lowercased() ? nil : $0 }
    }

    var description: String {
        if let query { return "Typed \(query). Matched project \(key)." }
        return "Project \(key)"
    }
}

private enum TicketKeyRole: Equatable {
    case primary
    case neighbor
}

private struct TicketKeyLabel: View {
    var compact = false
    let line: TicketLine
    let role: TicketKeyRole
    let preferences: PresentationPreferences
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder var body: some View {
        if TicketKeyMotionPolicy.style(reduceMotion: reduceMotion) == .matchedFlight {
            styledLabel
                .matchedGeometryEffect(
                    id: "ticket-key-\(line.id)",
                    in: namespace,
                    properties: .frame,
                    anchor: .center,
                    isSource: role == .primary
                )
                .zIndex(20)
        } else {
            styledLabel
                .contentTransition(.opacity)
        }
    }

    @ViewBuilder private var styledLabel: some View {
        switch role {
        case .primary:
            Text(line.key)
                .font(.system(size: 15 * preferences.textSize.scale, weight: .bold, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .layoutPriority(1)
        case .neighbor:
            Text(line.key)
                .font(.system(size: (compact ? 13 : 12.5) * preferences.textSize.scale, weight: .bold, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, compact ? 0 : 7)
                .padding(.vertical, compact ? 0 : 3)
                .background(Color.accentColor.opacity(compact ? 0 : 0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .frame(minWidth: compact ? 0 : 88, alignment: .leading)
        }
    }
}

private struct TicketTitleLabel: View {
    let line: TicketLine
    let role: TicketKeyRole
    let preferences: PresentationPreferences
    let namespace: Namespace.ID
    let primaryTitleSettled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder var body: some View {
        if TicketKeyMotionPolicy.style(reduceMotion: reduceMotion) == .matchedFlight {
            styledLabel
                .matchedGeometryEffect(
                    id: "ticket-title-\(line.id)",
                    in: namespace,
                    properties: .frame,
                    anchor: .leading,
                    isSource: role == .primary
                )
                .zIndex(19)
        } else {
            styledLabel
                .contentTransition(.opacity)
        }
    }

    @ViewBuilder private var styledLabel: some View {
        switch role {
        case .primary:
            Text(line.title)
                .font(.system(size: 17 * preferences.textSize.scale, weight: .semibold))
                .lineLimit(primaryTitleSettled ? (preferences.density == .detailed ? 3 : 2) : 1)
                .fixedSize(horizontal: false, vertical: true)
        case .neighbor:
            Text(line.title)
                .font(.system(size: 12.5 * preferences.textSize.scale, weight: .medium))
                .lineLimit(1)
        }
    }
}

#if DEBUG
private struct CardLayoutProbe: NSViewRepresentable {
    static let enabled = CommandLine.arguments.contains("--overlay-layout-probe")
    static let increasedContrast = enabled && CommandLine.arguments.contains("--overlay-capture-probe")
        && CommandLine.arguments.contains("--overlay-contrast-probe")
    let name: String

    final class Marker: NSView {
        var name = ""
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { view.name = name }

    // Sample the final native hierarchy at bitmap capture. A view can
    // appear while the hosting panel still has its initial zero frame.
    static func frames(in root: NSView) -> [String: [CGFloat]] {
        var result: [String: [CGFloat]] = [:]
        func visit(_ view: NSView) {
            if let marker = view as? Marker {
                let box = marker.convert(marker.bounds, to: root)
                let y = root.isFlipped ? box.minY : root.bounds.height - box.maxY
                result[marker.name] = [box.minX, y, box.width, box.height]
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        if CommandLine.arguments.contains("--overlay-compare-titles-probe"), let window = root.window {
            let frame = window.frame
            result["panel"] = [frame.minX, frame.maxY, frame.width, frame.height]
        }
        return result
    }
}
#endif

extension View {
    @ViewBuilder func measureForCardProbe(_ name: String) -> some View {
#if DEBUG
        if CardLayoutProbe.enabled
            || (name == "sampleSource" && CommandLine.arguments.contains("--settings-window-self-test"))
            || (name == "navigation" && CommandLine.arguments.contains("--inspection-state-self-test")) {
            background(CardLayoutProbe(name: name).allowsHitTesting(false))
        } else { self }
#else
        self
#endif
    }
}

private struct ResultHeading: View {
    let line: TicketLine
    let preferences: PresentationPreferences
    let keyNamespace: Namespace.ID
    let bodyScale: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            TicketKeyLabel(line: line, role: .primary, preferences: preferences, namespace: keyNamespace)
                .layoutPriority(2)
                .measureForCardProbe("resultKey")
            StatusPill(state: line.state).lineLimit(1)
                .measureForCardProbe("resultState")
            Spacer(minLength: 8)
            SourceDestinationLink(line: line, bodyScale: bodyScale).lineLimit(1)
                .layoutPriority(1)
        }
    }
}

struct PrimaryResultCard: View {
    let line: TicketLine
    let preferences: PresentationPreferences
    let keyNamespace: Namespace.ID
    let fixedHeight: CGFloat
    let bodyScale: CGFloat
    let row: OverlayMetrics.ActionRow?
    let titleSlotHeight: CGFloat
    let primaryTitleSettled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: preferences.density == .compact ? 6 : 10) {
            if let row {
                Color.clear.frame(height: row.height)
                    .allowsHitTesting(false).accessibilityHidden(true)
            } else {
                ResultHeading(line: line, preferences: preferences, keyNamespace: keyNamespace, bodyScale: bodyScale)
            }
            TicketTitleLabel(
                line: line,
                role: .primary,
                preferences: preferences,
                namespace: keyNamespace,
                primaryTitleSettled: primaryTitleSettled
            )
            .frame(height: titleSlotHeight, alignment: .topLeading)
            .measureForCardProbe("resultTitle")
            .clipped()
            if preferences.density.showsDetail, !line.detail.isEmpty {
                Text(line.detail).font(.system(size: 13 * preferences.textSize.scale)).foregroundStyle(.secondary).lineLimit(preferences.density.detailLines).fixedSize(horizontal: false, vertical: true)
            }
            if preferences.density.showsMetadata, !line.metadata.isEmpty { Text(line.metadata).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
        }
        .padding(.horizontal, preferences.density.verticalPadding)
        .padding(.top, preferences.density.verticalPadding + (row?.titleOffset ?? 0))
        .padding(.bottom, preferences.density.verticalPadding - (row?.titleOffset ?? 0))
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: fixedHeight, alignment: .top)
        .measureForCardProbe("primary")
        .clipped()
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: .controlBackgroundColor).opacity(0.82)))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Color.accentColor).frame(width: 4).padding(.vertical, 10)
        }
    }
}

private struct PinToggleButton: View {
    let isPinned: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "pin.fill")
                .font(.system(size: 11, weight: .semibold))
                .rotationEffect(.degrees(isPinned ? -18 : 0))
                .offset(y: isPinned ? 1 : 0)
                .foregroundStyle(isPinned ? Color.accentColor : Color.secondary)
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(isPinned ? 0.12 : 0.035), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(isPinned ? 0.20 : 0.06)))
        }
        .buttonStyle(.plain)
        .help(isPinned ? "Unpin card" : "Pin card")
        .accessibilityLabel(isPinned ? "Unpin card" : "Pin card")
    }
}

struct AlternativeResultRow: View {
    let position: Int
    let line: TicketLine
    let preferences: PresentationPreferences
    let keyNamespace: Namespace.ID
    var body: some View {
        let caption = SourceCaption(line)
        HStack(spacing: 8) {
            Text("\(position)")
                .font(.caption2.monospacedDigit().weight(.bold)).foregroundStyle(.secondary)
                .frame(width: 22, height: 22).background(Color.primary.opacity(0.07), in: Circle())
            TicketKeyLabel(line: line, role: .neighbor, preferences: preferences, namespace: keyNamespace)
                .layoutPriority(1)
            TicketTitleLabel(
                line: line,
                role: .neighbor,
                preferences: preferences,
                namespace: keyNamespace,
                primaryTitleSettled: true
            )
            Spacer(minLength: 4)
            SourceBadge(caption: caption)
                .measureForCardProbe("neighborSource\(position)")
            StatusPill(state: line.state)
                .layoutPriority(1)
                .measureForCardProbe("neighborState\(position)")
        }.padding(.horizontal, 8).frame(height: 43 * preferences.textSize.scale)
            .help(caption.record + " · " + line.state + " · " + line.title)
    }
}

struct TrackerChoice {
    let id = UUID()
    let key: String
    let options: [Tracker]
    let verified: Bool
    var replacingProject: String?
    var previousTracker: Tracker?
    var highlighted: Int?
    let selection = TrackerSelection()
    var reveal: UUID?
    let answer: (UUID, Tracker?) -> Void

    @MainActor mutating func requestReveal() {
        reveal = UUID()
        selection.request = reveal
        #if DEBUG
        selection.requestedAt = DispatchTime.now().uptimeNanoseconds
        #endif
    }

    @MainActor mutating func move(_ step: Int) {
        guard !options.isEmpty else { return }
        let start = highlighted ?? (step > 0 ? -1 : 0)
        highlighted = CircularNavigation.advancedIndex(current: start, direction: step, count: options.count)
        requestReveal()
    }

    @MainActor func submit(reveal: () -> Void) {
        guard let highlighted, options.indices.contains(highlighted) else { return }
        guard selection.isVisible(highlighted) else { return reveal() }
        answer(id, options[highlighted])
    }
}

/// A highlighted row can scroll out of view without changing selection.
/// Read its current clipping at Return, including scroll bar and VoiceOver
/// movement. A recycled or detached row cannot authorize a lookup.
final class TrackerSelection {
    @MainActor fileprivate var request: UUID?
    #if DEBUG
    @MainActor fileprivate var control = false
    @MainActor fileprivate var requestedAt: UInt64 = 0

    @MainActor fileprivate func isLaidOut(_ index: Int) -> Bool {
        for case let row as NSView in rows.keyEnumerator() {
            if rows.object(forKey: row)?.intValue == index, row.window != nil,
               !row.isHiddenOrHasHiddenAncestor, row.bounds.width > 1, row.bounds.height > 1 {
                return true
            }
        }
        return false
    }

    @MainActor fileprivate var holdReveal = false
    @MainActor fileprivate var deferredReveal: (() -> Void)?
    @MainActor fileprivate var scrollCommands = 0
    #endif

    // SwiftUI can update an outgoing marker after the incoming one.
    // Each view reports only its own index, even on a rapid wrap back.
    private let rows = NSMapTable<NSView, NSNumber>.weakToStrongObjects()

    @MainActor fileprivate func register(_ row: NSView, at index: Int) {
        rows.setObject(NSNumber(value: index), forKey: row)
    }

    @MainActor fileprivate func visibleRow(at index: Int) -> NSView? {
        for case let row as NSView in rows.keyEnumerator() {
            guard rows.object(forKey: row)?.intValue == index, row.window != nil,
                  !row.isHiddenOrHasHiddenAncestor, row.bounds.width > 1, row.bounds.height > 1 else { continue }
            let visible = row.visibleRect
            if !visible.isInfinite, visible.contains(row.bounds.insetBy(dx: 0.5, dy: 0.5)) { return row }
        }
        return nil
    }

    @MainActor func isVisible(_ highlighted: Int) -> Bool { visibleRow(at: highlighted) != nil }
}

private struct TrackerSelectionMarker: NSViewRepresentable {
    let selection: TrackerSelection
    let index: Int

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        selection.register(view, at: index)
    }
}

/// The destination may be outside the lazy grid's realized rows. Ask
/// AppKit to expose its known rectangle once the scroll view is laid out.
/// This view sits behind the full grid, never on a recycled row.
private struct TrackerRowReveal: NSViewRepresentable {
    let selection: TrackerSelection
    let request: UUID?
    let row: Int?
    let height: CGFloat
    static let spacing: CGFloat = 4

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.target = self
        view.schedule()
    }

    final class Surface: NSView {
        override var isFlipped: Bool { true }
        var target: TrackerRowReveal?
        private weak var clip: NSClipView?
        private var previous = CGRect.zero
        private var scheduled = false
        private var revealing = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let clip {
                NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clip)
                NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: clip)
            }
            clip = nil
            guard window != nil, let content = enclosingScrollView?.contentView else { return }
            clip = content
            previous = content.bounds
            content.postsBoundsChangedNotifications = true
            content.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification,
                                                   object: content)
            NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification,
                                                   object: content)
            schedule()
        }

        // A clip's bounds can follow a frame resize without a bounds
        // notification. Never infer the cause of an origin change from
        // a cached size alone.
        @objc private func resized() {
            guard let clip else { return }
            previous = clip.bounds
            schedule()
        }

        @objc private func moved() {
            guard let clip else { return }
            let old = previous
            previous = clip.bounds
            if previous.size != old.size { schedule() }
            if previous.origin != old.origin, !revealing {
                // Invalidate immediately, even if the user scrolls back
                // to the same offset before the pending reveal can run.
                target?.selection.request = nil
            }
        }

        override func setFrameSize(_ newSize: NSSize) {
            let changed = newSize != frame.size
            super.setFrameSize(newSize)
            if changed { schedule() }
        }

        func schedule() {
            guard !scheduled, target?.request != nil else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.reveal()
            }
        }

        private func reveal() {
            guard window != nil, let clip, let target, let request = target.request, let row = target.row else { return }
            let rect = CGRect(x: 0, y: CGFloat(row) * (target.height + TrackerRowReveal.spacing),
                              width: 1, height: target.height)
            guard clip.bounds.height > 0, bounds.contains(rect), !visibleRect.contains(rect) else { return }
            let selection = target.selection
            let perform = { [weak self, weak selection] in
                guard let self, let selection, self.window != nil, self.target?.request == request,
                      selection.request == request else { return }
                #if DEBUG
                selection.scrollCommands += 1
                #endif
                self.revealing = true
                _ = self.scrollToVisible(rect)
                self.revealing = false
            }
            #if DEBUG
            if selection.holdReveal {
                selection.deferredReveal = perform
                return
            }
            #endif
            perform()
        }
    }
}

/// Occupy the result slot without moving the header, changing the panel
/// size or discarding the ticket underneath. Nothing starts selected.
private struct TrackerChoiceView: View {
    let choice: TrackerChoice
    let compact: Bool

    private var rowHeight: CGFloat { compact ? 30 : 34 }
    private var sole: Bool { choice.options.count == 1 }
    private var previous: Tracker? {
        guard sole, choice.previousTracker != choice.options.first else { return nil }
        return choice.previousTracker
    }

    private var cue: String {
        let replacing = choice.replacingProject.flatMap { choice.key.hasPrefix($0 + "-") ? nil : "Replacing \($0)" }
        if sole { return replacing ?? (previous == nil ? "Confirm tracker" : "Confirm tracker change") }
        let count = choice.options.count
        let title = replacing ?? "Choose a tracker"
        guard compact else { return "\(title) (\(count))" }
        // Only one row may be visible and the compact card has no footer.
        let position = choice.highlighted.map { "\($0 + 1)/" } ?? ""
        return "↑ ↓ \(title) (\(position)\(count))"
    }

    private func label(for tracker: Tracker) -> String {
        let name = tracker.rawValue
        if sole && name.count <= 24 { return "Use \(name)" }
        // Tracker IDs are 1–64 ASCII characters. Keep the distinguishing
        // suffix visible even when the name contains hyphens or underscores.
        guard name.count > 32 else { return name }
        let split = name.index(name.startIndex, offsetBy: (name.count + 1) / 2)
        return "\(name[..<split])\n\(name[split...])"
    }

    private var explanation: String {
        if choice.replacingProject != nil { return "The project list changed. Confirm where to look up this ticket." }
        if sole {
            if let previous {
                if let next = choice.options.first, next.rawValue.count <= 24 {
                    return "Use \(next.rawValue) instead of \(previous.rawValue)?"
                }
                return "Use the tracker below instead of \(previous.rawValue)?"
            }
            return "Confirm where to look up this ticket."
        }
        return choice.verified ? "Several trackers have this project." : "This project isn’t in the local list. Where should Nuncid check?"
    }

    private var paired: Bool {
        compact && choice.options.count == 2 && choice.options.allSatisfy { $0.rawValue.count <= 12 }
    }

    private var options: some View {
        ForEach(choice.options.indices, id: \.self) { index in
            let tracker = choice.options[index]
            let active = choice.highlighted == index
            Button {
                choice.answer(choice.id, tracker)
            } label: {
                HStack(spacing: compact ? 5 : 8) {
                    if !compact { Image(systemName: "tray").foregroundStyle(.secondary) }
                    Text(verbatim: label(for: tracker))
                        .font(.system(size: compact ? 11 : 13, weight: .medium, design: .monospaced))
                        .multilineTextAlignment(.leading).fixedSize()
                        .measureForCardProbe(active ? "selectedTrackerName" : "trackerName\(index)")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: active ? "return" : "chevron.right").foregroundStyle(.secondary)
                }
                .padding(.horizontal, compact ? 7 : 10).frame(height: rowHeight)
                .background(active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Look up \(choice.key) on \(tracker.rawValue)")
            .accessibilityAddTraits(active ? .isSelected : [])
            .background {
                if active {
                    TrackerSelectionMarker(selection: choice.selection, index: index)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .measureForCardProbe("option\(index)")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(cue)
                        .font(compact ? .caption.weight(.medium) : .callout.weight(.medium))
                        .lineLimit(1).measureForCardProbe("choiceCue")
                    // Even a 12-character project and Int.max fit beside Cancel.
                    Text(choice.key)
                        .font((compact ? Font.callout : Font.headline).monospaced().weight(.semibold))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .measureForCardProbe("choiceKey")
                }
                Spacer(minLength: 0)
                Button("Cancel") { choice.answer(choice.id, nil) }
                    .controlSize(.small).fixedSize().measureForCardProbe("choiceCancel")
            }
            if !compact {
                Text(explanation).font(.callout).settingsInstruction()
            }
            ScrollView {
                Group {
                    if paired {
                        HStack(spacing: TrackerRowReveal.spacing) { options }
                    } else {
                        LazyVStack(spacing: TrackerRowReveal.spacing) { options }
                    }
                }
                .background {
                    TrackerRowReveal(selection: choice.selection, request: choice.reveal,
                                     row: choice.highlighted.map { paired ? 0 : $0 }, height: rowHeight)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .measureForCardProbe("choiceList")
        }
        .padding(.horizontal, 8)
    }
}

#if DEBUG
private struct ControlTrackerChoiceView: View {
    let choice: TrackerChoice
    let compact: Bool

    private struct Reveal: Equatable, PreferenceKey {
        let index: Int
        let requested: UUID?
        let viewport: CGSize

        static var defaultValue: Reveal? { nil }
        static func reduce(value: inout Reveal?, nextValue: () -> Reveal?) {
            value = nextValue() ?? value
        }
    }

    private var sole: Bool { choice.options.count == 1 }
    private var previous: Tracker? {
        guard sole, choice.previousTracker != choice.options.first else { return nil }
        return choice.previousTracker
    }

    private var cue: String {
        let replacing = choice.replacingProject.flatMap { choice.key.hasPrefix($0 + "-") ? nil : "Replacing \($0)" }
        if sole { return replacing ?? (previous == nil ? "Confirm tracker" : "Confirm tracker change") }
        let count = choice.options.count
        let title = replacing ?? "Choose a tracker"
        guard compact else { return "\(title) (\(count))" }
        // Only one row may be visible and the compact card has no footer.
        let position = choice.highlighted.map { "\($0 + 1)/" } ?? ""
        return "↑ ↓ \(title) (\(position)\(count))"
    }

    private func label(for tracker: Tracker) -> String {
        let name = tracker.rawValue
        if sole && name.count <= 24 { return "Use \(name)" }
        // Tracker IDs are 1–64 ASCII characters. Keep the distinguishing
        // suffix visible even when the name contains hyphens or underscores.
        guard name.count > 32 else { return name }
        let split = name.index(name.startIndex, offsetBy: (name.count + 1) / 2)
        return "\(name[..<split])\n\(name[split...])"
    }

    private var explanation: String {
        if choice.replacingProject != nil { return "The project list changed. Confirm where to look up this ticket." }
        if sole {
            if let previous {
                if let next = choice.options.first, next.rawValue.count <= 24 {
                    return "Use \(next.rawValue) instead of \(previous.rawValue)?"
                }
                return "Use the tracker below instead of \(previous.rawValue)?"
            }
            return "Confirm where to look up this ticket."
        }
        return choice.verified ? "Several trackers have this project." : "This project isn’t in the local list. Where should Nuncid check?"
    }

    private var columns: [GridItem] {
        let pair = compact && choice.options.count == 2 && choice.options.allSatisfy { $0.rawValue.count <= 12 }
        return Array(repeating: GridItem(.flexible(), spacing: 4), count: pair ? 2 : 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(cue)
                        .font(compact ? .caption.weight(.medium) : .callout.weight(.medium))
                        .lineLimit(1).measureForCardProbe("choiceCue")
                    // Even a 12-character project and Int.max fit beside Cancel.
                    Text(choice.key)
                        .font((compact ? Font.callout : Font.headline).monospaced().weight(.semibold))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .measureForCardProbe("choiceKey")
                }
                Spacer(minLength: 0)
                Button("Cancel") { choice.answer(choice.id, nil) }
                    .controlSize(.small).fixedSize().measureForCardProbe("choiceCancel")
            }
            if !compact {
                Text(explanation).font(.callout).settingsInstruction()
            }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(choice.options.indices, id: \.self) { index in
                            let tracker = choice.options[index]
                            let active = choice.highlighted == index
                            Button {
                                choice.answer(choice.id, tracker)
                            } label: {
                                HStack(spacing: compact ? 5 : 8) {
                                    if !compact { Image(systemName: "tray").foregroundStyle(.secondary) }
                                    Text(verbatim: label(for: tracker))
                                        .font(.system(size: compact ? 11 : 13, weight: .medium, design: .monospaced))
                                        .multilineTextAlignment(.leading).fixedSize()
                                        .measureForCardProbe(active ? "selectedTrackerName" : "trackerName\(index)")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Image(systemName: active ? "return" : "chevron.right").foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, compact ? 7 : 10).frame(minHeight: compact ? 30 : 34)
                                .background(active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06),
                                            in: RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Look up \(choice.key) on \(tracker.rawValue)")
                            .accessibilityAddTraits(active ? .isSelected : [])
                            .background {
                                if active {
                                    TrackerSelectionMarker(selection: choice.selection, index: index)
                                        .allowsHitTesting(false).accessibilityHidden(true)
                                }
                            }
                            .measureForCardProbe("option\(index)")
                            .id(index)
                        }
                    }
                }
                .measureForCardProbe("choiceList")
                // Up can arrive before the list settles. Reveal for the
                // actual viewport size, never for a change in scroll offset.
                .background {
                    GeometryReader { viewport in
                        if let index = choice.highlighted, viewport.size.width > 0, viewport.size.height > 0 {
                            let target = Reveal(index: index, requested: choice.reveal, viewport: viewport.size)
                            Color.clear.preference(key: Reveal.self, value: target)
                        }
                    }
                }
                .onPreferenceChange(Reveal.self) { target in
                    // AppKit can still report visibility for the previous
                    // frame here. Check it at Return, after layout.
                    guard let target else { return }
                    reader.scrollTo(target.index)
                }
            }
        }
        .padding(.horizontal, 8)
    }
}

#endif

enum LiteralKeyHint: Equatable {
    case incomplete, submit, confirmProject, reviewProject, pausedProject, invalidKey, resolving
    case invalidNumber(PinnedEditState.NumberProblem)

    var isProjectPrompt: Bool { self == .reviewProject || self == .pausedProject }

    var isCorrection: Bool {
        if case .invalidNumber = self { return true }
        return self == .invalidKey
    }

    var label: String {
        switch self {
        case .incomplete: return "Enter a full ticket key"
        case .resolving: return "Checking ticket. Escape cancels this lookup and turns off detection."
        case .invalidKey: return "Fix key"
        case let .invalidNumber(problem): return problem.rawValue
        case .submit: return "Press Return to look up this ticket"
        case .confirmProject: return "Project list changed. Press Return to confirm this project"
        case .reviewProject: return "No close match. Press Return to choose this project"
        case .pausedProject: return "Press Return to choose this project"
        }
    }
}

/// Only the context row subscribes to draft changes. Measuring result
/// titles and rebuilding the rest of the panel are independent of typing.
@MainActor private final class OverlayEntry: ObservableObject {
    struct Draft: Equatable {
        var text: String?
        var preview: String?
        var hint: LiteralKeyHint?
        var gitHub = false
        var active: Bool { text != nil || preview != nil }
    }

    @Published var draft = Draft()
}

private struct PinnedContext: View {
    @ObservedObject var entry: OverlayEntry
    private var keyHint: LiteralKeyHint? { entry.draft.hint }
    private var projectPrompt: Bool { keyHint?.isProjectPrompt == true }

    /// The project is the destination of the upcoming lookup. Keep all
    /// twelve possible characters visible, even for the widest letters.
    private func match(_ label: ProjectMatchLabel) -> some View {
        HStack(spacing: 3) {
            if let query = label.query {
                Text(query)
                    .font(.caption.monospaced())
                    .lineLimit(1).truncationMode(.head)
                    .measureForCardProbe("chip")
                if !projectPrompt {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            Text(label.key)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .lineLimit(1).fixedSize()
                .padding(.horizontal, projectPrompt ? 3 : 5).padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
                .measureForCardProbe("match")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label.description)
        .help(label.description)
    }

    var body: some View {
        let inputText = entry.draft.text
        let projectPreview = entry.draft.preview
        if entry.draft.active {
            HStack(spacing: projectPrompt ? 4 : 5) {
                if let projectPreview {
                    match(ProjectMatchLabel(input: inputText, key: projectPreview))
                } else if let inputText, !inputText.isEmpty {
                    Text(inputText)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(keyHint == nil ? 1 : 0.75)
                        .truncationMode(keyHint == .confirmProject ? .head : keyHint == nil ? .tail : .middle)
                        .layoutPriority(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .measureForCardProbe("chip")
                }
                if keyHint == .resolving {
                    HStack(spacing: 3) {
                        Image(systemName: "hourglass")
                        Text("Esc")
                    }
                    .font(.caption.weight(.medium))
                    .fixedSize().layoutPriority(2)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(LiteralKeyHint.resolving.label)
                    .help(LiteralKeyHint.resolving.label)
                    .measureForCardProbe("pendingTicket")
                } else if let keyHint, keyHint.isCorrection {
                    Text(keyHint.label)
                        .font(.caption.weight(.medium))
                        .fixedSize()
                        .layoutPriority(2)
                        .measureForCardProbe("numberHint")
                } else if let keyHint {
                    Image(systemName: "return")
                        .font(.caption.weight(.semibold))
                        .frame(width: projectPrompt ? 18 : 22, height: 17)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.5)))
                        .opacity(keyHint == .incomplete ? 0.4 : 1)
                        .layoutPriority(2)
                        .accessibilityLabel(keyHint.label)
                        .help(keyHint.label)
                        .measureForCardProbe("return")
                }
            }
        }
    }
}

private struct LookupAction {
    enum Kind {
        case retry(ManualLookupProblem?)
        case chooseTracker
        case confirmHost(GitHubHostConfirmation)

        var heading: String {
            switch self {
            case .chooseTracker: return "No tracker selected"
            case let .retry(problem): return problem?.heading ?? "No verified match"
            case let .confirmHost(choice):
                return choice.inferredRepository ? "\(choice.reference) · Check repository" : "\(choice.reference) · No host specified"
            }
        }

        var label: String {
            switch self {
            case .chooseTracker: return "Choose tracker"
            case .retry: return "Retry"
            case .confirmHost: return "Look up on github.com"
            }
        }

        var image: String {
            switch self {
            case .chooseTracker: return "list.bullet"
            case .retry: return "arrow.clockwise"
            case .confirmHost: return "globe"
            }
        }
    }

    let id = UUID()
    let target: String
    let kind: Kind
    var confirmation: GitHubHostConfirmation? {
        if case let .confirmHost(choice) = kind { return choice }
        return nil
    }
    var choosesTracker: Bool {
        if case .chooseTracker = kind { return true }
        return false
    }
    var destination: String { confirmation?.destination ?? target }
    var description: String { "\(kind.label) · \(target)" }
    var reviewRequest: SettingsConfirmation {
        if let choice = confirmation {
            return SettingsConfirmation(title: "Look up \(choice.reference) on github.com?",
                message: choice.inferredRepository
                    ? "Check the repository and number before continuing."
                    : "No host was specified. Check the full destination before continuing.",
                action: kind.label, destructive: false)
        }
        return SettingsConfirmation(title: "Retry this lookup?",
            message: "Check the destination before trying again.",
            action: kind.label, destructive: false)
    }
    enum Intent { case review, submit, approved(UUID) }
    let perform: ((UUID, Intent) -> Void)?
    var pending: Bool { perform == nil }

    func submit() { perform?(id, .submit) }
    func review() { perform?(id, .review) }
}

private extension View {
    // At minimum zoom the status capsule can reach six points into the
    // footer. Use the same slot for Retry on every ticket, even while busy.
    @ViewBuilder func lookupFooter(for kind: LookupAction.Kind) -> some View {
        let button = measureForCardProbe("retry").frame(maxWidth: .infinity)
        if case .retry = kind {
            button.padding(.bottom, 1)
                .frame(height: OverlayMetrics.bannerHeight, alignment: .bottom)
        } else {
            button.frame(height: OverlayMetrics.bannerHeight)
        }
    }
}

/// Lookup targets are ASCII. Break the literal address at character
/// boundaries without inserting a hyphen or eliding part of the name.
struct LookupAddress {
    let font: NSFont
    let lines: [String]
    let lineHeight: CGFloat

    init(_ destination: String, width: CGFloat, preferCallout: Bool = false,
         pointSize: CGFloat = NSFont.preferredFont(forTextStyle: .callout).pointSize) {
        // Keep ordinary Retry labels in the original one-line callout.
        let callout = NSFont.systemFont(ofSize: pointSize)
        if preferCallout, (destination as NSString).size(withAttributes: [.font: callout]).width <= width - 4 {
            font = callout
            lines = [destination]
            lineHeight = ceil(font.ascender - font.descender + font.leading)
            return
        }
        font = .monospacedSystemFont(ofSize: pointSize, weight: .regular)
        let advance = ("W" as NSString).size(withAttributes: [.font: font]).width
        let columns = max(1, Int(max(0, width - 4) / advance))
        lineHeight = ceil(font.ascender - font.descender + font.leading)
        var remaining = destination[...]
        var rows: [String] = []
        while !remaining.isEmpty {
            rows.append(String(remaining.prefix(columns)))
            remaining = remaining.dropFirst(columns)
        }
        lines = rows
    }

    var text: String { lines.joined(separator: "\n") }
    func fits(height: CGFloat) -> Bool {
        lines.count <= 3 && CGFloat(lines.count) * lineHeight + 22 <= height
    }
}

enum InspectionNavigation {
    case none, projects, all

    var canCycleResults: Bool { self == .all }
    var canCycleProjects: Bool { self != .none }
}

private struct OverlayContent: View {
    let lines: [TicketLine]
    let selectedIndex: Int
    let navigationGeneration: Int
    let navigationDirection: Int
    let sticky: Bool
    let shortcutLabel: String?
    let statusText: String?
    let entry: OverlayEntry?
    let preferences: PresentationPreferences
    let constrainedSize: CGSize
    let scrollModifier: PopupScrollModifier
    let onClose: () -> Void
    let onTogglePin: () -> Void
    let onCycleResult: (Int) -> Void
    let onCycleProject: (Int) -> Void
    var navigation: InspectionNavigation = .all
    var browseResults = true
    var guidance: EntryGuidance? = nil
    var retry: LookupAction? = nil
    var onDismissGuidance: () -> Void = {}
    var trackerChoice: TrackerChoice? = nil
    var liveResize = false
    var zoomPercent: Int = 100
    var detectionEnabled: Bool = false
    var focused: Bool = false
    var baseline: OverlayMetrics.InspectionLayout? = nil
    var chromeVisible: Bool = true
    var onZoom: (Int) -> Void = { _ in }
    private var contentSize: CGSize { baseline?.size ?? constrainedSize }
    private var compactNeighbors: Bool { baseline?.compactNeighbors == true }
    private var bodyScale: CGFloat {
        InspectionZoom.contentScale(
            natural: CGSize(width: max(1, contentSize.width), height: max(1, contentSize.height - InspectionZoom.headerHeight)),
            available: CGSize(width: max(1, constrainedSize.width), height: max(1, constrainedSize.height - InspectionZoom.headerHeight))
        )
    }
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var ticketKeyNamespace
    @State private var settledTitleGeneration = 0
    @State private var wasSummary = false
    private var needsSummary: Bool {
        OverlayMetrics.needsSummary(
            natural: CGSize(width: contentSize.width, height: contentSize.height - InspectionZoom.headerHeight),
            available: CGSize(width: constrainedSize.width, height: constrainedSize.height - InspectionZoom.headerHeight),
            idSize: (compactNeighbors ? 13 : 12.5) * preferences.textSize.scale,
            wasSummary: wasSummary, liveResize: liveResize
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            inspectionHeader
                .frame(height: InspectionZoom.headerHeight)
                .padding(.horizontal, 10)
                .coordinateSpace(name: "inspectionHeader")
            if let trackerChoice {
                fittedChoice(trackerChoice)
            } else if let selectedLine {
                resultCard(selectedLine)
            } else if let retry, !retry.pending, guidance == nil {
                lookupChoice(retry)
            } else {
                GeometryReader { statusBody(in: $0.size) }
                guidanceBanner
            }
        }
        .onAppear { wasSummary = needsSummary }
        .onChange(of: needsSummary) { wasSummary = $0 }
        .frame(width: constrainedSize.width, height: constrainedSize.height, alignment: .top)
        .background { surface }
        .overlay(alignment: .bottom) {
            if selectedLine != nil { guidanceBanner }
        }
        .compositingGroup()
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.18)))
        .onChange(of: navigationGeneration) { generation in
            if reduceMotion {
                settledTitleGeneration = TicketTitleSettlePolicy.completedGeneration(
                    current: settledTitleGeneration,
                    callbackGeneration: generation
                )
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + TicketKeyMotionPolicy.titleSettleDelay) {
                    withAnimation(.easeOut(duration: 0.12)) {
                        settledTitleGeneration = TicketTitleSettlePolicy.completedGeneration(
                            current: settledTitleGeneration,
                            callbackGeneration: generation
                        )
                    }
                }
            }
        }
        .onChange(of: reduceMotion) { enabled in
            if enabled {
                settledTitleGeneration = TicketTitleSettlePolicy.completedGeneration(
                    current: settledTitleGeneration,
                    callbackGeneration: navigationGeneration
                )
            }
        }
    }

    private var selectedLine: TicketLine? { lines.indices.contains(selectedIndex) ? lines[selectedIndex] : lines.first }
    private func neighborIndices(primary: CGFloat) -> (previous: [Int], next: [Int]) {
        let visibleCount = compactNeighbors ? 2 : OverlayMetrics.visibleAlternativeCount(
            lineCount: lines.count,
            preferences: preferences,
            primary: primary,
            totalHeight: contentSize.height,
            sticky: true
        )
        return NeighborRailPolicy.indices(
            count: lines.count,
            selectedIndex: selectedIndex,
            visibleCount: NeighborRailPolicy.displayedCount(fitted: visibleCount, lineCount: lines.count)
        )
    }

    private func fittedChoice(_ choice: TrackerChoice) -> some View {
        // A very tall ticket can shrink the body even at normal zoom.
        // Below the 420 pt preset use the compact layout, down to
        // InspectionZoom.minimumWindow. Taller wide cards can scale up.
        let available = CGSize(width: constrainedSize.width, height: max(1, constrainedSize.height - InspectionZoom.headerHeight))
        let minimum = OverlaySizePolicy.minimum
        let scale = max(1, min(bodyScale, available.width / minimum.width,
                               available.height / (minimum.height - InspectionZoom.headerHeight)))
        let compact = available.height < 172 || available.width < minimum.width
        return VStack(alignment: .leading, spacing: 8) {
            Group {
#if DEBUG
                if choice.selection.control || CommandLine.arguments.contains("--chooser-control") {
                    ControlTrackerChoiceView(choice: choice, compact: compact)
                } else {
                    TrackerChoiceView(choice: choice, compact: compact)
                }
#else
                TrackerChoiceView(choice: choice, compact: compact)
#endif
            }
            .id(choice.id)
            if !compact {
                Text("↑ ↓ Choose   ·   Return to look up   ·   Esc to cancel")
                    .font(.caption).settingsInstruction().padding(.horizontal, 8)
            }
        }
        .padding(.horizontal, compact ? 4 : 10)
        .padding(.vertical, 4)
        .frame(width: available.width / scale, height: available.height / scale, alignment: .topLeading)
        .scaleEffect(scale, anchor: .topLeading)
        .frame(width: available.width, height: available.height, alignment: .topLeading)
        .clipped()
    }

    private func lookupChoice(_ action: LookupAction) -> some View {
        let scale = max(1, bodyScale)
        let height = (constrainedSize.height - InspectionZoom.headerHeight - OverlayMetrics.bannerHeight) / scale
        let width = constrainedSize.width / scale - 24
        let address = LookupAddress(action.destination, width: width, preferCallout: action.confirmation == nil)
        let inline = action.choosesTracker || address.fits(height: height)
        let label = inline ? action.kind.label : "Review Target…"
        return VStack(spacing: 0) {
            VStack(spacing: height < 54 ? 0 : 4) {
                Text(action.kind.heading).font(.headline)
                    .lineLimit(1).minimumScaleFactor(0.9)
                if inline {
                    Text(verbatim: address.text).font(Font(address.font))
                        .fixedSize().measureForCardProbe("inlineAddress")
                        .measureForCardProbe("retryTarget")
                } else {
                    Text(action.confirmation == nil ? "Check the full destination before retrying." : "Review the full github.com address")
                        .font(.callout)
                        .measureForCardProbe("reviewAddress")
                        .measureForCardProbe("retryTarget")
                }
            }
            .foregroundStyle(.primary)
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(statusText ?? action.description).help(statusText ?? action.description)
            .measureForCardProbe("status")
            .frame(width: width, height: height)
            .scaleEffect(scale)
            .frame(width: constrainedSize.width, height: height * scale)
            Button(action: inline ? action.submit : action.review) {
                Label(label, systemImage: inline ? action.kind.image : "magnifyingglass")
                    // Match the taller retry symbol when the label changes to Review Target.
                    .frame(minHeight: action.confirmation == nil ? 18 : nil)
            }
            .id(action.id).id(inline)
            .help("\(label) · \(action.target)")
            .accessibilityLabel("\(label) · \(action.target)")
            .lookupFooter(for: action.kind)
            .overlay(alignment: .top) { Divider() }
        }
    }

    private var bannerInset: CGFloat {
        guard selectedLine != nil else { return 0 }
        return OverlayMetrics.bannerInset(height: constrainedSize.height - InspectionZoom.headerHeight, row: actionRow)
    }

    @ViewBuilder private func bannerDivider(inset: CGFloat) -> some View {
        if inset == 0 { Divider().measureForCardProbe("bannerDivider") }
    }

    @ViewBuilder private var guidanceBanner: some View {
        if let guidance {
            let inset = bannerInset
            HStack(spacing: 8) {
                Text(guidance == .project && retry?.choosesTracker == true
                     ? "Press Esc, then click Choose tracker." : guidance.rawValue)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: onDismissGuidance) {
                    Image(systemName: "xmark.circle.fill").frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .measureForCardProbe("guidanceDismiss")
                .accessibilityLabel("Dismiss guidance")
                .help("Dismiss (Esc)")
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .padding(.bottom, 2)
            .measureForCardProbe("guidance")
            .background {
                Color(nsColor: .windowBackgroundColor)
                    .measureForCardProbe("guidanceFill")
                    .padding(.top, inset)
                    .contentShape(Rectangle())
            }
            .overlay(alignment: .top) { bannerDivider(inset: inset) }
        } else if let retry, retry.pending {
            Button(action: retry.submit) {
                Label(retry.kind.label, systemImage: retry.kind.image).frame(minHeight: 18)
            }
            .disabled(true)
            .help(retry.description)
            .accessibilityLabel(retry.description)
            .lookupFooter(for: retry.kind)
            .overlay(alignment: .top) { bannerDivider(inset: bannerInset) }
        }
    }

    /// Keep a full-size status when the window shrinks. Let the actual
    /// guidance banner claim its height before centering the message.
    private func statusBody(in size: CGSize) -> some View {
        let scale = max(1, bodyScale)
        let height = size.height / scale
        let spacious = height >= 144
        let title = statusText ?? "Ready for a ticket number"
        let busy = title.hasPrefix("Checking") || title.hasPrefix("Reading")
        let hint = spacious && detectionEnabled ? "Type a ticket key, paste a link, or point at an ID." :
            focused ? "Type a key like SAMPLE-42 or paste a link." : "Click to type or paste a ticket key."
        return VStack(spacing: 0) {
            VStack(spacing: spacious ? 10 : 4) {
                if spacious && !busy {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                }
                HStack(spacing: 8) {
                    if busy {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                            .measureForCardProbe("working")
                    }
                    Text(title).font(.headline).lineLimit(height < 54 ? 2 : 3)
                        .accessibilityLabel(title).help(title)
                        .measureForCardProbe("status")
                }
                .layoutPriority(1)
                if !busy, guidance == nil, retry == nil, height >= 72 {
                    ViewThatFits(in: .vertical) {
                        Text(hint).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .measureForCardProbe("statusHint")
                        Color.clear.frame(height: 0)
                    }
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if spacious && guidance == nil && retry == nil { pinnedFooter.frame(height: 24).padding(.bottom, 6) }
        }
        .padding(.horizontal, 12)
        .frame(width: size.width / scale, height: height)
        .scaleEffect(scale)
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private var actionRow: OverlayMetrics.ActionRow? {
        guard !browseResults, !liveResize else { return nil }
        return OverlayMetrics.ActionRow(preferences: preferences, window: constrainedSize, bodyScale: bodyScale)
    }

    private func resultCard(_ line: TicketLine) -> some View {
        let row = actionRow
        return Group {
            if needsSummary || row?.requiresSummary == true { summary(line, row: row) }
            else { fittedBody(line, row: row) }
        }
        .overlay(alignment: .topTrailing) {
            if let row {
                ResultHeading(line: line, preferences: preferences, keyNamespace: ticketKeyNamespace, bodyScale: row.scale)
                    .frame(height: row.height)
                    .padding(.horizontal, row.inset)
                    .padding(.top, row.top)
                    .frame(width: constrainedSize.width / row.scale)
                    .scaleEffect(row.scale, anchor: .topTrailing)
                    .accessibilitySortPriority(1)
            }
        }
        .clipped()
    }

    private func fittedBody(_ line: TicketLine, row: OverlayMetrics.ActionRow?) -> some View {
        let available = CGSize(width: max(1, constrainedSize.width), height: max(1, constrainedSize.height - InspectionZoom.headerHeight))
        let width = row == nil ? max(1, contentSize.width) : available.width / bodyScale
        let natural = CGSize(width: width, height: max(1, contentSize.height - InspectionZoom.headerHeight))
        let inset = row?.bodyInset ?? OverlayMetrics.outerPadding
        return VStack(alignment: .leading, spacing: 8) {
            resultBody(line, row: row)
                .frame(height: OverlayMetrics.pinnedBodyHeight(totalHeight: contentSize.height), alignment: .top)
            pinnedFooter.fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, inset)
        .padding(.top, inset)
        .padding(.bottom, OverlayMetrics.outerPadding)
        .frame(width: natural.width, height: natural.height, alignment: .top)
        .scaleEffect(bodyScale, anchor: .topLeading)
        .frame(width: natural.width * bodyScale, height: natural.height * bodyScale, alignment: .topLeading)
        .frame(width: available.width, height: available.height, alignment: .topLeading)
    }

    /// Keep the identifiers, title and real source link in the smallest window.
    private func summary(_ line: TicketLine, row: OverlayMetrics.ActionRow?) -> some View {
        let height = constrainedSize.height - InspectionZoom.headerHeight
        let indices = NeighborRailPolicy.indices(count: lines.count, selectedIndex: selectedIndex, visibleCount: 2)
        let titleLines = OverlayMetrics.summaryTitleLines(height: height, row: row,
            hasBanner: guidance != nil || retry?.pending == true)
        let full = [SourceCaption(line).record, line.state, line.title, line.detail, line.metadata]
            .filter { !$0.isEmpty }.joined(separator: "\n")
        return VStack(alignment: .leading, spacing: 0) {
            if browseResults { summaryNeighbor(indices.previous.last, previous: true) }
            VStack(alignment: .leading, spacing: 0) {
                if let row {
                    Color.clear.frame(height: row.bottom).allowsHitTesting(false)
                        .accessibilityElement().accessibilityLabel(full).accessibilityHidden(titleLines > 0)
                } else {
                    HStack(spacing: 4) {
                        Text(line.key).font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(.primary).lineLimit(1).minimumScaleFactor(0.80).layoutPriority(2)
                            .measureForCardProbe("resultKey")
                            .help(full)
                        StatusPill(state: line.state, compact: true)
                            .measureForCardProbe("resultState")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        SourceDestinationLink(line: line).lineLimit(1)
                            .frame(minWidth: 62, alignment: .trailing).layoutPriority(1)
                    }
                    .frame(height: 20)
                    // Keep the title below the input banner edge at minimum zoom.
                    .padding(.top, 2)
                }
                if titleLines > 0 {
                    Text(line.title).font(.system(size: OverlayMetrics.summaryTitleSize, weight: .semibold))
                        .lineLimit(titleLines)
                        .measureForCardProbe("summaryTitle")
                        .accessibilityLabel(full)
                        .help(full)
                }
                if height >= 130, preferences.density.showsDetail, !line.detail.isEmpty {
                    Text(line.detail).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(height >= 172 ? 3 : 1).padding(.top, 4).help(full)
                }
            }
            // Optional details must grow below the link, even while browsing.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay {
                // Keep the full card's selection cue in the existing margin.
                Capsule().fill(Color.accentColor).frame(width: 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2).padding(.horizontal, -7)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .measureForCardProbe("primary")
            if browseResults { summaryNeighbor(indices.next.first, previous: false) }
            if height >= 150 { pinnedFooter.frame(height: 20) }
        }
        .padding(.horizontal, 10)
        .frame(width: constrainedSize.width, height: max(0, height))
        .measureForCardProbe("summary")
        .clipped()
    }

    @ViewBuilder private func duplicateSource(_ line: TicketLine) -> some View {
        if lines.contains(where: { $0.key == line.key && $0.id != line.id }) {
            SourceBadge(caption: SourceCaption(line))
                .layoutPriority(1)
        }
    }

    private func summaryNeighbor(_ index: Int?, previous: Bool) -> some View {
        HStack(spacing: 6) {
            if let index {
                let item = lines[index]
                Image(systemName: previous ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .medium))
                    .accessibilityLabel(previous ? "Previous" : "Next")
                Text(item.key).font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary).fixedSize().layoutPriority(1)
                duplicateSource(item)
                Text(item.title).font(.caption2).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .frame(height: 16)
        .measureForCardProbe(previous ? "PREVIOUS" : "NEXT")
        .help(index.map { SourceCaption(lines[$0]).record + " · " + lines[$0].title } ?? "")
    }

    // The existing blank header area owns dragging. Only draw the grip
    // when it fits there without intruding into the navigation controls.
    private var windowGrip: some View {
        GeometryReader { proxy in
            let free = proxy.frame(in: .named("inspectionHeader"))
            let center = constrainedSize.width / 2
            let width: CGFloat = 36
            if center - width / 2 >= free.minX, center + width / 2 <= free.maxX {
                Capsule()
                    .fill(Color.primary.opacity(0.38))
                    .frame(width: width, height: 5)
                    .position(x: center - free.minX, y: 12 - free.minY)
            }
        }
        .opacity(chromeVisible ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: chromeVisible)
    }

    private func resultBody(_ line: TicketLine, row: OverlayMetrics.ActionRow?) -> some View {
        let slots = baseline?.slots ?? OverlayMetrics.stableSlots(lines: lines, preferences: preferences, width: contentSize.width)
        let neighbors = neighborIndices(primary: slots.height)
        return VStack(alignment: .leading, spacing: OverlayMetrics.sectionSpacing) {
            if browseResults { neighborResults(indices: neighbors.previous, title: "PREVIOUS") }
            PrimaryResultCard(
                line: line,
                preferences: preferences,
                keyNamespace: ticketKeyNamespace,
                fixedHeight: slots.height,
                bodyScale: bodyScale,
                row: row,
                titleSlotHeight: slots.title,
                primaryTitleSettled: TicketTitleSettlePolicy.isSettled(
                    navigationGeneration: navigationGeneration,
                    settledGeneration: settledTitleGeneration,
                    reduceMotion: reduceMotion
                )
            )
            if browseResults { neighborResults(indices: neighbors.next, title: "NEXT") }
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.34, dampingFraction: 0.88),
            value: selectedIndex
        )
    }

    private var inspectionHeader: some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                GhostNavigationButton(systemName: "xmark", label: "Close inspection and stop detection", action: onClose)
                    .measureForCardProbe("close")
                let status = detectionEnabled ? "Detection on" : "Detection off"
                ViewThatFits(in: .horizontal) {
                    Text(status).fixedSize()
                    Text(detectionEnabled ? "Scan on" : "Scan off").fixedSize()
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                .layoutPriority(1)
                .overlay(InspectionWindowDragArea(toolTip: "\(status) · Drag to move the inspection window"))
                .accessibilityElement(children: .ignore).accessibilityLabel(status)
                InspectionWindowDragArea()
                    .frame(minWidth: 8, maxWidth: .infinity, minHeight: 24)
                    .overlay { windowGrip }
                    .accessibilityLabel("Move window")
                PinnedNavigationButtons(navigation: navigation, browseResults: browseResults, onCycleResult: onCycleResult, onCycleProject: onCycleProject)
                    .disabled(trackerChoice != nil).opacity(trackerChoice == nil ? 1 : 0.4)
                    .measureForCardProbe("navigation")
                PinToggleButton(isPinned: sticky, action: onTogglePin)
                    .measureForCardProbe("pin")
            }.frame(height: 24)
            HStack(spacing: 6) {
                // Keep the space even when an empty draft renders no view.
                // Editing must never move Zoom out from under the pointer.
                Spacer(minLength: 0)
                    .frame(height: 24)
                    .overlay(alignment: .leading) {
                        if let entry { PinnedContext(entry: entry) }
                    }
                    .clipped()
                HStack(spacing: 6) {
                    Text("Zoom").font(.caption2).foregroundStyle(.secondary)
                    GhostNavigationButton(systemName: "minus", label: "Zoom out (⌘−)", enabled: zoomPercent > 30) { onZoom(-1) }
                    Button("\(zoomPercent)%") { onZoom(0) }
                        .buttonStyle(.plain).font(.caption.monospacedDigit())
                        .frame(width: 42, height: 24)
                        .help("Reset zoom to 100% (⌘0)")
                        .accessibilityLabel("Zoom \(zoomPercent) percent; reset to 100 percent")
                    GhostNavigationButton(systemName: "plus", label: "Zoom in (⌘+)", enabled: zoomPercent < 300) { onZoom(1) }
                }
                .fixedSize(horizontal: true, vertical: false)
                .measureForCardProbe("zoom")
                .opacity(chromeVisible ? 1 : 0)
                .allowsHitTesting(chromeVisible)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: chromeVisible)
            }.frame(height: 24)
        }.contentShape(Rectangle())
    }

    @ViewBuilder private func neighborResults(indices: [Int], title: String) -> some View {
        if compactNeighbors {
            HStack(spacing: 10) {
                if let index = indices.first {
                    let line = lines[index]
                    Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        .frame(width: 66, alignment: .leading)
                    TicketKeyLabel(compact: true, line: line, role: .neighbor,
                                   preferences: preferences, namespace: ticketKeyNamespace)
                        .layoutPriority(1)
                    duplicateSource(line)
                    TicketTitleLabel(line: line, role: .neighbor, preferences: preferences,
                                     namespace: ticketKeyNamespace, primaryTitleSettled: true)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: OverlayMetrics.compactRowHeight(preferences))
            .measureForCardProbe(title)
            .overlay(alignment: title == "PREVIOUS" ? .bottom : .top) {
                if !indices.isEmpty { Divider() }
            }
            .help(indices.first.map { SourceCaption(lines[$0]).record + " · " + lines[$0].title } ?? "")
        } else if !indices.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                    Spacer()
                }.padding(.horizontal, 8)
                VStack(spacing: 0) {
                    ForEach(Array(indices.enumerated()), id: \.element) { offset, index in
                        AlternativeResultRow(
                            position: index + 1,
                            line: lines[index],
                            preferences: preferences,
                            keyNamespace: ticketKeyNamespace
                        )
                            .transition(neighborTransition)
                        if offset < indices.count - 1 { Divider().padding(.leading, 38) }
                    }
                }
            }
        }
    }

    private var neighborTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let boundaries = SpatialRailTransitionPolicy.boundaries(
            navigationDirection: navigationDirection
        )
        return .asymmetric(
            insertion: .move(edge: boundaries.insertion.edge).combined(with: .opacity),
            removal: .move(edge: boundaries.removal.edge).combined(with: .opacity)
        )
    }

    @ViewBuilder private var surface: some View {
        if preferences.surface == .system && !reduceTransparency {
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.ultraThinMaterial)
        } else {
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .windowBackgroundColor))
        }
    }

    @ViewBuilder
    private var pinnedFooter: some View {
        let state = PanelInteractionState(visible: true, pinned: sticky, focused: focused)
        let shortcut = PinCommandPolicy.shortcutHint(for: state, label: shortcutLabel, detectionEnabled: detectionEnabled)
        if !browseResults || navigation.canCycleResults || selectedLine != nil {
            navigationFooter(shortcut: shortcut)
        } else if navigation.canCycleProjects || shortcut != nil {
            HStack {
                if navigation.canCycleProjects { Text("Shift-scroll for projects") }
                Spacer(minLength: 0)
                if let shortcut { Text(shortcut).fontWeight(.medium).fixedSize() }
            }
            .font(.caption2).lineLimit(1).foregroundStyle(.secondary)
            .padding(.horizontal, 8)
        }
    }

    private func navigationFooter(shortcut: String?) -> some View {
        let typing = focused ? "Type a ticket or project" : "Click the card to type"
        let compactTyping = focused ? "Type ticket or project" : "Click to type"
        let scroll = "Scroll results  ·  ⇧ Scroll projects  ·  \(scrollModifier.symbol) Scroll anywhere"
        let steps = !browseResults ? nil : navigation.canCycleResults
            ? "Scroll over the card for results. Shift-scroll for projects. Hold \(scrollModifier.title) to scroll from anywhere."
            : (navigation.canCycleProjects ? "Shift-scroll for projects." : nil)
        let help = [steps, typing, shortcut].compactMap { $0 }.joined(separator: "  ")
        return HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                if browseResults && navigation.canCycleResults {
                    Text("\(scroll)  ·  \(typing)")
                    Text("Scroll results  ·  ⇧ Projects  ·  \(scrollModifier.symbol) Anywhere  ·  \(compactTyping)")
                    Text("Scroll results  ·  \(typing)")
                } else if browseResults && navigation.canCycleProjects {
                    Text("Shift-scroll for projects  ·  \(typing)")
                    Text("⇧ Projects  ·  \(compactTyping)")
                }
                Text(typing)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let shortcut {
                Text(shortcut).fontWeight(.medium).fixedSize()
            }
        }
        .font(.caption2).lineLimit(1).foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .ignore).accessibilityLabel(help)
        .help(help)
    }
}

private struct PinnedNavigationButtons: View {
    let navigation: InspectionNavigation
    let browseResults: Bool
    let onCycleResult: (Int) -> Void
    let onCycleProject: (Int) -> Void

    var body: some View {
        HStack(spacing: 1) {
            GhostNavigationButton(systemName: "chevron.left", label: "Previous project", enabled: navigation.canCycleProjects) {
                onCycleProject(-1)
            }
            GhostNavigationButton(systemName: "chevron.right", label: "Next project", enabled: navigation.canCycleProjects) {
                onCycleProject(1)
            }
            if browseResults {
                Divider().frame(height: 13).padding(.horizontal, 3)
                GhostNavigationButton(systemName: "chevron.up", label: "Previous result", enabled: navigation.canCycleResults) {
                    onCycleResult(-1)
                }
                GhostNavigationButton(systemName: "chevron.down", label: "Next result", enabled: navigation.canCycleResults) {
                    onCycleResult(1)
                }
            }
        }
        .fixedSize()
        .padding(2)
        .background(Color.primary.opacity(0.035), in: Capsule())
    }
}

private struct GhostNavigationButton: View {
    let systemName: String
    let label: String
    var enabled = true
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(enabled ? (hovering ? Color.accentColor : Color.secondary) : Color.secondary.opacity(0.32))
                .frame(width: 21, height: 19)
                .background(Color.accentColor.opacity(enabled && hovering ? 0.12 : 0.001), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(label)
        .accessibilityLabel(label)
        .onHover { hovering = $0 }
    }
}

struct AppearanceCardPreview: View {
#if DEBUG
    @MainActor static func checkStaticSource() -> Bool {
        let sample = Self(preferences: .defaults, shortcutLabel: nil, scrollModifier: .option)
        let host = NSHostingView(rootView: sample.frame(width: 720, height: 320))
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 320)
        host.layoutSubtreeIfNeeded()
        guard let source = CardLayoutProbe.frames(in: host)["sampleSource"] else { return false }
        return source[2] > 0 && source[3] > 0
    }
#endif

    let preferences: PresentationPreferences
    let shortcutLabel: String?
    let scrollModifier: PopupScrollModifier
    var browseResults = false
    private let examples = [
        TicketLine(key: "NUNCID-36", state: "in-progress", title: "Navigate results spatially from anywhere", source: "ppm", metadata: "ticket · high priority", detail: "The current ticket stays fixed while clear previous and next destinations move around it."),
        TicketLine(key: "NUNCID-35", state: "done", title: "Open the source and read every neighboring ID", source: "ppm"),
        TicketLine(key: "#184", state: "review", title: "Refine source-aware matching", source: "gh"),
        TicketLine(key: "NUNCID-34", state: "done", title: "Remember a custom card size", source: "ppm"),
        TicketLine(key: "NUNCID-33", state: "done", title: "Pin directly without racing the popup", source: "ppm"),
        TicketLine(key: "NUNCID-37", state: "done", title: "Use F19 and other function keys as shortcuts", source: "ppm")
    ]

    var body: some View {
        let sampleLines = browseResults ? examples : [
            TicketLine(key: "NUNCID-36", state: "in-progress", title: "Keep the ticket in view",
                       source: "ppm", metadata: "ticket · high priority",
                       detail: "Pin the card while you work. Open the source to see the full conversation.")
        ]
        GeometryReader { proxy in
            let actualWidth = preferences.width == .custom ? preferences.customWidth : preferences.width.points
            let height = preferences.width == .custom ? preferences.customHeight : OverlayMetrics.preferredHeight(lines: sampleLines, sticky: true, preferences: preferences)
            let scale = OverlayMetrics.previewScale(
                contentWidth: actualWidth,
                availableWidth: max(1, proxy.size.width - 4),
                contentHeight: height
            )
            let baseline = OverlayMetrics.inspectionLayout(requested: CGSize(width: actualWidth, height: height),
                                                            lines: sampleLines, preferences: preferences, browseResults: browseResults)
            OverlayContent(lines: sampleLines, selectedIndex: 0, navigationGeneration: 0, navigationDirection: 1, sticky: true, shortcutLabel: shortcutLabel, statusText: nil, entry: nil, preferences: preferences, constrainedSize: CGSize(width: actualWidth, height: height), scrollModifier: scrollModifier, onClose: {}, onTogglePin: {}, onCycleResult: { _ in }, onCycleProject: { _ in }, browseResults: browseResults, baseline: baseline)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: actualWidth * scale, height: height * scale, alignment: .topLeading)
                .environment(\.isSampleCard, true)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Sample ticket card")
                .accessibilityValue("\(preferences.textSize.title) text, \(preferences.width.title) width, \(preferences.density.title) density, \(preferences.surface.title) surface")
                .frame(maxWidth: .infinity, alignment: .top)
        }
        .frame(height: min(300, OverlayMetrics.preferredHeight(lines: sampleLines, sticky: true, preferences: preferences)))
        .clipped()
    }
}

@MainActor private final class OverlayViewState: ObservableObject {
    @Published var permissionRequired = false
    var permissionFlow: ScreenRecordingPermissionFlow?
    @Published var navigation: InspectionNavigation = .all
    @Published var lines: [TicketLine] = []
    @Published var selectedIndex = 0
    @Published var navigationGeneration = 0
    @Published var navigationDirection = 1
    @Published var sticky = false
    @Published var shortcutLabel: String?
    @Published var focused = false
    @Published var statusText: String?
    @Published var readStatus: String?
    @Published var manualProject: String?

    let entry = OverlayEntry()
    let referenceCopy = ReferenceCopy()
    var visibleStatus: String? { status(for: entry.draft) }

    private func status(for draft: OverlayEntry.Draft) -> String? {
        if let retry, retry.pending { return "Checking \(retry.target)…" }
        if guidance == .project, let retry, retry.choosesTracker { return "\(retry.target) needs a tracker" }
        if let choice = retry?.confirmation { return choice.status }
        if draft.hint == .resolving, let key = draft.text { return "Checking \(key)…" }
        if draft.gitHub, let label = draft.text, label.hasPrefix("Checking ") { return label }
        if let manualProject, !draft.active, guidance == nil, trackerChoice == nil, retry == nil {
            return "Numbers use \(manualProject)"
        }
        guard detectionEnabled, !sticky, !permissionRequired, lines.isEmpty,
              !draft.active, statusText?.hasPrefix("Detection on") == true
        else { return statusText }
        return readStatus ?? statusText
    }

    func updateEntry(_ draft: OverlayEntry.Draft = .init()) {
        referenceCopy.setEditing(draft.active)
        guard entry.draft != draft else { return }
        // An empty, unpinned panel can swap between a slow-read notice
        // and its original prompt at the beginning or end of entry.
        if visibleStatus != status(for: draft) { objectWillChange.send() }
        entry.draft = draft
    }

    @Published var trackerChoice: TrackerChoice? {
        didSet {
            if oldValue?.id != trackerChoice?.id { oldValue?.selection.request = nil }
        }
    }
    @Published var guidance: EntryGuidance?
    @Published var retry: LookupAction?
    @Published var preferences = PresentationPreferences.load()
    @Published var scrollModifier = PopupScrollModifier.option
    @Published var browseResults = false
    @Published var liveResize = false
    @Published var zoomPercent = InspectionZoom.load().percent
    @Published var detectionEnabled = false
    @Published var baseline: OverlayMetrics.InspectionLayout?
    @Published var pointerInside = false
}

private struct OverlayRootView: View {
    @ObservedObject var state: OverlayViewState
    let onClose: () -> Void
    let onTogglePin: () -> Void
    let onCycleResult: (Int) -> Void
    let onCycleProject: (Int) -> Void
    let onDismissGuidance: () -> Void
    let onZoom: (Int) -> Void

    var body: some View {
        GeometryReader { proxy in
            if state.permissionRequired, let flow = state.permissionFlow {
                PermissionGuideView(flow: flow, onClose: onClose)
            } else {
            OverlayContent(
                lines: state.lines,
                selectedIndex: state.selectedIndex,
                navigationGeneration: state.navigationGeneration,
                navigationDirection: state.navigationDirection,
                sticky: state.sticky,
                shortcutLabel: state.shortcutLabel,
                statusText: state.visibleStatus,
                entry: state.entry,
                preferences: state.preferences,
                constrainedSize: proxy.size,
                scrollModifier: state.scrollModifier,
                onClose: onClose,
                onTogglePin: onTogglePin,
                onCycleResult: onCycleResult,
                onCycleProject: onCycleProject,
                navigation: state.navigation,
                browseResults: state.browseResults,
                guidance: state.guidance,
                retry: state.retry,
                onDismissGuidance: onDismissGuidance,
                trackerChoice: state.trackerChoice,
                liveResize: state.liveResize,
                zoomPercent: state.zoomPercent,
                detectionEnabled: state.detectionEnabled,
                focused: state.focused,
                baseline: state.baseline,
                chromeVisible: state.pointerInside,
                onZoom: onZoom
            )
            .environment(\.referenceCopy, state.visibleStatus == nil && state.guidance == nil && state.retry == nil
                ? state.referenceCopy : nil)
#if DEBUG
            // Setting the AppKit appearance alone does not change SwiftUI's
            // read-only contrast environment on a hosted Mac.
            .transformEnvironment(\._colorSchemeContrast) { value in
                if CardLayoutProbe.increasedContrast { value = .increased }
            }
#endif
            }
        }
    }
}

@MainActor final class OverlayController: NSObject, NSWindowDelegate {
    var manualEntryState: () -> (navigation: InspectionNavigation, project: String?) = { (.none, nil) }
    var onCycleProject: ((Int) -> Void)?
    var onExploreNavigation: ((Int, Bool) -> Bool)?
    var onRefreshSelection: (() -> Void)?
    var onClose: (() -> Void)?
    var onInput: ((PinnedInputEvent) -> Void)?
    var acceptsEntrySpace: () -> Bool = { false }
    var onConfirmGitHub: ((CandidateSpec) -> Void)?
    private var readPaste = { NSPasteboard.general.string(forType: .string) ?? "" }
    var onLeaveInput: (() -> Void)?
    var onPauseDraft: (() -> Void)?
    var onSelectionChange: ((TicketLine) -> Void)?
    var onExternalContentMayMove: (() -> Void)?
    var onTogglePin: (() -> Void)?
    var onPinStateChange: ((Bool) -> Void)?
    var onPresentationPreferencesChange: ((PresentationPreferences) -> Void)?

    private let panel: FocusablePanel
    private let viewState = OverlayViewState()
    private var permissionObserver: AnyCancellable?
    private var projectsObserver: AnyCancellable?
    // A manual card needs no pixels. This only changes which view is shown.
    // Permission and detection remain owned by the normal capture path.
    private var manualLookup: Bool { manualDefaults != nil }
    private var manualDefaults: UserDefaults? {
        didSet {
            guard manualDefaults !== oldValue else { return }
            // Only observe the saved context during an intentional manual session.
            manualObserver = manualDefaults.map { defaults in
                NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in self?.syncNavigation() }
            }
        }
    }
    private var manualObserver: AnyCancellable?
    private var requiresPermissionGuide: Bool { !manualLookup && viewState.permissionFlow?.needsGuidance == true }

    func configurePermissionGuide(_ flow: ScreenRecordingPermissionFlow) {
        viewState.permissionFlow = flow
        viewState.permissionRequired = requiresPermissionGuide
        permissionObserver = flow.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.manualLookup else { return }
                self.viewState.permissionRequired = self.requiresPermissionGuide
                if self.requiresPermissionGuide {
                    if self.hasHostChoice { self.clearRetry() } else { _ = self.cancelLookupReview() }
                    self.dismissGuidance()
                    self.setScrollOpacity(1, animated: false)
                }
                if self.panel.isVisible { self.renderInspection() }
            }
        }
    }
    // A screen choice can outlive its picker (Escape, guidance, refresh).
    // A visible result, accepted project or fresh card restores pin use.
    private(set) var awaitingScreenTracker = false
    private var displayedLines: [TicketLine] = [] {
        didSet { if !displayedLines.isEmpty { awaitingScreenTracker = false } }
    }
    private var selectedIndex = 0
    private var navigationGeneration = 0
    private var navigationDirection = 1
    private var queuedResultDirections: [Int] = []
    private var resultNavigationScheduled = false
    private var anchorMouse = CGPoint.zero
    struct MissedIssue {
        let project: String
        let number: Int
        // A changed or unavailable route has no confirmed destination.
        let tracker: Tracker?
    }
    // A missed key can be corrected while its status is on screen.
    // Replacing that status retires the attempted destination with it.
    private(set) var missedIssue: MissedIssue?
    private var manualMiss = false
    // A pending lookup belongs to its draft. Cancelling it restores the
    // underlying result, including any previous GitHub miss.
    var hasGitHubDraft: Bool { viewState.entry.draft.gitHub }
    var showingGitHubGuidance: Bool { viewState.guidance == .gitHub }
    private(set) var hasGitHubEntry = false
    private var statusText: String? { didSet { missedIssue = nil; manualMiss = false; hasGitHubEntry = false } }
    private var eventMonitor: Any?
    private var heldInputKeys = Set<UInt16>()
    private var scrollGeneration = 0
    private var removeGlobalScroll: (() -> Void)?
    private var observeGlobalScroll: (@escaping (NSEvent) -> Void) -> (() -> Void)? = { receive in
        guard let token = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: receive) else { return nil }
        return { NSEvent.removeMonitor(token) }
    }
    private var scrollPointer = { NSEvent.mouseLocation }
    private var preferenceObserver: NSObjectProtocol?
    private var interactionPreferenceObserver: NSObjectProtocol?
    private var screenParameterObserver: NSObjectProtocol?
    private var lastScrollAt = Date.distantPast
    var onScrollActivityChange: (() -> Void)?
    var hasScrollDeadline: Bool { scrollOpacityUntil != nil }
    private var scrollOpacityUntil: Date? {
        didSet {
            if (oldValue == nil) != (scrollOpacityUntil == nil) { onScrollActivityChange?() }
        }
    }
    private var scrollOpacityRestore: DispatchWorkItem?
    private var requestedScrollOpacity: CGFloat = 1
    private var opacityAnimation: Task<Void, Never>?
    private var isPositioningProgrammatically = false
    private var anchorNextFrameToTopRight = false
    private var pinnedPlacement: PinnedPlacement?
    private let windowDefaults: UserDefaults
    private var zoom: InspectionZoom
    private var presentationPreferences = PresentationPreferences.load()
    private var interactionPreferences = PopupInteractionPreferences.load()
    var browsesResults: Bool { interactionPreferences.browseResults }

    // Only the visible ticket can influence single-card sizing or accessibility.
    private var cardLines: [TicketLine] {
        browsesResults ? displayedLines : selectedLine.map { [$0] } ?? []
    }
    private(set) var isSticky = false

    var isChoosingTracker: Bool { viewState.trackerChoice != nil }
    var isVisible: Bool { panel.isVisible }
    var isActive: Bool { panel.isKeyWindow }
    var selectedLine: TicketLine? { displayedLines.indices.contains(selectedIndex) ? displayedLines[selectedIndex] : displayedLines.first }
    var containsPointer: Bool { panel.isVisible && panel.frame.contains(NSEvent.mouseLocation) }

#if DEBUG
    var debugOnProbeDisplay: Bool {
        guard let target = NuncidWindowPlacement.probeScreen else { return true }
        return panel.isVisible && panel.screen.map(screenID) == screenID(target) && target.frame.contains(panel.frame)
    }
    func debugSetPasteReader(_ reader: @escaping () -> String) { readPaste = reader }
    var debugNavigation: InspectionNavigation { viewState.navigation }
    func debugProjectArrow() { cycleProject(1) }
    func debugResultArrow() { cycleResult(1) }
    var debugCardLines: [TicketLine] { viewState.lines }
    func debugSetBrowsing(_ enabled: Bool) {
        var next = interactionPreferences
        next.browseResults = enabled
        applyInteractionPreferences(next)
    }

    // Exercise both button actions and the actual wheel handler. No event
    // is posted to the system and the pointer stays on its current screen.
    func debugNavigationInputs() -> Bool { debugNavigationFailure() == nil }

    func debugNavigationFailure(keeping hint: EntryGuidance? = nil) -> String? {
        func changed(after stage: String) -> String? {
            guard let hint else { return nil }
            guard debugNavigation == .none else { return "navigation enabled after \(stage)" }
            guard debugGuidance == hint else { return "hint changed after \(stage)" }
            return nil
        }
        if let failure = changed(after: "paste") { return failure }
        guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: 12, wheel2: 0, wheel3: 0) else { return "wheel creation failed" }
        let saved = lastScrollAt
        defer { lastScrollAt = saved }
        cycleResult(1)
        if let failure = changed(after: "result arrow") { return failure }
        cycleProject(-1)
        if let failure = changed(after: "project arrow") { return failure }
        let global = interactionPreferences.scrollModifier.eventFlag
        for (flags, inside, stage) in [(NSEvent.ModifierFlags(), true, "local wheel"),
                                       (.shift, true, "shift wheel"), (global, false, "global wheel")] {
            wheel.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
            guard let event = NSEvent(cgEvent: wheel) else { return "event conversion failed for \(stage)" }
            lastScrollAt = .distantPast
            navigateScroll(event, pointerInside: inside)
            if let failure = changed(after: stage) { return failure }
        }
        return nil
    }

    func debugOrderOutWithoutClosing() { panel.orderOut(nil) }
    var debugKeyHint: LiteralKeyHint? { viewState.entry.draft.hint }
    var debugInput: String? { viewState.entry.draft.text }
    var debugGuidance: EntryGuidance? { viewState.guidance }
    var debugChoice: TrackerChoice? { viewState.trackerChoice }
    var debugOnLookupReview: ((NSAlert) -> Void)?
    var debugReviewAction: (() -> Void)? {
        guard let action = viewState.retry, !action.pending else { return nil }
        return action.review
    }
    var debugHostAction: (() -> Void)? {
        guard let action = viewState.retry, action.confirmation != nil else { return nil }
        return action.submit
    }
    var debugReopenChoice: (() -> Void)? {
        guard let action = viewState.retry, action.choosesTracker else { return nil }
        return action.submit
    }
    var debugRetry: (() -> Void)? {
        guard let action = viewState.retry, case .retry = action.kind, !action.pending else { return nil }
        return action.submit
    }
    func debugChoiceKey(_ code: UInt16, modifiers: NSEvent.ModifierFlags = []) -> Bool {
        guard viewState.trackerChoice != nil else { return false }
        return handleEditingKey(code, modifiers: modifiers)
    }
    func debugReturn(repeated: Bool = false, release: Bool = false) -> Bool {
        debugEditingKey(36, repeated: repeated, release: release)
    }
    func debugEditingKey(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], repeated: Bool = false,
                         release: Bool = false) -> Bool {
        let text = code == 51 ? "\u{7F}" : code == 117 ? "\u{F728}" : "\r"
        guard debugOnProbeDisplay else { return false }
        panel.makeKeyAndOrderFront(nil)
        guard panel.isKeyWindow, let event = NSEvent.keyEvent(with: release ? .keyUp : .keyDown, location: .zero,
            modifierFlags: flags, timestamp: 0, windowNumber: panel.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: code)
        else { return false }
        let result = localEvent(event)
        return release ? result === event : result == nil
    }
    var debugTrackerFrame: CGRect { panel.frame }
    var debugVisibleStatus: String? { viewState.visibleStatus }
    var debugPermissionGuideVisible: Bool { panel.isVisible && viewState.permissionRequired }
    var debugPermissionWindow: NSWindow? { debugPermissionGuideVisible ? panel : nil }
    /// Exercise the real panel transitions with a private event source.
    func checkGlobalScroll(near point: CGPoint) -> [String] {
        debugSetBrowsing(true)
        guard windowDefaults !== UserDefaults.standard, !isVisible, removeGlobalScroll == nil,
              let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: 12, wheel2: 0, wheel3: 0) else {
            return ["a hidden card must start without a global scroll monitor"]
        }
        var active = 0, peak = 0, installs = 0, moves = 0, invalidations = 0, feedback = 0
        var live: ((NSEvent) -> Void)?, retired: ((NSEvent) -> Void)?
        observeGlobalScroll = { handler in
            installs += 1
            active += 1
            peak = max(active, peak)
            live = handler
            return { active -= 1; retired = handler; live = nil }
        }
        defer { hide() }
        onExploreNavigation = { _, _ in moves += 1; return true }
        onExternalContentMayMove = { invalidations += 1 }
        onScrollActivityChange = { feedback += 1 }
        interactionPreferences.restorePinned = true
        let sample = TicketLine(key: "SAMPLE-42", state: "open", title: "Test", source: "ppm")
        for (index, modifier) in PopupScrollModifier.allCases.enumerated() {
            interactionPreferences.scrollModifier = modifier
            wheel.flags = CGEventFlags(rawValue: UInt64(modifier.eventFlag.rawValue))
            switch index {
            case 0: show([sample], near: point)
            case 1: showExploration([], status: "Ready", near: point)
            case 2: openPinned()
            default: restorePinnedIfNeeded()
            }
            guard debugOnProbeDisplay, let send = live, let event = NSEvent(cgEvent: wheel) else {
                return ["missing scroll registration on an open card"]
            }
            let outside = CGPoint(x: panel.frame.minX - 1, y: panel.frame.minY)
            scrollPointer = { outside }
            let start = (invalidations, feedback)
            retired?(event)
            guard moves == index, (invalidations, feedback) == start else { return ["stale scroll reached a new card"] }
            send(event)
            guard moves == index + 1, invalidations == start.0 + 1, feedback > start.1 else {
                return ["first outside scroll lost navigation or feedback"]
            }
            let middle = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
            scrollPointer = { middle }
            send(event)
            guard invalidations == start.0 + 1 else { return ["global scroll interfered inside the panel"] }
            pin()
            unpin()
            showExploration([], status: "Ready", near: point, refreshing: true)
            guard installs == index + 1, active == 1, peak == 1 else { return ["duplicate scroll registration"] }
            lastScrollAt = .distantFuture
            hide()
            hide()
            guard active == 0, live == nil, !hasScrollDeadline else { return ["hidden card kept a scroll listener"] }
        }
        let other = TicketLine(key: "SAMPLE-43", state: "open", title: "Next", source: "ppm")
        showExploration([sample, other], selecting: other.id, status: nil, near: point)
        pin()
        guard let queued = live else { return ["Browse did not restore the wheel listener"] }
        debugSetBrowsing(false)
        guard active == 0, live == nil, isSticky, debugCardLines == [other], selectedLine == other else {
            return ["single view kept a listener, neighbor or wrong selection"]
        }
        var projects = 0
        onCycleProject = { _ in projects += 1 }
        let before = (moves, invalidations, feedback)
        for modifier in PopupScrollModifier.allCases {
            interactionPreferences.scrollModifier = modifier
            for flags: NSEvent.ModifierFlags in [[], .shift, .option, modifier.eventFlag, [.shift, .option]] {
                wheel.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
                guard let event = NSEvent(cgEvent: wheel) else { return ["cannot make single ticket wheel input"] }
                lastScrollAt = .distantPast
                queued(event)
                guard localEvent(event) === event else { return ["single view intercepted ordinary scrolling"] }
                navigateScroll(event, pointerInside: true)
                navigateScroll(event, pointerInside: false)
                guard (moves, invalidations, feedback) == before, !hasScrollDeadline, projects == 0,
                      selectedLine == other else { return ["wheel reached a single ticket"] }
            }
        }
        debugSetBrowsing(true)
        guard active == 1, peak == 1, debugCardLines == [sample, other], selectedLine == other, isSticky else {
            return ["return to Browse lost the pinned selection"]
        }
        print("Single ticket ignored local and retired wheel callbacks and restored the pinned selection")
        print("Hidden card released the wheel monitor and all four modifiers resumed on the first event")
        return []
    }

    /// Call the exact closure handed to AppKit. No system events are posted.
    func checkLocalInput(near point: CGPoint) -> [String] {
        guard windowDefaults !== UserDefaults.standard else { return ["input test requires isolated preferences"] }
        let saved = onInput, originalPaste = readPaste, originalSpace = acceptsEntrySpace
        var reads = 0
        readPaste = { reads += 1; return "SAMPLE-42" }
        defer { onInput = saved; readPaste = originalPaste; acceptsEntrySpace = originalSpace; hide() }
        var entries: [String] = []
        onInput = { input in
            switch input {
            case let .letters(text), let .digits(text), let .text(text): entries.append(text)
            case .escape: entries.append("escape")
            case .submit: entries.append("return")
            case .backspace: entries.append("delete")
            case .hyphen: entries.append("-")
            case .paste: entries.append("paste")
            }
        }
        showExploration([], status: "Ready", near: point)
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [],
                 window: Int? = nil, repeated: Bool = false, release: Bool = false) -> NSEvent? {
            NSEvent.keyEvent(with: release ? .keyUp : .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                            windowNumber: window ?? panel.windowNumber, context: nil,
                            characters: text, charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: code)
        }
        guard let a = key(0, "a"), let dash = key(27, "-"), let digit = key(19, "2"),
              let submit = key(36, "\r"), let delete = key(51, "\u{7F}"), let esc = key(53, "\u{1B}"),
              let next = key(125, "\u{F701}"), let tab = key(48, "\t"), let quit = key(12, "q", .command),
              let unrelated = key(0, "a", window: 0), a.window === panel else { return ["missing local key fixture"] }
        guard let paste = key(9, "v", .command), let otherPaste = key(9, "v", .command, window: 0),
              let plus = key(24, "+", [.command, .shift]), let direct = key(30, "+", .command),
              let equal = key(24, "=", .command), let minus = key(27, "-", [.command, .capsLock]),
              let reset = key(29, "0", .command), let keypad = key(82, "0", [.command, .numericPad]),
              !panel.isKeyWindow, localEvent(plus) === plus, localEvent(a) === a, localEvent(paste) === paste,
              reads == 0, entries.isEmpty else { return ["inactive card consumed a key or read the clipboard"] }
        panel.makeKeyAndOrderFront(nil)
        guard panel.isKeyWindow, debugOnProbeDisplay else { return ["missing focused card for input test"] }
        let editor = NSTextView(frame: .zero)
        panel.contentView?.addSubview(editor)
        guard panel.makeFirstResponder(editor), localEvent(plus) === plus, panel.makeFirstResponder(nil) else {
            return ["a text editor lost its own zoom command"]
        }
        editor.removeFromSuperview()
        guard let other = key(24, "+", .command, window: 0), localEvent(other) === other,
              let system = key(27, "-", [.command, .option]), localEvent(system) === system,
              let control = key(29, "0", [.command, .control]), localEvent(control) === control,
              zoom.percent == 100, windowDefaults.object(forKey: InspectionZoom.key) == nil else {
            return ["zoom consumed another command or changed settings without focus"]
        }
        pin()
        setInput("SAMPLE-42", keyHint: .submit)
        let frame = panel.frame
        guard localEvent(minus) == nil, zoom.percent == 90,
              abs(frame.maxX - panel.frame.maxX) < 1, abs(frame.maxY - panel.frame.maxY) < 1,
              localEvent(plus) == nil, zoom.percent == 100, localEvent(direct) == nil, zoom.percent == 110,
              localEvent(keypad) == nil, zoom.percent == 100, localEvent(equal) == nil, zoom.percent == 110,
              InspectionZoom.load(defaults: windowDefaults) == zoom, debugInput == "SAMPLE-42",
              debugOnProbeDisplay, panel.isKeyWindow, entries.isEmpty, reads == 0 else {
            return ["focused zoom lost the draft, focus, anchor or saved percentage"]
        }
        setInput(nil)
        for event in [a, dash, digit, delete, submit, esc] {
            guard localEvent(event) == nil else { return ["handled key returned to AppKit"] }
        }
        let expected = ["a", "-", "2", "delete", "return", "escape"]
        guard entries == expected, localEvent(tab) === tab, localEvent(quit) === quit,
              localEvent(unrelated) === unrelated else { return ["card swallowed unrelated keys or processed input twice"] }
        guard let decimal = key(65, ",", .numericPad), let mixed = key(47, "4.2"), let space = key(49, " "),
              let chord = key(47, ".", .command), localEvent(chord) === chord, localEvent(next) === next,
              localEvent(space) === space else { return ["text entry swallowed an unrelated key"] }
        setInput("SAND-4")
        guard localEvent(space) === space else { return ["a pending header intercepted Space"] }
        replacePinnedResults([TicketLine(key: "SAND-4", state: "open", title: "Test", source: "ppm")])
        guard debugInput == "SAND-4", localEvent(space) === space else { return ["a finished header intercepted Space"] }
        acceptsEntrySpace = { true }
        guard localEvent(decimal) == nil, localEvent(mixed) == nil, localEvent(space) == nil,
              entries == expected + [",", "4.2", " "], localEvent(tab) === tab, localEvent(next) === next else {
            return ["a draft filtered out a separator or swallowed navigation"]
        }
        entries.removeLast(3)
        acceptsEntrySpace = originalSpace
        setInput(nil)
        guard localEvent(otherPaste) === otherPaste, reads == 0 else { return ["another window triggered a paste"] }
        let accepted: [NSEvent.ModifierFlags] = [.command, [.command, .shift], [.command, .option, .shift]]
        let unrelatedChords: [NSEvent.ModifierFlags] = [
            [.command, .control], [.command, .option], [.command, .control, .shift], [.command, .function]
        ]
        for caps in [NSEvent.ModifierFlags(), .capsLock] {
            for chord in accepted {
                let flags = chord.union(caps)
                let before = reads
                guard let first = key(9, "V", flags), let held = key(9, "V", flags, repeated: true),
                      localEvent(first) == nil, reads == before + 1, entries == expected + ["paste"],
                      localEvent(held) == nil, reads == before + 1, entries == expected + ["paste"] else {
                    return ["a deliberate paste must read and deliver once per key press"]
                }
                entries.removeLast()
            }
        }
        guard let releaseReturn = key(36, "\r", release: true), let releaseEnter = key(76, "\u{3}", .numericPad, release: true),
              let heldReturn = key(36, "\r", repeated: true), let heldEnter = key(76, "\u{3}", .numericPad, repeated: true),
              let otherReturn = key(36, "\r", window: 0, repeated: true),
              let enter = key(76, "\u{3}", .numericPad), let heldDelete = key(51, "\u{7F}", repeated: true),
              let heldArrow = key(125, "\u{F701}", repeated: true), localEvent(otherReturn) === otherReturn,
              let heldLetter = key(0, "a", repeated: true), let heldDigit = key(19, "2", repeated: true),
              localEvent(heldReturn) == nil, localEvent(heldEnter) == nil, localEvent(enter) == nil, entries == expected,
              localEvent(releaseEnter) === releaseEnter, localEvent(enter) == nil,
              localEvent(heldLetter) == nil, localEvent(heldDigit) == nil, localEvent(heldDelete) == nil,
              entries == expected + ["return", "a", "2", "delete"]
        else { return ["held submission, fresh Enter or repeated editing crossed input boundaries"] }
        entries.removeLast(4)
        var choices: [Tracker] = []
        guard chooseTracker(for: "SAMPLE-42", options: [.ppm, .pma], verified: true, completion: {
            if let tracker = $0 { choices.append(tracker) }
        }), let pending = debugChoice else { return ["missing pending tracker choice"] }
        guard localEvent(decimal) === decimal, localEvent(mixed) === mixed, entries == expected,
              localEvent(reset) == nil, zoom.percent == 100, debugChoice?.id == pending.id,
              debugChoice?.highlighted == pending.highlighted, choices.isEmpty else {
            return ["zoom reset disturbed a pending tracker choice"]
        }
        for chord in unrelatedChords {
            for caps in [NSEvent.ModifierFlags(), .capsLock] {
                for repeated in [false, true] {
                    guard let event = key(9, "v", chord.union(caps), repeated: repeated),
                          localEvent(event) === event, reads == 6, entries == expected,
                          debugChoice?.id == pending.id, choices.isEmpty else {
                        return ["an unrelated shortcut read the clipboard or changed the tracker choice"]
                    }
                }
            }
        }
        guard let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                 wheel1: 12, wheel2: 0, wheel3: 0).flatMap({ NSEvent(cgEvent: $0) }),
              localEvent(scroll) === scroll, localEvent(next) == nil, localEvent(heldArrow) == nil,
              localEvent(heldReturn) == nil, localEvent(heldEnter) == nil,
              localEvent(submit) == nil, localEvent(enter) == nil, choices.isEmpty,
              localEvent(releaseEnter) === releaseEnter, localEvent(submit) == nil, choices.isEmpty,
              localEvent(releaseReturn) === releaseReturn, debugChoice?.highlighted == 1, localEvent(submit) == nil,
              choices == [.pma], entries == expected else { return ["picker must own scroll and handle selection once"] }
        func ignoresModifiedSubmit() -> Bool {
            let chords: [NSEvent.ModifierFlags] = [.shift, .command, .option, .control, [.shift, .command]]
            for (press, release) in [(submit, releaseReturn), (enter, releaseEnter)] {
                for flags in chords {
                    guard localEvent(release) === release,
                          let event = key(press.keyCode, press.characters ?? "", flags.union(press.modifierFlags)),
                          localEvent(event) == nil, localEvent(press) == nil, localEvent(release) === release,
                          choices == [.pma], entries == expected else { return false }
                }
            }
            return true
        }
        setInput("SAMPLE-42")
        guard ignoresModifiedSubmit(), debugInput == "SAMPLE-42" else { return ["shortcut submitted an ordinary draft"] }
        setInput("SAMPLE-42", keyHint: .submit)
        guard ignoresModifiedSubmit(), chooseTracker(for: "SAMPLE-42", options: [.ppm], verified: true, completion: {
            if let tracker = $0 { choices.append(tracker) }
        }), localEvent(next) == nil, ignoresModifiedSubmit(), debugChoice?.highlighted == 0,
              let fnEnter = key(76, "\u{3}", [.function, .numericPad, .capsLock]), localEvent(fnEnter) == nil,
              choices == [.pma, .ppm], entries == expected else { return ["modified tracker confirmation or Fn-Enter routing"] }
        print("Modified Return kept drafts and tracker choices pending until a fresh keypad Enter")
        hide()
        guard localEvent(plus) === plus, localEvent(a) === a, localEvent(scroll) === scroll,
              localEvent(paste) === paste, reads == 6, entries == expected else {
            return ["hidden card intercepted an event"]
        }
        let copyFailures = checkReferenceCopy(near: point)
        if !copyFailures.isEmpty { return copyFailures }
        configurePermissionGuide(ScreenRecordingPermissionFlow(granted: false, appURL: nil))
        showExploration([], status: "Ready", near: point)
        panel.makeKeyAndOrderFront(nil)
        guard panel.isKeyWindow, requiresPermissionGuide, localEvent(plus) === plus, zoom.percent == 100 else {
            return ["zoom intercepted a key in the permission guide"]
        }
        return []
    }

    func checkEarlyChoice(near point: CGPoint) async -> [String] {
        guard windowDefaults !== UserDefaults.standard else { return ["tracker test requires isolated preferences"] }
        zoom = InspectionZoom(30)
        showExploration([], status: "Ready", near: point)
        defer { hide() }
        let prefix = String(repeating: "W", count: 63)
        let options = [Tracker(rawValue: prefix + "W")!, .pma, Tracker(rawValue: prefix + "A")!]
        var replies: [Tracker] = []
        func present() -> Bool {
            chooseTracker(for: "LONGPROJECT1-9223372036854775807", options: options, verified: false) {
                if let tracker = $0 { replies.append(tracker) }
            }
        }
        func visible(_ choice: TrackerChoice, _ index: Int) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while !choice.selection.isVisible(index) && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return choice.selection.isVisible(index) && debugChoice?.highlighted == index && replies.isEmpty
        }
        // No layout or actor yield before Up. The view can first appear
        // with a selection that already points outside the viewport.
        guard debugOnProbeDisplay, present(), debugChoiceKey(126), let first = debugChoice,
              await visible(first, 2) else { return ["early Up did not reveal the final tracker"] }
        guard debugChoiceKey(125), await visible(first, 0) else {
            return ["Down did not wrap to the first tracker"]
        }
        // A retiring row can report after the visible one, even for
        // the same index if the user has already wrapped back to it.
        let retired = NSView(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
        first.selection.register(retired, at: 2)
        guard first.selection.isVisible(0), !first.selection.isVisible(2) else {
            return ["a late tracker marker displaced the first row"]
        }
        first.selection.register(retired, at: 0)
        guard first.selection.isVisible(0) else { return ["a detached duplicate hid the selected tracker"] }
        print("Late and duplicate tracker markers kept the visible row")
        guard debugChoiceKey(126), cancelTrackerChoice(), present(), debugChoiceKey(125),
              let second = debugChoice, second.id != first.id, await visible(second, 0) else {
            return ["a replaced tracker choice did not start at its first row"]
        }
        guard debugChoiceKey(126), await visible(second, 2) else {
            return ["Up did not reveal the last tracker in a replacement"]
        }
        guard debugReturn() else { return ["replacement did not receive Return"] }
        guard replies == [options[2]], debugChoice == nil else {
            return ["a replaced tracker choice answered the wrong row"]
        }
        print("Early Up revealed the last tracker and a replacement confirmed only its own visible row")
        // A first layout can fit the whole list. Shrinking it after Up
        // changes neither the chosen index nor the Return request.
        replies.removeAll()
        guard debugOnProbeDisplay, let screen = NuncidWindowPlacement.probeScreen ?? panel.screen else {
            return ["missing tracker display"]
        }
        func resize(_ height: CGFloat) -> Bool {
            let size = CGSize(width: 300, height: height)
            let origin = PanelPlacement.clamped(origin: panel.frame.origin, size: size, visibleFrame: screen.visibleFrame)
            let frame = CGRect(origin: origin, size: size)
            guard screen.visibleFrame.contains(frame) else { return false }
            panel.setFrame(frame, display: true)
            panel.contentView?.layoutSubtreeIfNeeded()
            return debugOnProbeDisplay && panel.frame.size == size
        }
        guard resize(198), present(), debugChoiceKey(126), let resized = debugChoice,
              await visible(resized, 2) else { return ["missing last tracker before resizing"] }
        guard resize(131), await visible(resized, 2) else { return ["shrinking the list hid the last tracker"] }
        guard resize(130), await visible(resized, 2) else { return ["one-point change clipped the last tracker"] }
        guard cancelTrackerChoice(), replies.isEmpty else { return ["resize confirmed a tracker"] }
        print("Tracker selection stayed fully visible through compact and one-point resizes")
        return []
    }

    func checkScrolledChoice(near point: CGPoint) async -> [String] {
        guard windowDefaults !== UserDefaults.standard else { return ["tracker test requires isolated preferences"] }
        showExploration([], status: "Ready", near: point)
        defer { hide() }
        var replies: [Tracker] = []
        let options = (1...24).map { Tracker(rawValue: "demo-\($0)")! }
        guard debugOnProbeDisplay, chooseTracker(for: "SAMPLE-42", options: options, verified: false, completion: {
            if let tracker = $0 { replies.append(tracker) }
        }), let choice = debugChoice else { return ["missing scrollable tracker list"] }
        panel.contentView?.layoutSubtreeIfNeeded()
        guard debugChoiceKey(125) else { return ["missing tracker arrow"] }
        func firstVisible() async -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while !choice.selection.isVisible(0) && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return choice.selection.isVisible(0)
        }
        guard await firstVisible(), let scroll = choice.selection.visibleRow(at: 0)?.enclosingScrollView,
              let document = scroll.documentView else { return ["missing visible first tracker or scroller"] }
        let clip = scroll.contentView
        let selection = choice.selection
        func firstScrollWins() async -> Bool {
            guard selection.request != nil, selection.isVisible(0), clip.window != nil else { return false }
            let commands = selection.scrollCommands
            let bottom = CGPoint(x: 0, y: document.bounds.height - clip.bounds.height)
            clip.scroll(to: bottom)
            scroll.reflectScrolledClipView(clip)
            guard selection.request == nil, !selection.isVisible(0), clip.bounds.origin == bottom else { return false }
            // Let any already queued reveal reach its identity check.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            return clip.bounds.origin == bottom && selection.scrollCommands == commands &&
                !selection.isVisible(0) && replies.isEmpty
        }
        guard await firstScrollWins() else { return ["first manual tracker scroll lost after initial layout"] }
        // Hold the first request before its final identity check. A
        // round trip through two offscreen positions must revoke it.
        selection.holdReveal = true
        defer { selection.holdReveal = false; selection.deferredReveal = nil }
        guard !selection.isVisible(0), debugReturn(), replies.isEmpty, debugReturn(release: true) else {
            return ["hidden tracker answered before the scroll barrier"]
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while selection.deferredReveal == nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard let release = selection.deferredReveal, selection.request != nil else {
            return ["tracker reveal did not reach the scroll barrier"]
        }
        let bottom = clip.bounds.origin
        let commands = selection.scrollCommands
        clip.scroll(to: CGPoint(x: bottom.x, y: bottom.y - 40))
        scroll.reflectScrolledClipView(clip)
        guard clip.bounds.origin != bottom, selection.request == nil, !selection.isVisible(0) else {
            return ["manual scrolling failed to cancel a pending reveal"]
        }
        clip.scroll(to: bottom)
        scroll.reflectScrolledClipView(clip)
        selection.holdReveal = false
        selection.deferredReveal = nil
        release()
        panel.contentView?.layoutSubtreeIfNeeded()
        guard clip.bounds.origin == bottom, selection.scrollCommands == commands,
              !selection.isVisible(0), replies.isEmpty, debugChoice?.id == choice.id, debugChoice?.highlighted == 0 else {
            return ["cancelled tracker reveal moved or answered after manual scrolling"]
        }
        print("Manual scroll cancelled a pending tracker reveal even after returning to the same offset")
        guard !selection.isVisible(0), debugReturn(), replies.isEmpty,
              debugChoice?.highlighted == 0, debugChoice?.id == choice.id, await firstVisible(),
              debugReturn(repeated: true), replies.isEmpty, debugReturn(release: true) else {
            return ["hidden tracker submitted or lost the reveal after cancellation"]
        }
        guard debugOnProbeDisplay, let screen = NuncidWindowPlacement.probeScreen ?? panel.screen else {
            return ["missing display for the first scroll after resize"]
        }
        let oldSize = clip.frame.size
        var size = panel.frame.size
        size.height += size.height >= InspectionZoom.minimumWindow.height + 16 ? -16 : 16
        let origin = PanelPlacement.clamped(origin: panel.frame.origin, size: size, visibleFrame: screen.visibleFrame)
        let frame = CGRect(origin: origin, size: size)
        guard screen.visibleFrame.contains(frame) else { return ["scroll resize outside probe display"] }
        panel.setFrame(frame, display: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        guard debugOnProbeDisplay, clip.frame.size != oldSize, await firstVisible(), await firstScrollWins() else {
            return ["first manual tracker scroll lost after resizing"]
        }
        print("First manual tracker scroll won after initial layout and a viewport resize")
        guard !choice.selection.isVisible(0), debugReturn(), replies.isEmpty,
              debugChoice?.highlighted == 0, debugChoice?.id == choice.id, await firstVisible(),
              debugReturn(repeated: true), replies.isEmpty, debugReturn(release: true),
              debugReturn(), replies == [options[0]], debugChoice == nil else {
            return ["hidden tracker submitted or fresh visible confirmation lost"]
        }
        print("Hidden tracker revealed without a read and confirmed exactly once on fresh Return")
        return []
    }

    private func checkReferenceCopy(near point: CGPoint) -> [String] {
        let board = NSPasteboard.withUniqueName()
        let directory = TrackerDirectory.shared
        let saved = (directory.connections, directory.projects)
        defer {
            hide()
            directory.replace(connections: saved.0, projects: saved.1, persist: false)
            board.releaseGlobally()
        }
        func configure(_ urls: [String]) {
            directory.replace(connections: [.init(tracker: .ppm, endpoints: urls)], projects: [], persist: false)
        }
        let copy = viewState.referenceCopy
        var writes = 0
        func perform(_ action: SourceReference.Action, _ target: SourceReference) -> String {
            copy.perform(action, on: target) { text in
                writes += 1
                return ReferenceCopy.write(text, to: board)
            }
        }
        let boardRevision = board.changeCount
        let names = ["acme", "ACME", "Acme", String(repeating: "W", count: 64), "offline"]
        let profiles = names.enumerated().compactMap { index, name in
            TrackerConnection.validated(name: name, endpoints: index == 4 ? [] : ["https://service-\(index).invalid"])
        }
        directory.replace(connections: profiles, projects: [], persist: false)
        for name in names {
            let item = TicketLine(key: "TEST-42", state: "open", title: "", source: name)
            let caption = SourceCaption(item)
            guard let target = SourceReference(item), caption.badge == name, caption.record == "TEST-42 on \(name)",
                  (target.destination == nil) == (name == "offline"),
                  caption.help(for: target) == (name == "offline" ? "TEST-42 on offline. Control-click to copy the ticket key."
                      : "Open TEST-42 on \(name). Control-click to copy the ticket key or link.") else {
                return ["tracker source lost case, link availability or copy help"]
            }
        }
        for repo in ["blue/widget", "red/widget", "blue/project"] {
            for (key, path, id) in [("#42", "pull", "pr"), ("Run 42", "actions/runs", "run")] {
                let item = TicketLine(key: key, state: "open", title: "", source: "gh", metadata: repo + " · note",
                                      destination: "https://github.com/\(repo)/\(path)/42", identity: "\(id):\(repo):42")
                let caption = SourceCaption(item)
                guard let target = SourceReference(item), caption.badge == repo,
                      caption.label(linked: true) == "Open \(key) in \(repo) on GitHub",
                      caption.help(for: target) == "Open \(key) in \(repo) on GitHub. Control-click to copy the link." else {
                    return ["GitHub identity missing or confused in source label"]
                }
            }
        }
        let stale = TicketLine(key: "#42", state: "", title: "", source: "gh", metadata: "blue/widget",
                               destination: "https://github.com/red/widget/pull/42")
        guard SourceReference(stale) == nil, SourceCaption(stale).badge == "GitHub",
              board.changeCount == boardRevision else { return ["stale repository advertised or clipboard touched"] }
        print("Tracker spelling and verified repositories distinguished for opening and copying")
        configure(["https://example.invalid/team"])
        let line = TicketLine(key: "SAMPLE-73", state: "open", title: "Not copied", source: "ppm",
                              detail: "Not copied", destination: "https://example.invalid/stale")
        let updated = TicketLine(key: line.key, state: "done", title: "Changed", source: line.source)
        let before = board.changeCount
        showExploration([line], status: nil, near: point)
        guard let ticket = SourceReference(line), EnvironmentValues().referenceCopy == nil, debugOnProbeDisplay,
              ["SAMPLE-73\nExtra", "sample-73", "\u{017F}AMPLE-73", "SAMPLE-073", "SAMPLE-0"].allSatisfy({
                  SourceReference(TicketLine(key: $0, state: "", title: "", source: "ppm")) == nil
              }),
              SourceReference(TicketLine(key: line.key, state: "", title: "", source: "pma")) == nil,
              SourceReference(TicketLine(key: "#42", state: "", title: "", source: "gh",
                  metadata: "example/project", destination: "https://github.com/example/project/pull/41")) == nil,
              board.changeCount == before, perform(.key, ticket) == "Copied",
              board.string(forType: .string) == line.key, board.string(forType: .html) == nil,
              perform(.link, ticket) == "Copied", board.string(forType: .string) == "https://example.invalid/team/p/SAMPLE/SAMPLE-73"
        else { return ["reference copy did not isolate the validated key and current primary link"] }
        let previous = board.changeCount
        setInput(line.key)
        guard perform(.key, ticket) == "Not copied" else { return ["copy allowed a pending lookup of the same key"] }
        replacePinnedResults([line], selecting: line.key)
        guard copy.perform(.key, on: ticket, write: { _ in false }) == "Copy failed" else {
            return ["a confirmed lookup lost copy or reported false success"]
        }
        showGuidance(.number)
        guard perform(.key, ticket) == "Not copied" else { return ["a prompt allowed copy"] }
        dismissGuidance()
        guard chooseTracker(for: line.key, options: [.ppm, .pma], verified: true, completion: { _ in }),
              perform(.link, ticket) == "Not copied", cancelTrackerChoice() else { return ["choice allowed copy"] }
        replacePinnedResults([updated])
        guard perform(.key, ticket) == "Not copied" else { return ["copy accepted a stale menu after refresh"] }
        replacePinnedResults([line])
        configure([])
        guard perform(.link, ticket) == "Not copied", perform(.key, ticket) == "Not copied",
              let offline = SourceReference(line), perform(.link, offline) == "Not copied", writes == 2,
              board.changeCount == previous, perform(.key, offline) == "Copied",
              board.string(forType: .string) == line.key else { return ["copy ignored a removed endpoint"] }
        for (key, identity, path) in [("#42", "pr:example/project:42", "pull/42"),
                                     ("Run 42", "run:example/project:42", "actions/runs/42")] {
            let url = "https://github.com/example/project/\(path)"
            let result = TicketLine(key: key, state: "open", title: "Not copied", source: "gh",
                                    metadata: "example/project · extra", destination: url, identity: identity)
            showExploration([result], status: nil, near: point)
            guard let target = SourceReference(result), perform(.key, target) == "Not copied", perform(.link, target) == "Copied",
                  board.string(forType: .string) == url else { return ["GitHub copy must keep the validated repository"] }
            hide()
            guard perform(.link, target) == "Not copied" else { return ["hidden result still allowed copy"] }
        }
        return writes == 5 ? [] : ["unexpected pasteboard write count"]
    }

    func checkBackgroundRefresh(near point: CGPoint) -> [String] {
        let first = TicketLine(key: "FIX-1", state: "open", title: "First", source: "ppm")
        let updated = TicketLine(key: first.key, state: "done", title: "Updated", source: first.source,
                                 destination: "https://example.invalid/updated")
        let neighbor = TicketLine(key: "FIX-2", state: "open", title: "Second", source: "ppm")
        showExploration([first], status: nil, near: point)
        var changes = 0
        let observation = viewState.objectWillChange.sink { _ in changes += 1 }
        defer { observation.cancel(); hide() }
        for _ in 0..<120 { showExploration([first], status: nil, near: point, refreshing: true) }
        guard changes == 0 else { return ["identical completions must not republish the card"] }
        showExploration([first], status: nil, near: point)
        guard changes > 0 else { return ["explicit selection still presents the same card"] }
        showExploration([updated], status: nil, near: point, refreshing: true)
        guard viewState.lines == [updated] else { return ["changed content with the same identity must render"] }
        showExploration([updated, neighbor], status: nil, near: point, refreshing: true)
        guard viewState.lines == [updated, neighbor] else { return ["a new neighbor must render"] }
        showExploration([updated, neighbor], selecting: neighbor.id, status: nil, near: point, refreshing: true)
        guard viewState.selectedIndex == 1 else { return ["an updated selection must render"] }
        showExploration([], status: "Checking", near: point, refreshing: true)
        showExploration([], status: "Not found", near: point, refreshing: true)
        guard viewState.statusText == "Not found" else { return ["a changed status must render"] }
        showExploration([updated, neighbor], status: nil, near: point)
        let entryFrame = panel.frame
        let baseline = viewState.baseline
        var rows = 0, layouts = 0
        let row = viewState.entry.objectWillChange.sink { _ in rows += 1 }
        let layout = viewState.$baseline.dropFirst().sink { _ in layouts += 1 }
        defer { row.cancel(); layout.cancel() }
        changes = 0
        for n in 0..<200 { setInput("FIX-\(n)", keyHint: .submit) }
        for _ in 0..<200 { setInput("FIX-199", keyHint: .submit) }
        guard changes == 0, rows == 200, layouts == 0, baseline == viewState.baseline,
              panel.frame == entryFrame, selectedLine == updated, debugInput == "FIX-199",
              debugKeyHint == .submit else { return ["typing republished or resized the result card"] }
        setInput("FIX-199", keyHint: .incomplete)
        guard rows == 201, debugKeyHint == .incomplete else { return ["missing Return hint change"] }
        setInput("12", projectPreview: "FIX")
        setInput("12", projectPreview: "OTHER")
        guard rows == 203, debugKeyHint == nil, viewState.entry.draft.preview == "OTHER",
              changes == 0, layouts == 0 else { return ["project preview must update only the input row"] }
        setInput("12", projectPreview: "FIX")
        showExploration([first], status: nil, near: point, refreshing: true)
        guard viewState.entry.draft.text == "12", viewState.entry.draft.preview == "FIX" else { return ["completion interrupted editing"] }
        setInput("FIX-", keyHint: .incomplete)
        let prompt = "Detection on · Point at an ID"
        showExploration([], status: prompt, near: point)
        guard viewState.entry.draft == .init() else { return ["new results retained input or Return hint"] }
        setDetectionEnabled(true)
        let frame = panel.frame
        let key = panel.isKeyWindow
        changes = 0
        for _ in 0..<120 { setReadStatus("Reading text…") }
        guard changes == 1, panel.frame == frame, panel.isKeyWindow == key, debugOnProbeDisplay,
              viewState.visibleStatus == "Reading text…" else { return ["read feedback must update once in place"] }
        changes = 0
        setInput("F", projectPreview: "FIX")
        setInput("FI", projectPreview: "FIX")
        guard changes == 1, viewState.visibleStatus == prompt else { return ["entry must hide progress once"] }
        setInput(nil)
        guard changes == 2, viewState.visibleStatus == "Reading text…" else { return ["missing restored read progress"] }
        viewState.sticky = true
        guard viewState.visibleStatus == prompt else { return ["slow reads must leave pinned content alone"] }
        viewState.sticky = false
        showExploration([first], status: nil, near: point, refreshing: true)
        guard viewState.visibleStatus == nil, viewState.lines == [first] else { return ["progress covered a result"] }
        setDetectionEnabled(false)
        setInput("FIX-2", keyHint: .submit)
        hide()
        guard viewState.entry.draft == .init() else { return ["hidden panel retained a draft"] }
        showExploration([first], status: nil, near: point, refreshing: true)
        guard !isVisible else { return ["completion reopened a hidden panel"] }
        showExploration([first], status: nil, near: point)
        return isVisible && viewState.lines == [first] ? [] : ["explicit selection should reopen a hidden panel"]
    }

    func checkReopenedLookup(_ line: TicketLine) -> Bool {
        guard isSticky, let screen = panel.screen, debugOnProbeDisplay,
              windowDefaults !== UserDefaults.standard, presentationPreferences.width == .wide else { return false }
        let scale = screen.backingScaleFactor
        func validFrame() -> Bool {
            panel.isVisible && debugOnProbeDisplay && !panel.frame.isEmpty && screen.frame.contains(panel.frame)
                && zoom.percent == 110 && panel.frame.width == 770
        }
        guard validFrame() else { return false }
        let expected = panel.frame.maxY - 16
        panel.setFrameOrigin(CGPoint(x: panel.frame.minX, y: panel.frame.minY - 16))
        panel.onHeaderDrag?()
        for _ in 0..<4 {
            hide()
            openPinned(status: "Look up a ticket")
            guard validFrame(), abs(panel.frame.maxY - expected) * scale <= 0.5 else { return false }
            replacePinnedResults([line])
            guard validFrame(), abs(panel.frame.maxY - expected) * scale <= 0.5 else { return false }
        }
        return true
    }

    // Exercise the real unpin and re-pin path without touching saved positions.
    func checkRepinAfterMove() -> Bool {
        guard isSticky, let screen = panel.screen, debugOnProbeDisplay else { return false }
        let before = panel.frame
        pinnedPlacement = PinnedPlacement(display: screenID(screen), scale: screen.backingScaleFactor,
                                           frame: before, anchorTop: true)
        unpin()
        var point = before.origin
        point.x += before.midX < screen.visibleFrame.midX ? 24 : -24
        let target = PanelPlacement.clamped(origin: point, size: before.size, visibleFrame: screen.visibleFrame)
        guard abs(target.x - before.minX) >= 1 else { return false }
        panel.setFrameOrigin(target)
        panel.onHeaderDrag?()
        let moved = panel.frame
        pin()
        return debugOnProbeDisplay && panel.frame == moved && moved != before
    }

    func checkHeaderDragTargets() -> [String] {
        guard let content = panel.contentView else { return ["Missing inspection content view"] }
        content.layoutSubtreeIfNeeded()
        func dragViews(in view: NSView) -> [NSView] {
            (view is InspectionWindowDragArea.DragView ? [view] : []) + view.subviews.flatMap { dragViews(in: $0) }
        }
        for width: CGFloat in [300, 420] {
            let size = CGSize(width: width, height: 130)
            let card = OverlayContent(
                lines: [], selectedIndex: 0, navigationGeneration: 0, navigationDirection: 1,
                sticky: true, shortcutLabel: nil, statusText: nil, entry: nil, preferences: .defaults,
                constrainedSize: size, scrollModifier: .option, onClose: {}, onTogglePin: {},
                onCycleResult: { _ in }, onCycleProject: { _ in }
            )
            let host = NSHostingView(rootView: card)
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            guard let navigation = CardLayoutProbe.frames(in: host)["navigation"], navigation[2] > 0 else {
                return ["Missing header navigation at width \(width)"]
            }
            let areas = dragViews(in: host).map { $0.convert($0.bounds, to: host) }
            guard areas.allSatisfy({ $0.maxX <= navigation[0] }),
                  areas.contains(where: { $0.contains(CGPoint(x: width / 2, y: host.isFlipped ? 12 : size.height - 12)) })
            else { return ["Header drag missed the center or covered navigation at width \(width)"] }
        }
        print("Header drag kept the center clear of navigation at minimum and standard widths")
        let views = dragViews(in: content)
        guard !views.isEmpty else { return ["Inspection header has no native drag surface"] }
        for view in views {
            // NSView.hitTest takes points in the receiver's superview coordinates.
            let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: content.superview)
            let hit = content.hitTest(center)
            if view.bounds.width <= 0 || view.bounds.height <= 0 || !(hit === view || hit is InspectionWindowDragArea.DragView) {
                return ["Inspection header drag surface is not hittable: bounds=\(view.bounds), center=\(center), hit=\(String(describing: hit))"]
            }
        }
        return []
    }
    func checkTransparentCorners() -> [String] {
        guard let content = panel.contentView else { return ["Missing inspection content view"] }
        content.layoutSubtreeIfNeeded()
        let background = content.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) }
        guard !panel.isOpaque,
              panel.backgroundColor?.alphaComponent == 0,
              !content.isOpaque,
              content.layer?.masksToBounds == true,
              content.layer?.cornerCurve == .continuous,
              abs((content.layer?.cornerRadius ?? 0) - 14) < 0.1,
              (background?.alphaComponent ?? 1) < 0.001 else {
            return ["Inspection window corners are not transparent"]
        }
        return []
    }
    func checkScrollDeadline(polling: () -> Bool) -> [String] {
        defer { hide() }
        scrollOpacityUntil = .distantFuture
        guard polling() else { return ["scroll did not arm pointer feedback"] }
        updateScrollOpacity(inside: true, scrolling: true, reduced: false)
        guard !polling() else { return ["pointer re-entry did not retire scroll feedback"] }
        scrollOpacityUntil = .distantFuture
        updateScrollOpacity(inside: false, scrolling: true, reduced: true)
        guard !polling() else { return ["Reduce Transparency kept pointer feedback armed"] }
        scrollOpacityUntil = .distantPast
        updatePointerPresentation()
        guard !polling() else { return ["scroll timeout did not retire pointer feedback"] }
        scrollOpacityUntil = .distantFuture
        guard polling() else { return ["second scroll did not rearm pointer feedback"] }
        hide()
        return polling() ? ["hidden overlay kept scroll feedback armed"] : []
    }
    var debugSharingType: NSWindow.SharingType { panel.sharingType }
    var debugOpacity: CGFloat { panel.alphaValue }
    var debugScrollPresentation: [String: Any] {
        ["target": requestedScrollOpacity, "pointerInside": containsPointer,
         "until": scrollOpacityUntil?.timeIntervalSince1970 ?? 0,
         "now": Date().timeIntervalSince1970, "frame": NSStringFromRect(panel.frame),
         "reduceTransparency": NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
         "zoom": zoom.percent, "baseline": NSStringFromSize(sizing.content.size), "overflow": false]
    }

    private struct ProbeImage: Equatable {
        let png: Data
        let frames: [String: [CGFloat]]?

        func save(to url: URL) {
            if let frames {
                let metrics = url.deletingPathExtension().appendingPathExtension("json")
                try? JSONEncoder().encode(frames).write(to: metrics, options: .atomic)
            }
            try? png.write(to: url, options: .atomic)
        }
    }

    private func probeImage() -> ProbeImage? {
        guard let view = panel.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        guard let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]) else { return nil }
        return ProbeImage(png: data, frames: CardLayoutProbe.enabled ? CardLayoutProbe.frames(in: view) : nil)
    }

    func timeChooser(_ count: Int, delayed: Bool) {
        let options: [Tracker]
        if count == 2 {
            options = [.ppm, .pma]
        } else {
            let prefix = String(repeating: "W", count: 63)
            options = [Tracker(rawValue: prefix + "W")!] +
                (1..<(count - 1)).map { $0 == 1 ? Tracker.pma : Tracker(rawValue: "example-\($0)")! } +
                [Tracker(rawValue: prefix + "A")!]
        }
        var replies: [Tracker] = []
        var freshVisibleReturn = false
        let epoch = DispatchTime.now().uptimeNanoseconds
        func trace(_ event: String, _ flag: Bool) {
            print("Choice event", DispatchTime.now().uptimeNanoseconds - epoch, event, flag ? 1 : 0)
        }
        func present() -> Bool {
            chooseTracker(for: "LONGPROJECT1-\(Int.max)", options: options, verified: false) {
                if let tracker = $0 {
                    trace("answerAllowed", freshVisibleReturn)
                    guard freshVisibleReturn else { Darwin.exit(90) }
                    replies.append(tracker)
                }
            }
        }
        let start = DispatchTime.now().uptimeNanoseconds
        guard present(), let first = debugChoice else { Darwin.exit(4) }
        func arrow() {
            let arrowTime = DispatchTime.now().uptimeNanoseconds
            guard debugChoiceKey(126) else { Darwin.exit(5) }
            let target = options.count - 1
            func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
            func ready(_ choice: TrackerChoice, _ index: Int) -> Bool {
                debugChoice?.id == choice.id && debugChoice?.highlighted == index &&
                    choice.selection.isVisible(index) && replies.isEmpty
            }
            func observe(_ choice: TrackerChoice, _ index: Int, _ since: UInt64) async -> Int {
                let deadline = since + 250_000_000
                while !ready(choice, index) && now() < deadline {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                let end = now()
                guard end <= deadline, ready(choice, index) else { return -1 }
                return Int((end - since) / 1000)
            }
            Task { @MainActor in
                let up = await observe(first, target, arrowTime)
                let end = arrowTime + 250_000_000
                let current = now()
                if current < end { try? await Task.sleep(nanoseconds: end - current) }
                let held = ready(first, target)
                trace("withinBudget", up >= 0)
                trace("held", held)
                var manual = 0
                var reveal = -2
                if held, count >= 17, let scroll = first.selection.visibleRow(at: target)?.enclosingScrollView {
                    trace("beforeScroll", first.selection.isVisible(target))
                    scroll.contentView.scroll(to: .zero)
                    scroll.reflectScrolledClipView(scroll.contentView)
                    trace("afterScroll", first.selection.isVisible(target))
                    try? await Task.sleep(for: .milliseconds(50))
                    let visible = first.selection.isVisible(target)
                    trace("beforeReturn", visible)
                    guard !visible else { Darwin.exit(70) }
                    let submitted = now()
                    let handled = debugReturn()
                    trace("handled", handled)
                    trace("afterReturn", first.selection.isVisible(target))
                    trace("hasAnswer", !replies.isEmpty)
                    trace("same", debugChoice?.id == first.id)
                    trace("highlighted", debugChoice?.highlighted == target)
                    guard handled else { Darwin.exit(71) }
                    guard replies.isEmpty else { Darwin.exit(90) }
                    guard debugChoice?.id == first.id else { Darwin.exit(73) }
                    guard debugChoice?.highlighted == target else { Darwin.exit(74) }
                    reveal = await observe(first, target, submitted)
                    trace("revealed", reveal >= 0)
                    guard debugReturn(release: true), replies.isEmpty else { Darwin.exit(8) }
                    trace("released", replies.isEmpty)
                    manual = 1
                }
                guard cancelTrackerChoice(), present(), let replacement = debugChoice,
                      replacement.id != first.id else { Darwin.exit(9) }
                let downTime = now()
                guard debugChoiceKey(125) else { Darwin.exit(10) }
                let down = await observe(replacement, 0, downTime)
                first.answer(first.id, options[target])
                guard replies.isEmpty, debugChoice?.id == replacement.id else { Darwin.exit(11) }
                if down >= 0 {
                    guard ready(replacement, 0) else { Darwin.exit(12) }
                    trace("freshVisible", true)
                    freshVisibleReturn = true
                    guard debugReturn(), replies == [options[0]], debugChoice == nil else { Darwin.exit(12) }
                    freshVisibleReturn = false
                }
                print("Chooser trial", (arrowTime - start) / 1000, up, held ? 1 : 0, manual, reveal, down)
                Darwin.exit(0)
            }
        }
        if delayed {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { arrow() }
        } else {
            arrow()
        }
    }

    // Measurement only. Alternate the prior and proposed renderer in a
    // single process. Retain every deadline miss, including loop stalls.
    func pairedChooserTimes() async {
        let prefix = String(repeating: "W", count: 63)
        let options: [Tracker] = [Tracker(rawValue: prefix + "W")!] +
            (1..<199).map { $0 == 1 ? Tracker.pma : Tracker(rawValue: "example-\($0)")! } +
            [Tracker(rawValue: prefix + "A")!]
        let last = options.count - 1
        let now = { DispatchTime.now().uptimeNanoseconds }
        func run(_ index: Int, control: Bool) async {
            guard !heldInputKeys.contains(36) else { Darwin.exit(8) }
            let epoch = now()
            var worstGap: UInt64 = 0
            var beat = epoch
            func tick() {
                let t = now()
                worstGap = max(worstGap, t - beat)
                beat = t
            }
            let pulse = Task { @MainActor in
                while !Task.isCancelled {
                    tick()
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            defer { pulse.cancel() }
            var replies: [Tracker] = []
            var armed = false
            func present() -> TrackerChoice {
                guard chooseTracker(for: "LONGPROJECT1-\(Int.max)", options: options, verified: false, completion: {
                    if let tracker = $0 {
                        guard armed else { Darwin.exit(90) }
                        replies.append(tracker)
                    }
                }), let choice = debugChoice else { Darwin.exit(4) }
                choice.selection.control = control
                return choice
            }
            func ready(_ choice: TrackerChoice, _ row: Int) -> Bool {
                debugChoice?.id == choice.id && debugChoice?.highlighted == row &&
                    choice.selection.isVisible(row) && replies.isEmpty
            }
            func observe(_ choice: TrackerChoice, _ row: Int, _ key: UInt64) async -> [Int] {
                let end = key + 250_000_000
                var layout = -1
                var visible = -1
                while true {
                    let attached = choice.selection.isLaidOut(row)
                    let shown = ready(choice, row)
                    let t = now()
                    if attached && layout < 0 { layout = Int((t - key) / 1000) }
                    if shown { visible = Int((t - key) / 1000) }
                    if shown || t >= end { break }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                let requested = choice.selection.requestedAt
                return [requested >= key ? Int((requested - key) / 1000) : -1, layout, visible]
            }
            let first = present()
            let key = now()
            guard debugChoiceKey(126) else { Darwin.exit(5) }
            let up = await observe(first, last, key)
            let current = now()
            if current < key + 250_000_000 { try? await Task.sleep(nanoseconds: key + 250_000_000 - current) }
            let held = ready(first, last)
            var hidden = false, handled = false, immediate = false, answered = false
            var submit = -1, handledAt = -1
            var reveal = [-1, -1, -1]
            if held, let scroll = first.selection.visibleRow(at: last)?.enclosingScrollView {
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
                immediate = !first.selection.isVisible(last)
                try? await Task.sleep(for: .milliseconds(50))
                hidden = !first.selection.isVisible(last)
                if hidden {
                    let enter = now()
                    submit = Int((enter - epoch) / 1000)
                    handled = debugReturn()
                    handledAt = Int((now() - enter) / 1000)
                    guard replies.isEmpty else { Darwin.exit(90) }
                    guard debugChoice?.id == first.id, debugChoice?.highlighted == last else { Darwin.exit(73) }
                    reveal = await observe(first, last, enter)
                    guard debugReturn(release: true), replies.isEmpty else { Darwin.exit(8) }
                }
            }
            guard cancelTrackerChoice() else { Darwin.exit(9) }
            let second = present()
            let nextKey = now()
            guard second.id != first.id, debugChoiceKey(125) else { Darwin.exit(10) }
            let down = await observe(second, 0, nextKey)
            first.answer(first.id, options[last])
            guard replies.isEmpty, debugChoice?.id == second.id else { Darwin.exit(11) }
            if ready(second, 0) {
                armed = true
                guard debugReturn(), replies == [options[0]], debugChoice == nil else { Darwin.exit(12) }
                armed = false
                guard debugReturn(release: true), replies == [options[0]], !heldInputKeys.contains(36) else {
                    Darwin.exit(8)
                }
                answered = true
            } else {
                guard cancelTrackerChoice(), replies.isEmpty else { Darwin.exit(13) }
            }
            tick()
            let flags = [held, immediate, hidden, handled, answered].map { $0 ? 1 : 0 }
            let record = [Int((key - epoch) / 1000)] + up + [submit, handledAt] + reveal + down + flags
            print("Paired chooser", index, control ? "old" : "new", Int(worstGap / 1000),
                  record.map(String.init).joined(separator: " "))
        }
        for i in 0..<48 {
            for control in [i.isMultiple(of: 2), !i.isMultiple(of: 2)] {
                await run(i, control: control)
                await Task.yield()
            }
        }
        Darwin.exit(0)
    }

    func captureProbe(to url: URL) { probeImage()?.save(to: url) }

    // Give the single Up event its original 250 ms budget even if launch
    // delayed the key. Observe the actual row without requesting a scroll.
    func captureHighlightedTracker(to url: URL) {
        let deadline = ContinuousClock.now + .milliseconds(250)
        let id = debugChoice?.id
        func ready() -> Bool {
            guard let choice = debugChoice, choice.id == id, choice.highlighted == 2 else { return false }
            return choice.selection.isVisible(2)
        }
        Task { @MainActor in
            while !ready() && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let revealed = ready() && ContinuousClock.now <= deadline
            // Keep the full observation window even for an early hit.
            // A row that disappears before capture also fails the gate.
            if revealed { try? await Task.sleep(until: deadline, clock: .continuous) }
            DispatchQueue.main.async { [self] in
                let result = revealed ? (ready() ? "visible" : "lost") : "timeout"
                try? result.write(to: url.deletingPathExtension().appendingPathExtension("reveal"),
                                  atomically: true, encoding: .utf8)
                captureProbe(to: url)
            }
        }
    }

    /// Only static layout fixtures may finish early. Preserve the normal
    /// capture deadline if focus, pixels or measured frames are unsettled.
    func captureStaticLayout(to url: URL, deadline: DispatchTime) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [self] in
            let first = panel.isKeyWindow ? probeImage() : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [self] in
                if let first, let frames = first.frames, !frames.isEmpty, frames["working"] == nil,
                   panel.isKeyWindow, first == probeImage() {
                    first.save(to: url)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: deadline) { self.captureProbe(to: url) }
                }
            }
        }
    }

    func advanceCaptureProbe() {
        cycleResult(1)
    }

    func retreatCaptureProbe() {
        cycleResult(-1)
    }

    func finishNavigationProbe() {
        applyScheduledResultNavigation()
    }
#endif

    init(allowsCapture: Bool = false, windowDefaults: UserDefaults = .standard) {
        self.windowDefaults = windowDefaults
        zoom = InspectionZoom.load(defaults: windowDefaults)
        panel = FocusablePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        super.init()
#if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--overlay-zoom-probe"),
           CommandLine.arguments.indices.contains(index + 1), let percent = Int(CommandLine.arguments[index + 1]) {
            zoom = InspectionZoom(percent) // Presentation-only; never persist capture-probe settings.
        }
        if CommandLine.arguments.contains("--overlay-stress-probe") {
            presentationPreferences.alternativePreviews = 6
        }
        if CommandLine.arguments.contains("--overlay-rail-probe") {
            presentationPreferences = .defaults
            presentationPreferences.width = .compact
        } else if CommandLine.arguments.contains("--overlay-compact-standard-probe")
                    || CommandLine.arguments.contains("--overlay-compact-large-probe") {
            let large = CommandLine.arguments.contains("--overlay-compact-large-probe")
            presentationPreferences = PresentationPreferences(
                alternativePreviews: 6, textSize: large ? .extraLarge : .standard, width: .custom,
                density: .compact, surface: .solid, customWidth: large ? 420 : 400, customHeight: 160)
        } else if CommandLine.arguments.contains("--overlay-short-custom-probe") {
            presentationPreferences = PresentationPreferences(
                alternativePreviews: 6, textSize: .standard, width: .custom, density: .detailed,
                surface: .solid, customWidth: 400, customHeight: 160)
        } else if CommandLine.arguments.contains("--overlay-tall-preset-probe") {
            presentationPreferences = PresentationPreferences(
                alternativePreviews: 6, textSize: .extraLarge, width: .compact, density: .detailed, surface: .solid)
        } else if CommandLine.arguments.contains("--overlay-minimum-stress-probe") {
            presentationPreferences = PresentationPreferences(
                alternativePreviews: 6,
                textSize: .extraLarge,
                width: .custom,
                density: .detailed,
                surface: .solid,
                customWidth: OverlaySizePolicy.minimum.width,
                customHeight: OverlaySizePolicy.minimum.height
            )
        }
#endif
        viewState.referenceCopy.isCurrent = { [weak self] line in
            guard let self else { return false }
            return isVisible && !requiresPermissionGuide && viewState.trackerChoice == nil &&
                viewState.guidance == nil && viewState.retry == nil && statusText == nil && selectedLine == line
        }
        panel.delegate = self
        panel.onHeaderDrag = { [weak self] in
            guard let self, isSticky, !requiresPermissionGuide else { return }
            savePinnedOrigin()
        }
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.ignoresMouseEvents = false; panel.hidesOnDeactivate = false
        panel.sharingType = allowsCapture ? .readOnly : .none
        panel.isMovableByWindowBackground = false
        panel.isMovable = true
        panel.contentMinSize = OverlaySizePolicy.minimum
        panel.contentMaxSize = OverlaySizePolicy.fallbackMaximum
        let content = PointerTrackingHostingView(rootView: OverlayRootView(
            state: viewState,
            onClose: { [weak self] in self?.onClose?() },
            onTogglePin: { [weak self] in self?.onTogglePin?() },
            onCycleResult: { [weak self] direction in self?.cycleResult(direction) },
            onCycleProject: { [weak self] direction in self?.cycleProject(direction) },
            onDismissGuidance: { [weak self] in _ = self?.dismissGuidance(resumeSelection: true) },
            onZoom: { [weak self] steps in self?.changeZoom(steps) }
        ))
        content.onPointerInside = { [weak self] inside in self?.viewState.pointerInside = inside }
        content.clearRoundedBacking()
        panel.contentView = content
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .keyUp], handler: localEvent)
        preferenceObserver = NotificationCenter.default.addObserver(forName: .nuncidPresentationPreferencesDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let loaded = PresentationPreferences.load()
                guard loaded != self.presentationPreferences else { return }
                self.presentationPreferences = loaded
                if self.panel.isVisible { self.renderInspection() }
            }
        }
        interactionPreferenceObserver = NotificationCenter.default.addObserver(forName: .nuncidPopupInteractionPreferencesDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.applyInteractionPreferences(PopupInteractionPreferences.load())
            }
        }
        projectsObserver = NotificationCenter.default.publisher(for: .nuncidProjectsRefreshed)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncNavigation() }
        screenParameterObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.panel.isVisible else { return }
                self.renderInspection()
            }
        }
        syncViewState()
    }

    deinit {
        scrollOpacityRestore?.cancel()
        opacityAnimation?.cancel()
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        removeGlobalScroll?()
        if let preferenceObserver { NotificationCenter.default.removeObserver(preferenceObserver) }
        if let interactionPreferenceObserver { NotificationCenter.default.removeObserver(interactionPreferenceObserver) }
        if let screenParameterObserver { NotificationCenter.default.removeObserver(screenParameterObserver) }
    }

    func show(_ lines: [TicketLine], near mouse: CGPoint) {
        guard !lines.isEmpty else { hide(); return }
        if isSticky { replacePinnedResults(lines); return }
        resetResultInteraction()
        displayedLines = Array(lines.prefix(HoverResultPolicy.maximumResults)); selectedIndex = 0
        anchorMouse = mouse; statusText = nil
        renderTemporary()
        presentPanel()
    }

    // Update only the existing empty prompt, without activating or moving the panel.
    func setReadStatus(_ status: String?) {
        guard viewState.readStatus != status, status == nil || isVisible else { return }
        viewState.readStatus = status
    }

    func setDetectionEnabled(_ enabled: Bool) {
        if viewState.detectionEnabled != enabled { viewState.detectionEnabled = enabled }
        if enabled, manualLookup {
            manualDefaults = nil
            if isVisible { renderInspection() }
        }
    }
    func setShortcutLabel(_ label: String?) {
        if viewState.shortcutLabel != label { viewState.shortcutLabel = label }
    }
#if DEBUG
    var debugShortcutLabel: String? { viewState.shortcutLabel }

    func debugPinFooterProbe(near: CGPoint) -> String {
        showExploration([], status: "Detection on", near: near)
        let screen = panel.screen
        let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let name = screen?.localizedName ?? "none"
        let id = displayID.map(String.init) ?? "none"
        let text = viewState.shortcutLabel ?? "unavailable"
        hide()
        return "label=\(text) screen=\(name) id=\(id)"
    }
#endif

    private func changeZoom(_ steps: Int) {
        let next = steps == 0 ? InspectionZoom() : zoom.changed(by: steps)
        guard next != zoom else { return }
        zoom = next
        zoom.persist(defaults: windowDefaults)
        anchorNextFrameToTopRight = panel.isVisible
        renderInspection()
    }

    func prepareExplorationNavigation(_ direction: Int) {
        navigationDirection = direction < 0 ? -1 : 1
        viewState.navigationDirection = navigationDirection
    }

    func showExploration(_ lines: [TicketLine], selecting id: String? = nil, status: String?, near point: CGPoint,
                         refreshing: Bool = false, gitHub: Bool = false, confirmation: GitHubHostConfirmation? = nil,
                         unresolvedTracker: Bool = false, onPresented: (() -> Void)? = nil) {
        let visible = Array(lines.prefix(HoverResultPolicy.maximumResults))
        let index = id.flatMap { selected in visible.firstIndex { $0.id == selected } } ?? 0
        let status = confirmation == nil ? status : GitHubHostConfirmation.prompt
        if refreshing {
            // A lookup finishing is not a request to bring the panel forward.
            // Compare complete lines so a state, link or neighbor change renders.
            guard isVisible, viewState.trackerChoice == nil, viewState.guidance == nil,
                  !viewState.entry.draft.active else { return }
            if index == selectedIndex, status == statusText, visible == displayedLines, gitHub == hasGitHubEntry,
               !unresolvedTracker || awaitingScreenTracker,
               viewState.retry?.confirmation == confirmation, onPresented == nil || hasExplorationAction { return }
        }
        resetResultInteraction()
        discardTrackerChoice()
        let previousID = selectedLine?.id
        if !isVisible { anchorMouse = point }
        displayedLines = visible
        // A fresh no-reference card may use the saved pin again. A late
        // refresh cannot lift a block just by changing the status text.
        if !refreshing || unresolvedTracker { awaitingScreenTracker = unresolvedTracker }
        selectedIndex = index
        statusText = status; hasGitHubEntry = gitHub; viewState.updateEntry()
        if previousID != selectedLine?.id { navigationGeneration = TicketTitleSettlePolicy.nextGeneration(after: navigationGeneration) }
        if isSticky { renderPinned(useSavedPosition: false) } else { renderTemporary() }
        if !refreshing { presentPanel() }
        if previousID != selectedLine?.id, let selectedLine { onSelectionChange?(selectedLine) }
        if let confirmation { offerGitHub(confirmation) }
        if let onPresented {
            onPresented()
            rememberExplorationAction()
        }
    }

    // Only the action installed by the current screen result may survive
    // pinning. An unrelated manual chooser or retry keeps its own lifecycle.
    private var explorationActionID: UUID?
    var hasExplorationAction: Bool {
        guard let id = explorationActionID else { return false }
        return viewState.trackerChoice?.id == id || viewState.retry?.id == id
    }

    private func rememberExplorationAction() {
        explorationActionID = viewState.trackerChoice?.id ?? viewState.retry?.id
        if hasExplorationAction { manualMiss = false }
    }

    // Retirement removes the selected job. There will be nothing to
    // refresh on dismissal, so replace the outdated status under the hint.
    func retireScreenIssue(_ status: String, near point: CGPoint) {
        if awaitingScreenTracker, viewState.guidance == .screenIssue || viewState.guidance == .project {
            clearRetry()
            statusText = status
            viewState.statusText = status
            viewState.guidance = .screenIssue
            return
        }
        if hasExplorationAction { discardTrackerChoice() }
        showExploration([], status: status, near: point, refreshing: true, unresolvedTracker: true)
    }

    // Keep the action alive under the hint. Escape dismisses the hint and
    // restores Choose tracker or Retry without starting a new lookup.
    func guideScreenTracker() -> Bool {
        guard awaitingScreenTracker, missedIssue == nil, !hasGitHubEntry, !viewState.entry.draft.active,
              hasExplorationAction || (!isChoosingTracker && viewState.retry == nil) else { return false }
        cancelTrackerChoice()
        viewState.guidance = viewState.retry?.choosesTracker == true ? .project : .screenIssue
        return true
    }

    // A new standalone project replaces both the implicit pin and the
    // obsolete screen prompt, even if the user leaves to copy a number.
    func didAcceptManualProject() {
        guard awaitingScreenTracker else { return }
        awaitingScreenTracker = false
        showPinnedStatus("Ready for a ticket number")
    }

    func offerTrackerSelection(_ key: String, reopen: @escaping () -> Void) {
        guard !browsesResults, !requiresPermissionGuide, isVisible else { return }
        offerAction(.chooseTracker, target: key, action: reopen)
        rememberExplorationAction()
    }

    // Replacing a screen result is not the user's Cancel command.
    func discardTrackerChoice() {
        if hasExplorationAction { viewState.trackerChoice = nil }
        else { cancelTrackerChoice() }
    }

    // Keep the controls, help and event handlers in agreement. A single
    // manual result can still belong to a suspended scan with more matches.
    func refreshManualEntry() {
        if manualLookup { syncNavigation() }
    }

    private func syncNavigation() {
        let manual = manualLookup && displayedLines.count <= 1 && missedIssue == nil && !hasGitHubEntry
        let entry = manual ? manualEntryState() : nil
        let navigation = entry?.navigation ?? .all
        if viewState.navigation != navigation { viewState.navigation = navigation }

        // Reuse the status line and its full accessibility label and tooltip.
        // Never replace a loading message, a failed request or a GitHub result.
        let prompt = statusText == nil || statusText == "Look up a ticket" || statusText == "Ready for a ticket number"
        let project = displayedLines.isEmpty && prompt ? entry?.project : nil
        if viewState.manualProject != project { viewState.manualProject = project }
    }

    func openManualLookup(defaults: UserDefaults) {
        guard !viewState.detectionEnabled, !isVisible || isSticky else { return }
        let wasGuide = requiresPermissionGuide
        manualDefaults = defaults
        if isVisible {
            // Refocus instead of rebuilding a draft, pending choice or result.
            if wasGuide { renderInspection() } else { syncNavigation() }
            focusPinned()
        } else {
            openPinned(status: "Look up a ticket")
        }
    }

    func openPinned(status: String = "Reading near pointer…") {
        awaitingScreenTracker = false
        resetResultInteraction()
        isSticky = true; displayedLines = []; selectedIndex = 0; statusText = status
        anchorMouse = NSEvent.mouseLocation
        viewState.updateEntry()
        renderPinned(useSavedPosition: true)
        // Opening a manual lookup must not opt into pin restoration.
        if !manualLookup { onPinStateChange?(true) }
        presentPanel(focus: true)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isSticky else { return }
            self.presentPanel(focus: true)
        }
    }

    func pin() {
        guard panel.isVisible else { openPinned(); return }
        isSticky = true
        renderPinned(useSavedPosition: false)
        onPinStateChange?(true)
        presentPanel(focus: true)
    }

    func unpin() {
        guard panel.isVisible, isSticky else { return }
        pinnedPlacement = nil
        isSticky = false
        manualDefaults = nil
        dismissMiss()
        viewState.updateEntry()
        syncViewState()
        onPinStateChange?(false)
        presentPanel()
    }

    func restorePinnedIfNeeded() {
        guard interactionPreferences.restorePinned, !panel.isVisible else { return }
        awaitingScreenTracker = false
        resetResultInteraction()
        isSticky = true; displayedLines = []; selectedIndex = 0
        statusText = PinnedTicketContext.load(defaults: windowDefaults) == nil ? "Look up a ticket" : "Ready for a ticket number"
        anchorMouse = NSEvent.mouseLocation
        renderPinned(useSavedPosition: true)
        presentPanel()
    }

    func focusPinned() { guard isSticky else { return }; presentPanel(focus: true) }

    func replacePinnedResults(_ lines: [TicketLine], selecting key: String? = nil, status: String? = nil) {
        guard isVisible else { return }
        resetResultInteraction()
        displayedLines = Array(lines.prefix(HoverResultPolicy.maximumResults))
        if let key, let index = displayedLines.firstIndex(where: { $0.key == key }) { selectedIndex = index }
        else { selectedIndex = min(selectedIndex, max(0, displayedLines.count - 1)) }
        // A verified manual result can keep its key in the header.
        viewState.referenceCopy.setEditing(false)
        statusText = status; renderPinned(useSavedPosition: false)
    }

    var replacingProject: String? { viewState.trackerChoice?.replacingProject }
    var isConfirmingProject: Bool { viewState.entry.draft.hint == .confirmProject }
    var isReviewingProject: Bool { viewState.entry.draft.hint?.isProjectPrompt == true }

    @discardableResult
    func chooseTracker(for key: String, options: [Tracker], verified: Bool, replacingProject: String? = nil,
                       previousTracker: Tracker? = nil, completion: @escaping (Tracker?) -> Void) -> Bool {
        guard isVisible, !requiresPermissionGuide, !options.isEmpty else { return false }
        resetResultInteraction()
        setInput(nil)
        viewState.trackerChoice = TrackerChoice(key: key, options: options, verified: verified,
                                               replacingProject: replacingProject,
                                               previousTracker: previousTracker) { [weak self] id, tracker in
            guard let self, viewState.trackerChoice?.id == id else { return }
            viewState.trackerChoice = nil
            completion(isVisible && !requiresPermissionGuide ? tracker : nil)
        }
        return true
    }

    @discardableResult
    func cancelTrackerChoice() -> Bool {
        guard let choice = viewState.trackerChoice else { return false }
        choice.answer(choice.id, nil)
        return true
    }

    private func handleEditingKey(_ code: UInt16, modifiers: NSEvent.ModifierFlags, repeated: Bool = false) -> Bool {
        let shortcut = !modifiers.intersection([.command, .control, .option, .shift]).isEmpty
        if code == 51 || code == 117 {
            // A shortcut must never trim a draft and auto-send a different
            // ticket. Releasing the modifier first can produce plain repeats.
            if shortcut {
                heldInputKeys.remove(code)
                if viewState.trackerChoice == nil { onPauseDraft?() }
            } else if !repeated || heldInputKeys.contains(code) {
                if cancelTrackerChoice() {
                    heldInputKeys.remove(code)
                } else {
                    heldInputKeys.insert(code)
                    onInput?(.backspace)
                }
            }
            return true
        }
        if code == 36 || code == 76 {
            // A shortcut is never a confirmation. Keypad Enter and Fn-Return
            // can carry numericPad or function even without a shortcut.
            guard !shortcut else { return true }
            if let choice = viewState.trackerChoice {
                panel.contentView?.layoutSubtreeIfNeeded()
                choice.submit {
                    if viewState.trackerChoice?.id == choice.id { viewState.trackerChoice?.requestReveal() }
                }
            } else { onInput?(.submit) }
            return true
        }
        guard viewState.trackerChoice != nil else { return false }
        guard modifiers.intersection([.command, .control, .option]).isEmpty else { return false }
        switch code {
        case 123, 126: viewState.trackerChoice?.move(-1)
        case 124, 125: viewState.trackerChoice?.move(1)
        case 53: cancelTrackerChoice()
        default: return false
        }
        return true
    }

    func showGuidance(_ guidance: EntryGuidance) {
        guard isVisible, !requiresPermissionGuide else { return }
        resetResultInteraction()
        let text = viewState.entry.draft.text
        setInput(text == selectedLine?.key ? text : nil)
        viewState.referenceCopy.setEditing(false)
        viewState.guidance = guidance
    }

    @discardableResult
    func dismissGuidance(resumeSelection: Bool = false) -> Bool {
        guard let hint = viewState.guidance else { return false }
        viewState.guidance = nil
        // An in-flight screen read can finish under the hint. Present its
        // latest result on dismissal without starting another read.
        if resumeSelection, awaitingScreenTracker, hint == .screenIssue || hint == .project {
            onRefreshSelection?()
        }
        return true
    }

    func clearUnconfirmedInput() {
        let draft = viewState.entry.draft
        guard draft.active else { return }
        if draft.text != selectedLine?.key || draft.preview != nil || draft.hint != nil { setInput(nil) }
    }

    func setInput(_ value: String?, projectPreview: String? = nil, keyHint: LiteralKeyHint? = nil,
                  gitHub: Bool = false) {
        // An older queued arrow must not clear a newer draft or pending key.
        if value != nil { resetResultInteraction() } else { dismissGuidance() }
        discardTrackerChoice()
        let wasGitHub = hasGitHubDraft
        viewState.updateEntry(.init(text: value, preview: projectPreview, hint: value == nil ? nil : keyHint,
                                    gitHub: value != nil && gitHub))
        if hasGitHubDraft != wasGitHub { syncNavigation() }
    }

    func showPinnedStatus(_ status: String, miss: MissedIssue? = nil, gitHub: Bool = false) {
        guard isVisible else { return }
        resetResultInteraction()
        displayedLines = []; selectedIndex = 0
        statusText = status
        missedIssue = miss
        hasGitHubEntry = gitHub
        renderPinned(useSavedPosition: false)
    }

    var retryPending: Bool { viewState.retry?.pending == true }

    func offerRetry(_ target: String, problem: ManualLookupProblem? = nil, action: @escaping () -> Void) {
        offerAction(.retry(problem), target: target, action: action)
    }

    var hasHostChoice: Bool { viewState.retry?.confirmation != nil }

    func showGitHubConfirmation(_ confirmation: GitHubHostConfirmation) {
        // The explanation belongs to the button. Editing retires both,
        // leaving neutral GitHub guidance instead of an orphaned choice.
        showPinnedStatus(GitHubHostConfirmation.prompt, gitHub: true)
        offerGitHub(confirmation)
    }

    private func offerGitHub(_ confirmation: GitHubHostConfirmation) {
        guard hasGitHubEntry, statusText == GitHubHostConfirmation.prompt else { return }
        offerAction(.confirmHost(confirmation), target: confirmation.target) { [weak self] in
            guard let self, hasGitHubEntry, statusText == GitHubHostConfirmation.prompt else { return }
            onConfirmGitHub?(confirmation.spec)
        }
    }

    private func offerAction(_ kind: LookupAction.Kind, target: String, action: @escaping () -> Void) {
        guard isVisible, selectedLine == nil, !requiresPermissionGuide else { return }
        manualMiss = true
        clearRetry()
        viewState.retry = LookupAction(target: target, kind: kind) { [weak self] id, intent in
            guard let self, let current = viewState.retry, current.id == id, isVisible,
                  viewState.guidance == nil, !requiresPermissionGuide else { return }
            switch intent {
            case .review:
                guard panel.attachedSheet == nil else { return }
                reviewLookup(current)
                return
            case .submit:
                guard panel.attachedSheet == nil else { return }
            case let .approved(reviewID):
                // AppKit may still report this sheet as attached in its
                // completion handler. Trust only the live sheet's own answer.
                guard lookupReviewID == reviewID else { return }
                lookupReviewID = nil
                lookupSheet = nil
            }
            // Consume only this button. A queued click cannot confirm or
            // retry a later reference even when it has the same number.
            clearRetry()
            action()
        }
    }

    private weak var lookupSheet: NSWindow?
    private var lookupReviewID: UUID?

    private func reviewLookup(_ action: LookupAction) {
        let address = LookupAddress(action.destination, width: 340)
        let field = NSTextField(wrappingLabelWithString: address.text)
        field.font = address.font
        field.textColor = .labelColor
        field.maximumNumberOfLines = 0
        field.lineBreakMode = .byClipping
        field.setAccessibilityLabel(action.destination)
        field.frame.size = CGSize(width: 340, height: address.lineHeight * CGFloat(address.lines.count) + 4)
        let reviewID = UUID()
        guard let alert = action.reviewRequest.present(on: panel, accessory: field, confirm: {
            action.perform?(action.id, .approved(reviewID))
        }) else { return }
        lookupReviewID = reviewID
        lookupSheet = alert.window
#if DEBUG
        debugOnLookupReview?(alert)
#endif
    }

    func cancelLookupReview() -> Bool {
        lookupReviewID = nil
        guard let sheet = lookupSheet, sheet.sheetParent === panel else { return false }
        lookupSheet = nil
        panel.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        return true
    }

    func retryStarted(_ target: String) {
        clearRetry()
        viewState.retry = LookupAction(target: target, kind: .retry(nil), perform: nil)
    }

    func clearRetry() {
        if viewState.retry != nil { viewState.retry = nil }
        _ = cancelLookupReview()
    }

    func dismissMiss() {
        guard missedIssue != nil || manualMiss else { return }
        // Dismissing a manual miss returns to an empty card. Screen
        // actions never pass this guard and keep their owner requirement.
        awaitingScreenTracker = false
        clearRetry()
        statusText = nil
        viewState.statusText = nil
        viewState.updateEntry()
        syncNavigation()
    }

    /// Closing normally preserves the current selection. Forget also releases
    /// the hidden card's copy of the results and any lookup status.
    func forgetResults() {
        clearRetry()
        dismissGuidance()
        viewState.updateEntry()
        displayedLines = []
        selectedIndex = 0
        statusText = nil
        syncViewState()
    }

    func closePinned() {
        guard isSticky else { return }
        onPinStateChange?(false)
        hide()
    }
    func hide() {
        awaitingScreenTracker = false
        viewState.permissionFlow?.cancelRemoval(on: panel)
        hasGitHubEntry = false
        manualDefaults = nil
        heldInputKeys.removeAll()
        discardTrackerChoice()
        resetResultInteraction()
        scrollOpacityRestore?.cancel(); scrollOpacityRestore = nil; scrollOpacityUntil = nil
        setScrollOpacity(1, animated: false)
        panel.orderOut(nil)
        pinnedPlacement = nil
        syncGlobalScroll()
        isSticky = false
        viewState.updateEntry()
        dismissMiss()
        setReadStatus(nil)
        syncViewState()
    }

    func windowDidBecomeKey(_ notification: Notification) { viewState.focused = true }
    func windowDidResignKey(_ notification: Notification) {
        heldInputKeys.removeAll()
        viewState.focused = false
        onLeaveInput?()
    }

    func windowDidMove(_ notification: Notification) {
        guard !isPositioningProgrammatically, !requiresPermissionGuide else { return }
        // AppKit can also move a window when a display disappears.
        // Persist only explicit header drags, zoom commands and live resizes.
        onExternalContentMayMove?()
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        InspectionZoom.bounded(frameSize, visible: sender.screen?.visibleFrame ?? CGRect(origin: .zero, size: OverlaySizePolicy.fallbackMaximum))
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard !isPositioningProgrammatically, panel.isVisible else { return }
        renderInspection()
        onExternalContentMayMove?()
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        viewState.liveResize = true
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        viewState.liveResize = false
        guard !isPositioningProgrammatically, !requiresPermissionGuide else { return }
        let baseline = zoom.baseline(afterResize: panel.frame.size)
        presentationPreferences.width = .custom
        presentationPreferences.customWidth = baseline.width
        presentationPreferences.customHeight = baseline.height
        presentationPreferences.persist()
        onPresentationPreferencesChange?(presentationPreferences)
        if isSticky { savePinnedOrigin() }
        syncViewState()
    }

    func updatePointerPresentation() {
        guard let until = scrollOpacityUntil else { return }
        updateScrollOpacity(inside: containsPointer, scrolling: Date() < until,
                            reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
    }

    private func updateScrollOpacity(inside: Bool, scrolling: Bool, reduced: Bool) {
        let opacity = PopupScrollPresentationPolicy.opacity(pointerInside: inside, recentlyScrolling: scrolling, reduceTransparency: reduced)
        setScrollOpacity(opacity)
        if opacity == 1 { scrollOpacityUntil = nil; scrollOpacityRestore?.cancel(); scrollOpacityRestore = nil }
    }

    private func noteExternalScroll() {
        scrollOpacityUntil = Date().addingTimeInterval(PopupScrollPresentationPolicy.settlingDelay)
        scrollOpacityRestore?.cancel()
        let restore = DispatchWorkItem { [weak self] in
            self?.scrollOpacityUntil = nil
            self?.setScrollOpacity(1)
        }
        scrollOpacityRestore = restore
        DispatchQueue.main.asyncAfter(deadline: .now() + PopupScrollPresentationPolicy.settlingDelay, execute: restore)
        updatePointerPresentation()
    }

    private func setScrollOpacity(_ value: CGFloat, animated: Bool = true) {
        guard requestedScrollOpacity != value || !animated else { return }
        requestedScrollOpacity = value
        opacityAnimation?.cancel(); opacityAnimation = nil
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { panel.alphaValue = value; return }
        let from = panel.alphaValue
        // Explicit, bounded interpolation also updates NSPanel's model value
        // when a global event arrives outside an AppKit animation transaction.
        opacityAnimation = Task { [weak self] in
            for frame in 1...8 {
                guard let self, !Task.isCancelled else { return }
                let fraction = CGFloat(frame) / 8
                let eased = 1 - (1 - fraction) * (1 - fraction)
                panel.alphaValue = from + (value - from) * eased
                if frame < 8 {
                    do { try await Task.sleep(nanoseconds: 15_000_000) } catch { return }
                }
            }
            self?.opacityAnimation = nil
        }
    }

    // When the controller is gone, pass the event through. Otherwise
    // preserve nil so AppKit stops dispatching a handled event.
    private lazy var localEvent: (NSEvent) -> NSEvent? = { [weak self] event in
        guard let self else { return event }
        return self.handle(event)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard panel.isVisible else { return event }
        if event.type == .keyUp {
            if event.window === panel { heldInputKeys.remove(event.keyCode) }
            return event
        }
        if let sheet = lookupSheet, sheet.sheetParent === panel {
            if event.window === panel, event.type == .keyDown, event.keyCode == 53 {
                _ = cancelLookupReview()
                return nil
            }
            return event
        }
        if requiresPermissionGuide {
            if event.window === panel, event.type == .keyDown, event.keyCode == 53 {
                SettingsConfirmation.handleEscape(in: panel) { onClose?() }
                return nil
            }
            return event
        }
        if event.type == .scrollWheel {
            guard browsesResults, viewState.trackerChoice == nil else { return event }
            // A Settings window can overlap the card. Its wheel events
            // belong to it even when the pointer lies inside both frames.
            let pointerInside = event.window === panel || (event.window == nil && panel.frame.contains(NSEvent.mouseLocation))
            if !pointerInside { noteExternalScroll() }
            navigateScroll(event, pointerInside: pointerInside)
            return pointerInside ? nil : event
        }
        guard event.window === panel else { return event }
        guard panel.isKeyWindow, !(panel.firstResponder is NSTextView) else { return event }
        guard event.type == .keyDown else { return event }
        if event.modifierFlags.contains(.command) {
            // Use the produced symbol, not US key positions. Shift can be
            // required for plus on one keyboard, or zero on another.
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad])
            if flags == .command || flags == [.command, .shift] {
                switch event.charactersIgnoringModifiers {
                case "+": changeZoom(1); return nil
                case "=" where flags == .command: changeZoom(1); return nil
                case "-": changeZoom(-1); return nil
                case "0": changeZoom(0); return nil
                default: break
                }
            }
        }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "v" {
            // A paste can start a tracker lookup. Other Command-V chords
            // belong to the responder chain, even during tracker selection.
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
            guard flags == .command || flags == [.command, .shift] || flags == [.command, .option, .shift] else { return event }
            if !event.isARepeat { onInput?(.paste(readPaste())) }
            return nil
        }
        // The first press may have revealed a new project or tracker.
        // Holding Return or keypad Enter must never confirm that change.
        if event.keyCode == 36 || event.keyCode == 76 {
            guard heldInputKeys.insert(event.keyCode).inserted, !event.isARepeat else { return nil }
        }
        // One Escape clears one draft or prompt. A held key must not also
        // stop detection on the newly empty card.
        if event.keyCode == 53, event.isARepeat { return nil }
        if handleEditingKey(event.keyCode, modifiers: event.modifierFlags, repeated: event.isARepeat) { return nil }
        if event.keyCode == 53 { onInput?(.escape); return nil }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let characters = event.charactersIgnoringModifiers,
              let input = PinnedInputEvent.typed(characters) else { return event }
        if case .text = input {
            guard viewState.trackerChoice == nil else { return event }
            if characters == " ", !acceptsEntrySpace() { return event }
        }
        onInput?(input)
        return nil
    }

    private func presentPanel(focus: Bool = false) {
        if focus { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
        syncGlobalScroll()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        // AppKit may order the panel out or back in without an explicit close.
        // Overlapping windows alone must not disable navigation from outside.
        syncGlobalScroll()
    }

    private func applyInteractionPreferences(_ preferences: PopupInteractionPreferences) {
        let changed = preferences.browseResults != browsesResults
        interactionPreferences = preferences
        if changed {
            if hasExplorationAction {
                discardTrackerChoice()
                clearRetry()
            }
            queuedResultDirections.removeAll()
            resultNavigationScheduled = false
            scrollOpacityRestore?.cancel()
            scrollOpacityRestore = nil
            scrollOpacityUntil = nil
            setScrollOpacity(1, animated: false)
            syncGlobalScroll()
            onRefreshSelection?()
        }
        if changed && isVisible { renderInspection() } else { syncViewState() }
    }

    private func syncGlobalScroll() {
        guard browsesResults, panel.isVisible else {
            guard let remove = removeGlobalScroll else { return }
            scrollGeneration += 1
            removeGlobalScroll = nil
            remove()
            return
        }
        guard removeGlobalScroll == nil else { return }
        scrollGeneration += 1
        let generation = scrollGeneration
        lastScrollAt = .distantPast
        removeGlobalScroll = observeGlobalScroll { [weak self] event in
            // Ignore events queued before a close, including after a fast reopen.
            guard let self, generation == scrollGeneration else { return }
            handleGlobalScroll(event)
        }
    }

    private func handleGlobalScroll(_ event: NSEvent) {
        guard panel.isVisible, !requiresPermissionGuide, panel.attachedSheet == nil, viewState.trackerChoice == nil,
              !panel.frame.contains(scrollPointer()) else { return }
        noteExternalScroll()
        navigateScroll(event, pointerInside: false)
        onExternalContentMayMove?()
    }

    private func navigateScroll(_ event: NSEvent, pointerInside: Bool) {
        guard browsesResults, let move = interactionPreferences.scrollModifier.navigation(for: event, pointerInside: pointerInside),
              move.shiftingProject ? viewState.navigation.canCycleProjects : viewState.navigation.canCycleResults,
              abs(move.delta) > 0.1, Date().timeIntervalSince(lastScrollAt) > 0.10 else { return }
        lastScrollAt = Date()
        let direction = move.delta > 0 ? -1 : 1
        if move.shiftingProject { cycleProject(direction) }
        else { cycleResult(direction, includeMisses: move.includeMisses) }
    }

    private func cycleResult(_ direction: Int, includeMisses: Bool = false) {
        guard browsesResults, viewState.navigation.canCycleResults else { return }
        dismissGuidance(resumeSelection: true)
        if onExploreNavigation?(direction, includeMisses) == true { return }
        guard displayedLines.count > 1 else { return }
        queuedResultDirections.append(direction >= 0 ? 1 : -1)
        scheduleNextResultNavigation()
    }

    private func scheduleNextResultNavigation() {
        guard !resultNavigationScheduled, let direction = queuedResultDirections.first else { return }
        resultNavigationScheduled = true
        navigationDirection = direction
        viewState.navigationDirection = direction
        DispatchQueue.main.asyncAfter(deadline: .now() + SpatialRailTransitionPolicy.directionLeadTime) { [weak self] in
            self?.applyScheduledResultNavigation()
        }
    }

    private func applyScheduledResultNavigation() {
        guard resultNavigationScheduled, !queuedResultDirections.isEmpty else { return }
        let direction = queuedResultDirections.removeFirst()
        resultNavigationScheduled = false
        guard displayedLines.count > 1 else {
            queuedResultDirections.removeAll()
            return
        }
        navigationGeneration = TicketTitleSettlePolicy.nextGeneration(after: navigationGeneration)
        selectedIndex = CircularNavigation.advancedIndex(current: selectedIndex, direction: direction, count: displayedLines.count)
        viewState.updateEntry(); syncViewState()
        if let selectedLine { onSelectionChange?(selectedLine) }
        scheduleNextResultNavigation()
    }

    private func resetResultInteraction() {
        clearRetry()
        dismissGuidance()
        queuedResultDirections.removeAll()
        resultNavigationScheduled = false
    }

    private func cycleProject(_ direction: Int) {
        // Discovery may have finished before its main-loop notification.
        if viewState.navigation == .projects { syncNavigation() }
        guard viewState.navigation.canCycleProjects, !guideScreenTracker() else { return }
        resetResultInteraction()
        let normalizedDirection = direction >= 0 ? 1 : -1
        navigationDirection = normalizedDirection
        viewState.navigationDirection = normalizedDirection
        onCycleProject?(normalizedDirection)
    }

    private var sizing: (window: CGSize, content: OverlayMetrics.InspectionLayout) {
        OverlayMetrics.sizing(lines: cardLines, preferences: presentationPreferences, browseResults: browsesResults)
    }

    private func renderTemporary() { renderInspection() }
    private func renderPinned(useSavedPosition: Bool) { renderInspection(useSavedPosition: useSavedPosition) }

    private func renderInspection(useSavedPosition: Bool = false) {
        let shouldRemainFocused = panel.isKeyWindow
        let probe = NuncidWindowPlacement.probeScreen
        guard let targetScreen = probe ?? (panel.isVisible ? panel.screen : nil) ?? screen(containing: anchorMouse) else { return }
        let visible = targetScreen.visibleFrame
        let layout = sizing
        let preset = presentationPreferences.width != .custom && !requiresPermissionGuide && !viewState.liveResize
        let hasResult = preset && selectedLine != nil && !isChoosingTracker && viewState.guidance == nil
        let size = requiresPermissionGuide
            ? InspectionZoom.bounded(CGSize(width: 580, height: 500), visible: visible)
            : zoom.windowSize(baseline: layout.window, visible: visible, preset: preset,
                              fitHeightToWidth: !browsesResults && hasResult)
        var origin = panel.frame.origin
        let anchorTopRight = anchorNextFrameToTopRight && panel.isVisible
        // A wrapped title can change the height even at 100%. Keep the header
        // still through both result and status changes, without saving a move.
        let keepHeader = preset && panel.isVisible && size.width == panel.frame.width
        if useSavedPosition {
            pinnedPlacement = PinnedPlacement(defaults: windowDefaults, display: screenID(targetScreen),
                                               scale: targetScreen.backingScaleFactor, anchorTop: preset)
            origin = pinnedPlacement?.origin(size: size, visible: visible, firstResult: hasResult)
                ?? CGPoint(x: visible.maxX - size.width - 20, y: visible.maxY - size.height - 20)
        } else if keepHeader, !anchorTopRight, isSticky,
                  pinnedPlacement?.display == screenID(targetScreen),
                  pinnedPlacement?.scale == targetScreen.backingScaleFactor,
                  let restored = pinnedPlacement?.origin(size: size, visible: visible, firstResult: hasResult) {
            origin = restored
        } else if anchorTopRight || keepHeader {
            origin = PanelPlacement.topRightAnchored(current: panel.frame, newSize: size, visibleFrame: visible)
            anchorNextFrameToTopRight = false
        } else if !panel.isVisible {
            origin = CGPoint(x: anchorMouse.x + 18, y: anchorMouse.y - size.height - 18)
            if origin.x + size.width > visible.maxX { origin.x = anchorMouse.x - size.width - 18 }
            if origin.y < visible.minY { origin.y = anchorMouse.y + 18 }
        }
        origin = PanelPlacement.clamped(origin: origin, size: size, visibleFrame: visible)
        isPositioningProgrammatically = true
        panel.level = requiresPermissionGuide ? .normal : .statusBar
        updatePanelSizeLimits(for: targetScreen)
        syncViewState(baseline: layout.content)
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
#if DEBUG
        if let probe, !probe.frame.contains(panel.frame) {
            fputs("Inspection panel would leave the probe display.\n", stderr)
            Darwin.exit(2)
        }
#endif
        isPositioningProgrammatically = false
        if anchorTopRight, isSticky { savePinnedOrigin() }
        if shouldRemainFocused { panel.makeKey() }
    }

    private func syncViewState(baseline: OverlayMetrics.InspectionLayout? = nil) {
        syncNavigation()
        viewState.permissionRequired = requiresPermissionGuide
        viewState.browseResults = browsesResults
        viewState.lines = cardLines
        viewState.selectedIndex = browsesResults ? selectedIndex : 0
        viewState.navigationGeneration = navigationGeneration
        viewState.navigationDirection = navigationDirection
        viewState.sticky = isSticky
        viewState.statusText = statusText
        viewState.preferences = presentationPreferences
        viewState.scrollModifier = interactionPreferences.scrollModifier
        viewState.zoomPercent = zoom.percent
        viewState.baseline = baseline ?? sizing.content
        viewState.pointerInside = containsPointer
    }

    private func updatePanelSizeLimits(for screen: NSScreen) {
        panel.contentMinSize = InspectionZoom.bounded(InspectionZoom.minimumWindow, visible: screen.visibleFrame)
        panel.contentMaxSize = InspectionZoom.bounded(
            CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude), visible: screen.visibleFrame
        )
    }

    private func screen(containing point: CGPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main ?? NSScreen.screens.first
    }
    private func screenID(_ screen: NSScreen) -> String { String((screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0) }
    private func savePinnedOrigin() {
        guard let screen = panel.screen else { return }
        let placement = PinnedPlacement(display: screenID(screen), scale: screen.backingScaleFactor,
                                        frame: panel.frame, anchorTop: presentationPreferences.width != .custom)
        placement.save(to: windowDefaults)
        pinnedPlacement = placement
    }
}
