// Moves a menu bar item by sending the same ⌘-drag a person would do.
//
// The events are addressed to the item's window (the window-number fields below), so an
// item can be moved even while it sits off-screen behind the separator. On macOS 26 every
// menu bar item window belongs to Control Center, not to the app that made the item, so
// windows are found by position and the events go to whichever process owns the window.

import AppKit
import ApplicationServices

/// Menu bar item windows (status window level), found by position.
enum StatusWindows {
    struct Info {
        let id: CGWindowID
        let owner: pid_t
        let frame: CGRect   // global, top-left origin
    }

    static let level = 25   // kCGStatusWindowLevel

    /// The narrowest menu bar item window containing `p` (AX coordinates), on or off screen.
    static func at(_ p: CGPoint) -> Info? {
        guard let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        var best: Info?
        for w in list where (w[kCGWindowLayer as String] as? Int) == level {
            guard let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds as CFDictionary), r.contains(p),
                  let id = w[kCGWindowNumber as String] as? Int,
                  let owner = w[kCGWindowOwnerPID as String] as? Int else { continue }
            if best == nil || r.width < best!.frame.width {
                best = Info(id: CGWindowID(id), owner: pid_t(owner), frame: r)
            }
        }
        return best
    }
}

enum Mover {
    enum Side { case leftOf, rightOf }

    /// A place in the menu bar: next to whatever `anchor` returns the frame of at move time.
    struct Destination {
        let side: Side
        let anchor: () -> CGRect?
    }

    /// Waits (at most `limit`) until nobody is using the mouse: no button held and no
    /// movement for a moment. A real click or movement mixed into a synthetic drag spoils it.
    static func waitForIdleMouse(limit: TimeInterval = 1.5) {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            let held = CGEventSource.buttonState(.hidSystemState, button: .left)
                || CGEventSource.buttonState(.hidSystemState, button: .right)
            let moving = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved) < 0.2
            if !held && !moving { return }
            usleep(30_000)
        }
    }

    /// Undocumented event field that names the target window; needed for off-screen items.
    private static let windowNumberField = CGEventField(rawValue: 0x33)!

    /// Moves the item and waits until it has moved. Blocking: call it off the main thread
    /// (or from the main thread only when nothing else can run, e.g. at quit).
    @discardableResult
    static func move(_ element: AXUIElement, to dest: Destination) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.3)
        guard let from = axFrame(element) else { return false }

        // A quick drag first; a slower one if the menu bar did not take it.
        for slow in [false, true] {
            // Look the windows up again each time, so a late first drag can never make the
            // second one grab whatever item now sits at the old spot.
            guard let now = axFrame(element) else { return false }
            if abs(now.minX - from.minX) > 1 { return true }
            guard let target = dest.anchor(),
                  let src = StatusWindows.at(CGPoint(x: now.midX, y: now.midY)),
                  let dst = StatusWindows.at(CGPoint(x: target.midX, y: target.midY)),
                  src.id != dst.id else { return false }

            // Already there? (Item windows sit edge to edge.)
            switch dest.side {
            case .leftOf: if abs(src.frame.maxX - dst.frame.minX) < 1 { return true }
            case .rightOf: if abs(src.frame.minX - dst.frame.maxX) < 1 { return true }
            }

            let end = CGPoint(x: dest.side == .leftOf ? dst.frame.minX + 2 : dst.frame.maxX - 2, y: dst.frame.midY)
            var start = CGPoint(x: src.frame.midX, y: src.frame.midY)
            // The window-number fields alone pick the item, so an off-screen item can be
            // pressed right next to where it is going: the pointer then barely moves.
            if !Geometry.isOnSomeScreen(start) && Geometry.isOnSomeScreen(end) {
                start = CGPoint(x: dest.side == .leftOf ? end.x - 8 : end.x + 8, y: end.y)
            }
            // Dropping onto an off-screen spot does need the pointer to go there.
            let far = !Geometry.isOnSomeScreen(start) || !Geometry.isOnSomeScreen(end)
            waitForIdleMouse(limit: slow ? 1.0 : 0.6)
            drag(from: start, in: src, to: end, in: dst, owner: src.owner, slow: slow, hidePointer: far)
            let deadline = Date().addingTimeInterval(0.8)
            while Date() < deadline {
                usleep(40_000)
                if let f = axFrame(element), abs(f.minX - from.minX) > 1 { return true }
            }
        }
        return false
    }

    private static func drag(from start: CGPoint, in src: StatusWindows.Info,
                             to end: CGPoint, in dst: StatusWindows.Info, owner: pid_t,
                             slow: Bool, hidePointer: Bool) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        // The pointer follows these events. Put it back afterwards, and hide it during a long
        // jump so it neither flies across the screen nor sets off "shake to find pointer".
        let pointer = CGEvent(source: nil)?.location
        if hidePointer { Pointer.hide() }
        func post(_ type: CGEventType, _ p: CGPoint, _ window: CGWindowID) {
            guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
            e.flags = .maskCommand
            e.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(owner))
            e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
            e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
            e.setIntegerValueField(windowNumberField, value: Int64(window))
            e.post(tap: .cghidEventTap)
        }
        // Events posted at the HID level also set the system's modifier state, so without
        // this ⌘ would stay "held" afterwards and turn the next real click into a ⌘-click.
        let modifiers = CGEventSource.flagsState(.hidSystemState).subtracting(.maskNonCoalesced)
        defer {
            if let reset = CGEvent(keyboardEventSource: source, virtualKey: 55, keyDown: false) {   // 55 = ⌘
                reset.type = .flagsChanged
                reset.flags = modifiers
                reset.post(tap: .cghidEventTap)
            }
            usleep(40_000)
            if let pointer { CGWarpMouseCursorPosition(pointer) }
            if hidePointer { Pointer.show() }
        }
        // The menu bar ignores a bare down/up pair: it needs a held press and drag steps.
        let steps = slow ? 12 : 8
        post(.leftMouseDown, start, src.id)
        usleep(slow ? 150_000 : 100_000)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            post(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t), dst.id)
            usleep(slow ? 20_000 : 15_000)
        }
        usleep(slow ? 100_000 : 60_000)
        post(.leftMouseUp, end, dst.id)
    }
}

/// Hides the mouse pointer while it jumps around for a drag. A background app may only hide
/// it after setting the private SetsCursorInBackground connection property; if that is not
/// available, hide() and show() do nothing.
enum Pointer {
    private static let allowed: Bool = {
        typealias MainConnection = @convention(c) () -> Int32
        typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        guard let lib = dlopen(nil, RTLD_NOW),
              let main = dlsym(lib, "CGSMainConnectionID"),
              let set = dlsym(lib, "CGSSetConnectionProperty") else { return false }
        let cid = unsafeBitCast(main, to: MainConnection.self)()
        return unsafeBitCast(set, to: SetProperty.self)(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
    }()

    static func hide() { if allowed { CGDisplayHideCursor(CGMainDisplayID()) } }
    static func show() { if allowed { CGDisplayShowCursor(CGMainDisplayID()) } }
}
