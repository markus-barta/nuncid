import AppKit

/// Deterministic policy coverage; runtime UI probes additionally exercise the
/// coordinator, native frame constraints, focus and scroll-event routing.
enum InspectionChecks {
    static func run() -> [String] {
        var failures: [String] = []
        func check(_ value: Bool, _ name: String) { if !value { failures.append(name) } }
        do {
            let suite = "NuncidSelfTests.CardView." + UUID().uuidString
            guard let defaults = UserDefaults(suiteName: suite) else { return ["isolated card view settings"] }
            defer { defaults.removePersistentDomain(forName: suite) }
            let browseKey = "popup.browseResults"
            let neighbors = "presentation.alternativePreviews"
            let modifier = "popup.scrollModifier"
            func preferences() -> PopupInteractionPreferences { .load(defaults: defaults) }
            check(!preferences().browseResults, "fresh install uses a single ticket")
            defaults.set(2, forKey: neighbors)
            defaults.set("option", forKey: modifier)
            defaults.set(true, forKey: "popup.restorePinned")
            check(!preferences().browseResults && preferences().restorePinned, "saved defaults do not opt into browsing")
            defaults.set(4, forKey: neighbors)
            check(preferences().browseResults, "custom neighbor count retained")
            defaults.set(2, forKey: neighbors)
            defaults.set("control", forKey: modifier)
            check(preferences().browseResults && defaults.object(forKey: browseKey) == nil, "custom modifier retained without writes")
            defaults.set(4, forKey: neighbors)
            for enabled in [false, true, false] {
                var next = preferences()
                next.browseResults = enabled
                next.persist(defaults: defaults)
                check(preferences() == next && next.scrollModifier == .control && next.restorePinned
                        && defaults.integer(forKey: neighbors) == 4, "card view lost a saved preference")
            }
            if failures.isEmpty { print("Single ticket default and Browse kept existing card preferences on upgrade") }
        }

        var mode = DetectionMode()
        check(!mode.enabled && !mode.keepsWindow(pinned: false) && mode.keepsWindow(pinned: true), "launch off / restored pin")
        for _ in 0..<100 {
            mode.toggle()
            check(mode.enabled && mode.keepsWindow(pinned: false) && mode.keepsWindow(pinned: true), "on visibility independent of pin")
            mode.toggle()
            check(!mode.enabled && !mode.keepsWindow(pinned: false) && mode.keepsWindow(pinned: true), "off pin exception")
        }
        mode.toggle(); mode.stop(); mode.stop()
        check(!mode.enabled, "close/escape stop is idempotent")

        // In-memory wheel events only. Never post events to the desktop.
        func wheel(_ x: Int32, _ y: Int32, _ flags: CGEventFlags) -> NSEvent? {
            let input = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0)
            input?.flags = flags
            return input.flatMap { NSEvent(cgEvent: $0) }
        }
        guard let horizontal = wheel(7, 0, .maskShift), let reverse = wheel(-7, 1, .maskShift),
              let vertical = wheel(2, -9, .maskShift), let plain = wheel(0, 7, []),
              let option = wheel(0, 7, .maskAlternate), let retry = wheel(7, 0, [.maskShift, .maskAlternate]) else {
            return failures + ["could not create synthetic wheel events"]
        }
        let outside = PopupScrollModifier.shift.navigation(for: horizontal, pointerInside: false)
        check(outside?.delta == 7 && outside?.shiftingProject == false && outside?.includeMisses == false,
              "Shift outside browses results using the horizontal wheel axis")
        check(PopupScrollModifier.shift.navigation(for: reverse, pointerInside: false)?.delta == -7 &&
              PopupScrollModifier.shift.navigation(for: vertical, pointerInside: false)?.delta == -9,
              "shifted wheel uses the dominant axis and keeps direction")
        let inside = PopupScrollModifier.option.navigation(for: horizontal, pointerInside: true)
        check(inside?.shiftingProject == true && inside?.delta == 7, "Shift over the card changes projects")
        check(PopupScrollModifier.shift.navigation(for: plain, pointerInside: false) == nil &&
              PopupScrollModifier.option.navigation(for: horizontal, pointerInside: false) == nil &&
              PopupScrollModifier.shift.navigation(for: plain, pointerInside: true)?.delta == 7,
              "outside needs the chosen modifier while plain scrolling works inside")
        check(PopupScrollModifier.option.navigation(for: option, pointerInside: false)?.includeMisses == true &&
              PopupScrollModifier.shift.navigation(for: retry, pointerInside: false)?.includeMisses == true &&
              PopupScrollModifier.option.navigation(for: retry, pointerInside: false)?.delta == 0,
              "Option still includes misses without enabling global horizontal browsing for other modifiers")

