import Foundation
import Synchronization
import Testing
@testable import TodoCore

final class FakeDetector: RequestDetector {
    typealias Answer = @Sendable (AskQuestion) throws -> [AskAnswer]
    let questions = Mutex<[AskQuestion]>([])
    let answer: Mutex<Answer>

    init(_ answer: @escaping Answer) { self.answer = Mutex(answer) }

    convenience init() {
        self.init { question in
            question.messages.filter { $0.is_new && $0.text.contains("please") }
                .map { AskAnswer(message: $0.id, title: "Do: " + $0.text) }
        }
    }

    func requests(in question: AskQuestion) async throws -> [AskAnswer] {
        questions.withLock { $0.append(question) }
        return try answer.withLock { $0 }(question)
    }

    var asked: [AskQuestion] { questions.withLock { $0 } }
    var texts: [String] { asked.flatMap { $0.messages.map(\.text) } }
}

@Suite struct AskTests {
    let now = Date(timeIntervalSince1970: 1_798_553_700)
    func after(_ seconds: Double) -> Date { now.addingTimeInterval(seconds) }
    func ts(_ seconds: Double) -> String { String(format: "%.6f", now.timeIntervalSince1970 + seconds) }

    func with(
        _ detector: FakeDetector = FakeDetector(),
        _ body: (TodoStore, FakeSlack, AskFinder) async throws -> Void
    ) async throws {
        try await TestDatabase.with { store, _ in
            let slack = FakeSlack()
            try await store.setWatching(true, now: after(-86400))
            try await body(store, slack, AskFinder(client: slack.client, store: store, me: "U1", detector: detector))
        }
    }

    @discardableResult
    func say(
        _ slack: FakeSlack, _ text: String, at seconds: Double, in channel: String = "D1",
        by user: String = "U2", thread: Double? = nil, bot: String? = nil
    ) -> SlackPost {
        let key = SlackMessageKey(channel: channel, ts: ts(seconds))
        slack.state.withLock {
            $0.messages[key] = .init(text: text, user: user, thread: thread.map(ts), bot: bot)
        }
        let type = channel.hasPrefix("D") ? "im" : channel.hasPrefix("G") ? "mpim" : "channel"
        return SlackPost(
            channel: channel, ts: key.ts, channelType: type, thread: thread.map(ts), user: user,
            text: text, bot: bot)
    }

    func finish(_ finder: AskFinder, at seconds: Double) async throws -> [NewAsk] {
        var added: [NewAsk] = []
        while true {
            added += try await finder.store.acceptNew(now: after(seconds))
            guard try await finder.checkNext(now: after(seconds)) != .idle else { return added }
        }
    }

    func catchUp(
        _ finder: AskFinder, from seconds: Double, floor: Double? = nil, isTrial: Bool = false,
        at time: Double = 0
    ) async throws {
        let start = now.timeIntervalSince1970 + seconds
        try await finder.search(from: start, isTrial: isTrial, now: after(time))
        try await finder.readThreads(
            from: start, notBefore: now.timeIntervalSince1970 + (floor ?? seconds),
            pass: after(time).timeIntervalSince1970, isTrial: isTrial, now: after(time))
    }

    func open(_ store: TodoStore, _ seconds: Double = 0) async throws -> [String] {
        try await store.load(now: after(seconds)).todos.filter { $0.status == .open }.map(\.title)
    }

    @Test(arguments: [
        ("im", nil, "hi", "U2", nil, nil, false, AskKind.dm),
        ("mpim", nil, "hi", "U2", nil, nil, false, .group),
        ("channel", nil, "hey <@U1>", "U2", nil, nil, false, .mention),
        ("channel", "1.0", "reply", "U2", nil, nil, true, .thread),
        ("channel", "1.0", "reply", "U2", nil, nil, false, nil),
        ("channel", nil, "hello all", "U2", nil, nil, true, nil),
        ("channel", nil, "hey <@U9>", "U2", nil, nil, false, nil),
        ("im", nil, "mine", "U1", nil, nil, false, nil),
        ("im", nil, "bot", "U2", "B1", nil, false, nil),
        ("im", nil, "slackbot", "USLACKBOT", nil, nil, false, nil),
        ("im", nil, "edited", "U2", nil, "message_changed", false, nil),
        ("im", nil, "joined", "U2", nil, "channel_join", false, nil),
        ("im", nil, "with a file", "U2", nil, "file_share", false, .dm),
        ("im", nil, "  ", "U2", nil, nil, false, nil),
    ] as [(String, String?, String, String, String?, String?, Bool, AskKind?)])
    func onlyMessagesInScopePass(
        _ type: String, _ thread: String?, _ text: String, _ user: String, _ bot: String?,
        _ subtype: String?, _ isMine: Bool, _ kind: AskKind?
    ) {
        let post = SlackPost(
            channel: "X", ts: "2.0", channelType: type, thread: thread, user: user, text: text, bot: bot,
            subtype: subtype)
        #expect(SlackGate.kind(of: post, for: "U1", isMyThread: isMine) == kind)
    }

