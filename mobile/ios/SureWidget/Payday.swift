import Foundation

/// How often an account gets paid. Set in the app (Home Screen Widget → Paydays),
/// saved in the App Group as `paydays.json` (keyed by Sure account ID), and read
/// here for the widget's payday countdown. The Dart side (`PaySchedule` in
/// mobile/lib/models/pay_schedule.dart) uses the same JSON and rules.
struct PaySchedule: Codable, Equatable, Hashable, Sendable {
    enum Frequency: String, Codable, Sendable {
        case weekly, biweekly, semimonthly, monthly
    }

    /// Day of the month meaning "the last day", whatever the month's length.
    static let lastDay = 31

    var frequency: Frequency
    /// Weekly and every-2-weeks: any payday, past or future, as "yyyy-MM-dd".
    var anchorDay: String
    /// Once a month: this day. Twice a month: this day and `secondDay`. 31 = last day.
    var firstDay: Int
    var secondDay: Int
    /// Once/twice a month: a payday on a Saturday or Sunday is paid the Friday before.
    var weekendToFriday: Bool
    /// Some banks release direct deposits up to a few days early.
    var daysEarly: Int

    private enum CodingKeys: String, CodingKey {
        case frequency, anchorDay, firstDay, secondDay, weekendToFriday, daysEarly
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        frequency = try c.decode(Frequency.self, forKey: .frequency)
        anchorDay = try c.decodeIfPresent(String.self, forKey: .anchorDay) ?? Date().isoDay
        firstDay = try c.decodeIfPresent(Int.self, forKey: .firstDay) ?? 1
        secondDay = try c.decodeIfPresent(Int.self, forKey: .secondDay) ?? 15
        weekendToFriday = try c.decodeIfPresent(Bool.self, forKey: .weekendToFriday) ?? true
        daysEarly = try c.decodeIfPresent(Int.self, forKey: .daysEarly) ?? 0
    }

    /// Whole days until the next payday: 0 = today.
    func daysUntilPayday(from date: Date, calendar: Calendar = .gregorianLocal) -> Int? {
        guard let next = nextPayday(from: date, calendar: calendar) else { return nil }
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: next).day
    }

    /// The next day money arrives (today counts), or nil if the schedule can't be worked out.
    func nextPayday(from date: Date, calendar: Calendar = .gregorianLocal) -> Date? {
        let today = calendar.startOfDay(for: date)
        let early = max(0, min(daysEarly, 6))
        let arrival = { (scheduled: Date) in calendar.date(byAdding: .day, value: -early, to: scheduled)! }
        switch frequency {
        case .weekly, .biweekly:
            guard let anchor = Date(isoDay: anchorDay).map(calendar.startOfDay) else { return nil }
            let step = frequency == .weekly ? 7 : 14
            let gap = calendar.dateComponents([.day], from: anchor, to: today).day ?? 0
            var k = Int((Double(gap) / Double(step)).rounded(.down)) - 1
            while true {
                let scheduled = calendar.date(byAdding: .day, value: k * step, to: anchor)!
                if arrival(scheduled) >= today { return arrival(scheduled) }
                k += 1
            }
        case .monthly, .semimonthly:
            let days = frequency == .monthly ? [firstDay] : [firstDay, secondDay]
            guard let thisMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: today)) else { return nil }
            var found: [Date] = []
            for offset in -1...2 {
                guard let month = calendar.date(byAdding: .month, value: offset, to: thisMonth),
                      let length = calendar.range(of: .day, in: .month, for: month)?.count else { continue }
                for day in days {
                    var paid = calendar.date(byAdding: .day, value: min(max(day, 1), length) - 1, to: month)!
                    if weekendToFriday {
                        let weekday = calendar.component(.weekday, from: paid)   // 1 = Sunday, 7 = Saturday
                        if weekday == 7 { paid = calendar.date(byAdding: .day, value: -1, to: paid)! }
                        if weekday == 1 { paid = calendar.date(byAdding: .day, value: -2, to: paid)! }
                    }
                    found.append(arrival(paid))
                }
            }
            return found.filter { $0 >= today }.min()
        }
    }

    /// "Payday today", "Payday tomorrow", "Payday in 5 days"; `short` gives
    /// "Pay today", "Pay in 1d", "Pay in 5d".
    static func countdownText(days: Int, short: Bool = false) -> String {
        switch (days, short) {
        case (0, false): return String(localized: "Payday today")
        case (1, false): return String(localized: "Payday tomorrow")
        case (_, false): return String(localized: "Payday in \(days) days")
        case (0, true): return String(localized: "Pay today")
        default: return String(localized: "Pay in \(days)d")
        }
    }
}

/// Paydays per Sure account ID, written by the app into the App Group.
enum PaydayStore {
    static let fileName = "paydays.json"

    static func load() -> [String: PaySchedule] {
        guard let url = SureWidgetStore.containerURL()?.appendingPathComponent(fileName),
              let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: PaySchedule].self, from: data)) ?? [:]
    }
}

extension Calendar {
    /// Payday dates are Gregorian ("yyyy-MM-dd", as the app writes them) in the
    /// local time zone, whatever calendar the phone displays.
    static var gregorianLocal: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }
}

extension Date {
    /// "yyyy-MM-dd" in the Gregorian calendar and local time zone.
    var isoDay: String {
        let c = Calendar.gregorianLocal.dateComponents([.year, .month, .day], from: self)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Parses "yyyy-MM-dd" (anything after the first 10 characters is ignored)
    /// as the start of that Gregorian day in the local time zone.
    init?(isoDay: String) {
        let parts = isoDay.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let date = Calendar.gregorianLocal.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else {
            return nil
        }
        self = date
    }
}
