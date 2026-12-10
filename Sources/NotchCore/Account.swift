import Foundation
import Security

// Accounts and the People list. Both are optional: KaizeNotch works exactly the same without them.
//
// An account is a username, an email and a password, kept by the sign-in service (AWS Cognito, the same
// one the Windows app uses): this app talks to it directly and never stores the password. After a log
// in it keeps one long-lived key (the refresh token) in the macOS Keychain and the username in
// account.json next to the study data.
//
// People: someone who is logged in can switch "Show me" on. Then other people see their username and
// what they are doing now: the state, the category and the time left. Never the activity's own name.
// Switching it off removes them from the list. People who are shown can nudge each other with one of a
// few fixed messages.

// MARK: - The rules (plain functions, tested)

public enum AccountRules {
    public static let usernameRange = 3...20
    public static let passwordMin = 8
    // A nudge is one of these, by number (the server takes only the number: nobody can send their own words)
    public static let nudges = ["Study, study!", "Focus with me?", "You can do it!", "Take a break"]
    // A nudge older than this when it is first seen is not announced (the Mac was off)
    public static let nudgeFreshSeconds = 600

    public static func validUsername(_ name: String) -> Bool {
        usernameRange.contains(name.count) && name.unicodeScalars.allSatisfy { s in
            s.isASCII && (CharacterSet.alphanumerics.contains(s) || s == "_")
        }
    }

    // Looks enough like an email to be worth sending; the service checks it for real with a code
    public static func plausibleEmail(_ email: String) -> Bool {
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, email.count <= 254, !email.contains(where: \.isWhitespace) else { return false }
        let host = parts[1]
        return host.contains(".") && !host.hasPrefix(".") && !host.hasSuffix(".")
    }

    // The service's rule: 8 or more, with a small letter and a digit
    public static func passwordProblem(_ password: String) -> String? {
        if password.count < passwordMin { return "The password needs at least 8 characters." }
        if !password.contains(where: { $0.isASCII && $0.isLowercase }) { return "The password needs a small letter." }
        if !password.contains(where: { $0.isASCII && $0.isNumber }) { return "The password needs a digit." }
        return nil
    }

    // What other people may see of what is running: the state, the category and the times.
    // The activity's name and choice are for the owner's own shared report: never taken here.
    public static func peopleStatus(_ s: NowStatus, category: String?) -> [String: Any] {
        guard ["running", "paused", "break"].contains(s.state) else { return ["state": "idle"] }
        var out: [String: Any] = ["state": s.state, "remaining": Int(max(0, s.remaining).rounded()), "planned": Int(max(0, s.planned).rounded())]
        if s.state != "break" {
            if let c = category, !c.isEmpty { out["category"] = String(c.prefix(24)) }
            if let c = s.color, !c.isEmpty { out["color"] = c }
        }
        return out
    }

    // Is `new` what the list already shows, `age` seconds after `said` was delivered? A running timer
    // counts down on the list by itself, so only a real change is worth sending.
    public static func saysTheSame(_ said: [String: Any], age: Double, _ new: [String: Any]) -> Bool {
        func text(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }
        func number(_ d: [String: Any], _ k: String) -> Double { (d[k] as? NSNumber)?.doubleValue ?? 0 }
        guard text(said, "state") == text(new, "state"), text(said, "category") == text(new, "category"),
              text(said, "color") == text(new, "color") else { return false }
        switch text(new, "state") {
        case "running", "break": return abs((number(said, "remaining") - age) - number(new, "remaining")) <= 5
        case "paused": return abs(number(said, "remaining") - number(new, "remaining")) <= 1
        default: return true
        }
    }

    // The nudge on this person's own row that has not been announced yet
    public static func newNudge(now: Int, people: [Person], me: String, seen: Int) -> (from: String, kind: Int, at: Int)? {
        guard let n = people.first(where: { $0.username.lowercased() == me.lowercased() })?.nudge else { return nil }
        guard n.at > seen, now - n.at < nudgeFreshSeconds, validUsername(n.from), nudges.indices.contains(n.kind) else { return nil }
        return (n.from, n.kind, n.at)
    }

