import Foundation
import Observation
import Synchronization
import Testing
import TodoCore
@testable import Todobar

final class QuietSocket: SlackSocket {
    private let stream: AsyncThrowingStream<String, any Error>
    private let feed: AsyncThrowingStream<String, any Error>.Continuation
    init() { (stream, feed) = AsyncThrowingStream.makeStream(of: String.self) }
    func push(_ text: String) { feed.yield(text) }
    func receive() async throws -> String {
        for try await text in stream { return text }
        throw URLError(.networkConnectionLost)
    }
    func send(_ text: String) async throws {}
    func ping(_ onAnswer: @escaping @Sendable () -> Void) { onAnswer() }
    func close() { feed.finish() }
}

final class LiveSlack: Sendable {
    let sockets = Mutex<[QuietSocket]>([])
    let errors = Mutex<[String: String]>([:])
    let calls = Mutex<[String]>([])
    let isOffline = Mutex(false)
    let messageDelay = Mutex(Duration.zero)
    let loginDelay = Mutex(Duration.zero)
    let marks = Mutex<[String: String]>([:])
    let directs = Mutex<[String]>([])
    let limits = Mutex<Set<String>>([])
    let own = Mutex<String?>(nil)

    var transport: LinearClient.Transport {
        { [self] request in
            let method = request.url?.lastPathComponent ?? ""
            calls.withLock { $0.append(method) }
            if isOffline.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
            if method == "auth.test" { try await Task.sleep(for: loginDelay.withLock { $0 }) }
            if method == "reactions.get" { try await Task.sleep(for: messageDelay.withLock { $0 }) }
            if limits.withLock({ $0.remove(method) }) != nil {
                return (Data(#"{"ok":false,"error":"ratelimited"}"#.utf8), HTTPURLResponse(
                    url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "2"])!)
            }
            let marked = marks.withLock { $0 }
            func message(_ ts: String) -> [String: Any] {
                [
                    "ts": ts, "text": "Send the report", "user": "U2",
                    "reactions": marked[ts].map { [["name": $0, "users": ["U1"]]] } ?? [],
                ]
            }
            let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let wanted = form.split(separator: "&").first { $0.hasPrefix("timestamp=") }?.dropFirst(10)
            var body: [String: Any] = switch method {
            case "auth.test": ["user_id": "U1", "team_id": "T1", "team": "Sample"]
            case "apps.connections.open": ["url": "wss://wss-primary.slack.com/link"]
            case "todos.list": ["todos": []]
            case "reactions.list": [
                "items": marked.keys.map { ["type": "message", "channel": "C1", "message": message($0)] as [String: Any] }
            ]
            case "reactions.get": ["message": message(String(wanted ?? ""))]
            case "chat.getPermalink": ["permalink": "https://sample.slack.com/archives/C1/p1"]
            case "users.info": ["user": ["name": "dana"]]
            case "conversations.info": ["channel": ["is_im": true]]
            case "search.messages":
                [
                    "messages": [
                        "matches": form.contains("is%3Adm") ? directs.withLock { $0 }.map {
                            ["type": "im", "ts": $0, "text": "Send it", "user": "U2", "channel": ["id": "D1"]]
                        } : form.contains("from%3Ame") ? own.withLock { $0 }.map {
                            [["type": "message", "ts": $0, "text": "Mine", "user": "U1", "channel": ["id": "C1"]]]
                        } ?? [] : []
                    ]
                ]
            case "conversations.replies": ["messages": []]
            case "conversations.history": ["messages": directs.withLock { $0 }.map(message)]
            default: ["ok": false, "error": "unknown_method"]
            }
            if let error = errors.withLock({ $0[method] }) { body = ["ok": false, "error": error] }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (try JSONSerialization.data(withJSONObject: ["ok": true].merging(body) { $1 }), response)
        }
    }

    var open: SlackConnector.OpenSocket {
        { [self] _ in
            let socket = QuietSocket()
            sockets.withLock { $0.append(socket) }
            socket.push(#"{"type":"hello"}"#)
            return socket
        }
    }

    func say(_ ts: String) {
        sockets.withLock { $0.last }?.push(
            #"{"type":"events_api","envelope_id":"m","payload":{"event":{"type":"message","channel":"D1","channel_type":"im","user":"U2","text":"Send it","ts":"\#(ts)"}}}"#)
    }

    func count(_ method: String) -> Int { calls.withLock { $0.count { $0 == method } } }

    func react(_ kind: String, _ emoji: String, _ person: String, _ at: String, ts: String = "1.1") {
        if person == "U1" { marks.withLock { $0[ts] = kind == "reaction_added" ? emoji : nil } }
        sockets.withLock { $0.last }?.push(
            #"{"type":"events_api","envelope_id":"e","payload":{"event":{"type":"\#(kind)","user":"\#(person)","reaction":"\#(emoji)","event_ts":"\#(at)","item":{"type":"message","channel":"C1","ts":"\#(ts)"}}}}"#)
    }
}

struct CountingDetector: RequestDetector {
    let onCall: @Sendable () -> Void

    func requests(in question: AskQuestion) async throws -> [AskAnswer] {
        onCall()
        throw DetectorError.loggedOut
    }
}

struct YesDetector: RequestDetector {
    var problem: DetectorError?

    func requests(in question: AskQuestion) async throws -> [AskAnswer] {
        if let problem { throw problem }
        return question.messages.filter(\.is_new).map { AskAnswer(message: $0.id, title: $0.text) }
    }
}

final class SavedSecrets: Sendable {
    let value: Mutex<Secrets>
    init(_ secrets: Secrets) { value = Mutex(secrets) }

    var vault: Vault {
        Vault(
            read: { [self] in
                try await Task.sleep(for: .milliseconds(30))
                return value.withLock { $0 }
            },
            write: { [self] new in
                try await Task.sleep(for: .milliseconds(30))
                value.withLock { $0 = new }
            })
    }
}

extension AppModelTests {
    nonisolated static let tokens = SlackTokens(user: "sample", app: "sample")

    @Test func aMarkedMessageShowsUpLive() async throws {
        let slack = LiveSlack()
        try await with(slack.transport, slack.open) { model, _ in
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.isLive && model.slack.state == .working })
            let mark = model.slack.emoji
            slack.react("reaction_added", "tada", "U1", "10.1")
            slack.react("reaction_added", mark, "U9", "10.2")
            try await Task.sleep(for: .milliseconds(500))
            #expect(model.messages.isEmpty)
            slack.react("reaction_added", mark, "U1", "10.3")
            #expect(await eventually { model.messages.first?.title == "Send the report" })
            #expect(model.badge == 1)
            let scans = slack.count("reactions.list")
            slack.react("reaction_removed", mark, "U1", "20.1")
            #expect(await eventually { model.messages.isEmpty })
            #expect(slack.count("reactions.list") == scans)
            slack.sockets.withLock { $0.last }?.close()
            #expect(await eventually { slack.sockets.withLock { $0.count } == 2 && model.slack.isLive })
            await model.slack.stop()
        }
    }

    @Test func theReviewLeadsToTodosAndThenToAutomaticOnes() async throws {
        let slack = LiveSlack()
        slack.directs.withLock { $0 = [String(format: "%.6f", Date.now.timeIntervalSince1970 - 3600)] }
        try await with(slack.transport, slack.open, SavedSecrets(Secrets()).vault, YesDetector()) { model, _ in
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.isLive && model.slack.state == .working })
            #expect(slack.count("search.messages") == 0)
            let finder = model.slack.finder
            await finder.startTrial()
            #expect(await eventually { finder.toReview.count == 1 })
            #expect(model.messages.isEmpty)
            await finder.answer(finder.toReview[0], isRequest: true)
            #expect(await eventually { model.messages.map(\.title) == ["Send the report"] })
            #expect(finder.toReview.isEmpty && finder.found.trialYes == 1)
            slack.say("5.5")
            try await Task.sleep(for: .milliseconds(300))
            #expect(finder.found.waiting == 0)
            await finder.setOn(true)
            slack.say("6.6")
            #expect(await eventually { finder.found.waiting == 1 })
            #expect(finder.problem == nil)
            await model.slack.stop()
        }
    }

    @Test func disconnectingClearsTheReview() async throws {
        let slack = LiveSlack()
        slack.directs.withLock { $0 = [String(format: "%.6f", Date.now.timeIntervalSince1970 - 3600)] }
        try await with(slack.transport, slack.open, SavedSecrets(Secrets()).vault, YesDetector()) { model, _ in
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.isLive })
            await model.slack.finder.startTrial()
            #expect(await eventually { model.slack.finder.toReview.count == 1 })
            model.screen = .requests
            model.panelClosed()
            #expect(model.screen == .requests)
            await model.slack.disconnect()
            #expect(model.slack.finder.found == FoundRequests())
            model.panelClosed()
            #expect(model.screen == .today)
        }
    }

    @Test func unreadableAnswersAreReported() async throws {
        let slack = LiveSlack()
        let start = Date.now.timeIntervalSince1970
        slack.directs.withLock { $0 = [3, 2, 1].map { String(format: "%.6f", start - $0 * 20000) } }
        try await with(slack.transport, slack.open, SavedSecrets(Secrets()).vault, YesDetector(problem: .unreadable)) { model, _ in
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.isLive })
            await model.slack.finder.startTrial()
            #expect(await eventually { model.slack.finder.problem == "Claude's answers can't be read" })
            await model.slack.stop()
        }
    }

    @Test func aLimitedScanContinues() async throws {
        let slack = LiveSlack()
        slack.directs.withLock { $0 = [String(format: "%.6f", Date.now.timeIntervalSince1970 - 3600)] }
        slack.limits.withLock { $0 = ["search.messages"] }
        try await with(slack.transport, slack.open, SavedSecrets(Secrets()).vault, YesDetector()) { model, _ in
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.isLive })
            let finder = model.slack.finder
            await finder.startTrial()
            #expect(await eventually { finder.summary == "Slack asked us to wait" })
            #expect(await eventually { finder.toReview.count == 1 })
            #expect(finder.summary == "1 to review")
            await model.slack.stop()
        }
    }

    @Test func aLoggedOutClaudeIsShown() async throws {
        let slack = LiveSlack()
        slack.directs.withLock { $0 = [String(format: "%.6f", Date.now.timeIntervalSince1970 - 3600)] }
        try await with(slack.transport, slack.open, SavedSecrets(Secrets()).vault, YesDetector(problem: .loggedOut)) { model, _ in
            model.slack.finder.patience = 0
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.isLive })
            await model.slack.finder.startTrial()
            #expect(await eventually { model.slack.finder.problem == "Claude Code needs you to log in again" })
            #expect(await eventually { model.slack.finder.needsAttention })
            #expect(model.slack.finder.found.waiting == 1)
            #expect(model.slack.state == .working)
            await model.slack.stop()
        }
    }

    @Test func aGapIsFoundAfterReconnecting() async throws {
        let slack = LiveSlack()
        try await with(slack.transport, slack.open, SavedSecrets(Secrets()).vault, YesDetector()) { model, _ in
            try await model.store.setWatching(true, now: .now.addingTimeInterval(-7200))
            slack.directs.withLock { $0 = [3600, 9000].map { String(format: "%.6f", Date.now.timeIntervalSince1970 - $0) } }
            model.slack.begin(Self.tokens)
            let finder = model.slack.finder
            #expect(await eventually { finder.found.waiting == 1 && finder.isOn })
            #expect(await eventually { !finder.isBusy && slack.count("search.messages") >= 3 })
            slack.directs.withLock { $0.append(String(format: "%.6f", Date.now.timeIntervalSince1970 - 1)) }
            slack.sockets.withLock { $0.last }?.push(#"{"type":"disconnect","reason":"refresh_requested"}"#)
            #expect(await eventually { finder.found.waiting == 2 })
            await model.slack.disconnect()
            let count = slack.count("search.messages")
            await finder.startTrial()
            try await Task.sleep(for: .seconds(1))
            #expect(slack.count("search.messages") == count)
        }
    }

    @Test func aLimitedThreadPassResumes() async throws {
        let slack = LiveSlack()
        slack.own.withLock { $0 = String(format: "%.6f", Date.now.timeIntervalSince1970 - 60) }
        try await with(slack.transport, slack.open, SavedSecrets(Secrets()).vault, YesDetector()) { model, _ in
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.isLive })
            let finder = model.slack.finder
            slack.limits.withLock { $0 = ["conversations.replies"] }
            await finder.setOn(true)
            #expect(await eventually { finder.isHeldBySlack })
            let calls = slack.count("conversations.replies")
            try await Task.sleep(for: .seconds(1))
            #expect(finder.isHeldBySlack && slack.count("conversations.replies") == calls)
            #expect(await eventually { !finder.isHeldBySlack && slack.count("conversations.replies") == calls + 1 })
            #expect(slack.count("search.messages") == 3)
            await model.slack.stop()
        }
    }

    @Test func aLoggedOutClaudeIsNotStartedOverAndOver() async throws {
        let slack = LiveSlack()
        slack.directs.withLock { $0 = [String(format: "%.6f", Date.now.timeIntervalSince1970 - 3600)] }
        let calls = Mutex(0)
        let detector = CountingDetector { calls.withLock { $0 += 1 } }
        try await with(slack.transport, slack.open, SavedSecrets(Secrets()).vault, detector) { model, _ in
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.isLive })
            await model.slack.finder.startTrial()
            #expect(await eventually { calls.withLock { $0 } > 0 })
            try await Task.sleep(for: .seconds(2))
            #expect(calls.withLock { $0 } == 1)
            await model.slack.stop()
        }
    }

    @Test func theSwitchIsKnownWithoutSlack() async throws {
        let slack = LiveSlack()
        slack.isOffline.withLock { $0 = true }
        try await with(slack.transport, slack.open) { model, _ in
            try await model.store.setWatching(true)
            model.start()
            #expect(await eventually { model.slack.finder.isLoaded })
            await model.slack.finder.reload()
            #expect(model.slack.finder.isOn)
        }
    }

    @Test func onlyClearUnansweredRequestsNotify() {
        func ask(_ title: String, _ isUrgent: Bool = true) -> NewAsk {
            NewAsk(todo: UUID(), title: title, author: "Dana", isUrgent: isUrgent)
        }
        #expect(AskNotice.plan([ask("a", false)]).isEmpty)
        #expect(AskNotice.plan([ask("a"), ask("b", false)]).map(\.title) == ["Dana on Slack"])
        let many = AskNotice.plan(["a", "b", "c", "d"].map { ask($0) })
        #expect(many.map(\.title) == ["4 new requests on Slack"])
        #expect(many.first?.todo == nil)
    }

    @Test func dueDatesReadNaturally() {
        let now = Date(timeIntervalSince1970: 1_798_553_700)
        func text(_ days: Double) -> String? {
            Due.text(Calendar.current.startOfDay(for: now.addingTimeInterval(days * 86400)), now: now)
        }
        #expect(Due.text(nil) == nil)
        #expect([text(0), text(1)] == ["due today", "due tomorrow"])
        #expect(text(-2)?.hasPrefix("was due") == true)
    }

    @Test func aMarkMadeWhileBusyShowsUpAtOnce() async throws {
        let slack = LiveSlack()
        try await with(slack.transport, slack.open) { model, _ in
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.isLive && model.slack.state == .working })
            try await Task.sleep(for: .milliseconds(500))
            slack.messageDelay.withLock { $0 = .milliseconds(500) }
            slack.react("reaction_added", model.slack.emoji, "U1", "10.1")
            try await Task.sleep(for: .milliseconds(200))
            slack.react("reaction_added", model.slack.emoji, "U1", "10.2", ts: "2.2")
            #expect(await eventually { model.messages.count == 2 })
            await model.slack.stop()
        }
    }

    @Test func aBrokenTodoListDoesNotStopMarks() async throws {
        let slack = LiveSlack()
        slack.errors.withLock { $0["todos.list"] = "internal_error" }
        try await with(slack.transport, slack.open) { model, _ in
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.state == .failing("Slack's to-do list can't be loaded") })
            #expect(slack.count("reactions.list") > 0)
            await model.slack.stop()
        }
    }

    @Test func onlyARealRefusalBlamesTheAppToken() async throws {
        for (problem, isRefused) in [
            ("internal_error", false), ("invalid_auth", true), ("not_allowed_token_type", true),
        ] {
            let slack = LiveSlack()
            slack.errors.withLock { $0["apps.connections.open"] = problem }
            try await with(slack.transport, slack.open) { model, _ in
                model.slack.begin(Self.tokens)
                #expect(await eventually {
                    model.slack.state == .working && slack.count("apps.connections.open") > 0
                })
                try await Task.sleep(for: .milliseconds(200))
                #expect(model.slack.needsAppToken == isRefused)
                #expect(model.slack.needsAttention == isRefused)
                await model.slack.stop()
            }
        }
    }

    @Test func aLongFailureIsShownInTheMenuBar() async throws {
        let slack = LiveSlack()
        slack.isOffline.withLock { $0 = true }
        try await with(slack.transport, slack.open) { model, _ in
            model.slack.patience = 0.1
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.failingSince != nil })
            #expect(!model.slack.needsAttention)
            try await Task.sleep(for: .milliseconds(200))
            let isNoticed = Mutex(false)
            withObservationTracking { _ = model.slack.needsAttention } onChange: {
                isNoticed.withLock { $0 = true }
            }
            model.slack.begin(Self.tokens)
            #expect(await eventually { model.slack.needsAttention })
            #expect(isNoticed.withLock { $0 })
            await model.slack.stop()
        }
    }

    @Test func aNewAppTokenKeepsTheTodos() async throws {
        let slack = LiveSlack()
        let saved = SavedSecrets(Secrets(linear: "a", slack: SlackTokens(user: "xoxp-sample", app: "xapp-sample")))
        try await with(slack.transport, slack.open, saved.vault) { model, _ in
            await model.slack.start()
            #expect(await eventually { model.slack.isLive })
            slack.react("reaction_added", model.slack.emoji, "U1", "10.1")
            #expect(await eventually { model.messages.count == 1 })
            slack.errors.withLock { $0["apps.connections.open"] = "invalid_auth" }
            slack.sockets.withLock { $0.last }?.close()
            #expect(await eventually { model.slack.needsOnlyAppToken })
            slack.errors.withLock { $0 = [:] }
            model.slack.appDraft = "xapp-newer"
            await model.slack.connect()
            #expect(model.slack.connectProblem == nil)
            #expect(await eventually { model.slack.isLive && !model.slack.needsAppToken })
            #expect(saved.value.withLock { $0.slack } == SlackTokens(user: "xoxp-sample", app: "xapp-newer"))
            #expect(model.messages.count == 1)
            await model.slack.disconnect()
            #expect(await eventually { model.messages.isEmpty })
            #expect(model.slack.state == .off)
            #expect(saved.value.withLock { $0.linear } == "a")
            #expect(saved.value.withLock { $0.slack } == nil)
        }
    }

    @Test func aFailedConnectSavesNothingAndSaysWhy() async throws {
        for (problem, text) in [
            ("internal_error", "Slack couldn't be reached. Try again."),
            ("missing_scope", "Slack didn't accept the app token."),
        ] {
            let slack = LiveSlack()
            slack.errors.withLock { $0["apps.connections.open"] = problem }
            let saved = SavedSecrets(Secrets(linear: "a", slack: nil))
            try await with(slack.transport, slack.open, saved.vault) { model, _ in
                model.slack.userDraft = "xoxp-sample"
                model.slack.appDraft = "xapp-sample"
                await model.slack.connect()
                #expect(model.slack.connectProblem == text)
                #expect(model.slack.state == .off)
                #expect(saved.value.withLock { $0.slack } == nil)
                await model.slack.stop()
            }
        }
    }

    @Test func aFailedConnectKeepsANewerRefusal() async throws {
        let slack = LiveSlack()
        let saved = SavedSecrets(
            Secrets(linear: nil, slack: SlackTokens(user: "xoxp-sample", app: "xapp-sample")))
        slack.errors.withLock { $0["apps.connections.open"] = "invalid_auth" }
        try await with(slack.transport, slack.open, saved.vault) { model, _ in
            await model.slack.start()
            #expect(await eventually { model.slack.needsOnlyAppToken && model.slack.state == .working })
            slack.errors.withLock {
                $0["auth.test"] = "token_revoked"
                $0["todos.list"] = "token_revoked"
            }
            slack.loginDelay.withLock { $0 = .milliseconds(800) }
            model.slack.appDraft = "xapp-newer"
            async let connecting: Void = model.slack.connect()
            try await Task.sleep(for: .milliseconds(200))
            model.slack.sync()
            await connecting
            #expect(model.slack.state == .badKey)
            #expect(!model.slack.needsOnlyAppToken)
            await model.slack.stop()
        }
    }

    @Test func disconnectingWithoutTheDatabaseCanBeRetried() async throws {
        let slack = LiveSlack()
        let saved = SavedSecrets(Secrets(linear: nil, slack: SlackTokens(user: "xoxp-sample", app: "xapp-sample")))
        let connector = SlackConnector(
            store: TodoStore(socketPath: "/nonexistent", database: "none", timeout: .milliseconds(300)),
            vault: saved.vault, transport: slack.transport, openSocket: slack.open)
        await connector.start()
        await connector.disconnect()
        #expect(connector.isConnected)
        #expect(connector.connectProblem != nil)
        #expect(saved.value.withLock { $0.slack } != nil)
        await connector.stop()
    }

    @Test func aKeySavedByAnotherCopyIsKept() async throws {
        let saved = SavedSecrets(Secrets(linear: "a", slack: nil))
        let running = saved.vault
        _ = try await running.load()
        try await saved.vault.change { $0.slack = Self.tokens }
        try await running.change { $0.linear = "b" }
        #expect(saved.value.withLock { $0.linear } == "b")
        #expect(saved.value.withLock { $0.slack } == Self.tokens)
    }

    @Test func savingOneKeyKeepsTheOther() async throws {
        let saved = SavedSecrets(Secrets(linear: "a", slack: nil))
        let vault = saved.vault
        async let first: Void = vault.change { $0.linear = "b" }
        async let second: Void = vault.change { $0.slack = Self.tokens }
        _ = try await (first, second)
        #expect(saved.value.withLock { $0.linear } == "b")
        #expect(saved.value.withLock { $0.slack } == Self.tokens)
    }
}
