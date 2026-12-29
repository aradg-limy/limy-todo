import Foundation
import Synchronization
import Testing
@testable import TodoCore

final class FakeLinear: Sendable {
    struct Request: Sendable {
        let query: String
        let after: String?
        let ids: [String]
        let authorization: String?
    }

    struct State {
        var open: [LinearIssue] = []
        var all: [String: LinearIssue] = [:]
        var pageSize = 100
        var status = 200
        var error: (code: String, message: String)?
        var failFromPage: Int?
        var headers: [String: String] = [:]
        var requests: [Request] = []
        var moves: [[String]] = []
        var moveError: (code: String, message: String)?
        var moveStatus = 200
        var isOffline = false
        var onMove: (@Sendable () async throws -> Void)?
    }

    let state = Mutex(State())

    var client: LinearClient {
        LinearClient(key: "sample-key") { [self] request in try await reply(request) }
    }

    func set(_ open: [LinearIssue], others: [LinearIssue] = []) {
        state.withLock {
            $0.open = open
            $0.all = Dictionary(uniqueKeysWithValues: (open + others).map { ($0.id, $0) })
        }
    }

    static var states: [[String: Any]] { [
        ["id": "s-backlog", "name": "Backlog", "type": "backlog", "position": 0],
        ["id": "s-unstarted", "name": "Todo", "type": "unstarted", "position": 1],
        ["id": "s-started", "name": "In Progress", "type": "started", "position": 2],
        ["id": "s-review", "name": "In Review", "type": "started", "position": 1002],
        ["id": "s-released", "name": "Released", "type": "completed", "position": 9],
        ["id": "s-completed", "name": "Done", "type": "completed", "position": 3],
        ["id": "s-canceled", "name": "Canceled", "type": "canceled", "position": 4],
    ] }

    private func reply(_ request: URLRequest) async throws -> (Data, URLResponse) {
        if state.withLock({ $0.isOffline }) { throw URLError(.notConnectedToInternet) }
        let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        if text.contains("mutation Move") {
            if let hook = state.withLock({ $0.onMove }) { try await hook() }
            return try move(request)
        }
        return try answer(request)
    }

    private func move(_ request: URLRequest) throws -> (Data, URLResponse) {
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        let variables = body?["variables"] as? [String: String] ?? [:]
        let id = variables["id"] ?? "", next = variables["state"] ?? ""
        return try state.withLock { state in
            state.moves.append([id, next])
            var payload: [String: Any] = [:]
            if let error = state.moveError {
                payload["errors"] = [["message": error.message, "extensions": ["code": error.code]]]
            } else if state.moveStatus == 200 {
                let found = Self.states.first { $0["id"] as? String == next } ?? [:]
                let type = found["type"] as? String ?? "", name = found["name"] as? String ?? ""
                if let old = state.all[id] {
                    let moved = LinearIssue(
                        id: old.id, identifier: old.identifier, title: old.title, url: old.url,
                        priority: old.priority, state: .init(id: next, name: name, type: type),
                        team: old.team, assignee: old.assignee, creator: old.creator, cycle: old.cycle,
                        trashed: old.trashed, archivedAt: old.archivedAt, completedAt: nil)
                    state.all[id] = moved
                    state.open.removeAll { $0.id == id }
                    if !moved.isClosed { state.open.append(moved) }
                }
                payload["data"] = ["issueUpdate": [
                    "success": true, "issue": ["state": ["id": next, "name": name, "type": type]],
                ]]
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: state.moveStatus, httpVersion: nil, headerFields: nil)!
            return (try JSONSerialization.data(withJSONObject: payload), response)
        }
    }

    private func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        let variables = body?["variables"] as? [String: Any]
        let parsed = Request(
            query: body?["query"] as? String ?? "", after: variables?["after"] as? String,
            ids: variables?["ids"] as? [String] ?? [],
            authorization: request.value(forHTTPHeaderField: "Authorization"))
        return try state.withLock { state in
            state.requests.append(parsed)
            let start = Int(parsed.after ?? "0") ?? 0
            let page = start / state.pageSize
            var payload: [String: Any] = [:]
            var status = state.status
            if let error = state.error {
                payload["errors"] = [["message": error.message, "extensions": ["code": error.code]]]
            } else if let limit = state.failFromPage, parsed.query.contains("query Open"), page >= limit {
                status = 500
            } else if parsed.query.contains("query Me") {
                payload["data"] = ["viewer": ["id": "me", "name": "Sample"]]
            } else {
                let isTarget = parsed.query.contains("query Target")
                let missing = parsed.query.contains("query Missing") || isTarget
                let source = missing ? parsed.ids.compactMap { state.all[$0] } : state.open
                let end = missing ? source.count : min(start + state.pageSize, source.count)
                var nodes = try JSONSerialization.jsonObject(
                    with: JSONEncoder().encode(Array(source[(missing ? 0 : start)..<end])))
                if isTarget, let plain = nodes as? [[String: Any]] {
                    nodes = plain.map {
                        $0.merging(["team": ["id": "team", "states": ["nodes": Self.states]]]) { $1 }
                    }
                }
                payload["data"] = ["issues": [
                    "nodes": nodes,
                    "pageInfo": ["hasNextPage": end < source.count, "endCursor": "\(end)"],
                ]]
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: state.headers)!
            return (try JSONSerialization.data(withJSONObject: payload), response)
        }
    }
}

