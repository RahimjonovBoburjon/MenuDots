// MenuDots — a self-made "•••" menu bar manager.
//
// How it works:
//  • Two status items: the "•••" button and an invisible separator to its left.
//  • While collapsed, the separator is very wide (5000pt) and pushes every item
//    to its left off-screen (hidden).
//  • Clicking "•••" shows the hidden items (behind the separator or behind the notch)
//    in a small panel under the menu bar, drawn with their real menu bar icons.
//  • Picking an item narrows the separator so the hidden items come back, and presses the
//    item through Accessibility: its menu opens under it and the pointer never moves. The
//    separator widens again once the menu closes.
//  • Optional ("Show Only the Picked Icon"): ⌘-drag just that item next to "•••"
//    (Mover.swift), click it, and drag it back afterwards. The pointer moves, but no other
//    item comes back. Also the fallback for an item that finds no room on any screen.
//
// Permissions: Accessibility (required: find, move and click items) and Screen Recording
// (optional: real icons, see IconStore.swift; without it the panel shows app icons).

import AppKit
import ApplicationServices
import ServiceManagement
import os

// MARK: - Configuration

enum Config {
    static let dotsName = "MenuDots"
    static let separatorName = "MenuDotsSeparator"
    /// Collapsed state: the separator pushes the items to its left off-screen.
    static let collapsedLength: CGFloat = 5000
    /// Temporary width used while a hidden item is being opened.
    static let revealedLength: CGFloat = 6
    /// Initial placement on first launch (distance from the right screen edge, in pt):
    /// "•••" a little left of the system items, the separator just left of it. Items
    /// further left start out hidden; Arrange mode changes that.
    static let defaultDotsPosition = 460.0
    static let defaultSeparatorPosition = 493.0
    /// Setting: bring only the picked icon next to "•••" (⌘-drags it, so the pointer moves)
    /// instead of opening it in place without touching the pointer.
    static let movePickedKey = "MovePickedIcon"
}

private let logger = Logger(subsystem: "local.menudots", category: "app")

/// Writes to stderr and to the unified log
/// (`log show --predicate 'subsystem == "local.menudots"'`).
func log(_ s: String) {
    logger.notice("\(s, privacy: .public)")
    FileHandle.standardError.write(Data("[MenuDots] \(s)\n".utf8))
}

/// Runs `work` on the main thread and returns its result (directly if already there).
func onMain<T>(_ work: () -> T) -> T {
    Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
}

// MARK: - Accessibility helpers

func axAttr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}

func axString(_ el: AXUIElement, _ name: String) -> String? {
    guard let s = axAttr(el, name) as? String, !s.isEmpty else { return nil }
    return s
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    guard let p = axAttr(el, kAXPositionAttribute), let s = axAttr(el, kAXSizeAttribute) else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &pt)
    AXValueGetValue(s as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}

// MARK: - Menu bar items

struct BarItem {
    let element: AXUIElement
    let pid: pid_t
    var frame: CGRect          // global, top-left origin (AX coordinates)
    let key: String            // stable identity, for the icon cache
    let name: String
    let icon: NSImage          // fallback when there is no captured icon
    let isTemplate: Bool
}

enum Icons {
    /// SF Symbol mapping for Apple's system items (keyword → symbol).
    private static let systemMap: [(String, String)] = [
        ("wifi", "wifi"), ("wi‑fi", "wifi"), ("wi-fi", "wifi"),
        ("battery", "battery.75percent"),
        ("clock", "clock"),
        ("controlcenter", "switch.2"), ("control center", "switch.2"),
        ("sound", "speaker.wave.2.fill"), ("volume", "speaker.wave.2.fill"),
        ("focus", "moon.fill"),
        ("display", "sun.max.fill"),
        ("musicrecognition", "shazam.logo.fill"), ("music recognition", "shazam.logo.fill"),
        ("nowplaying", "play.fill"), ("now playing", "play.fill"),
        ("screenmirroring", "rectangle.on.rectangle"), ("screen mirroring", "rectangle.on.rectangle"),
        ("siri", "mic.fill"),
        ("spotlight", "magnifyingglass"), ("search", "magnifyingglass"),
        ("timemachine", "clock.arrow.circlepath"), ("time machine", "clock.arrow.circlepath"),
        ("textinput", "keyboard"),
        ("vpn", "network.badge.shield.half.filled"),
        ("accessibility", "accessibility"),
        ("user", "person.crop.circle"),
    ]

