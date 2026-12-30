import Foundation
import PostgresNIO

struct SlackMark: Sendable, Decodable {
    let channel: String
    let ts: String
    let emoji: String
    let at: Double

    var key: SlackMessageKey { SlackMessageKey(channel: channel, ts: ts) }
}

struct SlackChange: Sendable, Decodable {
    let todo: UUID
    let token: UUID
    let goal: LinearChange.Goal
    let ref: String
    let title: String
    let attempts: Int
    let isSent: Bool
}

extension TodoStore {
    public func record(_ reaction: SlackReaction, onlyIfKnown: Bool = false) async throws {
        try await run(
            """
            with changed as (
              insert into slack_marks (channel, ts, emoji, active, changed_at, needs_todo)
              select \(reaction.channel), \(reaction.ts), \(reaction.emoji), \(reaction.isAdded),
                     \(reaction.at), \(reaction.isAdded)
              where not \(onlyIfKnown) or exists (
                select 1 from slack_marks
                where channel = \(reaction.channel) and ts = \(reaction.ts)
                  and emoji = \(reaction.emoji))
              on conflict (channel, ts, emoji) do update
              set active = excluded.active, changed_at = excluded.changed_at, is_old = false,
                  needs_todo = excluded.active
              where excluded.changed_at > slack_marks.changed_at
              returning channel, ts, emoji, active
            )
            delete from todos t using slack_items i, changed c
            where not c.active and i.todo_id = t.id and i.channel = c.channel and i.ts = c.ts
              and i.todo_ref is null and not i.is_ask and t.status in ('open', 'snoozed')
              and not exists (
                select 1 from slack_marks m
                where m.channel = c.channel and m.ts = c.ts and m.emoji <> c.emoji
                  and m.active and not m.is_old)
            """)
    }

    func applyMarks(_ found: Set<SlackMarkKey>, emoji: String, at start: Double) async throws {
        let json = String(decoding: try JSONEncoder().encode(Array(found)), as: UTF8.self)
        try await perform([
            """
            insert into slack_marks (channel, ts, emoji, active, changed_at, needs_todo, is_old)
            select x.channel, x.ts, \(emoji), true, case when w.is_wanted then \(start) else 0 end,
                   w.is_wanted, not k.is_known
            from jsonb_to_recordset(\(json)::text::jsonb) as x(channel text, ts text)
            cross join (
              select exists (select 1 from slack_scans where emoji = \(emoji)) as is_known) k
            left join slack_marks m
              on m.channel = x.channel and m.ts = x.ts and m.emoji = \(emoji)
            cross join lateral (
              select k.is_known and not exists (
                select 1 from slack_items i join todos t on t.id = i.todo_id
                where i.channel = x.channel and i.ts = x.ts and t.status in ('done', 'removed')
                  and (m.channel is null or t.closed_at >= to_timestamp(m.changed_at))) as is_wanted) w
            on conflict (channel, ts, emoji) do update
            set active = true, changed_at = greatest(slack_marks.changed_at, excluded.changed_at),
                needs_todo = excluded.needs_todo, is_old = excluded.is_old
            where not slack_marks.active and slack_marks.changed_at < \(start)
            """,
            "delete from slack_scans where emoji <> \(emoji)",
            "insert into slack_scans (emoji) values (\(emoji)) on conflict do nothing",
        ])
    }

    func unresolvedMarks() async throws -> [SlackMark] {
        try await strings(
            """
            select jsonb_build_object(
              'channel', channel, 'ts', ts, 'emoji', emoji, 'at', changed_at)::text
            from slack_marks where needs_todo and active order by changed_at, channel, ts limit 50
            """
        ).map { try JSONDecoder().decode(SlackMark.self, from: Data($0.utf8)) }
    }

    func emojisInUse() async throws -> Set<String> {
        Set(try await strings(
            """
            select distinct m.emoji from slack_marks m
            join slack_items i on i.channel = m.channel and i.ts = m.ts and i.todo_ref is null
            join todos t on t.id = i.todo_id and t.status in ('open', 'snoozed')
            where m.active and not m.is_old
            """))
    }