    // What the sign-in service said, in words for the person. Nothing from the service is passed on as it came.
    public static func friendly(_ kind: String, _ message: String = "") -> String {
        switch kind {
        case "UsernameExistsException": return "That username is taken. Try another."
        case "AliasExistsException": return "That email already has an account. Log in instead."
        case "InvalidPasswordException": return "The password needs at least 8 characters, with a small letter and a digit."
        case "UserLambdaValidationException": return "Usernames are 3 to 20 letters, digits or _."
        case "CodeMismatchException": return "That code is not right. Check the email and try again."
        case "ExpiredCodeException": return "That code has expired. Ask for a new one."
        case "NotAuthorizedException", "UserNotFoundException": return "Wrong username or password."
        case "UserNotConfirmedException": return "This account's email is not confirmed yet."
        case "LimitExceededException", "TooManyRequestsException", "TooManyFailedAttemptsException": return "Too many tries. Wait a few minutes and try again."
        case "CodeDeliveryFailureException": return "The code could not be sent to that email."
        case "InvalidParameterException" where message.lowercased().contains("email"): return "That email does not look right."
        case "PasswordResetRequiredException": return "Reset your password to log in (Forgot Password)."
        case "network": return "Could not reach the sign-in service. Check your internet and try again."
        default: return "The sign-in service had a problem. Try again in a moment."
        }
    }
}

// One row of the public list
public struct Person: Equatable, Identifiable, Sendable {
    public struct Nudge: Equatable, Sendable { public var from: String; public var at: Int; public var kind: Int }
    public var username: String
    public var state: String
    public var category: String?
    public var color: String?
    public var remaining: Double
    public var planned: Double
    public var updatedAt: Double
    public var nudge: Nudge?
    public var id: String { username.lowercased() }

    public init?(_ d: [String: Any]) {
        guard let name = d["username"] as? String else { return nil }
        username = name
        state = d["state"] as? String ?? "idle"
        category = d["category"] as? String
        color = d["color"] as? String
        remaining = (d["remaining"] as? NSNumber)?.doubleValue ?? 0
        planned = (d["planned"] as? NSNumber)?.doubleValue ?? 0
        updatedAt = (d["updatedAt"] as? NSNumber)?.doubleValue ?? 0
        if let n = d["nudge"] as? [String: Any], let from = n["from"] as? String, let at = (n["at"] as? NSNumber)?.intValue {
            nudge = Nudge(from: from, at: at, kind: (n["kind"] as? NSNumber)?.intValue ?? 0)
        }
    }

    // What they are doing this second, `now` being the server's clock. A status that was never ended
    // (the app was closed) runs out by itself.
    public func live(now: Double) -> (state: String, left: Double) {
        let age = now - updatedAt
        switch state {
        case "running", "break":
            let left = remaining - age
            return left > -90 ? (state, max(0, left)) : ("idle", 0)
        case "paused": return age < 2 * 3600 ? ("paused", remaining) : ("idle", 0)
        default: return ("idle", 0)
        }
    }
}

public struct AccountProblem: Error, Equatable {
    public var kind: String
    public var text: String
    init(_ kind: String, _ message: String = "") { self.kind = kind; text = AccountRules.friendly(kind, message) }
    init(plain: String) { kind = "local"; text = plain }
}

// MARK: - Keychain (the long-lived log in, one item)

enum AccountKeychain {
    static let service = "KaizeNotch.account"
    private static var base: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] }

    static func save(_ token: String, username: String) -> Bool {
        delete()
        var add = base
        add[kSecAttrAccount as String] = username
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrLabel as String] = "KaizeNotch account"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
    static func read() -> String? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func delete() { SecItemDelete(base as CFDictionary) }
}

// MARK: - Manager

@MainActor
public final class AccountManager: ObservableObject {
    public static let defaultSignIn = "https://cognito-idp.ap-southeast-1.amazonaws.com/"
    public static let clientId = "jmth9r8qvohj89tspt3m5igm4"   // not a secret: it only says "this is KaizeNotch"
    public static let defaultSite = "https://d1d0bflw5rdpts.cloudfront.net"

    private struct Saved: Codable { var username: String; var show: Bool = false; var nudgeSeen: Int = 0 }
    public enum LogIn: Equatable { case done, needsCode }

