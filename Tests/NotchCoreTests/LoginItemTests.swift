import Foundation
import Testing
@testable import NotchCore

// Every test uses its own empty folder: no real LaunchAgents folder is read or written, and
// launchctl is never called (the code under test does not call it at all).
private func tempFolder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("loginitem-tests-\(UUID().uuidString)", isDirectory: true)
}

// MARK: - What state are we in

@Test func stateComesFromWhichPlistsAreThere() {
    #expect(LoginItem.state(agentFiles: []) == .off)
    #expect(LoginItem.state(agentFiles: ["com.google.keystone.agent.plist", "sh.brew.redis.plist"]) == .off)
    #expect(LoginItem.state(agentFiles: ["com.nickaqmal.kaizenotch.plist"]) == .ownAgent)
    #expect(LoginItem.state(agentFiles: ["homebrew.mxcl.kaizenotch.plist"]) == .homebrewService)   // older Homebrew
    #expect(LoginItem.state(agentFiles: ["sh.brew.kaizenotch.plist"]) == .homebrewService)         // newer Homebrew
    #expect(LoginItem.state(agentFiles: ["sh.brew.kaizenotch.plist", "com.nickaqmal.kaizenotch.plist"]) == .both)
    // another formula's service is not ours
    #expect(LoginItem.state(agentFiles: ["sh.brew.kaizenotch-extras.plist"]) == .off)
    #expect(!LoginItem.State.off.isOn)
    #expect(LoginItem.State.both.isOn)
}

@Test func theMenuItemNeverStartsASecondAgentAndExplainsHomebrew() {
    #expect(LoginItem.action(for: .off) == .enableOwn)
    #expect(LoginItem.action(for: .ownAgent) == .disableOwn)
    #expect(LoginItem.action(for: .homebrewService) == .explainHomebrew(removeOwn: false))
    #expect(LoginItem.action(for: .both) == .explainHomebrew(removeOwn: true))
}

// MARK: - The program path

@Test func aVersionedCellarPathBecomesTheStableOptPath() {
    #expect(LoginItem.stableProgramPath("/opt/homebrew/Cellar/kaizenotch/0.4.0/bin/kaizenotch") == "/opt/homebrew/opt/kaizenotch/bin/kaizenotch")
    #expect(LoginItem.stableProgramPath("/usr/local/Cellar/kaizenotch/0.4.0/bin/kaizenotch") == "/usr/local/opt/kaizenotch/bin/kaizenotch")
    // already stable, or not Homebrew's: unchanged
    #expect(LoginItem.stableProgramPath("/opt/homebrew/opt/kaizenotch/bin/kaizenotch") == "/opt/homebrew/opt/kaizenotch/bin/kaizenotch")
    #expect(LoginItem.stableProgramPath("/Users/me/code/.build/release/KaizeNotch") == "/Users/me/code/.build/release/KaizeNotch")
    #expect(LoginItem.stableProgramPath("/Users/me/Cellar/a/b/c") == "/Users/me/Cellar/a/b/c")
    #expect(LoginItem.stableProgramPath("/opt/homebrew/Cellar/kaizenotch") == "/opt/homebrew/Cellar/kaizenotch")
}

// MARK: - The plist

@Test func thePlistKeepsThePathAsOneArrayItemEvenWithSpacesAndQuotes() throws {
    let program = "/Users/Some One/My \"Apps\" & more/<kaizenotch>"
    let object = try PropertyListSerialization.propertyList(from: LoginItem.plist(program: program), options: [], format: nil)
    let dict = try #require(object as? [String: Any])
    #expect(dict["ProgramArguments"] as? [String] == [program])
    #expect(dict["Label"] as? String == LoginItem.label)
    #expect(dict["RunAtLoad"] as? Bool == true)
    #expect(dict["KeepAlive"] == nil)   // Quit must really quit
    #expect(dict["LimitLoadToSessionType"] as? String == "Aqua")
}

// MARK: - The files (temporary folder only)

@Test func enablingWritesOnlyOurPlistWithTheStablePathAndDisablingRemovesIt() throws {
    let folder = tempFolder()   // does not exist yet: it is created
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(LoginItem.currentState(agentsFolder: folder) == .off)
    #expect(try LoginItem.enableOwn(program: "/opt/homebrew/Cellar/kaizenotch/0.4.0/bin/kaizenotch", agentsFolder: folder))
    #expect(LoginItem.currentState(agentsFolder: folder) == .ownAgent)
    let object = try PropertyListSerialization.propertyList(from: Data(contentsOf: LoginItem.ownPlistURL(agentsFolder: folder)), options: [], format: nil)
    #expect((object as? [String: Any])?["ProgramArguments"] as? [String] == ["/opt/homebrew/opt/kaizenotch/bin/kaizenotch"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["com.nickaqmal.kaizenotch.plist"])
    // switching on again just rewrites the file
    #expect(try LoginItem.enableOwn(program: "/opt/homebrew/opt/kaizenotch/bin/kaizenotch", agentsFolder: folder))
    try LoginItem.disableOwn(agentsFolder: folder)
    #expect(LoginItem.currentState(agentsFolder: folder) == .off)
    try LoginItem.disableOwn(agentsFolder: folder)   // nothing there: not an error
}

@Test func nothingIsWrittenWhenHomebrewsServiceIsAlreadyThere_andItsPlistIsNeverTouched() throws {
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let theirs = folder.appendingPathComponent("sh.brew.kaizenotch.plist")
    try Data("brew's file".utf8).write(to: theirs)
    #expect(try LoginItem.enableOwn(program: "/opt/homebrew/opt/kaizenotch/bin/kaizenotch", agentsFolder: folder) == false)
    #expect(LoginItem.currentState(agentsFolder: folder) == .homebrewService)
    try LoginItem.disableOwn(agentsFolder: folder)   // only ever removes our own
    #expect(try String(contentsOf: theirs, encoding: .utf8) == "brew's file")
}

@Test func disablingWhenBothExistLeavesHomebrewsFile() throws {
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: folder.appendingPathComponent("homebrew.mxcl.kaizenotch.plist"))
    try Data("y".utf8).write(to: LoginItem.ownPlistURL(agentsFolder: folder))
    #expect(LoginItem.currentState(agentsFolder: folder) == .both)
    try LoginItem.disableOwn(agentsFolder: folder)
    #expect(LoginItem.currentState(agentsFolder: folder) == .homebrewService)
}

// MARK: - One copy at a time

@Test func aSecondCopyDoesNotGetTheLockUntilTheFirstIsGone() throws {
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let lock = folder.appendingPathComponent("kaizenotch.lock")
    var first = SingleInstance.acquire(lockFile: lock)
    #expect(first != nil)
    #expect(SingleInstance.acquire(lockFile: lock) == nil)   // already running
    first = nil                                              // the first one ended
    #expect(SingleInstance.acquire(lockFile: lock) != nil)
}
