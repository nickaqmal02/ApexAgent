import Foundation
import Testing
@testable import NotchCore

private func hhmm(_ list: [Double?]) -> [String] {
    list.map { h in
        guard let h else { return "none" }
        let m = Int((h * 60).rounded())
        return String(format: "%02d:%02d", m / 60, m % 60)
    }
}

// The same days, to the minute, as src-tauri/src/prayer.rs in KaizeNotch for Windows
@Test func knownDaysStayTheSameToTheMinute() {
    #expect(hhmm(PrayerTimes.hours(year: 2026, month: 12, day: 5, lat: 3.139, lon: 101.687, tz: 8, method: "jakim", hanafi: false))
            == ["05:51", "13:04", "16:28", "19:02", "20:17"])
    #expect(hhmm(PrayerTimes.hours(year: 2026, month: 6, day: 21, lat: 21.389, lon: 39.858, tz: 3, method: "makkah", hanafi: false))
            == ["04:11", "12:22", "15:42", "19:05", "20:35"])
    #expect(hhmm(PrayerTimes.hours(year: 2026, month: 3, day: 1, lat: 51.507, lon: -0.128, tz: 0, method: "mwl", hanafi: true))
            == ["04:55", "12:13", "15:48", "17:41", "19:25"])
}

@Test func aNorthernSummerNightHasNoIsyakByAngle() {
    // 60 degrees north in June: the sun never gets 17 degrees below the horizon
    let h = PrayerTimes.hours(year: 2026, month: 6, day: 21, lat: 60, lon: 25, tz: 3, method: "mwl", hanafi: false)
    #expect(h[0] == nil && h[4] == nil)
    #expect(h[1] != nil && h[3] != nil)
}

@Test func theScheduleIsTodayAndTomorrowInOrder() {
    var s = PrayerSettings()
    s.enabled = true
    let list = PrayerTimes.schedule(s)
    #expect(list.count == 10)
    #expect(zip(list, list.dropFirst()).allSatisfy { $0.at < $1.at })
    #expect(list[0].name == "Subuh" && list[4].day == 0 && list[5].day == 1)
}

@Test func prayerSettingsAreCheckedAndKept() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("notchcore-tests-\(UUID().uuidString)")
    #expect(PrayerSettings.load(folder: folder) == PrayerSettings())
    var s = PrayerSettings()
    s.enabled = true; s.city = "  Kuching "; s.lat = 1.553; s.lon = 110.359; s.method = "nonsense"
    let ok = try #require(s.checked())
    #expect(ok.city == "Kuching" && ok.method == "jakim")
    ok.save(folder: folder)
    #expect(PrayerSettings.load(folder: folder) == ok)
    s.lat = 123
    #expect(s.checked() == nil)
    // the file KaizeNotch for Windows writes reads here too (same names), also with fields left out
    try Data(#"{"enabled": true, "city": "Makkah", "lat": 21.389, "lon": 39.858, "method": "makkah"}"#.utf8)
        .write(to: folder.appendingPathComponent("prayer.json"))
    let w = PrayerSettings.load(folder: folder)
    #expect(w.enabled && w.city == "Makkah" && w.method == "makkah" && !w.hanafi)
}

// A prayer nine minutes away shows as a reminder; ticking it takes the reminder away
@MainActor @Test func aNearPrayerShowsUntilItIsTicked() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("notchcore-tests-\(UUID().uuidString)")
    let store = StudyStore(folder: folder)
    store.saveSubjects([Subject(name: "Pray", minutes: 5, breakMinutes: 0, category: .soul, options: PrayerTimes.names)])
    var s = PrayerSettings()
    s.enabled = true
    s.save(folder: folder)
    let study = StudyModel(store: store)
    let next = try #require(PrayerTimes.schedule(s).first { $0.day == 1 })   // tomorrow's Subuh: never ticked yet
    study.updatePrayer(now: next.at.addingTimeInterval(-11 * 60))
    #expect(study.prayer == nil)
    study.updatePrayer(now: next.at.addingTimeInterval(-9 * 60))
    #expect(study.prayer?.name == "Subuh" && study.prayer?.soon == true && study.prayer?.clock == "09:00")
    #expect(study.showsStatus)
    study.updatePrayer(now: next.at.addingTimeInterval(60))
    #expect(study.prayer?.soon == false)
    study.hidePrayer(now: next.at.addingTimeInterval(60))   // at the test's own time, not the real clock's
    #expect(study.prayer == nil)
}
