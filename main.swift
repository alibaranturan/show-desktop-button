import AppKit

// A Dock-styled "Show Desktop" button for the bottom-right corner of the screen.
// It appears and disappears together with an auto-hidden Dock, and minimizes
// every open window (like clicking each yellow button). Click again to restore.

// MARK: - Match the Dock's size
let dockDefaults = UserDefaults(suiteName: "com.apple.dock")
let tileSize = CGFloat((dockDefaults?.object(forKey: "tilesize") as? NSNumber)?.doubleValue ?? 48)

let panelHeight = tileSize + 14   // Dock shelf ≈ icon + vertical padding
let panelWidth: CGFloat = 44      // thin strip
let edgeInset: CGFloat = 6        // gap to the screen edge
let cornerRadius: CGFloat = 20

// MARK: - Show desktop (Accessibility API)
// Needs the Accessibility permission. Each click does this:
//   1. Leaves full screen for every full-screen window (and waits for the Space switch).
//   2. If any window can still be minimized -> minimizes all of them (like clicking each yellow
//      button) and remembers them. This also catches windows opened after the last click.
//   3. If nothing is left to minimize -> restores the windows we minimized earlier.
// The work runs on a background queue so a slow or hung app can never freeze the button.

let debugLog = CommandLine.arguments.contains("--debug")
func log(_ s: @autoclosure () -> String) { if debugLog { print(s()); fflush(stdout) } }

// Testing aid: `--test-ignore "App One,App Two"` leaves those apps alone.
let testIgnoredApps: Set<String> = {
    guard let i = CommandLine.arguments.firstIndex(of: "--test-ignore"), i + 1 < CommandLine.arguments.count else { return [] }
    return Set(CommandLine.arguments[i + 1].split(separator: ",").map(String.init))
}()

let axQueue = DispatchQueue(label: "showdesktop.ax")
var minimizedByUs: [AXUIElement] = []     // only touched on axQueue
var working = false                       // only touched on the main thread

var frontPID: pid_t?                      // app that was in front before we minimized (axQueue only)

func pid(of w: AXUIElement) -> pid_t { var p: pid_t = 0; AXUIElementGetPid(w, &p); return p }

/// Sorts windows front to back: apps by their topmost on-screen window, windows of one app in AX order.
func frontToBack(_ ws: [AXUIElement]) -> [AXUIElement] {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var rank: [pid_t: Int] = [:]
    for (i, w) in info.enumerated() where (w[kCGWindowLayer as String] as? Int) == 0 {
        if let p = w[kCGWindowOwnerPID as String] as? pid_t, rank[p] == nil { rank[p] = i }
    }
    return ws.enumerated().sorted { a, b in
        let ra = rank[pid(of: a.element)] ?? Int.max, rb = rank[pid(of: b.element)] ?? Int.max
        return ra != rb ? ra < rb : a.offset < b.offset
    }.map { $0.element }
}

func ensureAccessibility(prompt: Bool) -> Bool {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
    return AXIsProcessTrustedWithOptions(opts)
}

func axValue(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}
func axBool(_ el: AXUIElement, _ name: String) -> Bool? { axValue(el, name) as? Bool }
func axString(_ el: AXUIElement, _ name: String) -> String? { axValue(el, name) as? String }
func axSet(_ el: AXUIElement, _ name: String, _ value: Bool) -> Bool {
    AXUIElementSetAttributeValue(el, name as CFString, value as CFBoolean) == .success
}

/// Standard windows of every regular, non-hidden app (other Spaces' windows are not listed by macOS).
func allWindows() -> [AXUIElement] {
    let me = ProcessInfo.processInfo.processIdentifier
    var result: [AXUIElement] = []
    for app in NSWorkspace.shared.runningApplications
    where app.activationPolicy == .regular && app.processIdentifier != me && !app.isHidden
       && !(app.localizedName.map(testIgnoredApps.contains) ?? false) {
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(el, 0.5)           // never hang on a frozen app
        guard let wins = axValue(el, kAXWindowsAttribute) as? [AXUIElement] else { continue }
        for w in wins where axString(w, kAXRoleAttribute) == kAXWindowRole
                         && axString(w, kAXSubroleAttribute) == kAXStandardWindowSubrole {
            result.append(w)
        }
    }
    return result
}

