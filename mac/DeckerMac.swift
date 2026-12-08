import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Network

private let agentPort = 4242
private let expoPort = 8081
private let pointerBridgePort: NWEndpoint.Port = 4243
private let agentHealthURL = URL(string: "http://127.0.0.1:\(agentPort)/health")!
private let expoProbeURL = URL(string: "http://127.0.0.1:\(expoPort)")!

protocol BridgeEventLogging: AnyObject {
  func bridgeDidEvent(_ line: String)
}

/// Agent talks here so HID events are posted by DeckerMac itself (Accessibility).
/// Line protocol:
///   `ping`
///   `move dx dy` | `click left|right` | `scroll n`
///   `key <keycode> [cmd|opt|shift|ctrl]*`  — key down/up (space=49, arrows=123/124, …)
///   `type <text>` — unicode keystrokes into the frontmost app
///
/// Keep a long-lived TCP connection: opening a socket per move was causing edge lag.
/// Pointer path follows Barrier: warp + HID mouseMoved, suppression interval 0.
/// Keys must NOT go through osascript/System Events — that hits TCC error 1002 when
/// only DeckerMac (not node/osascript) is trusted for Accessibility.
final class PointerBridge {
  /// How phone moves are delivered; switchable from the test terminal to find
  /// which one makes macOS reveal the menu bar / auto-hide Dock.
  enum EdgeMode: Int, CaseIterable {
    case warpAndMove, eventOnly, eventPush, hidPush

    var label: String {
      switch self {
      case .warpAndMove: return "A warp+move"
      case .eventOnly: return "B event only"
      case .eventPush: return "C event push"
      case .hidPush: return "D HID push"
      }
    }
  }

  weak var eventLog: BridgeEventLogging?
  /// When false, high-frequency `move` lines are omitted from the test terminal.
  var logMoves = false
  /// Read and written on the main thread only (moves run inside main.sync).
  var edgeMode: EdgeMode = .warpAndMove {
    didSet { lastEdge = nil }
  }
  private var lastEdge: String?
  private let hidSource: CGEventSource? = {
    let src = CGEventSource(stateID: .hidSystemState)
    src?.localEventsSuppressionInterval = 0
    return src
  }()

