import CryptoKit
import Foundation
import Security

// "Share my report": puts a copy of the habit report on the web (docs/architecture/share-v1-*).
//
// No account: the first time, the API gives this Mac a public share id (it goes in the link) and a
// private secret. The secret lives in the macOS Keychain; the share id and link live in share.json
// next to the study data. Every upload sends the secret; the server keeps only its hash.
// The report summary is sent, with the newest sessions unless the owner switches that off, only when
// it changed and a few seconds apart at most. While a timer runs, a tiny "doing now" status is sent
// too (the owner can switch that off as well), so the open page shows it within seconds.

// MARK: - Keychain (one generic-password item per Mac user)

enum ShareKeychain {
    // The app's old name, kept on purpose: under a new service name every existing share link would
    // lose its secret and stop updating.
    static let service = "StudyNotch.share"

    static func save(_ secret: String, account: String) -> Bool {
        delete()
        let add: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                  kSecAttrAccount as String: account, kSecValueData as String: Data(secret.utf8),
                                  kSecAttrLabel as String: "KaizeNotch report sharing"]
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func read() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
    }
}

// MARK: - What is remembered between launches (not secret)

struct ShareState: Codable, Equatable {
    var shareId: String
    var url: String
    var lastUpload: Date? = nil
    var lastHash: String? = nil
    // The owner's two switches. nil (a file from an older version) counts as on.
    var live: Bool? = nil
    var sessions: Bool? = nil
}

// MARK: - Manager

@MainActor
public final class ShareManager: ObservableObject {
    // The service refuses uploads under 10 seconds apart, so a little over that: a tick shows on the
    // web within seconds, and several quick changes go up together.
    public static let minInterval: TimeInterval = 12

    let api: URL
    let dataFolder: URL
    private let session: URLSession
    private var stateURL: URL { dataFolder.appendingPathComponent("share.json") }
    @Published public private(set) var state: ShareStateView = .off
    @Published public private(set) var lastError: String? = nil
    private var saved: ShareState?
    private var pending: Timer?
    private var busy = false
    private var nowLatest: NowStatus?   // the newest "doing now" status not sent yet
    private var nowBusy = false         // one sender at a time

    // What the menu needs to show
    public enum ShareStateView: Equatable { case off, working, on(url: String, lastUpload: Date?) }

    public init(api: URL, dataFolder: URL, session: URLSession = .shared) {
        self.api = api
        self.dataFolder = dataFolder
        self.session = session
        if let data = try? Data(contentsOf: stateURL), let s = try? JSONDecoder.iso.decode(ShareState.self, from: data),
           ShareKeychain.read() != nil {
            saved = s
            state = .on(url: s.url, lastUpload: s.lastUpload)
        }
    }

    public var isOn: Bool { if case .on = state { return true } else { return false } }

    // MARK: The owner's switches

    // Show what is running right now on the page
    public var live: Bool { saved?.live ?? true }
    // Include the list of sessions (with start and end times) in the report
    public var sharesSessions: Bool { saved?.sessions ?? true }

    public func setLive(_ on: Bool) async {
        if !on { await sendNow(.idle) }          // clears what the page shows
        saved?.live = on
        persist()
    }

    public func setSharesSessions(_ on: Bool) async {
        saved?.sessions = on
        persist()
        await upload(force: false)               // the web copy changes with it
    }

    // MARK: Doing now

    // What is running this moment (or .idle). Only when sharing is on and the owner allows it.
    public func now(_ status: NowStatus) {
        guard isOn, live else { return }
        Task { await sendNow(status) }
    }

    // The newest status wins: if several arrive while one is being sent, only the last goes out next.
    // A failure is silent; the notch repeats the status every 30 seconds while a session runs.
    private func sendNow(_ status: NowStatus) async {
        nowLatest = status
        if nowBusy { return }
        nowBusy = true
        defer { nowBusy = false }
        var tries = 0
        while let next = nowLatest, let s = saved, let secret = ShareKeychain.read() {
            nowLatest = nil
            var body: [String: Any] = ["state": next.state]
            if next.state != "idle" {
                body["remaining"] = next.remaining
                body["planned"] = next.planned
                if let v = next.name { body["name"] = v }
                if let v = next.detail { body["detail"] = v }
                if let v = next.color { body["color"] = v }
            }
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { continue }
            do {
                _ = try await call("PUT", "now", body: data, secret: secret, shareId: s.shareId)
                tries = 0
            } catch ShareError.tooSoon where tries < 3 {
                // sent again too quickly (start, then stop at once): wait, then send the newest
                tries += 1
                if nowLatest == nil { nowLatest = next }
                try? await Task.sleep(nanoseconds: 3_300_000_000)
            } catch {
                tries = 0
            }
        }
    }

    // MARK: Turn on / off

