import CoreGraphics
import Foundation
import LinkaProtocol

/// Turns wire input (absolute MOUSE/SCROLL/KEY/TEXT) into CGEvents on the
/// *target* display: the main display in ControlView, the virtual display
/// in Extend (keyboard/text only reach whichever display has focus).
public final class InputInjector {
    public var targetDisplayID: CGDirectDisplayID
    private let source = CGEventSource(stateID: .hidSystemState)
    private var held: CGMouseButton?
    private var touchID: UInt8?
    private var predicted: CGPoint?
    private var lastMotion = 0.0
    private var lastClick: (button: CGMouseButton, time: TimeInterval, point: CGPoint, count: Int)?

    public init(targetDisplayID: CGDirectDisplayID = CGMainDisplayID()) {
        self.targetDisplayID = targetDisplayID
    }

    private var bounds: CGRect { CGDisplayBounds(targetDisplayID) }

    func point(nx: UInt16, ny: UInt16) -> CGPoint {
        let b = bounds
        return CGPoint(x: b.minX + CGFloat(nx) / 65535 * max(0, b.width - 1),
                       y: b.minY + CGFloat(ny) / 65535 * max(0, b.height - 1))
    }

    private func post(_ event: CGEvent?) { event?.post(tap: .cghidEventTap) }

    private func mouseEvent(_ type: CGEventType, _ button: CGMouseButton, _ p: CGPoint) -> CGEvent? {
        CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
    }

    public func move(to p: CGPoint) { post(mouseEvent(.mouseMoved, .left, p)) }

    private func clickCount(_ button: CGMouseButton, _ p: CGPoint) -> Int {
        let now = Date().timeIntervalSince1970
        if let last = lastClick, last.button == button, now - last.time < 0.5,
           hypot(p.x - last.point.x, p.y - last.point.y) < 6 {
            let count = min(last.count + 1, 3)
            lastClick = (button, now, p, count)
            return count
        }
        lastClick = (button, now, p, 1)
        return 1
    }

    public func handleMouse(_ m: MouseEvent) {
        mouse(m.action, m.button, point(nx: m.x, ny: m.y))
    }

    public func handleRelative(_ m: RelativePointer) {
        let b = bounds
        guard !b.isEmpty, let real = CGEvent(source: nil)?.location else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Accumulate subpixel deltas while WindowServer is processing a burst.
        let start = now - lastMotion < 0.045 ? (predicted ?? real) : real
        let destination = m.destination(from: start, in: b)
        predicted = destination
        lastMotion = now
        mouse(m.action, m.button, destination)
    }

