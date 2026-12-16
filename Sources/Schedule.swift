import Foundation

enum RepeatMode: String, Codable, CaseIterable, Identifiable {
    case daily, weekly, monthly
    var id: Self { self }
    var label: String {
        switch self {
        case .daily: return "每天"
        case .weekly: return "每周"
        case .monthly: return "每月"
        }
    }
}

struct Reminder: Codable, Identifiable, Equatable {
    var id = UUID()
    var message = ""
    var mode = RepeatMode.weekly
    // Gregorian weekdays: Sunday = 1, Monday = 2.
    var weekdays: Set<Int> = Self.workdays
    var monthDay = 1
    var hour = 9
    var minute = 0
    var lead = 0
    var enabled = true

    static let workdays: Set<Int> = [2, 3, 4, 5, 6]
    static let weekdays: [(Int, String)] = [(2,"一"),(3,"二"),(4,"三"),(5,"四"),(6,"五"),(7,"六"),(1,"日")]
    var clock: String { String(format: "%02d:%02d", hour, minute) }
    var repeatLabel: String {
        switch mode {
        case .daily: return "每天"
        case .weekly:
            if weekdays == Self.workdays { return "周一至周五" }
            if weekdays.count == 7 { return "每天" }
            return "每周" + Self.weekdays.filter { weekdays.contains($0.0) }.map(\.1).joined(separator: "、")
        case .monthly: return "每月 \(monthDay) 日"
        }
    }
    var isValid: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && (0...23).contains(hour) && (0...59).contains(minute)
        && (0...1440).contains(lead)
        && (mode != .weekly || (!weekdays.isEmpty && weekdays.allSatisfy { (1...7).contains($0) }))
        && (mode != .monthly || (1...31).contains(monthDay))
    }
}

struct Occurrence {
    let reminder: Reminder
    let due: Date
    let fire: Date
    var key: String {
        "reminder.\(reminder.id.uuidString).\(Int(fire.timeIntervalSince1970))"
    }
}

enum Schedule {
    static func localCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        return cal
    }

    static func upcoming(_ reminder: Reminder, after now: Date, limit: Int,
                         calendar cal: Calendar = localCalendar()) -> [Occurrence] {
        guard reminder.enabled, reminder.isValid, limit > 0 else { return [] }
        var results: [Occurrence] = []
        let start = cal.startOfDay(for: now)
        // 18 months is enough to find the next occurrence even for day 31,
        // while a daily rule stops as soon as it fills the requested slots.
        for offset in 0..<550 {
            guard let day = cal.date(byAdding: .day, value: offset, to: start) else { break }
            if reminder.mode == .weekly && !reminder.weekdays.contains(cal.component(.weekday, from: day)) { continue }
            if reminder.mode == .monthly && cal.component(.day, from: day) != reminder.monthDay { continue }
            guard let due = cal.date(bySettingHour: reminder.hour, minute: reminder.minute, second: 0,
                                     of: day, matchingPolicy: .nextTime, repeatedTimePolicy: .first),
                  cal.isDate(due, inSameDayAs: day) else { continue }
            let fire = due.addingTimeInterval(-Double(reminder.lead * 60))
            guard fire > now else { continue }
            results.append(Occurrence(reminder: reminder, due: due, fire: fire))
            if results.count >= limit { break }
        }
        return results
    }

    // Same-time reminders are kept together; only the first uses a system slot.
    static func nextBatch(_ reminders: [Reminder], after now: Date,
                          calendar cal: Calendar = localCalendar()) -> [Occurrence] {
        let next = reminders.compactMap { upcoming($0, after: now, limit: 1, calendar: cal).first }
        guard let soonest = next.map(\.fire).min() else { return [] }
        return next.filter { $0.fire == soonest }.sorted { $0.key < $1.key }
    }

    static func queue(_ reminders: [Reminder], after now: Date, limit: Int = 16,
                      calendar: Calendar = localCalendar()) -> [Occurrence] {
        guard limit > 0 else { return [] }
        let candidates: [Occurrence] = reminders.flatMap { item in
            upcoming(item, after: now, limit: limit, calendar: calendar)
        }
        let ordered = candidates.sorted { left, right in
            if left.fire == right.fire { return left.key < right.key }
            return left.fire < right.fire
        }
        return Array(ordered.prefix(limit))
    }
}
