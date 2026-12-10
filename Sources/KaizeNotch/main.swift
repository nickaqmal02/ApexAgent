import AppKit
import NotchCore

// KaizeNotch: the study notch on its own, for other Mac users.
// No microphone, no LLM, no API keys, no shell: the notch, the timer, data files in
// ~/Library/Application Support/KaizeNotch/, a local habit report, and optional sharing of that
// report on the web (off until the user turns it on). The menu-bar icon holds all of that.

// Where "Share my report" talks to. Set once the AWS stack is deployed (cloud/README.md);
// KAIZENOTCH_API overrides it for testing (STUDYNOTCH_API, the old name, still works). Empty = the
// Share items are hidden.
let defaultShareAPI = "https://hsjsnyta2wxq6c5xrbgefn5jde0yqonm.lambda-url.ap-southeast-1.on.aws/"
let shareAPI: URL? = URL(string: ProcessInfo.processInfo.environment["KAIZENOTCH_API"] ?? ProcessInfo.processInfo.environment["STUDYNOTCH_API"] ?? defaultShareAPI)
    .flatMap { $0.scheme == "https" || $0.host == "127.0.0.1" ? $0 : nil }

// Debug / scripting: `kaizenotch --report-json [folder] [--shared]` prints the report data and exits (no UI)
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--report-json" {
    let args = CommandLine.arguments.dropFirst(2).filter { $0 != "--shared" }
    let folder = args.first.map { URL(fileURLWithPath: $0) } ?? NotchConfig.applicationSupportFolder
    FileHandle.standardOutput.write(ReportBuilder.json(dataFolder: folder, forSharing: CommandLine.arguments.contains("--shared")))
    exit(0)
}

// Is a newer KaizeNotch out? Asks GitHub where "latest release" points (no account, nothing sent).
// nil when GitHub could not be asked.
let releasesPage = URL(string: "https://github.com/nickaqmal02/ApexAgent/releases/latest")!
let updateCommand = "brew update && brew upgrade kaizenotch && brew services restart kaizenotch"

func releasedVersion() async -> String? {
    var req = URLRequest(url: releasesPage, timeoutInterval: 8)
    req.httpMethod = "HEAD"
    // .../releases/latest redirects to .../releases/tag/v0.3.1
    guard let (_, resp) = try? await URLSession.shared.data(for: req),
          let tag = resp.url?.lastPathComponent, tag.hasPrefix("v") else { return nil }
    return String(tag.dropFirst())
}

@MainActor
final class MenuBar: NSObject, NSMenuDelegate {
    private var newer: String?          // a newer version's number, once GitHub has told of one
    private var item: NSStatusItem?
    private let dataFolder: URL
    let share: ShareManager?

