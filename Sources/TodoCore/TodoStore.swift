import Foundation
import Logging
import PostgresNIO
import Synchronization

public final class TodoStore: Sendable {
    public static let undoWindow: TimeInterval = 10

    private struct Pool {
        let client: PostgresClient
        let runner: Task<Void, Never>

        init(_ configuration: PostgresClient.Configuration, _ logger: Logger) {
            let client = PostgresClient(configuration: configuration, backgroundLogger: logger)
            self.client = client
            self.runner = Task.detached { await client.run() }
        }
    }

    private let pool: Mutex<Pool>
    private let configuration: PostgresClient.Configuration
    private let logger: Logger
    private let timeout: Duration

    public init(
        socketPath: String,
        database: String,
        username: String = NSUserName(),
        timeout: Duration = .seconds(3)
    ) {
        var logger = Logger(label: "todobar.store")
        logger.logLevel = .critical
        var configuration = PostgresClient.Configuration(
            unixSocketPath: socketPath, username: username, password: nil, database: database)
        configuration.options.connectTimeout = .seconds(2)
        configuration.options.maximumConnections = 2
        let serverLimit = Int((timeout / .milliseconds(1)) * 0.8)
        configuration.options.additionalStartupParameters = [("statement_timeout", "\(serverLimit)")]
        self.configuration = configuration
        self.logger = logger
        self.timeout = timeout
        self.pool = Mutex(Pool(configuration, logger))
    }

    public func close() async {
        let runner = pool.withLock { $0.runner }
        runner.cancel()
        await runner.value
    }

    public func migrate() async throws {
        do {
            try await applyMigrations()
        } catch let error as PostgresTransactionError {
            throw error.closureError ?? error
        }
    }

    private func applyMigrations() async throws {
        let logger = self.logger
        try await bounded { client in
            try await client.withTransaction(logger: logger) { connection in
                try await connection.query("select pg_advisory_xact_lock(740021)", logger: logger)
                try await connection.query(
                    """
                    create table if not exists schema_migrations (
                      version integer primary key, applied_at timestamptz not null default now())
                    """, logger: logger)
                var version = 0
                let rows = try await connection.query(
                    "select coalesce(max(version), 0) from schema_migrations", logger: logger)
                for try await found in rows.decode(Int.self) { version = found }
                let supported = Migrations.all.count
                guard version <= supported else {
                    throw StoreError.newerDatabase(found: version, supported: supported)
                }
                for next in version..<supported {
                    for statement in Migrations.all[next] {
                        try await connection.query(PostgresQuery(unsafeSQL: statement), logger: logger)
                    }
                    try await connection.query(
                        "insert into schema_migrations (version) values (\(next + 1))", logger: logger)
                }
            }
        }
    }

