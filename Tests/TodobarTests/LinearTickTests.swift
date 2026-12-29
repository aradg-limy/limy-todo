import Foundation
import Synchronization
import Testing
import TodoCore
@testable import Todobar

extension AppModelTests {
    @Test func aTickReachesLinearSoonAfterUndoEnds() async throws {
        let moves = Mutex<[Date]>([])
        let transport: LinearClient.Transport = { request in
            let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let isDone = moves.withLock { !$0.isEmpty } || text.contains("mutation")
            let state = isDone ? ["id": "d", "name": "Done", "type": "completed"]
                : ["id": "s", "name": "In Progress", "type": "started"]
            let states: [[String: Any]] = [
                ["id": "s", "name": "In Progress", "type": "started", "position": 1],
                ["id": "d", "name": "Done", "type": "completed", "position": 2],
            ]
            let issue: [String: Any] = [
                "id": "1", "identifier": "ABC-1", "title": "Fix login", "url": "https://linear.app/x",
                "priority": 1, "assignee": ["id": "me", "name": "Sample"], "state": state,
                "team": ["id": "t", "states": ["nodes": states]],
            ]
            let data: [String: Any]
            if text.contains("mutation") {
                moves.withLock { $0.append(.now) }
                data = ["issueUpdate": ["success": true, "issue": ["state": state]]]
            } else if text.contains("query Me") {
                data = ["viewer": ["id": "me", "name": "Sample"]]
            } else {
                let nodes = isDone && text.contains("query Open") ? [] : [issue]
                data = ["issues": ["nodes": nodes, "pageInfo": ["hasNextPage": false]]]
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (try JSONSerialization.data(withJSONObject: ["data": data]), response)
        }
        try await with(transport) { model, _ in
            model.linear.begin(key: "sample-key")
            #expect(await eventually { model.activeIssues.count == 1 })
            let ticked = Date.now
            model.toggle(try #require(model.activeIssues.first))
            #expect(await eventually { model.done.first?.issue?.isWaiting == true })
            try await Task.sleep(for: .seconds(9))
            #expect(moves.withLock { $0.isEmpty })
            #expect(await eventually { model.done.first?.issue?.isWaiting == false })
            let sent = try #require(moves.withLock { $0.first })
            #expect(sent.timeIntervalSince(ticked) < 14)
            #expect(moves.withLock { $0.count } == 1)
            await model.linear.stop()
        }
    }
}
