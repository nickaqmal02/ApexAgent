import Foundation

// Prayer times: worked out on this Mac from a place (latitude, longitude) and the date. Nothing is
// asked of the internet. Ten minutes before each prayer the notch shows a countdown to it.
//
// The sums are the well-known ones from PrayTimes.org (Hamid Zarrabi-Zadeh): the sun's declination
// and the equation of time for the day, then the hour at which the sun stands at a given angle.
// KaizeNotch on Windows does the same sums (src-tauri/src/prayer.rs); the tests in both pin the same
// days to the same minutes. Calculated times can differ from a mosque's printed timetable by a few
// minutes (authorities round and add a safety margin of their own).
//
// The owner's choice lives in prayer.json, in the data folder, the same file in both apps.

// MARK: - The owner's choice

public struct PrayerSettings: Codable, Equatable, Sendable {
    public var enabled: Bool = false
    public var city: String = "Kuala Lumpur"
    public var lat: Double = 3.139
    public var lon: Double = 101.687
    public var method: String = "jakim"
    public var hanafi: Bool = false      // the later Asar (shadow twice the length)

    public init() {}

    // A file with fields left out still reads: the missing ones keep their defaults
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        city = (try? c.decodeIfPresent(String.self, forKey: .city)) ?? "Kuala Lumpur"
        lat = (try? c.decodeIfPresent(Double.self, forKey: .lat)) ?? 3.139
        lon = (try? c.decodeIfPresent(Double.self, forKey: .lon)) ?? 101.687
        method = (try? c.decodeIfPresent(String.self, forKey: .method)) ?? "jakim"
        hanafi = (try? c.decodeIfPresent(Bool.self, forKey: .hanafi)) ?? false
    }

    static func url(_ folder: URL) -> URL { folder.appendingPathComponent("prayer.json") }

    public static func load(folder: URL) -> PrayerSettings {
        guard let data = try? Data(contentsOf: url(folder)),
              let s = try? JSONDecoder().decode(PrayerSettings.self, from: data),
              let ok = s.checked() else { return PrayerSettings() }
        return ok
    }

    public func save(folder: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(self) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: Self.url(folder), options: .atomic)
    }

    // A place on Earth, a method this app knows, a name that fits the menu. nil = not a place.
    public func checked() -> PrayerSettings? {
        guard lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        var s = self
        if !PrayerTimes.methods.contains(where: { $0.key == s.method }) { s.method = "jakim" }
        s.city = String(s.city.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        if s.city.isEmpty { s.city = "My place" }
        return s
    }
}

// One prayer on one day
public struct PrayerMoment: Equatable, Sendable {
    public let name: String
    public let at: Date
    public let label: String   // "16:30"
    public let day: Int        // 0 = today, 1 = tomorrow
}

// MARK: - The sums

public enum PrayerTimes {
    // The five prayers, named as the built-in "Pray" activity names its choices
    public static let names: [String] = ["Subuh", "Zohor", "Asar", "Maghrib", "Isyak"]
    // How long before a prayer its countdown appears, and how long "Now" stays after it
    public static let remindMinutes: Double = 10
    public static let nowMinutes: Double = 15

    public struct Method: Sendable {
        public let key: String, label: String
        let subuh: Double, isyak: Double, isyakMinutes: Double   // minutes after Maghrib; 0 = use the angle
    }
    public static let methods: [Method] = [
        Method(key: "jakim", label: "Malaysia (JAKIM)", subuh: 18, isyak: 18, isyakMinutes: 0),
        Method(key: "sea", label: "Singapore, Indonesia, Brunei", subuh: 20, isyak: 18, isyakMinutes: 0),
        Method(key: "mwl", label: "Muslim World League", subuh: 18, isyak: 17, isyakMinutes: 0),
        Method(key: "isna", label: "North America (ISNA)", subuh: 15, isyak: 15, isyakMinutes: 0),
        Method(key: "egypt", label: "Egypt", subuh: 19.5, isyak: 17.5, isyakMinutes: 0),
        Method(key: "makkah", label: "Umm al-Qura, Makkah", subuh: 18.5, isyak: 0, isyakMinutes: 90),
        Method(key: "karachi", label: "Karachi", subuh: 18, isyak: 18, isyakMinutes: 0),
    ]

    public struct City: Sendable {
        public let name: String, lat: Double, lon: Double, method: String
    }
    public static let cities: [City] = [
        City(name: "Kuala Lumpur", lat: 3.139, lon: 101.687, method: "jakim"),
        City(name: "Shah Alam", lat: 3.073, lon: 101.518, method: "jakim"),
        City(name: "Seremban", lat: 2.726, lon: 101.938, method: "jakim"),
        City(name: "Melaka", lat: 2.189, lon: 102.250, method: "jakim"),
        City(name: "Johor Bahru", lat: 1.493, lon: 103.741, method: "jakim"),
        City(name: "Ipoh", lat: 4.597, lon: 101.090, method: "jakim"),
        City(name: "George Town", lat: 5.414, lon: 100.329, method: "jakim"),
        City(name: "Alor Setar", lat: 6.121, lon: 100.367, method: "jakim"),
        City(name: "Kota Bharu", lat: 6.125, lon: 102.238, method: "jakim"),
        City(name: "Kuala Terengganu", lat: 5.330, lon: 103.137, method: "jakim"),
        City(name: "Kuantan", lat: 3.807, lon: 103.326, method: "jakim"),
        City(name: "Kuching", lat: 1.553, lon: 110.359, method: "jakim"),
        City(name: "Kota Kinabalu", lat: 5.980, lon: 116.073, method: "jakim"),
        City(name: "Singapore", lat: 1.352, lon: 103.820, method: "sea"),
        City(name: "Bandar Seri Begawan", lat: 4.903, lon: 114.940, method: "sea"),
        City(name: "Jakarta", lat: -6.208, lon: 106.846, method: "sea"),
        City(name: "Makkah", lat: 21.389, lon: 39.858, method: "makkah"),
        City(name: "Madinah", lat: 24.524, lon: 39.569, method: "makkah"),
        City(name: "Dubai", lat: 25.205, lon: 55.271, method: "mwl"),
        City(name: "Cairo", lat: 30.044, lon: 31.236, method: "egypt"),
        City(name: "Istanbul", lat: 41.008, lon: 28.978, method: "mwl"),
        City(name: "Karachi", lat: 24.861, lon: 67.010, method: "karachi"),
        City(name: "Dhaka", lat: 23.810, lon: 90.413, method: "karachi"),
        City(name: "London", lat: 51.507, lon: -0.128, method: "mwl"),
        City(name: "New York", lat: 40.713, lon: -74.006, method: "isna"),
    ]

