import Foundation
import PostgresNIO

public struct LinearSync: Sendable {
    let client: LinearClient
    let store: TodoStore

    public init(client: LinearClient, store: TodoStore) {
        self.client = client
        self.store = store
    }

    public func run(now: Date = .now) async throws {
        let me = try await client.viewer()
        let open = try await client.openIssues()
        let known = try await store.trackedIssueIDs()
        let current = Set(open.map(\.id))
        let missing = known.filter { !current.contains($0) }
        let looked = missing.isEmpty ? [] : try await client.issues(ids: missing)
        let found = Dictionary(looked.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var changed = open
        var outOfScope: [String] = []
        var finished: [FinishedIssue] = []
        var gone: [String] = []
        for id in missing {
            guard let issue = found[id], issue.trashed != true, issue.belongs(to: me.id) else {
                gone.append(id)
                continue
            }
            if issue.state.type == "completed" {
                finished.append(FinishedIssue(
                    id: id, state: issue.state, date: Self.date(issue.completedAt) ?? now))
            } else if issue.archivedAt != nil || ["canceled", "duplicate"].contains(issue.state.type) {
                gone.append(id)
            } else if issue.isInScope(for: me.id) {
                changed.append(issue)
            } else {
                outOfScope.append(id)
            }
        }
        try await store.applyLinear(
            open: changed, me: me.id, finished: finished, outOfScope: outOfScope, gone: gone, now: now)
    }

    private static func date(_ text: String?) -> Date? {
        text.flatMap { try? Date($0, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) }
    }
}

struct FinishedIssue: Sendable {
    let id: String
    let state: LinearIssue.State
    let date: Date
}

extension TodoStore {
    func trackedIssueIDs() async throws -> [String] {
        try await strings(
            """
            select l.issue_id from linear_issues l join todos t on t.id = l.todo_id
            where t.status <> 'done' order by l.issue_id
            """)
    }

    func applyLinear(
        open: [LinearIssue], me: String, finished: [FinishedIssue], outOfScope: [String],
        gone: [String], now: Date
    ) async throws {
        struct Row: Encodable {
            let issue_id, identifier, title, url, team_id, state_id, state_name, state_type: String
            let priority: Int
            let has_cycle, assigned_to_me: Bool
            let assignee_name: String?
        }
        let rows = open.map {
            Row(
                issue_id: $0.id, identifier: $0.identifier,
                title: $0.title.isEmpty ? $0.identifier : $0.title, url: $0.url,
                team_id: $0.team.id, state_id: $0.state.id, state_name: $0.state.name,
                state_type: $0.state.type, priority: $0.priority, has_cycle: $0.cycle != nil,
                assigned_to_me: $0.assignee?.id == me, assignee_name: $0.assignee?.name)
        }
        let json = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        let settling = now.addingTimeInterval(-LinearSync.settleTime)
        var queries: [PostgresQuery] = [
            """
            select t.id from todos t join linear_issues l on l.todo_id = t.id
            order by t.id for update of t
            """,
            """
            with incoming as (
              select * from jsonb_to_recordset(\(json)::text::jsonb) as x(
                issue_id text, identifier text, title text, url text, team_id text,
                state_id text, state_name text, state_type text, priority integer,
                has_cycle boolean, assigned_to_me boolean, assignee_name text)
            ), fresh as materialized (
              select gen_random_uuid() as todo_id, i.* from incoming i
              where not exists (select 1 from linear_issues l where l.issue_id = i.issue_id)
            ), added as (
              insert into todos (id, source, title, created_at)
              select todo_id, 'linear', title, \(now) from fresh
            )
            insert into linear_issues
              (todo_id, issue_id, identifier, url, team_id, state_id, state_name, state_type, priority,
               has_cycle, assigned_to_me, assignee_name)
            select todo_id, issue_id, identifier, url, team_id, state_id, state_name, state_type, priority,
                   has_cycle, assigned_to_me, assignee_name
            from fresh
            """,
            """
            with incoming as (
              select * from jsonb_to_recordset(\(json)::text::jsonb) as x(
                issue_id text, identifier text, title text, url text, team_id text,
                state_id text, state_name text, state_type text, priority integer,
                has_cycle boolean, assigned_to_me boolean, assignee_name text)
            ), refreshed as (
              update linear_issues l
              set identifier = i.identifier, url = i.url, team_id = i.team_id, state_id = i.state_id,
                  state_name = i.state_name, state_type = i.state_type, priority = i.priority,
                  has_cycle = i.has_cycle, assigned_to_me = i.assigned_to_me,
                  assignee_name = i.assignee_name, in_scope = true,
                  problem = case
                    when l.state_id <> i.state_id or (i.assigned_to_me and not l.assigned_to_me)
                    then null else l.problem end
              from incoming i where l.issue_id = i.issue_id
              returning l.todo_id, i.title,
                exists (select 1 from linear_changes c where c.todo_id = l.todo_id)
                  or coalesce(l.settled_at > \(settling), false) as held
            )
            update todos t
            set title = r.title,
                status = case when t.status = 'done' and not r.held then 'open' else t.status end,
                closed_at = case when t.status = 'done' and not r.held then null else t.closed_at end
            from refreshed r where t.id = r.todo_id
            """,
        ]
        for issue in finished {
            queries.append(
                """
                with closed as (
                  update linear_issues l
                  set state_id = \(issue.state.id), state_name = \(issue.state.name),
                      state_type = \(issue.state.type), problem = null,
                      reopen_state_id = null
                  where l.issue_id = \(issue.id)
                    and not exists (select 1 from linear_changes c where c.todo_id = l.todo_id)
                    and not coalesce(l.settled_at > \(settling), false)
                  returning l.todo_id
                ), dropped as (
                  delete from pending_actions p using closed c, todos o
                  where p.todo_id = c.todo_id and o.id = c.todo_id and o.status in ('open', 'snoozed')
                )
                update todos t set status = 'done', closed_at = \(issue.date), snoozed_until = null
                from closed where t.id = closed.todo_id and t.status in ('open', 'snoozed')
                """)
        }
        if !outOfScope.isEmpty {
            queries.append(
                "update linear_issues set in_scope = false where issue_id = any(\(outOfScope))")
        }
        if !gone.isEmpty {
            queries.append(
                """
                delete from todos t using linear_issues l
                where l.todo_id = t.id and l.issue_id = any(\(gone))
                """)
        }
        try await perform(queries)
    }

    public func forgetLinear() async throws {
        try await perform([
            "delete from todos where source = 'linear'",
            "delete from source_health where source = 'linear'",
        ])
    }

    public func recordSuccess(_ source: Source, now: Date = .now) async throws {
        try await run(
            """
            insert into source_health (source, last_success) values (\(source.rawValue), \(now))
            on conflict (source) do update
            set last_success = excluded.last_success, failing_since = null, problem = null
            """)
    }

    public func recordFailure(_ source: Source, _ problem: String, now: Date = .now) async throws {
        try await run(
            """
            insert into source_health (source, failing_since, problem)
            values (\(source.rawValue), \(now), \(problem))
            on conflict (source) do update
            set failing_since = coalesce(source_health.failing_since, excluded.failing_since),
                problem = excluded.problem
            """)
    }
}
