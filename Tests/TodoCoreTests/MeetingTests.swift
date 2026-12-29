import Foundation
import Testing
@testable import TodoCore

@Suite struct MeetingTests {
    let calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Jerusalem")!
        return calendar
    }()
    let now = Date(timeIntervalSince1970: 1_798_553_700)
    var day: Date { calendar.startOfDay(for: now) }
    var end: Date { day.addingTimeInterval(2 * 86400) }

    func meeting(_ key: String, _ hour: Double, _ title: String = "Design review", hours: Double = 0.5) -> Meeting {
        let start = day.addingTimeInterval(hour * 3600)
        return Meeting(
            key: key, title: title, startsAt: start, endsAt: start.addingTimeInterval(hours * 3600),
            joinURL: "https://meet.google.com/abc-defg-hij", answered: true)
    }

    func apply(_ store: TodoStore, _ meetings: [Meeting], at time: Date? = nil) async throws {
        try await store.applyMeetings(meetings, from: day, to: end, now: time ?? now)
    }

    func todos(_ store: TodoStore) async throws -> [Todo] {
        try await store.load(now: now, calendar: calendar).todos
    }

    @Test func showsOnlyTodayAndNeverDuplicates() async throws {
        try await TestDatabase.with { store, _ in
            let all = [meeting("a", 14), meeting("a", 14), meeting("b", 38)]
            try await apply(store, all)
            try await apply(store, all)
            let found = try await todos(store)
            #expect(found.count == 1)
            #expect(found.first?.source == .meeting)
            #expect(found.first?.meeting?.startsAt == day.addingTimeInterval(14 * 3600))
        }
    }

    @Test func aMovedMeetingKeepsItsState() async throws {
        try await TestDatabase.with { store, _ in
            try await apply(store, [meeting("a", 14), meeting("b", 15)])
            let id = try #require(try await todos(store).first { $0.meeting?.key == "a" }?.id)
            try await store.remove(id, now: now)
            try await apply(store, [meeting("a", 16, "Design review (moved)"), meeting("b", 15)])
            let moved = try #require(try await todos(store).first { $0.id == id })
            #expect(moved.status == .removed)
            #expect(moved.title == "Design review (moved)")
            #expect(moved.meeting?.startsAt == day.addingTimeInterval(16 * 3600))
        }
    }

    @Test func aCancelledMeetingDisappearsButOthersStay() async throws {
        try await TestDatabase.with { store, _ in
            try await store.add("Mine", now: now)
            try await apply(store, [meeting("a", 14), meeting("b", 15)])
            try await apply(store, [meeting("b", 15)])
            #expect(try await todos(store).map(\.title).sorted() == ["Design review", "Mine"])
        }
    }

    @Test func remindersSkipHiddenAndPastMeetings() async throws {
        try await TestDatabase.with { store, _ in
            try await apply(store, [meeting("past", 9), meeting("hidden", 20), meeting("next", 21)])
            let id = try #require(try await todos(store).first { $0.meeting?.key == "hidden" }?.id)
            try await store.remove(id, now: now)
            #expect(try await store.upcomingMeetings(from: now, to: end).map(\.key) == ["next"])
            try await store.undo(id)
            #expect(try await store.upcomingMeetings(from: now, to: end).map(\.key) == ["hidden", "next"])
        }
    }

    @Test func remembersHiddenCalendars() async throws {
        try await TestDatabase.with { store, _ in
            try await store.setCalendar("holidays", hidden: true)
            try await store.setCalendar("holidays", hidden: true)
            #expect(try await store.hiddenCalendars() == ["holidays"])
            try await store.setCalendar("holidays", hidden: false)
            #expect(try await store.hiddenCalendars().isEmpty)
        }
    }

    @Test func findsOnlyRealMeetingLinks() {
        #expect(MeetingLink.find(in: [nil, "Room 4", "Join: https://meet.google.com/abc-defg-hij\nBye"])
            == "https://meet.google.com/abc-defg-hij")
        #expect(MeetingLink.find(in: ["https://acme.zoom.us/j/123?pwd=x"]) == "https://acme.zoom.us/j/123?pwd=x")
        #expect(MeetingLink.find(in: ["https://notzoom.us/j/1", "https://zoom.us.evil.example/j/1"]) == nil)
        #expect(MeetingLink.find(in: ["http://zoom.us/j/1", "https://docs.google.com/x"]) == nil)
    }
}