    init(dataFolder: URL) {
        self.dataFolder = dataFolder
        self.share = shareAPI.map { ShareManager(api: $0, dataFolder: dataFolder) }
    }

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "timer", accessibilityDescription: "KaizeNotch")
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        self.item = item
        // one quiet check at start; the menu then offers the update
        Task { if let v = await releasedVersion(), AppVersion.isNewer(v) { self.newer = v } }
    }

    // Rebuilt every time it opens, so the share state is always current
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        note(menu, "KaizeNotch v\(AppVersion.current): hover the notch to start")
        if let newer { add(menu, "Update to v\(newer)…", #selector(showUpdate)) }
        menu.addItem(.separator())
        add(menu, "Open My Report", #selector(openReport), key: "r")
        if let share {
            menu.addItem(.separator())
            switch share.state {
            case .off:
                add(menu, "Share My Report on the Web…", #selector(startSharing))
            case .working:
                note(menu, "Sharing: working…")
            case .on(let url, let last):
                note(menu, "✓ Sharing is on")
                note(menu, url.replacingOccurrences(of: "https://", with: ""))
                if let last { note(menu, "Updated \(RelativeDateTimeFormatter().localizedString(for: last, relativeTo: Date()))") }
                add(menu, "Copy Link", #selector(copyLink), key: "c")
                add(menu, "Open Link in Browser", #selector(openLink))
                menu.addItem(.separator())
                check(menu, "Show What I Am Doing Now", #selector(toggleLive), on: share.live)
                check(menu, "Show My Session List", #selector(toggleSessions), on: share.sharesSessions)
                menu.addItem(.separator())
                add(menu, "Stop Sharing", #selector(stopSharing))
            }
            if let err = share.lastError { note(menu, err) }
        }
        menu.addItem(.separator())
        addPrayerMenu(menu)
        add(menu, "Show Data Folder", #selector(showData))
        addLoginItem(menu)
        add(menu, "Check for Updates…", #selector(checkForUpdates))
        menu.addItem(withTitle: "Quit KaizeNotch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector, key: String = "") {
        let i = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        i.target = self
    }
    private func check(_ menu: NSMenu, _ title: String, _ action: Selector, on: Bool) {
        let i = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        i.target = self
        i.state = on ? .on : .off
    }
    private func note(_ menu: NSMenu, _ title: String) {
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
    }

    @objc private func openReport() {
        if let url = ReportBuilder.writeLocalReport(dataFolder: dataFolder) { NSWorkspace.shared.open(url) }
    }
    @objc private func startSharing() { Task { await share?.start() } }
    @objc private func stopSharing() { Task { await share?.stop() } }
    // The two switches: what is running right now, and the list of sessions with their times
    @objc private func toggleLive() { Task { guard let share else { return }; await share.setLive(!share.live) } }
    @objc private func toggleSessions() { Task { guard let share else { return }; await share.setSharesSessions(!share.sharesSessions) } }
    @objc private func copyLink() {
        guard case .on(let url, _)? = share?.state else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }
    @objc private func openLink() {
        guard case .on(let url, _)? = share?.state, let u = URL(string: url) else { return }
        NSWorkspace.shared.open(u)
    }
    @objc private func showData() { NSWorkspace.shared.activateFileViewerSelecting([dataFolder]) }

    // MARK: Start at Login (the plist work and the decisions are in NotchCore/LoginItem.swift)

    // The tick is read from the disk each time the menu opens. Nothing is ever switched on without a click.
    private func addLoginItem(_ menu: NSMenu) {
        let state = LoginItem.currentState()
        check(menu, state == .off || state == .ownAgent ? "Start at Login" : "Start at Login (Homebrew Service)",
              #selector(toggleLoginItem), on: state.isOn)
    }

    @objc private func toggleLoginItem() {
        let state = LoginItem.currentState()
        do {
            switch LoginItem.action(for: state) {
            case .enableOwn:
                guard let program = LoginItem.runningProgramPath() else {
                    return tell("Could not turn on Start at Login", "KaizeNotch could not find where it is installed.")
                }
                if try !LoginItem.enableOwn(program: program) { explainHomebrewService() }
            case .disableOwn:
                try LoginItem.disableOwn()
            case .explainHomebrew(let removeOwn):
                if removeOwn { try LoginItem.disableOwn() }
                explainHomebrewService()
            }
        } catch {
            tell("Could not change Start at Login", error.localizedDescription)
        }
    }

    // Homebrew started it at login, and Homebrew stops it: that also quits this running app, so it is
    // not run from here. The command is copied, ready to paste in Terminal (as with updates).
    private func explainHomebrewService() {
        let alert = NSAlert()
        alert.messageText = "Homebrew starts KaizeNotch at login"
        alert.informativeText = "To stop that, paste this in Terminal:\n\n\(LoginItem.homebrewStopCommand)\n\nIt also quits KaizeNotch now. Start it again by hand if you want it back."
        alert.addButton(withTitle: "Copy the Command")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(LoginItem.homebrewStopCommand, forType: .string)
        }
    }

    // MARK: Updates

    @objc private func checkForUpdates() {
        Task {
            guard let v = await releasedVersion() else {
                tell("Could not check for updates", "Check your internet and try again.")
                return
            }
            if AppVersion.isNewer(v) { newer = v; showUpdate() }
            else { tell("You have the latest version", "KaizeNotch v\(AppVersion.current) is the newest one.") }
        }
    }

    // Homebrew installed it, so Homebrew updates it: the command is copied, ready to paste in Terminal
    @objc private func showUpdate() {
        guard let newer else { return }
        let alert = NSAlert()
        alert.messageText = "KaizeNotch v\(newer) is out"
        alert.informativeText = "You have v\(AppVersion.current). To update, paste this in Terminal:\n\n\(updateCommand)"
        alert.addButton(withTitle: "Copy the Command")
        alert.addButton(withTitle: "See What Is New")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(updateCommand, forType: .string)
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(releasesPage)
        default: break
        }
    }

    private func tell(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: Prayer times (worked out on this Mac from the place chosen here; kept in prayer.json)

    private func addPrayerMenu(_ menu: NSMenu) {
        let s = PrayerSettings.load(folder: dataFolder)
        let sub = NSMenu()
        sub.autoenablesItems = false
        menu.addItem(withTitle: "Prayer Times", action: nil, keyEquivalent: "").submenu = sub
        check(sub, "Count Down \(Int(PrayerTimes.remindMinutes)) Minutes Before Each Prayer", #selector(togglePrayer), on: s.enabled)
        if s.enabled {
            sub.addItem(.separator())
            for m in PrayerTimes.schedule(s) where m.day == 0 { note(sub, "\(m.name)   \(m.label)") }
            if let name = NotchController.shared.prayerReminderName {
                add(sub, "Hide the \(name) Reminder", #selector(hidePrayer))
            }
        }
        sub.addItem(.separator())
        let places = NSMenu()
        places.autoenablesItems = false
        for c in PrayerTimes.cities {
            let i = places.addItem(withTitle: c.name, action: #selector(pickCity(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = c.name
            i.state = c.name == s.city ? .on : .off
        }
        places.addItem(.separator())
        let other = places.addItem(withTitle: "Somewhere Else…", action: #selector(otherPlace), keyEquivalent: "")
        other.target = self
        other.state = PrayerTimes.cities.contains { $0.name == s.city } ? .off : .on
        sub.addItem(withTitle: "Place: \(s.city)", action: nil, keyEquivalent: "").submenu = places
        let methods = NSMenu()
        methods.autoenablesItems = false
        for m in PrayerTimes.methods {
            let i = methods.addItem(withTitle: m.label, action: #selector(pickMethod(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = m.key
            i.state = m.key == s.method ? .on : .off
        }
        let label = PrayerTimes.methods.first { $0.key == s.method }?.label ?? s.method
        sub.addItem(withTitle: "Method: \(label)", action: nil, keyEquivalent: "").submenu = methods
        check(sub, "Hanafi Asar (the Later One)", #selector(toggleHanafi), on: s.hanafi)
        sub.addItem(.separator())
        note(sub, "Worked out on this Mac. Nothing is sent.")
        note(sub, "A mosque's timetable can differ by a few minutes.")
    }

    private func changePrayer(_ change: (inout PrayerSettings) -> Void) {
        var s = PrayerSettings.load(folder: dataFolder)
        change(&s)
        guard let ok = s.checked() else { NSSound.beep(); return }
        ok.save(folder: dataFolder)
        NotchController.shared.prayerSettingsChanged()
    }
    @objc private func togglePrayer() { changePrayer { $0.enabled.toggle() } }
    @objc private func toggleHanafi() { changePrayer { $0.hanafi.toggle() } }
    @objc private func hidePrayer() { NotchController.shared.hidePrayerReminder() }
    @objc private func pickMethod(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String else { return }
        changePrayer { $0.method = key }
    }
    // A city from the list brings its coordinates and its usual method
    @objc private func pickCity(_ item: NSMenuItem) {
        guard let name = item.representedObject as? String, let c = PrayerTimes.cities.first(where: { $0.name == name }) else { return }
        changePrayer { $0.city = c.name; $0.lat = c.lat; $0.lon = c.lon; $0.method = c.method }
    }
    // Anywhere else: a name and the coordinates, typed in
    @objc private func otherPlace() {
        let s = PrayerSettings.load(folder: dataFolder)
        let known = PrayerTimes.cities.contains { $0.name == s.city }
        func field(_ value: String, _ hint: String) -> NSTextField {
            let f = NSTextField(string: value)
            f.placeholderString = hint
            f.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            return f
        }
        let name = field(known ? "" : s.city, "Name")
        let lat = field(known ? "" : String(s.lat), "Latitude, like 3.139")
        let lon = field(known ? "" : String(s.lon), "Longitude, like 101.687")
        let stack = NSStackView(views: [name, lat, lon])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 84)
        let alert = NSAlert()
        alert.messageText = "Prayer times for somewhere else"
        alert.informativeText = "Type a name and the place's latitude and longitude (a map shows them). South and west are negative."
        alert.accessoryView = stack
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = name
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let number: (NSTextField) -> Double? = { Double($0.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")) }
        guard let la = number(lat), let lo = number(lon) else { NSSound.beep(); return }
        changePrayer { $0.city = name.stringValue; $0.lat = la; $0.lon = lo }
    }

    // After a session or an edit: refresh the local report file and (if sharing) the web copy
    func dataChanged() {
        ReportBuilder.writeLocalReport(dataFolder: dataFolder)
        share?.reportChanged()
    }
}

// The app was called StudyNotch before: bring that data folder along under the new name (once)
NotchConfig.adoptOldDataFolder()
let folder = NotchConfig.applicationSupportFolder
// One copy at a time: started by hand while the Homebrew service or the login agent already runs it,
// the second one quits quietly (exit 0, so the service does not restart it)
// (oneCopy is a global: the lock is held until the program ends)
guard let oneCopy = SingleInstance.acquire(lockFile: folder.appendingPathComponent("kaizenotch.lock")) else { exit(0) }
let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // no Dock icon; the notch and the menu-bar icon are the whole UI
MainActor.assumeIsolated {
    let menuBar = MenuBar(dataFolder: folder)
    menuBar.install()
    let config = NotchConfig(dataFolder: folder, onReportNeeded: {
        MainActor.assumeIsolated { menuBar.dataChanged() }   // NotchCore calls this on the main thread
    }, onNowChanged: { status in
        MainActor.assumeIsolated { menuBar.share?.now(status) }   // the shared page shows it within seconds
    })
    menuBar.share?.now(.idle)   // nothing is running yet: clear a status left behind if the app was closed mid-session
    NotchController.shared.start(config: config)
    // A share that was on when the app last quit: catch up with anything new (data copied in, or
    // sessions from another day), as the Windows version does. Also refreshes the local report.
    menuBar.dataChanged()
    objc_setAssociatedObject(app, "kaizenotch.menubar", menuBar, .OBJC_ASSOCIATION_RETAIN)   // keep it alive
}
app.run()