    private func mouse(_ action: UInt8, _ index: UInt8, _ p: CGPoint) {
        let buttons: [CGMouseButton] = [.left, .right, .center]
        guard Int(index) < buttons.count else { return }
        let button = buttons[Int(index)]
        let downType: CGEventType = button == .left ? .leftMouseDown : (button == .right ? .rightMouseDown : .otherMouseDown)
        let upType: CGEventType = button == .left ? .leftMouseUp : (button == .right ? .rightMouseUp : .otherMouseUp)
        let dragType: CGEventType = button == .left ? .leftMouseDragged : (button == .right ? .rightMouseDragged : .otherMouseDragged)
        switch action {
        case 0:
            if held == button { post(mouseEvent(dragType, button, p)) }
            else { move(to: p) }
        case 1:
            held = button
            let e = mouseEvent(downType, button, p)
            e?.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount(button, p)))
            post(e)
        case 2:
            held = nil
            let e = mouseEvent(upType, button, p)
            e?.setIntegerValueField(.mouseEventClickState, value: Int64(lastClick?.count ?? 1))
            post(e)
        default: break
        }
    }

    func releaseMouse() {
        predicted = nil
        touchID = nil
        guard let button = held else { return }
        held = nil
        guard let point = CGEvent(source: source)?.location else { return }
        let type: CGEventType = button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp
        post(mouseEvent(type, button, point))
    }

    public func handleTouch(_ contacts: [TouchContact]) {
        guard let c = contacts.first(where: { $0.id == touchID }) ?? contacts.first else { return }
        let p = point(nx: c.x, ny: c.y)
        switch c.action {
        case 0:
            guard touchID == nil else { return }
            touchID = c.id
            move(to: p)
            mouse(1, 0, p)
        case 1 where c.id == touchID:
            mouse(0, 0, p)
        case 2 where c.id == touchID:
            mouse(2, 0, p)
            touchID = nil
        case 3: releaseMouse()
        default: break
        }
    }

    public func handleScroll(_ s: ScrollEvent) {
        let p = CGEvent(source: nil)?.location ?? point(nx: s.x, ny: s.y)
        let phase: Int64, momentum: Int64
        switch s.phase {
        case 0: (phase, momentum) = (1, 0)
        case 1: (phase, momentum) = (2, 0)
        case 2: (phase, momentum) = (4, 0)
        case 3: (phase, momentum) = (0, 2)
        default: return
        }
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                              wheel1: Int32(s.dy), wheel2: Int32(s.dx), wheel3: 0) else { return }
        e.location = p
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(s.dy))
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(s.dx))
        e.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(s.dy))
        e.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(s.dx))
        post(e)
    }

    private func flags(_ modifiers: UInt16) -> CGEventFlags {
        var f = CGEventFlags()
        if modifiers & 1 != 0 { f.insert(.maskControl) }
        if modifiers & 2 != 0 { f.insert(.maskShift) }
        if modifiers & 4 != 0 { f.insert(.maskAlternate) }
        if modifiers & 8 != 0 { f.insert(.maskCommand) }
        return f
    }

    public func handleKey(_ k: KeyEvent) {
        guard let code = KeyMap.keyCode(hidUsage: k.hidUsage),
              let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: k.action == 1) else { return }
        var f = flags(k.modifiers)
        if (0x4A...0x52).contains(k.hidUsage) { f.insert(.maskSecondaryFn) }
        if (0x4F...0x52).contains(k.hidUsage) { f.insert(.maskNumericPad) }
        e.flags = f
        post(e)
    }

    public func handleText(_ text: String) {
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            let chunk = Array(units[i..<min(i + 20, units.count)])
            i += chunk.count
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                post(e)
            }
        }
    }
}

/// USB HID keyboard usage → macOS virtual keycode (subset: letters, digits, nav).
public enum KeyMap {
    public static func keyCode(hidUsage: UInt16) -> CGKeyCode? {
        let table: [UInt16: CGKeyCode] = [
            0x04: 0, 0x05: 11, 0x06: 8, 0x07: 2, 0x08: 14, 0x09: 3, 0x0A: 5, 0x0B: 4,
            0x0C: 34, 0x0D: 38, 0x0E: 40, 0x0F: 37, 0x10: 46, 0x11: 45, 0x12: 31, 0x13: 35,
            0x14: 12, 0x15: 15, 0x16: 1, 0x17: 17, 0x18: 32, 0x19: 9, 0x1A: 13, 0x1B: 7,
            0x1C: 16, 0x1D: 6,
            0x1E: 18, 0x1F: 19, 0x20: 20, 0x21: 21, 0x22: 23, 0x23: 22, 0x24: 26, 0x25: 28,
            0x26: 25, 0x27: 29, 0x28: 36, 0x29: 53, 0x2A: 51, 0x2B: 48, 0x2C: 49,
            0x2D: 27, 0x2E: 24, 0x2F: 33, 0x30: 30, 0x31: 42, 0x33: 41, 0x34: 39,
            0x35: 50, 0x36: 43, 0x37: 47, 0x38: 44,
            0x4A: 115, 0x4B: 116, 0x4C: 117, 0x4D: 119, 0x4E: 121,
            0x4F: 124, 0x50: 123, 0x51: 125, 0x52: 126,
        ]
        return table[hidUsage]
    }
}