        let start = Date(timeIntervalSince1970: 100)
        let point = CGPoint(x: 100, y: 100)
        var waiting = MenuBarTargetSelection()
        check(waiting.update(position: point, eligible: false, now: start.addingTimeInterval(3_600)) == .waiting, "no menu timeout")
        check(waiting.update(position: point, eligible: true, now: start.addingTimeInterval(3_601), clicked: true, permissionGranted: false) == .waiting, "permission pause retains target ownership")
        check(waiting.update(position: point, eligible: true, now: start.addingTimeInterval(3_602)) == .waiting, "resume requires fresh dwell")
        check(waiting.update(position: point, eligible: true, now: start.addingTimeInterval(3_603)) == .scan(point), "resume selects exactly once")
        check(waiting.update(position: point, eligible: true, now: start.addingTimeInterval(3_604), clicked: true) == .cancelled, "consumed target cannot duplicate scan")

        let name = "at.markusbarta.nuncid.inspection-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name); defaults.synchronize() }
        defaults.set("keep", forKey: "presentation.textSize")
        defaults.set("keep", forKey: "inspectHotKey")
        check(InspectionZoom.load(defaults: defaults).percent == 100, "zoom defaults to baseline")
        for percentage in stride(from: 30, through: 300, by: 10) {
            let zoom = InspectionZoom(percentage)
            zoom.persist(defaults: defaults)
            check(InspectionZoom.load(defaults: defaults) == zoom, "zoom roundtrip \(percentage)")
            check(zoom.changed(by: 1).percent == min(300, percentage + 10), "zoom increment")
            check(zoom.changed(by: -1).percent == max(30, percentage - 10), "zoom decrement")
            let baseline = CGSize(width: 1_000, height: 800)
            let requested = zoom.requestedSize(baseline: baseline)
            let roundtrip = zoom.baseline(afterResize: requested)
            check(abs(roundtrip.width - baseline.width) < 0.001 && abs(roundtrip.height - baseline.height) < 0.001, "resize inverses zoom without feedback")
            for visible in [CGRect(x: 2560, y: 0, width: 1512, height: 944), CGRect(x: -1920, y: -300, width: 1920, height: 1080), CGRect(x: 0, y: 0, width: 240, height: 120)] {
                let bounded = InspectionZoom.bounded(requested, visible: visible)
                check(bounded.width <= visible.width && bounded.height <= visible.height, "frame never exceeds usable screen")
                check(bounded.width > 0 && bounded.height > 0, "positive frame even on tiny display")
                let origin = PanelPlacement.clamped(origin: CGPoint(x: 9_999, y: -9_999), size: bounded, visibleFrame: visible)
                check(visible.contains(CGRect(origin: origin, size: bounded)), "placement supports negative display origins")
            }
        }
        let anchored = CGRect(x: 400, y: 400, width: 400, height: 300)
        let grown = PanelPlacement.topRightAnchored(current: anchored, newSize: CGSize(width: 500, height: 360), visibleFrame: CGRect(x: 0, y: 0, width: 1_600, height: 1_000))
        check(grown.x + 500 == anchored.maxX && grown.y + 360 == anchored.maxY, "zoom keeps the top-right corner fixed")
        let shrunk = PanelPlacement.topRightAnchored(current: anchored, newSize: CGSize(width: 280, height: 180), visibleFrame: CGRect(x: 0, y: 0, width: 1_600, height: 1_000))
        check(shrunk.x + 280 == anchored.maxX && shrunk.y + 180 == anchored.maxY, "zoom out keeps the top-right corner fixed")
        let natural = CGSize(width: 520, height: 400)
        let tight = CGSize(width: 260, height: 120)
        let fitted = InspectionZoom.contentScale(natural: natural, available: tight)
        check(fitted < 1 && natural.width * fitted <= tight.width + 0.001 && natural.height * fitted <= tight.height + 0.001, "content scales inside the window")
        check(InspectionZoom.contentScale(natural: natural, available: natural) == 1, "matching window uses the natural card")
        check(NeighborRailPolicy.displayedCount(fitted: 0, lineCount: 5) == 2, "short window still shows the previous and next tickets")
        check(NeighborRailPolicy.displayedCount(fitted: 0, lineCount: 2) == 1, "one other ticket stays visible")
        check(NeighborRailPolicy.displayedCount(fitted: 6, lineCount: 4) == 3, "neighbor budget never exceeds the other tickets")
        let pair = NeighborRailPolicy.indices(count: 5, selectedIndex: 2, visibleCount: NeighborRailPolicy.displayedCount(fitted: 0, lineCount: 5))
        check(pair.previous == [1] && pair.next == [3], "the adjacent ids are the scroll destinations")
        check(InspectionZoom(-1).percent == 30 && InspectionZoom(301).percent == 300, "saved zoom clamped")
        check(InspectionZoom().percent == 100, "center reset")
        check(defaults.string(forKey: "presentation.textSize") == "keep" && defaults.string(forKey: "inspectHotKey") == "keep", "zoom never changes appearance or shortcuts")
        return failures
    }
}
