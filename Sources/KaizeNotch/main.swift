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
    let account: AccountManager?        // the optional log in and the People list

    init(dataFolder: URL) {
        self.dataFolder = dataFolder
        self.share = shareAPI.map { ShareManager(api: $0, dataFolder: dataFolder) }
        self.account = shareAPI.map { AccountManager(api: $0, dataFolder: dataFolder) }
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
        addPeopleMenu(menu)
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

    // MARK: People (an optional account; the list itself is the People tab in the notch)

    private func addPeopleMenu(_ menu: NSMenu) {
        guard let account else { return }
        menu.addItem(.separator())
        guard let name = account.username else {
            add(menu, "People: Log In or Sign Up…", #selector(openLogIn))
            return
        }
        note(menu, "People: logged in as \(name)")
        check(menu, "Show Me to Others", #selector(toggleShowMe), on: account.show)
        add(menu, "Open the People Web Page", #selector(openPeoplePage))
        add(menu, "Log Out", #selector(logOut))
        add(menu, "Delete My Account…", #selector(deleteAccount))
    }

    // A small form in an alert: labelled fields, and which button was pressed
    //
    // NSTextField has no intrinsic width, so a plain NSStackView of fields lays out at width 0
    // (measured: fittingSize (0, 84)) and NSAlert then draws the form as a sliver. Every field
    // therefore carries its own width and height constraint, and the hint is a label above the
    // field rather than a placeholder, so a long hint is readable instead of truncated.
    private func ask(_ title: String, _ text: String, fields: [(hint: String, value: String, secret: Bool)], buttons: [String]) -> (button: Int, values: [String]) {
        let formWidth: CGFloat = 320
        var boxes: [NSTextField] = []
        var rows: [NSView] = []
        for f in fields {
            let box: NSTextField = f.secret ? NSSecureTextField(string: f.value) : NSTextField(string: f.value)
            box.translatesAutoresizingMaskIntoConstraints = false
            box.font = .systemFont(ofSize: NSFont.systemFontSize)
            box.controlSize = .regular
            box.cell?.wraps = false
            box.cell?.isScrollable = true
            box.widthAnchor.constraint(equalToConstant: formWidth).isActive = true
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true

            let label = NSTextField(labelWithString: f.hint)
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byWordWrapping
            label.maximumNumberOfLines = 2
            label.preferredMaxLayoutWidth = formWidth
            label.widthAnchor.constraint(equalToConstant: formWidth).isActive = true

            let row = NSStackView(views: [label, box])
            row.orientation = .vertical
            row.alignment = .leading
            row.spacing = 2
            boxes.append(box)
            rows.append(row)
        }
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        // NSAlert sizes its window from accessoryView.frame, not from constraints: an accessory with
        // translatesAutoresizingMaskIntoConstraints = false keeps a zero frame, the window stays at its
        // 260pt minimum and the fields spill off its right edge. So the rows inside use autolayout and
        // the stack itself keeps a real frame, measured once laid out.
        stack.layoutSubtreeIfNeeded()
        stack.frame = NSRect(x: 0, y: 0, width: formWidth, height: stack.fittingSize.height)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        if !boxes.isEmpty { alert.accessoryView = stack; alert.window.initialFirstResponder = boxes[0] }
        for (i, box) in boxes.enumerated().dropLast() { box.nextKeyView = boxes[i + 1] }
        buttons.forEach { alert.addButton(withTitle: $0) }
        NSApp.activate(ignoringOtherApps: true)
        let pressed = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return (pressed, boxes.map(\.stringValue))
    }

    private func words(_ error: Error) -> String { (error as? AccountProblem)?.text ?? "That did not work. Try again." }

    @objc private func openLogIn() { logIn(name: "", problem: nil) }

    private func logIn(name: String, problem: String?) {
        guard let account else { return }
        let r = ask("Log in to KaizeNotch", problem ?? "See who is focusing right now, and be seen if you choose to. An account is optional: KaizeNotch works the same without one.",
                    fields: [("Username or email", name, false), ("Password", "", true)],
                    buttons: ["Log In", "Sign Up…", "Forgot Password…", "Cancel"])
        let (who, password) = (r.values[0], r.values[1])
        switch r.button {
        case 0:
            Task {
                do {
                    if try await account.logIn(name: who, password: password) == .needsCode {
                        self.confirmCode(username: who, password: password, problem: "Your email is not confirmed yet.")
                    } else { self.welcome() }
                } catch { self.logIn(name: who, problem: self.words(error)) }
            }
        case 1: signUp(username: who.contains("@") ? "" : who, email: who.contains("@") ? who : "", problem: nil)
        case 2: forgot(name: who)
        default: break
        }
    }

    private func signUp(username: String, email: String, problem: String?) {
        guard let account else { return }
        let r = ask("Sign up for KaizeNotch", problem ?? "The username is 3 to 20 letters, digits or _. Others see it only if you switch Show Me on. The email gets a code now, and resets a forgotten password.",
                    fields: [("Username", username, false), ("Email", email, false), ("Password: 8 or more, with a small letter and a digit", "", true)],
                    buttons: ["Create Account", "Back", "Cancel"])
        let (user, mail, password) = (r.values[0].trimmingCharacters(in: .whitespaces), r.values[1].trimmingCharacters(in: .whitespaces), r.values[2])
        switch r.button {
        case 0:
            Task {
                do {
                    try await account.signUp(username: user, email: mail, password: password)
                    self.confirmCode(username: user, password: password, problem: nil)
                } catch { self.signUp(username: user, email: mail, problem: self.words(error)) }
            }
        case 1: logIn(name: user, problem: nil)
        default: break
        }
    }

    // The code from the email; then straight in, when the password is still at hand
    private func confirmCode(username: String, password: String, problem: String?) {
        guard let account else { return }
        let r = ask("Type the code from your email", problem ?? "We sent a code to your email. Type it here to finish.",
                    fields: [("Code", "", false)], buttons: ["Confirm", "Send Again", "Cancel"])
        switch r.button {
        case 0:
            Task {
                do {
                    try await account.confirm(username: username, code: r.values[0])
                    if try await account.logIn(name: username, password: password) == .done { self.welcome() }
                } catch { self.confirmCode(username: username, password: password, problem: self.words(error)) }
            }
        case 1:
            Task {
                do { try await account.resend(username: username); self.confirmCode(username: username, password: password, problem: "A new code is on its way.") }
                catch { self.confirmCode(username: username, password: password, problem: self.words(error)) }
            }
        default: break
        }
    }

    private func forgot(name: String) {
        guard let account else { return }
        Task {
            do { try await account.forgot(name: name); self.resetPassword(name: name, problem: nil) }
            catch { self.logIn(name: name, problem: self.words(error)) }
        }
    }

    private func resetPassword(name: String, problem: String?) {
        guard let account else { return }
        let r = ask("Reset your password", problem ?? "If that account exists, a code is on its way to its email. Type it with a new password.",
                    fields: [("Code", "", false), ("New password: 8 or more, with a small letter and a digit", "", true)], buttons: ["Save Password", "Cancel"])
        guard r.button == 0 else { return }
        Task {
            do {
                try await account.reset(name: name, code: r.values[0], password: r.values[1])
                self.logIn(name: name, problem: "Password changed. Log in with the new one.")
            } catch { self.resetPassword(name: name, problem: self.words(error)) }
        }
    }

    private func welcome() {
        guard let name = account?.username else { return }
        tell("Logged in as \(name)", "Hover the notch: there is now a People tab beside your categories. You are hidden until you switch Show Me on.")
    }

    @objc private func toggleShowMe() {
        guard let account else { return }
        let on = !account.show
        if on {
            let r = ask("Show me to others?", "Others will see your username, whether you are focusing, the category and the time left. Never the activity's name. The list is public: it is also on a web page. You can switch it off any time.",
                        fields: [], buttons: ["Show Me", "Cancel"])
            guard r.button == 0 else { return }
        }
        Task {
            do { try await account.setShow(on); NotchController.shared.tellNowAgain() }
            catch { self.tell("Could not change Show Me", self.words(error)) }
        }
    }
    @objc private func openPeoplePage() { if let u = account?.peoplePage { NSWorkspace.shared.open(u) } }
    @objc private func logOut() { Task { await account?.logOut() } }
    @objc private func deleteAccount() {
        guard let account, let name = account.username else { return }
        let r = ask("Delete the account \(name)?", "The account is removed for good, and you leave the People list. Your sessions and habits on this Mac are not touched.",
                    fields: [], buttons: ["Cancel", "Delete Account"])
        guard r.button == 1 else { return }
        Task {
            do { try await account.deleteAccount() } catch { self.tell("Could not delete the account", self.words(error)) }
        }
    }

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
        let r = ask("Prayer times for somewhere else",
                    "Type a name and the place's latitude and longitude (a map shows them). South and west are negative.",
                    fields: [("Name", known ? "" : s.city, false),
                             ("Latitude, like 3.139", known ? "" : String(s.lat), false),
                             ("Longitude, like 101.687", known ? "" : String(s.lon), false)],
                    buttons: ["Save", "Cancel"])
        guard r.button == 0 else { return }
        let number: (String) -> Double? = { Double($0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")) }
        guard let la = number(r.values[1]), let lo = number(r.values[2]) else { NSSound.beep(); return }
        changePrayer { $0.city = r.values[0]; $0.lat = la; $0.lon = lo }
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
        MainActor.assumeIsolated {
            menuBar.share?.now(status)     // the shared page shows it within seconds
            menuBar.account?.now(status)   // and the People list, for someone who is shown (never the activity's name)
        }
    }, people: menuBar.account)
    menuBar.share?.now(.idle)   // nothing is running yet: clear a status left behind if the app was closed mid-session
    NotchController.shared.start(config: config)
    // A share that was on when the app last quit: catch up with anything new (data copied in, or
    // sessions from another day), as the Windows version does. Also refreshes the local report.
    menuBar.dataChanged()
    objc_setAssociatedObject(app, "kaizenotch.menubar", menuBar, .OBJC_ASSOCIATION_RETAIN)   // keep it alive
}
app.run()
