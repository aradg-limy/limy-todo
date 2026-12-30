import Foundation
import Synchronization
import Testing
@testable import TodoCore

final class FakeSlack: Sendable {
    struct Message: Sendable {
        var text = "Can you review <https://example.com/a|the plan>?"
        var user = "U2"
        var marks: [String: [String]] = [:]
        var thread: String?
        var bot: String?
        var subtype: String?
    }
    struct Todo: Sendable {
        var id: String
        var title: String
        var status = "pending"
        var key: SlackMessageKey?
        var created = 1_798_553_600.0
    }
    struct State {
        var messages: [SlackMessageKey: Message] = [:]
        var todos: [Todo] = []
        var pageSize = 50
        var errors: [String: String] = [:]
        var isOffline = false
        var mentions: Set<String> = []
        var brokenChannels: Set<String> = []
        var unlinkable: Set<String> = []
        var badGateway: Set<String> = []
        var messageLimit: Int?
        var calls: [(method: String, values: [String: String], token: String)] = []
        var onCall: (@Sendable (String) async throws -> Void)?
    }

    let state = Mutex(State())

    var client: SlackClient {
        SlackClient(tokens: SlackTokens(user: "sample-user", app: "sample-app")) { [self] in try await reply($0) }
    }

    func calls(_ method: String) -> [[String: String]] {
        state.withLock { $0.calls.filter { $0.method == method }.map(\.values) }
    }

    private func reply(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let method = request.url!.lastPathComponent
        if let hook = state.withLock({ $0.onCall }) { try await hook(method) }
        return try answer(method, request)
    }

