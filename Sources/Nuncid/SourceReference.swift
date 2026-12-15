import AppKit
import SwiftUI

/// The URL captured by a menu must still describe the selected result at click time.
struct SourceReference: Equatable {
    enum Action: String {
        case key = "Copy Ticket Key"
        case link = "Copy Link"
    }

    let line: TicketLine
    let destination: URL?

    init?(_ line: TicketLine) {
        self.line = line
        destination = line.destinationURL
        if line.source == "gh" {
            guard destination != nil else { return nil }
        } else {
            guard line.id == "\(line.source):\(line.key)",
                  TokenParser.canonicalIssueKey(line.key) == line.key,
                  TrackerDirectory.shared.connections.contains(where: { $0.id == line.source })
            else { return nil }
        }
    }

    func text(for action: Action) -> String? {
        switch action {
        case .key: return line.source == "gh" ? nil : line.key
        case .link: return destination?.absoluteString
        }
    }
}

/// Only a live inspection panel supplies this capability. Appearance samples
/// and neighboring results keep the ordinary label without clipboard actions.
@MainActor final class ReferenceCopy: ObservableObject {
    var isCurrent: (TicketLine) -> Bool = { _ in false }
    @Published private(set) var editing = false
    func setEditing(_ value: Bool) {
        if editing != value { editing = value }
    }

    @discardableResult
    func perform(_ action: SourceReference.Action, on target: SourceReference,
                 write: (String) -> Bool = { ReferenceCopy.write($0, to: .general) }) -> String {
        guard !editing, isCurrent(target.line), SourceReference(target.line) == target,
              let text = target.text(for: action) else { return "Not copied" }
        return write(text) ? "Copied" : "Copy failed"
    }

    nonisolated static func write(_ text: String, to board: NSPasteboard) -> Bool {
        board.prepareForNewContents(with: .currentHostOnly)
        return board.setString(text, forType: .string)
    }
}

private struct ReferenceCopyKey: EnvironmentKey {
    static let defaultValue: ReferenceCopy? = nil
}

private struct SampleCardKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var isSampleCard: Bool {
        get { self[SampleCardKey.self] }
        set { self[SampleCardKey.self] = newValue }
    }

    var referenceCopy: ReferenceCopy? {
        get { self[ReferenceCopyKey.self] }
        set { self[ReferenceCopyKey.self] = newValue }
    }
}

/// Keep the spelling used for lookup. Only a verified GitHub target may
/// contribute a repository name. Browser endpoints never belong in the label.
struct SourceCaption {
    let badge: String
    let record: String

    init(_ line: TicketLine) {
        if line.source == "gh" {
            if let repo = line.verifiedRepository {
                badge = repo
                record = "\(line.key) in \(repo) on GitHub"
            } else {
                badge = "GitHub"
                record = "\(line.key) on GitHub"
            }
        } else {
            badge = Tracker(rawValue: line.source)?.rawValue ?? "Tracker"
            record = "\(line.key) on \(badge)"
        }
    }

    func label(linked: Bool) -> String { linked ? "Open \(record)" : record }

    func help(for target: SourceReference) -> String {
        if target.destination == nil { return "\(record). Control-click to copy the ticket key." }
        let options = target.line.source == "gh" ? "the link" : "the ticket key or link"
        return "Open \(record). Control-click to copy \(options)."
    }
}

struct SourceBadge: View {
    let caption: SourceCaption

    var body: some View {
        let label = Text(caption.badge).font(.caption2.weight(.semibold))
        ViewThatFits(in: .horizontal) {
            label.frame(maxWidth: 90).fixedSize(horizontal: true, vertical: false)
            label.frame(minWidth: 32)
        }
        .lineLimit(1).truncationMode(.middle)
        // The source can be the only distinction between identical keys.
        .foregroundStyle(Color.primary)
        .accessibilityLabel(caption.record)
    }
}

