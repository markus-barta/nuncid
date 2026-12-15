import Foundation

enum ExplorationDisplayChecks {
    static func run() -> [String] {
        var failures: [String] = []
        let frames = [CGRect(x: 0, y: 0, width: 1440, height: 900),
                      CGRect(x: -1600, y: -120, width: 1600, height: 1000),
                      CGRect(x: 0, y: 900, width: 1920, height: 1080),
                      CGRect(x: 1440, y: -300, width: 1280, height: 800)]
        let displays = frames.enumerated().map { index, frame in
            ExplorationDisplay(id: UInt32(index + 1), frame: frame,
                content: CGRect(x: frame.minX, y: frame.minY + 24, width: frame.width, height: frame.height - 48),
                quartzBounds: CGRect(x: frame.minX, y: 900 - frame.maxY, width: frame.width, height: frame.height))
        }
        func runs(_ tiles: [ExplorationTile]) -> [UInt32] {
            tiles.reduce(into: []) { result, tile in
                if result.last != tile.display.id { result.append(tile.display.id) }
            }
        }
        for display in displays {
            let pointer = CGPoint(x: display.content.midX, y: display.content.midY)
            let tiles = ExplorationPolicy.scanTiles(on: displays.reversed(), around: pointer)
            let order = ExplorationPolicy.orderedDisplays(displays, around: pointer).map(\.id)
            if order.first != display.id || runs(tiles) != order || tiles.first?.bounds.contains(pointer) != true {
                failures.append("scan all displays sequentially with the invoked display first")
            }
            for target in displays {
                let own = tiles.filter { $0.display.id == target.id }
                let covered = stride(from: target.content.minX + 1, to: target.content.maxX, by: 37).allSatisfy { x in
                    stride(from: target.content.minY + 1, to: target.content.maxY, by: 37).allSatisfy { y in
                        own.contains { $0.bounds.contains(CGPoint(x: x, y: y)) }
                    }
                }
                if !covered || own.isEmpty { failures.append("complete content coverage on left, above and offset displays") }
                for tile in own {
                    guard let plan = target.capturePlan(for: tile.bounds) else {
                        failures.append("every queued tile has its own display capture plan"); continue
                    }
                    if plan.displayID != target.id || !target.content.contains(tile.bounds) || !target.quartzBounds.contains(plan.rect)
                        || plan.appKitRect(forQuartz: plan.rect) != tile.bounds {
                        failures.append("capture and marker coordinates round-trip on offset displays")
                    }
                }
            }
            let pending = Array(tiles.dropFirst(2))
            let target = displays.first { $0.id != display.id }!
            let reprioritized = ExplorationPolicy.reprioritize(pending, around: CGPoint(x: target.frame.midX, y: target.frame.midY))
            if reprioritized.first?.display.id != target.id || reprioritized.count != pending.count
                || Set(runs(reprioritized)).count != runs(reprioritized).count
                || !pending.allSatisfy({ reprioritized.contains($0) }) {
                failures.append("reprioritization keeps display groups intact without losing queued tiles")
            }
        }
        let mirrored = ExplorationDisplay(id: 99, frame: displays[0].frame, content: displays[0].content, quartzBounds: displays[0].quartzBounds)
        let pointer = CGPoint(x: 100, y: 100)
        if ExplorationPolicy.scanTiles(on: displays + [mirrored], around: pointer) != ExplorationPolicy.scanTiles(on: displays, around: pointer) {
            failures.append("mirrored frames are scanned only once")
        }
        if !ExplorationPolicy.scanTiles(on: [], around: pointer).isEmpty {
            failures.append("no awake displays means no capture work")
        }
        let remaining = Array(displays.dropFirst())
        if runs(ExplorationPolicy.scanTiles(on: remaining, around: pointer)).count != remaining.count {
            failures.append("remaining displays continue when the invocation display disappears")
        }
        for display in displays {
            let bounds = CGRect(x: display.frame.minX + 20, y: display.frame.minY + 50, width: 100, height: 20)
            if ExplorationPolicy.localMarker(bounds, on: display.frame) != CGRect(x: 20, y: 50, width: 100, height: 20)
                || displays.filter({ $0.id != display.id }).contains(where: { ExplorationPolicy.localMarker(bounds, on: $0.frame) != nil }) {
                failures.append("each occurrence draws only on its owning display")
            }
        }
        for display in displays {
            let frame = display.content
            let grid = ExplorationPolicy.tiles(in: frame, around: CGPoint(x: frame.maxX + 1, y: frame.midY))
            let farGrid = ExplorationPolicy.tiles(in: frame, around: CGPoint(x: frame.maxX + 800, y: frame.midY))
            if grid.count != farGrid.count || !grid.allSatisfy(farGrid.contains) {
                failures.append("a neighboring display must not get an extra partial capture")
            }
            for x in [frame.minX, frame.maxX - 1] {
                for y in [frame.minY, frame.maxY - 1] {
                    let corner = CGPoint(x: x, y: y)
                    let tiles = ExplorationPolicy.tiles(in: frame, around: corner)
                    let link = CGRect(x: x == frame.minX ? frame.minX + 8 : frame.maxX - 488,
                                      y: y == frame.minY ? frame.minY + 8 : frame.maxY - 28, width: 480, height: 20)
                    guard let first = tiles.first, first.contains(corner), first.contains(link),
                          frame.contains(first), first.size == CGSize(width: 620, height: 300),
                          tiles.count == grid.count, grid.allSatisfy(tiles.contains) else {
                        failures.append("the full corner tile must cover the link once on its own display")
                        continue
                    }
                }
            }
        }
        let tiny = CGRect(x: -28.35, y: 120.45, width: 27.1, height: 33.25)
        if ExplorationPolicy.tiles(in: tiny, around: tiny.origin) != [tiny] {
            failures.append("an edge click inside a small display must not duplicate or exceed its content")
        }
        for x: CGFloat in [1920, -3840] {
            let frame = CGRect(x: x, y: 0, width: 1920, height: 1080)
            let display = ExplorationDisplay(id: 5, frame: frame, content: frame, quartzBounds: frame)
            let start = (x + 920) + 3 * CGFloat(2840).ulp
            let crop = CGRect(x: start, y: 100, width: 1000, height: 240).intersection(frame)
            guard let plan = display.capturePlan(for: crop), frame.contains(plan.rect),
                  plan.rect.maxX == frame.maxX, abs(plan.rect.width - crop.width) < 0.000_001 else {
                failures.append("a fractional context read was lost at the right display edge")
                continue
            }
            let smaller = ExplorationDisplay(id: 5, frame: frame, content: frame,
                                             quartzBounds: frame.insetBy(dx: 1, dy: 0))
            if smaller.capturePlan(for: crop) != nil { failures.append("a changed viewport was clipped to fit") }
        }
        failures += checkQueuedCapture(on: displays[1])
        failures += checkPointerPriority()
        return failures
    }

