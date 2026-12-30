import Foundation
import PostgresNIO

struct AskCandidate: Sendable, Encodable {
    let channel, ts, conversation, kind: String

    init(_ post: SlackPost, _ kind: AskKind) {
        channel = post.channel
        ts = post.ts
        conversation = post.conversation
        self.kind = kind.rawValue
    }
}

struct OwnPost: Sendable, Encodable {
    let channel, conversation, ts: String
    let is_direct: Bool
    let at: Double
}

struct WaitingCheck: Sendable, Decodable {
    let channel, ts, conversation: String
    let kind: AskKind
    let is_trial: Bool
    var attempts = 0

    var key: SlackMessageKey { SlackMessageKey(channel: channel, ts: ts) }
    var time: Double { Double(ts) ?? 0 }
}

struct AskDetails: Sendable, Equatable {
    let author: String?
    let place: String?
    let snippet: String
    let permalink: String
    let hasReplied: Bool
}

struct OpenAsk: Sendable, Decodable {
    let todo: UUID?
    let ts: String?
    let channel: String
    let title: String
}

struct SlackThread: Sendable, Decodable {
    let channel, conversation: String
    let read_to: Double?
}

struct Verdict: Sendable {
    let ts: String
    let details: AskDetails
    var title: String?
    var due: String?
    var confidence: AskAnswer.Confidence?
    var followUp: OpenAsk?
}

public struct SlackWatch: Sendable, Equatable, Decodable {
    public var is_on = false
    public var trial_from: Double?
    public var trial_loaded_at: Double?
    public var caught_up_to: Double?
    public var watching_since: Double?

    public init() {}

    public var hasTrial: Bool { trial_from != nil }
    public var isLoadingTrial: Bool { trial_from != nil && trial_loaded_at == nil }
}

public struct FoundRequest: Sendable, Equatable, Identifiable, Decodable {
    public enum State: String, Sendable, Decodable { case ask, skip, followup, failed, yes, no, missed, added }

    public let channel: String
    public let ts: String
    public let state: State
    public let title: String?
    public let snippet: String?
    public let author: String?
    public let place: String?
    public let permalink: String?
    public let due_on: String?
    public let has_replied: Bool

    public var id: String { channel + ts }
    public var due: Date? { due_on.flatMap(SlackText.day) }
    public var sentAt: Date { Date(timeIntervalSince1970: Double(ts) ?? 0) }

    public init(
        channel: String, ts: String, state: State, title: String?, snippet: String?, author: String?,
        place: String?, permalink: String? = nil, due: String? = nil, hasReplied: Bool = false
    ) {
        self.channel = channel
        self.ts = ts
        self.state = state
        self.title = title
        self.snippet = snippet
        self.author = author
        self.place = place
        self.permalink = permalink
        due_on = due
        has_replied = hasReplied
    }
}

public struct SlackMute: Sendable, Equatable, Identifiable, Decodable {
    public let channel, conversation, name: String
    public var id: String { channel + conversation }
}

public struct FoundRequests: Sendable, Equatable, Decodable {
    public var watch = SlackWatch()
    public var items: [FoundRequest] = []
    public var mutes: [SlackMute] = []
    public var waiting = 0
    public var trialYes = 0
    public var trialNo = 0
    public var trialMissed = 0

    public init() {}
}

extension TodoStore {
    static let dailyCalls = 400

    public func watch() async throws -> SlackWatch {
        try await decoded(
            """
            select jsonb_build_object(
              'is_on', is_on, 'trial_from', trial_from, 'caught_up_to', caught_up_to,
              'watching_since', watching_since,
              'trial_loaded_at', extract(epoch from trial_loaded_at))::text
            from slack_watch
            """
        ).first ?? SlackWatch()
    }

    public func setWatching(_ isOn: Bool, now: Date = .now) async throws {
        let at = now.timeIntervalSince1970
        let recent = now.addingTimeInterval(-86400)
        try await perform([
            """
            insert into slack_watch (is_on, caught_up_to, watching_since)
            values (\(isOn), case when \(isOn) then \(at) end, case when \(isOn) then \(at) end)
            on conflict (id) do update
            set is_on = excluded.is_on,
                caught_up_to = case when not excluded.is_on or slack_watch.is_on then slack_watch.caught_up_to
                  when slack_watch.caught_up_to is null and slack_watch.trial_loaded_at > \(recent)
                  then extract(epoch from slack_watch.trial_loaded_at)::double precision
                  else \(at) end,
                watching_since = case when not excluded.is_on or slack_watch.is_on then slack_watch.watching_since
                  when slack_watch.caught_up_to is null and slack_watch.trial_loaded_at > \(recent)
                  then extract(epoch from slack_watch.trial_loaded_at)::double precision - 900
                  else \(at) end
            """,
        ])
    }

