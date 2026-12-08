import AppKit
import ApplicationServices
import Carbon
import os

private let log = Logger(subsystem: "com.niklas.inputsimulator", category: "menubar")

private let kDelayKey      = "typingDelayMs"
private let kStartDelayKey = "startDelayMs"
private let kRdpModeKey    = "windowsRdpMode" // legacy, only read for migration
private let kTargetKey     = "targetSystem"
private let kChunkKey      = "chunkSize" // legacy, only read for migration
private let kMigratedKey   = "perTargetSettingsMigrated"

// Typing speed and block size are stored per target system: the two systems have
// measured throughput ceilings an order of magnitude apart (see CLAUDE.md), so a single
// global value means re-tuning by hand on every switch — and forgetting it looks exactly
// like the dropped-character bug.
private func delayKey(_ t: TargetSystem) -> String { "typingDelayMs.\(t.rawValue)" }
private func chunkKey(_ t: TargetSystem) -> String { "chunkSize.\(t.rawValue)" }

private func defaultDelay(_ t: TargetSystem) -> Int {
    switch t {
    case .macOS:      return 5 // ~200 chars/s, the measured ceiling of the Windows App
    case .rdpBrowser: return 1
    }
}

private func defaultChunk(_ t: TargetSystem) -> Int {
    switch t {
    case .macOS:      return 50
    case .rdpBrowser: return 1 // no effect in this mode — that path needs one key code per character
    }
}

private struct Speed {
    let label: String
    let ms: Int
}

private let speeds: [Speed] = [
    Speed(label: "Slow (100 ms)",  ms: 100),
    Speed(label: "Normal (40 ms)", ms: 40),
    Speed(label: "Fast (15 ms)",   ms: 15),
    Speed(label: "Turbo (0 ms)",   ms: 0),
]

private let startDelays: [Speed] = [
    Speed(label: "100 ms", ms: 100),
    Speed(label: "300 ms", ms: 300),
    Speed(label: "500 ms", ms: 500),
    Speed(label: "750 ms", ms: 750),
]

// How many characters go into one Unicode key event. 1 reproduces the original
// one-event-per-character behaviour; larger blocks trade granularity for speed.
private let chunkSizes: [Speed] = [
    Speed(label: "1 (einzeln)", ms: 1),
    Speed(label: "5",           ms: 5),
    Speed(label: "20",          ms: 20),
    Speed(label: "50",          ms: 50),
]

private let symbols: [(title: String, char: String)] = [
    ("[ bracket",   "["),
    ("] bracket",   "]"),
    ("{ brace",     "{"),
    ("} brace",     "}"),
    ("\\ backslash", "\\"),
    ("| pipe",      "|"),
    ("~ tilde",     "~"),
]


private func currentDelay() -> Int {
    let target = currentTarget()
    let key = delayKey(target)
    // 0 is a valid custom value; only fall back to the default when the key was never set
    guard UserDefaults.standard.object(forKey: key) != nil else { return defaultDelay(target) }
    return max(0, UserDefaults.standard.integer(forKey: key))
}

private func currentStartDelay() -> Int {
    let stored = UserDefaults.standard.integer(forKey: kStartDelayKey)
    return stored > 0 ? stored : 300
}

private let targets: [TargetSystem] = [.macOS, .rdpBrowser]

private func currentChunkSize() -> Int {
    let target = currentTarget()
    let stored = UserDefaults.standard.integer(forKey: chunkKey(target))
    return stored > 0 ? stored : defaultChunk(target)
}

// Carries the old global values over to the target that was active when they were tuned,
// and gives the other target its default rather than a value measured for the wrong system.
private func migratePerTargetSettings() {
    let d = UserDefaults.standard
    guard !d.bool(forKey: kMigratedKey) else { return }
    let active = currentTarget()
    let hadDelay = d.object(forKey: kDelayKey) != nil
    let hadChunk = d.object(forKey: kChunkKey) != nil

    for t in targets {
        if d.object(forKey: delayKey(t)) == nil {
            d.set(t == active && hadDelay ? max(0, d.integer(forKey: kDelayKey)) : defaultDelay(t), forKey: delayKey(t))
        }
        if d.object(forKey: chunkKey(t)) == nil {
            d.set(t == active && hadChunk ? max(1, d.integer(forKey: kChunkKey)) : defaultChunk(t), forKey: chunkKey(t))
        }
    }
    d.set(true, forKey: kMigratedKey)
    flog("Migrated settings to per-target keys (active: \(active.label))")
}