  private var listener: NWListener?
  private let queue = DispatchQueue(label: "com.decker.mac.pointer")
  private var tracked = CGPoint.zero
  private var hasTracked = false
  private let source: CGEventSource? = {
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

  func start() {
    do {
      let listener = try NWListener(using: .tcp, on: pointerBridgePort)
      listener.newConnectionHandler = { [weak self] connection in
        self?.handle(connection)
      }
      listener.start(queue: queue)
      self.listener = listener
    } catch {
      NSLog("Decker pointer bridge listen error: \(error)")
    }
  }

  func stop() {
    listener?.cancel()
    listener = nil
  }

  private func handle(_ connection: NWConnection) {
    connection.start(queue: queue)
    receive(on: connection, buffer: Data())
  }

  private func receive(on connection: NWConnection, buffer: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] data, _, isComplete, error in
      guard let self else { return }
      if error != nil {
        connection.cancel()
        return
      }
      var next = buffer
      if let data, !data.isEmpty { next.append(data) }
      while let range = next.range(of: Data([0x0A])) {
        let lineData = next.subdata(in: next.startIndex..<range.lowerBound)
        next.removeSubrange(next.startIndex...range.lowerBound)
        let line = String(data: lineData, encoding: .utf8)?
          .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !line.isEmpty {
          let reply = self.handleLine(line)
          connection.send(
            content: (reply + "\n").data(using: .utf8),
            completion: .contentProcessed { _ in }
          )
        }
      }
      if isComplete {
        connection.cancel()
        return
      }
      self.receive(on: connection, buffer: next)
    }
  }

  /// Lines from the app (not the phone) that should land in the same event log.
  func log(_ message: String) {
    emit(message)
  }

  private func emit(_ message: String, isMove: Bool = false) {
    if isMove, !logMoves { return }
    let stamp = Self.timeFormatter.string(from: Date())
    let row = "\(stamp)  \(message)"
    DispatchQueue.main.async { [weak self] in
      self?.eventLog?.bridgeDidEvent(row)
    }
    if let handle = Self.logFileHandle() {
      if let data = (row + "\n").data(using: .utf8) {
        handle.write(data)
      }
    }
  }

  private static let timeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm:ss.SSS"
    return f
  }()

  private static func logFileHandle() -> FileHandle? {
    let url = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/decker-mac-events.log")
    if !FileManager.default.fileExists(atPath: url.path) {
      FileManager.default.createFile(atPath: url.path, contents: nil)
    }
    guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
    _ = try? handle.seekToEnd()
    return handle
  }

  private static func keyLabel(_ code: UInt16) -> String {
    switch code {
    case 49: return "Space"
    case 36: return "Return"
    case 51: return "Delete"
    case 53: return "Esc"
    case 123: return "←"
    case 124: return "→"
    case 125: return "↓"
    case 126: return "↑"
    case 48: return "Tab"
    case 63: return "Fn"
    default: return "code \(code)"
    }
  }

  private func handleLine(_ line: String) -> String {
    let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    guard let cmd = parts.first?.lowercased() else { return "ERR empty" }
    // HID posts must run on the main thread or the cursor / edge UI can ignore them.
    return DispatchQueue.main.sync {
      switch cmd {
      case "ping":
        return "OK"
      case "ax":
        // Ad-hoc builds often report false here even when TCC already allows
        // com.decker.mac — treat as advisory, not a hard gate.
        return AXIsProcessTrusted() ? "OK trusted" : "OK untrusted-api"
      case "move":
        guard parts.count >= 3, let dx = Int(parts[1]), let dy = Int(parts[2]) else {
          return "ERR usage: move dx dy"
        }
        postMove(dx: dx, dy: dy)
        emit("MOVE  dx=\(dx) dy=\(dy)  →  (\(Int(tracked.x)), \(Int(tracked.y)))", isMove: true)
        return "OK"
      case "click":
        let button = (parts.count >= 2 ? parts[1] : "left").lowercased()
        postClick(right: button == "right")
        emit("CLICK \(button.uppercased())  @ (\(Int(tracked.x)), \(Int(tracked.y)))")
        return "OK"
      case "scroll":
        guard parts.count >= 2, let lines = Int(parts[1]) else {
          return "ERR usage: scroll n"
        }
        postScroll(lines: lines)
        emit("SCROLL  lines=\(lines)")
        return "OK"
      case "key":
        guard parts.count >= 2, let code = UInt16(parts[1]) else {
          return "ERR usage: key <keycode> [cmd|opt|shift|ctrl]*"
        }
        var flags: CGEventFlags = []
        var modNames: [String] = []
        for token in parts.dropFirst(2) {
          switch token.lowercased() {
          case "cmd", "command":
            flags.insert(.maskCommand); modNames.append("⌘")
          case "opt", "option", "alt":
            flags.insert(.maskAlternate); modNames.append("⌥")
          case "shift":
            flags.insert(.maskShift); modNames.append("⇧")
          case "ctrl", "control":
            flags.insert(.maskControl); modNames.append("⌃")
          case "fn":
            flags.insert(.maskSecondaryFn); modNames.append("fn")
          default:
            return "ERR unknown modifier \(token)"
          }
        }
        postKey(code: code, flags: flags)
        let mods = modNames.isEmpty ? "" : modNames.joined() + " "
        emit("KEY  \(mods)\(Self.keyLabel(code))")
        return "OK"
      case "media":
        // media play | media rewind | media fast
        guard parts.count >= 2 else { return "ERR usage: media play|rewind|fast" }
        let kind = parts[1].lowercased()
        // NX_KEYTYPE_PLAY=16, REWIND=20, FAST=19
        let nx: Int32
        let label: String
        switch kind {
        case "play", "playpause", "pause":
          nx = 16; label = "⏯ Play/Pause"
        case "rewind", "back":
          nx = 20; label = "⏪ Rewind"
        case "fast", "forward", "ff":
          nx = 19; label = "⏩ Fast"
        case "next":
          nx = 17; label = "⏭ Next"
        case "prev", "previous":
          nx = 18; label = "⏮ Prev"
        default:
          return "ERR usage: media play|rewind|fast|next|prev"
        }
        postMediaKey(nxType: nx)
        emit("MEDIA  \(label)")
        return "OK"
      case "type":
        // Everything after "type " is literal text (may contain spaces).
        let prefix = "type"
        guard line.count > prefix.count + 1 else { return "ERR usage: type <text>" }
        let start = line.index(line.startIndex, offsetBy: prefix.count)
        var text = String(line[start...])
        if text.first?.isWhitespace == true { text = String(text.drop(while: { $0.isWhitespace })) }
        guard !text.isEmpty else { return "ERR usage: type <text>" }
        postType(text)
        let preview = text.count > 80 ? String(text.prefix(80)) + "…" : text
        emit("TYPE  \"\(preview.replacingOccurrences(of: "\n", with: "\\n"))\"")
        return "OK"
      default:
        emit("ERR  unknown \(cmd)")
        return "ERR unknown \(cmd)"
      }
    }
  }

  /// Local self-test from the Test Terminal UI (same path as the phone).
  func selfTestKey(_ code: UInt16, flags: CGEventFlags = []) {
    DispatchQueue.main.async {
      self.postKey(code: code, flags: flags)
      self.emit("KEY  \(Self.keyLabel(code))  (self-test)")
    }
  }

  func selfTestClick(right: Bool) {
    DispatchQueue.main.async {
      self.postClick(right: right)
      self.emit("CLICK \(right ? "RIGHT" : "LEFT")  (self-test)  @ (\(Int(self.tracked.x)), \(Int(self.tracked.y)))")
    }
  }

  private func readSystemLocation() -> CGPoint {
    CGEvent(source: nil)?.location ?? .zero
  }

  private func displayBoundsUnion() -> CGRect {
    var union = CGRect.null
    for screen in NSScreen.screens {
      guard
        let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
      else { continue }
      let bounds = CGDisplayBounds(CGDirectDisplayID(num.uint32Value))
      union = union.isNull ? bounds : union.union(bounds)
    }
    return union.isNull ? CGDisplayBounds(CGMainDisplayID()) : union
  }

  private func displayContaining(_ point: CGPoint) -> CGRect? {
    var id: CGDirectDisplayID = 0
    var count: UInt32 = 0
    guard CGGetDisplaysWithPoint(point, 1, &id, &count) == .success, count > 0 else { return nil }
    return CGDisplayBounds(id)
  }

  /// Keeps the point on a real display; off-display points are pulled onto the main one.
  private func clampToDisplays(_ point: CGPoint) -> CGPoint {
    let screen = displayContaining(point) ?? CGDisplayBounds(CGMainDisplayID())
    guard screen.width > 0, screen.height > 0 else { return point }
    return CGPoint(
      x: min(max(point.x, screen.minX), screen.maxX - 0.5),
      y: min(max(point.y, screen.minY), screen.maxY - 1)
    )
  }

  private func ensureTracked() {
    if !hasTracked {
      tracked = readSystemLocation()
      hasTracked = true
    }
  }

  private func postMouseMoved(at loc: CGPoint, dx: Int, dy: Int, via override: CGEventSource? = nil) {
    // NULL source matches Barrier; also try our configured source.
    let sources: [CGEventSource?] = override.map { [$0] } ?? [nil, source]
    for src in sources {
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

  private func postMove(dx: Int, dy: Int) {
    guard dx != 0 || dy != 0 else { return }
    ensureTracked()
    // A stale `tracked` (physical mouse, or macOS refusing a warp) loses the cursor.
    let real = readSystemLocation()
    if abs(real.x - tracked.x) > 3 || abs(real.y - tracked.y) > 3 { tracked = real }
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

    // Top/bottom are hard walls of the display the cursor is on, pinned to the
    // exact rows that reveal the menu bar and auto-hide Dock.
    next.y = min(max(next.y, screen.minY), screen.maxY - 1)
    let atTop = next.y <= screen.minY
    let atBottom = next.y >= screen.maxY - 1
    tracked = next

    var eventDy = dy
    if atTop, dy <= 0 { eventDy = min(dy, -1) }
    if atBottom, dy >= 0 { eventDy = max(dy, 1) }

    // Event location one row past the wall, like a real mouse pushing into it;
    // WindowServer clamps the cursor itself.
    var pushed = tracked
    if atTop { pushed.y = screen.minY - 1 }
    if atBottom { pushed.y = screen.maxY }

    switch edgeMode {
    case .warpAndMove:
      // Warp keeps the on-screen cursor in sync (event-only from a background
      // queue once stuck ~50px shy of the edge; moves now run on main).
      CGWarpMouseCursorPosition(tracked)
      postMouseMoved(at: tracked, dx: dx, dy: eventDy)
    case .eventOnly:
      postMouseMoved(at: tracked, dx: dx, dy: eventDy)
    case .eventPush:
      postMouseMoved(at: pushed, dx: dx, dy: eventDy)
    case .hidPush:
      postMouseMoved(at: pushed, dx: dx, dy: eventDy, via: hidSource)
    }

    let edge = atTop ? "TOP" : atBottom ? "BOTTOM" : nil
    if edge != lastEdge {
      lastEdge = edge
      if let edge {
        emit("EDGE  \(edge)  mode=\(edgeMode.label)  @ (\(Int(tracked.x)), \(Int(tracked.y)))")
      }
    }
  }

  private func postClick(right: Bool) {
    ensureTracked()
    tracked = clampToDisplays(tracked)
    CGWarpMouseCursorPosition(tracked)
    postMouseMoved(at: tracked, dx: 0, dy: 0)

    let button: CGMouseButton = right ? .right : .left
    let downType: CGEventType = right ? .rightMouseDown : .leftMouseDown
    let upType: CGEventType = right ? .rightMouseUp : .leftMouseUp
    if let down = CGEvent(
      mouseEventSource: source,
      mouseType: downType,
      mouseCursorPosition: tracked,
      mouseButton: button
    ) {
      down.setIntegerValueField(.mouseEventClickState, value: 1)
      down.post(tap: .cghidEventTap)
    }
    usleep(12_000)
    if let up = CGEvent(
      mouseEventSource: source,
      mouseType: upType,
      mouseCursorPosition: tracked,
      mouseButton: button
    ) {
      up.setIntegerValueField(.mouseEventClickState, value: 1)
      up.post(tap: .cghidEventTap)
    }
  }

  private func postScroll(lines: Int) {
    guard lines != 0 else { return }
    if let event = CGEvent(
      scrollWheelEvent2Source: source,
      units: .line,
      wheelCount: 1,
      wheel1: Int32(lines),
      wheel2: 0,
      wheel3: 0
    ) {
      event.post(tap: .cghidEventTap)
    }
  }

  private func postKey(code: UInt16, flags: CGEventFlags) {
    if !AXIsProcessTrusted() {
      emit("NOTE  AXIsProcessTrusted=false (common for ad-hoc) — still posting \(Self.keyLabel(code))")
    }
    let keyCode = CGKeyCode(code)
    // Post down/up via both HID and session taps; nil source is more compatible
    // with browsers than a custom CGEventSource alone.
    for keyDown in [true, false] {
      for src: CGEventSource? in [nil, source] {
        guard let ev = CGEvent(
          keyboardEventSource: src,
          virtualKey: keyCode,
          keyDown: keyDown
        ) else { continue }
        ev.flags = flags
        ev.post(tap: .cghidEventTap)
        ev.post(tap: .cgSessionEventTap)
        break
      }
      if keyDown { usleep(12_000) }
    }
  }

  /// NX media keys (play/rewind/fast) — reach MediaRemote / browser media sessions
  /// even when Decker itself is frontmost.
  private func postMediaKey(nxType: Int32) {
    if !AXIsProcessTrusted() {
      emit("NOTE  AXIsProcessTrusted=false — still posting media key")
    }
    func pulse(_ down: Bool) {
      let unit: Int = down ? 0x0A : 0x0B
      let data1 = Int((Int(nxType) << 16) | (unit << 8))
      guard
        let ns = NSEvent.otherEvent(
          with: .systemDefined,
          location: .zero,
          modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(unit << 8)),
          timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: 0,
          context: nil,
          subtype: 8,
          data1: data1,
          data2: -1
        ),
        let cg = ns.cgEvent
      else { return }
      cg.post(tap: .cghidEventTap)
      cg.post(tap: .cgSessionEventTap)
    }
    pulse(true)
    usleep(12_000)
    pulse(false)
  }

  private func postType(_ text: String) {
    // Prefer unicode injection so layout/IME does not mangle Latin/Cyrillic.
    for scalar in text.unicodeScalars {
      if scalar == "\n" || scalar == "\r" {
        postKey(code: 36, flags: []) // Return
        continue
      }
      if scalar == "\t" {
        postKey(code: 48, flags: []) // Tab
        continue
      }
      var chars = [UniChar](String(scalar).utf16)
      guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) else { continue }
      chars.withUnsafeMutableBufferPointer { buf in
        down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
      }
      down.post(tap: .cghidEventTap)
      if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
        chars.withUnsafeMutableBufferPointer { buf in
          up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
        }
        up.post(tap: .cghidEventTap)
      }
      usleep(4_000)
    }
  }
}

