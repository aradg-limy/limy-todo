import Foundation

public struct NewAsk: Sendable, Equatable {
    public let todo: UUID
    public let title: String
    public let author: String?
    public let isUrgent: Bool

    public init(todo: UUID, title: String, author: String?, isUrgent: Bool) {
        self.todo = todo
        self.title = title
        self.author = author
        self.isUrgent = isUrgent
    }
}

public struct AskFinder: Sendable {
    static let trialDays = 3.0
    static let burstGap = 3 * 3600.0
    static let burstSize = 12
    private static let goneErrors: Set<String> = [
        "message_not_found", "channel_not_found", "thread_not_found", "not_in_channel", "is_archived",
    ]

    let client: SlackClient
    let store: TodoStore
    let me: String
    let detector: any RequestDetector

    public init(client: SlackClient, store: TodoStore, me: String, detector: any RequestDetector) {
        self.client = client
        self.store = store
        self.me = me
        self.detector = detector
    }

    public func receive(_ post: SlackPost, now: Date = .now) async throws -> Bool {
        if post.user == me {
            guard SlackGate.isWrittenByAPerson(user: post.user, bot: post.bot_id, subtype: post.subtype)
            else { return false }
            try await note([post])
            return true
        }
        var isMine = false
        if !post.isDirect, let thread = post.thread {
            isMine = try await store.isMyThread(post.channel, thread)
        }
        guard let kind = SlackGate.kind(of: post, for: me, isMyThread: isMine) else { return false }
        try await store.queue([AskCandidate(post, kind)], isTrial: false, now: now)
        return true
    }

    public func search(from start: Double, isTrial: Bool, now: Date = .now) async throws {
        let week = min(start, now.timeIntervalSince1970 - 7 * 86400)
        try await note(try await client.search("from:me", since: week))
        let posts = try await client.search("is:dm", since: start)
            + client.search("<@\(me)>", since: start)
        try await note(posts.filter { $0.user == me })
        try await queue(posts, isMine: false, isTrial: isTrial, now: now)
    }

    public func readThreads(
        from start: Double, notBefore floor: Double, pass: Double, isTrial: Bool,
        skipsBroken: Bool = false, now: Date = .now
    ) async throws -> Bool {
        var (isComplete, inARow) = (true, 0)
        for thread in try await store.unreadThreads(before: pass) {
            try Task.checkCancellation()
            let since = thread.read_to.map { max(floor, $0 - 60) } ?? start
            do {
                let posts = try await client.replies(thread.channel, thread.conversation, since: since)
                    .filter { $0.time >= since }
                    .map { $0.post(in: thread.channel, thread: thread.conversation) }
                try await note(posts.filter { $0.user == me })
                try await queue(posts, isMine: true, isTrial: isTrial, now: now)
                try await store.markThread(thread, triedAt: pass, readTo: pass)
                inARow = 0
            } catch let error as SlackError where error.isAboutOneRequest {
                guard !skipsBroken, error.isTemporary || error == .unexpectedAnswer else {
                    try await store.markThread(thread, triedAt: pass, readTo: since)
                    continue
                }
                isComplete = false
                inARow += 1
                if inARow == 3 { return false }
            }
        }
        return isComplete
    }

    private func queue(_ posts: [SlackPost], isMine: Bool, isTrial: Bool, now: Date) async throws {
        let people = SlackPeople(client: client, store: store)
        var candidates: [AskCandidate] = []
        for post in posts {
            var isMyThread = isMine
            if !isMine, !post.isDirect, let thread = post.thread {
                isMyThread = try await store.isMyThread(post.channel, thread)
            }
            guard let kind = SlackGate.kind(of: post, for: me, isMyThread: isMyThread),
                let user = post.user, try await !people.isBot(user)
            else { continue }
            candidates.append(AskCandidate(post, kind))
        }
        try await store.queue(candidates, isTrial: isTrial, now: now)
    }

    public enum Progress: Sendable { case idle, dropped, answered }