    static func icon(identifier: String?, desc: String?, app: NSRunningApplication?) -> (NSImage, Bool) {
        let bundle = (app?.bundleIdentifier ?? "").lowercased()
        if bundle.hasPrefix("com.apple.") {
            let key = [identifier ?? "", desc ?? "", bundle].joined(separator: "|").lowercased()
            for (word, symbol) in systemMap where key.contains(word) {
                if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: desc)?
                    .withSymbolConfiguration(.init(pointSize: 14, weight: .medium)) {
                    img.isTemplate = true
                    return (img, true)
                }
            }
        }
        let base = app?.icon ?? NSImage(named: NSImage.applicationIconName)!
        let img = base.copy() as! NSImage
        img.size = NSSize(width: 19, height: 19)
        return (img, false)
    }

    /// Readable name and symbol for processes that are not .app bundles (e.g. Python scripts).
    static func scriptInfo(pid: pid_t, app: NSRunningApplication?) -> (name: String, icon: NSImage)? {
        guard app?.bundleURL?.pathExtension != "app" else { return nil }
        let cmd = (commandLine(of: pid) ?? "").lowercased()
        let known: [(word: String, name: String, symbol: String)] = [
            ("serena", "Serena", "s.circle"),
        ]
        let match = known.first { cmd.contains($0.word) }
        guard let img = NSImage(systemSymbolName: match?.symbol ?? "terminal", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular)) else { return nil }
        img.isTemplate = true
        return (match?.name ?? app?.localizedName ?? "Script", img)
    }

    /// Full command line of a process (KERN_PROCARGS2).
    static func commandLine(of pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        return String(decoding: buf[4..<size].map { $0 == 0 ? 32 : $0 }, as: UTF8.self)
    }
}

// MARK: - Item discovery

final class Scanner {
    /// Processes that own at least one menu bar item.
    private(set) var pids = Set<pid_t>()
    private let queue = DispatchQueue(label: "menudots.scan", qos: .userInitiated)
    private let ownPID = getpid()

