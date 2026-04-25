#!/usr/bin/env swift
import AppKit
import CoreGraphics

private var appExitCode: Int32 = 1

private enum ResizeHandle {
  case left
  case right
  case top
  case bottom
  case topLeft
  case topRight
  case bottomLeft
  case bottomRight
}

private enum DragMode {
  case none
  case creating(start: CGPoint)
  case moving(start: CGPoint, original: CGRect)
  case resizing(handle: ResizeHandle, start: CGPoint, original: CGRect)
}

private final class RegionSelectionView: NSView {
  var onConfirm: ((CGRect) -> Void)?
  var onCancel: (() -> Void)?

  private var tracking: NSTrackingArea?
  private var dragMode: DragMode = .none
  private var selection: CGRect? {
    didSet { needsDisplay = true }
  }

  private let minSelectionSize: CGFloat = 16
  private let edgeHitWidth: CGFloat = 7
  private let handleSize: CGFloat = 8
  private let confirmSize: CGFloat = 28

  override var acceptsFirstResponder: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    window?.acceptsMouseMovedEvents = true
    window?.makeFirstResponder(self)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking {
      removeTrackingArea(tracking)
    }
    let options: NSTrackingArea.Options = [.activeAlways, .mouseMoved, .inVisibleRect]
    tracking = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
    if let tracking {
      addTrackingArea(tracking)
    }
  }

  override func keyDown(with event: NSEvent) {
    if !handleKeyCode(event.keyCode) {
      super.keyDown(with: event)
    }
  }

  @discardableResult
  func handleKeyCode(_ keyCode: UInt16) -> Bool {
    switch keyCode {
    case 53:
      onCancel?()
      return true
    case 36, 76:
      confirmSelectionIfPossible()
      return true
    default:
      return false
    }
  }

  override func mouseMoved(with event: NSEvent) {
    updateCursor(for: convert(event.locationInWindow, from: nil))
  }

  override func mouseDown(with event: NSEvent) {
    let point = clampedPoint(convert(event.locationInWindow, from: nil))

    if let confirmRect = confirmButtonRect(), confirmRect.contains(point), selection != nil {
      confirmSelectionIfPossible()
      return
    }

    if let rect = selection {
      if let handle = hitResizeHandle(at: point, in: rect) {
        dragMode = .resizing(handle: handle, start: point, original: rect)
        return
      }
      if rect.contains(point) {
        dragMode = .moving(start: point, original: rect)
        return
      }
    }

    selection = CGRect(origin: point, size: .zero)
    dragMode = .creating(start: point)
  }

  override func mouseDragged(with event: NSEvent) {
    let point = clampedPoint(convert(event.locationInWindow, from: nil))

    switch dragMode {
    case .none:
      break
    case let .creating(start):
      selection = clampedRect(normalizedRect(from: start, to: point))
    case let .moving(start, original):
      let dx = point.x - start.x
      let dy = point.y - start.y
      var next = original.offsetBy(dx: dx, dy: dy)
      if next.minX < bounds.minX { next.origin.x = bounds.minX }
      if next.minY < bounds.minY { next.origin.y = bounds.minY }
      if next.maxX > bounds.maxX { next.origin.x = bounds.maxX - next.width }
      if next.maxY > bounds.maxY { next.origin.y = bounds.maxY - next.height }
      selection = clampedRect(next)
    case let .resizing(handle, start, original):
      let dx = point.x - start.x
      let dy = point.y - start.y
      selection = resizedRect(original: original, handle: handle, dx: dx, dy: dy)
    }

    updateCursor(for: point)
  }

  override func mouseUp(with event: NSEvent) {
    dragMode = .none
    if let rect = selection, (rect.width < minSelectionSize || rect.height < minSelectionSize) {
      selection = nil
    }
    let point = clampedPoint(convert(event.locationInWindow, from: nil))
    updateCursor(for: point)
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)

    NSColor(calibratedWhite: 0, alpha: 0.38).setFill()
    bounds.fill()

    if let rect = selection {
      NSGraphicsContext.current?.saveGraphicsState()
      NSGraphicsContext.current?.compositingOperation = .clear
      NSBezierPath(rect: rect).fill()
      NSGraphicsContext.current?.restoreGraphicsState()

      let borderRect = rect.insetBy(dx: 0.5, dy: 0.5)
      let border = NSBezierPath(rect: borderRect)
      border.lineWidth = 2
      NSColor.white.setStroke()
      border.stroke()

      drawHandles(for: rect)
      drawHintText(for: rect)

      if let confirmRect = confirmButtonRect() {
        drawConfirmButton(rect: confirmRect)
      }
    } else {
      drawGlobalHint()
    }
  }

  private func confirmSelectionIfPossible() {
    guard let rect = selection else { return }
    guard rect.width >= minSelectionSize, rect.height >= minSelectionSize else { return }
    onConfirm?(rect)
  }

  private func clampedPoint(_ point: CGPoint) -> CGPoint {
    CGPoint(
      x: min(max(point.x, bounds.minX), bounds.maxX),
      y: min(max(point.y, bounds.minY), bounds.maxY)
    )
  }

  private func normalizedRect(from a: CGPoint, to b: CGPoint) -> CGRect {
    CGRect(
      x: min(a.x, b.x),
      y: min(a.y, b.y),
      width: abs(a.x - b.x),
      height: abs(a.y - b.y)
    )
  }

  private func clampedRect(_ rect: CGRect) -> CGRect {
    var r = rect
    if r.minX < bounds.minX {
      r.size.width -= (bounds.minX - r.minX)
      r.origin.x = bounds.minX
    }
    if r.minY < bounds.minY {
      r.size.height -= (bounds.minY - r.minY)
      r.origin.y = bounds.minY
    }
    if r.maxX > bounds.maxX {
      r.size.width = bounds.maxX - r.minX
    }
    if r.maxY > bounds.maxY {
      r.size.height = bounds.maxY - r.minY
    }
    r.size.width = max(0, r.size.width)
    r.size.height = max(0, r.size.height)
    return r
  }

  private func resizedRect(original: CGRect, handle: ResizeHandle, dx: CGFloat, dy: CGFloat) -> CGRect {
    var left = original.minX
    var right = original.maxX
    var bottom = original.minY
    var top = original.maxY

    switch handle {
    case .left:
      left = min(max(bounds.minX, original.minX + dx), original.maxX - minSelectionSize)
    case .right:
      right = max(min(bounds.maxX, original.maxX + dx), original.minX + minSelectionSize)
    case .top:
      top = max(min(bounds.maxY, original.maxY + dy), original.minY + minSelectionSize)
    case .bottom:
      bottom = min(max(bounds.minY, original.minY + dy), original.maxY - minSelectionSize)
    case .topLeft:
      left = min(max(bounds.minX, original.minX + dx), original.maxX - minSelectionSize)
      top = max(min(bounds.maxY, original.maxY + dy), original.minY + minSelectionSize)
    case .topRight:
      right = max(min(bounds.maxX, original.maxX + dx), original.minX + minSelectionSize)
      top = max(min(bounds.maxY, original.maxY + dy), original.minY + minSelectionSize)
    case .bottomLeft:
      left = min(max(bounds.minX, original.minX + dx), original.maxX - minSelectionSize)
      bottom = min(max(bounds.minY, original.minY + dy), original.maxY - minSelectionSize)
    case .bottomRight:
      right = max(min(bounds.maxX, original.maxX + dx), original.minX + minSelectionSize)
      bottom = min(max(bounds.minY, original.minY + dy), original.maxY - minSelectionSize)
    }

    return CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
  }

  private func hitResizeHandle(at point: CGPoint, in rect: CGRect) -> ResizeHandle? {
    let left = abs(point.x - rect.minX) <= edgeHitWidth
    let right = abs(point.x - rect.maxX) <= edgeHitWidth
    let top = abs(point.y - rect.maxY) <= edgeHitWidth
    let bottom = abs(point.y - rect.minY) <= edgeHitWidth

    let yInside = point.y >= rect.minY - edgeHitWidth && point.y <= rect.maxY + edgeHitWidth
    let xInside = point.x >= rect.minX - edgeHitWidth && point.x <= rect.maxX + edgeHitWidth

    if left && top { return .topLeft }
    if right && top { return .topRight }
    if left && bottom { return .bottomLeft }
    if right && bottom { return .bottomRight }
    if left && yInside { return .left }
    if right && yInside { return .right }
    if top && xInside { return .top }
    if bottom && xInside { return .bottom }
    return nil
  }

  private func handleRects(for rect: CGRect) -> [CGRect] {
    let half = handleSize / 2
    return [
      CGRect(x: rect.minX - half, y: rect.minY - half, width: handleSize, height: handleSize),
      CGRect(x: rect.midX - half, y: rect.minY - half, width: handleSize, height: handleSize),
      CGRect(x: rect.maxX - half, y: rect.minY - half, width: handleSize, height: handleSize),
      CGRect(x: rect.minX - half, y: rect.midY - half, width: handleSize, height: handleSize),
      CGRect(x: rect.maxX - half, y: rect.midY - half, width: handleSize, height: handleSize),
      CGRect(x: rect.minX - half, y: rect.maxY - half, width: handleSize, height: handleSize),
      CGRect(x: rect.midX - half, y: rect.maxY - half, width: handleSize, height: handleSize),
      CGRect(x: rect.maxX - half, y: rect.maxY - half, width: handleSize, height: handleSize)
    ]
  }

  private func drawHandles(for rect: CGRect) {
    NSColor.white.setFill()
    for handleRect in handleRects(for: rect) {
      NSBezierPath(rect: handleRect).fill()
    }
  }

  private func drawGlobalHint() {
    let text = "拖拽选择录制区域  •  ESC 取消"
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 16, weight: .medium),
      .foregroundColor: NSColor.white.withAlphaComponent(0.92)
    ]
    let size = text.size(withAttributes: attrs)
    let rect = CGRect(
      x: bounds.midX - size.width / 2,
      y: bounds.midY - size.height / 2,
      width: size.width,
      height: size.height
    )
    text.draw(in: rect, withAttributes: attrs)
  }

  private func drawHintText(for rect: CGRect) {
    let text = "可拖动边框调整，点击右下角✓确认（Enter确认 / ESC取消）"
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 12, weight: .regular),
      .foregroundColor: NSColor.white.withAlphaComponent(0.95)
    ]
    let size = text.size(withAttributes: attrs)
    var x = rect.minX
    var y = rect.maxY + 10
    if y + size.height > bounds.maxY - 8 {
      y = rect.minY - size.height - 10
    }
    x = min(max(bounds.minX + 8, x), bounds.maxX - size.width - 8)
    text.draw(in: CGRect(x: x, y: y, width: size.width, height: size.height), withAttributes: attrs)
  }

  private func confirmButtonRect() -> CGRect? {
    guard let rect = selection else { return nil }

    var x = rect.maxX + 10
    var y = rect.minY - confirmSize - 10

    if x + confirmSize > bounds.maxX - 6 {
      x = rect.maxX - confirmSize
    }
    if y < bounds.minY + 6 {
      y = rect.minY + 8
    }
    if y + confirmSize > bounds.maxY - 6 {
      y = bounds.maxY - confirmSize - 6
    }

    x = min(max(bounds.minX + 6, x), bounds.maxX - confirmSize - 6)
    y = min(max(bounds.minY + 6, y), bounds.maxY - confirmSize - 6)

    return CGRect(x: x, y: y, width: confirmSize, height: confirmSize)
  }

  private func drawConfirmButton(rect: CGRect) {
    let buttonPath = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
    NSColor(calibratedRed: 0.16, green: 0.72, blue: 0.32, alpha: 0.96).setFill()
    buttonPath.fill()

    NSColor.white.setStroke()
    buttonPath.lineWidth = 1.2
    buttonPath.stroke()

    let check = NSBezierPath()
    check.lineCapStyle = .round
    check.lineJoinStyle = .round
    check.lineWidth = 2.6
    check.move(to: CGPoint(x: rect.minX + rect.width * 0.23, y: rect.minY + rect.height * 0.50))
    check.line(to: CGPoint(x: rect.minX + rect.width * 0.44, y: rect.minY + rect.height * 0.30))
    check.line(to: CGPoint(x: rect.minX + rect.width * 0.77, y: rect.minY + rect.height * 0.72))
    check.stroke()
  }

  private func updateCursor(for point: CGPoint) {
    if let confirmRect = confirmButtonRect(), confirmRect.contains(point) {
      NSCursor.pointingHand.set()
      return
    }

    if let rect = selection {
      if let handle = hitResizeHandle(at: point, in: rect) {
        switch handle {
        case .left, .right:
          NSCursor.resizeLeftRight.set()
        case .top, .bottom:
          NSCursor.resizeUpDown.set()
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
          NSCursor.crosshair.set()
        }
        return
      }
      if rect.contains(point) {
        NSCursor.openHand.set()
        return
      }
    }

    NSCursor.crosshair.set()
  }
}