    public func startTrial(now: Date = .now) async throws {
        let from = now.timeIntervalSince1970 - AskFinder.trialDays * 86400
        try await run(
            """
            insert into slack_watch (trial_from) values (\(from))
            on conflict (id) do update set trial_from = excluded.trial_from, trial_loaded_at = null
            where not slack_watch.is_on
            """)
    }

    public func finishLoadingTrial(startedAt: Date) async throws {
        try await run("update slack_watch set trial_loaded_at = \(startedAt)")
    }

    public func setCaughtUp(to time: Double) async throws {
        try await run("update slack_watch set caught_up_to = greatest(caught_up_to, \(time))")
    }

    func countCall(now: Date, calendar: Calendar = .current) async throws -> Bool {
        let day = calendar.startOfDay(for: now)
        return try await run(
            """
            insert into slack_watch (calls_since, calls) values (\(day), 1)
            on conflict (id) do update
            set calls = case when slack_watch.calls_since = excluded.calls_since
                  then slack_watch.calls + 1 else 1 end,
                calls_since = excluded.calls_since
            where slack_watch.calls_since is distinct from excluded.calls_since
              or slack_watch.calls < \(Self.dailyCalls)
            returning id
            """)
    }

    func uncountCall() async throws {
        try await run("update slack_watch set calls = greatest(calls - 1, 0)")
    }

    func queue(_ candidates: [AskCandidate], isTrial: Bool, now: Date) async throws {
        guard !candidates.isEmpty else { return }
        let json = String(decoding: try JSONEncoder().encode(candidates), as: UTF8.self)
        try await perform([
            "select 1 from slack_watch for share",
            """
            insert into slack_threads (channel, conversation, last_at)
            select channel, conversation, max(ts::double precision)
            from jsonb_to_recordset(\(json)::text::jsonb) as x(
              channel text, ts text, conversation text, kind text)
            where kind in ('mention', 'thread')
            group by channel, conversation
            on conflict (channel, conversation) do update
            set last_at = greatest(slack_threads.last_at, excluded.last_at)
            """,
            """
            insert into slack_checks (channel, ts, conversation, kind, is_trial, found_at, asked_at, asked_in)
            select distinct on (x.channel, x.ts) x.channel, x.ts, x.conversation, x.kind, \(isTrial), \(now),
                   x.ts::double precision, array[x.conversation, x.ts]
            from jsonb_to_recordset(\(json)::text::jsonb) as x(
              channel text, ts text, conversation text, kind text)
            where (\(isTrial) or exists (select 1 from slack_watch where is_on))
              and not exists (
                select 1 from slack_mutes m
                where m.channel = x.channel and m.conversation in ('', x.conversation))
              and not exists (
                select 1 from slack_items i where i.channel = x.channel and i.ts = x.ts)
            order by x.channel, x.ts, x.kind
            on conflict (channel, ts) do nothing
            """,
        ])
    }

    func noteOwn(_ posts: [OwnPost]) async throws {
        guard !posts.isEmpty else { return }
        let json = String(decoding: try JSONEncoder().encode(posts), as: UTF8.self)
        try await perform([
            """
            insert into slack_threads (channel, conversation, last_at)
            select channel, conversation, max(at)
            from jsonb_to_recordset(\(json)::text::jsonb) as x(
              channel text, conversation text, is_direct boolean, at double precision)
            where not is_direct
            group by channel, conversation
            on conflict (channel, conversation) do update
            set last_at = greatest(slack_threads.last_at, excluded.last_at)
            """,
            """
            update slack_items i set has_replied = true
            from jsonb_to_recordset(\(json)::text::jsonb) as x(
              channel text, conversation text, at double precision)
            where i.is_ask and not i.has_replied and i.channel = x.channel
              and x.conversation = any(i.asked_in) and i.asked_at < x.at
            """,
            """
            update slack_checks c set has_replied = true
            from jsonb_to_recordset(\(json)::text::jsonb) as x(
              channel text, conversation text, at double precision)
            where c.state in ('ask', 'waiting') and not c.has_replied and c.channel = x.channel
              and x.conversation = any(c.asked_in) and c.asked_at < x.at
            """,
        ])
    }