    func unseenMarks(
        _ emoji: String, found: Set<SlackMarkKey>, before start: Double
    ) async throws -> [SlackMark] {
        let json = String(decoding: try JSONEncoder().encode(Array(found)), as: UTF8.self)
        return try await strings(
            """
            select jsonb_build_object(
              'channel', m.channel, 'ts', m.ts, 'emoji', m.emoji, 'at', m.changed_at)::text
            from slack_marks m
            left join slack_items i on i.channel = m.channel and i.ts = m.ts and i.todo_ref is null
            left join todos t on t.id = i.todo_id and t.status in ('open', 'snoozed')
            where m.active and m.changed_at < \(start)
              and (m.emoji = \(emoji) or (t.id is not null and not m.is_old))
              and not exists (
                select 1 from jsonb_to_recordset(\(json)::text::jsonb)
                  as x(channel text, ts text, emoji text)
                where x.channel = m.channel and x.ts = m.ts and x.emoji = m.emoji)
            order by t.id is null, random() limit 30
            """
        ).map { try JSONDecoder().decode(SlackMark.self, from: Data($0.utf8)) }
    }

    func dropMark(_ mark: SlackMark) async throws {
        try await run(
            """
            update slack_marks set needs_todo = false
            where channel = \(mark.channel) and ts = \(mark.ts) and emoji = \(mark.emoji)
              and changed_at = \(mark.at)
            """)
    }

    func saveMarked(_ mark: SlackMark, _ details: SlackDetails, now: Date) async throws {
        let id = UUID()
        try await perform([
            """
            with wanted as (
              select channel, ts from slack_marks
              where channel = \(mark.channel) and ts = \(mark.ts) and emoji = \(mark.emoji)
                and changed_at = \(mark.at) and active and needs_todo
              for update
            ), fresh as (
              select w.* from wanted w where not exists (
                select 1 from slack_items i where i.channel = w.channel and i.ts = w.ts)
            ), again as (
              update slack_items i
              set todo_ref = null, in_scope = true, is_missing = false, problem = null,
                  author = coalesce(\(details.author), i.author),
                  place = coalesce(\(details.place), i.place),
                  permalink = coalesce(\(details.permalink), i.permalink)
              from wanted w, todos o
              where i.channel = w.channel and i.ts = w.ts and o.id = i.todo_id
                and ((o.status in ('done', 'removed') and o.closed_at < to_timestamp(\(mark.at)))
                     or (o.status in ('open', 'snoozed') and not i.in_scope))
              returning i.todo_id
            ), reopened as (
              update todos t
              set status = 'open', closed_at = null, snoozed_until = null, title = \(details.title)
              from again a where t.id = a.todo_id
            ), forgotten as (
              delete from pending_actions p using again a where p.todo_id = a.todo_id
            ), cancelled as (
              delete from slack_changes c using again a where c.todo_id = a.todo_id
            )
            insert into todos (id, source, title, created_at)
            select \(id), 'slack', \(details.title), \(now) from fresh
            """,
            """
            insert into slack_items (todo_id, channel, ts, author, place, permalink)
            select id, \(mark.channel), \(mark.ts), \(details.author), \(details.place),
                   \(details.permalink)
            from todos where id = \(id)
            """,
            """
            update slack_marks set needs_todo = false
            where channel = \(mark.channel) and ts = \(mark.ts) and emoji = \(mark.emoji)
              and changed_at = \(mark.at)
            """,
        ])
    }

    func knownSlackTodos() async throws -> Set<String> {
        Set(try await strings("select todo_ref from slack_items where todo_ref is not null"))
    }