private struct ScreenContext {
  let screen: NSScreen
  let displayIndex: Int
}

private final class OverlayWindow: NSWindow {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
}

private final class SelectorController: NSObject, NSApplicationDelegate {
  private let contexts: [ScreenContext]
  private let mainScreenTopY: CGFloat
  private var windows: [NSWindow] = []
  private var keyMonitor: Any?

  init(contexts: [ScreenContext], mainScreenTopY: CGFloat) {
    self.contexts = contexts
    self.mainScreenTopY = mainScreenTopY
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    for context in contexts {
      let contentRect = CGRect(origin: .zero, size: context.screen.frame.size)
      let window = OverlayWindow(
        contentRect: contentRect,
        styleMask: [.borderless],
        backing: .buffered,
        defer: false,
        screen: context.screen
      )
      window.setFrame(context.screen.frame, display: false)
      window.isOpaque = false
      window.backgroundColor = .clear
      window.hasShadow = false
      window.level = .screenSaver
      window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

      let view = RegionSelectionView(frame: CGRect(origin: .zero, size: context.screen.frame.size))
      view.wantsLayer = true

      view.onConfirm = { [weak view] rect in
        guard let view else { return }
        let globalX = Int((context.screen.frame.minX + rect.minX).rounded())
        let globalBottomY = context.screen.frame.minY + rect.minY
        // screencapture -R uses top-left origin relative to main display.
        let globalY = Int((self.mainScreenTopY - (globalBottomY + rect.height)).rounded())
        let localX = max(0, Int(rect.minX.rounded()))
        let localY = max(0, Int((view.bounds.height - rect.maxY).rounded()))
        let width = Int(rect.width.rounded())
        let height = Int(rect.height.rounded())
        let screenW = max(1, Int(view.bounds.width.rounded()))
        let screenH = max(1, Int(view.bounds.height.rounded()))

        guard width >= 2, height >= 2 else {
          appExitCode = 2
          NSApp.terminate(nil)
          return
        }

        print("\(context.displayIndex) \(globalX) \(globalY) \(width) \(height) \(localX) \(localY) \(screenW) \(screenH)")
        fflush(stdout)
        appExitCode = 0
        NSApp.terminate(nil)
      }

      view.onCancel = {
        appExitCode = 2
        NSApp.terminate(nil)
      }

      window.contentView = view
      windows.append(window)
    }

    NSApp.activate(ignoringOtherApps: true)
    orderWindows()
    installKeyMonitor()
  }