    public func load(now: Date = .now, calendar: Calendar = .current) async throws -> Snapshot {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86400)
        let logger = self.logger
        return try await bounded { client in
            var snapshot = Snapshot()
            let rows = try await client.query(
                """
                select t.id, t.source, t.title, t.status, t.snoozed_until, t.created_at, t.closed_at,
                       t.planned, to_jsonb(l)::text, c.todo_id is not null, to_jsonb(m)::text, m.starts_at,
                       m.ends_at,
                       (to_jsonb(s) || jsonb_build_object('is_ignored', exists (
                         select 1 from slack_mutes u
                         where u.channel = s.channel and u.conversation in ('', s.conversation))))::text,
                       d.todo_id is not null
                from todos t
                left join linear_issues l on l.todo_id = t.id
                left join linear_changes c on c.todo_id = t.id
                left join meetings m on m.todo_id = t.id
                left join slack_items s on s.todo_id = t.id
                left join slack_changes d on d.todo_id = t.id
                where (t.status in ('open', 'snoozed', 'removed')
                       or (t.status = 'done' and (t.closed_at >= \(today) or c.todo_id is not null
                                                 or d.todo_id is not null)))
                  and (l.todo_id is null or l.in_scope)
                  and (s.todo_id is null or s.in_scope)
                  and not (t.status = 'removed' and s.todo_id is not null
                           and (s.is_missing or (s.todo_ref is null and not s.is_ask and not exists (
                             select 1 from slack_marks k
                             where k.channel = s.channel and k.ts = s.ts and k.active))))
                  and (m.todo_id is null or (m.starts_at < \(tomorrow) and m.ends_at > \(today)))
                order by t.created_at, t.id
                """, logger: logger)
            for try await row in rows.decode(
                (UUID, String, String, String, Date?, Date, Date?,
                 Bool, String?, Bool, String?, Date?, Date?, String?, Bool).self) {
                guard let source = Source(rawValue: row.1), let status = Status(rawValue: row.3) else {
                    throw StoreError.unreadable("todo \(row.0)")
                }
                let issue = try row.8.map { try IssueRow.decode($0).info(isWaiting: row.9) }
                var meeting: MeetingInfo?
                if let text = row.10, let start = row.11, let end = row.12 {
                    let found = try MeetingRow.decode(text)
                    meeting = MeetingInfo(
                        key: found.event_key, startsAt: start, endsAt: end, joinURL: found.join_url,
                        answered: found.answered)
                }
                snapshot.todos.append(Todo(
                    id: row.0, source: source, title: row.2, status: status,
                    snoozedUntil: row.4, createdAt: row.5, closedAt: row.6,
                    planned: row.7, issue: issue, meeting: meeting,
                    message: try row.13.map { try MessageRow.decode($0).info(isWaiting: row.14) }))
            }
            let pending = try await client.query(
                """
                select p.todo_id, t.source, t.status, p.expires_at
                from pending_actions p join todos t on t.id = p.todo_id
                where p.expires_at > \(now)
                order by p.expires_at desc limit 1
                """, logger: logger)
            for try await row in pending.decode((UUID, String, String, Date).self) {
                guard let source = Source(rawValue: row.1), let status = Status(rawValue: row.2) else {
                    throw StoreError.unreadable("pending action \(row.0)")
                }
                snapshot.pending = PendingAction(
                    todoID: row.0, source: source, status: status, expiresAt: row.3)
            }
            return snapshot
        }
    }

    public func add(_ title: String, id: UUID = UUID(), now: Date = .now) async throws {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        try await run(
            """
            insert into todos (id, source, title, created_at)
            values (\(id), 'mine', \(clean), \(now))
            on conflict (id) do nothing
            """)
    }

    @discardableResult
    public func complete(_ id: UUID, now: Date = .now) async throws -> Bool {
        try await change(id, to: .done, until: nil, now: now)
    }

    @discardableResult
    public func remove(_ id: UUID, now: Date = .now) async throws -> Bool {
        try await change(id, to: .removed, until: nil, now: now)
    }

    @discardableResult
    public func snooze(_ id: UUID, until: Date, now: Date = .now) async throws -> Bool {
        try await change(id, to: .snoozed, until: until, now: now)
    }

    @discardableResult
    public func reopen(_ id: UUID, now: Date = .now) async throws -> Bool {
        try await change(id, to: .open, until: nil, now: now)
    }

    @discardableResult
    public func undo(_ id: UUID, now: Date = .now) async throws -> Bool {
        let sending = now.addingTimeInterval(Self.undoWindow)
        return try await run(
            """
            with undone as (
              delete from pending_actions where todo_id = \(id) returning *
            ), old as (
              select id, status from todos where id = \(id) for update
            )
            update todos t
            set status = u.previous_status,
                snoozed_until = u.previous_snoozed_until,
                closed_at = u.previous_closed_at
            from undone u join old on old.id = u.todo_id
            where t.id = u.todo_id
            returning t.id, queue_linear_change(t.id, old.status, t.status, \(sending), false),
              queue_slack_change(t.id, old.status, t.status, \(sending), false)
            """)
    }

    public func settle(now: Date = .now) async throws {
        try await run("delete from pending_actions where expires_at <= \(now)")
        try await run(
            """
            update todos set status = 'open', snoozed_until = null
            where status = 'snoozed' and snoozed_until <= \(now)
              and not exists (select 1 from pending_actions p where p.todo_id = todos.id)
            """)
        let old = now.addingTimeInterval(-30 * 86400)
        try await run("delete from todos where status = 'removed' and source = 'mine' and closed_at < \(old)")
        try await run("delete from todos where status = 'done' and source = 'slack' and closed_at < \(old)")
        try await run(
            """
            update todos set title = 'Slack message'
            where status = 'removed' and source = 'slack' and closed_at < \(old)
              and title <> 'Slack message'
            """)
        try await cleanUpRequests(now: now)
    }

    private func change(_ id: UUID, to status: Status, until: Date?, now: Date) async throws -> Bool {
        let closed: Date? = status == .done || status == .removed ? now : nil
        let expires = now.addingTimeInterval(Self.undoWindow)
        let cancelOnly = status == .removed || status == .snoozed
        return try await run(
            """
            with old as (
              select * from todos
              where id = \(id) and status <> \(status.rawValue)
                and not (
                  (status = 'done' or \(status.rawValue) = 'done')
                  and exists (
                    select 1 from linear_issues l
                    where l.todo_id = todos.id and not l.assigned_to_me))
              for update
            ), saved as (
              insert into pending_actions
                (todo_id, previous_status, previous_snoozed_until, previous_closed_at, expires_at)
              select id, status, snoozed_until, closed_at, \(expires) from old
              on conflict (todo_id) do update
              set previous_status = excluded.previous_status,
                  previous_snoozed_until = excluded.previous_snoozed_until,
                  previous_closed_at = excluded.previous_closed_at,
                  expires_at = excluded.expires_at
            )
            update todos t
            set status = \(status.rawValue), snoozed_until = \(until), closed_at = \(closed)
            from old where t.id = old.id
            returning t.id, queue_linear_change(t.id, old.status, t.status, \(expires), \(cancelOnly)),
              queue_slack_change(t.id, old.status, t.status, \(expires), \(cancelOnly))
            """)
    }

    public func setPlanned(_ id: UUID, _ planned: Bool) async throws {
        try await run("update todos set planned = \(planned) where id = \(id)")
    }

    func perform(_ queries: [PostgresQuery]) async throws {
        let logger = self.logger
        try await bounded { client in
            try await client.withTransaction(logger: logger) { connection in
                for query in queries { try await connection.query(query, logger: logger) }
            }
        }
    }

    func meetings(_ query: PostgresQuery) async throws -> [Meeting] {
        let logger = self.logger
        return try await bounded { client in
            var found: [Meeting] = []
            let rows = try await client.query(query, logger: logger)
            for try await row in rows.decode((String, String, Date, Date, String?, Bool).self) {
                found.append(Meeting(
                    key: row.0, title: row.1, startsAt: row.2, endsAt: row.3, joinURL: row.4,
                    answered: row.5))
            }
            return found
        }
    }

    func strings(_ query: PostgresQuery) async throws -> [String] {
        let logger = self.logger
        return try await bounded { client in
            var values: [String] = []
            for try await value in try await client.query(query, logger: logger).decode(String.self) {
                values.append(value)
            }
            return values
        }
    }

    @discardableResult
    func run(_ query: PostgresQuery) async throws -> Bool {
        let logger = self.logger
        return try await bounded { client in
            var changed = false
            for try await _ in try await client.query(query, logger: logger) { changed = true }
            return changed
        }
    }

    private func bounded<Value: Sendable>(
        _ work: @escaping @Sendable (PostgresClient) async throws -> Value
    ) async throws -> Value {
        let client = pool.withLock { $0.client }
        let timeout = self.timeout
        let (results, continuation) = AsyncThrowingStream.makeStream(of: Value.self)
        let worker = Task {
            do {
                continuation.yield(try await work(client))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let timer = Task {
            try await Task.sleep(for: timeout)
            continuation.finish(throwing: StoreError.timedOut)
        }
        defer {
            worker.cancel()
            timer.cancel()
        }
        do {
            for try await value in results { return value }
        } catch StoreError.timedOut {
            replacePool(of: client)
            throw StoreError.timedOut
        }
        throw CancellationError()
    }

    private func replacePool(of client: PostgresClient) {
        pool.withLock {
            guard $0.client === client else { return }
            $0.runner.cancel()
            $0 = Pool(configuration, logger)
        }
    }
}

private struct IssueRow: Decodable {
    let identifier, url, state_name, state_type: String
    let priority: Int
    let has_cycle, assigned_to_me: Bool
    let assignee_name, problem: String?

    static func decode(_ text: String) throws -> IssueRow {
        try JSONDecoder().decode(IssueRow.self, from: Data(text.utf8))
    }

    func info(isWaiting: Bool) -> IssueInfo {
        IssueInfo(
            identifier: identifier, url: url, stateName: state_name, stateType: state_type,
            priority: priority, hasCycle: has_cycle, assignedToMe: assigned_to_me,
            assigneeName: assignee_name, isWaiting: isWaiting, problem: problem)
    }
}

private struct MeetingRow: Decodable {
    let event_key: String
    let join_url: String?
    let answered: Bool

    static func decode(_ text: String) throws -> MeetingRow {
        try JSONDecoder().decode(MeetingRow.self, from: Data(text.utf8))
    }
}

private struct MessageRow: Decodable {
    let author, place, permalink, todo_ref, problem, due_on: String?
    let is_ask, has_replied, is_ignored: Bool

    static func decode(_ text: String) throws -> MessageRow {
        try JSONDecoder().decode(MessageRow.self, from: Data(text.utf8))
    }

    func info(isWaiting: Bool) -> MessageInfo {
        MessageInfo(
            author: author, place: place, permalink: permalink, isSlackTodo: todo_ref != nil,
            isWaiting: isWaiting, problem: problem, isAsk: is_ask, hasReplied: has_replied,
            isIgnored: is_ignored,
            due: due_on.flatMap(SlackText.day))
    }
}