private func currentTarget() -> TargetSystem {
    // Migration: installations that only ever saw the old boolean keep their setting.
    guard UserDefaults.standard.object(forKey: kTargetKey) != nil else {
        return UserDefaults.standard.bool(forKey: kRdpModeKey) ? .rdpBrowser : .macOS
    }
    return TargetSystem(rawValue: UserDefaults.standard.integer(forKey: kTargetKey)) ?? .macOS
}

// Auto-stop: keystrokes are posted to whatever has focus, not to a specific window. When the
// target window closes mid-paste (RDP session dropped, browser window closed, Windows App
// quit), the rest of the text pours into whatever comes to the front next — wrong input,
// deletions, triggered shortcuts. The watchdog pins the app and the window that had focus
// when typing started and cancels the run as soon as either is gone or loses focus.
//
// Window identity comes from the Accessibility API (the app already has that permission),
// not from CGWindowList: AX ignores autocomplete popups and tooltips, and sheets do not
// change the focused window, so ordinary use does not trip it.
private final class TargetWatchdog {
    private let pid: pid_t
    private let appName: String
    private let appElement: AXUIElement
    private let window: AXUIElement?
    private var timer: Timer?

    // Must be called on the main thread, at the moment typing starts.
    init?() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        pid = app.processIdentifier
        appName = app.localizedName ?? "pid \(pid)"
        appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.05)

        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &value) == .success,
           let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
            window = (value as! AXUIElement)
        } else {
            window = nil
        }
        flog("Watchdog armed: app=\(appName), window=\(window == nil ? "unknown (app-only check)" : "pinned")")
    }

    func start(onLost: @escaping (String) -> Void) {
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self, let reason = self.lostReason() else { return }
            timer.invalidate()
            onLost(reason)
        }
        // .common keeps it firing while the status-bar menu is open.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    // nil while the target is still in front; otherwise why typing has to stop.
    private func lostReason() -> String? {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return "no frontmost application"
        }
        guard front.processIdentifier == pid else {
            return "\(appName) lost focus to \(front.localizedName ?? "another app")"
        }
        guard let window else { return nil }

        // A destroyed window answers every query with invalidUIElement.
        var role: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role) == .invalidUIElement {
            return "target window of \(appName) was closed"
        }

        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &value) {
        case .success:
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return CFEqual(value, window) ? nil : "another window of \(appName) took focus"
        case .noValue:
            return "\(appName) has no focused window any more"
        default:
            // App busy (cannotComplete / timeout) — a transient AX hiccup, not a closed window.
            return nil
        }
    }
}