@Suite struct LinearTests {
    let now = Date(timeIntervalSince1970: 1_798_553_700)

    func issue(
        _ id: String, _ title: String = "Fix login", type: String = "started", assignee: String? = "me",
        creator: String = "someone", cycle: LinearIssue.Cycle? = .init(id: "now", isActive: true),
        trashed: Bool? = nil, archivedAt: String? = nil, completedAt: String? = nil,
        stateID: String? = nil
    ) -> LinearIssue {
        LinearIssue(
            id: id, identifier: "ABC-\(id)", title: title, url: "https://linear.app/x/issue/ABC-\(id)",
            priority: 2, state: .init(id: stateID ?? "s-\(type)", name: type.capitalized, type: type),
            team: .init(id: "team"), assignee: assignee.map { .init(id: $0, name: $0) },
            creator: .init(id: creator), cycle: cycle, trashed: trashed,
            archivedAt: archivedAt, completedAt: completedAt)
    }

    func todos(_ store: TodoStore) async throws -> [Todo] { try await store.load(now: now).todos }

    @Test func addsUpdatesAndNeverDuplicates() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            let sync = LinearSync(client: linear.client, store: store)
            linear.set([issue("1"), issue("2", type: "backlog")])
            try await sync.run(now: now)
            try await sync.run(now: now)
            #expect(try await todos(store).count == 2)
            linear.set([issue("1", "Fix login redirect", type: "unstarted"), issue("2", type: "backlog")])
            try await sync.run(now: now)
            let first = try #require(try await todos(store).first { $0.issue?.identifier == "ABC-1" })
            #expect(first.title == "Fix login redirect")
            #expect(first.issue?.stateType == "unstarted")
            #expect(first.issue?.isActive == true)
            #expect(linear.state.withLock { $0.requests.allSatisfy { $0.authorization == "sample-key" } })
            #expect(linear.state.withLock { $0.requests.allSatisfy { !$0.query.contains("mutation") } })
        }
    }

    @Test func readsEveryPage() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            linear.state.withLock { $0.pageSize = 100 }
            linear.set((1...250).map { issue("\($0)") })
            try await LinearSync(client: linear.client, store: store).run(now: now)
            #expect(try await todos(store).count == 250)
        }
    }

    @Test func aFailedPageRemovesNothing() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            linear.set((1...150).map { issue("\($0)") })
            let sync = LinearSync(client: linear.client, store: store)
            try await sync.run(now: now)
            linear.state.withLock { $0.failFromPage = 1 }
            await #expect(throws: LinearError.self) { try await sync.run(now: now) }
            #expect(try await todos(store).count == 150)
        }
    }

    @Test func sortsOutIssuesThatLeftTheList() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            let sync = LinearSync(client: linear.client, store: store)
            linear.set((1...6).map { issue("\($0)") })
            try await sync.run(now: now)
            linear.set([], others: [
                issue("1", type: "completed", completedAt: "2026-12-29T14:10:00.000Z"),
                issue("2", assignee: "someone"),
                issue("3", trashed: true),
                issue("4", type: "canceled"),
                issue("5", type: "started"),
            ])
            try await sync.run(now: now)
            let left = try await todos(store)
            #expect(left.count == 2)
            #expect(left.first { $0.issue?.identifier == "ABC-1" }?.status == .done)
            #expect(left.first { $0.issue?.identifier == "ABC-5" }?.status == .open)
        }
    }

    @Test func aReopenedIssueComesBack() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            let sync = LinearSync(client: linear.client, store: store)
            linear.set([issue("1")])
            try await sync.run(now: now)
            linear.set([], others: [issue("1", type: "completed")])
            try await sync.run(now: now)
            #expect(try await todos(store).first?.status == .done)
            linear.set([issue("1")])
            try await sync.run(now: now)
            let all = try await todos(store)
            #expect(all.count == 1)
            #expect(all.first?.status == .open)
        }
    }

    @Test func hiddenIssuesStayHiddenUntilReassigned() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            let sync = LinearSync(client: linear.client, store: store)
            linear.set([issue("1")])
            try await sync.run(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.remove(id, now: now)
            try await store.settle(now: now.addingTimeInterval(40 * 86400))
            try await sync.run(now: now)
            #expect(try await todos(store).map(\.status) == [.removed])
            linear.set([], others: [issue("1", assignee: "someone")])
            try await sync.run(now: now)
            #expect(try await todos(store).isEmpty)
            linear.set([issue("1")])
            try await sync.run(now: now)
            #expect(try await todos(store).map(\.status) == [.open])
        }
    }

    @Test func asksOnlyForTheCurrentCycleOrNoCycle() async throws {
        let linear = FakeLinear()
        _ = try await linear.client.openIssues()
        let query = try #require(linear.state.withLock { $0.requests.last?.query })
        #expect(query.contains("{ assignee: { isMe: { eq: true } }, cycle: { isActive: { eq: true } } }"))
        #expect(query.contains("{ assignee: { isMe: { eq: true } }, cycle: { null: true } }"))
        #expect(query.contains("{ creator: { isMe: { eq: true } }, cycle: { null: true } }"))
    }

    @Test func issuesLeavingTheCycleAreHiddenAndKeepTheirMarks() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            let sync = LinearSync(client: linear.client, store: store)
            linear.set([issue("1"), issue("2")])
            try await sync.run(now: now)
            let before = try await todos(store)
            let planned = try #require(before.first { $0.issue?.identifier == "ABC-1" }?.id)
            let hidden = try #require(before.first { $0.issue?.identifier == "ABC-2" }?.id)
            try await store.setPlanned(planned, true)
            try await store.remove(hidden, now: now)
            let next = LinearIssue.Cycle(id: "next", isActive: false)
            linear.set([], others: [issue("1", cycle: next), issue("2", cycle: next)])
            try await sync.run(now: now)
            #expect(try await todos(store).isEmpty)
            linear.set([issue("1"), issue("2")])
            try await sync.run(now: now)
            let after = try await todos(store)
            #expect(after.first { $0.id == planned }?.planned == true)
            #expect(after.first { $0.id == hidden }?.status == .removed)
        }
    }

    @Test func keepsUnassignedIssuesICreatedOnlyWithoutACycle() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            let sync = LinearSync(client: linear.client, store: store)
            linear.set([issue("1", assignee: nil, creator: "me", cycle: nil)])
            try await sync.run(now: now)
            let found = try #require(try await todos(store).first?.issue)
            #expect(found.assignedToMe == false)
            #expect(found.assigneeName == nil)
            #expect(found.hasCycle == false)
            linear.set([], others: [issue("1", assignee: "someone", creator: "me")])
            try await sync.run(now: now)
            #expect(try await todos(store).isEmpty)
        }
    }

    @Test func planningAndSnoozingSurviveASync() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            let sync = LinearSync(client: linear.client, store: store)
            linear.set([issue("1")])
            try await sync.run(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.setPlanned(id, true)
            try await store.snooze(id, until: now.addingTimeInterval(3600), now: now)
            try await sync.run(now: now)
            let todo = try #require(try await todos(store).first)
            #expect(todo.planned)
            #expect(todo.status == .snoozed)
        }
    }

    @Test func disconnectingRemovesOnlyLinear() async throws {
        try await TestDatabase.with { store, _ in
            let linear = FakeLinear()
            linear.set([issue("1")])
            try await LinearSync(client: linear.client, store: store).run(now: now)
            try await store.add("Mine", now: now)
            try await store.forgetLinear()
            #expect(try await todos(store).map(\.title) == ["Mine"])
        }
    }

    @Test func explainsErrors() async throws {
        let linear = FakeLinear()
        linear.state.withLock { $0.status = 401 }
        await #expect(throws: LinearError.unauthorized) { try await linear.client.viewer() }
        linear.state.withLock {
            $0.status = 400
            $0.error = ("RATELIMITED", "Slow down")
            $0.headers = ["Retry-After": "120"]
        }
        await #expect(throws: LinearError.rateLimited(seconds: 120)) { try await linear.client.viewer() }
        linear.state.withLock {
            $0.status = 200
            $0.error = ("INVALID_INPUT", "Bad field")
        }
        await #expect(throws: LinearError.rejected("Bad field")) { try await linear.client.viewer() }
    }
}