struct ActiveScreenInfo: Equatable {
  let displayID: CGDirectDisplayID
  let name: String
  /// Global CG coordinates (top-left origin), same space the pointer bridge uses.
  let bounds: CGRect
  let pixelWidth: Int
  let pixelHeight: Int
  let screenCount: Int
}

/// Read-only: tracks which display holds the cursor. Never moves the cursor.
final class ActiveScreenMonitor {
  var onChange: ((ActiveScreenInfo?) -> Void)?
  private(set) var current: ActiveScreenInfo?
  private var monitors: [Any] = []
  private var screenObserver: NSObjectProtocol?
  private var fallbackTimer: Timer?

  func start() {
    let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in self?.refresh() }) {
      monitors.append(global)
    }
    if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
      self?.refresh()
      return event
    }) {
      monitors.append(local)
    }
    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in self?.refresh(force: true) }
    CGDisplayRegisterReconfigurationCallback(Self.reconfigured, Unmanaged.passUnretained(self).toOpaque())
    // Warps (pointer bridge, lid close) emit no mouse events; cheap poll catches them.
    let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.refresh() }
    RunLoop.main.add(timer, forMode: .common)
    fallbackTimer = timer
    refresh(force: true)
  }

  func stop() {
    monitors.forEach { NSEvent.removeMonitor($0) }
    monitors.removeAll()
    if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    CGDisplayRemoveReconfigurationCallback(Self.reconfigured, Unmanaged.passUnretained(self).toOpaque())
    fallbackTimer?.invalidate()
  }

  private static let reconfigured: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
    guard let userInfo, !flags.contains(.beginConfigurationFlag) else { return }
    let monitor = Unmanaged<ActiveScreenMonitor>.fromOpaque(userInfo).takeUnretainedValue()
    DispatchQueue.main.async { monitor.refresh(force: true) }
  }

  func refresh(force: Bool = false) {
    let next = Self.read()
    guard force || next != current else { return }
    current = next
    onChange?(next)
  }

  static func read() -> ActiveScreenInfo? {
    let cursor = CGEvent(source: nil)?.location ?? .zero
    var activeCount: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &activeCount)

    var id: CGDirectDisplayID = 0
    var matches: UInt32 = 0
    if CGGetDisplaysWithPoint(cursor, 1, &id, &matches) != .success || matches == 0 {
      // Cursor can sit on the exclusive max edge right after a display vanishes.
      id = CGMainDisplayID()
    }
    let bounds = CGDisplayBounds(id)
    guard bounds.width > 0, bounds.height > 0 else { return nil }

    let screen = NSScreen.screens.first {
      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
    }
    let mode = CGDisplayCopyDisplayMode(id)
    return ActiveScreenInfo(
      displayID: id,
      name: screen?.localizedName ?? "Display \(id)",
      bounds: bounds,
      pixelWidth: mode?.pixelWidth ?? Int(bounds.width),
      pixelHeight: mode?.pixelHeight ?? Int(bounds.height),
      screenCount: Int(activeCount)
    )
  }
}

