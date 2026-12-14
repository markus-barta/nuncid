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
            guard line.id == "\(line.source):\(line.key)", line.key.utf8.count <= 32,
                  let parsed = TokenParser.parse([line.key]).first, parsed.raw == line.key,
                  case let .issueKey(project, number) = parsed.kind, number > 0,
                  line.key.utf8.allSatisfy({ $0 < 128 }), line.key == "\(project)-\(number)",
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
                 write: (String) -> Bool = { ReferenceCopy.write($0, to: .general) }) -> String? {
        guard !editing, isCurrent(target.line), SourceReference(target.line) == target,
              let text = target.text(for: action) else { return nil }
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

extension EnvironmentValues {
    var referenceCopy: ReferenceCopy? {
        get { self[ReferenceCopyKey.self] }
        set { self[ReferenceCopyKey.self] = newValue }
    }
}

private struct CopyMenu: ViewModifier {
    @ObservedObject var copy: ReferenceCopy
    let target: SourceReference
    let bodyScale: CGFloat
    @State private var feedback: String?
    @State private var generation = 0

    @ViewBuilder private var commands: some View {
        if target.text(for: .key) != nil { command(.key) }
        if target.text(for: .link) != nil { command(.link) }
    }

    private func command(_ action: SourceReference.Action) -> some View {
        Button(action.rawValue) {
            guard let message = copy.perform(action, on: target) else { return }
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

    private var help: String {
        if target.destination == nil { return "Control-click to copy the ticket key" }
        let options = target.line.source == "gh" ? "the link" : "the ticket key or link"
        return "Open \(target.line.source.uppercased()) record. Control-click to copy \(options)."
    }

    @ViewBuilder func body(content: Content) -> some View {
        if copy.editing {
            content
        } else {
            content
                .opacity(notice == nil ? 1 : 0.01)
                .help(help)
                .contextMenu { commands }
                .accessibilityActions { commands }
                .overlay(alignment: .trailing) {
                    if let notice {
                        // This overlay has no layout cost. Keep the receipt readable
                        // when the rest of the ticket is scaled down to fit.
                        let scale = min(1, max(0.1, bodyScale))
                        Text(notice).font(.system(size: 11 / scale, weight: .semibold))
                            .fixedSize().padding(.horizontal, 5 / scale).padding(.vertical, 2 / scale)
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

struct SourceDestinationLink: View {
    let line: TicketLine
    var bodyScale: CGFloat = 1
    @Environment(\.referenceCopy) private var copy
    @State private var hovering = false

    var body: some View {
        if let copy, let target = SourceReference(line) {
            label(target.destination).modifier(CopyMenu(copy: copy, target: target, bodyScale: bodyScale))
        } else {
            label(line.destinationURL)
        }
    }

    @ViewBuilder private func label(_ url: URL?) -> some View {
        if let destination = url {
            Link(destination: destination) { linkedLabel }
                .buttonStyle(.plain)
                .help("Open \(line.source.uppercased()) record")
                .accessibilityLabel("Open \(line.key) in \(line.source.uppercased())")
                .onHover { hovering = $0 }
        } else {
            Text(line.source.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
        }
    }

    private var linkedLabel: some View {
        HStack(spacing: 3) {
            Text(line.source.uppercased())
            Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .bold))
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(hovering ? Color.accentColor : Color.secondary)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(Color.accentColor.opacity(hovering ? 0.12 : 0.001), in: Capsule())
        .contentShape(Capsule())
    }
}
