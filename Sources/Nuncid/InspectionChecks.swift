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
        // Zoom is a requested scale. A narrow display must not turn it
        // into a new baseline, even after the result refreshes.
        for width in [CardWidth.compact, .standard, .wide] {
            for percent in stride(from: 30, through: 300, by: 10) {
                let zoom = InspectionZoom(percent)
                let card = CGSize(width: width.points, height: 210)
                let display = CGRect(x: 0, y: 0, width: 2560, height: 1200)
                let expected = max(300, Int(width.points) * percent / 100)
                for fit in [true, false] {
                    let frame = zoom.windowSize(baseline: card, visible: display, preset: true, fitHeightToWidth: fit)
                    check(frame.width == CGFloat(expected) && !zoom.widthIsCapped(frame.width, baseline: card),
                          "preset requested a fractional or incorrect width")
                }
                let custom = zoom.windowSize(baseline: card, visible: display, preset: false, fitHeightToWidth: false)
                check(custom == zoom.requestedSize(baseline: card), "custom width changed with preset rounding")
            }
        }
        let preset = CGSize(width: 590, height: 210)
        let narrow = CGRect(x: -1024, y: 0, width: 1024, height: 768)
        let wide = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let zoomed = InspectionZoom(300)
        zoomed.persist(defaults: defaults)
        let fittedSize = CGSize(width: 1008, height: 318)
        for screen in [narrow, wide, narrow] {
            let previous = InspectionZoom.bounded(zoomed.requestedSize(baseline: preset), visible: screen)
            let expected = screen == narrow ? fittedSize : CGSize(width: 1770, height: 514)
            check(zoomed.windowSize(baseline: preset, visible: screen, preset: true, fitHeightToWidth: false) == previous,
                  "Browse windows keep their height")
            let frame = InspectionZoom.load(defaults: defaults).windowSize(
                baseline: preset, visible: screen, preset: true, fitHeightToWidth: true)
            check(frame == expected, "width-limited zoom recovers on a wider display")
            let old = CGRect(x: screen.maxX - previous.width - 8, y: 120, width: previous.width, height: previous.height)
            let origin = PanelPlacement.topRightAnchored(current: old, newSize: frame, visibleFrame: screen)
            check(origin.x + frame.width == old.maxX && origin.y + frame.height == old.maxY,
                  "fitting left the zoom controls behind")
        }
        let statusSize = zoomed.windowSize(baseline: CGSize(width: 590, height: 264),
                                           visible: narrow, preset: true, fitHeightToWidth: false)
        var current = CGRect(x: narrow.minX + 8, y: 30, width: statusSize.width, height: statusSize.height)
        let headerTop = current.maxY
        for size in [fittedSize, fittedSize, statusSize] {
            check(size.width == current.width && zoomed.widthIsCapped(size.width, baseline: preset),
                  "width cap lost during a result refresh")
            let origin = PanelPlacement.topRightAnchored(current: current, newSize: size, visibleFrame: narrow)
            current = CGRect(origin: origin, size: size)
            check(current.maxY == headerTop, "refresh moved the header at high zoom")
        }
        var standard = CGRect(x: narrow.minX + 70, y: 180, width: 590, height: 210)
        let top = standard.maxY
        for height: CGFloat in [230, 210, 264, 230] {
            let frame = CGSize(width: standard.width, height: height)
            let origin = PanelPlacement.topRightAnchored(current: standard, newSize: frame, visibleFrame: narrow)
            standard = CGRect(origin: origin, size: frame)
            check(standard.maxY == top, "wrapped title or status moved the standard header")
        }
        // Simulate dragging a result, closing and reopening via an empty
        // status. The taller status may itself need clamping at the bottom.
        for (frame, prompt) in [(preset, CGSize(width: preset.width, height: 264)), (fittedSize, statusSize)] {
            let dragged = CGRect(x: narrow.minX + 8, y: 32, width: frame.width, height: frame.height)
            let pin = PinnedPlacement(display: "external", scale: 2, frame: dragged, anchorTop: true)
            pin.save(to: defaults)
            let original = defaults.persistentDomain(forName: name) as NSDictionary?
            for _ in 0..<4 {
                guard var restored = PinnedPlacement(defaults: defaults, display: "external", scale: 2, anchorTop: true) else {
                    return failures + ["lost pinned frame"]
                }
                let status = restored.origin(size: prompt, visible: narrow, firstResult: false)
                check(narrow.contains(CGRect(origin: status, size: prompt)), "status left the display")
                for next in [frame, CGSize(width: frame.width, height: frame.height + 20), frame] {
                    let point = restored.origin(size: next, visible: narrow, firstResult: true)
                    check(abs(point.y + next.height - dragged.maxY) * 2 <= 0.5, "reopening the pin moved its header")
                }
                _ = restored.origin(size: frame, visible: wide, firstResult: true)
            }
            check(PinnedPlacement(defaults: defaults, display: "built-in", scale: 2, anchorTop: true) == nil,
                  "position leaked onto a different display")
            check(PinnedPlacement(defaults: defaults, display: "external", scale: 1, anchorTop: true)?.top == nil,
                  "backing scale change used a stale top")
            let rollback = PinnedPlacement(defaults: defaults, display: "external", scale: 2, anchorTop: false)
            check(rollback?.bottom == dragged.origin && rollback?.top == nil, "rollback lost the bottom-left pair")
            check(original == (defaults.persistentDomain(forName: name) as NSDictionary?), "reading the pin rewrote its position")
        }
        defaults.set("-1000,80", forKey: "pinnedOrigin.external")
        guard var legacy = PinnedPlacement(defaults: defaults, display: "external", scale: 2, anchorTop: true),
              legacy.top == nil else { return failures + ["legacy move reused stale position"] }
        _ = legacy.origin(size: CGSize(width: 590, height: 264), visible: narrow, firstResult: false)
        let first = legacy.origin(size: preset, visible: narrow, firstResult: true)
        let wrapped = legacy.origin(size: CGSize(width: 590, height: 230), visible: narrow, firstResult: true)
        check(first == CGPoint(x: -1000, y: 80) && first.y + 210 == wrapped.y + 230,
              "legacy position missed its bottom on first result or moved the header later")
        check(!zoomed.widthIsCapped(1770, baseline: preset) && !zoomed.widthIsCapped(580, baseline: preset),
              "unconstrained or undersized window counted as a zoom cap")
        let tinyZoom = InspectionZoom(30)
        check(tinyZoom.windowSize(baseline: preset, visible: narrow, preset: true, fitHeightToWidth: true) == InspectionZoom.minimumWindow,
              "minimum summary window changed")
        print("Width-limited Single ticket zoom kept its scale and recovered on a wider display")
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