    private static func rad(_ d: Double) -> Double { d * .pi / 180 }
    private static func deg(_ r: Double) -> Double { r * 180 / .pi }
    private static func fix(_ a: Double, _ m: Double) -> Double {
        let r = a.truncatingRemainder(dividingBy: m)
        return r < 0 ? r + m : r
    }

    private static func julian(_ year: Int, _ month: Int, _ day: Int) -> Double {
        var y = Double(year), m = Double(month)
        if m <= 2 { y -= 1; m += 12 }
        let a = (y / 100).rounded(.down)
        let b = 2 - a + (a / 4).rounded(.down)
        return (365.25 * (y + 4716)).rounded(.down) + (30.6001 * (m + 1)).rounded(.down) + Double(day) + b - 1524.5
    }

    // The sun on a Julian day: its declination (degrees) and the equation of time (hours)
    private static func sun(_ jd: Double) -> (decl: Double, eqt: Double) {
        let d = jd - 2451545.0
        let g = rad(fix(357.529 + 0.98560028 * d, 360))
        let q = fix(280.459 + 0.98564736 * d, 360)
        let l = rad(fix(q + 1.915 * sin(g) + 0.020 * sin(2 * g), 360))
        let e = rad(23.439 - 0.00000036 * d)
        let ra = deg(atan2(cos(e) * sin(l), cos(l))) / 15
        return (deg(asin(sin(e) * sin(l))), q / 15 - fix(ra, 24))
    }

    // The five times as hours of the local day (16.5 = 16:30), for a clock `tz` hours ahead of UTC.
    // nil where the sun never reaches the angle that day (far north or south, in summer).
    public static func hours(year: Int, month: Int, day: Int, lat: Double, lon: Double, tz: Double,
                             method: String, hanafi: Bool) -> [Double?] {
        let m = methods.first { $0.key == method } ?? methods[0]
        let jd = julian(year, month, day) - lon / (15 * 24)
        let la = rad(lat)
        func noon(_ t: Double) -> Double { fix(12 - sun(jd + t).eqt, 24) }
        // when the sun is `angle` degrees below the horizon, before or after noon
        func atAngle(_ angle: Double, _ t: Double, before: Bool) -> Double {
            let decl = rad(sun(jd + t).decl)
            let x = (-sin(rad(angle)) - sin(decl) * sin(la)) / (cos(decl) * cos(la))
            let h = deg(acos(x)) / 15
            return noon(t) + (before ? -h : h)
        }
        let subuh = atAngle(m.subuh, 5.0 / 24, before: true)
        let zohor = noon(12.0 / 24)
        // Asar: a shadow as long as the thing (or twice, Hanafi), on top of its shadow at noon
        let tAsar = 13.0 / 24
        let factor: Double = hanafi ? 2 : 1
        let asarAngle = -deg(atan(1 / (factor + tan(rad(abs(lat - sun(jd + tAsar).decl))))))
        let asar = atAngle(asarAngle, tAsar, before: false)
        let maghrib = atAngle(0.833, 18.0 / 24, before: false)
        let isyak = m.isyakMinutes > 0 ? maghrib + m.isyakMinutes / 60 : atAngle(m.isyak, 18.0 / 24, before: false)
        return [subuh, zohor, asar, maghrib, isyak].map { h in
            let local = h + tz - lon / 15
            return local.isFinite ? local : nil
        }
    }

    // Today's and tomorrow's prayers, by this Mac's clock, in order
    public static func schedule(_ s: PrayerSettings, now: Date = Date()) -> [PrayerMoment] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm"
        var out: [PrayerMoment] = []
        for day in 0..<2 {
            guard let date = cal.date(byAdding: .day, value: day, to: cal.startOfDay(for: now)),
                  let midday = cal.date(bySettingHour: 12, minute: 0, second: 0, of: date) else { continue }
            let c = cal.dateComponents([.year, .month, .day], from: date)
            let tz = Double(TimeZone.current.secondsFromGMT(for: midday)) / 3600
            let list = hours(year: c.year ?? 2000, month: c.month ?? 1, day: c.day ?? 1, lat: s.lat, lon: s.lon, tz: tz,
                             method: s.method, hanafi: s.hanafi)
            for (i, h) in list.enumerated() {
                guard let h else { continue }
                let at = midday.addingTimeInterval(((h * 60).rounded() - 720) * 60)
                out.append(PrayerMoment(name: names[i], at: at, label: fmt.string(from: at), day: day))
            }
        }
        return out
    }
}