    private static func checkQueuedCapture(on target: ExplorationDisplay) -> [String] {
        let session = ScreenSession(probe: { true }) // Another display stays awake.
        let read = session.read
        guard let plan = target.capturePlan(for: target.content) else { return ["missing queued plan"] }
        let bounds = target.quartzBounds
        var live: CGRect? = bounds
        var id = target.id
        func awake(_ display: UInt32) -> CGRect? { display == id ? live : nil }
        var captures = 0
        func sample(_ snapshot: ScreenSession.Read, during: () -> Void = {}) -> Int? {
            snapshot.sample(plan: plan, awakeBounds: awake) {
                captures += 1
                during()
                return captures
            }
        }
        for changed in [nil, CGRect.zero, .infinite, bounds.offsetBy(dx: 1, dy: 0), bounds.insetBy(dx: -1, dy: 0)] {
            live = changed
            _ = sample(read)
        }
        live = bounds
        id += 1
        _ = sample(read)
        id = target.id
        let outside = CapturePlan(displayID: id, rect: bounds.offsetBy(dx: 1, dy: 0),
                                  displayBounds: bounds, screenFrame: target.frame)
        guard !read.matches(outside, awakeBounds: awake),
              captures == 0, sample(read) == 1, sample(read, during: { live = nil }) == nil else {
            return ["a queued capture ignored its intended display or returned a removed screen"]
        }
        live = bounds
        guard sample(read, during: session.displaysChanged) == nil,
              read.current, sample(read) == nil, captures == 3, sample(session.read) == 4,
              sample(session.read, during: { session.set(.locked, active: true) }) == nil,
              sample(session.read) == nil, captures == 5 else {
            return ["a lock or layout change crossed a read, or fresh layout did not recover"]
        }
        print("Queued captures checked the target display before sampling and discarded changes before OCR")
        return []
    }

    private static func checkPointerPriority() -> [String] {
        var failures: [String] = []
        let frame = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let left = frame.offsetBy(dx: -frame.width, dy: -140)
        let displays = [ExplorationDisplay(id: 1, frame: frame, content: frame, quartzBounds: frame),
                        ExplorationDisplay(id: 2, frame: left, content: left, quartzBounds: left)]
        let origin = CGPoint(x: 60, y: 50)
        let far = CGPoint(x: 2480, y: 1380)
        let otherScreen = CGPoint(x: -2470, y: 1230)
        let original = ExplorationPolicy.scanTiles(on: displays, around: origin)
        var queue = ExplorationScanQueue()
        queue.reset(displays: displays, focus: origin, pointer: nil)
        guard let first = queue.next(near: nil), first == original.first else {
            return ["an ineligible pointer leaves the requested scan origin alone"]
        }
        let context = ExplorationTile(display: displays[0], bounds: frame)
        queue.requestContext(context)
        if queue.next(near: otherScreen) != context { failures.append("a scoped reread still runs first") }
        guard let moved = queue.next(near: far), moved.bounds.contains(far),
              let crossed = queue.next(near: otherScreen), crossed.bounds.contains(otherScreen) else {
            return failures + ["the very next pending tile covers a distant pointer on either display"]
        }
        var remaining = original
        for tile in [first, moved, crossed] {
            guard let index = remaining.firstIndex(of: tile) else { return failures + ["scan repeated work"] }
            remaining.remove(at: index)
        }
        let ordered = ExplorationPolicy.reprioritize(remaining, around: otherScreen)
        for expected in ordered {
            if queue.next(near: otherScreen) != expected {
                failures.append("a stationary pointer preserves the remaining scan order")
                break
            }
        }
        if !queue.isEmpty || queue.next(near: origin) != nil { failures.append("movement cannot restart finished work") }
        queue.requestContext(context)
        queue.reset(displays: displays, focus: origin, pointer: otherScreen)
        if queue.next(near: nil)?.bounds.contains(otherScreen) != true {
            failures.append("refresh drops stale context and uses the pointer instead of the old card focus")
        }
        return failures
    }
}