/// True if the window has an enabled yellow (minimize) button, i.e. we are able to minimize it.
func canMinimize(_ w: AXUIElement) -> Bool {
    guard let b = axValue(w, kAXMinimizeButtonAttribute), CFGetTypeID(b) == AXUIElementGetTypeID() else { return false }
    return axBool(b as! AXUIElement, kAXEnabledAttribute) ?? true
}

func minimize(_ w: AXUIElement) -> Bool {
    if axSet(w, kAXMinimizedAttribute, true) { return true }
    if let b = axValue(w, kAXMinimizeButtonAttribute), CFGetTypeID(b) == AXUIElementGetTypeID() {
        return AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString) == .success
    }
    return false
}

func leaveFullScreen() {
    let fs = allWindows().filter { axBool($0, "AXFullScreen") == true }
    guard !fs.isEmpty else { return }
    log("leaving full screen: \(fs.count) window(s)")
    for w in fs { _ = axSet(w, "AXFullScreen", false) }
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        Thread.sleep(forTimeInterval: 0.15)
        if !allWindows().contains(where: { axBool($0, "AXFullScreen") == true }) { break }
    }
    Thread.sleep(forTimeInterval: 1.0)                    // let the Space transition finish
}

func minimizeAllVisible() -> Int {
    func pending() -> [AXUIElement] {
        allWindows().filter { axBool($0, kAXMinimizedAttribute) == false && canMinimize($0) }
    }
    func owner(_ w: AXUIElement) -> String {
        NSRunningApplication(processIdentifier: pid(of: w))?.localizedName ?? "?"
    }
    // Finder goes last: it is the app we leave in front (like the desktop itself). Making it
    // active first stops apps such as Electron ones from "re-opening" their window on activation.
    func finderLast(_ ws: [AXUIElement]) -> [AXUIElement] {
        ws.filter { owner($0) != "Finder" } + ws.filter { owner($0) == "Finder" }
    }
    let ordered = frontToBack(pending())                   // stacking order BEFORE we change anything
    var todo = finderLast(ordered)
    log("visible windows (front to back): \(ordered.map(owner))")
    guard !todo.isEmpty else { return 0 }
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
    Thread.sleep(forTimeInterval: 0.3)
    var newly: [AXUIElement] = []
    for attempt in 0..<3 {
        for w in todo where minimize(w) {
            if !newly.contains(where: { CFEqual($0, w) }) { newly.append(w) }
        }
        Thread.sleep(forTimeInterval: 0.5)
        todo = finderLast(pending())                       // anything still up (transition, slow app)?
        log("minimize pass \(attempt + 1): \(newly.count) done, \(todo.count) left")
        if todo.isEmpty { break }
    }
    // Keep the whole list front to back; windows minimized now were in front of the older ones.
    func index(_ w: AXUIElement) -> Int { ordered.firstIndex(where: { CFEqual($0, w) }) ?? Int.max }
    let sorted = newly.enumerated().sorted { index($0.element) != index($1.element) ? index($0.element) < index($1.element) : $0.offset < $1.offset }.map { $0.element }
    minimizedByUs = sorted + minimizedByUs.filter { old in !sorted.contains(where: { CFEqual($0, old) }) }
    return max(newly.count, 1)
}

