import AppKit
import Combine
import KeyrayCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// `PRIVACY.md` at the commit that added it. A blob URL keeps working after the release branch is deleted.
    static let privacyPolicyURL = URL(string: "https://github.com/s3onghyun/keyray/blob/0618710d75c9b99bd388416d534d693bd9550dcd/PRIVACY.md")!

    private let store = SettingsStore()
    private var overlay: OverlayController!
    private var keycaps: KeycapHUD!
    private var keyTap: KeyTap!
    private var hotKeys: HotKeys!
    private var statusItem: NSStatusItem!
    private var monitors: [Any] = []
    private var cancellables: Set<AnyCancellable> = []
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var lastKeycapMode = KeycapMode.shortcutsOnly
    private var permissionPoll: Timer?
    private var announceLimiter = RateLimiter()

    /// Reasons the overlays are hidden right now; they show only when this is empty.
    private enum HideReason: Hashable { case switchedOff, permissionPrompt, systemUI }
    private var hideReasons: Set<HideReason> = []

    /// Frontmost apps that put up permission or password UI. Clicks on such UI can be refused
    /// while another app's window floats above it, so the overlays step aside.
    private static let systemUIBundles: Set<String> = [
        "com.apple.systempreferences", "com.apple.Settings", "com.apple.SecurityAgent",
        "com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent",
    ]

    private var settings: AppSettings { store.settings }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let sandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        Log.app.notice("launch: sandboxed=\(sandboxed) bundle=\(Bundle.main.bundleIdentifier ?? "-", privacy: .public) pid=\(ProcessInfo.processInfo.processIdentifier)")
        // Inside the App Sandbox the home directory is the app's container.
        Log.app.notice("home: \(NSHomeDirectory().replacingOccurrences(of: "/Users/\(NSUserName())", with: "~"), privacy: .public)")

        overlay = OverlayController(settings: settings)
        overlay.onInkAutoRelease = { [weak self] in self?.setInk(false) }
        keycaps = KeycapHUD(settings: settings)
        keycaps.onMoved = { [weak self] p in self?.store.settings.keycapPosition = p }
        keyTap = KeyTap { [weak self] stroke, isRepeat in self?.keycaps.record(stroke, isRepeat: isRepeat) }
        hotKeys = HotKeys { [weak self] in self?.perform($0) }
        for s in AppShortcut.permanent { hotKeys.register(s) }
        Log.app.notice("hotkeys registered: \(self.hotKeys.registered.map(\.rawValue).joined(separator: ","), privacy: .public)")

        setUpStatusItem()

        store.$settings.dropFirst().sink { [weak self] s in
            // @Published fires before the value is stored; apply on the next turn.
            DispatchQueue.main.async { self?.settingsChanged(s) }
        }.store(in: &cancellables)

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.overlay.rebuildWindows() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let id = app?.bundleIdentifier
            MainActor.assumeIsolated { self?.frontmostChanged(id) }
        }

        // Agent announcements from `keyray show|caption|mcp` (see CLI.swift).
        DistributedNotificationCenter.default().addObserver(forName: .init(Announcement.notificationName),
                                                            object: nil, queue: .main) { [weak self] note in
            let json = note.object as? String
            MainActor.assumeIsolated { if let json, let a = Announcement(json: json) { self?.announce(a) } }
        }

        if !settings.enabled { hideReasons.insert(.switchedOff) }
        if settings.keycapMode != .off { lastKeycapMode = settings.keycapMode; startKeycaps(prompt: false) }
        frontmostChanged(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        updateVisibility()

        // First launch: Hotaru waves hello once.
        if !settings.greeted && settings.theme == .hotaru && settings.enabled {
            Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.overlay.greet()
                    self?.store.settings.greeted = true
                }
            }
        }
        // Demo and testing: `--preview-keycaps <bundle-id> [delay-seconds]` plays the keycap and
        // Shortcut Subtitles preview for that app's dictionary, without Input Monitoring.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--preview-keycaps"), i + 1 < args.count {
            let app = args[i + 1]
            let delay = i + 2 < args.count ? Double(args[i + 2]) ?? 2 : 2
            Log.app.notice("preview keycaps for \(app, privacy: .public) in \(delay)s")
            Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.keycaps.preview(bundleID: app) }
            }
        }
        // Testing: `--import-keybindings <path>` imports a keybindings.json the sandbox can already
        // read (inside the app's container); people use "Import VS Code keybindings…".
        if let i = args.firstIndex(of: "--import-keybindings"), i + 1 < args.count {
            importVSCodeKeybindings(from: URL(fileURLWithPath: args[i + 1]), showSummary: false)
        }
        // Setup: `--ask-input-monitoring` turns keycaps on (shortcuts only unless already set) and
        // does what the onboarding window's "Ask macOS" button does.
        if args.contains("--ask-input-monitoring") && !KeyTap.hasPermission {
            if settings.keycapMode == .off { store.settings.keycapMode = .shortcutsOnly }
            Log.app.notice("asking for Input Monitoring (launch argument)")
            showOnboarding()
            requestInputMonitoring()
        }
    }

    /// `keyray://show?keys=…&caption=…&source=…` and `keyray://caption?text=…`.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let a = Announcement(url: url) { announce(a) } else { Log.app.notice("ignored URL with an unknown form") }
        }
    }

    private func announce(_ a: Announcement) {
        guard settings.agentAnnouncements else { return }
        guard announceLimiter.allow(now: CACurrentMediaTime()) else {
            Log.app.notice("announcement dropped by the rate limit")
            return
        }
        Log.app.notice("announcement from \(a.source, privacy: .public)")
        keycaps?.announce(a)
    }

    // MARK: Input

    /// Clicks and drags from every app (global monitor), and events sent to this app (local
    /// monitor). NSEvent's global monitor needs no permission for mouse events (only key events
    /// require Accessibility), so this works in the sandbox as is.
    ///
    /// Plain moves normally come through the local monitor: the overlay covers every display, so
    /// the window server sends each move to it (with no `window`, and the window number of the app
    /// underneath) even though it is click-through. Moves over our own windows arrive there too,
    /// with their `window`. Global moves are only a backup for when the overlay gets none, such as
    /// while another app tracks a menu (`PointerSources`), so a move is still drawn once.
    private func installMouseMonitors() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                           .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                                           .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        // Global moves only fill in while the overlay gets none (another app's menu tracking).
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.overlay.handle(e, fromGlobalMonitor: true) }
        }) { monitors.append(global) }
        // Everything sent to this app: moves over the overlay, everything on it while ink mode
        // holds the mouse, and our own Settings, onboarding and menu windows, which the global
        // monitor never sees.
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.overlay.handle(e) }
            return e
        }) { monitors.append(local) }
        Log.app.notice("mouse monitors installed: \(self.monitors.count)")
    }

    /// While everything is hidden the app stops receiving mouse events altogether.
    private func removeMouseMonitors() {
        guard !monitors.isEmpty else { return }
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors.removeAll()
        Log.app.notice("mouse monitors removed")
    }

    private func perform(_ shortcut: AppShortcut) {
        Log.app.notice("hotkey \(shortcut.rawValue, privacy: .public)")
        switch shortcut {
        case .toggleOverlays: store.settings.enabled.toggle()
        case .toggleLaser: setLaser(!overlay.laserOn)
        case .toggleInk: setInk(!overlay.inkArmed)
        case .toggleKeycaps: toggleKeycaps()
        case .pen: selectTool(.pen)
        case .arrow: selectTool(.arrow)
        case .highlighter: selectTool(.highlighter)
        case .clearInk: overlay.clearInk()
        case .exitInk: setInk(false)
        }
    }

    private func setLaser(_ on: Bool) {
        if on && !settings.enabled { store.settings.enabled = true }
        overlay.laserOn = on
        refreshStatusIcon()
    }

    private func setInk(_ on: Bool) {
        if on && !settings.enabled { store.settings.enabled = true }
        overlay.inkArmed = on
        // Esc leaves ink mode, but only while it is armed; otherwise Esc belongs to the frontmost app.
        if on { hotKeys.register(.exitInk) } else { hotKeys.unregister(.exitInk) }
        refreshStatusIcon()
    }

    private func selectTool(_ tool: InkTool) {
        store.settings.inkTool = tool
        setInk(true)
    }

    // MARK: AppSettings and visibility

    private func settingsChanged(_ s: AppSettings) {
        overlay.apply(s)
        keycaps.apply(s)
        if s.enabled { hideReasons.remove(.switchedOff) } else { hideReasons.insert(.switchedOff) }
        if s.keycapMode == .off {
            keyTap.stop()
        } else {
            lastKeycapMode = s.keycapMode
            if keyTap.state != .running { startKeycaps(prompt: false) }
        }
        if !s.hideWhileSystemSettingsFrontmost { hideReasons.remove(.systemUI) }
        updateVisibility()
        refreshStatusIcon()
    }

    private func updateVisibility() {
        let show = hideReasons.isEmpty
        if !show && overlay.inkArmed { setInk(false) }
        if show { installMouseMonitors() } else { removeMouseMonitors() }
        overlay.setVisible(show)
        keycaps.setSuppressed(!show)
    }

    private func frontmostChanged(_ bundleID: String?) {
        guard let bundleID else { return }
        let system = settings.hideWhileSystemSettingsFrontmost && Self.systemUIBundles.contains(bundleID)
        let had = hideReasons.contains(.systemUI)
        if system { hideReasons.insert(.systemUI) } else { hideReasons.remove(.systemUI) }
        if had != system {
            Log.app.notice("frontmost \(bundleID, privacy: .public): overlays \(system ? "hidden for system UI" : "restored", privacy: .public)")
            updateVisibility()
        }
    }

    // MARK: Keycaps and Input Monitoring

    private func toggleKeycaps() {
        store.settings.keycapMode = settings.keycapMode == .off ? lastKeycapMode : .off
        if settings.keycapMode != .off && keyTap.state != .running { showOnboarding() }
    }

    private func startKeycaps(prompt: Bool) {
        let state = keyTap.start()
        Log.keys.notice("keycaps start -> \(String(describing: state), privacy: .public)")
        if state == .needsPermission && prompt { showOnboarding() }
        rebuildMenu()
    }

    /// Asks macOS for Input Monitoring with every overlay hidden, so nothing floats over the prompt.
    private func requestInputMonitoring() {
        hideReasons.insert(.permissionPrompt)
        updateVisibility()
        let granted = KeyTap.requestPermission()
        if granted {
            endPermissionWait()
            return
        }
        // Poll briefly for the grant; give the screen back after 30 s either way.
        let started = Date()
        permissionPoll?.invalidate()
        permissionPoll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if KeyTap.hasPermission || Date().timeIntervalSince(started) > 30 { self.endPermissionWait() }
            }
        }
    }

    private func endPermissionWait() {
        permissionPoll?.invalidate()
        permissionPoll = nil
        hideReasons.remove(.permissionPrompt)
        updateVisibility()
        if settings.keycapMode == .off { store.settings.keycapMode = lastKeycapMode }
        startKeycaps(prompt: false)
        if keyTap.state == .running { onboardingWindow?.close() }
        refreshOnboarding()
    }

    private func showOnboarding() {
        if onboardingWindow == nil {
            let view = OnboardingView(
                status: { [weak self] in self?.keycapStatusText ?? "" },
                request: { [weak self] in self?.requestInputMonitoring() },
                openSettings: { [weak self] in self?.openInputMonitoringSettings() },
                retry: { [weak self] in self?.startKeycaps(prompt: false); self?.refreshOnboarding() })
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.title = String(localized: "Keycaps need Input Monitoring")
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            onboardingWindow = w
        }
        refreshOnboarding()
        if let w = onboardingWindow, let size = w.contentViewController?.view.fittingSize { w.setContentSize(size) }
        onboardingWindow?.center()
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow?.makeKeyAndOrderFront(nil)
    }

    private func refreshOnboarding() {
        NotificationCenter.default.post(name: .keycapStatusChanged, object: nil)
    }

    private func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    private var keycapStatusText: String {
        switch keyTap.state {
        case .running: String(localized: "Keycaps are on (listen-only, Input Monitoring granted).")
        case .needsPermission: String(localized: "Input Monitoring is not granted yet.")
        case .tapFailed: String(localized: "Input Monitoring looks granted, but the key tap could not start. Quit and reopen the app.")
        case .stopped: KeyTap.hasPermission ? String(localized: "Input Monitoring is granted. Keycaps are off.") : String(localized: "Input Monitoring is not granted yet.")
        }
    }

    // MARK: VS Code keybindings

    /// Lets the user pick their keybindings.json; the sandbox can read only a file they choose.
    private func chooseVSCodeKeybindings() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import VS Code keybindings")
        panel.message = String(localized: "Choose your keybindings.json. VS Code keeps it in ~/Library/Application Support/Code/User.")
        panel.prompt = String(localized: "Import")
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        // Inside the sandbox NSHomeDirectory() is the container; start in the real home's VS Code folder.
        if let home = getpwuid(getuid()).map({ String(cString: $0.pointee.pw_dir) }) {
            panel.directoryURL = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/Code/User")
        }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importVSCodeKeybindings(from: url, showSummary: true)
    }

    private func importVSCodeKeybindings(from url: URL, showSummary: Bool) {
        let message: String
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let (imported, summary) = try VSCodeKeybindings.parse(text, fileName: url.lastPathComponent)
            store.settings.vscodeKeybindings = imported
            Log.keys.notice("imported \(summary.imported) keybindings from \(url.lastPathComponent, privacy: .public): removed \(summary.removedDefaults), context \(summary.contextDependent), chords \(summary.chords), unreadable \(summary.unreadable)")
            var lines = [String(localized: "Imported \(summary.imported) shortcuts. VS Code subtitles now use your names for them.")]
            if summary.removedDefaults > 0 { lines.append(String(localized: "\(summary.removedDefaults) defaults you removed show no subtitle.")) }
            if summary.contextDependent > 0 {
                lines.append(String(localized: "\(summary.contextDependent) keys do different things depending on where you are (\"when\"), so they show no subtitle."))
            }
            if summary.chords + summary.unreadable > 0 {
                lines.append(String(localized: "Skipped \(summary.chords) two-step chords and \(summary.unreadable) entries that could not be read."))
            }
            message = lines.joined(separator: "\n\n")
        } catch {
            Log.keys.error("keybindings import failed: \(String(describing: error), privacy: .public)")
            message = String(localized: "Keyray could not read \(url.lastPathComponent) as a VS Code keybindings file.")
        }
        guard showSummary else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "VS Code keybindings")
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: Menu

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        refreshStatusIcon()
        rebuildMenu()
        // A full menu bar hides the items that don't fit; log where ours landed and whether it is
        // on screen, now and whenever that changes.
        Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.logStatusItemPlacement() }
        }
        if let window = statusItem.button?.window {
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                   object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.logStatusItemPlacement() }
            }
        }
    }

    private func logStatusItemPlacement() {
        let window = statusItem.button?.window
        let frame = window.map { NSStringFromRect($0.frame) } ?? "none"
        let screen = window?.screen.map { NSStringFromRect($0.frame) } ?? "none"
        let onScreen = window?.occlusionState.contains(.visible) ?? false
        Log.app.notice("status item: visible=\(self.statusItem.isVisible) onScreen=\(onScreen) frame=\(frame, privacy: .public) screen=\(screen, privacy: .public)")
    }

    private func refreshStatusIcon() {
        let name: String
        if !settings.enabled { name = "cursorarrow.slash" }
        else if overlay?.inkArmed == true { name = "pencil.tip" }
        else if overlay?.laserOn == true { name = "light.max" }
        else {
            statusItem?.button?.image = Skin.menuBarImage(theme: settings.theme)
            return
        }
        statusItem?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Keyray")
    }

    func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu() }

    private func rebuildMenu() {
        guard let menu = statusItem?.menu else { return }
        menu.removeAllItems()
        let s = settings

        menu.addItem(item("Overlays On", shortcut: .toggleOverlays, checked: s.enabled) { $0.store.settings.enabled.toggle() })
        menu.addItem(.separator())

        let themes = NSMenuItem(title: String(localized: "Theme"), action: nil, keyEquivalent: "")
        let themeMenu = NSMenu()
        for theme in Theme.offered {
            themeMenu.addItem(item(theme.title, checked: s.theme == theme) { $0.store.settings.theme = theme })
        }
        themes.submenu = themeMenu
        menu.addItem(themes)
        menu.addItem(.separator())

        menu.addItem(header("Cursor"))
        for mode in RingMode.allCases {
            let title = switch mode { case .always: "Ring: always"; case .clickOnly: "Ring: only while clicking"; case .off: "Ring: off" }
            menu.addItem(item(title, checked: s.ringMode == mode, indent: 1) { $0.store.settings.ringMode = mode })
        }
        menu.addItem(item("Click ripples", checked: s.ripplesEnabled, indent: 1) { $0.store.settings.ripplesEnabled.toggle() })
        menu.addItem(item("Laser pointer", shortcut: .toggleLaser, checked: overlay.laserOn, indent: 1) { $0.setLaser(!$0.overlay.laserOn) })

        menu.addItem(header("Draw"))
        menu.addItem(item(overlay.inkArmed ? "Drawing (Esc to stop)" : "Start drawing", shortcut: .toggleInk,
                          checked: overlay.inkArmed, indent: 1) { $0.setInk(!$0.overlay.inkArmed) })
        for (tool, sc) in [(InkTool.pen, AppShortcut.pen), (.arrow, .arrow), (.highlighter, .highlighter)] {
            menu.addItem(item(sc.title, shortcut: sc, checked: s.inkTool == tool, indent: 1) { $0.selectTool(tool) })
        }
        menu.addItem(item("Clear ink", shortcut: .clearInk, indent: 1) { $0.overlay.clearInk() })

        menu.addItem(header("Keycaps"))
        for mode in KeycapMode.allCases {
            let title = switch mode { case .shortcutsOnly: "Shortcuts only"; case .allKeys: "All keys"; case .off: "Off" }
            menu.addItem(item(title, checked: s.keycapMode == mode, indent: 1) { d in
                d.store.settings.keycapMode = mode
                if mode != .off && d.keyTap.state != .running { d.showOnboarding() }
            })
        }
        if s.keycapMode != .off && keyTap.state != .running {
            menu.addItem(item("Set up Input Monitoring…", indent: 1) { $0.showOnboarding() })
        }
        menu.addItem(item("Preview keycaps", indent: 1) { $0.keycaps.preview() })
        let subs = NSMenuItem(title: String(localized: "Preview subtitles for"), action: nil, keyEquivalent: "")
        subs.indentationLevel = 1
        let subsMenu = NSMenu()
        for (id, app) in ShortcutSubtitles.apps.sorted(by: { $0.value.name < $1.value.name }) {
            subsMenu.addItem(item(app.name) { $0.keycaps.preview(bundleID: id) })
        }
        subs.submenu = subsMenu
        menu.addItem(subs)
        menu.addItem(item("Shortcut Subtitles", checked: s.keycapSubtitles, indent: 1) { $0.store.settings.keycapSubtitles.toggle() })
        menu.addItem(item("Import VS Code keybindings…", indent: 1) { $0.chooseVSCodeKeybindings() })
        if let imported = s.vscodeKeybindings {
            menu.addItem(item(String(localized: "Remove imported keybindings (\(imported.bindings.count))"), indent: 1) {
                $0.store.settings.vscodeKeybindings = nil
            })
        }
        menu.addItem(item(keycaps.isPositioning ? "Done moving keycaps" : "Move keycaps…", indent: 1) { d in
            if d.keycaps.isPositioning { d.keycaps.endPositioning() } else { d.keycaps.beginPositioning() }
        })

        menu.addItem(.separator())
        menu.addItem(item("Screen sharing tips…") { $0.showSharingTips() })
        menu.addItem(item("Settings…", key: ",") { $0.showSettings() })
        menu.addItem(item("Privacy Policy") { _ in NSWorkspace.shared.open(Self.privacyPolicyURL) })
        menu.addItem(.separator())
        menu.addItem(item("Quit Keyray", key: "q") { _ in NSApp.terminate(nil) })
    }

    private func header(_ title: String) -> NSMenuItem {
        let title = NSLocalizedString(title, comment: "")
        if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: title) }
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func item(_ title: String, shortcut: AppShortcut? = nil, key: String = "", checked: Bool = false,
                      indent: Int = 0, action: @escaping (AppDelegate) -> Void) -> NSMenuItem {
        // Titles missing from Localizable.strings (app and theme names) pass through unchanged.
        let i = ClosureMenuItem(title: NSLocalizedString(title, comment: ""), keyEquivalent: key) { [weak self] in
            guard let self else { return }
            action(self)
            self.rebuildMenu()
        }
        if let shortcut, let ch = KeyNames.ansiCharacters[shortcut.stroke.keyCode] {
            // Shown for reference; the global hotkey does the work.
            i.keyEquivalent = ch
            i.keyEquivalentModifierMask = [.control, .option, .command]
        }
        i.state = checked ? .on : .off
        i.indentationLevel = indent
        return i
    }

    // MARK: Windows

    private func showSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(store: store)))
            w.title = String(localized: "Settings")
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            settingsWindow = w
        }
        if let w = settingsWindow, let size = w.contentViewController?.view.fittingSize { w.setContentSize(size) }
        settingsWindow?.center()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func showSharingTips() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Make the highlights visible to your audience")
        alert.informativeText = String(localized: """
        Zoom, Google Meet, Teams: share your entire screen ("Desktop", "Entire screen" or "Screen 1"), \
        not a single window or tab. A window share sends only that app's window, so the ring, ripples, \
        laser, ink and keycaps are not in it.

        Keynote and PowerPoint: play the slideshow on the screen you share. If the slideshow runs on a \
        second display, share that display.

        QuickTime and other recorders: record the entire screen; everything shows up in the recording.

        ⌃⌥⌘O turns every overlay off and on at once.
        """)
        alert.addButton(withTitle: String(localized: "OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { handler() }
}

extension Notification.Name {
    static let keycapStatusChanged = Notification.Name("keycapStatusChanged")
}