    private func answer(_ method: String, _ request: URLRequest) throws -> (Data, URLResponse) {
        var values: [String: String] = [:]
        for pair in String(decoding: request.httpBody ?? Data(), as: UTF8.self).split(separator: "&") {
            let parts = pair.split(separator: "=", omittingEmptySubsequences: false).map(String.init)
            values[parts[0]] = parts[1].removingPercentEncoding
        }
        return try state.withLock { state in
            if state.isOffline { throw URLError(.notConnectedToInternet) }
            state.calls.append(
                (method, values, request.value(forHTTPHeaderField: "Authorization") ?? ""))
            var status = 200
            var headers: [String: String] = [:]
            var body: [String: Any] = ["ok": true]
            if state.badGateway.contains(method) {
                return (Data("<html>".utf8), HTTPURLResponse(
                    url: request.url!, statusCode: 502, httpVersion: nil, headerFields: nil)!)
            }
            if method == "reactions.get", let left = state.messageLimit {
                if left == 0 {
                    return (Data(#"{"ok":false,"error":"ratelimited"}"#.utf8), HTTPURLResponse(
                        url: request.url!, statusCode: 429, httpVersion: nil,
                        headerFields: ["Retry-After": "30"])!)
                }
                state.messageLimit = left - 1
            }
            if let error = state.errors[method] {
                body = ["ok": false, "error": error]
                if error == "ratelimited" {
                    status = 429
                    headers = ["Retry-After": "90"]
                }
            } else {
                body.merge(try content(method, values, &state)) { $1 }
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            return (try JSONSerialization.data(withJSONObject: body), response)
        }
    }

    private func content(
        _ method: String, _ values: [String: String], _ state: inout State
    ) throws -> [String: Any] {
        func json(_ key: SlackMessageKey, _ message: Message) -> [String: Any] {
            var item: [String: Any] = [
                "ts": key.ts, "text": message.text, "user": message.user,
                "reactions": message.marks.map { ["name": $0.key, "users": $0.value] },
            ]
            item["thread_ts"] = message.thread
            item["bot_id"] = message.bot
            item["subtype"] = message.subtype
            return item
        }
        func messages(_ isWanted: (SlackMessageKey, Message) -> Bool) -> [[String: Any]] {
            state.messages.filter { isWanted($0.key, $0.value) }.sorted { $0.key.ts < $1.key.ts }
                .map { json($0.key, $0.value) }
        }
        let after = values["oldest"].flatMap(Double.init) ?? 0
        let until = values["latest"].flatMap(Double.init) ?? .infinity
        func isInside(_ key: SlackMessageKey) -> Bool {
            let time = Double(key.ts) ?? 0
            return values["inclusive"] == "true" ? time >= after && time <= until : time > after && time < until
        }
        func page(_ items: [[String: Any]]) -> (items: [[String: Any]], paging: [String: Any]) {
            let start = Int(values["cursor"]?.replacing("+/=", with: "") ?? "0") ?? 0
            let end = min(start + state.pageSize, items.count)
            return (
                Array(items[min(start, end)..<end]), ["next_cursor": end < items.count ? "\(end)+/=" : ""])
        }
        let key = SlackMessageKey(
            channel: values["channel"] ?? "", ts: values["timestamp"] ?? values["message_ts"] ?? "")
        switch method {
        case "auth.test": return ["user_id": "U1", "team_id": "T1", "team": "Sample"]
        case "todos.list":
            let found = state.todos.filter { $0.status == values["status"] }.map { todo in
                var item: [String: Any] = [
                    "id": todo.id, "title": todo.title, "status": todo.status, "date_created": todo.created,
                ]
                if let key = todo.key {
                    item["channel_id"] = key.channel
                    item["message_ts"] = key.ts
                    item["permalink"] = "https://sample.slack.com/archives/\(key.channel)/p1"
                }
                return item
            }
            let part = page(found)
            return ["todos": part.items, "response_metadata": part.paging]
        case "todos.update":
            guard let index = state.todos.firstIndex(where: { $0.id == values["todo_id"] }) else {
                return ["ok": false, "error": "todo_not_found"]
            }
            state.todos[index].status = values["status"] ?? ""
            return ["todo": ["id": state.todos[index].id]]
        case "reactions.list":
            let found = state.messages.sorted { $0.key.ts < $1.key.ts }
                .filter { $0.value.marks.values.contains { $0.contains("U1") } }
                .map { ["type": "message", "channel": $0.key.channel, "message": json($0.key, $0.value)] as [String: Any] }
            let part = page(found)
            return ["items": part.items, "response_metadata": part.paging]
        case "reactions.get":
            guard let message = state.messages[key] else { return ["ok": false, "error": "message_not_found"] }
            return ["type": "message", "channel": key.channel, "message": json(key, message)]
        case "chat.getPermalink":
            if state.unlinkable.contains(values["message_ts"] ?? "") {
                return ["ok": false, "error": "message_not_found"]
            }
            return ["permalink": "https://sample.slack.com/archives/\(key.channel)/p1"]
        case "users.info":
            let names = ["U1": "Noam", "U2": "Dana", "UB": "Robot"]
            return [
                "user": [
                    "name": "x", "is_bot": values["user"] == "UB",
                    "profile": ["display_name": names[values["user"] ?? ""] ?? "Tom"],
                ]
            ]
        case "conversations.history":
            let found = Array(messages {
                $0.channel == values["channel"] && $1.thread == nil && isInside($0)
            }.reversed()).map { item in
                let count = state.messages.values.filter { $0.thread == item["ts"] as? String }.count
                return item.merging(["reply_count": count]) { $1 }
            }
            let (skipped, limit) = (Int(values["cursor"] ?? "") ?? 0, Int(values["limit"] ?? "") ?? 100)
            let next = skipped + limit
            return [
                "messages": Array(found.dropFirst(skipped).prefix(limit)),
                "response_metadata": ["next_cursor": next < found.count ? "\(next)" : ""],
            ]
        case "conversations.replies":
            if state.brokenChannels.contains(values["channel"] ?? "") {
                return ["ok": false, "error": "internal_error"]
            }
            let thread = values["ts"] ?? ""
            let found = messages {
                $0.channel == values["channel"] && ($0.ts == thread || ($1.thread == thread && isInside($0)))
            }
            return found.isEmpty ? ["ok": false, "error": "thread_not_found"] : ["messages": found]
        case "search.messages":
            let query = values["query"] ?? ""
            let found = state.messages.filter { key, message in
                let isDirect = key.channel.hasPrefix("D") || key.channel.hasPrefix("G")
                if query.hasPrefix("is:dm") { return isDirect }
                if query.hasPrefix("from:me") { return message.user == "U1" }
                return message.text.contains("<@U1>") || state.mentions.contains(key.ts)
            }.sorted { $0.key.ts > $1.key.ts }.map { key, message in
                let thread = message.thread.map { "?thread_ts=\($0)&cid=\(key.channel)" } ?? ""
                return [
                    "type": key.channel.hasPrefix("D") ? "im" : "message", "ts": key.ts, "text": message.text,
                    "user": message.user, "channel": ["id": key.channel, "is_mpim": key.channel.hasPrefix("G")],
                    "permalink": "https://sample.slack.com/archives/\(key.channel)/p1\(thread)",
                ] as [String: Any]
            }
            return ["messages": ["matches": found, "pagination": ["page_count": 1]]]
        case "conversations.info":
            let channel = values["channel"] ?? ""
            if channel.hasPrefix("D") { return ["channel": ["is_im": true]] }
            if channel.hasPrefix("G") { return ["channel": ["is_mpim": true]] }
            return ["channel": ["name": "product"]]
        default: return ["ok": false, "error": "unknown_method"]
        }
    }
}

final class FakeSocket: SlackSocket {
    private let stream: AsyncThrowingStream<String, any Error>
    private let feed: AsyncThrowingStream<String, any Error>.Continuation
    let sent = Mutex<[String]>([])
    let answersPings: Bool

    init(answersPings: Bool = true) {
        (stream, feed) = AsyncThrowingStream.makeStream(of: String.self)
        self.answersPings = answersPings
    }

    func push(_ text: String) { feed.yield(text) }
    func receive() async throws -> String {
        for try await text in stream { return text }
        throw URLError(.networkConnectionLost)
    }
    func send(_ text: String) async throws { sent.withLock { $0.append(text) } }
    func ping(_ onAnswer: @escaping @Sendable () -> Void) { if answersPings { onAnswer() } }
    func close() { feed.finish() }
}

@Suite struct SlackTests {
    let now = Date(timeIntervalSince1970: 1_798_553_700)
    let key = SlackMessageKey(channel: "C1", ts: "1798550000.000100")
    var at: Double { now.timeIntervalSince1970 }

    func with(_ body: (TodoStore, FakeSlack, SlackSync) async throws -> Void) async throws {
        try await TestDatabase.with { store, _ in
            let slack = FakeSlack()
            slack.state.withLock { $0.messages[key] = .init() }
            try await body(store, slack, SlackSync(client: slack.client, store: store, me: "U1"))
        }
    }

    func after(_ seconds: Double) -> Date { now.addingTimeInterval(seconds) }

