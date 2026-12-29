import Foundation
import PostgresNIO

public struct Meeting: Sendable, Equatable {
    public let key: String
    public let title: String
    public let startsAt: Date
    public let endsAt: Date
    public let joinURL: String?
    public let answered: Bool

    public init(
        key: String, title: String, startsAt: Date, endsAt: Date, joinURL: String?, answered: Bool
    ) {
        self.key = key
        self.title = title
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.joinURL = joinURL
        self.answered = answered
    }

    public static func key(externalID: String, occurrence: Date?) -> String {
        guard let occurrence else { return externalID }
        return "\(externalID)|\(Int(occurrence.timeIntervalSince1970))"
    }
}

public enum MeetingLink {
    private static let hosts = [
        "meet.google.com", "zoom.us", "teams.microsoft.com", "teams.live.com", "webex.com",
        "whereby.com",
    ]

    public static func find(in texts: [String?]) -> String? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        else { return nil }
        for text in texts.compactMap({ $0 }) {
            let range = NSRange(text.startIndex..., in: text)
            for match in detector.matches(in: text, range: range) {
                if let url = match.url, isAllowed(url) { return url.absoluteString }
            }
        }
        return nil
    }

    public static func isAllowed(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host()?.lowercased(), url.path().count > 1
        else { return false }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

extension TodoStore {
    public func applyMeetings(
        _ meetings: [Meeting], from start: Date, to end: Date, now: Date = .now
    ) async throws {
        struct Row: Encodable {
            let event_key, title: String
            let starts_at, ends_at: Double
            let join_url: String?
            let answered: Bool
        }
        var seen = Set<String>()
        let rows = meetings.filter { seen.insert($0.key).inserted }.map {
            Row(
                event_key: $0.key, title: $0.title.isEmpty ? "Untitled meeting" : $0.title,
                starts_at: $0.startsAt.timeIntervalSince1970,
                ends_at: max($0.startsAt, $0.endsAt).timeIntervalSince1970,
                join_url: $0.joinURL, answered: $0.answered)
        }
        let json = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        let keys = rows.map(\.event_key)
        let old = now.addingTimeInterval(-7 * 86400)
        try await perform([
            """
            with incoming as (
              select * from jsonb_to_recordset(\(json)::text::jsonb) as x(
                event_key text, title text, starts_at double precision, ends_at double precision,
                join_url text, answered boolean)
            ), fresh as materialized (
              select gen_random_uuid() as todo_id, i.* from incoming i
              where not exists (select 1 from meetings m where m.event_key = i.event_key)
            ), added as (
              insert into todos (id, source, title, created_at)
              select todo_id, 'meeting', title, \(now) from fresh
            )
            insert into meetings (todo_id, event_key, starts_at, ends_at, join_url, answered)
            select todo_id, event_key, to_timestamp(starts_at), to_timestamp(ends_at), join_url, answered
            from fresh
            """,
            """
            with incoming as (
              select * from jsonb_to_recordset(\(json)::text::jsonb) as x(
                event_key text, title text, starts_at double precision, ends_at double precision,
                join_url text, answered boolean)
            ), refreshed as (
              update meetings m
              set starts_at = to_timestamp(i.starts_at), ends_at = to_timestamp(i.ends_at),
                  join_url = i.join_url, answered = i.answered
              from incoming i where m.event_key = i.event_key
              returning m.todo_id, i.title
            )
            update todos t set title = r.title from refreshed r where t.id = r.todo_id
            """,
            """
            delete from todos t using meetings m
            where m.todo_id = t.id
              and ((m.starts_at < \(end) and m.ends_at > \(start) and not m.event_key = any(\(keys)))
                   or m.ends_at < \(old))
            """,
        ])
    }

    public func upcomingMeetings(from now: Date, to end: Date) async throws -> [Meeting] {
        try await meetings(
            """
            select m.event_key, t.title, m.starts_at, m.ends_at, m.join_url, m.answered
            from meetings m join todos t on t.id = m.todo_id
            where t.status = 'open' and m.starts_at > \(now) and m.starts_at < \(end)
            order by m.starts_at
            """)
    }

    public func hiddenCalendars() async throws -> Set<String> {
        Set(try await strings("select calendar_id from hidden_calendars"))
    }

    public func setCalendar(_ id: String, hidden: Bool) async throws {
        if hidden {
            try await run("insert into hidden_calendars values (\(id)) on conflict do nothing")
        } else {
            try await run("delete from hidden_calendars where calendar_id = \(id)")
        }
    }
}
