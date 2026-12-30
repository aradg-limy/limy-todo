import Foundation
import Testing
import TodoCore
@testable import Todobar

@Suite struct ReminderTests {
    let now = Date(timeIntervalSince1970: 1_798_553_700)

    func meeting(_ key: String, minutes: Double) -> Meeting {
        Meeting(
            key: key, title: "Review", startsAt: now.addingTimeInterval(minutes * 60),
            endsAt: now.addingTimeInterval(minutes * 60 + 1800), joinURL: nil, answered: true)
    }

    @Test func plansOnlyRemindersStillAhead() {
        let plan = Reminder.plan(
            [meeting("late", minutes: 3), meeting("next", minutes: 30)], minutesBefore: 5, now: now)
        #expect(plan.map(\.key) == ["next"])
        #expect(plan.first?.date == now.addingTimeInterval(25 * 60))
    }

    @Test func endedMeetingsAreNotLeftOver() {
        let model = AppModel(store: TodoStore(socketPath: "/nonexistent", database: "none"), vault: SavedSecrets(Secrets()).vault)
        let info = MeetingInfo(
            key: "a", startsAt: .now.addingTimeInterval(-3600), endsAt: .now.addingTimeInterval(-60),
            joinURL: nil, answered: true)
        model.show(Snapshot(todos: [Todo(
            id: UUID(), source: .meeting, title: "Standup", status: .open, snoozedUntil: nil,
            createdAt: .now, closedAt: nil, meeting: info)]))
        #expect(model.hasNothingLeft)
        #expect(model.meetings.count == 1)
        #expect(model.badge == 0)
    }
}
