import CoreGraphics
import Foundation

/// After CGWarp, CGEvent.location is often stale — track warps ourselves so
/// clicks land where the cursor was drawn. Menu bar / Dock auto-show need the
/// cursor on the *exact* display edge plus real mouseMoved HID events (warp alone
/// is ignored by the auto-hide UI).
var tracked = CGPoint.zero
var hasTracked = false

func readSystemLocation() -> CGPoint {
    CGEvent(source: nil)?.location ?? .zero
}

func eventSource() -> CGEventSource? {
    guard let source = CGEventSource(stateID: .hidSystemState) else { return nil }
    source.localEventsSuppressionInterval = 0
    return source
}

func displayBoundsUnion() -> CGRect {
    var displayCount: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &displayCount)
    guard displayCount > 0 else { return CGDisplayBounds(CGMainDisplayID()) }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
    CGGetActiveDisplayList(displayCount, &displays, &displayCount)
    var union = CGRect.null
    for id in displays.prefix(Int(displayCount)) {
        let bounds = CGDisplayBounds(id)
        union = union.isNull ? bounds : union.union(bounds)
    }
    return union.isNull ? CGDisplayBounds(CGMainDisplayID()) : union
}

func clampToDisplays(_ point: CGPoint) -> CGPoint {
    let bounds = displayBoundsUnion()
    guard bounds.width > 0, bounds.height > 0 else { return point }
    // Allow the exact top edge (y == minY) so menu bar auto-show can trigger.
    return CGPoint(
        x: min(max(point.x, bounds.minX), bounds.maxX - 0.5),
        y: min(max(point.y, bounds.minY), bounds.maxY - 0.5)
    )
}

func ensureTracked() {
    if !hasTracked {
        tracked = readSystemLocation()
        hasTracked = true
    }
}

func postMouseMoved(at loc: CGPoint) {
    guard let move = CGEvent(
        mouseEventSource: eventSource(),
        mouseType: .mouseMoved,
        mouseCursorPosition: loc,
        mouseButton: .left
    ) else { return }
    move.post(tap: .cghidEventTap)
}

func moveMouse(dx: Int, dy: Int) {
    guard dx != 0 || dy != 0 else { return }
    ensureTracked()
    let bounds = displayBoundsUnion()
    tracked.x += CGFloat(dx)
    tracked.y += CGFloat(dy)
    tracked = clampToDisplays(tracked)

    // Snap onto the top/bottom edge strip — auto-hide menu bar / Dock only wake
    // when the cursor is on that edge.
    let edgeSlack: CGFloat = 6
    if tracked.y <= bounds.minY + edgeSlack {
        tracked.y = bounds.minY
    } else if tracked.y >= bounds.maxY - 0.5 - edgeSlack {
        tracked.y = bounds.maxY - 0.5
    }

    CGWarpMouseCursorPosition(tracked)
    postMouseMoved(at: tracked)

    // Extra HID moves on the menubar / Dock edge — warp alone won't reveal them.
    if tracked.y <= bounds.minY + 0.5 || tracked.y >= bounds.maxY - 1 {
        postMouseMoved(at: tracked)
        usleep(3_000)
        postMouseMoved(at: tracked)
    }
}

func click(button: CGMouseButton) {
    ensureTracked()
    tracked = clampToDisplays(tracked)
    CGWarpMouseCursorPosition(tracked)
    postMouseMoved(at: tracked)

    let downType: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
    let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp

    if let down = CGEvent(
        mouseEventSource: eventSource(),
        mouseType: downType,
        mouseCursorPosition: tracked,
        mouseButton: button
    ) {
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        down.post(tap: .cghidEventTap)
    }
    usleep(12_000)
    if let up = CGEvent(
        mouseEventSource: eventSource(),
        mouseType: upType,
        mouseCursorPosition: tracked,
        mouseButton: button
    ) {
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        up.post(tap: .cghidEventTap)
    }
}

func scroll(lines: Int) {
    guard lines != 0 else { return }
    guard let event = CGEvent(
        scrollWheelEvent2Source: eventSource(),
        units: .line,
        wheelCount: 1,
        wheel1: Int32(lines),
        wheel2: 0,
        wheel3: 0
    ) else { return }
    event.post(tap: .cghidEventTap)
}

let args = CommandLine.arguments
guard args.count >= 2 else { exit(1) }

switch args[1] {
case "move":
    guard args.count >= 4 else { exit(1) }
    moveMouse(dx: Int(args[2]) ?? 0, dy: Int(args[3]) ?? 0)
case "click":
    click(button: args.count >= 3 && args[2] == "right" ? .right : .left)
case "scroll":
    guard args.count >= 3 else { exit(1) }
    scroll(lines: Int(args[2]) ?? 0)
default:
    exit(1)
}