private enum Palette {
  static let bg = NSColor(calibratedRed: 0.07, green: 0.07, blue: 0.08, alpha: 1)
  static let panel = NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
  static let cyan = NSColor(calibratedRed: 0.0, green: 0.90, blue: 1.0, alpha: 1)
  static let cream = NSColor(calibratedRed: 0.94, green: 0.93, blue: 0.90, alpha: 1)
  static let dim = NSColor(calibratedRed: 0.45, green: 0.45, blue: 0.48, alpha: 1)
  static let green = NSColor(calibratedRed: 0.20, green: 0.85, blue: 0.45, alpha: 1)
  static let red = NSColor(calibratedRed: 1.0, green: 0.30, blue: 0.18, alpha: 1)
  static let line = NSColor(calibratedRed: 1, green: 1, blue: 1, alpha: 0.08)
}

@main
enum DeckerMacMain {
  static func main() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate, BridgeEventLogging {
  private var window: NSWindow!
  private var testWindow: NSWindow?
  private var agentProcess: Process?
  private var expoProcess: Process?
  private var startedAgentByUs = false
  private var startedExpoByUs = false
  private var pollTimer: Timer?
  private let pointerBridge = PointerBridge()
  private let screenMonitor = ActiveScreenMonitor()

  private var macName = "Mac"
  private var localIP = "—"
  private var agentRunning = false
  private var expoRunning = false
  private var axTrusted = false

  private let brandLabel = NSTextField(labelWithString: "DECKER")
  private let statusDot = NSView()
  private let statusLabel = NSTextField(labelWithString: "STARTING…")
  private let nameLabel = NSTextField(labelWithString: "—")
  private let agentLine = NSTextField(labelWithString: "Agent · …")
  private let expoLine = NSTextField(labelWithString: "Expo · …")
  private let phoneLine = NSTextField(labelWithString: "Phone · …")
  private let axLine = NSTextField(labelWithString: "Accessibility · …")
  private let screenLine = NSTextField(labelWithString: "Screen · …")
  private let hintLabel = NSTextField(wrappingLabelWithString: "Starting agent + Expo so your iPhone can connect…")
  private let primaryButton = NSButton(title: "Start everything", target: nil, action: nil)
  private let restartButton = NSButton(title: "Restart", target: nil, action: nil)
  private let testTerminalButton = NSButton(title: "Test terminal", target: nil, action: nil)
  private let axButton = NSButton(title: "Grant Accessibility", target: nil, action: nil)

  private let testLogView = NSTextView()
  private let logMovesCheckbox = NSButton(checkboxWithTitle: "Log pointer moves", target: nil, action: nil)
  private let edgeModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
  private var dockWatchTimer: Timer?
  private var dockShown: Bool?

  private lazy var repoRoot: URL = {
    if let env = ProcessInfo.processInfo.environment["DECKER_ROOT"], !env.isEmpty {
      return URL(fileURLWithPath: env, isDirectory: true)
    }
    let candidates = [
      URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
      Bundle.main.bundleURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent(),
      Bundle.main.bundleURL.deletingLastPathComponent(),
    ]
    for start in candidates {
      var url = start
      for _ in 0..<8 {
        let agent = url.appendingPathComponent("agent/index.js")
        if FileManager.default.fileExists(atPath: agent.path) { return url }
        url.deleteLastPathComponent()
      }
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
  }()

  func applicationDidFinishLaunching(_ notification: Notification) {
    applyAppIcon()
    // Silent trust check only — never auto-open System Settings on launch.
    refreshAccessibilityStatus(prompt: false)
    pointerBridge.eventLog = self
    pointerBridge.start()
    buildWindow()
    buildTestTerminal()
    screenMonitor.onChange = { [weak self] info in self?.renderActiveScreen(info) }
    screenMonitor.start()
    startDockWatch()
    startEverything()
    refreshStatus()

    let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
      self?.refreshStatus()
      self?.refreshAccessibilityStatus(prompt: false)
    }
    RunLoop.main.add(timer, forMode: .common)
    pollTimer = timer

    NSApp.activate(ignoringOtherApps: true)
    showTestTerminal()
    bridgeDidEvent("—— Decker test terminal ready · keys/clicks/scrolls land here ——")
  }

  private func applyAppIcon() {
    let candidates = [
      Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
      Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
      repoRoot.appendingPathComponent("mac/assets/AppIcon.icns"),
      repoRoot.appendingPathComponent("mac/assets/icon-1024.png"),
    ]
    for url in candidates {
      guard let url, let image = NSImage(contentsOf: url) else { continue }
      NSApp.applicationIconImage = image
      return
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    true
  }

  func applicationWillTerminate(_ notification: Notification) {
    pollTimer?.invalidate()
    dockWatchTimer?.invalidate()
    screenMonitor.stop()
    pointerBridge.stop()
    stopEverything(killOrphans: true)
  }

  // MARK: - Window UI

  private func buildWindow() {
    let size = NSSize(width: 400, height: 650)
    window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .miniaturizable],
      backing: .buffered,
      defer: false
    )
    window.title = "Decker"
    window.isReleasedWhenClosed = false
    window.backgroundColor = Palette.bg
    window.titlebarAppearsTransparent = true
    window.center()

    let root = NSView(frame: NSRect(origin: .zero, size: size))
    root.wantsLayer = true
    root.layer?.backgroundColor = Palette.bg.cgColor

    let brand = NSMutableAttributedString(string: "DECKER")
    brand.addAttributes([
      .font: NSFont.systemFont(ofSize: 28, weight: .bold),
      .foregroundColor: Palette.cyan,
      .kern: 6,
    ], range: NSRange(location: 0, length: brand.length))
    brandLabel.attributedStringValue = brand
    brandLabel.alignment = .center

    statusDot.wantsLayer = true
    statusDot.layer?.cornerRadius = 6
    statusDot.layer?.backgroundColor = Palette.dim.cgColor

    statusLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    statusLabel.textColor = Palette.dim

    let statusRow = NSStackView(views: [statusDot, statusLabel])
    statusRow.orientation = .horizontal
    statusRow.alignment = .centerY
    statusRow.spacing = 10
    statusDot.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      statusDot.widthAnchor.constraint(equalToConstant: 12),
      statusDot.heightAnchor.constraint(equalToConstant: 12),
    ])

    configureMeta(nameLabel, size: 20, weight: .semibold, color: Palette.cream)
    nameLabel.alignment = .center
    configureMeta(agentLine, size: 13, weight: .medium, color: Palette.dim)
    agentLine.alignment = .center
    configureMeta(expoLine, size: 13, weight: .medium, color: Palette.dim)
    expoLine.alignment = .center
    configureMeta(phoneLine, size: 12, weight: .regular, color: Palette.cyan)
    phoneLine.alignment = .center
    configureMeta(axLine, size: 12, weight: .medium, color: Palette.dim)
    axLine.alignment = .center
    configureMeta(screenLine, size: 12, weight: .medium, color: Palette.cream)
    screenLine.alignment = .center

    hintLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
    hintLabel.textColor = Palette.dim
    hintLabel.alignment = .center
    hintLabel.maximumNumberOfLines = 4

    stylePrimaryButton(primaryButton)
    primaryButton.target = self
    primaryButton.action = #selector(toggleEverything)

    styleGhostButton(restartButton)
    restartButton.target = self
    restartButton.action = #selector(restartEverything)

    styleGhostButton(testTerminalButton)
    testTerminalButton.target = self
    testTerminalButton.action = #selector(showTestTerminal)

    styleGhostButton(axButton)
    axButton.target = self
    axButton.action = #selector(grantAccessibility)

    let card = NSView()
    card.wantsLayer = true
    card.layer?.backgroundColor = Palette.panel.cgColor
    card.layer?.cornerRadius = 18
    card.layer?.borderWidth = 1
    card.layer?.borderColor = Palette.line.cgColor

    let cardStack = NSStackView(views: [statusRow, nameLabel, agentLine, expoLine, phoneLine, axLine, screenLine])
    cardStack.orientation = .vertical
    cardStack.alignment = .centerX
    cardStack.spacing = 10
    cardStack.edgeInsets = NSEdgeInsets(top: 28, left: 20, bottom: 28, right: 20)
    cardStack.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(cardStack)

    let buttons = NSStackView(views: [primaryButton, restartButton, testTerminalButton, axButton])
    buttons.orientation = .vertical
    buttons.spacing = 10

    let outer = NSStackView(views: [brandLabel, card, hintLabel, buttons])
    outer.orientation = .vertical
    outer.alignment = .centerX
    outer.spacing = 20
    outer.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(outer)

    NSLayoutConstraint.activate([
      outer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
      outer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
      outer.topAnchor.constraint(equalTo: root.topAnchor, constant: 36),
      outer.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -28),

      card.widthAnchor.constraint(equalTo: outer.widthAnchor),
      cardStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
      cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
      cardStack.topAnchor.constraint(equalTo: card.topAnchor),
      cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),

      buttons.widthAnchor.constraint(equalTo: outer.widthAnchor),
      primaryButton.heightAnchor.constraint(equalToConstant: 44),
      restartButton.heightAnchor.constraint(equalToConstant: 40),
      testTerminalButton.heightAnchor.constraint(equalToConstant: 40),
      axButton.heightAnchor.constraint(equalToConstant: 40),
    ])

    window.contentView = root
    window.makeKeyAndOrderFront(nil)
  }

  private func buildTestTerminal() {
    let size = NSSize(width: 560, height: 420)
    let win = NSWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    win.title = "Decker · Test terminal"
    win.isReleasedWhenClosed = false
    win.backgroundColor = Palette.bg
    win.minSize = NSSize(width: 420, height: 280)

    let root = NSView(frame: NSRect(origin: .zero, size: size))
    root.wantsLayer = true
    root.layer?.backgroundColor = Palette.bg.cgColor

    let header = NSTextField(labelWithString: "KEYSTROKE / EVENT LOG")
    header.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .bold)
    header.textColor = Palette.cyan

    testLogView.isEditable = false
    testLogView.isRichText = false
    testLogView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    testLogView.textColor = Palette.cream
    testLogView.backgroundColor = Palette.panel
    testLogView.insertionPointColor = Palette.cyan
    testLogView.string = ""
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.borderType = .noBorder
    scroll.drawsBackground = false
    scroll.documentView = testLogView
    scroll.wantsLayer = true
    scroll.layer?.cornerRadius = 10
    scroll.layer?.borderWidth = 1
    scroll.layer?.borderColor = Palette.line.cgColor

    logMovesCheckbox.state = .off
    logMovesCheckbox.font = NSFont.systemFont(ofSize: 12, weight: .medium)
    logMovesCheckbox.contentTintColor = Palette.dim
    logMovesCheckbox.target = self
    logMovesCheckbox.action = #selector(toggleLogMoves)

    let clearBtn = NSButton(title: "Clear", target: self, action: #selector(clearTestLog))
    styleGhostButton(clearBtn)
    let spaceBtn = NSButton(title: "Space", target: self, action: #selector(selfTestSpace))
    styleGhostButton(spaceBtn)
    let leftBtn = NSButton(title: "←", target: self, action: #selector(selfTestLeft))
    styleGhostButton(leftBtn)
    let rightBtn = NSButton(title: "→", target: self, action: #selector(selfTestRight))
    styleGhostButton(rightBtn)
    let clickBtn = NSButton(title: "Click", target: self, action: #selector(selfTestClick))
    styleGhostButton(clickBtn)

    let probes = NSStackView(views: [spaceBtn, leftBtn, rightBtn, clickBtn, clearBtn])
    probes.orientation = .horizontal
    probes.spacing = 8
    probes.distribution = .fillEqually

    edgeModePopup.removeAllItems()
    for mode in PointerBridge.EdgeMode.allCases {
      edgeModePopup.addItem(withTitle: mode.label)
      edgeModePopup.lastItem?.tag = mode.rawValue
    }
    edgeModePopup.selectItem(withTag: pointerBridge.edgeMode.rawValue)
    edgeModePopup.target = self
    edgeModePopup.action = #selector(changeEdgeMode)
    let edgeLabel = NSTextField(labelWithString: "Phone edge mode")
    edgeLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
    edgeLabel.textColor = Palette.dim
    let edgeRow = NSStackView(views: [edgeLabel, edgeModePopup])
    edgeRow.orientation = .horizontal
    edgeRow.spacing = 8

    let stack = NSStackView(views: [header, scroll, logMovesCheckbox, edgeRow, probes])
    stack.orientation = .vertical
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(stack)

    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
      stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
      stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
      scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 240),
      spaceBtn.heightAnchor.constraint(equalToConstant: 34),
      leftBtn.heightAnchor.constraint(equalToConstant: 34),
      rightBtn.heightAnchor.constraint(equalToConstant: 34),
      clickBtn.heightAnchor.constraint(equalToConstant: 34),
      clearBtn.heightAnchor.constraint(equalToConstant: 34),
    ])

    win.contentView = root
    // Place to the right of the main Decker window.
    if let main = window {
      var frame = win.frame
      frame.origin.x = main.frame.maxX + 16
      frame.origin.y = main.frame.maxY - frame.height
      win.setFrame(frame, display: false)
    } else {
      win.center()
    }
    testWindow = win
  }

  private func configureMeta(_ field: NSTextField, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
    field.font = NSFont.systemFont(ofSize: size, weight: weight)
    field.textColor = color
    field.lineBreakMode = .byTruncatingMiddle
    field.maximumNumberOfLines = 2
  }

  private func stylePrimaryButton(_ button: NSButton) {
    button.bezelStyle = .rounded
    button.isBordered = false
    button.wantsLayer = true
    button.layer?.cornerRadius = 12
    button.layer?.backgroundColor = Palette.cyan.cgColor
    button.contentTintColor = .black
    button.font = NSFont.systemFont(ofSize: 15, weight: .bold)
    button.focusRingType = .none
  }

  private func styleGhostButton(_ button: NSButton) {
    button.bezelStyle = .rounded
    button.isBordered = false
    button.wantsLayer = true
    button.layer?.cornerRadius = 12
    button.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.06).cgColor
    button.layer?.borderWidth = 1
    button.layer?.borderColor = Palette.line.cgColor
    button.contentTintColor = Palette.cream
    button.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
    button.focusRingType = .none
  }

  private func renderActiveScreen(_ info: ActiveScreenInfo?) {
    guard let info else {
      screenLine.stringValue = "Screen · none"
      screenLine.textColor = Palette.dim
      return
    }
    let b = info.bounds
    let size = "\(Int(b.width))×\(Int(b.height))"
    let pixels = "\(info.pixelWidth)×\(info.pixelHeight) px"
    let of = info.screenCount > 1 ? " · 1 of \(info.screenCount)" : ""
    screenLine.stringValue = "Screen · \(info.name) · \(size) (\(pixels))\(of)"
    screenLine.textColor = Palette.cream
    bridgeDidEvent("SCREEN  \(info.name)  \(size) at (\(Int(b.minX)),\(Int(b.minY)))  \(pixels)  displays=\(info.screenCount)")
  }

  private func renderUI() {
    let ready = agentRunning && expoRunning
    if ready {
      statusDot.layer?.backgroundColor = Palette.green.cgColor
      statusLabel.stringValue = "READY FOR IPHONE"
      statusLabel.textColor = Palette.green
      primaryButton.title = "Stop everything"
      primaryButton.layer?.backgroundColor = Palette.red.withAlphaComponent(0.85).cgColor
      primaryButton.contentTintColor = .white
      hintLabel.stringValue = "Open Expo Go on iPhone → scan QR from Metro, or reopen recent project. Decker agent is discoverable on Wi‑Fi."
    } else if agentRunning || expoRunning {
      statusDot.layer?.backgroundColor = Palette.cyan.cgColor
      statusLabel.stringValue = "STARTING…"
      statusLabel.textColor = Palette.cyan
      primaryButton.title = "Stop everything"
      primaryButton.layer?.backgroundColor = Palette.red.withAlphaComponent(0.85).cgColor
      primaryButton.contentTintColor = .white
      hintLabel.stringValue = "Waiting for agent and Expo Metro…"
    } else {
      statusDot.layer?.backgroundColor = Palette.dim.cgColor
      statusLabel.stringValue = "OFFLINE"
      statusLabel.textColor = Palette.dim
      primaryButton.title = "Start everything"
      primaryButton.layer?.backgroundColor = Palette.cyan.cgColor
      primaryButton.contentTintColor = .black
      hintLabel.stringValue = "Starts the Mac agent (Bonjour :\(agentPort)) and Expo Metro (:\(expoPort)) together."
    }

    nameLabel.stringValue = macName
    agentLine.stringValue = agentRunning
      ? "Agent · on · \(localIP):\(agentPort)"
      : "Agent · off"
    agentLine.textColor = agentRunning ? Palette.cream : Palette.dim

    expoLine.stringValue = expoRunning ? "Expo · on · :\(expoPort)" : "Expo · off"
    expoLine.textColor = expoRunning ? Palette.cream : Palette.dim

    if expoRunning, localIP != "—" {
      phoneLine.stringValue = "exp://\(localIP):\(expoPort)"
      phoneLine.textColor = Palette.cyan
    } else {
      phoneLine.stringValue = "Phone link · waiting"
      phoneLine.textColor = Palette.dim
    }

    if axTrusted {
      axLine.stringValue = "Accessibility · API trusted"
      axLine.textColor = Palette.green
      axButton.isHidden = true
    } else {
      // Ad-hoc signature often keeps this false even when Settings shows Decker on.
      axLine.stringValue = "Accessibility · toggle Decker in Settings if keys fail"
      axLine.textColor = Palette.cyan
      axButton.isHidden = false
    }
  }

  // MARK: - Test terminal + Accessibility

  func bridgeDidEvent(_ line: String) {
    let text = testLogView.string
    let next = text.isEmpty ? line : text + "\n" + line
    // Keep the last ~2000 lines so the view stays snappy.
    let trimmed: String
    let parts = next.split(separator: "\n", omittingEmptySubsequences: false)
    if parts.count > 2000 {
      trimmed = parts.suffix(2000).joined(separator: "\n")
    } else {
      trimmed = next
    }
    testLogView.string = trimmed
    testLogView.scrollToEndOfDocument(nil)
  }

  @objc private func changeEdgeMode() {
    guard let mode = PointerBridge.EdgeMode(rawValue: edgeModePopup.selectedTag()) else { return }
    pointerBridge.edgeMode = mode
    pointerBridge.log("EDGE MODE → \(mode.label)")
  }

  /// Read-only: logs when the Dock bar window (layer 20) goes on or off screen.
  private func startDockWatch() {
    let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
      guard let self else { return }
      let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
      let shown = windows.contains {
        ($0[kCGWindowOwnerName as String] as? String) == "Dock"
          && ($0[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.dockWindow))
          && (($0[kCGWindowIsOnscreen as String] as? Bool) ?? false)
      }
      guard shown != self.dockShown else { return }
      let first = self.dockShown == nil
      self.dockShown = shown
      if !first {
        let cursor = CGEvent(source: nil)?.location ?? .zero
        self.pointerBridge.log("DOCK  \(shown ? "SHOWN" : "hidden")  cursor (\(Int(cursor.x)), \(Int(cursor.y)))")
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    dockWatchTimer = timer
  }

  @objc private func showTestTerminal() {
    guard let testWindow else { return }
    testWindow.makeKeyAndOrderFront(nil)
  }

  @objc private func clearTestLog() {
    testLogView.string = ""
    bridgeDidEvent("—— log cleared ——")
  }

  @objc private func toggleLogMoves() {
    pointerBridge.logMoves = logMovesCheckbox.state == .on
    bridgeDidEvent(pointerBridge.logMoves ? "—— pointer moves ON ——" : "—— pointer moves OFF ——")
  }

  @objc private func selfTestSpace() { pointerBridge.selfTestKey(49) }
  @objc private func selfTestLeft() { pointerBridge.selfTestKey(123) }
  @objc private func selfTestRight() { pointerBridge.selfTestKey(124) }
  @objc private func selfTestClick() { pointerBridge.selfTestClick(right: false) }

  @objc private func grantAccessibility() {
    // Reset stale TCC row for this bundle id, then re-prompt and open Settings.
    // Ad-hoc re-signs leave a dead TCC entry: Settings shows On, API stays false.
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
    task.arguments = ["reset", "Accessibility", "com.decker.mac"]
    try? task.run()
    task.waitUntilExit()

    refreshAccessibilityStatus(prompt: true)
    openAccessibilitySettings()
    bridgeDidEvent("—— reset Accessibility for com.decker.mac · enable Decker, quit Decker fully, reopen ——")
    presentAlert(
      title: "Accessibility",
      message: "1) Enable Decker in the list\n2) Quit Decker completely (Cmd+Q)\n3) Open it again from ./mac/run.sh\n\nIf the row was already On, turn it Off then On after this reset."
    )
  }

  private func refreshAccessibilityStatus(prompt: Bool) {
    if prompt {
      let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
      axTrusted = AXIsProcessTrustedWithOptions(opts)
    } else {
      axTrusted = AXIsProcessTrusted()
    }
    renderUI()
  }

  private func openAccessibilitySettings() {
    let candidates = [
      "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
      "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
    ]
    for raw in candidates {
      if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
    }
  }

  // MARK: - Actions

  @objc private func toggleEverything() {
    if agentRunning || expoRunning {
      stopEverything(killOrphans: true)
      refreshStatus()
    } else {
      startEverything()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
        self?.refreshStatus()
      }
    }
  }

  @objc private func restartEverything() {
    stopEverything(killOrphans: true)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
      self?.startEverything()
      self?.refreshStatus()
    }
  }

  private func startEverything() {
    ensureAgentRunning()
    ensureExpoRunning()
  }

  private func stopEverything(killOrphans: Bool) {
    if startedAgentByUs || killOrphans {
      stopAgent()
      freePort(agentPort)
      startedAgentByUs = false
    }
    if startedExpoByUs || killOrphans {
      stopExpo()
      freePort(expoPort)
      startedExpoByUs = false
    }
  }

  // MARK: - Agent

  private func ensureAgentRunning() {
    if probeAgent() != nil {
      agentRunning = true
      return
    }
    startAgentProcess()
  }

  private func startAgentProcess() {
    let agentJS = repoRoot.appendingPathComponent("agent/index.js")
    guard FileManager.default.fileExists(atPath: agentJS.path) else {
      presentAlert(title: "Agent not found", message: "Expected \(agentJS.path)")
      return
    }
    guard let node = resolveBin("node") else {
      presentAlert(title: "Node.js not found", message: "Install Node.js, then try again.")
      return
    }

    ensureNpmInstall(in: repoRoot.appendingPathComponent("agent"))

    let process = Process()
    process.executableURL = URL(fileURLWithPath: node)
    process.arguments = [agentJS.path]
    process.currentDirectoryURL = repoRoot.appendingPathComponent("agent")
    process.environment = processEnvironment()
    attachLogs(process, out: "decker-mac-agent.log", err: "decker-mac-agent.err.log")

    do {
      try process.run()
      agentProcess = process
      startedAgentByUs = true
    } catch {
      presentAlert(title: "Failed to start agent", message: error.localizedDescription)
    }
  }

  private func stopAgent() {
    if let process = agentProcess, process.isRunning {
      process.terminate()
      process.waitUntilExit()
    }
    agentProcess = nil
  }

  // MARK: - Expo

  private func ensureExpoRunning() {
    if probeExpo() {
      expoRunning = true
      return
    }
    startExpoProcess()
  }

  private func startExpoProcess() {
    let mobileDir = repoRoot.appendingPathComponent("mobile")
    guard FileManager.default.fileExists(atPath: mobileDir.appendingPathComponent("package.json").path) else {
      presentAlert(title: "Mobile app not found", message: "Expected \(mobileDir.path)")
      return
    }
    guard let npx = resolveBin("npx") else {
      presentAlert(title: "npx not found", message: "Install Node.js (includes npx).")
      return
    }

    ensureNpmInstall(in: mobileDir)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: npx)
    process.arguments = ["expo", "start", "--lan"]
    process.currentDirectoryURL = mobileDir
    process.environment = processEnvironment()
    attachLogs(process, out: "decker-mac-expo.log", err: "decker-mac-expo.err.log")

    do {
      try process.run()
      expoProcess = process
      startedExpoByUs = true
    } catch {
      presentAlert(title: "Failed to start Expo", message: error.localizedDescription)
    }
  }

  private func stopExpo() {
    if let process = expoProcess, process.isRunning {
      process.terminate()
      process.waitUntilExit()
    }
    expoProcess = nil
  }

  // MARK: - Shared helpers

  private func processEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    let extras = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    if let path = env["PATH"], !path.isEmpty {
      env["PATH"] = extras + ":" + path
    } else {
      env["PATH"] = extras
    }
    env["CI"] = "1"
    env["EXPO_NO_TELEMETRY"] = "1"
    env["DECKER_ROOT"] = repoRoot.path
    return env
  }

  private func ensureNpmInstall(in dir: URL) {
    let modules = dir.appendingPathComponent("node_modules")
    guard !FileManager.default.fileExists(atPath: modules.path) else { return }
    guard let npm = resolveBin("npm") else { return }
    let npmProc = Process()
    npmProc.executableURL = URL(fileURLWithPath: npm)
    npmProc.arguments = ["install"]
    npmProc.currentDirectoryURL = dir
    npmProc.environment = processEnvironment()
    try? npmProc.run()
    npmProc.waitUntilExit()
  }

  private func attachLogs(_ process: Process, out: String, err: String) {
    let logDir = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    let outLog = logDir.appendingPathComponent(out)
    let errLog = logDir.appendingPathComponent(err)
    FileManager.default.createFile(atPath: outLog.path, contents: nil)
    FileManager.default.createFile(atPath: errLog.path, contents: nil)
    process.standardOutput = try? FileHandle(forWritingTo: outLog)
    process.standardError = try? FileHandle(forWritingTo: errLog)
  }

  private func freePort(_ port: Int) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/bash")
    task.arguments = ["-lc", "lsof -ti :\(port) | xargs kill -9 2>/dev/null || true"]
    try? task.run()
    task.waitUntilExit()
  }

  private func resolveBin(_ name: String) -> String? {
    let candidates = [
      "/opt/homebrew/bin/\(name)",
      "/usr/local/bin/\(name)",
    ]
    for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
      return path
    }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/which")
    task.arguments = [name]
    let pipe = Pipe()
    task.standardOutput = pipe
    try? task.run()
    task.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let path, !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) {
      return path
    }
    return nil
  }

  // MARK: - Status probes

  private struct Health: Decodable {
    let status: String
    let name: String?
  }

  private func probeAgent() -> Health? {
    var request = URLRequest(url: agentHealthURL, timeoutInterval: 0.5)
    request.httpMethod = "GET"
    let sem = DispatchSemaphore(value: 0)
    var result: Health?
    URLSession.shared.dataTask(with: request) { data, response, _ in
      defer { sem.signal() }
      guard
        let data,
        let http = response as? HTTPURLResponse,
        http.statusCode == 200
      else { return }
      result = try? JSONDecoder().decode(Health.self, from: data)
    }.resume()
    _ = sem.wait(timeout: .now() + 0.7)
    return result
  }

  private func probeExpo() -> Bool {
    var request = URLRequest(url: expoProbeURL, timeoutInterval: 0.5)
    request.httpMethod = "GET"
    let sem = DispatchSemaphore(value: 0)
    var ok = false
    URLSession.shared.dataTask(with: request) { _, response, _ in
      defer { sem.signal() }
      if let http = response as? HTTPURLResponse, (200..<500).contains(http.statusCode) {
        ok = true
      }
    }.resume()
    _ = sem.wait(timeout: .now() + 0.7)
    return ok
  }

  private func refreshStatus() {
    if let health = probeAgent(), health.status == "ok" {
      agentRunning = true
      if let name = health.name, !name.isEmpty { macName = name }
      localIP = primaryIPv4() ?? "127.0.0.1"
    } else {
      agentRunning = false
      if let process = agentProcess, !process.isRunning {
        agentProcess = nil
        startedAgentByUs = false
      }
    }

    expoRunning = probeExpo()
    if !expoRunning, let process = expoProcess, !process.isRunning {
      expoProcess = nil
      startedExpoByUs = false
    }

    renderUI()
  }

  private func primaryIPv4() -> String? {
    var address: String?
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
    defer { freeifaddrs(ifaddr) }

    var ptr: UnsafeMutablePointer<ifaddrs>? = first
    while let current = ptr {
      defer { ptr = current.pointee.ifa_next }
      guard let iface = current.pointee.ifa_addr else { continue }
      guard iface.pointee.sa_family == UInt8(AF_INET) else { continue }
      let name = String(cString: current.pointee.ifa_name)
      guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
      var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      let ok = getnameinfo(
        iface,
        socklen_t(iface.pointee.sa_len),
        &hostname,
        socklen_t(hostname.count),
        nil,
        0,
        NI_NUMERICHOST
      )
      if ok == 0 {
        let ip = String(cString: hostname)
        if !ip.hasPrefix("127.") {
          address = ip
          break
        }
      }
    }
    return address
  }

  private func presentAlert(title: String, message: String) {
    DispatchQueue.main.async {
      let alert = NSAlert()
      alert.messageText = title
      alert.informativeText = message
      alert.alertStyle = .warning
      alert.runModal()
    }
  }
}
