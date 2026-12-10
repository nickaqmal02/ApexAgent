import Foundation
import Testing
@testable import NotchCore

// The rules of the optional account and the People list. No network and no Keychain here.

@Test func usernamesArePlain() {
    for good in ["abc", "Aqmal", "sara_99", "A2345678901234567890"] { #expect(AccountRules.validUsername(good), "\(good)") }
    for bad in ["", "ab", "A23456789012345678901", "a b", "nik@mail.com", "<b>x</b>", "名前名前", "aqmál"] {
        #expect(!AccountRules.validUsername(bad), "\(bad)")
    }
}

@Test func emailsAreOnlyRoughlyChecked() {
    for good in ["a@b.co", "first.last+tag@uni.edu.my"] { #expect(AccountRules.plausibleEmail(good), "\(good)") }
    for bad in ["", "a", "a@b", "@b.co", "a@.co", "a@b.", "a b@c.co", "a@b@c.co"] { #expect(!AccountRules.plausibleEmail(bad), "\(bad)") }
}

@Test func passwordsFollowTheServicesRule() {
    #expect(AccountRules.passwordProblem("abc12345") == nil)
    #expect(AccountRules.passwordProblem("abc1234") != nil)    // too short
    #expect(AccountRules.passwordProblem("ABCD1234") != nil)   // no small letter
    #expect(AccountRules.passwordProblem("abcdefgh") != nil)   // no digit
}

@Test func theActivitysNameNeverGoesToTheList() throws {
    let now = NowStatus(state: "running", name: "Secret thesis", detail: "chapter 4", color: "#3987e5", category: "Academic", remaining: 899.6, planned: 25)
    let out = AccountRules.peopleStatus(now, category: now.category)
    #expect(Set(out.keys) == ["state", "category", "color", "remaining", "planned"])
    #expect(out["category"] as? String == "Academic")
    #expect(out["remaining"] as? Int == 900)
    let text = String(decoding: try JSONSerialization.data(withJSONObject: out), as: UTF8.self)
    #expect(!text.contains("Secret") && !text.contains("chapter"))
}

@Test func aBreakSaysNoCategoryAndAnythingElseIsIdle() {
    let rest = AccountRules.peopleStatus(NowStatus(state: "break", name: "Study", color: "#3987e5", category: "Academic", remaining: 120), category: "Academic")
    #expect(Set(rest.keys) == ["state", "remaining", "planned"])
    #expect(AccountRules.peopleStatus(NowStatus(state: "dancing"), category: "x").keys.sorted() == ["state"])
    #expect(AccountRules.peopleStatus(.idle, category: nil)["state"] as? String == "idle")
    let long = AccountRules.peopleStatus(NowStatus(state: "paused", category: String(repeating: "C", count: 80), remaining: 5), category: String(repeating: "C", count: 80))
    #expect((long["category"] as? String)?.count == 24)
}

@Test func aRepeatThatSaysNothingNewIsNotSent() {
    let said: [String: Any] = ["state": "running", "category": "Academic", "color": "#3987e5", "remaining": 900, "planned": 25]
    // 30 seconds later the notch repeats it with 30 seconds less: the list already shows that
    #expect(AccountRules.saysTheSame(said, age: 30, ["state": "running", "category": "Academic", "color": "#3987e5", "remaining": 870, "planned": 25]))
    // five minutes were added, it was paused, or another category: those are news
    #expect(!AccountRules.saysTheSame(said, age: 30, ["state": "running", "category": "Academic", "color": "#3987e5", "remaining": 1170]))
    #expect(!AccountRules.saysTheSame(said, age: 30, ["state": "paused", "category": "Academic", "color": "#3987e5", "remaining": 870]))
    #expect(!AccountRules.saysTheSame(said, age: 30, ["state": "running", "category": "Soul", "color": "#3987e5", "remaining": 870]))
    #expect(!AccountRules.saysTheSame(said, age: 30, ["state": "idle"]))
    #expect(AccountRules.saysTheSame(["state": "idle"], age: 500, ["state": "idle"]))
    #expect(AccountRules.saysTheSame(["state": "paused", "remaining": 400], age: 600, ["state": "paused", "remaining": 400]))
}

private func list(from: String = "sara_99", at: Int, kind: Int = 2) -> [Person] {
    [Person(["username": "sara_99", "state": "idle"])!,
     Person(["username": "Aqmal", "state": "idle", "nudge": ["from": from, "at": at, "kind": kind]])!]
}

@Test func aNudgeIsAnnouncedOnceAndOnlyWhileFresh() {
    let n = AccountRules.newNudge(now: 10_000, people: list(at: 9_990), me: "aqmal", seen: 0)
    #expect(n?.from == "sara_99" && n?.kind == 2 && n?.at == 9_990)
    #expect(AccountRules.newNudge(now: 10_000, people: list(at: 9_990), me: "Aqmal", seen: 9_990) == nil)   // already announced
    #expect(AccountRules.newNudge(now: 10_000, people: list(at: 9_000), me: "Aqmal", seen: 0) == nil)       // old news: the Mac was off
    #expect(AccountRules.newNudge(now: 10_000, people: list(at: 9_990), me: "sara_99", seen: 0) == nil)     // it was not for her
    #expect(AccountRules.newNudge(now: 10_000, people: list(at: 9_990), me: "nobody", seen: 0) == nil)
}

@Test func aNudgeWithAnythingOddInItIsDropped() {
    #expect(AccountRules.newNudge(now: 100, people: list(from: "<img src=x>", at: 90, kind: 0), me: "Aqmal", seen: 0) == nil)
    #expect(AccountRules.newNudge(now: 100, people: list(at: 90, kind: 77), me: "Aqmal", seen: 0) == nil)
    #expect(AccountRules.newNudge(now: 100, people: list(at: 90, kind: 3), me: "Aqmal", seen: 0) != nil)
}

@Test func aStatusThatWasNeverEndedRunsOutByItself() {
    let p = Person(["username": "a_b", "state": "running", "remaining": 600, "planned": 25, "updatedAt": 1_000])!
    #expect(p.live(now: 1_100).state == "running" && p.live(now: 1_100).left == 500)
    #expect(p.live(now: 1_650).state == "running" && p.live(now: 1_650).left == 0)   // just over: still shown at zero
    #expect(p.live(now: 1_700).state == "idle")                                      // the app was closed mid-session
    let paused = Person(["username": "a_b", "state": "paused", "remaining": 300, "updatedAt": 1_000])!
    #expect(paused.live(now: 2_000).left == 300)
    #expect(paused.live(now: 1_000 + 3 * 3600).state == "idle")
    #expect(Person(["state": "idle"]) == nil)   // a row without a name is not a person
}

@Test func theServicesAnswersBecomePlainWords() {
    #expect(AccountRules.friendly("UsernameExistsException").contains("taken"))
    // a wrong name and a wrong password read the same: nobody learns which usernames exist
    #expect(AccountRules.friendly("NotAuthorizedException") == AccountRules.friendly("UserNotFoundException"))
    // nothing from the service is passed on as it came
    #expect(!AccountRules.friendly("SomethingNew", "internal detail 123").contains("internal"))
}

@Test func theMessagesMatchTheServersCount() {
    #expect(AccountRules.nudges.count == 4)   // NUDGE_KINDS in cloud/lambda/handler.py, and the Windows app's list
    #expect(AccountRules.nudges[0] == "Study, study!")
}