    static func children(of pid: pid_t, timeout: Float = 0.15) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        guard let bar = axAttr(app, "AXExtrasMenuBar") else { return [] }
        let barEl = bar as! AXUIElement
        AXUIElementSetMessagingTimeout(barEl, timeout)
        return (axAttr(barEl, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private func candidatePIDs() -> [pid_t] {
        NSWorkspace.shared.runningApplications.map(\.processIdentifier).filter { $0 != ownPID }
    }

    func rescanAll() {
        let list = candidatePIDs()
        queue.async {
            let found = Set(list.filter { !Scanner.children(of: $0).isEmpty })
            DispatchQueue.main.async { self.pids = found }
        }
    }

    func rescanAllSync() {
        pids = Set(candidatePIDs().filter { !Scanner.children(of: $0).isEmpty })
    }

    func probe(_ pid: pid_t) {
        queue.async {
            guard !Scanner.children(of: pid).isEmpty else { return }
            DispatchQueue.main.async { self.pids.insert(pid) }
        }
    }

    func forget(_ pid: pid_t) { pids.remove(pid) }

    /// All current items except our own, ordered left to right.
    func items() -> [BarItem] {
        var out: [BarItem] = []
        for pid in pids {
            let app = NSRunningApplication(processIdentifier: pid)
            let script = Icons.scriptInfo(pid: pid, app: app)
            let appName = script?.name ?? app?.localizedName ?? "App"
            let owner = app?.bundleIdentifier ?? appName
            for (index, el) in Scanner.children(of: pid, timeout: 0.1).enumerated() {
                AXUIElementSetMessagingTimeout(el, 0.1)
                guard let f = axFrame(el), f.width > 0 else { continue }
                let identifier = axString(el, "AXIdentifier")
                let desc = axString(el, kAXDescriptionAttribute) ?? axString(el, kAXTitleAttribute)
                let name = (desc == nil || desc == appName) ? appName : "\(appName) — \(desc!)"
                let (icon, tmpl) = script.map { ($0.icon, true) }
                    ?? Icons.icon(identifier: identifier, desc: desc, app: app)
                out.append(BarItem(element: el, pid: pid, frame: f, key: identifier ?? "\(owner)#\(index)",
                                   name: name, icon: icon, isTemplate: tmpl))
            }
        }
        return out.sorted { $0.frame.minX < $1.frame.minX }
    }
}

// MARK: - Screen geometry

enum Geometry {
    /// Converts a Cocoa rect (bottom-left origin) to AX coordinates (top-left origin).
    static func toAX(_ r: NSRect) -> CGRect {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height)
    }

    /// Screen frame in AX coordinates.
    static func axRect(_ s: NSScreen) -> CGRect { toAX(s.frame) }

    /// Backing scale of the screen showing an AX point.
    static func scale(at p: CGPoint) -> CGFloat {
        NSScreen.screens.first { axRect($0).contains(p) }?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    /// Leftmost x where menu bar items are visible on this screen (the notch's right edge, if any).
    static func visibleMinX(_ s: NSScreen) -> CGFloat {
        guard let r = s.auxiliaryTopRightArea else { return s.frame.minX }
        let isGlobal = s.frame.contains(NSPoint(x: r.midX, y: r.midY))
        return isGlobal ? r.minX : s.frame.minX + r.minX
    }

    static func isVisible(_ f: CGRect) -> Bool {
        for s in NSScreen.screens {
            let a = axRect(s)
            guard f.midY >= a.minY, f.midY <= a.minY + 60 else { continue }
            if f.minX >= visibleMinX(s) - 1 && f.maxX <= a.maxX + 1 { return true }
        }
        return false
    }

    static func isOnSomeScreen(_ p: CGPoint) -> Bool {
        NSScreen.screens.contains { axRect($0).contains(p) }
    }
}

// MARK: - Panel

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class ItemButton: NSButton {
    let item: BarItem

    init(item: BarItem, captured: CapturedIcon?, target: AnyObject, action: Selector) {
        self.item = item
        super.init(frame: NSRect(x: 0, y: 0, width: 34, height: 28))
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        imagePosition = .imageOnly
        var width: CGFloat = 34
        if let captured {
            // The icon exactly as the menu bar draws it.
            image = captured.image
            imageScaling = .scaleProportionallyDown
            contentTintColor = nil
            width = min(max(captured.image.size.width + 14, 30), 160)
        } else {
            image = item.icon
            imageScaling = .scaleNone
            contentTintColor = item.isTemplate ? .labelColor : nil
        }
        toolTip = item.name
        setAccessibilityLabel(item.name)
        wantsLayer = true
        layer?.cornerRadius = 7
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        heightAnchor.constraint(equalToConstant: 28).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        let c = effectiveAppearance.isDark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.08)
        layer?.backgroundColor = c.cgColor
    }

    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = nil }
}

