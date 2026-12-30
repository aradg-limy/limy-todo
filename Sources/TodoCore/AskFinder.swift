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
    static let longestGap = 7 * 86400.0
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

    public func catchUp(from start: Double, isTrial: Bool, now: Date = .now) async throws {
        let week = start - 7 * 86400
        let own = try await client.search("from:me", since: isTrial ? week : start)
        try await note(own)
        let direct = try await client.search("is:dm", since: start)
        let mentions = try await client.search("<@\(me)>", since: start)
        var posts = direct + mentions
        for thread in try await store.myThreads(since: week) {
            try Task.checkCancellation()
            do {
                posts += try await client.replies(thread.channel, thread.conversation, since: start)
                    .filter { Double($0.ts) ?? 0 >= start }
                    .map { $0.post(in: thread.channel, thread: thread.conversation) }
            } catch SlackError.failed(let problem) where Self.goneErrors.contains(problem) {
                continue
            }
        }
        try await note(posts.filter { $0.user == me })
        let people = SlackPeople(client: client, store: store)
        var candidates: [AskCandidate] = []
        for post in posts {
            guard let kind = SlackGate.kind(of: post, for: me, isMyThread: true), let user = post.user,
                try await !people.isBot(user)
            else { continue }
            candidates.append(AskCandidate(post, kind))
        }
        try await store.queue(candidates, isTrial: isTrial, now: now)
    }

    public func checkNext(now: Date = .now) async throws -> [NewAsk]? {
        let burst = Self.firstBurst(of: try await store.waitingChecks(now: now))
        guard let first = burst.first, let last = burst.last else { return nil }
        do {
            return try await check(burst, first, last, now)
        } catch SlackError.failed(let problem) where Self.goneErrors.contains(problem) {
            try await store.drop(burst.map(\.key))
            return []
        } catch DetectorError.unreadable {
            try await store.retry(burst.map(\.key), at: now.addingTimeInterval(60), allowed: 3)
            return []
        } catch DetectorError.unreachable {
            try await store.retry(burst.map(\.key), at: now.addingTimeInterval(600), allowed: 20)
            throw DetectorError.unreachable
        } catch SlackError.failed {
            try await store.retry(burst.map(\.key), at: now.addingTimeInterval(300), allowed: 5)
            return []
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
        _ burst: [WaitingCheck], _ first: WaitingCheck, _ last: WaitingCheck, _ now: Date
    ) async throws -> [NewAsk] {
        let wanted = Set(burst.map(\.ts))
        let messages = try await context(first, last, wanted: wanted)
        let new = messages.filter { wanted.contains($0.ts) && $0.isFromAPerson && $0.user != me }
        let gone = wanted.subtracting(new.map(\.ts))
        try await store.drop(gone.map { SlackMessageKey(channel: first.channel, ts: $0) })
        guard !new.isEmpty else { return [] }

        let people = SlackPeople(client: client, store: store)
        var names: [String: String] = [:]
        for message in messages {
            for person in SlackText.people(in: message.text ?? "").union(message.user.map { [$0] } ?? []) {
                names[person] = try await people.name(of: person)
            }
        }
        let place = try await people.place(first.channel)
        var seen: [String: AskDetails] = [:]
        for message in new {
            seen[message.ts] = AskDetails(
                author: message.user.flatMap { names[$0] }, place: place,
                snippet: SlackText.title(of: message, names: names),
                permalink: try await client.permalink(SlackMessageKey(channel: first.channel, ts: message.ts)),
                hasReplied: messages.contains { $0.user == me && $0.time > message.time })
        }
        try await store.describe(first.channel, seen)

        let known = try await store.openAsks(first.channel)
        let ids = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ("m\($0 + 1)", $1.ts) })
        let question = AskQuestion(
            now: Self.stamp(now), user_name: try await people.name(of: me),
            conversation: first.kind.isDirect || first.conversation.isEmpty ? place : "thread in \(place)",
            open_todos: known.enumerated().map { .init(id: "T\($0 + 1)", title: $1.title) },
            messages: messages.enumerated().map { index, message in
                .init(
                    id: "m\(index + 1)", sender: message.user.flatMap { names[$0] } ?? "someone",
                    is_me: message.user == me, is_new: seen[message.ts] != nil,
                    time: Self.stamp(Date(timeIntervalSince1970: message.time)),
                    text: Redactor.clean(message.words(names)))
            })
        guard try await store.countCall(now: now) else { throw DetectorError.dailyLimit }
        let answers = try await detector.requests(in: question)

        var found: [String: AskAnswer] = [:]
        for answer in answers {
            guard let ts = ids[answer.message_id], seen[ts] != nil, found[ts] == nil else { continue }
            found[ts] = answer
        }
        var added: [NewAsk] = []
        for message in new {
            let key = SlackMessageKey(channel: first.channel, ts: message.ts)
            guard let answer = found[message.ts], let title = Self.title(answer.title) else {
                try await store.settle(key, as: "skip", title: nil, due: nil, confidence: nil, now: now)
                continue
            }
            let due = Self.due(answer.due_date, now: now)
            if let index = known.indices.first(where: { "T\($0 + 1)" == answer.follow_up_of }) {
                try await store.settle(
                    key, as: "followup", title: title, due: due, confidence: answer.confidence, now: now)
                try await store.chase(known[index], due: due)
                continue
            }
            try await store.settle(key, as: "ask", title: title, due: due, confidence: answer.confidence, now: now)
            guard !first.is_trial, let todo = try await store.accept(key, now: now) else { continue }
            added.append(NewAsk(
                todo: todo, title: title, author: seen[message.ts]?.author,
                isUrgent: answer.confidence == .high && seen[message.ts]?.hasReplied == false))
        }
        return added
    }

    private func context(
        _ first: WaitingCheck, _ last: WaitingCheck, wanted: Set<String>
    ) async throws -> [SlackMessage] {
        var all: [String: SlackMessage] = [:]
        let thread = first.conversation
        if thread.isEmpty {
            for message in try await client.history(first.channel, until: last.ts, limit: 40)
                + client.history(first.channel, after: last.ts, until: last.time + 86400, limit: 40) {
                all[message.ts] = message
            }
        } else {
            for message in try await client.replies(first.channel, thread, since: first.time - 7 * 86400) {
                all[message.ts] = message
            }
        }
        let sorted = all.values.sorted { $0.time < $1.time }
        let before = sorted.filter { $0.time < first.time }
        let root = before.first { $0.ts == thread }
        let recent = before.suffix(8).filter { $0.ts != thread }
        let during = sorted.filter { $0.time >= first.time && $0.time <= last.time }
        let extra = during.filter { !wanted.contains($0.ts) }.suffix(20).map(\.ts)
        let after = sorted.filter { $0.time > last.time }.prefix(8)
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
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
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