    public func start() async {
        guard !busy, !isOn else { return }
        busy = true; state = .working; lastError = nil
        defer { busy = false }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["app": "kaizenotch", "version": AppVersion.current])
            let json = try await call("POST", "register", body: body, secret: nil, shareId: nil)
            guard let id = json["shareId"] as? String, let secret = json["secret"] as? String, let url = json["url"] as? String else {
                throw ShareError.badReply
            }
            guard ShareKeychain.save(secret, account: id) else { throw ShareError.keychain }
            saved = ShareState(shareId: id, url: url)
            persist()
            state = .on(url: url, lastUpload: nil)
            await upload(force: true)
        } catch {
            state = .off
            lastError = (error as? ShareError)?.message ?? "Could not reach the share service. Check your internet and try again."
        }
    }

    public func stop() async {
        guard let s = saved, let secret = ShareKeychain.read() else { forget(); return }
        state = .working; lastError = nil
        do { _ = try await call("POST", "stop", body: Data("{}".utf8), secret: secret, shareId: s.shareId) }
        catch { lastError = "Stopped on this Mac. The page goes offline once the server is reachable again." }
        forget()
    }

    private func forget() {
        pending?.invalidate(); pending = nil
        ShareKeychain.delete()
        try? FileManager.default.removeItem(at: stateURL)
        saved = nil
        state = .off
    }

    // MARK: Uploads

    // Called whenever the study data changed (after a session, a check-in, an edit)
    public func reportChanged() {
        guard isOn else { return }
        Task { await upload(force: false) }
    }

    func upload(force: Bool) async {
        guard var s = saved, let secret = ShareKeychain.read() else { return }
        let data = ReportBuilder.sharedJSON(dataFolder: dataFolder, withSessions: s.sessions ?? true)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if !force {
            if hash == s.lastHash { return }   // nothing new to show
            if let last = s.lastUpload, Date().timeIntervalSince(last) < Self.minInterval {
                schedule(after: Self.minInterval - Date().timeIntervalSince(last))
                return
            }
        }
        do {
            _ = try await call("PUT", "report", body: data, secret: secret, shareId: s.shareId)
            s.lastUpload = Date(); s.lastHash = hash
            saved = s; persist()
            state = .on(url: s.url, lastUpload: s.lastUpload)
            lastError = nil
        } catch ShareError.gone {
            forget()
            lastError = "This link was stopped on the server. Turn sharing on again for a new link."
        } catch {
            lastError = (error as? ShareError)?.message ?? "Upload failed; it will try again after the next session."
        }
    }

    private func schedule(after seconds: TimeInterval) {
        guard pending == nil else { return }
        pending = Timer.scheduledTimer(withTimeInterval: max(5, seconds), repeats: false) { _ in
            MainActor.assumeIsolated {
                ShareManagerRegistry.current?.pending = nil
                ShareManagerRegistry.current?.reportChanged()
            }
        }
        ShareManagerRegistry.current = self
    }

    private func persist() {
        guard let s = saved, let data = try? JSONEncoder.iso.encode(s) else { return }
        try? FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)
        try? data.write(to: stateURL, options: .atomic)
    }

    // MARK: HTTP

    // One retry after a gateway error or a dropped connection: the service's first reply after a quiet
    // spell can time out while it wakes up
    private func call(_ method: String, _ path: String, body: Data, secret: String?, shareId: String?) async throws -> [String: Any] {
        do { return try await callOnce(method, path, body: body, secret: secret, shareId: shareId) }
        catch ShareError.server(let code) where (502...504).contains(code) {}
        catch is URLError {}
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        return try await callOnce(method, path, body: body, secret: secret, shareId: shareId)
    }

    private func callOnce(_ method: String, _ path: String, body: Data, secret: String?, shareId: String?) async throws -> [String: Any] {
        var req = URLRequest(url: api.appendingPathComponent(path), timeoutInterval: 15)
        req.httpMethod = method
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let secret { req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization") }
        if let shareId { req.setValue(shareId, forHTTPHeaderField: "X-Share-Id") }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200..<300: return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        case 404, 403: throw ShareError.gone
        case 413: throw ShareError.tooBig
        case 429: throw ShareError.tooSoon
        default: throw ShareError.server(code)
        }
    }
}

// The timer callback needs a way back to the manager without capturing it across threads
@MainActor enum ShareManagerRegistry { static weak var current: ShareManager? }

enum ShareError: Error {
    case badReply, keychain, gone, tooBig, tooSoon, server(Int)
    var message: String {
        switch self {
        case .badReply: return "The share service replied with something unexpected."
        case .keychain: return "Could not save the link's key in your Keychain."
        case .gone: return "This link is no longer active."
        case .tooBig: return "Your report is too large to share."
        case .tooSoon: return "Uploaded very recently; it will try again shortly."
        case .server(let c): return "The share service had a problem (\(c)). It will try again later."
        }
    }
}

extension JSONEncoder { static var iso: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e } }
extension JSONDecoder { static var iso: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d } }

// MARK: - Local report (no network)

extension ReportBuilder {
    // Writes report.html next to the data, from the same template as the web page, and returns its URL.
    @discardableResult
    public static func writeLocalReport(dataFolder: URL) -> URL? {
        // "</" inside a name would end the page's <script> early; JSON allows the escaped form
        let json = String(decoding: json(dataFolder: dataFolder), as: UTF8.self).replacingOccurrences(of: "</", with: "<\\/")
        let html = ReportTemplate.html.replacingOccurrences(of: "__DATA__", with: json)
        let url = dataFolder.appendingPathComponent("report.html")
        do { try html.write(to: url, atomically: true, encoding: .utf8); return url } catch { return nil }
    }
}