    func mark(_ isAdded: Bool = true, _ seconds: Double = 0, key: SlackMessageKey? = nil) -> SlackReaction {
        let key = key ?? self.key
        return SlackReaction(
            channel: key.channel, ts: key.ts, emoji: "pushpin", person: "U1", isAdded: isAdded,
            at: at + seconds)
    }

    func todos(_ store: TodoStore, _ seconds: Double = 0) async throws -> [Todo] {
        try await store.load(now: after(seconds)).todos
    }

    func setMark(_ slack: FakeSlack, _ isOn: Bool, key: SlackMessageKey? = nil) {
        slack.state.withLock { $0.messages[key ?? self.key]?.marks = isOn ? ["pushpin": ["U1"]] : [:] }
    }

    @Test func readsSlackText() {
        let names = ["U1": "Dana"]
        #expect(SlackText.plain("Hi <@U1>, see <#C1|product> &amp; <https://a.co|plan>", names: names)
            == "Hi @Dana, see #product & plan")
        #expect(SlackText.plain("<!here> <https://a.co/x> <!subteam^S1|@devs> <!date^1^{date}|today>")
            == "@here https://a.co/x @devs today")
        #expect(SlackText.plain("a &lt;b&gt; &amp;lt;") == "a <b> &lt;")
        #expect(SlackText.title("  \n ") == nil)
        #expect(SlackText.title("שלום\n\nעולם") == "שלום עולם")
        #expect(SlackText.title(String(repeating: "x", count: 500))?.count == SlackText.limit)
    }

    @Test func aMarkedMessageBecomesOneTodo() async throws {
        try await with { store, slack, sync in
            try await store.record(mark())
            try await sync.addMarkedMessages(now: now)
            try await store.record(mark())
            try await sync.addMarkedMessages(now: now)
            let found = try await todos(store)
            #expect(found.count == 1)
            #expect(found.first?.title == "Can you review the plan?")
            #expect(found.first?.message == MessageInfo(
                author: "Dana", place: "#product", permalink: "https://sample.slack.com/archives/C1/p1"))
        }
    }

    @Test func aLateRepeatNeverReopensATodo() async throws {
        try await with { store, slack, sync in
            setMark(slack, true)
            try await sync.scanMarks("bookmark", now: now)
            try await store.record(mark())
            try await sync.addMarkedMessages(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.complete(id, now: after(5))
            try await store.record(mark())
            try await store.record(mark(true, 3))
            try await sync.addMarkedMessages(now: after(360))
            #expect(try await todos(store).map(\.status) == [.done])
            #expect(slack.calls("todos.update").isEmpty)
        }
    }

    @Test func removingTheMarkRemovesOnlyOpenTodos() async throws {
        try await with { store, slack, sync in
            try await store.record(mark())
            try await sync.addMarkedMessages(now: now)
            try await store.record(mark(false, 10))
            #expect(try await todos(store).isEmpty)
            try await store.record(mark(true, 5))
            try await sync.addMarkedMessages(now: now)
            #expect(try await todos(store).isEmpty)
            try await store.record(mark(true, 20))
            try await sync.addMarkedMessages(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.complete(id, now: after(25))
            try await store.record(mark(false, 30))
            #expect(try await todos(store).map(\.status) == [.done])
            try await store.record(mark(true, 40))
            try await sync.addMarkedMessages(now: now)
            #expect(try await todos(store).map(\.status) == [.open])
        }
    }

    @Test func marksFromBeforeConnectingAreIgnoredAndLaterOnesCaughtUp() async throws {
        try await with { store, slack, sync in
            setMark(slack, true)
            try await sync.scanMarks("pushpin", now: now)
            #expect(try await todos(store).isEmpty)
            let missed = SlackMessageKey(channel: "D1", ts: "1798550001.000100")
            slack.state.withLock { $0.messages[missed] = .init(text: "Call me", marks: ["pushpin": ["U1"]]) }
            try await sync.scanMarks("pushpin", now: after(600))
            try await sync.scanMarks("pushpin", now: after(1200))
            let found = try await todos(store)
            #expect(found.map(\.title) == ["Call me"])
            #expect(found.first?.message?.place == "direct message")
        }
    }

    @Test func aMarkMadeRightAfterTheFirstScanIsNotLost() async throws {
        try await with { store, slack, sync in
            setMark(slack, true)
            try await sync.scanMarks("pushpin", now: now)
            try await store.record(mark(true, 1))
            try await sync.addMarkedMessages(now: now)
            #expect(try await todos(store).count == 1)
        }
    }

    @Test func aScanNoticesMarksRemovedWhileOffline() async throws {
        try await with { store, slack, sync in
            try await sync.scanMarks("pushpin", now: now)
            setMark(slack, true)
            try await store.record(mark(true, 1))
            try await sync.addMarkedMessages(now: now)
            slack.state.withLock { $0.badGateway = ["reactions.list"] }
            await #expect(throws: SlackError.self) { try await sync.scanMarks("pushpin", now: after(60)) }
            #expect(try await todos(store).count == 1)
            slack.state.withLock { $0.badGateway = [] }
            try await sync.scanMarks("pushpin", now: after(120))
            #expect(try await todos(store).count == 1)
            setMark(slack, false)
            try await sync.scanMarks("pushpin", now: after(180))
            #expect(try await todos(store).isEmpty)
        }
    }

    @Test func aDeletedMessageKeepsItsTodo() async throws {
        try await with { store, slack, sync in
            try await sync.scanMarks("pushpin", now: now)
            try await store.record(mark(true, 1))
            try await sync.addMarkedMessages(now: now)
            slack.state.withLock { $0.messages = [:] }
            try await sync.scanMarks("pushpin", now: after(60))
            #expect(try await todos(store).count == 1)
        }
    }

    @Test func aMessageMarkedAndSavedShowsOnce() async throws {
        for marksFirst in [true, false] {
            try await with { store, slack, sync in
                slack.state.withLock { $0.todos = [.init(id: "Td1", title: "Review", key: key)] }
                try await store.record(mark())
                if marksFirst { try await sync.addMarkedMessages(now: now) }
                #expect(try await sync.syncTodos(now: now))
                try await sync.addMarkedMessages(now: now)
                #expect(try await sync.syncTodos(now: now))
                let found = try await todos(store)
                #expect(found.count == 1)
                #expect(found.first?.message?.isSlackTodo == true)
                try await store.record(mark(false, 50))
                #expect(try await todos(store).count == 1)
            }
        }
    }

    @Test func todosFinishedInSlackAreTickedOff() async throws {
        try await with { store, slack, sync in
            slack.state.withLock {
                $0.todos = [.init(id: "Td1", title: "Hi <@U2>", key: key), .init(id: "Td2", title: "Manual")]
            }
            _ = try await sync.syncTodos(now: now)
            #expect(try await todos(store).map(\.title).sorted() == ["Hi @Dana", "Manual"])
            slack.state.withLock { $0.todos[0].status = "completed" }
            _ = try await sync.syncTodos(now: after(60))
            #expect(try await todos(store).first { $0.title == "Hi @Dana" }?.status == .done)
            slack.state.withLock { $0.todos[0].status = "pending" }
            _ = try await sync.syncTodos(now: after(300))
            #expect(try await todos(store).first { $0.title == "Hi @Dana" }?.status == .open)
        }
    }

    @Test func aGapInALongListNeedsTwoLooks() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { state in
                state.pageSize = 2
                state.todos = (1...5).map { .init(id: "Td\($0)", title: "Task \($0)") }
            }
            _ = try await sync.syncTodos(now: now)
            #expect(try await todos(store).count == 5)
            slack.state.withLock { _ = $0.todos.remove(at: 2) }
            _ = try await sync.syncTodos(now: after(60))
            #expect(try await todos(store).allSatisfy { $0.status == .open })
            _ = try await sync.syncTodos(now: after(120))
            #expect(try await todos(store).filter { $0.status == .done }.map(\.title) == ["Task 3"])
        }
    }

    @Test func aFailedListChangesNothing() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
            _ = try await sync.syncTodos(now: now)
            slack.state.withLock { $0.errors["todos.list"] = "internal_error" }
            await #expect(throws: SlackError.self) { _ = try await sync.syncTodos(now: after(60)) }
            slack.state.withLock { $0.errors["todos.list"] = "feature_not_enabled" }
            #expect(try await sync.syncTodos(now: after(120)) == false)
            #expect(try await todos(store).map(\.status) == [.open])
        }
    }

    @Test func snoozedInSlackIsHiddenUntilItWakes() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
            _ = try await sync.syncTodos(now: now)
            slack.state.withLock { $0.todos[0].status = "snoozed" }
            _ = try await sync.syncTodos(now: after(60))
            #expect(try await todos(store).isEmpty)
            slack.state.withLock { $0.todos[0].status = "pending" }
            _ = try await sync.syncTodos(now: after(120))
            #expect(try await todos(store).map(\.status) == [.open])
        }
    }

    @Test func aTickReachesSlackAfterUndoEnds() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
            _ = try await sync.syncTodos(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.complete(id, now: now)
            try await store.undo(id, now: after(3))
            try await sync.sendChanges(now: after(30))
            #expect(slack.calls("todos.update").isEmpty)
            try await store.complete(id, now: after(40))
            _ = try await sync.syncTodos(now: after(45))
            #expect(try await todos(store).map(\.status) == [.done])
            try await sync.sendChanges(now: after(49))
            #expect(slack.calls("todos.update").isEmpty)
            try await sync.sendChanges(now: after(51))
            #expect(slack.calls("todos.update") == [["todo_id": "Td1", "status": "completed"]])
            slack.state.withLock { $0.todos[0].status = "pending" }
            _ = try await sync.syncTodos(now: after(60))
            #expect(try await todos(store).map(\.status) == [.done])
            try await store.reopen(id, now: after(70))
            try await sync.sendChanges(now: after(81))
            #expect(slack.calls("todos.update").last == ["todo_id": "Td1", "status": "pending"])
            #expect(try await store.nextSlackChange() == nil)
        }
    }

    @Test func offlineTicksAreKeptAndRefusalsReported() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
            _ = try await sync.syncTodos(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.complete(id, now: now)
            slack.state.withLock { $0.isOffline = true }
            await #expect(throws: URLError.self) { try await sync.sendChanges(now: after(11)) }
            #expect(try await todos(store, 86400).first?.isWaiting == true)
            slack.state.withLock {
                $0.isOffline = false
                $0.errors["todos.update"] = "ratelimited"
            }
            await #expect(throws: SlackError.rateLimited(seconds: 90)) {
                try await sync.sendChanges(now: after(11))
            }
            slack.state.withLock { $0.errors["todos.update"] = "salesforce_task_not_editable" }
            let reasons = Mutex<[String]>([])
            try await sync.sendChanges(now: after(200)) { refusal in reasons.withLock { $0.append(refusal.reason) } }
            #expect(reasons.withLock { $0 } == ["Slack doesn't allow changing this to-do from here."])
            let back = try #require(try await todos(store).first)
            #expect(back.status == .open)
            #expect(back.problem != nil)
        }
    }

    @Test func notRelevantStaysHiddenAndSlackIsUnchanged() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A", key: key)] }
            _ = try await sync.syncTodos(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.remove(id, now: now)
            try await store.settle(now: after(31 * 86400))
            _ = try await sync.syncTodos(now: after(31 * 86400))
            try await sync.sendChanges(now: after(31 * 86400))
            let found = try await todos(store)
            #expect(found.map(\.status) == [.removed])
            #expect(found.map(\.title) == ["Slack message"])
            #expect(slack.calls("todos.update").isEmpty)
        }
    }

    @Test func savingAFinishedMessageAgainReopensIt() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A", key: key)] }
            _ = try await sync.syncTodos(now: now)
            slack.state.withLock { $0.todos[0].status = "completed" }
            _ = try await sync.syncTodos(now: after(60))
            #expect(try await todos(store).map(\.status) == [.done])
            slack.state.withLock { $0.todos.append(.init(id: "Td2", title: "A", key: key)) }
            _ = try await sync.syncTodos(now: after(300))
            #expect(try await todos(store).map(\.status) == [.open])
            let id = try #require(try await todos(store).first?.id)
            try await store.complete(id, now: after(310))
            try await sync.sendChanges(now: after(321))
            #expect(slack.calls("todos.update") == [["todo_id": "Td2", "status": "completed"]])
        }
    }

    @Test func aFailedMessageDoesNotBlockTheOthers() async throws {
        try await with { store, slack, sync in
            let gone = SlackMessageKey(channel: "C9", ts: "1.1")
            try await store.record(mark(true, 0, key: gone))
            try await store.record(mark(true, 1))
            try await sync.addMarkedMessages(now: now)
            #expect(try await todos(store).count == 1)
            #expect(try await store.unresolvedMarks().isEmpty)
        }
    }

    @Test func disconnectingRemovesEverythingFromSlack() async throws {
        try await with { store, slack, sync in
            try await store.add("Mine", now: now)
            try await store.record(mark())
            try await sync.addMarkedMessages(now: now)
            try await store.forgetSlack()
            #expect(try await todos(store).map(\.title) == ["Mine"])
            setMark(slack, true)
            try await sync.scanMarks("pushpin", now: after(60))
            #expect(try await todos(store).map(\.title) == ["Mine"])
        }
    }

    @Test func aMarkNoticedLateNeverReopensAClosedTodo() async throws {
        for hides in [true, false] {
            for isLive in [true, false] {
                try await with { store, slack, sync in
                    slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A", key: key)] }
                    try await sync.scanMarks("pushpin", now: now)
                    _ = try await sync.syncTodos(now: now)
                    let id = try #require(try await todos(store).first?.id)
                    if hides { try await store.remove(id, now: after(10)) }
                    else { try await store.complete(id, now: after(10)) }
                    setMark(slack, true)
                    if isLive { try await store.record(mark(true, 5)) }
                    try await sync.addMarkedMessages(now: after(12))
                    try await sync.scanMarks("pushpin", now: after(15))
                    try await sync.sendChanges(now: after(25))
                    #expect(try await todos(store, 25).map(\.status) == [hides ? .removed : .done])
                    #expect(slack.calls("todos.update").count == (hides ? 0 : 1))
                }
            }
        }
    }

    @Test func aTickBeforeTheTodoIsLinkedStillReachesSlack() async throws {
        for undoes in [true, false] {
            for savedLater in [true, false] {
                try await with { store, slack, sync in
                    try await store.record(mark())
                    try await sync.addMarkedMessages(now: now)
                    let id = try #require(try await todos(store).first?.id)
                    try await store.complete(id, now: after(10))
                    slack.state.withLock {
                        $0.todos = [.init(id: "Td1", title: "A", key: key, created: at + (savedLater ? 13 : 5))]
                    }
                    _ = try await sync.syncTodos(now: after(14))
                    if undoes { try await store.undo(id, now: after(16)) }
                    try await sync.sendChanges(now: after(21))
                    let isDone = !undoes && !savedLater
                    #expect(try await todos(store).map(\.status) == [isDone ? .done : .open])
                    #expect(slack.calls("todos.update").count == (isDone ? 1 : 0))
                }
            }
        }
    }

    @Test func markingAgainWorksAfterAnUnseenRemoval() async throws {
        for hides in [true, false] {
            for isLive in [true, false] {
                try await with { store, slack, sync in
                    try await sync.scanMarks("pushpin", now: now)
                    setMark(slack, true)
                    try await store.record(mark(true, 1))
                    try await sync.addMarkedMessages(now: now)
                    let id = try #require(try await todos(store).first?.id)
                    if hides { try await store.remove(id, now: after(5)) }
                    else { try await store.complete(id, now: after(5)) }
                    try await sync.scanMarks("pushpin", now: after(50))
                    setMark(slack, false)
                    try await sync.scanMarks("pushpin", now: after(100))
                    try await sync.scanMarks("pushpin", now: after(150))
                    let closed = try await todos(store).map(\.status)
                    #expect(closed == [hides ? .removed : .done] || closed.isEmpty)
                    setMark(slack, true)
                    if isLive { try await store.record(mark(true, 200)) }
                    try await sync.scanMarks("pushpin", now: after(210))
                    #expect(try await todos(store).map(\.status) == [.open])
                }
            }
        }
    }

    @Test func changingTheEmojiAddsNothingOldAndStillNoticesRemovals() async throws {
        try await with { store, slack, sync in
            let other = SlackMessageKey(channel: "D1", ts: "1798550001.000100")
            slack.state.withLock { $0.messages[other] = .init(text: "Other") }
            try await sync.scanMarks("pushpin", now: now)
            setMark(slack, true)
            try await sync.scanMarks("pushpin", now: after(10))
            #expect(try await todos(store).count == 1)
            try await sync.scanMarks("bookmark", now: after(20))
            #expect(try await todos(store).count == 1)
            setMark(slack, true, key: other)
            setMark(slack, false)
            try await sync.scanMarks("bookmark", now: after(30))
            #expect(try await todos(store).isEmpty)
            setMark(slack, true)
            try await sync.scanMarks("pushpin", now: after(40))
            #expect(try await todos(store).isEmpty)
            slack.state.withLock { $0.messages[key]?.marks = ["pushpin": ["U1"], "bookmark": ["U1"]] }
            try await sync.scanMarks("bookmark", now: after(50))
            let bookmark = { (isAdded: Bool, seconds: Double) in
                SlackReaction(
                    channel: self.key.channel, ts: self.key.ts, emoji: "bookmark", person: "U1",
                    isAdded: isAdded, at: self.at + seconds)
            }
            try await store.record(bookmark(false, 55))
            try await store.record(bookmark(true, 60))
            try await sync.addMarkedMessages(now: after(60))
            #expect(try await todos(store).count == 1)
            try await store.record(bookmark(false, 70))
            #expect(try await todos(store).isEmpty)
        }
    }

    @Test func removingAnUnknownReactionStoresNothing() async throws {
        try await with { store, _, sync in
            try await store.record(mark(false), onlyIfKnown: true)
            try await store.record(mark(true, -5))
            try await sync.addMarkedMessages(now: now)
            #expect(try await todos(store).count == 1)
        }
    }

    @Test func aMissedRemovalIsFoundAmongManyMarks() async throws {
        try await with { store, slack, sync in
            try await sync.scanMarks("pushpin", now: now)
            for index in 1...45 {
                let next = SlackMessageKey(channel: "C1", ts: "17985600\(index + 10).000100")
                slack.state.withLock { $0.messages[next] = .init(marks: ["pushpin": ["U1"]]) }
                try await store.record(mark(true, Double(index), key: next))
            }
            try await sync.addMarkedMessages(now: now)
            #expect(try await todos(store).count == 45)
            setMark(slack, false, key: SlackMessageKey(channel: "C1", ts: "1798560011.000100"))
            try await sync.scanMarks("pushpin", now: after(100))
            #expect(try await todos(store).count == 44)
        }
    }

    @Test func aRateLimitKeepsWhatWasLoaded() async throws {
        try await with { store, slack, sync in
            for index in 1...8 {
                let key = SlackMessageKey(channel: "C1", ts: "\(index).1")
                slack.state.withLock { $0.messages[key] = .init() }
                slack.state.withLock { $0.todos.append(.init(id: "Td\(index)", title: "Task", key: key)) }
            }
            slack.state.withLock { $0.messageLimit = 5 }
            await #expect(throws: SlackError.rateLimited(seconds: 30)) { _ = try await sync.syncTodos(now: now) }
            let kept = try await todos(store)
            #expect(kept.count == 5)
            slack.state.withLock { $0.messageLimit = 5 }
            #expect(try await sync.syncTodos(now: after(60)))
            #expect(try await todos(store).map(\.status) == Array(repeating: .open, count: 8))
        }
    }

    @Test func aTickOutlivesASlackOutage() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
            _ = try await sync.syncTodos(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.complete(id, now: now)
            slack.state.withLock { $0.errors["todos.update"] = "internal_error" }
            for minute in 1...6 { try await sync.sendChanges(now: after(Double(minute) * 70)) }
            #expect(try await todos(store).map(\.status) == [.done])
            slack.state.withLock { $0.errors = [:] }
            try await sync.sendChanges(now: after(600))
            #expect(slack.state.withLock { $0.todos[0].status } == "completed")
        }
    }

    @Test func aRefusalTextGoesAwayOnceSlackChanges() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
            _ = try await sync.syncTodos(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.complete(id, now: now)
            slack.state.withLock { $0.errors["todos.update"] = "salesforce_task_not_editable" }
            try await sync.sendChanges(now: after(11))
            _ = try await sync.syncTodos(now: after(60))
            #expect(try await todos(store).first?.problem != nil)
            slack.state.withLock { $0.todos[0].status = "completed" }
            _ = try await sync.syncTodos(now: after(200))
            #expect(try await todos(store).map(\.status) == [.done])
            #expect(try await todos(store).first?.problem == nil)
        }
    }

    @Test func aHiddenItemLeavesTheRemovedListWhenItEndsInSlack() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
            _ = try await sync.syncTodos(now: now)
            try await store.record(mark())
            try await sync.addMarkedMessages(now: now)
            for todo in try await todos(store) { try await store.remove(todo.id, now: after(1)) }
            #expect(try await todos(store).map(\.status) == [.removed, .removed])
            slack.state.withLock { $0.todos[0].status = "completed" }
            _ = try await sync.syncTodos(now: after(60))
            try await store.record(mark(false, 60))
            #expect(try await todos(store).isEmpty)
        }
    }

    @Test func markingAnOldHiddenMessageAgainShowsItsText() async throws {
        try await with { store, slack, sync in
            try await store.record(mark())
            try await sync.addMarkedMessages(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.remove(id, now: now)
            let later = 31 * 86400.0
            try await store.settle(now: after(later))
            try await store.record(mark(false, later))
            try await store.record(mark(true, later + 1))
            try await sync.addMarkedMessages(now: after(later + 1))
            let found = try await todos(store, later + 2)
            #expect(found.map(\.status) == [.open])
            #expect(found.map(\.title) == ["Can you review the plan?"])
        }
    }

    @Test func markingAMessageSnoozedInSlackShowsIt() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A", key: key)] }
            _ = try await sync.syncTodos(now: now)
            slack.state.withLock { $0.todos[0].status = "snoozed" }
            _ = try await sync.syncTodos(now: after(60))
            #expect(try await todos(store).isEmpty)
            try await store.record(mark(true, 70))
            try await sync.addMarkedMessages(now: after(70))
            _ = try await sync.syncTodos(now: after(120))
            #expect(try await todos(store).map(\.status) == [.open])
            slack.state.withLock { $0.todos[0].status = "pending" }
            _ = try await sync.syncTodos(now: after(180))
            #expect(try await todos(store).first?.message?.isSlackTodo == true)
        }
    }

    @Test func aTodoReopenedInSlackIsNotCompletedAgain() async throws {
        for status in ["completed", "snoozed"] {
            try await with { store, slack, sync in
                slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A", status: status, key: key)] }
                _ = try await sync.syncTodos(now: now)
                try await store.record(mark())
                try await sync.addMarkedMessages(now: now)
                let id = try #require(try await todos(store).first?.id)
                try await store.complete(id, now: after(10))
                try await sync.sendChanges(now: after(30))
                try await store.recordSuccess(.slack, now: after(3600))
                slack.state.withLock { $0.todos[0].status = "pending" }
                _ = try await sync.syncTodos(now: after(3700))
                try await sync.sendChanges(now: after(3800))
                #expect(try await todos(store).map(\.status) == [.open])
                #expect(slack.calls("todos.update").isEmpty)
            }
        }
    }

    @Test func aRepeatedRemovalLeavesAReopenedTodoAlone() async throws {
        try await with { store, _, sync in
            try await store.record(mark())
            try await sync.addMarkedMessages(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.complete(id, now: after(10))
            try await store.record(mark(false, 20))
            try await store.reopen(id, now: after(30))
            try await store.record(mark(false, 20))
            #expect(try await todos(store).map(\.status) == [.open])
        }
    }

    @Test func markingAgainWorksWhenEventsArriveOutOfOrder() async throws {
        for hides in [true, false] {
            try await with { store, _, sync in
                try await store.record(mark())
                try await sync.addMarkedMessages(now: now)
                let id = try #require(try await todos(store).first?.id)
                if hides { try await store.remove(id, now: after(5)) }
                else { try await store.complete(id, now: after(5)) }
                try await store.record(mark(true, 40))
                try await store.record(mark(false, 30))
                try await sync.addMarkedMessages(now: after(41))
                #expect(try await todos(store).map(\.status) == [.open])
            }
        }
    }

    @Test func aLiveMarkCountsEvenAfterAScanSawIt() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A", key: key)] }
            try await sync.scanMarks("pushpin", now: now)
            _ = try await sync.syncTodos(now: now)
            slack.state.withLock { $0.todos[0].status = "completed" }
            _ = try await sync.syncTodos(now: after(60))
            setMark(slack, true)
            try await sync.scanMarks("pushpin", now: after(101))
            #expect(try await todos(store).map(\.status) == [.done])
            try await store.record(mark(true, 100))
            try await sync.addMarkedMessages(now: after(102))
            #expect(try await todos(store).map(\.status) == [.open])
        }
    }

    @Test func reopeningADeletedTodoSaysWhyItFailed() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
            _ = try await sync.syncTodos(now: now)
            slack.state.withLock { $0.todos = [] }
            _ = try await sync.syncTodos(now: after(60))
            let id = try #require(try await todos(store).first?.id)
            try await store.reopen(id, now: after(200))
            let reasons = Mutex<[String]>([])
            try await sync.sendChanges(now: after(211)) { refusal in reasons.withLock { $0.append(refusal.reason) } }
            #expect(reasons.withLock { $0 } == ["This to-do no longer exists in Slack."])
            #expect(try await todos(store).map(\.status) == [.done])
        }
    }

    @Test func anUnsentTickCanBeTakenBack() async throws {
        for isOffline in [true, false] {
            try await with { store, slack, sync in
                slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
                _ = try await sync.syncTodos(now: now)
                let id = try #require(try await todos(store).first?.id)
                try await store.complete(id, now: now)
                slack.state.withLock {
                    $0.isOffline = isOffline
                    $0.errors["todos.update"] = "ratelimited"
                }
                await #expect(throws: (any Error).self) { try await sync.sendChanges(now: after(11)) }
                try await store.reopen(id, now: after(30))
                slack.state.withLock {
                    $0.isOffline = false
                    $0.errors = [:]
                    $0.todos[0].status = "completed"
                }
                try await sync.sendChanges(now: after(600))
                #expect(slack.state.withLock { $0.todos[0].status } == "completed")
            }
        }
    }

    @Test func savingAHiddenMessageLaterShowsIt() async throws {
        for (created, status) in [(5000.0, Status.open), (2, .removed)] {
            try await with { store, slack, sync in
                try await store.record(mark())
                try await sync.addMarkedMessages(now: now)
                let id = try #require(try await todos(store).first?.id)
                try await store.remove(id, now: after(5))
                slack.state.withLock {
                    $0.todos = [.init(id: "Td1", title: "A", key: key, created: at + created)]
                }
                _ = try await sync.syncTodos(now: after(5050))
                #expect(try await todos(store).map(\.status) == [status])
            }
        }
    }

    @Test func markingALocallySnoozedTodoKeepsItSnoozed() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A", key: key)] }
            _ = try await sync.syncTodos(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.snooze(id, until: after(86400), now: now)
            try await store.record(mark(true, 5))
            try await sync.addMarkedMessages(now: after(5))
            #expect(try await todos(store).map(\.status) == [.snoozed])
        }
    }

    @Test func aGapInTheSnoozedListAlsoNeedsTwoLooks() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
            _ = try await sync.syncTodos(now: now)
            slack.state.withLock { state in
                state.pageSize = 1
                state.todos = ["Td2", "Td3"].map { .init(id: $0, title: $0, status: "snoozed") }
            }
            _ = try await sync.syncTodos(now: after(60))
            #expect(try await todos(store).map(\.status) == [.open])
        }
    }

    @Test func aStaleListDoesNotCloseAFreshlyReopenedTodo() async throws {
        try await with { store, slack, sync in
            slack.state.withLock { $0.todos = [.init(id: "Td1", title: "A")] }
            _ = try await sync.syncTodos(now: now)
            let id = try #require(try await todos(store).first?.id)
            try await store.complete(id, now: now)
            try await sync.sendChanges(now: after(11))
            try await store.reopen(id, now: after(200))
            try await sync.sendChanges(now: after(211))
            slack.state.withLock { $0.todos[0].status = "completed" }
            _ = try await sync.syncTodos(now: after(215))
            #expect(try await todos(store).map(\.status) == [.open])
        }
    }

    @Test func aLargeWorkspaceStaysFast() async throws {
        try await with { store, slack, sync in
            let keys = (1...3000).map { SlackMarkKey(channel: "C1", ts: "\($0).1", emoji: "pushpin") }
            let clock = ContinuousClock()
            let time = try await clock.measure {
                try await store.applyMarks(Set(keys), emoji: "pushpin", at: at)
                try await store.applyMarks(Set(keys.dropLast()), emoji: "pushpin", at: at + 1)
                let unseen = try await store.unseenMarks("pushpin", found: Set(keys.dropLast()), before: at + 2)
                #expect(unseen.map(\.ts) == ["3000.1"])
            }
            #expect(time < .seconds(2))
        }
    }

    func event(_ id: String, _ event: String) -> String {
        #"{"type":"events_api","envelope_id":"\#(id)","payload":{"event":\#(event)}}"#
    }

    @Test func liveEventsAreConfirmedOnlyOnceStored() async throws {
        let socket = FakeSocket()
        let seen = Mutex<[SlackReaction]>([])
        let reaction = #"{"type":"reaction_added","user":"U1","reaction":"pushpin","event_ts":"5.5","item":{"type":"message","channel":"C1","ts":"1.1"}}"#
        socket.push(#"{"type":"hello","num_connections":1}"#)
        socket.push(event("a", #"{"type":"message","channel":"C1","text":"secret","ts":"1.0","item":7}"#))
        socket.push(event("b", reaction))
        socket.push(event("c", reaction))
        socket.push(#"{"type":"interactive","envelope_id":"d","payload":{}}"#)
        socket.push("not json")
        socket.push(#"{"type":"disconnect","reason":"refresh_requested"}"#)
        let ready = Mutex(0)
        let ending = try await SlackLive(socket: socket).run(
            onReady: { ready.withLock { $0 += 1 } },
            onReaction: { reaction in
                let isFirst = seen.withLock { $0.append(reaction); return $0.count == 1 }
                if isFirst { throw StoreError.timedOut }
            })
        #expect(ending == .refresh)
        #expect(ready.withLock { $0 } == 1)
        #expect(seen.withLock { $0.count } == 2)
        #expect(seen.withLock { $0.first } == SlackReaction(
            channel: "C1", ts: "1.1", emoji: "pushpin", person: "U1", isAdded: true, at: 5.5))
        #expect(socket.sent.withLock { $0 } == ["a", "c", "d"].map { #"{"envelope_id":"\#($0)"}"# })
    }

    @Test func aDeadConnectionIsNoticed() async throws {
        let socket = FakeSocket(answersPings: false)
        await #expect(throws: URLError.self) {
            _ = try await SlackLive(socket: socket, heartbeat: .milliseconds(50)).run(
                onReady: {}, onReaction: { _ in })
        }
    }

    @Test func usesTheRightTokenForEachCall() async throws {
        let slack = FakeSlack()
        _ = try await slack.client.identity()
        slack.state.withLock { $0.errors["apps.connections.open"] = "invalid_auth" }
        await #expect(throws: SlackError.unauthorized) { _ = try await slack.client.socketAddress() }
        #expect(slack.state.withLock { $0.calls.map(\.token) } == ["Bearer sample-user", "Bearer sample-app"])
    }
}
