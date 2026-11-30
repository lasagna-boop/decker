import CoreGraphics
import Foundation

/// Fallback when DeckerMac bridge (:4243) is down.
/// Match DeckerMac / Barrier: warp + HID mouseMoved, suppression interval 0.
var tracked = CGPoint.zero
var hasTracked = false

let sharedSource: CGEventSource? = {
  let src = CGEventSource(stateID: .combinedSessionState)
  src?.localEventsSuppressionInterval = 0
  src?.setLocalEventsFilterDuringSuppressionState(
    [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
    state: .eventSuppressionStateSuppressionInterval
  )
  src?.setLocalEventsFilterDuringSuppressionState(
    [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
    state: .eventSuppressionStateRemoteMouseDrag
  )
  return src
}()

func readSystemLocation() -> CGPoint {
  CGEvent(source: nil)?.location ?? .zero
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

func postMouseMoved(at loc: CGPoint, dx: Int, dy: Int) {
  for src: CGEventSource? in [nil, sharedSource] {
    guard let move = CGEvent(
      mouseEventSource: src,
      mouseType: .mouseMoved,
      mouseCursorPosition: loc,
      mouseButton: .left
    ) else { continue }
    move.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
    move.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
    move.setDoubleValueField(.mouseEventDeltaX, value: Double(dx))
    move.setDoubleValueField(.mouseEventDeltaY, value: Double(dy))
    move.post(tap: .cghidEventTap)
    return
  }
}

func moveMouse(dx: Int, dy: Int) {
  guard dx != 0 || dy != 0 else { return }
  ensureTracked()
  let bounds = displayBoundsUnion()
  tracked.x += CGFloat(dx)
  tracked.y += CGFloat(dy)
  tracked = clampToDisplays(tracked)

  let atTop = tracked.y <= bounds.minY + 1
  let atBottom = tracked.y >= bounds.maxY - 1.5
  if atTop { tracked.y = bounds.minY }
  if atBottom { tracked.y = bounds.maxY - 1 }

  CGWarpMouseCursorPosition(tracked)
  var eventDy = dy
  if atTop, dy <= 0 { eventDy = min(dy, -1) }
  if atBottom, dy >= 0 { eventDy = max(dy, 1) }
  postMouseMoved(at: tracked, dx: dx, dy: eventDy)
}

func click(button: CGMouseButton) {
  ensureTracked()
  tracked = clampToDisplays(tracked)
  CGWarpMouseCursorPosition(tracked)
  postMouseMoved(at: tracked, dx: 0, dy: 0)

  let downType: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
  let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp

  if let down = CGEvent(
    mouseEventSource: sharedSource,
    mouseType: downType,
    mouseCursorPosition: tracked,
    mouseButton: button
  ) {
    down.setIntegerValueField(.mouseEventClickState, value: 1)
    down.post(tap: .cghidEventTap)
  }
  usleep(12_000)
  if let up = CGEvent(
    mouseEventSource: sharedSource,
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
    scrollWheelEvent2Source: sharedSource,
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