private struct CopyMenu: ViewModifier {
    @ObservedObject var copy: ReferenceCopy
    let target: SourceReference
    let caption: SourceCaption
    @State private var feedback: String?
    @State private var generation = 0

    @ViewBuilder private var commands: some View {
        if target.text(for: .key) != nil { command(.key) }
        if target.text(for: .link) != nil { command(.link) }
    }

    private func command(_ action: SourceReference.Action) -> some View {
        Button(action.rawValue) {
            let message = copy.perform(action, on: target)
            feedback = message
            generation += 1
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    private var notice: String? {
#if DEBUG
        // Preview the outcome without invoking a pasteboard or announcement.
        if CommandLine.arguments.contains("--overlay-copy-success-probe") { return "Copied" }
        if CommandLine.arguments.contains("--overlay-copy-failure-probe") { return "Copy failed" }
#endif
        return feedback
    }

    @ViewBuilder func body(content: Content) -> some View {
        if copy.editing {
            content.help(caption.label(linked: target.destination != nil))
        } else {
            content
                .help(caption.help(for: target))
                .opacity(notice == nil ? 1 : 0.01)
                .contextMenu { commands }
                .accessibilityActions { commands }
                .overlay(alignment: .trailing) {
                    if let notice {
                        Text(notice).font(.system(size: 11, weight: .semibold).width(.condensed))
                            .fixedSize().padding(.horizontal, 4).padding(.vertical, 2)
                            .frame(minWidth: 44)
                            .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                            .measureForCardProbe("copyNotice")
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .onChange(of: target) { _ in feedback = nil }
                .onDisappear { feedback = nil }
                .task(id: generation) {
                    guard feedback != nil else { return }
                    do { try await Task.sleep(nanoseconds: 1_300_000_000) } catch { return }
                    feedback = nil
                }
        }
    }
}

/// Reserve the link's visible width before the card scales down. Keep
/// the row's original height and center the link in its vertical padding.
private struct SourceLinkLayout: Layout {
    let scale: CGFloat

    private func linkProposal(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: proposal.width.map { $0 * scale }, height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let link = subviews.first else { return .zero }
        let size = link.sizeThatFits(linkProposal(proposal))
        return CGSize(width: size.width / scale, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                              proposal: linkProposal(proposal))
    }
}

struct SourceDestinationLink: View {
    let line: TicketLine
    @Environment(\.referenceCopy) private var copy
    @Environment(\.isSampleCard) private var isSample
    @State private var hovering = false

    var bodyScale: CGFloat = 1

    var body: some View {
        let scale = min(1, max(0.1, bodyScale))
        SourceLinkLayout(scale: scale) {
            link.measureForCardProbe("source")
                .scaleEffect(1 / scale, anchor: .trailing)
        }
    }

    @ViewBuilder private var link: some View {
        let caption = SourceCaption(line)
        // A live card may also have no copy actions. Only the appearance
        // sample skips destination resolution and renders a static label.
        if isSample {
            linkedBadge(caption).measureForCardProbe("sampleSource")
        } else if let copy, let target = SourceReference(line) {
            label(caption, url: target.destination)
                .modifier(CopyMenu(copy: copy, target: target, caption: caption))
        } else {
            let url = line.destinationURL
            label(caption, url: url).help(caption.label(linked: url != nil))
        }
    }

    private func linkedBadge(_ caption: SourceCaption) -> some View {
        HStack(spacing: 3) {
            SourceBadge(caption: caption)
            Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .bold))
        }
        .foregroundStyle(hovering ? Color.accentColor : Color.secondary)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(Color.accentColor.opacity(hovering ? 0.12 : 0.001), in: Capsule())
        .contentShape(Capsule())
    }

    @ViewBuilder private func label(_ caption: SourceCaption, url: URL?) -> some View {
        if let destination = url {
            Link(destination: destination) {
                linkedBadge(caption)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(caption.label(linked: true))
            .onHover { hovering = $0 }
        } else {
            SourceBadge(caption: caption)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
        }
    }
}
