#if DEBUG
import AppKit
import SwiftUI

@MainActor enum SettingsWindowChecks {
    static func run(_ state: AppState) async {
        guard settingsWindows().isEmpty else {
            fputs("self-test failed: settings window opened at startup\n", stderr); Darwin.exit(1)
        }
        guard let menu = NSApp.mainMenu?.items.first?.submenu,
              let settingsIndex = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) else {
            fputs("self-test failed: Settings command missing\n", stderr); Darwin.exit(1)
        }
        reopen()
        guard settingsWindows().count == 1, let reopened = settingsWindows().first,
              reopened.isVisible, reopened.contentView is NSHostingView<SettingsView> else {
            fputs("self-test failed: reopening the running app must reveal Settings\n", stderr)
            Darwin.exit(1)
        }
        reopen()
        guard settingsWindows().count == 1, settingsWindows().first === reopened else {
            fputs("self-test failed: repeated reopen replaced Settings\n", stderr)
            Darwin.exit(1)
        }
        // Use the real SwiftUI action in our own window. No system events
        // or Accessibility permission are needed to inspect this process.
        let restore = state.popupInteractionPreferences.restorePinned
        guard await waitForWindow({ lookupButton(in: reopened) != nil }),
              let lookup = lookupButton(in: reopened), lookup.accessibilityPerformPress(),
              await waitForWindow({ state.explorationDebugSnapshot()["manualLookupFocused"] as? Bool == true }) else {
            fputs("self-test failed: Settings did not open a focused manual card\n", stderr)
            Darwin.exit(1)
        }
        let report = state.explorationDebugSnapshot()
        guard report["detectionEnabled"] as? Bool == false, report["active"] as? Bool == false,
              report["workers"] as? Int == 0, report["remainingTiles"] as? Int == 0,
              state.popupInteractionPreferences.restorePinned == restore, reopened.isVisible else {
            fputs("self-test failed: manual lookup from Settings changed detection, a pin or Settings\n", stderr)
            Darwin.exit(1)
        }
        state.checkProbeIsolation()
        state.finishManualProbe()
        // A local probe must not animate a window to another display's Dock.
        if NuncidWindowPlacement.probeScreen == nil {
            reopened.miniaturize(nil)
            guard await waitForWindow({ reopened.isMiniaturized }) else {
                fputs("self-test failed: could not minimize Settings\n", stderr); Darwin.exit(1)
            }
            reopen()
            guard await waitForWindow({ reopened.isVisible && !reopened.isMiniaturized }),
                  settingsWindows().count == 1, settingsWindows().first === reopened else {
                fputs("self-test failed: reopen did not restore minimized Settings\n", stderr); Darwin.exit(1)
            }
        }
        reopened.close()
        guard let screen = NuncidWindowPlacement.probeScreen ?? NSScreen.main else { Darwin.exit(1) }
        let card = OverlayController(allowsCapture: false)
        let line = TicketLine(key: "SAMPLE-42", state: "open", title: "Synthetic", source: Tracker.ppm.rawValue)
        card.show([line], near: CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY))
        card.pin()
        reopen()
        guard reopened.isVisible, settingsWindows().count == 1, settingsWindows().first === reopened,
              card.isSticky, card.isVisible, card.selectedLine == line else {
            fputs("self-test failed: reopen with a pinned inspection\n", stderr)
            Darwin.exit(1)
        }
        card.hide()
        state.checkProbeIsolation()
        reopened.close()
        menu.performActionForItem(at: settingsIndex)
        guard settingsWindows().count == 1, let window = settingsWindows().first, window === reopened,
              window.title == "Nuncid Settings", window.isVisible,
              window.contentView is NSHostingView<SettingsView> else {
            fputs("self-test failed: settings must contain the real settings view\n", stderr); Darwin.exit(1)
        }
        window.close()
        menu.performActionForItem(at: settingsIndex)
        guard settingsWindows().count == 1, settingsWindows().first === window, window.isVisible else {
            fputs("self-test failed: reopening settings must reuse its populated window\n", stderr); Darwin.exit(1)
        }
        window.close()
        print("Nuncid settings startup and reopen checks passed")
        Darwin.exit(0)
    }

    private static func lookupButton(in element: NSAccessibilityProtocol) -> NSAccessibilityProtocol? {
        if element.accessibilityRole() == .button,
           element.accessibilityIdentifier() == "settings.manualLookup" { return element }
        for case let child as NSAccessibilityProtocol in element.accessibilityChildren() ?? [] {
            if let button = lookupButton(in: child) { return button }
        }
        return nil
    }

    private static func settingsWindows() -> [NSWindow] {
        NSApp.windows.filter { $0.title.contains("Settings") }
    }

    // Send the system's reopen event only to this isolated process.
    private static func reopen() {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEReopenApplication), targetDescriptor: .currentProcess(),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        do { _ = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 2) }
        catch {
            fputs("self-test failed: macOS reopen event delivery\n", stderr)
            Darwin.exit(1)
        }
    }

    // The Dock animation can finish after miniaturize returns.
    private static func waitForWindow(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }
}
#endif