    func isMyThread(_ channel: String, _ thread: String) async throws -> Bool {
        try await run(
            "select 1 from slack_threads where channel = \(channel) and conversation = \(thread)")
    }

    func unreadThreads(before start: Double) async throws -> [SlackThread] {
        try await decoded(
            """
            select jsonb_build_object(
              'channel', channel, 'conversation', conversation, 'read_to', read_to)::text
            from slack_threads
            where (tried_at is null or tried_at < \(start))
              and (read_to is null or last_at > \(start - 7 * 86400) or read_to < \(start - 86400))
            order by last_at desc
            """)
    }

    func markThread(_ thread: SlackThread, triedAt start: Double, readTo: Double) async throws {
        try await run(
            """
            update slack_threads
            set tried_at = \(start), read_to = \(readTo)
            where channel = \(thread.channel) and conversation = \(thread.conversation)
            """)
    }

    func waitingChecks(now: Date) async throws -> [WaitingCheck] {
        try await decoded(
            """
            with ready as (
              select * from slack_waiting where check_after is null or check_after <= \(now)
            ), due as (
              select channel, conversation, is_trial from ready
              group by channel, conversation, is_trial
              having is_trial or max(found_at) <= \(now.addingTimeInterval(-90))
                or min(found_at) <= \(now.addingTimeInterval(-300))
              order by is_trial, min(ts::double precision) limit 1
            )
            select jsonb_build_object(
              'channel', c.channel, 'ts', c.ts, 'conversation', c.conversation, 'kind', c.kind,
              'is_trial', c.is_trial, 'attempts', c.attempts)::text
            from ready c join due d using (channel, conversation, is_trial)
            order by c.ts::double precision limit 60
            """)
    }

