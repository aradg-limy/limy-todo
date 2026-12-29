import Foundation
import PostgresNIO

struct LinearChange: Sendable, Equatable, Decodable {
    enum Goal: String, Sendable, Decodable { case done, open }

    let todo: UUID
    let token: UUID
    let goal: Goal
    let issue: String
    let identifier: String
    let baseState: String
    let baseType: String
    let reopenState: String?
    let sentState: String?
    let sentAt: Double?
    let attempts: Int

    var startedOpen: Bool { !["completed", "canceled", "duplicate"].contains(baseType) }

    func expects(_ state: String) -> Bool { state == baseState || state == sentState }
}

public struct LinearRefusal: Sendable, Equatable {
    public let title: String
    public let reason: String
}

extension LinearSync {
    static let settleTime: TimeInterval = 120
    static let resendLimit: TimeInterval = 600
    private static let allowedAttempts = 3

    public func sendChanges(
        now: Date = .now, report: @Sendable (LinearRefusal) async -> Void = { _ in }
    ) async throws {
        let due = try await store.dueLinearChanges(now: now)
        guard !due.isEmpty else { return }
        let me = try await client.viewer()
        for change in due {
            try Task.checkCancellation()
            do {
                if let refusal = try await send(change, me: me.id, now: now) { await report(refusal) }
            } catch LinearError.rejected {
                if change.attempts + 1 >= Self.allowedAttempts {
                    if let refusal = try await refuse(change, "Linear didn't accept the change.", nil, now) {
                        await report(refusal)
                    }
                } else {
                    try await store.postpone(change, until: now.addingTimeInterval(30), attempts: change.attempts + 1)
                }
            } catch LinearError.unexpectedAnswer {
                try await store.postpone(change, until: now.addingTimeInterval(60), attempts: change.attempts)
            } catch LinearError.rateLimited(let seconds) {
                try await store.postpone(change, until: now.addingTimeInterval(seconds), attempts: change.attempts)
                throw LinearError.rateLimited(seconds: seconds)
            }
        }
    }

    private func send(_ change: LinearChange, me: String, now: Date) async throws -> LinearRefusal? {
        guard let target = try await client.target(id: change.issue) else {
            return try await refuse(change, "Your Linear key can't see this issue.", nil, now)
        }
        guard target.issue.trashed != true else {
            try await store.finish(change, state: nil, now: now)
            return nil
        }
        let state = target.issue.state
        guard target.issue.archivedAt == nil || state.isClosed == (change.goal == .done) else {
            return try await refuse(change, "It's archived in Linear.", state, now)
        }
        guard target.issue.assignee?.id == me else {
            return try await refuse(change, "It's no longer assigned to you.", state, now)
        }
        switch change.goal {
        case .done:
            if state.isClosed {
                try await store.finish(change, state: state, now: now)
                return nil
            }
            guard change.expects(state.id) else {
                return try await refuse(
                    change, "It moved to \(state.name) in Linear. Tick it again if it's done.", state, now)
            }
        case .open:
            if !state.isClosed {
                try await store.finish(change, state: state, now: now)
                return nil
            }
            guard state.type == "completed" else {
                return try await refuse(change, "It's \(state.name) in Linear.", state, now)
            }
            guard change.startedOpen || change.expects(state.id) else {
                return try await refuse(
                    change, "It moved to \(state.name) in Linear. Reopen it again if you still want to.",
                    state, now)
            }
        }
        let earlier = change.startedOpen ? change.baseState : change.reopenState
        guard let next = target.state(for: change.goal, remembered: earlier) else {
            return try await refuse(change, "Its team has no fitting status in Linear.", state, now)
        }
        if change.sentState == next.id, let sentAt = change.sentAt,
            now.timeIntervalSince1970 - sentAt > Self.resendLimit {
            return try await refuse(
                change, "Linear never confirmed the change. Check the issue and try again.", state, now)
        }
        guard try await store.markSending(change, to: next.id, now: now) else { return nil }
        do {
            let result = try await client.move(id: change.issue, to: next.id)
            try await store.finish(change, state: result, now: now)
            return nil
        } catch LinearError.unauthorized {
            return try await refuse(change, "Your Linear key isn't allowed to change issues.", state, now)
        } catch LinearError.rateLimited(let seconds) {
            try await store.forgetSending(change)
            throw LinearError.rateLimited(seconds: seconds)
        }
    }