    let api: URL
    let signIn: URL
    let site: URL
    let dataFolder: URL
    private let session: URLSession
    private var stateURL: URL { dataFolder.appendingPathComponent("account.json") }
    private var saved: Saved? { didSet { username = saved?.username; show = saved?.show ?? false } }
    private var access: (token: String, until: Date)?
    private var nowLatest: [String: Any]?
    private var nowBusy = false
    private var nowSaid: (status: [String: Any], at: Date)?
    private var watcher: Timer?

    @Published public private(set) var username: String?
    @Published public private(set) var show = false
    @Published public private(set) var people: [Person] = []
    @Published public private(set) var loaded = false
    @Published public private(set) var skew: Double = 0          // the server's clock minus this Mac's (seconds)
    @Published public var problem: String?
    // Called when someone nudged this person: (their username, the message)
    public var onNudge: ((String, String) -> Void)?

    public var signedIn: Bool { username != nil }
    public var peoplePage: URL { site.appendingPathComponent("people") }

    public init(api: URL, dataFolder: URL, session: URLSession = .shared) {
        self.api = api
        self.dataFolder = dataFolder
        self.session = session
        let env = ProcessInfo.processInfo.environment
        func address(_ key: String, _ fallback: String) -> URL {
            // an override must be https, or this Mac itself (testing)
            if let u = env[key].flatMap(URL.init(string:)), u.scheme == "https" || u.host == "127.0.0.1" { return u }
            return URL(string: fallback)!
        }
        signIn = address("KAIZENOTCH_SIGNIN", Self.defaultSignIn)
        site = address("KAIZENOTCH_SITE", Self.defaultSite)
        if let data = try? Data(contentsOf: stateURL), let s = try? JSONDecoder().decode(Saved.self, from: data),
           AccountRules.validUsername(s.username), AccountKeychain.read() != nil {
            saved = s
            username = s.username
            show = s.show
        }
        // someone who is shown can be nudged: look every so often
        watcher = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in
            MainActor.assumeIsolated { AccountManagerRegistry.current?.lookForNudge() }
        }
        AccountManagerRegistry.current = self
    }

    private func persist() {
        guard let s = saved, let data = try? JSONEncoder().encode(s) else { try? FileManager.default.removeItem(at: stateURL); return }
        try? FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)
        try? data.write(to: stateURL, options: .atomic)
    }

    // This Mac forgets the account (the account itself stays, for another log in)
    private func forget() {
        access = nil; nowSaid = nil
        AccountKeychain.delete()
        saved = nil
        people = []; loaded = false
        persist()
    }

    // MARK: The sign-in service

    private func service(_ action: String, _ body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: signIn, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/x-amz-json-1.1", forHTTPHeaderField: "Content-Type")
        req.setValue("AWSCognitoIdentityProviderService.\(action)", forHTTPHeaderField: "X-Amz-Target")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await session.data(for: req) else { throw AccountProblem("network") }
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if (200..<300).contains((resp as? HTTPURLResponse)?.statusCode ?? 0) { return json }
        // "__type" is the kind, sometimes with a prefix ending in '#'
        let kind = (json["__type"] as? String ?? "").split(separator: "#").last.map(String.init) ?? ""
        throw AccountProblem(kind, json["message"] as? String ?? "")
    }

    public func signUp(username: String, email: String, password: String) async throws {
        guard AccountRules.validUsername(username) else { throw AccountProblem(plain: "Usernames are 3 to 20 letters, digits or _.") }
        guard AccountRules.plausibleEmail(email) else { throw AccountProblem(plain: "That email does not look right.") }
        if let p = AccountRules.passwordProblem(password) { throw AccountProblem(plain: p) }
        _ = try await service("SignUp", ["ClientId": Self.clientId, "Username": username, "Password": password,
                                         "UserAttributes": [["Name": "email", "Value": email]]])
    }

    public func confirm(username: String, code: String) async throws {
        _ = try await service("ConfirmSignUp", ["ClientId": Self.clientId, "Username": username,
                                                "ConfirmationCode": code.trimmingCharacters(in: .whitespaces)])
    }

    public func resend(username: String) async throws {
        _ = try await service("ResendConfirmationCode", ["ClientId": Self.clientId, "Username": username])
    }

    public func forgot(name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { throw AccountProblem(plain: "Type your username or email first.") }
        _ = try await service("ForgotPassword", ["ClientId": Self.clientId, "Username": name])
    }

    public func reset(name: String, code: String, password: String) async throws {
        if let p = AccountRules.passwordProblem(password) { throw AccountProblem(plain: p) }
        _ = try await service("ConfirmForgotPassword", ["ClientId": Self.clientId, "Username": name.trimmingCharacters(in: .whitespaces),
                                                        "ConfirmationCode": code.trimmingCharacters(in: .whitespaces), "Password": password])
    }

    // With the username or the email. On success this Mac remembers the account.
    public func logIn(name: String, password: String) async throws -> LogIn {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !password.isEmpty else { throw AccountProblem(plain: "Type your username and password.") }
        let reply: [String: Any]
        do {
            reply = try await service("InitiateAuth", ["ClientId": Self.clientId, "AuthFlow": "USER_PASSWORD_AUTH",
                                                       "AuthParameters": ["USERNAME": name, "PASSWORD": password]])
        } catch let p as AccountProblem where p.kind == "UserNotConfirmedException" { return .needsCode }
        guard let auth = reply["AuthenticationResult"] as? [String: Any], let token = auth["AccessToken"] as? String,
              let refresh = auth["RefreshToken"] as? String else { throw AccountProblem("") }
        // who this is (the name may have been an email) and whether they are shown
        guard let me = try? await peopleCall("GET", "people/me", body: nil, token: token),
              let user = me["username"] as? String, AccountRules.validUsername(user) else { throw AccountProblem("") }
        forget()
        guard AccountKeychain.save(refresh, username: user) else { throw AccountProblem(plain: "Could not save the log in in your Keychain.") }
        saved = Saved(username: user, show: me["show"] as? Bool ?? false)
        access = (token, Self.expiry(auth))
        persist()
        return .done
    }

    // A minute early, so a key is never used in its last seconds
    private static func expiry(_ auth: [String: Any]) -> Date {
        Date().addingTimeInterval(max(30, ((auth["ExpiresIn"] as? NSNumber)?.doubleValue ?? 3600) - 60))
    }

    // The short-lived key, renewed with the long-lived one when it is about to run out.
    // nil: not logged in, or the service could not be reached. A refused key logs this Mac out.
    private func token() async -> String? {
        if let a = access, Date() < a.until { return a.token }
        guard saved != nil, let refresh = AccountKeychain.read() else { return nil }
        do {
            let reply = try await service("InitiateAuth", ["ClientId": Self.clientId, "AuthFlow": "REFRESH_TOKEN_AUTH",
                                                           "AuthParameters": ["REFRESH_TOKEN": refresh]])
            guard let auth = reply["AuthenticationResult"] as? [String: Any], let t = auth["AccessToken"] as? String else { return nil }
            access = (t, Self.expiry(auth))
            return t
        } catch let p as AccountProblem where p.kind == "NotAuthorizedException" || p.kind == "UserNotFoundException" {
            forget()   // logged out everywhere, or the account is gone
            return nil
        } catch { return nil }
    }

    public func logOut() async {
        // leave the list first: nobody should stay shown with a status that can no longer change
        if show { try? await setShow(false) }
        if let refresh = AccountKeychain.read() {
            _ = try? await service("RevokeToken", ["ClientId": Self.clientId, "Token": refresh])
        }
        forget()
    }

    // The account is deleted at the sign-in service, and its row in the list with it
    public func deleteAccount() async throws {
        guard let t = await token() else { throw AccountProblem(plain: "Log in again first.") }
        guard (try? await peopleCall("PUT", "people/me", body: ["show": false], token: t)) != nil else { throw AccountProblem("network") }
        _ = try await service("DeleteUser", ["AccessToken": t])
        forget()
    }

    // MARK: People

    private enum ApiError: Error { case signedOut, notShown, gone, tooSoon, other }

    private func peopleCall(_ method: String, _ path: String, body: [String: Any]?, token: String) async throws -> [String: Any] {
        var req = URLRequest(url: api.appendingPathComponent(path), timeoutInterval: 15)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body { req.httpBody = try? JSONSerialization.data(withJSONObject: body) }
        guard let (data, resp) = try? await session.data(for: req) else { throw ApiError.other }
        switch (resp as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300: return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        case 401: throw ApiError.signedOut
        case 404: throw ApiError.gone
        case 409: throw ApiError.notShown
        case 429: throw ApiError.tooSoon
        default: throw ApiError.other
        }
    }

    // "Show me": appear in the People list, or leave it
    public func setShow(_ on: Bool) async throws {
        guard let t = await token() else { throw AccountProblem(plain: "Log in again first.") }
        do {
            _ = try await peopleCall("PUT", "people/me", body: ["show": on], token: t)
            saved?.show = on
            nowSaid = nil   // a new row starts with nothing on it
            persist()
        } catch ApiError.signedOut {
            access = nil
            throw AccountProblem(plain: "Log in again first.")
        } catch { throw AccountProblem("network") }
    }

    // Everyone who chose to be shown. Public (the site keeps each answer for a few seconds).
    @discardableResult
    public func refreshPeople() async -> Bool {
        var req = URLRequest(url: site.appendingPathComponent("api/people"), timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = json["people"] as? [[String: Any]] else { return false }
        people = rows.compactMap(Person.init)
        if let now = (json["now"] as? NSNumber)?.doubleValue {
            let k = now - Date().timeIntervalSince1970
            if !loaded || abs(k - skew) > 8 { skew = k }
        }
        loaded = true
        announceNudge(now: Int(Date().timeIntervalSince1970 + skew))
        return true
    }

    private func lookForNudge() {
        guard show else { return }
        Task { await refreshPeople() }
    }

    private func announceNudge(now: Int) {
        guard show, let me = saved?.username,
              let n = AccountRules.newNudge(now: now, people: people, me: me, seen: saved?.nudgeSeen ?? 0) else { return }
        saved?.nudgeSeen = n.at
        persist()
        onNudge?(n.from, AccountRules.nudges[n.kind])
    }

    // Tap someone in the list: one of the fixed messages reaches their notch. Both must be shown.
    public func nudge(_ to: String, kind: Int) async throws {
        guard AccountRules.validUsername(to), AccountRules.nudges.indices.contains(kind) else { throw AccountProblem(plain: "That did not work. Try again.") }
        guard show else { throw AccountProblem(plain: "Switch on “Show me” first, so they can see who it is from.") }
        guard let t = await token() else { throw AccountProblem(plain: "Log in again first.") }
        do { _ = try await peopleCall("POST", "people/nudge", body: ["to": to, "kind": kind], token: t) }
        catch ApiError.tooSoon { throw AccountProblem(plain: "Give it a moment before the next one.") }
        catch ApiError.notShown { throw AccountProblem(plain: "Switch on “Show me” first, so they can see who it is from.") }
        catch ApiError.gone { throw AccountProblem(plain: "They are no longer in the list.") }
        catch ApiError.signedOut { access = nil; throw AccountProblem(plain: "Log in again first.") }
        catch { throw AccountProblem("network") }
    }

    // What is running now, for the list. Only while logged in and shown. The newest status wins.
    public func now(_ status: NowStatus) {
        guard show else { return }
        let body = AccountRules.peopleStatus(status, category: status.category)
        // the notch repeats its status every 30 seconds; the list counts down by itself, so a repeat
        // that says nothing new is not sent
        if nowLatest == nil, let said = nowSaid, AccountRules.saysTheSame(said.status, age: Date().timeIntervalSince(said.at), body) { return }
        nowLatest = body
        if nowBusy { return }
        nowBusy = true
        Task {
            defer { nowBusy = false }
            var tries = 0
            while let next = nowLatest {
                nowLatest = nil
                guard let t = await token() else { return }
                do {
                    _ = try await peopleCall("PUT", "people/now", body: next, token: t)
                    tries = 0
                    nowSaid = (next, Date())
                } catch ApiError.tooSoon where tries < 3 {
                    tries += 1
                    if nowLatest == nil { nowLatest = next }
                    try? await Task.sleep(nanoseconds: 3_300_000_000)
                } catch ApiError.notShown {
                    saved?.show = false   // removed from the list elsewhere (another computer): this one follows
                    persist()
                } catch ApiError.signedOut {
                    access = nil
                } catch { tries = 0 }
            }
        }
    }
}

// The timer callback needs a way back to the manager without capturing it across threads
@MainActor enum AccountManagerRegistry { static weak var current: AccountManager? }