    public func nextCheck(now: Date = .now) async throws -> Date? {
        try await strings(
            """
            select extract(epoch from min(at))::text from (
              select case when is_trial then min(found_at)
                else least(max(found_at) + interval '90 seconds', min(found_at) + interval '300 seconds')
                end as at
              from slack_waiting where check_after is null or check_after <= \(now)
              group by channel, conversation, is_trial
              union all
              select check_after from slack_waiting where check_after > \(now)) x
            having count(*) > 0
            """
        ).first.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    func drop(_ keys: [SlackMessageKey]) async throws {
        guard !keys.isEmpty else { return }
        let json = String(decoding: try JSONEncoder().encode(keys), as: UTF8.self)
        try await run(
            """
            update slack_checks c set state = 'gone'
            from jsonb_to_recordset(\(json)::text::jsonb) as x(channel text, ts text)
            where c.channel = x.channel and c.ts = x.ts and c.state = 'waiting'
            """)
    }

    func postpone(_ keys: [SlackMessageKey], until: Date) async throws {
        try await perform(keys.map {
            """
            update slack_checks set check_after = \(until)
            where channel = \($0.channel) and ts = \($0.ts) and state = 'waiting'
            """
        })
    }

    func retry(
        _ keys: [SlackMessageKey], after error: String, at: Date, allowed: Int,
        details: [String: AskDetails] = [:]
    ) async throws {
        try await perform(keys.map { key in
            let found = details[key.ts]
            return """
            with next as (
              select n, n >= \(allowed) as is_last from (
                select case when last_error = \(error) then attempts + 1 else 1 end as n
                from slack_checks where channel = \(key.channel) and ts = \(key.ts)) x
            )
            update slack_checks
            set attempts = n, last_error = \(error), check_after = \(at), checked_at = \(at),
                state = case when is_last then 'failed' else 'waiting' end,
                author = case when is_last then \(found?.author)::text end,
                place = case when is_last then \(found?.place)::text end,
                snippet = case when is_last then \(found?.snippet)::text end,
                permalink = case when is_last then \(found?.permalink)::text end
            from next
            where channel = \(key.channel) and ts = \(key.ts) and state = 'waiting'
            """
        })
    }

    func settle(_ channel: String, _ verdicts: [Verdict], now: Date) async throws {
        try await perform(verdicts.map { verdict in
            let state = verdict.title == nil ? "skip" : verdict.followUp == nil ? "ask" : "followup"
            let time = Double(verdict.ts) ?? 0
            return """
            with replied as (
              select has_replied or \(verdict.details.hasReplied) as is_so, is_trial,
                     array[conversation, ts] as place
              from slack_checks
              where channel = \(channel) and ts = \(verdict.ts) and state = 'waiting'
            ), chased as (
              update slack_items i
              set due_on = case when i.asked_at > \(time) then i.due_on
                    else coalesce(\(verdict.due)::text::date, i.due_on) end,
                  has_replied = case when i.asked_at > \(time) then i.has_replied else r.is_so end,
                  asked_at = greatest(i.asked_at, \(time)), asked_in = i.asked_in || r.place
              from todos t, replied r
              where t.id = i.todo_id and i.todo_id = \(verdict.followUp?.todo)::uuid
                and t.status in ('open', 'snoozed')
              returning 1
            ), chased_check as (
              update slack_checks c
              set due_on = case when c.asked_at > \(time) then c.due_on
                    else coalesce(\(verdict.due)::text::date, c.due_on) end,
                  has_replied = case when c.asked_at > \(time) then c.has_replied else r.is_so end,
                  asked_at = greatest(c.asked_at, \(time)), asked_in = c.asked_in || r.place,
                  is_trial = c.is_trial and r.is_trial
              from replied r
              where \(verdict.followUp != nil && verdict.followUp?.todo == nil) and c.channel = \(channel)
                and c.ts = \(verdict.followUp?.ts)::text and c.ts <> \(verdict.ts) and c.state = 'ask'
              returning 1
            )
            update slack_checks
            set state = case when \(state) = 'followup' and not exists (select 1 from chased)
                  and not exists (select 1 from chased_check) then 'ask' else \(state) end,
                title = \(verdict.title), due_on = \(verdict.due)::text::date,
                confidence = \(verdict.confidence?.rawValue), checked_at = \(now),
                author = \(verdict.details.author), place = \(verdict.details.place),
                snippet = \(verdict.details.snippet), permalink = \(verdict.details.permalink),
                has_replied = has_replied or \(verdict.details.hasReplied)
            where channel = \(channel) and ts = \(verdict.ts) and state = 'waiting'
            """
        })
    }

    func openAsks(_ channel: String) async throws -> [OpenAsk] {
        try await decoded(
            """
            select jsonb_build_object('todo', t.id, 'ts', i.ts, 'channel', i.channel, 'title', t.title)::text
            from slack_items i join todos t on t.id = i.todo_id
            where i.channel = \(channel) and t.status in ('open', 'snoozed') and i.in_scope
              and (i.is_ask or i.channel like 'D%')
              and not exists (
                select 1 from slack_mutes m
                where m.channel = i.channel and m.conversation in ('', i.conversation))
            union all
            select jsonb_build_object('ts', ts, 'channel', channel, 'title', title)::text
            from slack_checks where channel = \(channel) and state = 'ask'
            limit 30
            """)
    }

    public func acceptNew(now: Date = .now) async throws -> [NewAsk] {
        try await add(nil, as: "added", from: ["ask"], now: now)
    }

    public func answer(_ request: FoundRequest, isRequest: Bool, now: Date = .now) async throws {
        let key = SlackMessageKey(channel: request.channel, ts: request.ts)
        guard isRequest else {
            try await run(
                """
                update slack_checks set state = 'no', checked_at = \(now)
                where channel = \(key.channel) and ts = \(key.ts) and state = 'ask'
                """)
            return
        }
        if try await add(key, as: "yes", from: ["ask", "no"], now: now).isEmpty {
            _ = try await add(key, as: "missed", from: ["skip", "followup", "failed"], now: now)
        }
    }

    private func add(
        _ key: SlackMessageKey?, as state: String, from states: [String], now: Date
    ) async throws -> [NewAsk] {
        struct Row: Decodable {
            let id: UUID
            let title: String
            let author: String?
            let is_urgent: Bool
        }
        let rows: [Row] = try await decoded(
            """
            with picked as (
              update slack_checks set state = \(state)
              where state = any(\(states)) and coalesce(title, snippet) is not null
                and case when \(key == nil) then not is_trial
                  else channel = \(key?.channel)::text and ts = \(key?.ts)::text end
              returning *
            ), fresh as materialized (
              select gen_random_uuid() as id, p.* from picked p
              where not exists (
                select 1 from slack_items i where i.channel = p.channel and i.ts = p.ts)
            ), added as (
              insert into todos (id, source, title, created_at)
              select id, 'slack', coalesce(title, snippet), \(now) from fresh
            ), described as (
              insert into slack_items (
                todo_id, channel, ts, author, place, permalink, is_ask, kind, conversation, due_on,
                has_replied, asked_at, asked_in)
              select id, channel, ts, author, place, permalink, true, kind, conversation, due_on,
                     has_replied, asked_at, asked_in
              from fresh
            )
            select jsonb_build_object(
              'id', id, 'title', coalesce(title, snippet), 'author', author,
              'is_urgent', coalesce(confidence, '') = 'high' and not has_replied)::text
            from fresh order by ts::double precision
            """)
        return rows.map { NewAsk(todo: $0.id, title: $0.title, author: $0.author, isUrgent: $0.is_urgent) }
    }

    public func checkFailedAgain() async throws {
        try await run(
            """
            update slack_checks
            set state = 'waiting', attempts = 0, check_after = null, snippet = null, author = null,
                place = null, permalink = null
            where state = 'failed'
            """)
    }

    public func mute(_ todo: UUID) async throws {
        try await perform([
            """
            insert into slack_mutes (channel, conversation, name)
            select channel, case when kind in ('dm', 'group') then '' else conversation end,
                   case when kind = 'dm' then coalesce(author, 'someone')
                     when kind = 'group' then 'Group with ' || coalesce(author, 'someone')
                     else 'Thread in ' || coalesce(place, 'a channel') end
            from slack_items where todo_id = \(todo) and is_ask
            on conflict do nothing
            """,
            """
            delete from slack_checks c using slack_mutes m
            where c.state in ('waiting', 'failed') and m.channel = c.channel
              and m.conversation in ('', c.conversation)
            """,
        ])
    }

    public func unmute(_ mute: SlackMute) async throws {
        try await run(
            """
            delete from slack_mutes
            where channel = \(mute.channel) and conversation = \(mute.conversation)
            """)
    }

    public func foundRequests() async throws -> FoundRequests {
        struct Counts: Decodable { let waiting, yes, no, missed: Int }
        var found = FoundRequests()
        found.watch = try await watch()
        found.items = try await decoded(
            """
            select jsonb_build_object(
              'channel', channel, 'ts', ts, 'state', state, 'title', title, 'snippet', snippet,
              'author', author, 'place', place, 'permalink', permalink, 'due_on', due_on,
              'has_replied', has_replied)::text
            from slack_checks
            where (state = 'ask' and is_trial) or state = 'failed' or (state in ('skip', 'followup', 'no') and snippet is not null)
            order by state in ('ask', 'failed') desc, ts::double precision desc
            limit 300 + (select count(*) from slack_checks where state in ('ask', 'failed'))
            """)
        found.mutes = try await decoded(
            """
            select jsonb_build_object('channel', channel, 'conversation', conversation, 'name', name)::text
            from slack_mutes order by name
            """)
        if let counts: Counts = try await decoded(
            """
            select jsonb_build_object(
              'waiting', (select count(*) from slack_waiting),
              'yes', count(*) filter (where is_trial and state = 'yes'),
              'no', count(*) filter (where is_trial and state = 'no'),
              'missed', count(*) filter (where is_trial and state = 'missed'))::text
            from slack_checks
            """
        ).first {
            found.waiting = counts.waiting
            found.trialYes = counts.yes
            found.trialNo = counts.no
            found.trialMissed = counts.missed
        }
        return found
    }

    func cleanUpRequests(now: Date) async throws {
        let week = now.addingTimeInterval(-7 * 86400)
        let month = now.addingTimeInterval(-30 * 86400)
        try await perform([
            """
            update slack_checks set snippet = null, title = null, author = null, permalink = null
            where snippet is not null and state <> 'waiting' and state <> 'ask' and checked_at < \(week)
            """,
            "delete from slack_checks where found_at < \(month) and state not in ('waiting', 'ask')",
            """
            delete from slack_checks
            where state = 'waiting' and not is_trial and found_at < \(week)
              and not exists (select 1 from slack_watch where is_on)
            """,
            "delete from slack_threads where last_at < \(month.timeIntervalSince1970)",
            """
            delete from todos t using slack_items i
            where i.todo_id = t.id and i.is_ask and i.todo_ref is null and t.status = 'removed'
              and t.closed_at < \(month)
            """,
        ])
    }

    private func decoded<Value: Decodable>(_ query: PostgresQuery) async throws -> [Value] {
        try await strings(query).map { try JSONDecoder().decode(Value.self, from: Data($0.utf8)) }
    }
}
