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
//   1. Leaves full screen for every full-screen window (continues as soon as the window is ready).
//   2. If any window can still be minimized -> minimizes all of them at the same time (one task per
//      app, no waiting in between) and remembers them front to back. This also catches windows
//      opened after the last click.
//   3. If nothing is left to minimize -> restores the windows we minimized earlier, all at once,
//      then re-stacks them (apps back to front) so the app you were using is on top again.
// The work runs on a background queue so a slow or hung app can never freeze the button.

let debugLog = CommandLine.arguments.contains("--debug")
func log(_ s: @autoclosure () -> String) { if debugLog { print(s()); fflush(stdout) } }

// Testing aid: `--test-ignore "App One,App Two"` leaves those apps alone.
let testIgnoredApps: Set<String> = {
    guard let i = CommandLine.arguments.firstIndex(of: "--test-ignore"), i + 1 < CommandLine.arguments.count else { return [] }
    return Set(CommandLine.arguments[i + 1].split(separator: ",").map(String.init))
}()

let axQueue = DispatchQueue(label: "showdesktop.ax")
var minimizedByUs: [AXUIElement] = []     // front to back; only touched on axQueue
var frontPID: pid_t?                      // app that was in front before we minimized (axQueue only)
var pendingClicks = 0                     // only touched on the main thread
var cancelTail = false                    // a new click asks a running "watch for stragglers" loop to stop
let cancelLock = NSLock()
func setCancel(_ v: Bool) { cancelLock.lock(); cancelTail = v; cancelLock.unlock() }
func tailCancelled() -> Bool { cancelLock.lock(); defer { cancelLock.unlock() }; return cancelTail }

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
func pid(of w: AXUIElement) -> pid_t { var p: pid_t = 0; AXUIElementGetPid(w, &p); return p }

func eligibleApps() -> [NSRunningApplication] {
    let me = ProcessInfo.processInfo.processIdentifier
    return NSWorkspace.shared.runningApplications.filter {
        $0.activationPolicy == .regular && $0.processIdentifier != me && !$0.isHidden
            && !($0.localizedName.map(testIgnoredApps.contains) ?? false)
    }
}

/// Runs `body` for the given apps (default: all eligible ones) at the same time. Results keep the apps' order.
/// Asking only the apps that have something on screen matters: idle apps can take a second to answer.
func perApp<T>(only pids: Set<pid_t>? = nil, _ body: (AXUIElement) -> [T]) -> [T] {
    let apps = eligibleApps().filter { pids?.contains($0.processIdentifier) ?? true }
    var out = [[T]](repeating: [], count: apps.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: apps.count) { i in
        let el = AXUIElementCreateApplication(apps[i].processIdentifier)
        AXUIElementSetMessagingTimeout(el, 0.5)           // never hang on a frozen app
        let t = Date()
        let r = body(el)
        if debugLog, Date().timeIntervalSince(t) > 0.25 {
            log(String(format: "  slow app: %@ %.2fs", apps[i].localizedName ?? "?", Date().timeIntervalSince(t)))
        }
        lock.lock(); out[i] = r; lock.unlock()
    }
    return out.flatMap { $0 }
}

