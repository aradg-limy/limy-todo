import Foundation

public enum Snooze: String, Sendable, CaseIterable, Identifiable {
    case hour = "In 1 hour"
    case tomorrow = "Tomorrow morning"
    case monday = "Monday morning"

    public var id: String { rawValue }

    public func date(from now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .hour:
            return now.addingTimeInterval(3600)
        case .tomorrow:
            let day = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86400)
            return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
        case .monday:
            let match = DateComponents(hour: 9, minute: 0, weekday: 2)
            var next = calendar.nextDate(after: now, matching: match, matchingPolicy: .nextTime)
            if let found = next, calendar.isDate(found, inSameDayAs: now) {
                next = calendar.nextDate(after: found, matching: match, matchingPolicy: .nextTime)
            }
            return next ?? now.addingTimeInterval(7 * 86400)
        }
    }
}