  func applicationWillTerminate(_ notification: Notification) {
    if let keyMonitor {
      NSEvent.removeMonitor(keyMonitor)
      self.keyMonitor = nil
    }
  }

  deinit {
    if let keyMonitor {
      NSEvent.removeMonitor(keyMonitor)
    }
  }

  private func orderWindows() {
    let mouse = NSEvent.mouseLocation
    var mouseWindow: NSWindow?

    for window in windows {
      if window.frame.insetBy(dx: -1, dy: -1).contains(mouse) {
        mouseWindow = window
      }
      window.orderFront(nil)
    }

    if let mouseWindow {
      mouseWindow.makeKeyAndOrderFront(nil)
      mouseWindow.makeFirstResponder(mouseWindow.contentView)
    } else if let first = windows.first {
      first.makeKeyAndOrderFront(nil)
      first.makeFirstResponder(first.contentView)
    }
  }

  private func activeSelectionView() -> RegionSelectionView? {
    if let keyWindow = NSApp.keyWindow, let view = keyWindow.contentView as? RegionSelectionView {
      return view
    }
    if let firstResponder = NSApp.keyWindow?.firstResponder as? RegionSelectionView {
      return firstResponder
    }
    for window in windows where window.isKeyWindow || window.isMainWindow {
      if let view = window.contentView as? RegionSelectionView {
        return view
      }
    }
    return windows.compactMap { $0.contentView as? RegionSelectionView }.first
  }

