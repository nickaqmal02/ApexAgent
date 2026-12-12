import Foundation

// The version of this release, in one place: the menu bar shows it and the share service is told it.
public enum AppVersion {
    public static let current = "0.4.3"

    // "0.3.10" is newer than "0.3.9": compared number by number, not as text. A leading v is allowed.
    // Anything that is not numbers and dots is never newer.
    public static func isNewer(_ candidate: String, than current: String = AppVersion.current) -> Bool {
        func parts(_ v: String) -> [Int]? {
            let list = v.trimmingCharacters(in: .whitespaces).drop { $0 == "v" }.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            return list.contains(nil) || list.isEmpty ? nil : list.compactMap { $0 }
        }
        guard let a = parts(candidate), let b = parts(current) else { return false }
        for i in 0..<max(a.count, b.count) {
            let (x, y) = (i < a.count ? a[i] : 0, i < b.count ? b[i] : 0)
            if x != y { return x > y }
        }
        return false
    }
}

// What is running in the notch this moment, for a shared report page to show live.
// state: "running", "paused", "break" or "idle" (nothing running; the other fields are then unused).
public struct NowStatus: Sendable, Equatable {
    public var state: String
    public var name: String?
    public var detail: String?      // the choice picked, e.g. which prayer
    public var color: String?       // the category's colour, "#rrggbb"
    public var category: String?    // the category's name (the People list shows this, never the activity's name)
    public var remaining: Double    // seconds left when this was made
    public var planned: Double      // minutes

    public init(state: String, name: String? = nil, detail: String? = nil, color: String? = nil, category: String? = nil, remaining: Double = 0, planned: Double = 0) {
        self.state = state; self.name = name; self.detail = detail; self.color = color; self.category = category
        self.remaining = remaining; self.planned = planned
    }
    public static let idle = NowStatus(state: "idle")
}

// What a host app (ApexAgent or KaizeNotch) tells the notch when it starts it.
public struct NotchConfig: Sendable {
    // Where subjects.json and study_sessions.csv live.
    public var dataFolder: URL
    // Called (on the main thread) when the study data changed enough that a report should be rebuilt.
    // ApexAgent runs scripts/study_report.py here; KaizeNotch has no report builder yet, so it passes nil.
    public var onReportNeeded: (@Sendable () -> Void)?
    // Called (on the main thread) when a session starts, pauses, resumes, stops or a break begins or
    // ends, and every 30 seconds while one runs. KaizeNotch sends it to the shared report page.
    public var onNowChanged: (@Sendable (NowStatus) -> Void)?
    // The optional account and People list (KaizeNotch passes one; nil = no People tab).
    public var people: AccountManager?

    public init(dataFolder: URL, onReportNeeded: (@Sendable () -> Void)? = nil, onNowChanged: (@Sendable (NowStatus) -> Void)? = nil,
                people: AccountManager? = nil) {
        self.dataFolder = dataFolder
        self.onReportNeeded = onReportNeeded
        self.onNowChanged = onNowChanged
        self.people = people
    }

    // ~/Library/Application Support/KaizeNotch: the normal place for an installed Mac app's data.
    public static var applicationSupportFolder: URL {
        applicationSupportBase.appendingPathComponent("KaizeNotch", isDirectory: true)
    }

    static var applicationSupportBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    }

    // The app was called StudyNotch until 0.2.0 and kept its data in .../StudyNotch. The first start
    // under the new name moves that folder to .../KaizeNotch. If a KaizeNotch folder is already
    // there, nothing is touched (never merge or overwrite someone's data). True if it moved.
    @discardableResult
    public static func adoptOldDataFolder(in base: URL? = nil) -> Bool {
        let base = base ?? applicationSupportBase
        let old = base.appendingPathComponent("StudyNotch", isDirectory: true)
        let new = base.appendingPathComponent("KaizeNotch", isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { return false }
        return (try? fm.moveItem(at: old, to: new)) != nil
    }
}