    public func checkNext(now: Date = .now) async throws -> Progress {
        let burst = Self.firstBurst(of: try await store.waitingChecks(now: now))
        guard let first = burst.first, let last = burst.last else { return .idle }
        let keys = burst.map(\.key)
        let attempts = burst.map(\.attempts).max() ?? 0
        do {
            let messages = try await context(first, last, wanted: Set(burst.map(\.ts)))
            return try await check(burst, messages, now, attempts)
        } catch SlackError.failed(let problem) where Self.goneErrors.contains(problem) {
            try await store.drop(keys)
            return .dropped
        } catch let error as SlackError where error.isAboutOneRequest {
            guard !error.isTemporary, !error.isTokenRefusal, error != .unexpectedAnswer else {
                try await store.postpone(keys, until: now.addingTimeInterval(300))
                throw error
            }
            try await store.retry(keys, after: "slack", at: now.addingTimeInterval(300), allowed: 5)
            return .dropped
        }
    }

    static func firstBurst(of waiting: [WaitingCheck]) -> [WaitingCheck] {
        var burst: [WaitingCheck] = []
        for check in waiting {
            if let last = burst.last, check.time - last.time > burstGap || burst.count == burstSize { break }
            burst.append(check)
        }
        return burst
    }

    private func check(
        _ burst: [WaitingCheck], _ messages: [SlackMessage], _ now: Date, _ attempts: Int
    ) async throws -> Progress {
        let first = burst[0]
        let wanted = Set(burst.map(\.ts))
        let new = messages.filter { wanted.contains($0.ts) && $0.isFromAPerson && $0.user != me }
        var links: [String: String] = [:]
        for message in new {
            do {
                links[message.ts] = try await client.permalink(
                    SlackMessageKey(channel: first.channel, ts: message.ts))
            } catch SlackError.failed(let problem) where Self.goneErrors.contains(problem) {
                continue
            }
        }
        let gone = wanted.subtracting(links.keys)
        try await store.drop(gone.map { SlackMessageKey(channel: first.channel, ts: $0) })
        guard !links.isEmpty else { return .dropped }

        let people = SlackPeople(client: client, store: store)
        var names: [String: String] = [:]
        for message in messages {
            for person in SlackText.people(in: message.text ?? "").union(message.user.map { [$0] } ?? []) {
                names[person] = try await people.name(of: person)
            }
        }
        let place = try await people.place(first.channel)
        var details: [String: AskDetails] = [:]
        for message in new {
            guard let link = links[message.ts] else { continue }
            details[message.ts] = AskDetails(
                author: message.user.flatMap { names[$0] }, place: place,
                snippet: SlackText.title(of: message, names: names),
                permalink: link,
                hasReplied: messages.contains {
                    $0.user == me && $0.time > message.time
                        && (!first.conversation.isEmpty || $0.isRoot || $0.thread_ts == message.ts)
                })
        }

        let known = try await store.openAsks(first.channel)
        let question = AskQuestion(
            now: Self.stamp(now), user_name: try await people.name(of: me),
            conversation: first.kind.isDirect || first.conversation.isEmpty ? place : "thread in \(place)",
            open_todos: known.enumerated().map { .init(id: "T\($0 + 1)", title: Redactor.clean($1.title)) },
            messages: messages.enumerated().map { index, message in
                .init(
                    id: "m\(index + 1)", sender: message.user.flatMap { names[$0] } ?? "someone",
                    is_me: message.user == me, is_new: details[message.ts] != nil,
                    time: Self.stamp(Date(timeIntervalSince1970: message.time)),
                    text: Redactor.clean(message.words(names)))
            })
        let keys = details.keys.map { SlackMessageKey(channel: first.channel, ts: $0) }
        let answers = try await ask(question, keys, details, now, attempts)

        let ids = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ("m\($0 + 1)", $1.ts) })
        var found: [String: AskAnswer] = [:]
        for answer in answers {
            guard let ts = ids[answer.message_id], details[ts] != nil, found[ts] == nil else { continue }
            found[ts] = answer
        }
        let verdicts: [Verdict] = new.compactMap { message in
            guard let seen = details[message.ts] else { return nil }
            var verdict = Verdict(ts: message.ts, details: seen)
            if let answer = found[message.ts], let title = Self.title(answer.title) {
                verdict.title = title
                verdict.due = Self.due(answer.due_date, now: now)
                verdict.confidence = answer.confidence
                verdict.followUp = known.indices.first { "T\($0 + 1)" == answer.follow_up_of }.map { known[$0] }
            }
            return verdict
        }
        do {
            try await store.settle(first.channel, verdicts, now: now)
        } catch {
            try await store.retry(
                keys, after: "saving", at: now.addingTimeInterval(300), allowed: 5, details: details)
            throw error
        }
        return .answered
    }

    private func ask(
        _ question: AskQuestion, _ keys: [SlackMessageKey], _ details: [String: AskDetails],
        _ now: Date, _ attempts: Int
    ) async throws -> [AskAnswer] {
        guard try await store.countCall(now: now) else { throw DetectorError.dailyLimit }
        do {
            return try await detector.requests(in: question)
        } catch let error as DetectorError {
            switch error {
            case .notInstalled, .loggedOut, .usageLimit, .dailyLimit:
                try await store.uncountCall()
            case .unreadable:
                try await store.retry(
                    keys, after: "unreadable", at: now.addingTimeInterval(60), allowed: 3, details: details)
            case .unreachable, .broken:
                let wait = min(60 * pow(2, Double(attempts)), 3600)
                try await store.retry(
                    keys, after: "unreachable", at: now.addingTimeInterval(wait), allowed: 30, details: details)
            }
            throw error
        }
    }

    private func context(
        _ first: WaitingCheck, _ last: WaitingCheck, wanted: Set<String>
    ) async throws -> [SlackMessage] {
        var all: [String: SlackMessage] = [:]
        let thread = first.conversation
        if thread.isEmpty {
            let recent = try await client.history(first.channel, before: first.ts, limit: 10)
            let range = try await client.history(first.channel, from: first.ts, to: last.time + 86400)
            for message in recent + range { all[message.ts] = message }
            for message in range where wanted.contains(message.ts) && message.reply_count ?? 0 > 0 {
                do {
                    for reply in try await client.replies(first.channel, message.ts, since: message.time) {
                        all[reply.ts] = all[reply.ts] ?? reply
                    }
                } catch SlackError.failed(let problem) where Self.goneErrors.contains(problem) {
                    continue
                }
            }
        } else {
            for message in try await client.replies(first.channel, thread, since: first.time - 7 * 86400) {
                all[message.ts] = message
            }
        }
        let sorted = all.values.sorted { $0.time < $1.time }
        let before = sorted.filter { $0.time < first.time }
        let root = before.first { $0.ts == thread }
        let recent = before.filter { $0.ts != thread }.suffix(8)
        let during = sorted.filter { $0.time >= first.time && $0.time <= last.time }
        let extra = Set(during.filter { !wanted.contains($0.ts) }.suffix(20).map(\.ts))
        let after = sorted.filter { $0.time > last.time }.prefix(12)
        return (root.map { [$0] } ?? []) + recent
            + during.filter { wanted.contains($0.ts) || extra.contains($0.ts) } + after
    }

    private func note(_ posts: [SlackPost]) async throws {
        try await store.noteOwn(posts.map { post in
            OwnPost(
                channel: post.channel, conversation: post.conversation, ts: post.ts,
                is_direct: post.isDirect, at: Double(post.ts) ?? 0)
        })
    }

    static func title(_ text: String) -> String? {
        let words = text.filter { !$0.unicodeScalars.contains("\0") }
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > 120 ? words.prefix(119) + "…" : words
    }

    static func due(_ text: String?, now: Date) -> String? {
        guard let text, let date = SlackText.day(text),
            date > now.addingTimeInterval(-60 * 86400), date < now.addingTimeInterval(730 * 86400)
        else { return nil }
        return text
    }

    static func stamp(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm, EEEE"
        return format.string(from: date)
    }
}

struct SlackPeople: Sendable {
    let client: SlackClient
    let store: TodoStore

    func name(of person: String) async throws -> String { try await lookup(person).name }
    func isBot(_ person: String) async throws -> Bool { try await lookup(person).isBot }

    func place(_ channel: String) async throws -> String {
        if let known = try await store.slackName(channel) { return known.name }
        do {
            let name = try await client.placeName(channel)
            try await store.setSlackName(channel, name)
            return name
        } catch SlackError.failed {
            return "a channel"
        }
    }

    private func lookup(_ id: String) async throws -> SlackName {
        if let known = try await store.slackName(id) { return known }
        do {
            let found = try await client.person(id)
            try await store.setSlackName(id, found.name, isBot: found.isBot)
            return found
        } catch SlackError.failed {
            return SlackName(name: "someone", isBot: false)
        }
    }
}
