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
}

public struct SlackWatch: Sendable, Equatable, Decodable {
    public var is_on = false
    public var trial_from: Double?
    public var trial_loaded_at: Double?
    public var caught_up_to: Double?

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
              'trial_loaded_at', extract(epoch from trial_loaded_at))::text
            from slack_watch
            """
        ).first ?? SlackWatch()
    }

    public func setWatching(_ isOn: Bool, now: Date = .now) async throws {
        let at = now.timeIntervalSince1970
        try await perform([
            """
            insert into slack_watch (is_on, caught_up_to) values (\(isOn), \(at))
            on conflict (id) do update
            set is_on = excluded.is_on,
                caught_up_to = case when excluded.is_on and not slack_watch.is_on
                  then case when slack_watch.caught_up_to is null
                    then coalesce(extract(epoch from slack_watch.trial_loaded_at)::double precision, \(at))
                    else \(at) end
                  else slack_watch.caught_up_to end
            """,
            "delete from slack_checks where state = 'waiting' and not is_trial and not \(isOn)",
        ])
    }

    public func startTrial(now: Date = .now) async throws {
        let from = now.timeIntervalSince1970 - AskFinder.trialDays * 86400
        try await run(
            """
            insert into slack_watch (trial_from) values (\(from))
            on conflict (id) do update set trial_from = excluded.trial_from, trial_loaded_at = null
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

    func queue(_ candidates: [AskCandidate], isTrial: Bool, now: Date) async throws {
        guard !candidates.isEmpty else { return }
        let json = String(decoding: try JSONEncoder().encode(candidates), as: UTF8.self)
        try await perform([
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
            insert into slack_checks (channel, ts, conversation, kind, is_trial, found_at)
            select distinct on (channel, ts) channel, ts, conversation, kind, \(isTrial), \(now)
            from jsonb_to_recordset(\(json)::text::jsonb) as x(
              channel text, ts text, conversation text, kind text)
            where not exists (
                select 1 from slack_mutes m
                where m.channel = x.channel and m.conversation in ('', x.conversation))
              and not exists (
                select 1 from slack_items i where i.channel = x.channel and i.ts = x.ts)
            order by channel, ts, kind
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
              and i.conversation = x.conversation and i.ts::double precision < x.at
            """,
            """
            update slack_checks c set has_replied = true
            from jsonb_to_recordset(\(json)::text::jsonb) as x(
              channel text, conversation text, at double precision)
            where c.state = 'ask' and not c.has_replied and c.channel = x.channel
              and c.conversation = x.conversation and c.ts::double precision < x.at
            """,
        ])
    }

    func isMyThread(_ channel: String, _ thread: String) async throws -> Bool {
        try await run(
            "select 1 from slack_threads where channel = \(channel) and conversation = \(thread)")
    }

    func myThreads(since: Double) async throws -> [SlackThread] {
        try await decoded(
            """
            select jsonb_build_object('channel', channel, 'conversation', conversation)::text
            from slack_threads where last_at >= \(since)
            order by last_at desc limit 40
            """)
    }

    func waitingChecks(now: Date) async throws -> [WaitingCheck] {
        try await decoded(
            """
            with due as (
              select channel, conversation, is_trial from slack_checks
              where state = 'waiting' and (check_after is null or check_after <= \(now))
              group by channel, conversation, is_trial
              having is_trial or max(found_at) <= \(now.addingTimeInterval(-90))
                or min(found_at) <= \(now.addingTimeInterval(-300))
              order by is_trial, min(ts::double precision) limit 1
            )
            select jsonb_build_object(
              'channel', c.channel, 'ts', c.ts, 'conversation', c.conversation, 'kind', c.kind,
              'is_trial', c.is_trial)::text
            from slack_checks c join due d using (channel, conversation, is_trial)
            where c.state = 'waiting' and (c.check_after is null or c.check_after <= \(now))
            order by c.ts::double precision limit 60
            """)
    }

    public func nextCheck(now: Date = .now) async throws -> Date? {
        try await strings(
            """
            select extract(epoch from min(at))::text from (
              select greatest(
                case when is_trial then min(found_at)
                  else least(max(found_at) + interval '90 seconds', min(found_at) + interval '300 seconds') end,
                min(coalesce(check_after, found_at))) as at
              from slack_checks where state = 'waiting'
              group by channel, conversation, is_trial, check_after) x
            having count(*) > 0
            """
        ).first.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    func drop(_ keys: [SlackMessageKey]) async throws {
        guard !keys.isEmpty else { return }
        let json = String(decoding: try JSONEncoder().encode(keys), as: UTF8.self)
        try await run(
            """
            update slack_checks c set state = 'gone', snippet = null, title = null
            from jsonb_to_recordset(\(json)::text::jsonb) as x(channel text, ts text)
            where c.channel = x.channel and c.ts = x.ts and c.state = 'waiting'
            """)
    }

    func retry(_ keys: [SlackMessageKey], at: Date, allowed: Int) async throws {
        let json = String(decoding: try JSONEncoder().encode(keys), as: UTF8.self)
        try await run(
            """
            update slack_checks c
            set attempts = c.attempts + 1, check_after = \(at),
                state = case when c.attempts + 1 >= \(allowed) then 'failed' else 'waiting' end,
                checked_at = \(at)
            from jsonb_to_recordset(\(json)::text::jsonb) as x(channel text, ts text)
            where c.channel = x.channel and c.ts = x.ts and c.state = 'waiting'
            """)
    }

    func describe(_ channel: String, _ details: [String: AskDetails]) async throws {
        try await perform(details.map { ts, found in
            """
            update slack_checks
            set author = \(found.author), place = \(found.place), snippet = \(found.snippet),
                permalink = \(found.permalink), has_replied = \(found.hasReplied)
            where channel = \(channel) and ts = \(ts) and state = 'waiting'
            """
        })
    }

    func settle(
        _ key: SlackMessageKey, as state: String, title: String?, due: String?,
        confidence: AskAnswer.Confidence?, now: Date
    ) async throws {
        try await run(
            """
            update slack_checks
            set state = \(state), title = \(title), due_on = \(due)::text::date,
                confidence = \(confidence?.rawValue), checked_at = \(now)
            where channel = \(key.channel) and ts = \(key.ts) and state = 'waiting'
            """)
    }

    func openAsks(_ channel: String) async throws -> [OpenAsk] {
        try await decoded(
            """
            select jsonb_build_object('todo', t.id, 'ts', i.ts, 'channel', i.channel, 'title', t.title)::text
            from slack_items i join todos t on t.id = i.todo_id
            where i.channel = \(channel) and t.status in ('open', 'snoozed') and i.in_scope
            union all
            select jsonb_build_object('ts', ts, 'channel', channel, 'title', title)::text
            from slack_checks where channel = \(channel) and state = 'ask'
            limit 30
            """)
    }

    func chase(_ ask: OpenAsk, due: String?) async throws {
        if let todo = ask.todo {
            try await run(
                """
                update slack_items
                set due_on = coalesce(\(due)::text::date, due_on), has_replied = false
                where todo_id = \(todo) and is_ask
                """)
        } else {
            try await run(
                """
                update slack_checks
                set due_on = coalesce(\(due)::text::date, due_on), has_replied = false
                where channel = \(ask.channel) and ts = \(ask.ts) and state = 'ask'
                """)
        }
    }

    func accept(_ key: SlackMessageKey, now: Date) async throws -> UUID? {
        try await add(key, as: "added", from: ["ask"], now: now)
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
        if try await add(key, as: "yes", from: ["ask", "no"], now: now) == nil {
            _ = try await add(key, as: "missed", from: ["skip", "followup", "failed"], now: now)
        }
    }

    private func add(
        _ key: SlackMessageKey, as state: String, from states: [String], now: Date
    ) async throws -> UUID? {
        try await strings(
            """
            with picked as (
              update slack_checks set state = \(state)
              where channel = \(key.channel) and ts = \(key.ts) and state = any(\(states))
                and coalesce(title, snippet) is not null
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
                todo_id, channel, ts, author, place, permalink, is_ask, conversation, due_on, has_replied)
              select id, channel, ts, author, place, permalink, true, conversation, due_on, has_replied
              from fresh
            )
            select id::text from fresh
            """
        ).first.flatMap(UUID.init)
    }

    public func checkFailedAgain() async throws {
        try await run(
            "update slack_checks set state = 'waiting', attempts = 0, check_after = null where state = 'failed'")
    }

    public func mute(_ todo: UUID) async throws {
        try await perform([
            """
            insert into slack_mutes (channel, conversation, name)
            select i.channel, case when c.kind in ('dm', 'group') then '' else i.conversation end,
                   case when c.kind = 'dm' then coalesce(i.author, 'someone')
                     when c.kind = 'group' then 'Group with ' || coalesce(i.author, 'someone')
                     else 'Thread in ' || coalesce(i.place, 'a channel') end
            from slack_items i join slack_checks c on c.channel = i.channel and c.ts = i.ts
            where i.todo_id = \(todo) and i.is_ask
            on conflict do nothing
            """,
            """
            delete from slack_checks c using slack_mutes m
            where c.state = 'waiting' and m.channel = c.channel and m.conversation in ('', c.conversation)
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
            where state in ('ask', 'skip', 'followup', 'failed', 'no') and snippet is not null
            order by ts::double precision desc limit 300
            """)
        found.mutes = try await decoded(
            """
            select jsonb_build_object('channel', channel, 'conversation', conversation, 'name', name)::text
            from slack_mutes order by name
            """)
        if let counts: Counts = try await decoded(
            """
            select jsonb_build_object(
              'waiting', count(*) filter (where state = 'waiting'),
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
            "delete from slack_checks where found_at < \(month)",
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
