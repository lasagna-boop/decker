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

func displayContaining(_ point: CGPoint) -> CGRect? {
  var id: CGDirectDisplayID = 0
  var count: UInt32 = 0
  guard CGGetDisplaysWithPoint(point, 1, &id, &count) == .success, count > 0 else { return nil }
  return CGDisplayBounds(id)
}

/// Keeps the point on a real display; off-display points are pulled onto the main one.
func clampToDisplays(_ point: CGPoint) -> CGPoint {
  let screen = displayContaining(point) ?? CGDisplayBounds(CGMainDisplayID())
  guard screen.width > 0, screen.height > 0 else { return point }
  return CGPoint(
    x: min(max(point.x, screen.minX), screen.maxX - 0.5),
    y: min(max(point.y, screen.minY), screen.maxY - 1)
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
  let start = displayContaining(tracked) ?? CGDisplayBounds(CGMainDisplayID())

  // Left/right stay free so the cursor can cross onto a neighbouring display.
  var next = CGPoint(x: tracked.x + CGFloat(dx), y: tracked.y + CGFloat(dy))
  let union = displayBoundsUnion()
  next.x = min(max(next.x, union.minX), union.maxX - 0.5)
  let screen: CGRect
  if let neighbour = displayContaining(CGPoint(x: next.x, y: tracked.y)) {
    screen = neighbour
  } else {
    screen = start
    next.x = min(max(next.x, start.minX), start.maxX - 0.5)
  }

  // Top/bottom are hard walls of the display the cursor is on.
  next.y = min(max(next.y, screen.minY), screen.maxY - 1)
  let atTop = next.y <= screen.minY
  let atBottom = next.y >= screen.maxY - 1
  tracked = next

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

func postKey(code: UInt16, flags: CGEventFlags) {
  let keyCode = CGKeyCode(code)
  if let down = CGEvent(keyboardEventSource: sharedSource, virtualKey: keyCode, keyDown: true) {
    down.flags = flags
    down.post(tap: .cghidEventTap)
  }
  usleep(8_000)
  if let up = CGEvent(keyboardEventSource: sharedSource, virtualKey: keyCode, keyDown: false) {
    up.flags = flags
    up.post(tap: .cghidEventTap)
  }
}

func postType(_ text: String) {
  for scalar in text.unicodeScalars {
    if scalar == "\n" || scalar == "\r" {
      postKey(code: 36, flags: [])
      continue
    }
    if scalar == "\t" {
      postKey(code: 48, flags: [])
      continue
    }
    var chars = [UniChar](String(scalar).utf16)
    guard let down = CGEvent(keyboardEventSource: sharedSource, virtualKey: 0, keyDown: true) else { continue }
    chars.withUnsafeMutableBufferPointer { buf in
      down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
    }
    down.post(tap: .cghidEventTap)
    if let up = CGEvent(keyboardEventSource: sharedSource, virtualKey: 0, keyDown: false) {
      chars.withUnsafeMutableBufferPointer { buf in
        up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
      }
      up.post(tap: .cghidEventTap)
    }
    usleep(4_000)
  }
}

func flagsFromArgs(_ tokens: ArraySlice<String>) -> CGEventFlags {
  var flags: CGEventFlags = []
  for token in tokens {
    switch token.lowercased() {
    case "cmd", "command": flags.insert(.maskCommand)
    case "opt", "option", "alt": flags.insert(.maskAlternate)
    case "shift": flags.insert(.maskShift)
    case "ctrl", "control": flags.insert(.maskControl)
    case "fn": flags.insert(.maskSecondaryFn)
    default: break
    }
  }
  return flags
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
case "key":
  guard args.count >= 3, let code = UInt16(args[2]) else { exit(1) }
  postKey(code: code, flags: flagsFromArgs(args.dropFirst(3)))
case "type":
  guard args.count >= 3 else { exit(1) }
  postType(args.dropFirst(2).joined(separator: " "))
case "media":
  // Fallback binary has no AppKit NSEvent path — emulate with keycodes.
  guard args.count >= 3 else { exit(1) }
  switch args[2].lowercased() {
  case "play", "playpause", "pause":
    postKey(code: 49, flags: [])
  case "rewind", "back":
    postKey(code: 123, flags: [])
  case "fast", "forward", "ff":
    postKey(code: 124, flags: [])
  default:
    exit(1)
  }
default:
  exit(1)
}
