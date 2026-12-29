import Foundation
import Synchronization
import Testing
@testable import TodoCore

@Suite struct LinearChangeTests {
    let now = Date(timeIntervalSince1970: 1_798_553_700)
    let base = LinearTests()
    var later: Date { now.addingTimeInterval(TodoStore.undoWindow + 1) }

    func with(
        _ issue: LinearIssue,
        _ body: (TodoStore, FakeLinear, LinearSync, UUID) async throws -> Void
    ) async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            linear.set([issue])
            let sync = LinearSync(client: linear.client, store: store)
            try await sync.run(now: now)
            let id = try #require(try await store.load(now: now).todos.first?.id)
            try await body(store, linear, sync, id)
        }
    }

    func todo(_ store: TodoStore) async throws -> Todo {
        try #require(try await store.load(now: now).todos.first)
    }

    func send(_ sync: LinearSync, _ time: Date) async throws -> [LinearRefusal] {
        let refusals = Mutex<[LinearRefusal]>([])
        try await sync.sendChanges(now: time) { refusal in refusals.withLock { $0.append(refusal) } }
        return refusals.withLock { $0 }
    }

    func moves(_ linear: FakeLinear) -> [[String]] { linear.state.withLock { $0.moves } }

    @Test func aTickIsSentOnlyAfterUndoEnds() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            #expect(try await todo(store).issue?.isWaiting == true)
            #expect(try await store.nextLinearChange() == now.addingTimeInterval(TodoStore.undoWindow))
            #expect(try await send(sync, now.addingTimeInterval(9)).isEmpty)
            #expect(moves(linear).isEmpty)
            #expect(try await send(sync, later).isEmpty)
            #expect(moves(linear) == [["1", "s-completed"]])
            let sent = try await todo(store)
            #expect(sent.status == .done)
            #expect(sent.issue?.isWaiting == false)
            #expect(sent.issue?.stateName == "Done")
            #expect(try await store.nextLinearChange() == nil)
            #expect(try await send(sync, later).isEmpty)
            #expect(moves(linear).count == 1)
        }
    }

    @Test func undoInTimeSendsNothing() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            let requests = linear.state.withLock { $0.requests.count }
            try await store.complete(id, now: now)
            try await store.undo(id, now: now.addingTimeInterval(5))
            _ = try await send(sync, later)
            #expect(linear.state.withLock { $0.requests.count } == requests)
            #expect(moves(linear).isEmpty)
            #expect(try await todo(store).status == .open)
        }
    }

    @Test func untickingInTimeSendsNothing() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            try await store.reopen(id, now: now.addingTimeInterval(3))
            #expect(try await store.nextLinearChange() == nil)
            try await store.undo(id, now: now.addingTimeInterval(4))
            #expect(try await todo(store).status == .done)
            _ = try await send(sync, later)
            #expect(moves(linear).isEmpty)
            _ = try await send(sync, later.addingTimeInterval(4))
            #expect(moves(linear) == [["1", "s-completed"]])
        }
    }

    @Test func aNewerChangeInLinearWins() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.set([base.issue("1", type: "review")])
            let refused = try await send(sync, later)
            #expect(refused.map(\.title) == ["ABC-1 wasn't marked done"])
            #expect(moves(linear).isEmpty)
            let back = try await todo(store)
            #expect(back.status == .open)
            #expect(back.issue?.stateName == "Review")
            #expect(back.issue?.problem?.contains("moved to Review") == true)
            try await store.complete(id, now: later)
            #expect(try await todo(store).issue?.problem == nil)
            #expect(try await send(sync, later.addingTimeInterval(11)).isEmpty)
            #expect(moves(linear) == [["1", "s-completed"]])
        }
    }

    @Test func aReassignedIssueIsNeverChanged() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.set([], others: [base.issue("1", assignee: "someone")])
            #expect(try await send(sync, later).count == 1)
            #expect(moves(linear).isEmpty)
            #expect(try await todo(store).status == .open)
        }
    }

    @Test func issuesOfOthersCannotBeTicked() async throws {
        let theirs = base.issue("1", assignee: "someone", creator: "me", cycle: nil)
        try await with(theirs) { store, linear, sync, id in
            #expect(try await store.complete(id, now: now) == false)
            _ = try await send(sync, later)
            #expect(moves(linear).isEmpty)
            #expect(try await todo(store).status == .open)
        }
    }

    @Test func anIssueFinishedElsewhereIsLeftAlone() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.set([], others: [base.issue("1", type: "completed")])
            #expect(try await send(sync, later).isEmpty)
            #expect(moves(linear).isEmpty)
            #expect(try await todo(store).status == .done)
        }
    }

    @Test func aTickMadeOfflineIsKeptAndSentOnce() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.state.withLock { $0.isOffline = true }
            await #expect(throws: URLError.self) { _ = try await send(sync, later) }
            #expect(try await todo(store).issue?.isWaiting == true)
            #expect(try await todo(store).status == .done)
            linear.state.withLock { $0.isOffline = false }
            _ = try await send(sync, later.addingTimeInterval(3600))
            #expect(moves(linear) == [["1", "s-completed"]])
        }
    }

    @Test func aLostAnswerIsNotSentTwice() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.state.withLock { $0.moveStatus = 502 }
            #expect(try await send(sync, later).isEmpty)
            #expect(moves(linear).count == 1)
            linear.set([], others: [base.issue("1", type: "completed")])
            _ = try await send(sync, later.addingTimeInterval(61))
            #expect(moves(linear).count == 1)
            #expect(try await store.nextLinearChange() == nil)
            #expect(try await todo(store).status == .done)
        }
    }

    @Test func refusedChangesAreReportedAndRolledBack() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            linear.state.withLock { $0.moveError = ("INPUT_ERROR", "No") }
            try await store.complete(id, now: now)
            #expect(try await send(sync, later).isEmpty)
            #expect(try await send(sync, later.addingTimeInterval(31)).isEmpty)
            #expect(try await send(sync, later.addingTimeInterval(62)).count == 1)
            #expect(try await todo(store).status == .open)
            linear.state.withLock { $0.moveError = ("AUTHENTICATION_ERROR", "No") }
            try await store.complete(id, now: later)
            let refused = try await send(sync, later.addingTimeInterval(100))
            #expect(refused.first?.reason == "Your Linear key isn't allowed to change issues.")
            #expect(try await todo(store).status == .open)
        }
    }

    @Test func reopeningRestoresTheEarlierStatus() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            _ = try await send(sync, later)
            try await store.reopen(id, now: later)
            try await store.undo(id, now: later)
            #expect(try await store.nextLinearChange() == nil)
            try await store.reopen(id, now: later)
            _ = try await send(sync, later.addingTimeInterval(11))
            #expect(moves(linear) == [["1", "s-completed"], ["1", "s-started"]])
            #expect(try await todo(store).status == .open)
            #expect(try await todo(store).issue?.stateName == "In Progress")
        }
    }

    @Test func reopeningAnIssueFinishedElsewhereUsesTodo() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            linear.set([], others: [base.issue("1", type: "completed")])
            try await sync.run(now: now)
            #expect(try await todo(store).status == .done)
            try await store.reopen(id, now: now)
            try await sync.run(now: now)
            #expect(try await todo(store).status == .open)
            _ = try await send(sync, later)
            #expect(moves(linear) == [["1", "s-unstarted"]])
        }
    }

    @Test func aSyncNeverUndoesAWaitingOrFreshTick() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            try await sync.run(now: now)
            #expect(try await todo(store).status == .done)
            _ = try await send(sync, later)
            linear.set([base.issue("1")])
            try await sync.run(now: later.addingTimeInterval(5))
            #expect(try await todo(store).status == .done)
            try await sync.run(now: later.addingTimeInterval(LinearSync.settleTime + 1))
            #expect(try await todo(store).status == .open)
        }
    }

    @Test func notRelevantNeverTouchesLinear() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.remove(id, now: now)
            try await store.reopen(id, now: now)
            try await store.complete(id, now: now)
            try await store.remove(id, now: now.addingTimeInterval(2))
            _ = try await send(sync, later.addingTimeInterval(60))
            #expect(moves(linear).isEmpty)
            #expect(try await todo(store).status == .removed)
        }
    }

    @Test func untickingWhileSendingReopensAfterwards() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            let moment = later
            linear.state.withLock {
                $0.onMove = {
                    linear.state.withLock { $0.onMove = nil }
                    try await store.reopen(id, now: moment)
                }
            }
            _ = try await send(sync, later)
            #expect(try await todo(store).status == .open)
            _ = try await send(sync, later.addingTimeInterval(11))
            #expect(moves(linear) == [["1", "s-completed"], ["1", "s-started"]])
            #expect(try await todo(store).status == .open)
        }
    }

    @Test func oneRefusalDoesNotHoldUpTheRest() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            linear.set([base.issue("1"), base.issue("2")])
            let sync = LinearSync(client: linear.client, store: store)
            try await sync.run(now: now)
            for todo in try await store.load(now: now).todos {
                let isFirst = todo.issue?.identifier == "ABC-1"
                try await store.complete(todo.id, now: isFirst ? now.addingTimeInterval(-1) : now)
            }
            linear.set([base.issue("1", assignee: "someone"), base.issue("2")])
            #expect(try await send(sync, later).count == 1)
            #expect(moves(linear) == [["2", "s-completed"]])
        }
    }

    func after(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

    @Test func undoingASnoozeNeverReopensAnIssueFinishedMeanwhile() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.snooze(id, until: after(3600), now: now)
            linear.set([], others: [base.issue("1", type: "completed")])
            try await sync.run(now: after(3))
            #expect(try await store.load(now: after(3)).pending == nil)
            try await store.undo(id, now: after(5))
            _ = try await send(sync, after(60))
            #expect(moves(linear).isEmpty)
            #expect(try await todo(store).status == .done)
        }
    }

    @Test func tickingAgainAfterALostSendIsStillSent() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.state.withLock { $0.onMove = { throw URLError(.networkConnectionLost) } }
            await #expect(throws: URLError.self) { _ = try await send(sync, later) }
            linear.state.withLock { $0.onMove = nil }
            try await store.reopen(id, now: after(12))
            try await store.complete(id, now: after(14))
            #expect(try await todo(store).issue?.isWaiting == true)
            #expect(try await send(sync, after(25)).isEmpty)
            #expect(moves(linear) == [["1", "s-completed"]])
            #expect(try await todo(store).status == .done)
        }
    }

    @Test func untickingAfterAnUnreadableAnswerReopensToTheEarlierStatus() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.state.withLock { $0.moveStatus = 502 }
            _ = try await send(sync, later)
            linear.state.withLock { $0.moveStatus = 200 }
            linear.set([], others: [base.issue("1", type: "completed")])
            try await store.reopen(id, now: after(20))
            #expect(try await todo(store).issue?.isWaiting == true)
            #expect(try await send(sync, after(31)).isEmpty)
            #expect(moves(linear).last == ["1", "s-started"])
            #expect(try await todo(store).status == .open)
        }
    }

    @Test func tickingWhileAReopenIsBeingSentIsNotRefused() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            _ = try await send(sync, later)
            try await store.reopen(id, now: after(20))
            let moment = after(31)
            linear.state.withLock {
                $0.onMove = {
                    linear.state.withLock { $0.onMove = nil }
                    try await store.complete(id, now: moment)
                }
            }
            _ = try await send(sync, moment)
            #expect(try await send(sync, after(42)).isEmpty)
            #expect(moves(linear).map(\.last) == ["s-completed", "s-started", "s-completed"])
            #expect(try await todo(store).status == .done)
        }
    }

    @Test func reopeningLeavesAnIssueThatMovedOnAlone() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            _ = try await send(sync, later)
            let count = moves(linear).count
            let released = base.issue("1", type: "completed", stateID: "s-released")
            linear.set([], others: [released])
            try await store.reopen(id, now: after(60))
            #expect(try await send(sync, after(71)).first?.title == "ABC-1 wasn't reopened")
            #expect(moves(linear).count == count)
            #expect(try await todo(store).status == .done)
        }
    }

    @Test func reopeningForgetsAStatusFromAnOlderTick() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            _ = try await send(sync, later)
            linear.set([base.issue("1", type: "unstarted")])
            try await sync.run(now: after(300))
            linear.set([], others: [base.issue("1", type: "completed")])
            try await sync.run(now: after(400))
            try await store.reopen(id, now: after(410))
            _ = try await send(sync, after(421))
            #expect(moves(linear).last == ["1", "s-unstarted"])
        }
    }

    @Test func anOldUnconfirmedSendIsNotRepeated() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.state.withLock { $0.moveStatus = 502 }
            _ = try await send(sync, later)
            linear.state.withLock { $0.moveStatus = 200 }
            #expect(try await send(sync, after(3600)).count == 1)
            #expect(moves(linear).count == 1)
            #expect(try await todo(store).status == .open)
            try await store.complete(id, now: after(3610))
            #expect(try await send(sync, after(3621)).isEmpty)
            #expect(moves(linear).count == 2)
        }
    }

    @Test func aLongRateLimitDoesNotLoseTheTick() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.state.withLock { $0.moveError = ("RATELIMITED", "Slow down") }
            await #expect(throws: LinearError.self) { _ = try await send(sync, later) }
            linear.state.withLock { $0.moveError = nil }
            #expect(try await send(sync, after(3700)).isEmpty)
            #expect(moves(linear).count == 2)
            #expect(try await todo(store).status == .done)
        }
    }

    @Test func issuesTheKeyCannotSeeAreReported() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.set([])
            #expect(try await send(sync, later).first?.reason == "Your Linear key can't see this issue.")
            #expect(try await todo(store).status == .open)
        }
    }

    @Test func archivedIssuesAreReported() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.set([], others: [base.issue("1", archivedAt: "2026-12-29T14:10:00.000Z")])
            #expect(try await send(sync, later).first?.reason == "It's archived in Linear.")
            #expect(moves(linear).isEmpty)
        }
    }

    @Test func aRefusalIsReportedEvenIfTheNextSendFails() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            linear.set([base.issue("1"), base.issue("2")])
            let sync = LinearSync(client: linear.client, store: store)
            try await sync.run(now: now)
            for todo in try await store.load(now: now).todos {
                let isFirst = todo.issue?.identifier == "ABC-1"
                try await store.complete(todo.id, now: isFirst ? now.addingTimeInterval(-1) : now)
            }
            linear.set([base.issue("1", assignee: "someone"), base.issue("2")])
            linear.state.withLock { $0.onMove = { throw URLError(.timedOut) } }
            let titles = Mutex<[String]>([])
            await #expect(throws: URLError.self) {
                try await sync.sendChanges(now: later) { refusal in titles.withLock { $0.append(refusal.title) } }
            }
            #expect(titles.withLock { $0 } == ["ABC-1 wasn't marked done"])
        }
    }

    @Test func anUnsentTickStaysVisibleAfterMidnight() async throws {
        try await with(base.issue("1")) { store, _, _, id in
            try await store.complete(id, now: now)
            let tomorrow = try await store.load(now: after(86400)).todos
            #expect(tomorrow.first?.issue?.isWaiting == true)
        }
    }

    @Test func aProblemIsForgottenOnceLinearMovesOn() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            linear.set([base.issue("1", type: "review")])
            _ = try await send(sync, later)
            try await sync.run(now: after(60))
            #expect(try await todo(store).issue?.problem != nil)
            linear.set([base.issue("1")])
            try await sync.run(now: after(120))
            #expect(try await todo(store).issue?.problem == nil)
        }
    }

    @Test func aReopenedIssueShowsWithTheActiveOnes() async throws {
        try await with(base.issue("1")) { store, linear, sync, id in
            try await store.complete(id, now: now)
            _ = try await send(sync, later)
            try await store.reopen(id, now: after(20))
            #expect(try await todo(store).issue?.isActive == true)
        }
    }

    @Test func aTickDuringASyncIsNotUndone() async throws {
        try await TestDatabase.with { store, database in
            let linear = FakeLinear()
            linear.set([base.issue("1")])
            let sync = LinearSync(client: linear.client, store: store)
            try await sync.run(now: now)
            let time = Int(now.timeIntervalSince1970)
            let tick = Task {
                try await database.admin(
                    """
                    do $$ begin
                      update todos set status = 'done', closed_at = to_timestamp(\(time));
                      perform queue_linear_change(id, 'open', 'done', to_timestamp(\(time + 10)), false)
                      from todos;
                      perform pg_sleep(1);
                    end $$
                    """, database: database.name)
            }
            try await Task.sleep(for: .milliseconds(400))
            try await sync.run(now: now)
            try await tick.value
            #expect(try await todo(store).status == .done)
            #expect(try await todo(store).issue?.isWaiting == true)
        }
    }
}