class MenuBarController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var hotkeyManager: HotkeyManager?
    private var speedItems: [NSMenuItem] = []
    private var customSpeedItem: NSMenuItem?
    private var startDelayItems: [NSMenuItem] = []
    private var targetItems: [NSMenuItem] = []
    private var chunkItems: [NSMenuItem] = []

    private var currentToken: CancellationToken?
    private var escMonitor: Any?
    private var watchdog: TargetWatchdog?

    override init() {
        super.init()
        migratePerTargetSettings()
        setupButton()
        setupMenu()
        hotkeyManager = HotkeyManager(onTrigger: { [weak self] in self?.pasteViaTyping() })
    }

    private func setupButton() {
        statusItem.button?.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Input Simulator")
    }

    private func setupMenu() {
        let menu = NSMenu()

        let pasteItem = NSMenuItem(title: "Paste via Typing  ⌃⌥⌘V", action: #selector(pasteViaTyping), keyEquivalent: "")
        pasteItem.target = self
        menu.addItem(pasteItem)

        menu.addItem(.separator())

        for s in symbols {
            let item = NSMenuItem(title: s.title, action: #selector(insertSymbol(_:)), keyEquivalent: "")
            item.representedObject = s.char
            item.target = self
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let targetSubmenu = NSMenu()
        let activeTarget = currentTarget()
        for t in targets {
            let item = NSMenuItem(title: t.label, action: #selector(setTarget(_:)), keyEquivalent: "")
            item.target = self
            item.tag = t.rawValue
            item.state = t == activeTarget ? .on : .off
            targetSubmenu.addItem(item)
            targetItems.append(item)
        }
        let targetItem = NSMenuItem(title: "Zielsystem", action: nil, keyEquivalent: "")
        targetItem.submenu = targetSubmenu
        menu.addItem(targetItem)

        menu.addItem(.separator())

        let speedSubmenu = NSMenu()
        for speed in speeds {
            let item = NSMenuItem(title: speed.label, action: #selector(setSpeed(_:)), keyEquivalent: "")
            item.target = self
            item.tag = speed.ms
            speedSubmenu.addItem(item)
            speedItems.append(item)
        }
        speedSubmenu.addItem(.separator())
        let customItem = NSMenuItem(title: "Custom…", action: #selector(setCustomSpeed), keyEquivalent: "")
        customItem.target = self
        speedSubmenu.addItem(customItem)
        customSpeedItem = customItem
        updateSpeedCheckmarks()
        let speedItem = NSMenuItem(title: "Typing Speed", action: nil, keyEquivalent: "")
        speedItem.submenu = speedSubmenu
        menu.addItem(speedItem)

        let startDelaySubmenu = NSMenu()
        let startDelay = currentStartDelay()
        for sd in startDelays {
            let item = NSMenuItem(title: sd.label, action: #selector(setStartDelay(_:)), keyEquivalent: "")
            item.target = self
            item.tag = sd.ms
            item.state = sd.ms == startDelay ? .on : .off
            startDelaySubmenu.addItem(item)
            startDelayItems.append(item)
        }
        let startDelayItem = NSMenuItem(title: "Start Delay", action: nil, keyEquivalent: "")
        startDelayItem.submenu = startDelaySubmenu
        menu.addItem(startDelayItem)

        let chunkSubmenu = NSMenu()
        let hint = NSMenuItem(title: "Nur für macOS / Windows App", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        chunkSubmenu.addItem(hint)
        chunkSubmenu.addItem(.separator())
        for c in chunkSizes {
            let item = NSMenuItem(title: c.label, action: #selector(setChunkSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = c.ms
            chunkSubmenu.addItem(item)
            chunkItems.append(item)
        }
        updateChunkCheckmarks()
        let chunkItem = NSMenuItem(title: "Blockgröße", action: nil, keyEquivalent: "")
        chunkItem.submenu = chunkSubmenu
        menu.addItem(chunkItem)

        menu.addItem(.separator())

        let statusMenuItem = NSMenuItem(title: "Status…", action: #selector(showStatus), keyEquivalent: "")
        statusMenuItem.target = self
        menu.addItem(statusMenuItem)


        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        statusItem.menu = menu
    }

    @objc private func pasteViaTyping() {
        guard currentToken == nil else {
            flog("Paste triggered but already typing — ignored")
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            flog("Paste triggered but clipboard is empty or non-text")
            return
        }
        let delay = currentDelay()
        let startDelay = currentStartDelay()
        flog("Paste triggered: \(text.count) chars, startDelay=\(startDelay)ms, typingDelay=\(delay)ms")

        let token = CancellationToken()
        currentToken = token
        registerEscape()

        statusItem.button?.image = NSImage(systemSymbolName: "keyboard.fill", accessibilityDescription: "Typing… (ESC to cancel)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            flog("Start delay: sleeping \(startDelay)ms")
            Thread.sleep(forTimeInterval: Double(startDelay) / 1000.0)
            // Pin the target only now: the start delay is when the user clicks into it.
            DispatchQueue.main.sync { self?.armWatchdog(token: token) }
            flog("Start delay done, handing off to KeyboardSimulator")
            KeyboardSimulator.type(text, delayMs: delay, token: token,
                                   target: currentTarget(), chunkSize: currentChunkSize())
            DispatchQueue.main.async {
                self?.finishTyping(token)
            }
        }
    }

    private func armWatchdog(token: CancellationToken) {
        guard currentToken === token, !token.isCancelled else { return }
        guard let dog = TargetWatchdog() else {
            flog("Watchdog: no frontmost application at start — typing without auto-stop")
            return
        }
        watchdog = dog
        dog.start { reason in
            guard !token.isCancelled else { return }
            flog("Auto-stop: \(reason) — cancelling typing")
            token.cancel()
            NSSound.beep()
        }
    }

    // Only the session that owns `token` may reset state: ESC ends a session right away while
    // its typing thread is still winding down, and that thread's own call must not clobber a
    // new session started in between.
    private func finishTyping(_ token: CancellationToken) {
        guard currentToken === token else { return }
        flog("Typing session ended, resetting state")
        watchdog?.stop()
        watchdog = nil
        unregisterEscape()
        currentToken = nil
        statusItem.button?.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Input Simulator")
    }

    private func registerEscape() {
        // NSEvent global monitor sees all key events regardless of which app is focused —
        // more reliable than RegisterEventHotKey for plain ESC, which browsers intercept first.
        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == UInt16(kVK_Escape) {
                flog("ESC detected — cancelling typing")
                guard let token = self?.currentToken else { return }
                token.cancel()
                DispatchQueue.main.async { self?.finishTyping(token) }
            }
        }
    }

    private func unregisterEscape() {
        if let monitor = escMonitor {
            NSEvent.removeMonitor(monitor)
            escMonitor = nil
        }
    }

    private func updateChunkCheckmarks() {
        let chunk = currentChunkSize()
        chunkItems.forEach { $0.state = $0.tag == chunk ? .on : .off }
    }

    @objc private func setChunkSize(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: chunkKey(currentTarget()))
        updateChunkCheckmarks()
        flog("Blockgröße (\(currentTarget().label)): \(sender.tag)")
    }

    @objc private func setTarget(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: kTargetKey)
        targetItems.forEach { $0.state = $0.tag == sender.tag ? .on : .off }
        // Speed and block size belong to the target, so the checkmarks move with it.
        updateSpeedCheckmarks()
        updateChunkCheckmarks()
        flog("Zielsystem: \(currentTarget().label), \(currentDelay()) ms, Block \(currentChunkSize())")
    }

    @objc private func insertSymbol(_ sender: NSMenuItem) {
        guard let char = (sender.representedObject as? String)?.first else { return }
        let startDelay = currentStartDelay()
        let target = currentTarget()
        flog("Insert '\(char)' — target: \(target.label)")
        DispatchQueue.global(qos: .userInitiated).async {
            Thread.sleep(forTimeInterval: Double(startDelay) / 1000.0)
            switch target {
            case .macOS:      KeyboardSimulator.typeViaCharMap(char)
            case .rdpBrowser: KeyboardSimulator.typeSymbol(char)
            }
        }
    }

    @objc private func showStatus() {
        let trusted = AXIsProcessTrusted()
        let clip = NSPasteboard.general.string(forType: .string)

        var lines: [String] = []
        lines.append(trusted ? "✅ Accessibility: granted" : "❌ Accessibility: NOT granted — relaunch after granting in System Settings → Privacy & Security → Accessibility")
        lines.append("🖥  Zielsystem: \(currentTarget().label)")
        let chunk = currentChunkSize()
        lines.append("📦 Blockgröße: \(chunk == 1 ? "einzeln" : "\(chunk) Zeichen pro Ereignis")\(currentTarget() == .macOS ? "" : " (in diesem Zielsystem ohne Wirkung)")")
        lines.append("⏱  Tempo: \(currentDelay()) ms pro Zeichen — gilt nur für \(currentTarget().label)")
        if let text = clip {
            let preview = text.prefix(60).replacingOccurrences(of: "\n", with: "↵")
            lines.append("📋 Clipboard (\(text.count) chars): \"\(preview)\(text.count > 60 ? "…" : "")\"")
        } else {
            lines.append("📋 Clipboard: empty or non-text")
        }

        let alert = NSAlert()
        alert.messageText = "Input Simulator Status"
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func updateSpeedCheckmarks() {
        let delay = currentDelay()
        let isPreset = speeds.contains { $0.ms == delay }
        speedItems.forEach { $0.state = $0.tag == delay ? .on : .off }
        if isPreset {
            customSpeedItem?.title = "Custom…"
            customSpeedItem?.state = .off
        } else {
            customSpeedItem?.title = "Custom (\(delay) ms)"
            customSpeedItem?.state = .on
        }
    }

    @objc private func setSpeed(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: delayKey(currentTarget()))
        updateSpeedCheckmarks()
    }

    @objc private func setCustomSpeed() {
        let alert = NSAlert()
        alert.messageText = "Custom Typing Speed"
        alert.informativeText = "Delay between keystrokes in milliseconds (0 = no pause):"
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        input.stringValue = "\(currentDelay())"
        input.alignment = .right
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let raw = input.stringValue.trimmingCharacters(in: .whitespaces)
        guard let value = Int(raw), value >= 0 else { return }
        UserDefaults.standard.set(value, forKey: delayKey(currentTarget()))
        flog("Custom typing speed set: \(value) ms (\(currentTarget().label))")
        updateSpeedCheckmarks()
    }

    @objc private func setStartDelay(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: kStartDelayKey)
        startDelayItems.forEach { $0.state = $0.tag == sender.tag ? .on : .off }
    }
}