    func applySlackTodos(
        _ rows: [SlackTodoRow], snoozed: [String], isCertain: Bool, now: Date
    ) async throws {
        let json = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        let listed = rows.map(\.ref) + snoozed
        let settling = now.addingTimeInterval(-SlackSync.settleTime)
        try await perform([
            """
            select t.id from todos t join slack_items i on i.todo_id = t.id
            order by t.id for update of t
            """,
            """
            with incoming as (
              select distinct on (channel, ts) * from jsonb_to_recordset(\(json)::text::jsonb) as x(
                ref text, title text, channel text, ts text, created double precision)
              where channel is not null and ts is not null
              order by channel, ts, ref
            ), linked as (
              update slack_items i
              set todo_ref = x.ref, in_scope = true, is_missing = false, problem = null
              from incoming x, slack_items o
              where i.channel = x.channel and i.ts = x.ts and o.todo_id = i.todo_id
                and (i.todo_ref is null or not i.todo_ref = any(\(listed)))
                and not exists (select 1 from slack_items k where k.todo_ref = x.ref)
                and not exists (select 1 from slack_changes c where c.todo_id = i.todo_id)
              returning i.todo_id, o.todo_ref is not null as was_linked, x.title, x.created
            ), kept as (
              insert into slack_changes (todo_id, goal, send_after)
              select t.id, 'done', t.closed_at + make_interval(secs => \(Self.undoWindow))
              from linked l join todos t on t.id = l.todo_id
              where t.status = 'done' and not l.was_linked and to_timestamp(l.created) <= t.closed_at
                and t.closed_at >= coalesce(
                  (select last_success from source_health where source = 'slack'),
                  '-infinity') - interval '2 minutes'
              returning todo_id
            )
            update todos t
            set status = 'open', closed_at = null,
                title = case when t.title = 'Slack message' then l.title else t.title end
            from linked l
            where t.id = l.todo_id
              and (t.status = 'done'
                   or (t.status = 'removed'
                       and (l.was_linked or to_timestamp(l.created) > t.closed_at)))
              and not exists (select 1 from kept k where k.todo_id = l.todo_id)
            """,
            """
            with incoming as (
              select distinct on (ref) * from jsonb_to_recordset(\(json)::text::jsonb) as x(
                ref text, title text, channel text, ts text, permalink text, author text, place text,
                is_new boolean)
              order by ref
            ), fresh as materialized (
              select gen_random_uuid() as todo_id, x.* from incoming x
              where x.is_new
                and not exists (select 1 from slack_items i where i.todo_ref = x.ref)
                and not exists (
                  select 1 from slack_items i where i.channel = x.channel and i.ts = x.ts)
                and not exists (
                  select 1 from incoming e
                  where e.channel = x.channel and e.ts = x.ts and e.ref < x.ref)
            ), added as (
              insert into todos (id, source, title, created_at)
              select todo_id, 'slack', title, \(now) from fresh
            )
            insert into slack_items (todo_id, channel, ts, todo_ref, author, place, permalink)
            select todo_id, channel, ts, ref, author, place, permalink from fresh
            """,
            """
            with refreshed as (
              update slack_items i
              set in_scope = i.todo_ref = any(\(rows.map(\.ref))), is_missing = false,
                  problem = case
                    when u.status = 'done' and i.todo_ref = any(\(rows.map(\.ref)))
                      and not exists (select 1 from slack_changes c where c.todo_id = i.todo_id)
                      and not coalesce(i.settled_at > \(settling), false)
                    then null else i.problem end
              from todos u
              where u.id = i.todo_id and i.todo_ref = any(\(listed))
              returning i.todo_id, i.in_scope,
                exists (select 1 from slack_changes c where c.todo_id = i.todo_id)
                  or coalesce(i.settled_at > \(settling), false) as held
            )
            update todos t set status = 'open', closed_at = null
            from refreshed r
            where t.id = r.todo_id and t.status = 'done' and r.in_scope and not r.held
            """,
            """
            with missing as (
              update slack_items i
              set is_missing = true,
                  problem = case
                    when u.status in ('open', 'snoozed') and (o.is_missing or \(isCertain))
                    then null else i.problem end
              from slack_items o, todos u
              where o.todo_id = i.todo_id and u.id = i.todo_id and i.todo_ref is not null
                and not i.todo_ref = any(\(listed))
                and not exists (select 1 from slack_changes c where c.todo_id = i.todo_id)
                and not coalesce(i.settled_at > \(settling), false)
              returning i.todo_id, o.is_missing as was_missing
            ), closed as (
              select m.todo_id from missing m join todos t on t.id = m.todo_id
              where (m.was_missing or \(isCertain)) and t.status in ('open', 'snoozed')
            ), dropped as (
              delete from pending_actions p using closed c where p.todo_id = c.todo_id
            )
            update todos t set status = 'done', closed_at = \(now), snoozed_until = null
            from closed c where t.id = c.todo_id
            """,
        ])
    }