  private func installKeyMonitor() {
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
      guard let self else { return event }
      if let view = self.activeSelectionView(), view.handleKeyCode(event.keyCode) {
        return nil
      }
      if event.keyCode == 53 {
        appExitCode = 2
        NSApp.terminate(nil)
        return nil
      }
      return event
    }
  }
}

private func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
  guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
    return nil
  }
  return CGDirectDisplayID(number.uint32Value)
}

private func screenContexts() -> [ScreenContext] {
  var screens = NSScreen.screens
  if screens.isEmpty {
    return []
  }

  let mainID = CGMainDisplayID()
  if let mainPos = screens.firstIndex(where: { displayID(for: $0) == mainID }), mainPos != 0 {
    let mainScreen = screens.remove(at: mainPos)
    screens.insert(mainScreen, at: 0)
  }

  return screens.enumerated().map { idx, screen in
    ScreenContext(screen: screen, displayIndex: idx + 1)
  }
}

private func mainScreenTopY(for contexts: [ScreenContext]) -> CGFloat {
  guard !contexts.isEmpty else { return 0 }
  let mainID = CGMainDisplayID()
  for context in contexts {
    if displayID(for: context.screen) == mainID {
      return context.screen.frame.maxY
    }
  }
  return contexts[0].screen.frame.maxY
}

private let contexts = screenContexts()
guard !contexts.isEmpty else {
  fputs("无法获取可用屏幕\n", stderr)
  exit(1)
}

// Screen recording permission is required for actual capture.
if !CGPreflightScreenCaptureAccess() {
  fputs("screen_capture_permission_denied\n", stderr)
  exit(3)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

private let controller = SelectorController(
  contexts: contexts,
  mainScreenTopY: mainScreenTopY(for: contexts)
)
app.delegate = controller
app.run()
exit(appExitCode)
