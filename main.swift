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

// MARK: - Show desktop: minimize every window via the Accessibility API
// Needs the Accessibility permission. Windows we minimized are remembered so the
// next click restores exactly those (and not ones the user had minimized already).
var minimizedByUs: [AXUIElement] = []

func ensureAccessibility(prompt: Bool) -> Bool {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
    return AXIsProcessTrustedWithOptions(opts)
}

func setMinimized(_ w: AXUIElement, _ value: Bool) -> Bool {
    AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, value as CFBoolean) == .success
}

func showDesktop() {
    guard ensureAccessibility(prompt: true) else {
        print("Accessibility permission missing: System Settings > Privacy & Security > Accessibility")
        return
    }
    if !minimizedByUs.isEmpty {                       // restore
        for w in minimizedByUs { _ = setMinimized(w, false) }
        minimizedByUs.removeAll()
        return
    }
    let me = ProcessInfo.processInfo.processIdentifier
    for app in NSWorkspace.shared.runningApplications
    where app.activationPolicy == .regular && app.processIdentifier != me && !app.isHidden {
        let el = AXUIElementCreateApplication(app.processIdentifier)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &ref) == .success,
              let wins = ref as? [AXUIElement] else { continue }
        for w in wins {
            var m: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &m)
            if (m as? Bool) == true { continue }      // already minimized, leave alone
            if setMinimized(w, true) { minimizedByUs.append(w) }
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
