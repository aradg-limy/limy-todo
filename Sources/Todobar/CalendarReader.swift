import EventKit
import Foundation
import TodoCore

nonisolated struct CalendarInfo: Sendable, Identifiable, Equatable {
    let id: String
    let title: String
    let account: String
}

nonisolated enum CalendarError: Error {
    case noAccess, noCalendars
}

actor CalendarReader {
    private let store = EKEventStore()

    func requestAccess() async throws -> Bool {
        try await store.requestFullAccessToEvents()
    }

    func calendars() -> [CalendarInfo] {
        store.calendars(for: .event)
            .map { CalendarInfo(id: $0.calendarIdentifier, title: $0.title, account: $0.source?.title ?? "") }
            .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
    }

    func askForFreshData() {
        store.refreshSourcesIfNecessary()
    }

    func meetings(from start: Date, to end: Date, hiding hidden: Set<String>) throws -> [Meeting] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            throw CalendarError.noAccess
        }
        let all = store.calendars(for: .event)
        guard !all.isEmpty else { throw CalendarError.noCalendars }
        let chosen = all.filter { !hidden.contains($0.calendarIdentifier) }
        guard !chosen.isEmpty else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: chosen)
        return store.events(matching: predicate).compactMap(Self.meeting)
    }

    private static func meeting(_ event: EKEvent) -> Meeting? {
        guard !event.isAllDay, event.status != .canceled, let start = event.startDate,
            let end = event.endDate
        else { return nil }
        let mine = event.attendees?.first { $0.isCurrentUser }?.participantStatus
        guard mine != .declined else { return nil }
        let repeats = event.hasRecurrenceRules || event.isDetached
        return Meeting(
            key: Meeting.key(
                externalID: event.calendarItemExternalIdentifier ?? event.calendarItemIdentifier,
                occurrence: repeats ? event.occurrenceDate : nil),
            title: event.title ?? "", startsAt: start, endsAt: end,
            joinURL: MeetingLink.find(in: [event.url?.absoluteString, event.location, event.notes]),
            answered: mine != .pending)
    }
}