    func slackName(_ id: String) async throws -> SlackName? {
        struct Row: Decodable {
            let name: String
            let is_bot: Bool
        }
        return try await strings(
            """
            select jsonb_build_object('name', name, 'is_bot', is_bot)::text from slack_names
            where id = \(id) and fetched_at > now() - interval '7 days'
            """
        ).first.map { try JSONDecoder().decode(Row.self, from: Data($0.utf8)) }
            .map { SlackName(name: $0.name, isBot: $0.is_bot) }
    }

    func setSlackName(_ id: String, _ name: String, isBot: Bool = false) async throws {
        try await run(
            """
            insert into slack_names (id, name, is_bot) values (\(id), \(name), \(isBot))
            on conflict (id) do update
            set name = excluded.name, is_bot = excluded.is_bot, fetched_at = now()
            """)
    }

    func dueSlackChanges(now: Date) async throws -> [SlackChange] {
        try await strings(
            """
            select jsonb_build_object(
              'todo', c.todo_id, 'token', c.token, 'goal', c.goal, 'ref', i.todo_ref,
              'title', t.title, 'attempts', c.attempts, 'isSent', c.is_sent)::text
            from slack_changes c join slack_items i on i.todo_id = c.todo_id
            join todos t on t.id = c.todo_id
            where c.send_after <= \(now) and i.todo_ref is not null
            order by c.send_after, c.todo_id
            """
        ).map { try JSONDecoder().decode(SlackChange.self, from: Data($0.utf8)) }
    }

    public func nextSlackChange() async throws -> Date? {
        try await strings(
            """
            select extract(epoch from min(send_after))::text from slack_changes having count(*) > 0
            """
        ).first.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    func markSlackSending(_ change: SlackChange) async throws -> Bool {
        try await run(
            """
            update slack_changes set is_sent = true
            where todo_id = \(change.todo) and token = \(change.token) returning todo_id
            """)
    }

    func forgetSlackSending(_ change: SlackChange) async throws {
        guard !change.isSent else { return }
        try await run(
            """
            update slack_changes set is_sent = false
            where todo_id = \(change.todo) and token = \(change.token)
            """)
    }

    func postponeSlack(_ change: SlackChange, until: Date, attempts: Int) async throws {
        try await run(
            """
            update slack_changes set send_after = \(until), attempts = \(attempts)
            where todo_id = \(change.todo) and token = \(change.token)
            """)
    }

    func finishSlack(_ change: SlackChange, now: Date) async throws {
        try await perform([
            "update slack_items set settled_at = \(now) where todo_id = \(change.todo)",
            """
            delete from slack_changes where todo_id = \(change.todo) and token = \(change.token)
            """,
        ])
    }

    func refuseSlack(_ change: SlackChange, reason: String, now: Date) async throws -> Bool {
        let status = change.goal == .done ? Status.open : .done
        let closed: Date? = change.goal == .done ? nil : now
        return try await run(
            """
            with dropped as (
              delete from slack_changes where todo_id = \(change.todo) and token = \(change.token)
              returning todo_id, goal
            ), noted as (
              update slack_items i set problem = \(reason)
              from dropped d where i.todo_id = d.todo_id
            )
            update todos t
            set status = \(status.rawValue), closed_at = \(closed), snoozed_until = null
            from dropped d
            where t.id = d.todo_id and (t.status = 'done') = (d.goal = 'done')
            returning t.id
            """)
    }

    public func forgetSlack() async throws {
        try await perform([
            "delete from todos where source = 'slack'",
            "delete from slack_marks",
            "delete from slack_scans",
            "delete from slack_names",
            "delete from slack_checks",
            "delete from slack_threads",
            "delete from slack_mutes",
            "delete from slack_watch",
            "delete from source_health where source = 'slack'",
        ])
    }
}