final class ItemsPanel: NSPanel {
    var onPick: ((BarItem) -> Void)?
    var onOpenSettings: (() -> Void)?
    private let radius: CGFloat = 12

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 60, height: 38),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private static func mask(radius r: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: r * 2 + 1, height: r * 2 + 1), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }

    func present(items: [BarItem], icons: [String: CapturedIcon] = [:], message: String?,
                 anchor: NSRect, screen: NSScreen?, settingsButton: Bool = false) {
        let root = NSVisualEffectView()
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .active
        root.maskImage = Self.mask(radius: radius)

        let border = PassthroughView()
        border.wantsLayer = true
        border.layer?.cornerRadius = radius
        border.layer?.borderWidth = 1
        border.layer?.borderColor = (effectiveAppearance.isDark
            ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.10)).cgColor
        border.autoresizingMask = [.width, .height]
        root.addSubview(border)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let message {
            stack.edgeInsets = NSEdgeInsets(top: 9, left: 14, bottom: 9, right: settingsButton ? 8 : 14)
            stack.spacing = 10
            let label = NSTextField(labelWithString: message)
            label.font = .systemFont(ofSize: 12.5)
            label.textColor = .secondaryLabelColor
            stack.addArrangedSubview(label)
            if settingsButton {
                let b = NSButton(title: "Open", target: self, action: #selector(openSettings))
                b.controlSize = .small
                b.bezelStyle = .push
                stack.addArrangedSubview(b)
            }
        } else {
            stack.edgeInsets = NSEdgeInsets(top: 5, left: 6, bottom: 5, right: 6)
            for item in items {
                stack.addArrangedSubview(ItemButton(item: item, captured: icons[item.key], target: self, action: #selector(pick(_:))))
            }
        }

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        let size = stack.fittingSize
        let w = max(size.width, 44), h = max(size.height, 38)
        var x = anchor.midX - w / 2
        if let s = screen?.frame { x = min(max(x, s.minX + 8), s.maxX - w - 8) }
        let y = anchor.minY - 6 - h

        contentView = root
        setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
        border.frame = root.bounds
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            animator().alphaValue = 1
        }
    }

    @objc private func pick(_ sender: ItemButton) { onPick?(sender.item) }
    @objc private func openSettings() { onOpenSettings?() }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var dots: NSStatusItem!
    private var separator: NSStatusItem!
    private let scanner = Scanner()
    private let panel = ItemsPanel()
    private let iconStore = IconStore()
    /// Serial queue for the blocking ⌘-drags.
    private let moverQueue = DispatchQueue(label: "menudots.mover", qos: .userInitiated)
    private var monitors: [Any] = []
    private var arranging = false
    /// The separator is temporarily narrow (fallback opening, icon snapshots).
    private var revealed = false
    /// A move, snapshot or put-back is running; clicks on "•••" wait for it.
    private var busy = false
    /// The item currently dragged next to "•••", and where it goes back to.
    private var shown: (item: BarItem, home: Mover.Destination)?
    /// Hidden items whose icon a snapshot already tried to capture this session.
    private var snapshotTried = Set<String>()
    private var rehideTimer: Timer?
    private var trustTimer: Timer?
    private var watchedPID: pid_t = 0
    private var watchStart = Date()
    private var menuSeen = false
    private var sigterm: DispatchSourceSignal?

    private lazy var dotsAnchor: () -> CGRect? = { [unowned self] in onMain { self.frame(of: self.dots) } }
    private lazy var separatorAnchor: () -> CGRect? = { [unowned self] in onMain { self.frame(of: self.separator) } }

    func applicationDidFinishLaunching(_ notification: Notification) {
        seedDefaultPositions()
        enableLoginItemOnFirstRun()

        dots = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        dots.autosaveName = Config.dotsName
        dots.behavior = []
        if let b = dots.button {
            b.image = Self.symbol("ellipsis", size: 14, weight: .bold)
            b.toolTip = "Hidden menu bar items (right-click for options)"
            b.target = self
            b.action = #selector(dotsClicked)
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        separator = NSStatusBar.system.statusItem(withLength: Config.collapsedLength)
        separator.autosaveName = Config.separatorName
        separator.behavior = []
        applySeparatorState()

        panel.onPick = { [weak self] item in self?.activate(item) }
        panel.onOpenSettings = { [weak self] in
            self?.closePanel()
            Self.openPrivacySettings("Privacy_Accessibility")
        }

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(appLaunched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(appTerminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(closePanelFromNotification), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(closePanelFromNotification),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        Timer.scheduledTimer(timeInterval: 60, target: self, selector: #selector(periodicRescan), userInfo: nil, repeats: true)

        // `pkill` (e.g. from build.sh install) should still put a shown item back.
        signal(SIGTERM, SIG_IGN)
        sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigterm?.setEventHandler { NSApp.terminate(nil) }
        sigterm?.resume()

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(opts) {
            scanner.rescanAll()
        } else {
            log("No Accessibility permission yet — waiting")
            trustTimer = Timer.scheduledTimer(timeInterval: 1.5, target: self, selector: #selector(checkTrust), userInfo: nil, repeats: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        closePanel()
        // Removing our status items brings the hidden items back by itself, but an item
        // dragged next to "•••" has to be dragged back first.
        if let s = shown {
            shown = nil
            Mover.move(s.item.element, to: s.home)
        }
    }

    // MARK: Placement

    private func seedDefaultPositions() {
        let d = UserDefaults.standard
        for (name, pos) in [(Config.dotsName, Config.defaultDotsPosition), (Config.separatorName, Config.defaultSeparatorPosition)] {
            let key = "NSStatusItem Preferred Position \(name)"
            if d.object(forKey: key) == nil { d.set(pos, forKey: key) }
        }
    }

    /// Adds the app to Login Items the first time it runs from /Applications
    /// (it can be turned off later from the right-click menu).
    private func enableLoginItemOnFirstRun() {
        let key = "DidSetupLoginItem"
        guard Bundle.main.bundlePath.hasPrefix("/Applications/"),
              !UserDefaults.standard.bool(forKey: key) else { return }
        do {
            try SMAppService.mainApp.register()
            log("Login item enabled")
        } catch {
            log("Login item error: \(error)")
        }
        UserDefaults.standard.set(true, forKey: key)
    }

    private func applySeparatorState() {
        guard let b = separator.button else { return }
        if arranging {
            separator.length = NSStatusItem.variableLength
            b.image = Self.symbol("eye.slash", size: 13, weight: .regular)
            b.toolTip = "Items to the left of this icon are hidden"
        } else {
            b.image = nil
            b.toolTip = nil
            separator.length = revealed ? Config.revealedLength : Config.collapsedLength
        }
    }

    private func setRevealed(_ on: Bool) {
        revealed = on
        applySeparatorState()
    }

    /// Frame of one of our own status items, in AX coordinates.
    private func frame(of item: NSStatusItem?) -> CGRect? {
        item?.button?.window.map { Geometry.toAX($0.frame) }
    }

    // MARK: "•••" button

    @objc private func dotsClicked() {
        guard let e = NSApp.currentEvent else { return }
        if e.type == .rightMouseUp || e.modifierFlags.contains(.control) { showMenu(); return }
        guard !busy else { return }
        if e.modifierFlags.contains(.option) { toggleArranging(); return }
        panel.isVisible ? closePanel() : openPanel()
    }

    private func openPanel() {
        guard let win = dots.button?.window else { return }
        let anchor = win.frame, screen = win.screen
        guard AXIsProcessTrusted() else {
            panel.present(items: [], message: "Accessibility permission required", anchor: anchor, screen: screen, settingsButton: true)
            installMonitors()
            return
        }
        requestScreenCaptureOnce()
        let wasArranging = arranging
        arranging = false
        if wasArranging { applySeparatorState() }
        finishActivation { [weak self] changed in
            let settle = changed || wasArranging
            DispatchQueue.main.asyncAfter(deadline: .now() + (settle ? 0.25 : 0)) {
                self?.showPanel(anchor: anchor, screen: screen)
            }
        }
    }

    private func showPanel(anchor: NSRect, screen: NSScreen?) {
        if scanner.pids.isEmpty { scanner.rescanAllSync() }
        let all = scanner.items()
        // Visible items can be captured without any flicker; keeps their icons current.
        iconStore.capture(all.filter { Geometry.isVisible($0.frame) && !iconStore.isFresh($0.key) })

        let hidden = all.filter { !Geometry.isVisible($0.frame) }
        let missing = hidden.filter { iconStore.icon(for: $0.key) == nil && !snapshotTried.contains($0.key) }
        if IconStore.canCapture && !missing.isEmpty {
            snapshot(missing) { [weak self] in self?.presentHidden(anchor: anchor, screen: screen) }
        } else {
            present(hidden, anchor: anchor, screen: screen)
        }
    }

    private func presentHidden(anchor: NSRect, screen: NSScreen?) {
        present(scanner.items().filter { !Geometry.isVisible($0.frame) }, anchor: anchor, screen: screen)
    }

    private func present(_ hidden: [BarItem], anchor: NSRect, screen: NSScreen?) {
        log("Panel: \(hidden.count) hidden — " + hidden.map(\.name).joined(separator: ", "))
        let icons = Dictionary(hidden.compactMap { item in iconStore.icon(for: item.key).map { (item.key, $0) } },
                               uniquingKeysWith: { first, _ in first })
        // Captured icons are drawn for the menu bar's current look (light icons on a dark
        // bar, or the reverse), so give the panel the matching appearance.
        let light = icons.values.filter(\.isLight).count
        panel.appearance = icons.isEmpty ? nil : NSAppearance(named: light * 2 >= icons.count ? .darkAqua : .aqua)
        panel.present(items: hidden, icons: icons, message: hidden.isEmpty ? "No hidden items" : nil,
                      anchor: anchor, screen: screen)
        installMonitors()
    }

    /// macOS cannot capture an item while it is off-screen, so this briefly lets the hidden
    /// items back into the menu bar to take their icons. Only for items with no icon yet.
    private func snapshot(_ items: [BarItem], then done: @escaping () -> Void) {
        let keys = Set(items.map(\.key))
        snapshotTried.formUnion(keys)
        busy = true
        setRevealed(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            let visible = self.scanner.items().filter { keys.contains($0.key) && Geometry.isVisible($0.frame) }
            log("Icon snapshot: \(visible.count) of \(keys.count) on screen")
            self.iconStore.capture(visible) {
                self.setRevealed(false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    self.busy = false
                    done()
                }
            }
        }
    }

    @objc private func closePanelFromNotification() { closePanel() }

    private func closePanel() {
        removeMonitors()
        if panel.isVisible { panel.orderOut(nil) }
    }

    private func installMonitors() {
        removeMonitors()
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] _ in
            self?.closePanel()
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            if e.keyCode == 53 { self?.closePanel() }
        }) { monitors.append(m) }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    // MARK: Opening a hidden item

    private func activate(_ item: BarItem) {
        closePanel()
        guard !busy else { return }
        if UserDefaults.standard.bool(forKey: Config.movePickedKey) {
            moveAndClick(item)
        } else {
            revealAndPress(item)
        }
    }

    /// Opens the item without touching the pointer: the separator narrows so the hidden
    /// items come back into the menu bar, and the item is pressed through Accessibility.
    /// Its menu opens under it, even behind the notch (the menu hangs below it). Only an
    /// item that still has no place on any screen is dragged out instead.
    private func revealAndPress(_ item: BarItem) {
        busy = true
        let sepMinX = frame(of: separator)?.minX ?? -.greatestFiniteMagnitude
        let behindSeparator = item.frame.maxX <= sepMinX + 1
        if behindSeparator && !revealed { setRevealed(true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (behindSeparator ? 0.3 : 0.05)) { [weak self] in
            guard let self else { return }
            AXUIElementSetMessagingTimeout(item.element, 0.3)
            let f = axFrame(item.element) ?? item.frame
            guard Geometry.isOnSomeScreen(CGPoint(x: f.midX, y: f.midY)) else {
                log("\(item.name): no room on screen even when revealed — dragging it instead")
                self.setRevealed(false)
                self.busy = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.moveAndClick(item) }
                return
            }
            var fresh = item
            fresh.frame = f
            // Refresh its icon while it is in sight, before the press highlights it.
            self.iconStore.capture(Geometry.isVisible(f) ? [fresh] : []) {
                self.busy = false
                self.press(item, frame: f)
            }
        }
    }

    /// Drags the picked item next to "•••", clicks it, and drags it back when its menu
    /// closes. Only this item comes into the menu bar, but the drag moves the pointer.
    private func moveAndClick(_ item: BarItem) {
        guard !busy else { return }
        busy = true
        let home = homeDestination(for: item)
        let target = Mover.Destination(side: .leftOf, anchor: dotsAnchor)
        let previous = shown
        shown = nil
        rehideTimer?.invalidate()
        moverQueue.async { [weak self] in
            if let previous { Mover.move(previous.item.element, to: previous.home) }
            let moved = Mover.move(item.element, to: target)
            var frame = axFrame(item.element)
            let deadline = Date().addingTimeInterval(0.5)
            while moved, !(frame.map(Geometry.isVisible) ?? false), Date() < deadline {
                usleep(50_000)
                frame = axFrame(item.element)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if moved { self.shown = (item, home) }
                if let f = frame, Geometry.isVisible(f) {
                    log("Shown next to •••: \(item.name)")
                    var fresh = item
                    fresh.frame = f
                    // It is on screen now: refresh its icon before the click highlights it.
                    self.iconStore.capture([fresh]) { self.click(item, at: f) }
                } else if !moved {
                    log("\(item.name): could not move it — revealing instead")
                    self.revealAndClick(item)
                } else {
                    self.press(item, frame: frame ?? item.frame)
                }
            }
        }
    }

    /// Where a picked item goes back to: left of whatever is to its right right now
    /// (another item, our separator, or "•••").
    private func homeDestination(for item: BarItem) -> Mover.Destination {
        var best: (x: CGFloat, anchor: () -> CGRect?)?
        func consider(_ x: CGFloat?, _ anchor: @escaping () -> CGRect?) {
            guard let x, x > item.frame.minX + 1, x < (best?.x ?? .infinity) else { return }
            best = (x, anchor)
        }
        for other in scanner.items() {
            let el = other.element
            consider(other.frame.minX) {
                AXUIElementSetMessagingTimeout(el, 0.3)
                return axFrame(el)
            }
        }
        consider(frame(of: separator)?.minX, separatorAnchor)
        consider(frame(of: dots)?.minX, dotsAnchor)
        return Mover.Destination(side: .leftOf, anchor: best?.anchor ?? separatorAnchor)
    }

    private func click(_ item: BarItem, at f: CGRect) {
        let p = CGPoint(x: f.midX, y: f.midY)
        log("Clicked: \(item.name) @ \(p)")
        Self.click(at: p)
        watchForRehide(pid: item.pid)
    }

    /// Fallback when the item could not be moved: narrow the separator (shows every
    /// hidden item) and click the picked one if it ended up in sight.
    private func revealAndClick(_ item: BarItem) {
        let sepMinX = frame(of: separator)?.minX ?? -.greatestFiniteMagnitude
        if !revealed && item.frame.maxX <= sepMinX + 1 { setRevealed(true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            AXUIElementSetMessagingTimeout(item.element, 0.3)
            let f = axFrame(item.element) ?? item.frame
            if Geometry.isVisible(f) { self.click(item, at: f) } else { self.press(item, frame: f) }
        }
    }

    /// Last resort for an item still out of sight (e.g. behind the notch): ask the app to
    /// open it through Accessibility. Its menu opens where the item is, so only when that is
    /// on a screen — a menu opened off-screen would be invisible but still grab input.
    private func press(_ item: BarItem, frame f: CGRect) {
        guard Geometry.isOnSomeScreen(CGPoint(x: f.midX, y: f.midY)) else {
            log("\(item.name): no room on screen (\(f)) — not opened")
            finishActivation()
            return
        }
        log("AXPress: \(item.name)")
        DispatchQueue.global(qos: .userInitiated).async {
            // The call only returns once the menu closes, so time out early and ignore it.
            AXUIElementSetMessagingTimeout(item.element, 0.25)
            AXUIElementPerformAction(item.element, kAXPressAction as CFString)
        }
        watchForRehide(pid: item.pid)
    }

    /// Sends a real mouse click. Some apps check on mouse-up that the cursor is still
    /// over the item, so the cursor is moved back only a moment later.
    private static func click(at p: CGPoint) {
        let original = CGEvent(source: nil)?.location
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                if let original { CGWarpMouseCursorPosition(original) }
            }
        }
    }

    /// Puts things back once the menu closes (or after 3 s if no menu appeared).
    private func watchForRehide(pid: pid_t) {
        rehideTimer?.invalidate()
        watchedPID = pid
        watchStart = Date()
        menuSeen = false
        rehideTimer = Timer.scheduledTimer(timeInterval: 0.3, target: self, selector: #selector(rehideTick), userInfo: nil, repeats: true)
    }

    @objc private func rehideTick() {
        guard revealed || shown != nil else {
            rehideTimer?.invalidate()
            rehideTimer = nil
            return
        }
        let open = Self.hasPopup(pid: watchedPID)
        if open { menuSeen = true }
        let elapsed = Date().timeIntervalSince(watchStart)
        if (menuSeen && !open) || (!menuSeen && elapsed > 3) || elapsed > 600 {
            finishActivation()
        }
    }

    /// Ends a pick: narrows nothing any more and drags a shown item back home.
    /// `done(changed)` runs on the main thread once the menu bar is back to normal.
    private func finishActivation(_ done: ((Bool) -> Void)? = nil) {
        rehideTimer?.invalidate()
        rehideTimer = nil
        var changed = false
        if revealed { setRevealed(false); changed = true }
        guard let s = shown else { done?(changed); return }
        shown = nil
        busy = true
        moverQueue.async { [weak self] in
            // A drag started while the item's menu is still closing, or while the person is
            // clicking or moving the mouse, gets lost. Wait for both to settle first.
            let menuDeadline = Date().addingTimeInterval(1.5)
            while Self.hasPopup(pid: s.item.pid) && Date() < menuDeadline { usleep(50_000) }
            usleep(150_000)
            var ok = false
            for attempt in 1...3 {
                Mover.waitForIdleMouse()
                if Mover.move(s.item.element, to: s.home) { ok = true; break }
                log("Put back of \(s.item.name) failed (attempt \(attempt))")
                usleep(300_000)
            }
            log(ok ? "Put back: \(s.item.name)" : "Could not put back: \(s.item.name) — will retry")
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if !ok {
                    // Keep it, so the next "•••" click (or this timer) tries again.
                    self.shown = s
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                        guard let self, !self.busy, !self.panel.isVisible,
                              self.shown.map({ CFEqual($0.item.element, s.item.element) }) == true else { return }
                        self.finishActivation()
                    }
                }
                done?(true)
            }
        }
    }

    private static func hasPopup(pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && (($0[kCGWindowLayer as String] as? Int) ?? 0) > StatusWindows.level
        }
    }

    // MARK: Right-click menu

    private func showMenu() {
        closePanel()
        let m = NSMenu()
        let movePicked = NSMenuItem(title: "Show Only the Picked Icon (moves the pointer)", action: #selector(toggleMovePicked), keyEquivalent: "")
        movePicked.state = UserDefaults.standard.bool(forKey: Config.movePickedKey) ? .on : .off
        m.addItem(movePicked)
        m.addItem(.separator())
        let arrange = NSMenuItem(title: "Arrange Icons", action: #selector(toggleArranging), keyEquivalent: "")
        arrange.state = arranging ? .on : .off
        m.addItem(arrange)
        let hint = NSMenuItem(title: "⌘-drag an icon left of the crossed-out eye to hide it", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        m.addItem(hint)
        m.addItem(.separator())
        if IconStore.canCapture {
            m.addItem(NSMenuItem(title: "Refresh Icons", action: #selector(refreshIcons), keyEquivalent: ""))
        } else {
            m.addItem(NSMenuItem(title: "Show Real Icons (Screen Recording)…", action: #selector(grantScreenCapture), keyEquivalent: ""))
        }
        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        m.addItem(login)
        if !AXIsProcessTrusted() {
            m.addItem(NSMenuItem(title: "Grant Accessibility Permission…", action: #selector(openAXSettingsAction), keyEquivalent: ""))
        }
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit MenuDots", action: #selector(quit), keyEquivalent: "q"))
        m.items.forEach { if $0.action != nil { $0.target = self } }
        dots.menu = m
        dots.button?.performClick(nil)
        dots.menu = nil
    }

    @objc private func toggleArranging() {
        closePanel()
        guard !busy else { return }
        finishActivation { [weak self] _ in
            guard let self else { return }
            self.arranging.toggle()
            self.applySeparatorState()
            guard self.arranging else { return }
            // Everything is on screen while arranging: a free moment to refresh icons.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.iconStore.capture(self.scanner.items().filter { Geometry.isVisible($0.frame) })
            }
        }
    }

    @objc private func toggleMovePicked() {
        let d = UserDefaults.standard
        d.set(!d.bool(forKey: Config.movePickedKey), forKey: Config.movePickedKey)
    }

    @objc private func refreshIcons() {
        guard !busy, !arranging else { return }
        finishActivation { [weak self] _ in
            guard let self else { return }
            let hidden = self.scanner.items().filter { !Geometry.isVisible($0.frame) }
            if !hidden.isEmpty { self.snapshot(hidden) {} }
        }
    }

    /// Asks once for Screen Recording, the first time the panel opens.
    private func requestScreenCaptureOnce() {
        let key = "DidAskScreenCapture"
        guard !IconStore.canCapture, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        CGRequestScreenCaptureAccess()
    }

    @objc private func grantScreenCapture() {
        if !CGRequestScreenCaptureAccess() { Self.openPrivacySettings("Privacy_ScreenCapture") }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            NSAlert(error: error).runModal()
        }
    }

    @objc private func openAXSettingsAction() { Self.openPrivacySettings("Privacy_Accessibility") }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Background work

    @objc private func appLaunched(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        for delay in [2.0, 6.0, 15.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.scanner.probe(pid) }
        }
    }

    @objc private func appTerminated(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        scanner.forget(app.processIdentifier)
        if shown?.item.pid == app.processIdentifier { shown = nil }
    }

    @objc private func periodicRescan() {
        if AXIsProcessTrusted() { scanner.rescanAll() }
    }

    @objc private func checkTrust() {
        guard AXIsProcessTrusted() else { return }
        trustTimer?.invalidate()
        log("Accessibility permission granted — relaunching")
        relaunch()
    }

    /// Starts a fresh copy of the app and quits this one. A newly granted Accessibility
    /// permission only works reliably in processes started after the grant.
    private func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        do {
            try task.run()
            NSApp.terminate(nil)
        } catch {
            log("Relaunch failed: \(error) — continuing without restart")
            scanner.rescanAll()
        }
    }

    // MARK: Helpers

    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight) -> NSImage? {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
        img?.isTemplate = true
        return img
    }

    static func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