    @Test func secretsAreHidden() {
        let hidden = [
            "password: hunter2", "the password is hunter2!", "הסיסמה היא abc123", "api_key=abcdef",
            "use " + "sk-" + "abcdefgh12345678", "postgres://bob:letmein@db.example.com/x",
            "eyJhbGciOiJI.eyJzdWIiOiIx.c2lnbmF0dXJl",
            "-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----",
            "The password is: hunter2", "DB_PASSWORD=hunter2", "client_secret: hunter2",
            "access_token=hunter2", "AWS_SECRET_ACCESS_KEY=hunter2abc", "{\"password\": \"hunter2\"}",
            "*Password:* hunter2", "redis://:hunter2@cache.example.com:6379", "postgres://bob:hunter2/x@db",
            "passwords: hunter2", "Authorization: Bearer hunter2abcdefghijk", "password: letmein",
        ]
        for text in hidden {
            #expect(Redactor.clean(text).contains("[hidden]"), "\(text)")
            for secret in ["hunter2", "abc123", "abcdef", "letmein", "c2lnbmF0dXJl"] {
                #expect(!Redactor.clean(text).contains(secret), "\(text)")
            }
        }
        for text in ["the token is expired", "Token: please rotate it", "see ASIA_PACIFIC_REPORT", "the password is wrong",
            "password reset is done", "shipping: tomorrow at 5", "can you reset my password?", "see https://a.co/b", "מה הקוד?"] {
            #expect(Redactor.clean(text) == text)
        }
    }

