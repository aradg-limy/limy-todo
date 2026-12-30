import Foundation
import Testing
import TodoCore
@testable import Todobar

@Suite struct LinearConnectorTests {
    func todo(planned: Bool, type: String, priority: Int = 0, status: Status = .open) -> Todo {
        Todo(
            id: UUID(), source: .linear, title: "Issue", status: status, snoozedUntil: nil,
            createdAt: .now, closedAt: nil, planned: planned,
            issue: IssueInfo(
                identifier: "ABC-1", url: "https://linear.app/x", stateName: type, stateType: type,
                priority: priority))
    }

    @Test func onlyPlannedIssuesCountInTheBadge() {
        let store = TodoStore(socketPath: "/nonexistent", database: "none")
        let model = AppModel(store: store, vault: SavedSecrets(Secrets()).vault)
        model.show(Snapshot(todos: [
            todo(planned: true, type: "started"), todo(planned: false, type: "started"),
            todo(planned: false, type: "backlog"),
        ]))
        #expect(model.badge == 1)
        #expect(model.activeIssues.count == 2)
        #expect(model.activeIssues.first?.planned == true)
        #expect(model.backlogIssues.count == 1)
    }

    @Test func startsDisconnectedWithoutAskingForAttention() {
        let linear = LinearConnector(
            store: TodoStore(socketPath: "/nonexistent", database: "none"), vault: SavedSecrets(Secrets()).vault)
        #expect(linear.isConnected == false)
        #expect(linear.needsAttention == false)
    }
}