    private func refuse(
        _ change: LinearChange, _ reason: String, _ state: LinearIssue.State?, _ now: Date
    ) async throws -> LinearRefusal? {
        guard try await store.refuse(change, reason: reason, state: state, now: now) else { return nil }
        let action = change.goal == .done ? "wasn't marked done" : "wasn't reopened"
        return LinearRefusal(title: "\(change.identifier) \(action)", reason: reason)
    }
}

extension TodoStore {
    func dueLinearChanges(now: Date) async throws -> [LinearChange] {
        try await strings(
            """
            select jsonb_build_object(
              'todo', c.todo_id, 'token', c.token, 'goal', c.goal, 'issue', l.issue_id,
              'identifier', l.identifier, 'baseState', c.base_state_id, 'baseType', c.base_state_type,
              'reopenState', l.reopen_state_id, 'sentState', c.sent_state_id,
              'sentAt', extract(epoch from c.sent_at), 'attempts', c.attempts)::text
            from linear_changes c join linear_issues l on l.todo_id = c.todo_id
            where c.send_after <= \(now)
            order by c.send_after, c.todo_id
            """
        ).map { try JSONDecoder().decode(LinearChange.self, from: Data($0.utf8)) }
    }

    public func nextLinearChange() async throws -> Date? {
        try await strings(
            """
            select extract(epoch from min(send_after))::text from linear_changes having count(*) > 0
            """
        ).first.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    func markSending(_ change: LinearChange, to state: String, now: Date) async throws -> Bool {
        try await run(
            """
            update linear_changes set sent_state_id = \(state), sent_at = \(now)
            where todo_id = \(change.todo) and token = \(change.token) returning todo_id
            """)
    }

    func forgetSending(_ change: LinearChange) async throws {
        try await run(
            """
            update linear_changes set sent_state_id = null, sent_at = null
            where todo_id = \(change.todo) and token = \(change.token)
            """)
    }

    func postpone(_ change: LinearChange, until: Date, attempts: Int) async throws {
        try await run(
            """
            update linear_changes set send_after = \(until), attempts = \(attempts)
            where todo_id = \(change.todo) and token = \(change.token)
            """)
    }

    func finish(_ change: LinearChange, state: LinearIssue.State?, now: Date) async throws {
        let earlier = change.goal == .done && change.startedOpen ? change.baseState : nil
        try await perform([
            """
            update linear_issues
            set state_id = coalesce(\(state?.id), state_id),
                state_name = coalesce(\(state?.name), state_name),
                state_type = coalesce(\(state?.type), state_type),
                reopen_state_id = coalesce(\(earlier), reopen_state_id),
                settled_at = \(now)
            where todo_id = \(change.todo)
            """,
            """
            delete from linear_changes where todo_id = \(change.todo) and token = \(change.token)
            """,
        ])
    }

    func refuse(
        _ change: LinearChange, reason: String, state: LinearIssue.State?, now: Date
    ) async throws -> Bool {
        let status = change.goal == .done ? Status.open : .done
        let closed: Date? = change.goal == .done ? nil : now
        return try await run(
            """
            with dropped as (
              delete from linear_changes where todo_id = \(change.todo) and token = \(change.token)
              returning todo_id, goal
            ), noted as (
              update linear_issues l
              set problem = \(reason), state_id = coalesce(\(state?.id), l.state_id),
                  state_name = coalesce(\(state?.name), l.state_name),
                  state_type = coalesce(\(state?.type), l.state_type)
              from dropped d where l.todo_id = d.todo_id
            )
            update todos t
            set status = \(status.rawValue), closed_at = \(closed), snoozed_until = null
            from dropped d
            where t.id = d.todo_id and (t.status = 'done') = (d.goal = 'done')
            returning t.id
            """)
    }
}