    @Test func aRequestBecomesATodoAfterAQuietMoment() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            say(slack, "good morning", at: -600)
            let post = say(slack, "please send the deck", at: 0)
            #expect(try await finder.receive(post, now: now))
            #expect(try await finder.receive(post, now: after(1)))
            #expect(try await finder.checkNext(now: after(60)) == .idle)
            let added = try await finish(finder, at: 91)
            #expect(added.map(\.title) == ["Do: please send the deck"])
            #expect(added.first?.isUrgent == true)
            #expect(try await open(store) == ["Do: please send the deck"])
            #expect(detector.asked.count == 1)
            let question = try #require(detector.asked.first)
            #expect(question.messages.map(\.is_new) == [false, true])
            #expect(question.messages.map(\.sender) == ["Dana", "Dana"])
            #expect(question.user_name == "Noam")
            #expect(question.conversation == "direct message")
            let message = try #require(try await store.load(now: now).todos.first?.message)
            #expect(message.isAsk && message.author == "Dana" && message.permalink != nil)
            #expect(try await finder.receive(post, now: after(400)))
            #expect(try await finish(finder, at: 900).isEmpty)
            #expect(try await open(store).count == 1)
        }
    }

    @Test func aBusyConversationIsCheckedAfterFiveMinutes() async throws {
        try await with { store, slack, finder in
            for second in stride(from: 0.0, through: 300, by: 60) {
                let post = say(slack, "please \(Int(second))", at: second)
                _ = try await finder.receive(post, now: after(second))
            }
            #expect(try await finder.checkNext(now: after(299)) == .idle)
            #expect(try await finish(finder, at: 301).count == 6)
        }
    }

    @Test func otherChannelMessagesAreNeverStoredOrSent() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            say(slack, "secret plans please", at: -50, in: "C1")
            #expect(try await finder.receive(say(slack, "please hide this", at: -40, in: "C1"), now: now) == false)
            #expect(try await finder.receive(
                say(slack, "please, a stranger's thread", at: -30, in: "C1", thread: -50), now: now) == false)
            #expect(try await finder.receive(say(slack, "please help <@U1>", at: 0, in: "C1"), now: now))
            _ = try await finish(finder, at: 100)
            #expect(detector.texts == ["please help @Noam"])
            #expect(slack.calls("conversations.history").isEmpty)
            #expect(try await store.strings("select count(*)::text from slack_checks") == ["1"])
        }
    }

    @Test func repliesInMyThreadsAreChecked() async throws {
        try await with { store, slack, finder in
            _ = try await finder.receive(say(slack, "I shipped it", at: 0, in: "C1", by: "U1"), now: now)
            let reply = say(slack, "please fix the toggle", at: 10, in: "C1", thread: 0)
            #expect(try await finder.receive(reply, now: after(10)))
            #expect(try await finish(finder, at: 101).count == 1)
            #expect(try await store.load(now: now).todos.first?.message?.hasReplied == false)
            _ = try await finder.receive(say(slack, "on it", at: 200, in: "C1", by: "U1", thread: 0), now: after(200))
            #expect(try await store.load(now: now).todos.first?.message?.hasReplied == true)
        }
    }

    @Test func theTrialAddsNothingWithoutAYes() async throws {
        try await with { store, slack, finder in
            say(slack, "please one", at: -7200)
            say(slack, "please two", at: -90000)
            say(slack, "just news", at: -100_000)
            say(slack, "please, from a robot", at: -3000, in: "D2", by: "UB")
            say(slack, "please, too old", at: -5 * 86400)
            try await store.startTrial(now: now)
            #expect(try await store.watch().isLoadingTrial)
            #expect(try await store.watch().trial_from == now.timeIntervalSince1970 - 3 * 86400)
            try await catchUp(finder, from: -3 * 86400, isTrial: true)
            try await store.finishLoadingTrial(startedAt: now)
            #expect(try await finish(finder, at: 0).isEmpty)
            #expect(try await open(store).isEmpty)
            var found = try await store.foundRequests()
            #expect(found.waiting == 0)
            #expect(found.items.map(\.state) == [.ask, .ask, .skip])
            try await store.answer(found.items[0], isRequest: true, now: now)
            try await store.answer(found.items[1], isRequest: false, now: now)
            try await store.answer(found.items[2], isRequest: true, now: now)
            #expect(try await open(store).sorted() == ["Do: please one", "just news"])
            found = try await store.foundRequests()
            #expect(found.trialYes == 1 && found.trialNo == 1 && found.trialMissed == 1)
            #expect(found.items.map(\.state) == [.no])
            try await catchUp(finder, from: -3 * 86400, at: 5)
            #expect(try await finish(finder, at: 1000).isEmpty)
            #expect(try await open(store).count == 2)
        }
    }

    @Test func missedMessagesAreCaughtUp() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            say(slack, "please a", at: -500)
            say(slack, "please b", at: -490, in: "G1")
            say(slack, "please c <@U1>", at: -480, in: "C1")
            say(slack, "my own message", at: -1000, in: "C2", by: "U1")
            say(slack, "please d", at: -470, in: "C2", thread: -1000)
            say(slack, "please, not mine", at: -460, in: "C3")
            say(slack, "please, bot reply", at: -450, in: "C2", by: "UB", thread: -1000, bot: "B1")
            try await catchUp(finder, from: -2000)
            #expect(try await finish(finder, at: 91).count == 4)
            #expect(!detector.texts.contains { $0.contains("not mine") })
            let places = Set(detector.asked.map(\.conversation))
            #expect(places == ["direct message", "group message", "thread in #product"])
        }
    }

    @Test func myAnswerIsShownToClaudeAndMarksTheTodo() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            let post = say(slack, "please review", at: 0)
            say(slack, "sure, tomorrow", at: 30, by: "U1")
            _ = try await finder.receive(post, now: now)
            let added = try await finish(finder, at: 91)
            #expect(added.map(\.isUrgent) == [false])
            #expect(detector.asked.first?.messages.last?.is_me == true)
            #expect(try await store.load(now: now).todos.first?.message?.hasReplied == true)
        }
    }

    @Test func aFollowUpUpdatesTheOpenTodo() async throws {
        let detector = FakeDetector { question in
            guard let new = question.messages.last(where: \.is_new) else { return [] }
            return [AskAnswer(
                message: new.id, title: "Send the deck", due: "2026-12-31",
                followUp: question.open_todos.first?.id)]
        }
        try await with(detector) { store, slack, finder in
            _ = try await finder.receive(say(slack, "send the deck", at: 0), now: now)
            #expect(try await finish(finder, at: 91).count == 1)
            _ = try await finder.receive(say(slack, "any update?", at: 5000), now: after(5000))
            #expect(try await finish(finder, at: 5100).isEmpty)
            #expect(detector.asked.last?.open_todos.map(\.title) == ["Send the deck"])
            #expect(try await open(store) == ["Send the deck"])
            #expect(try await store.load(now: now).todos.first?.message?.due == SlackText.day("2026-12-31"))
        }
    }

    @Test func inventedAnswersAreIgnored() async throws {
        let detector = FakeDetector { _ in
            [
                AskAnswer(message: "m99", title: "Invented"), AskAnswer(message: "m1", title: "Old message"),
                AskAnswer(message: "m2", title: "  "),
            ]
        }
        try await with(detector) { store, slack, finder in
            say(slack, "old", at: -100)
            _ = try await finder.receive(say(slack, "new", at: 0), now: now)
            #expect(try await finish(finder, at: 91).isEmpty)
            #expect(try await open(store).isEmpty)
            #expect(try await store.foundRequests().items.map(\.state) == [.skip])
        }
        #expect(AskFinder.due("2026-13-45", now: now) == nil)
        #expect(AskFinder.due("tomorrow", now: now) == nil)
        #expect(AskFinder.due("2099-01-01", now: now) == nil)
        #expect(AskFinder.due("2026-12-31", now: now) == "2026-12-31")
        #expect(AskFinder.title("a\0b") == "ab")
        #expect(AskFinder.title(String(repeating: "x", count: 500))?.count == 120)
    }

    @Test func aDeletedMessageIsForgotten() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            _ = try await finder.receive(say(slack, "please ignore", at: 0), now: now)
            slack.state.withLock { $0.messages = [:] }
            #expect(try await finish(finder, at: 91).isEmpty)
            #expect(detector.asked.isEmpty)
            let found = try await store.foundRequests()
            #expect(found.items.isEmpty && found.waiting == 0)
        }
    }

    @Test func unreadableAnswersEndInTheCouldntCheckList() async throws {
        let detector = FakeDetector { _ in throw DetectorError.unreadable }
        try await with(detector) { store, slack, finder in
            _ = try await finder.receive(say(slack, "please try", at: 0), now: now)
            for minute in 2...6 { _ = try? await finish(finder, at: Double(minute) * 100) }
            #expect(detector.asked.count == 3)
            #expect(try await store.foundRequests().items.map(\.state) == [.failed])
            detector.answer.withLock {
                $0 = { [AskAnswer(message: $0.messages.last?.id ?? "", title: "Try")] }
            }
            try await store.checkFailedAgain()
            #expect(try await finish(finder, at: 2000).map(\.title) == ["Try"])
        }
    }

    @Test func messagesWaitWhileClaudeIsUnavailable() async throws {
        let problem = Mutex(DetectorError.loggedOut)
        let detector = FakeDetector { _ in throw problem.withLock { $0 } }
        try await with(detector) { store, slack, finder in
            _ = try await finder.receive(say(slack, "please wait", at: 0), now: now)
            for error in [DetectorError.loggedOut, .usageLimit, .notInstalled, .broken] {
                problem.withLock { $0 = error }
                await #expect(throws: error) { _ = try await finder.checkNext(now: after(100)) }
            }
            #expect(try await store.foundRequests().waiting == 1)
            #expect(try await store.strings("select calls::text from slack_watch") == ["1"])
            #expect(try await store.strings("select snippet from slack_checks where snippet is not null").isEmpty)
            detector.answer.withLock {
                $0 = { [AskAnswer(message: $0.messages.last?.id ?? "", title: "Waited")] }
            }
            #expect(try await finish(finder, at: 1000).map(\.title) == ["Waited"])
        }
    }

    @Test func theDailyLimitStopsCallsUntilTomorrow() async throws {
        try await with { store, slack, finder in
            _ = try await finder.receive(say(slack, "please count", at: 0), now: now)
            #expect(try await store.countCall(now: now))
            try await store.run("update slack_watch set calls = \(TodoStore.dailyCalls)")
            await #expect(throws: DetectorError.dailyLimit) { _ = try await finder.checkNext(now: after(100)) }
            #expect(try await finish(finder, at: 86400).count == 1)
        }
    }

    @Test func anIgnoredConversationIsLeftAlone() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            _ = try await finder.receive(say(slack, "please one", at: 0), now: now)
            let id = try #require(try await finish(finder, at: 91).first?.todo)
            try await store.mute(id)
            _ = try await finder.receive(say(slack, "please two", at: 200), now: after(200))
            try await catchUp(finder, from: -10, at: 300)
            #expect(try await finish(finder, at: 1000).isEmpty)
            #expect(detector.asked.count == 1)
            let mutes = try await store.foundRequests().mutes
            #expect(mutes.map(\.name) == ["Dana"])
            try await store.unmute(mutes[0])
            _ = try await finder.receive(say(slack, "please three", at: 1100), now: after(1100))
            #expect(try await finish(finder, at: 1200).count == 1)
        }
    }

    @Test func aMarkedMessageIsNotAddedTwice() async throws {
        try await with { store, slack, finder in
            let sync = SlackSync(client: slack.client, store: store, me: "U1")
            let post = say(slack, "please once", at: 0)
            let mark = { (isAdded: Bool, seconds: Double) in
                SlackReaction(
                    channel: post.channel, ts: post.ts, emoji: "pushpin", person: "U1", isAdded: isAdded,
                    at: self.now.timeIntervalSince1970 + seconds)
            }
            _ = try await finder.receive(post, now: now)
            try await store.record(mark(true, 10))
            try await sync.addMarkedMessages(now: after(10))
            _ = try await finish(finder, at: 91)
            #expect(try await open(store).count == 1)

            _ = try await finder.receive(say(slack, "please twice", at: 200), now: after(200))
            let second = try #require(try await finish(finder, at: 300).first)
            let key = SlackMessageKey(channel: "D1", ts: ts(200))
            for (isAdded, seconds) in [(true, 310.0), (false, 320)] {
                try await store.record(SlackReaction(
                    channel: key.channel, ts: key.ts, emoji: "pushpin", person: "U1", isAdded: isAdded,
                    at: now.timeIntervalSince1970 + seconds))
                try await sync.addMarkedMessages(now: after(seconds))
            }
            #expect(try await store.load(now: now).todos.contains { $0.id == second.todo })
        }
    }

    @Test func hiddenRequestsStayHiddenAndTextIsDeleted() async throws {
        try await with { store, slack, finder in
            _ = try await finder.receive(say(slack, "please hide", at: 0), now: now)
            _ = try await finder.receive(say(slack, "only news", at: 5, in: "D2"), now: now)
            let id = try #require(try await finish(finder, at: 91).first?.todo)
            try await store.remove(id, now: after(100))
            #expect(try await store.load(now: now).todos.map(\.status) == [.removed])
            try await catchUp(finder, from: -10, at: 200)
            #expect(try await finish(finder, at: 500).isEmpty)
            try await store.settle(now: after(8 * 86400))
            #expect(try await store.strings("select snippet from slack_checks where snippet is not null").isEmpty)
            #expect(try await store.load(now: now).todos.map(\.status) == [.removed])
            try await store.settle(now: after(31 * 86400))
            #expect(try await store.load(now: now).todos.isEmpty)
            #expect(try await store.strings("select ts from slack_checks").isEmpty)
        }
    }

    @Test func turningItOffStopsNewChecks() async throws {
        try await with { store, slack, finder in
            _ = try await finder.receive(say(slack, "please", at: 0), now: now)
            try await store.setWatching(false, now: after(10))
            #expect(try await finish(finder, at: 500).isEmpty)
            try await store.setWatching(true, now: after(600))
            #expect(try await store.watch().caught_up_to == after(600).timeIntervalSince1970)
            #expect(try await store.watch().watching_since == after(600).timeIntervalSince1970)
            try await store.finishLoadingTrial(startedAt: after(20))
            try await store.setWatching(false, now: after(700))
            try await store.setWatching(true, now: after(800))
            #expect(try await store.watch().caught_up_to == after(800).timeIntervalSince1970)
            try await store.forgetSlack()
            #expect(try await store.watch() == SlackWatch())
        }
    }

    @Test func onlyRequestsAndDirectMessagesAreShownAsOpenTodos() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            let sync = SlackSync(client: slack.client, store: store, me: "U1")
            for (channel, text) in [("C1", "layoffs plan"), ("D1", "password: hunter2")] {
                let post = say(slack, text, at: -500, in: channel)
                try await store.record(SlackReaction(
                    channel: channel, ts: post.ts, emoji: "pushpin", person: "U1", isAdded: true,
                    at: now.timeIntervalSince1970))
            }
            try await sync.addMarkedMessages(now: now)
            _ = try await finder.receive(say(slack, "please help <@U1>", at: 0, in: "C1"), now: now)
            _ = try await finder.receive(say(slack, "please help", at: 1), now: now)
            _ = try await finish(finder, at: 100)
            #expect(detector.asked.flatMap(\.open_todos).map(\.title) == ["password: [hidden]"])
        }
    }

    @Test func aMentionInsideAnAttachmentDoesNotOpenAStrangersThread() async throws {
        try await with { store, slack, finder in
            say(slack, "root", at: -100, in: "C1", by: "U3")
            let post = say(slack, "forwarded", at: -50, in: "C1", thread: -100)
            slack.state.withLock { $0.mentions = [post.ts] }
            try await catchUp(finder, from: -1000)
            #expect(try await store.foundRequests().waiting == 0)
            #expect(try await !store.isMyThread("C1", ts(-100)))
        }
    }

    @Test func aRequestFollowedByManyMessagesIsStillFound() async throws {
        try await with { store, slack, finder in
            _ = try await finder.receive(say(slack, "please send the contract", at: 0), now: now)
            for index in 1...230 { say(slack, "line \(index)", at: Double(index), by: "U1") }
            _ = try await finder.receive(say(slack, "please book the room", at: 300), now: now)
            #expect(try await finish(finder, at: 400).count == 2)
        }
    }

    @Test func anOutageOfSlackLosesNothing() async throws {
        try await with { store, slack, finder in
            _ = try await finder.receive(say(slack, "please wait", at: 0), now: now)
            slack.state.withLock { $0.errors["conversations.history"] = "internal_error" }
            for hour in 1...30 {
                await #expect(throws: SlackError.failed("internal_error")) {
                    _ = try await finder.checkNext(now: after(Double(hour) * 3600))
                }
            }
            slack.state.withLock { $0.errors["conversations.history"] = "strange_error" }
            for hour in 31...40 { _ = try await finish(finder, at: Double(hour) * 3600) }
            #expect(try await store.foundRequests().items.map(\.state) == [.failed])
            slack.state.withLock { $0.errors = [:] }
            try await store.checkFailedAgain()
            #expect(try await finish(finder, at: 50 * 3600).count == 1)
        }
    }

    @Test func oneBrokenThreadDoesNotStopTheOthers() async throws {
        try await with { store, slack, finder in
            for index in 0..<60 {
                let channel = "C\(index)"
                say(slack, "mine", at: -2000, in: channel, by: "U1")
                say(slack, "please \(index)", at: -100, in: channel, thread: -2000)
            }
            slack.state.withLock { $0.brokenChannels = ["C7"] }
            try await catchUp(finder, from: -500)
            #expect(try await store.foundRequests().waiting == 59)
            slack.state.withLock { $0.brokenChannels = [] }
            try await catchUp(finder, from: 0, floor: -500, at: 4000)
            #expect(try await store.foundRequests().waiting == 60)
        }
    }

    @Test func aRateLimitedCatchUpContinuesWhereItStopped() async throws {
        try await with { store, slack, finder in
            for index in 0..<5 { say(slack, "mine", at: -100, in: "C\(index)", by: "U1") }
            try await finder.search(from: now.timeIntervalSince1970 - 500, isTrial: false, now: now)
            slack.state.withLock { $0.brokenChannels = ["C0", "C1", "C2", "C3", "C4"] }
            await #expect(throws: SlackError.failed("internal_error")) {
                try await finder.readThreads(
                    from: 0, notBefore: 0, pass: now.timeIntervalSince1970, isTrial: false, now: now)
            }
            #expect(try await store.unreadThreads(before: now.timeIntervalSince1970).count == 3)
        }
    }

    @Test func nothingIsAddedAfterTurningItOff() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            detector.answer.withLock { $0 = { _ in throw DetectorError.unreadable } }
            _ = try await finder.receive(say(slack, "please fail", at: 0), now: now)
            for minute in 2...6 { _ = try? await finish(finder, at: Double(minute) * 100) }
            say(slack, "please", at: 10, in: "D2")
            try await store.setWatching(false, now: after(20))
            try await catchUp(finder, from: -10, at: 30)
            try await store.checkFailedAgain()
            #expect(try await store.foundRequests().waiting == 0)
            #expect(try await finish(finder, at: 1000).isEmpty)
            #expect(detector.asked.count == 3)
        }
    }

    @Test func youRepliedFollowsTheLatestQuestion() async throws {
        let detector = FakeDetector { question in
            guard let new = question.messages.last(where: \.is_new) else { return [] }
            return [AskAnswer(message: new.id, title: "Deck", followUp: question.open_todos.first?.id)]
        }
        try await with(detector) { store, slack, finder in
            func replied() async throws -> Bool? {
                try await store.load(now: now).todos.first?.message?.hasReplied
            }
            _ = try await finder.receive(say(slack, "send the deck", at: 0), now: now)
            _ = try await finish(finder, at: 91)
            let first = say(slack, "will do", at: 200, by: "U1")
            _ = try await finder.receive(first, now: after(200))
            #expect(try await replied() == true)
            _ = try await finder.receive(say(slack, "any update?", at: 400), now: after(400))
            _ = try await finish(finder, at: 500)
            #expect(try await replied() == false)
            _ = try await finder.receive(first, now: after(600))
            #expect(try await replied() == false)
            _ = try await finder.receive(say(slack, "hello?", at: 700), now: after(700))
            _ = try await finder.receive(say(slack, "sent", at: 730, by: "U1"), now: after(730))
            _ = try await finish(finder, at: 800)
            #expect(try await replied() == true)
        }
    }

    @Test func aThreadedReplyToADirectMessageCounts() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            _ = try await finder.receive(say(slack, "please review", at: 0), now: now)
            _ = try await finder.receive(say(slack, "please sign", at: 1), now: now)
            say(slack, "done, looks good", at: 30, by: "U1", thread: 0)
            #expect(try await finish(finder, at: 100).map(\.isUrgent) == [false, true])
            #expect(detector.texts.contains("done, looks good"))
        }
    }

    @Test func aReplyWhileClaudeAnswersIsNoticed() async throws {
        try await with { store, slack, finder in
            _ = try await finder.receive(say(slack, "please hurry", at: 0), now: now)
            _ = try await finder.receive(say(slack, "please slow", at: 1, in: "D2"), now: now)
            _ = try await finder.receive(
                SlackPost(channel: "D1", ts: ts(50), channelType: "im", user: "U1", text: "done"), now: now)
            #expect(try await finish(finder, at: 100).map(\.isUrgent) == [false, true])
        }
    }

    @Test func aFollowUpOfAClosedTodoBecomesItsOwn() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            _ = try await finder.receive(say(slack, "please send the deck", at: 0), now: now)
            let id = try #require(try await finish(finder, at: 91).first?.todo)
            let known = try await store.openAsks("D1")
            try await store.complete(id, now: after(100))
            _ = try await finder.receive(say(slack, "also the numbers", at: 200), now: after(200))
            try await store.settle("D1", [
                Verdict(
                    ts: ts(200), details: AskDetails(
                        author: "Dana", place: nil, snippet: "also", permalink: "", hasReplied: false),
                    title: "Send the numbers", confidence: .high, followUp: known.first)
            ], now: after(300))
            #expect(try await store.acceptNew(now: after(300)).map(\.title) == ["Send the numbers"])
        }
    }

    @Test func oldRequestsStayUsable() async throws {
        let detector = FakeDetector()
        try await with(detector) { store, slack, finder in
            _ = try await finder.receive(say(slack, "please one", at: 0), now: now)
            let id = try #require(try await finish(finder, at: 91).first?.todo)
            _ = try await finder.receive(say(slack, "please later", at: 100, in: "D2"), now: after(100))
            try await store.settle(now: after(31 * 86400))
            #expect(try await store.foundRequests().waiting == 1)
            #expect(try await store.load(now: now).todos.first?.message?.isIgnored == false)
            try await store.mute(id)
            #expect(try await store.load(now: now).todos.first?.message?.isIgnored == true)
            _ = try await finder.receive(say(slack, "please two", at: 200), now: after(200))
            #expect(try await store.foundRequests().waiting == 1)
        }
    }

    @Test func requestsAreNeverHiddenBySkippedMessages() async throws {
        try await with { store, slack, finder in
            try await store.run(
                """
                insert into slack_checks (channel, ts, conversation, kind, state, is_trial, found_at, asked_at,
                  snippet, title)
                select 'D1', n::text, '', 'dm', case when n = 1 then 'ask' else 'skip' end, true, now(), n,
                  'text', 'text'
                from generate_series(1, 400) n
                """)
            let items = try await store.foundRequests().items
            #expect(items.count == 301)
            #expect(items.first?.state == .ask)
        }
    }

    @Test func theNextCheckAgreesWithWhatIsReady() async throws {
        let detector = FakeDetector { _ in throw DetectorError.unreadable }
        try await with(detector) { store, slack, finder in
            _ = try await finder.receive(say(slack, "please a", at: 0), now: now)
            _ = try? await finder.checkNext(now: after(100))
            _ = try await finder.receive(say(slack, "please b", at: 150), now: after(150))
            for second in stride(from: 100.0, to: 800, by: 7) {
                let next = try await store.nextCheck(now: after(second))
                let isDue = try #require(next) <= after(second)
                let isReady = try await !store.waitingChecks(now: after(second)).isEmpty
                #expect(isDue == isReady)
            }
        }
    }

    @Test func longConversationsAreSplit() {
        func check(_ seconds: Double) -> WaitingCheck {
            WaitingCheck(channel: "D1", ts: ts(seconds), conversation: "", kind: .dm, is_trial: true)
        }
        #expect(AskFinder.firstBurst(of: []).isEmpty)
        #expect(AskFinder.firstBurst(of: [check(0), check(60), check(20000)]).count == 2)
        #expect(AskFinder.firstBurst(of: (0..<30).map { check(Double($0)) }).count == AskFinder.burstSize)
    }

    @Test func claudesAnswersAreRead() async throws {
        func ask(_ output: String) async throws -> [AskAnswer] {
            try await ClaudeDetector { arguments, input in
                #expect(!arguments.joined().contains("private words"))
                #expect(String(decoding: input, as: UTF8.self).contains("private words"))
                return Data(output.utf8)
            }.requests(in: AskQuestion(
                now: "", user_name: "", conversation: "", open_todos: [],
                messages: [.init(id: "m1", sender: "", is_me: false, is_new: true, time: "", text: "private words")]))
        }
        let good = try await ask(
            #"{"is_error":false,"structured_output":{"items":[{"message_id":"m1","title":"A","due_date":null,"confidence":"low","follow_up_of":null}]}}"#)
        #expect(good == [AskAnswer(message: "m1", title: "A", confidence: .low)])
        for (output, error) in [
            (#"{"is_error":true,"result":"Not logged in · Please run /login"}"#, DetectorError.loggedOut),
            (#"{"is_error":true,"result":"You've hit your limit · resets 5pm"}"#, .usageLimit),
            (#"{"is_error":true,"result":"API Error: 529 Overloaded"}"#, .unreachable),
            (#"{"is_error":false,"result":"hello"}"#, .unreadable), ("", .unreadable),
        ] {
            await #expect(throws: error) { _ = try await ask(output) }
        }
    }

    @Test func theProcessIsFedStoppedAndIsolated() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "todobar-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = Data(repeating: 65, count: 2_000_000)
        let echoed = try await ClaudeProcess.run(
            [], input: input, folder: folder, executable: URL(filePath: "/bin/cat"))
        #expect(echoed == input)
        let environment = try await ClaudeProcess.run(
            [], input: Data(), folder: folder, executable: URL(filePath: "/usr/bin/env"))
        let names = Set(String(decoding: environment, as: UTF8.self).split(separator: "\n")
            .compactMap { $0.split(separator: "=").first.map(String.init) })
        #expect(names.isSubset(of: ["HOME", "USER", "LOGNAME", "LANG", "TMPDIR", "PATH", "__CF_USER_TEXT_ENCODING"]))
        let start = ContinuousClock.now
        await #expect(throws: DetectorError.unreachable) {
            _ = try await ClaudeProcess.run(
                ["30"], input: Data(), folder: folder, executable: URL(filePath: "/bin/sleep"), time: 0.3)
        }
        let running = Task {
            try await ClaudeProcess.run(
                ["30"], input: Data(), folder: folder, executable: URL(filePath: "/bin/sleep"))
        }
        try await Task.sleep(for: .milliseconds(200))
        running.cancel()
        _ = await running.result
        #expect(start.duration(to: .now) < .seconds(10))
        let script = folder.appending(path: "tool")
        func use(_ text: String) async throws -> Data {
            try Data("#!/bin/bash\n\(text)\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            return try await ClaudeProcess.run([], input: Data(), folder: folder, executable: script)
        }
        await #expect(throws: DetectorError.broken) { _ = try await use("echo unknown option; exit 1") }
        let refusal = try await use("echo '{}'; exit 1")
        #expect(String(decoding: refusal, as: UTF8.self) == "{}\n")
        let leftover = ContinuousClock.now
        let answer = try await use("/bin/sleep 8 & echo ok")
        #expect(String(decoding: answer, as: UTF8.self) == "ok\n")
        #expect(leftover.duration(to: .now) < .seconds(6))
        await #expect(throws: DetectorError.notInstalled) {
            _ = try await ClaudeProcess.run([], input: Data(), folder: folder, executable: nil)
        }
    }
}
