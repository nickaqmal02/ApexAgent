import Foundation

// Start at Login for KaizeNotch on the Mac.
//
// KaizeNotch is a bare program installed by Homebrew, not a signed .app, so Apple's SMAppService
// cannot be used (its mainApp.status is "notFound" for a bare binary; it needs an app bundle with an
// identifier). What works is a launch agent: a small plist in ~/Library/LaunchAgents, which macOS
// reads at the next login and runs once (RunAtLoad).
//
// Two things can start it at login:
//   - Homebrew's service (brew services start kaizenotch), a plist Homebrew owns. Its label is
//     homebrew.mxcl.kaizenotch, or sh.brew.kaizenotch in newer Homebrew.
//   - our own plist (com.nickaqmal.kaizenotch), written by the menu item.
//
// Design rules:
//   - We never run launchctl. Writing or deleting the plist is enough for the next login, and
//     "bootout" would stop the program that asked for it. The running copy is never loaded, started
//     or killed by this switch.
//   - If Homebrew's plist is there we write nothing of our own (that would start two copies at login).
//     Turning that one off is `brew services stop kaizenotch`, which stops the running app: the menu
//     shows the command instead of running it.
//   - Whatever happens, a second copy quits at once (SingleInstance), so a double start is harmless.
//   - The plist holds the program path as one array item (no shell), using Homebrew's stable
//     /opt/homebrew/opt/kaizenotch path, so it survives `brew upgrade`.
//
// What can be decided without touching the disk is a plain function (tested). The file work is thin
// and takes the folder as a parameter, so tests use a temporary one.
public enum LoginItem {
    public static let label = "com.nickaqmal.kaizenotch"
    public static let homebrewLabels = ["homebrew.mxcl.kaizenotch", "sh.brew.kaizenotch"]
    public static let homebrewStopCommand = "brew services stop kaizenotch"

    public enum State: Equatable, Sendable {
        case off
        case ownAgent          // started by our plist
        case homebrewService   // started by `brew services start kaizenotch`
        case both              // both plists exist
        public var isOn: Bool { self != .off }
    }

    public enum Action: Equatable, Sendable {
        case enableOwn                      // write our plist
        case disableOwn                     // remove our plist
        case explainHomebrew(removeOwn: Bool) // show the brew command; also drop our plist if it is there
    }

    // MARK: decisions (pure)

    // `files` = names of the .plist files in ~/Library/LaunchAgents
    public static func state(agentFiles files: [String]) -> State {
        let own = files.contains("\(label).plist")
        let brew = homebrewLabels.contains { files.contains("\($0).plist") }
        switch (own, brew) {
        case (false, false): return .off
        case (true, false): return .ownAgent
        case (false, true): return .homebrewService
        case (true, true): return .both
        }
    }

    // What the menu item does when it is chosen
    public static func action(for state: State) -> Action {
        switch state {
        case .off: return .enableOwn
        case .ownAgent: return .disableOwn
        case .homebrewService: return .explainHomebrew(removeOwn: false)
        case .both: return .explainHomebrew(removeOwn: true)
        }
    }

    // A Homebrew program lives in <prefix>/Cellar/<formula>/<version>/..., which changes with every
    // upgrade; <prefix>/opt/<formula>/... always points at the current one. Any other path is kept.
    public static func stableProgramPath(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let i = parts.firstIndex(of: "Cellar"), parts.count > i + 3, i > 0 else { return path }
        let prefix = parts[..<i].joined(separator: "/")
        guard ["opt/homebrew", "usr/local"].contains(prefix) else { return path }   // Homebrew's two Mac prefixes
        let rest = parts[(i + 3)...].joined(separator: "/")
        return "/\(prefix)/opt/\(parts[i + 1])/\(rest)"
    }

    // The launch agent. ProgramArguments is an array, so a space or a quote in the path cannot be
    // read as two words. No KeepAlive: Quit really quits. Aqua: only in a desktop login.
    public static func plist(program: String) -> Data {
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [program],
            "RunAtLoad": true,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)) ?? Data()
    }

    // MARK: the disk (thin; no launchctl)

    public static var defaultAgentsFolder: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }

    // Asked of the disk every time, never remembered
    public static func currentState(agentsFolder: URL = defaultAgentsFolder) -> State {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: agentsFolder.path)) ?? []
        return state(agentFiles: names)
    }

    public static func ownPlistURL(agentsFolder: URL = defaultAgentsFolder) -> URL {
        agentsFolder.appendingPathComponent("\(label).plist")
    }

    // Our plist, for the next login. Refuses when Homebrew's is there (two agents would start two copies).
    @discardableResult
    public static func enableOwn(program: String, agentsFolder: URL = defaultAgentsFolder) throws -> Bool {
        guard currentState(agentsFolder: agentsFolder) != .homebrewService else { return false }
        try FileManager.default.createDirectory(at: agentsFolder, withIntermediateDirectories: true)
        try plist(program: stableProgramPath(program)).write(to: ownPlistURL(agentsFolder: agentsFolder), options: .atomic)
        return true
    }

    // Only our own file is ever removed
    public static func disableOwn(agentsFolder: URL = defaultAgentsFolder) throws {
        let url = ownPlistURL(agentsFolder: agentsFolder)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    // The path of the running program with links followed (so /opt/homebrew/bin/kaizenotch, a link into
    // the Cellar, comes out as the Cellar path that stableProgramPath then turns into the opt path)
    public static func runningProgramPath() -> String? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        let raw = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
    }
}

// One copy at a time. A lock on a file in the data folder: macOS drops it when the program ends,
// even if it crashes, so there is no stale lock to clean up. Without this, running KaizeNotch by hand
// while the Homebrew service (or our login agent) already runs it would give two notches.
public final class SingleInstance: @unchecked Sendable {
    private let fd: Int32

    // nil = another copy holds the lock. Keep the result alive for as long as the program runs.
    public static func acquire(lockFile: URL) -> SingleInstance? {
        try? FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockFile.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return SingleInstance(fd: -1) }   // cannot make the file: do not block the app
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return nil }
        return SingleInstance(fd: fd)
    }

    private init(fd: Int32) { self.fd = fd }
    deinit { if fd >= 0 { close(fd) } }
}