/// Standard windows of one app (other Spaces' windows are not listed by macOS).
func standardWindows(_ app: AXUIElement) -> [AXUIElement] {
    (axValue(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).filter {
        axString($0, kAXRoleAttribute) == kAXWindowRole && axString($0, kAXSubroleAttribute) == kAXStandardWindowSubrole
    }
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

/// Eligible apps ranked by their topmost on-screen window (0 = frontmost). Fast: no Accessibility calls.
func stackingRank() -> [pid_t: Int] {
    let eligible = Set(eligibleApps().map { $0.processIdentifier })
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var rank: [pid_t: Int] = [:]
    for (i, w) in info.enumerated() where (w[kCGWindowLayer as String] as? Int) == 0 {
        if let p = w[kCGWindowOwnerPID as String] as? pid_t, eligible.contains(p), rank[p] == nil { rank[p] = i }
    }
    return rank
}

func sortFrontToBack(_ ws: [AXUIElement], _ rank: [pid_t: Int]) -> [AXUIElement] {
    ws.enumerated().sorted { a, b in
        let ra = rank[pid(of: a.element)] ?? Int.max, rb = rank[pid(of: b.element)] ?? Int.max
        return ra != rb ? ra < rb : a.offset < b.offset
    }.map { $0.element }
}

func leaveFullScreen() {
    let fs = perApp(only: Set(stackingRank().keys)) { standardWindows($0).filter { axBool($0, "AXFullScreen") == true } }
    guard !fs.isEmpty else { return }
    log("leaving full screen: \(fs.count) window(s)")
    DispatchQueue.concurrentPerform(iterations: fs.count) { _ = axSet(fs[$0], "AXFullScreen", false) }
    // Continue as soon as every window is out of full screen and can be minimized (poll, no fixed wait).
    let deadline = Date().addingTimeInterval(2.5)
    while Date() < deadline {
        if fs.allSatisfy({ axBool($0, "AXFullScreen") == false && canMinimize($0) }) { break }
        Thread.sleep(forTimeInterval: 0.04)
    }
}

/// One concurrent sweep: every app minimizes its own visible windows right away.
func minimizeSweep(_ pids: Set<pid_t>) -> [AXUIElement] {
    perApp(only: pids) { app in
        standardWindows(app).filter { axBool($0, kAXMinimizedAttribute) == false && canMinimize($0) && minimize($0) }
    }
}

func minimizeAllVisible() -> Int {
    let rank = stackingRank()                              // stacking order BEFORE we change anything
    guard !rank.isEmpty else { return 0 }                  // nothing on screen
    // Make Finder the active app first: otherwise macOS hands focus to another app, and some apps
    // (Electron ones) re-open their window when they get activated.
    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.finder" {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
        Thread.sleep(forTimeInterval: 0.08)
    }
    var newly = minimizeSweep(Set(rank.keys))
    guard !newly.isEmpty else { return 0 }
    // Some apps pop their window back up a moment later (e.g. when they get activated). Watch for that
    // briefly using the cheap on-screen list and minimize such windows again. A new click cancels this.
    var quiet = 0.0
    while quiet < 0.7 && !tailCancelled() {
        Thread.sleep(forTimeInterval: 0.08)
        let onScreen = Set(stackingRank().keys)
        if onScreen.isEmpty { quiet += 0.08; continue }
        let more = minimizeSweep(onScreen)
        if more.isEmpty { quiet += 0.08 } else { newly += more; quiet = 0; log("straggler(s): \(more.count)") }
    }
    let sorted = sortFrontToBack(newly, rank)              // windows minimized now were in front of older ones
    minimizedByUs = sorted + minimizedByUs.filter { old in !sorted.contains(where: { CFEqual($0, old) }) }
    return newly.count
}

func restoreMinimized() {
    let remembered = minimizedByUs
    minimizedByUs.removeAll()
    // 1. Everything comes back at the same time (closed windows simply fail and are dropped).
    var ok = [Bool](repeating: false, count: remembered.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: remembered.count) { i in
        let r = axSet(remembered[i], kAXMinimizedAttribute, false)
        lock.lock(); ok[i] = r; lock.unlock()
    }
    let alive = remembered.enumerated().filter { ok[$0.offset] }.map { $0.element }
    guard !alive.isEmpty else { return }
    // 2. Re-stack: activate apps back to front, the one that was in front last.
    //    (Let the un-minimize animations land first, otherwise a late one jumps in front.)
    Thread.sleep(forTimeInterval: 0.2)
    var pids: [pid_t] = []                                 // front to back
    for w in alive where !pids.contains(pid(of: w)) { pids.append(pid(of: w)) }
    let top = frontPID.flatMap { pids.contains($0) ? $0 : nil } ?? pids.first!
    let order = pids.filter { $0 != top }.reversed() + [top]
    for p in order {
        // AXFrontmost is more reliable than NSRunningApplication.activate(), which macOS 14+ may ignore
        // when the caller is not the active app.
        _ = axSet(AXUIElementCreateApplication(p), kAXFrontmostAttribute, true)
        Thread.sleep(forTimeInterval: 0.03)
    }
    if let w = alive.first(where: { pid(of: $0) == top }) { AXUIElementPerformAction(w, kAXRaiseAction as CFString) }
    log("restored \(alive.count) window(s) of \(order.count) app(s)")
}

func showDesktop() {
    guard ensureAccessibility(prompt: true) else {
        print("Accessibility permission missing: System Settings > Privacy & Security > Accessibility")
        return
    }
    guard pendingClicks < 2 else { return }                // ignore click spam beyond one queued click
    pendingClicks += 1
    setCancel(true)                                        // stop a previous click's straggler watch
    let front = NSWorkspace.shared.frontmostApplication
    axQueue.async {
        defer { DispatchQueue.main.async { pendingClicks -= 1 } }
        setCancel(false)
        let t0 = Date()
        leaveFullScreen()
        let n = minimizeAllVisible()
        if n == 0 { restoreMinimized() }                   // nothing left on screen -> bring them back
        else if let f = front, f.bundleIdentifier != "com.apple.finder" { frontPID = f.processIdentifier }
        log(String(format: "%@ %d window(s) in %.2fs", n == 0 ? "restore:" : "minimized", n, Date().timeIntervalSince(t0)))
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
