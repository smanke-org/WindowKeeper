import AppKit
import Observation

/// Quits WindowKeeper without asking: for quitting itself (installing an update, ending a test).
@MainActor
enum QuitConfirmation {
    private(set) static var confirmed = false

    static func quitNow() {
        confirmed = true
        NSApp.terminate(nil)
    }
}

/// Owns the long-lived objects and starts them at launch. Restoring after a restart has to
/// run from the moment the app starts at login, not from the first time the menu opens.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ProfileStore()
    private lazy var keeper = Keeper(store: store)
    private let launchAtLogin = LaunchAtLogin()
    /// Lazy, so an agent CLI test copy never sets itself up with Notification Center (a bare
    /// Debug binary has no bundle for it); the app creates it early in launching.
    private lazy var notifier = NewDeskNotifier()
    private var settingsWindow: SettingsWindowController!
    private var profilesWindow: ProfilesWindowController!
    private var statusItem: StatusItemController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppPresence.followWindows()
        #if DEBUG
        // A test run of the agent CLI (APP_STORE): its own profiles, settings and log, and the
        // agent socket. Nothing else starts: no display, wake or app-launch observers, timers,
        // menu bar item, shortcuts, sync, updater or login item, and it never moves a window.
        if AgentSocket.isTestRun {
            // Desktop icons would ask Finder over Apple Events.
            AppSettings.shared.rememberDesktopIcons = false
            keeper.adoptDeskForAgentTest()
            AgentContext.keeper = keeper
            let profiles = ProfilesWindowController(keeper: keeper)
            profilesWindow = profiles
            AgentContext.showProfiles = { profiles.show(highlight: $0) }
            AgentSocket.listen { AgentRouter.handle($0) }
            // Opt-in, for testing ShortcutsLens's Change Shortcut on the test copy's own
            // settings. Its shortcuts register but do nothing when pressed.
            if ProcessInfo.processInfo.environment["WINDOWKEEPER_DEBUG_SHORTCUTS"] == "1" {
                HotKeyCenter.shared.apply()
                startShortcutsLensReport()
            }
            // With WINDOWKEEPER_DEBUG=1 too: Settings and the debug hooks (on a name of their
            // own, so the real app never hears them), for testing the shortcut editor.
            if Diagnostics.isEnabled {
                settingsWindow = SettingsWindowController(keeper: keeper, launchAtLogin: launchAtLogin)
                listenForDebugCommands()
            }
            return
        }
        #endif
        // Before anything saves a setting: an empty domain means a brand-new install.
        let newInstall = SettingsSync.domainIsEmpty()
        Diagnostics.note("launch \(AppInfo.displayVersion) from \(Bundle.main.bundlePath)")
        AppAppearance.start()
        settingsWindow = SettingsWindowController(keeper: keeper, launchAtLogin: launchAtLogin)
        profilesWindow = ProfilesWindowController(keeper: keeper)
        statusItem = StatusItemController(keeper: keeper, settingsWindow: settingsWindow, profilesWindow: profilesWindow)
        let mainMenu = AppPresence.mainMenu(appName: "WindowKeeper", settingsTitle: "Settings…",
                                            target: self, settings: #selector(showSettings))
        // Right below About in the app menu.
        let otherApps = NSMenuItem(title: "Our other apps…", action: #selector(showOtherApps), keyEquivalent: "")
        otherApps.target = self
        mainMenu.items.first?.submenu?.insertItem(otherApps, at: 1)
        // Help menu, with the standard ⌘? (macOS adds its search field).
        let helpItem = NSMenuItem()
        let help = NSMenu(title: "Help")
        let helpOpen = NSMenuItem(title: "WindowKeeper Help", action: #selector(showHelp), keyEquivalent: "?")
        helpOpen.target = self
        help.addItem(helpOpen)
        helpItem.submenu = help
        mainMenu.addItem(helpItem)
        NSApp.helpMenu = help
        NSApp.mainMenu = mainMenu

        #if DEBUG
        // A test run shares the installed app's settings, so it checks Help or quitting and
        // stops before sync or anything else starts.
        if let snapshot = ProcessInfo.processInfo.environment["WINDOWKEEPER_DEBUG_HELP_TEST"] {
            DebugHelpTest.run(snapshot: snapshot, delegate: statusItem)
            return
        }
        if let how = ProcessInfo.processInfo.environment["WINDOWKEEPER_DEBUG_QUIT_TEST"] {
            DebugQuitTest.run(how, settingsWindow: settingsWindow)
            return
        }
        // The update prompt, What's New and Settings drawn to PNGs; starts nothing else.
        if let folder = ProcessInfo.processInfo.environment["WINDOWKEEPER_DEBUG_UPDATE_NOTES"] {
            DebugUpdateNotes.run(folder: folder, settingsWindow: settingsWindow)
            return
        }
        #endif
        keeper.onNewProfile = { [weak self] profile in self?.notifier.announce(profile) }
        notifier.onOpen = { [weak self] id in self?.profilesWindow.show(highlight: id) }
        keeper.start()
        // `windowkeeper` and its MCP server talk to the app through this.
        AgentContext.keeper = keeper
        AgentContext.showProfiles = { [weak self] id in self?.profilesWindow.show(highlight: id) }
        AgentContext.showSettings = { [weak self] in self?.showSettings() }
        AgentSocket.listen { AgentRouter.handle($0) }
        observeTrust()
        listenForDebugCommands()
        FinderDesktop.onAccessChange = { [weak self] in self?.statusItem.updateIcon() }
        HotKeyCenter.shared.perform = { [weak self] action in
            switch action {
            case .saveAll: self?.keeper.save(.all)
            case .restoreAll: self?.keeper.restore(.all)
            }
        }
        HotKeyCenter.shared.apply()
        startShortcutsLensReport()

        launchAtLogin.enableOnFirstRun()
        // An automatic update must not restart WindowKeeper while it is putting windows back.
        AutoUpdater.shared.appBusyReason = { RestoreSession.isActive ? "windows are being restored" : nil }
        SettingsSync.shared.onApply = {
            AppSettings.shared.reload()
            HotKeyCenter.shared.apply()
        }
        if newInstall { SettingsSync.shared.adoptOnNewInstall() }
        SettingsSync.shared.start()
        AutoUpdater.shared.start(newInstall: newInstall)
        if !keeper.isTrusted {
            // First run: show why nothing will happen yet. Opened at launch, which is a
            // deliberate act by the user, never from a background timer.
            settingsWindow.show()
        }
    }

    /// ShortcutsLens lists the shortcuts and can give them new keys (its Change Shortcut).
    private func startShortcutsLensReport() {
        ShortcutsLensReport.start({ HotKeyCenter.shared.reportedShortcuts }, change: { id, keyCode, modifiers in
            HotKeyCenter.shared.change(id: id, keyCode: keyCode, carbonModifiers: modifiers)
        })
    }

    /// Quitting asks first, while "Ask before quitting" is on in Settings › General. Not when
    /// the Mac is logging out, restarting or shutting down (macOS gives the quit a reason
    /// then), and not when WindowKeeper quits itself to install an update.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let systemQuit = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
        guard AppSettings.shared.confirmQuit, !QuitConfirmation.confirmed, !systemQuit else { return .terminateNow }

        // A menu bar app needs to be a regular one for the alert to come to the front; the
        // old policy goes back a runloop turn later, once the alert is gone (AppKit ignores
        // it while the modal still holds the app active).
        let previousPolicy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.regular)
        defer { DispatchQueue.main.async { NSApp.setActivationPolicy(previousPolicy) } }

        let alert = NSAlert()
        alert.messageText = "Quit WindowKeeper?"
        alert.informativeText = "Windows aren't saved or put back until you open WindowKeeper again."
        // NSAlert puts a Cancel button on Esc, and Quit has no key, so Return does nothing:
        // quitting takes a click on Quit, never a stray keystroke.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit").keyEquivalent = ""
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        alert.layout()
        NSApp.activate(ignoringOtherApps: true)
        alert.window.makeKeyAndOrderFront(nil)

        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        if alert.suppressionButton?.state == .on { AppSettings.shared.confirmQuit = false }
        return .terminateNow
    }

    /// The Dock icon's right-click menu, when "Show in Dock" is on.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        AppPresence.dockMenu(title: "Settings…", target: self, action: #selector(showSettings))
    }

    /// Clicking the Dock icon, or opening the app again from Applications or
    /// Spotlight, opens Settings — the way back when both icons are hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    /// `windowkeeper://` URLs (from ToolHUD, Shortcuts or a script) run the menu's actions.
    /// The app in front when the URL arrives is the "current app" for save-app and
    /// restore-app, as it is for the menu.
    func application(_ application: NSApplication, open urls: [URL]) {
        let candidate = NSWorkspace.shared.frontmostApplication
        let frontmost = candidate?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : candidate
        for url in urls where url.scheme == "windowkeeper" {
            switch url.host {
            case "save": keeper.save(.all)
            case "restore": keeper.restore(.all)
            case "save-app": if let frontmost { keeper.save(.app(frontmost)) }
            case "restore-app": if let frontmost { keeper.restore(.app(frontmost)) }
            case "restore-icons": keeper.restoreIconsOnly()
            case "undo": keeper.undoLastRestore()
            case "profiles": profilesWindow.show(highlight: keeper.currentProfileID)
            default: settingsWindow.show()
            }
        }
    }

    @objc func showHelp() { HelpWindow.shared.show() }

    @objc func showSettings() {
        settingsWindow.show()
    }

    /// The developer's site, which lists every app.
    @objc func showOtherApps() {
        if let url = URL(string: "https://stevemanke.com/") { NSWorkspace.shared.open(url) }
    }

    /// Keeps the menu bar icon's warning badge in step with the Accessibility permission.
    private func observeTrust() {
        withObservationTracking {
            _ = keeper.isTrusted
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.statusItem.updateIcon()
                self?.observeTrust()
            }
        }
    }

    /// Development affordance, only with WINDOWKEEPER_DEBUG=1. A distributed notification
    /// whose object is "save:<bundle id>", "restore:<bundle id>", "show:settings",
    /// "show:profiles", "dump:menu", "icons:save", "icons:restore", "undo:last",
    /// "lock:on|off", "autosave:now" or "displays:changed" runs that action, so the installed, permission-holding
    /// build can be tested against a throwaway app without driving the menu bar or touching
    /// anyone's real windows. Results go to the log.
    private func listenForDebugCommands() {
        guard Diagnostics.isEnabled else { return }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.smanke.WindowKeeper.debug" + (AgentSocket.isTestRun ? ".test" : "")), object: nil, queue: .main
        ) { note in
            let command = note.object as? String ?? ""
            MainActor.assumeIsolated { [weak self] in self?.runDebugCommand(command) }
        }
    }

    private func runDebugCommand(_ command: String) {
        let parts = command.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return Diagnostics.note("debug: bad command \(command)") }
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: parts[1]).first
        switch (parts[0], parts[1]) {
        case ("save", _) where app != nil:
            Diagnostics.note("debug: saved \(keeper.save(.app(app!)) ?? -1) window(s) of \(parts[1])")
        case ("restore", _) where app != nil:
            Diagnostics.note("debug: restored \(keeper.restore(.app(app!)) ?? -1) window(s) of \(parts[1])")
        case ("show", "settings"): settingsWindow.show()
        case ("show", "profiles"): profilesWindow.show(highlight: keeper.currentProfileID)
        case ("dump", "menu"): Diagnostics.note("debug: menu\n" + statusItem.dumpMenu())
        case ("icons", "save"): keeper.save(.all)
        case ("icons", "restore"): keeper.restoreIconsOnly()
        case ("undo", "last"): keeper.undoLastRestore()
        case ("lock", let state): if let id = keeper.currentProfileID { keeper.setLocked(state == "on", profileID: id) }
        case ("autosave", "now"): keeper.debugAutoSave()
        case ("displays", "changed"): keeper.debugDisplaysChanged()
        #if DEBUG
        case ("shortcut-editor", let shot):
            Task { @MainActor in
                Diagnostics.note("debug: shortcut-editor " + (await DebugShortcutEditor.run(window: settingsWindow.window, shot: shot)))
            }
        #endif
        default: Diagnostics.note("debug: unknown command \(command)")
        }
    }
}