func restoreMinimized() {
    var n = 0
    var restored: [AXUIElement] = []
    // Back to front: every window restored lands on top, so the one that was in front ends up on top again.
    for w in minimizedByUs.reversed() where axBool(w, kAXMinimizedAttribute) == true {   // skips closed windows
        if axSet(w, kAXMinimizedAttribute, false) { n += 1; restored.append(w) }
        Thread.sleep(forTimeInterval: 0.12)
    }
    log("restored \(n) of \(minimizedByUs.count) remembered window(s)")
    minimizedByUs.removeAll()
    // `restored` is back to front, so its last element is the window that was on top.
    let front = frontPID.flatMap { p in restored.last(where: { pid(of: $0) == p }) } ?? restored.last
    if let front = front {
        let p = pid(of: front)
        DispatchQueue.main.async { NSRunningApplication(processIdentifier: p)?.activate() }
        AXUIElementPerformAction(front, kAXRaiseAction as CFString)
    }
}

func showDesktop() {
    guard ensureAccessibility(prompt: true) else {
        print("Accessibility permission missing: System Settings > Privacy & Security > Accessibility")
        return
    }
    guard !working else { return }
    working = true
    let front = NSWorkspace.shared.frontmostApplication
    axQueue.async {
        defer { DispatchQueue.main.async { working = false } }
        leaveFullScreen()
        let n = minimizeAllVisible()
        if n == 0 { restoreMinimized() }                   // nothing left on screen -> bring them back
        else {
            if let f = front, f.bundleIdentifier != "com.apple.finder" { frontPID = f.processIdentifier }
            log("minimized \(n) window(s)")
        }
    }
}

// MARK: - Button view
final class DockButtonView: NSVisualEffectView {
    private let highlight = NSView()
    private var hovering = false { didSet { refresh() } }
    private var pressed = false { didSet { refresh() } }
    var onClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor

        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = cornerRadius - 4
        highlight.layer?.cornerCurve = .continuous
        highlight.frame = bounds.insetBy(dx: 4, dy: 4)
        highlight.autoresizingMask = [.width, .height]
        highlight.alphaValue = 0
        highlight.layer?.backgroundColor = NSColor.white.cgColor
        addSubview(highlight)

        addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    private func refresh() { highlight.alphaValue = pressed ? 0.28 : (hovering ? 0.14 : 0) }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false; pressed = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside { onClick?() }
    }
}

final class ButtonPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var panel: ButtonPanel!
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        _ = ensureAccessibility(prompt: true)
        let view = DockButtonView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight))
        view.onClick = { showDesktop() }

        panel = ButtonPanel(contentRect: view.frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar                      // above the Dock (level 20)
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        reposition()

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.reposition() }

        if let i = CommandLine.arguments.firstIndex(of: "--test-clicks"), i + 1 < CommandLine.arguments.count {
            for t in CommandLine.arguments[i + 1].split(separator: ",").compactMap({ Double($0) }) {   // testing aid
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { showDesktop() }
            }
        }

        // Follow the Dock: show when the cursor touches the bottom edge, hide when it leaves the Dock zone.
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func reposition() {
        guard let s = NSScreen.main else { return }
        let f = s.frame
        panel.setFrameOrigin(NSPoint(x: f.maxX - panelWidth - edgeInset, y: f.minY + edgeInset))
    }

    func tick() {
        guard let s = NSScreen.main else { return }
        let m = NSEvent.mouseLocation
        let f = s.frame
        let triggerEdge = m.y <= f.minY + 2 && m.x >= f.minX && m.x <= f.maxX
        let keepZone = m.y <= f.minY + panelHeight + edgeInset + 12
        if !panel.isVisible && triggerEdge {
            panel.orderFrontRegardless()
        } else if panel.isVisible && !keepZone && !panel.frame.contains(m) {
            panel.orderOut(nil)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)        // no Dock icon
let delegate = AppDelegate()
app.delegate = delegate
if CommandLine.arguments.contains("--always-visible") {   // handy for testing
    DispatchQueue.main.async {
        delegate.timer?.invalidate()
        delegate.panel.orderFrontRegardless()
    }
}
app.run()
