import Foundation

public struct SlackSync: Sendable {
    static let settleTime: TimeInterval = 120
    private static let allowedAttempts = 3
    private static let goneErrors: Set<String> = [
        "message_not_found", "channel_not_found", "thread_not_found", "no_reaction", "not_in_channel",
        "bad_timestamp", "file_not_found", "is_archived",
    ]
    private static let unavailableErrors: Set<String> = [
        "feature_not_enabled", "missing_scope", "unknown_method", "not_allowed_token_type",
    ]

    private static let missingErrors: Set<String> = ["todo_not_found", "invalid_todo_id"]
    private static let unsentErrors: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
    ]

    let client: SlackClient
    let store: TodoStore
    let me: String

    public init(client: SlackClient, store: TodoStore, me: String) {
        self.client = client
        self.store = store
        self.me = me
    }

    public func addMarkedMessages(now: Date = .now) async throws {
        for mark in try await store.unresolvedMarks() {
            try Task.checkCancellation()
            do {
                let details = try await details(mark.key, title: nil, permalink: nil)
                try await store.saveMarked(mark, details, now: now)
            } catch SlackError.failed(let problem) where Self.goneErrors.contains(problem) {
                try await store.dropMark(mark)
            } catch SlackError.failed {
                continue
            }
        }
    }

    public func scanMarks(_ emoji: String, now: Date = .now) async throws {
        let start = now.timeIntervalSince1970
        let emojis = try await store.emojisInUse().union([emoji])
        let found = try await client.marks(emojis, by: me)
        try await store.applyMarks(found.filter { $0.emoji == emoji }, emoji: emoji, at: start)
        for mark in try await store.unseenMarks(emoji, found: found, before: start) {
            try Task.checkCancellation()
            do {
                let message = try await client.message(mark.key)
                guard !message.isMarked(mark.emoji, by: me) else { continue }
                try await store.record(SlackReaction(
                    channel: mark.channel, ts: mark.ts, emoji: mark.emoji, person: me, isAdded: false,
                    at: start))
            } catch SlackError.failed(let problem) where Self.goneErrors.contains(problem) {
                continue
            }
        }
        try await addMarkedMessages(now: now)
    }

    public func syncTodos(now: Date = .now) async throws -> Bool {
        do {
            let pending = try await client.todos(status: "pending")
            let snoozed = try await client.todos(status: "snoozed")
            let known = try await store.knownSlackTodos()
            var rows: [SlackTodoRow] = []
            var limit: SlackError?
            for todo in pending.todos {
                try Task.checkCancellation()
                var details = SlackDetails(
                    title: SlackText.title(todo.title ?? "") ?? "Slack to-do", author: nil, place: nil,
                    permalink: todo.permalink)
                var isNew = !known.contains(todo.id) && limit == nil
                if isNew {
                    do {
                        details = try await self.details(todo)
                    } catch SlackError.rateLimited(let seconds) {
                        limit = .rateLimited(seconds: seconds)
                        isNew = false
                    }
                }
                rows.append(SlackTodoRow(todo, details, isNew: isNew))
            }
            try await store.applySlackTodos(
                rows, snoozed: snoozed.todos.map(\.id),
                isCertain: pending.pages == 1 && snoozed.pages == 1, now: now)
            if let limit { throw limit }
            return true
        } catch SlackError.failed(let problem) where Self.unavailableErrors.contains(problem) {
            return false
        }
    }

    public func sendChanges(
        now: Date = .now, report: @Sendable (Refusal) async -> Void = { _ in }
    ) async throws {
        for change in try await store.dueSlackChanges(now: now) {
            try Task.checkCancellation()
            guard try await store.markSlackSending(change) else { continue }
            do {
                try await client.setTodo(change.ref, isDone: change.goal == .done)
                try await store.finishSlack(change, now: now)
            } catch SlackError.failed(let problem)
                where change.goal == .done && Self.missingErrors.contains(problem) {
                try await store.finishSlack(change, now: now)
            } catch let error as SlackError where error.isTemporary {
                try await store.postponeSlack(
                    change, until: now.addingTimeInterval(60), attempts: change.attempts)
            } catch SlackError.failed(let problem) {
                let isMissing = Self.missingErrors.contains(problem)
                let isFinal = isMissing || Self.unavailableErrors.contains(problem)
                    || problem.hasSuffix("not_editable")
                guard isFinal || change.attempts + 1 >= Self.allowedAttempts else {
                    try await store.postponeSlack(
                        change, until: now.addingTimeInterval(30), attempts: change.attempts + 1)
                    continue
                }
                let reason = isMissing ? "This to-do no longer exists in Slack."
                    : isFinal ? "Slack doesn't allow changing this to-do from here."
                    : "Slack didn't accept the change."
                if try await store.refuseSlack(change, reason: reason, now: now) {
                    let action = change.goal == .done ? "wasn't marked done" : "wasn't reopened"
                    await report(Refusal(title: "\"\(change.title.prefix(40))\" \(action) in Slack", reason: reason))
                }
            } catch SlackError.unexpectedAnswer {
                try await store.postponeSlack(
                    change, until: now.addingTimeInterval(60), attempts: change.attempts)
            } catch let error as URLError where Self.unsentErrors.contains(error.code) {
                try await store.forgetSlackSending(change)
                throw error
            } catch SlackError.rateLimited(let seconds) {
                try await store.forgetSlackSending(change)
                try await store.postponeSlack(
                    change, until: now.addingTimeInterval(seconds), attempts: change.attempts)
                throw SlackError.rateLimited(seconds: seconds)
            }
        }
    }

    private func details(_ todo: SlackTodo) async throws -> SlackDetails {
        let title = try await readable(todo.title ?? "")
        guard let key = todo.message else {
            return SlackDetails(
                title: title ?? "Slack to-do", author: nil, place: nil, permalink: todo.permalink)
        }
        do {
            return try await details(key, title: title, permalink: todo.permalink)
        } catch SlackError.failed {
            return SlackDetails(
                title: title ?? "Slack to-do", author: nil, place: nil, permalink: todo.permalink)
        }
    }

    private func details(
        _ key: SlackMessageKey, title: String?, permalink: String?
    ) async throws -> SlackDetails {
        let message = try await client.message(key)
        let names = try await names(in: message)
        var link = permalink
        if link == nil { link = try await client.permalink(key) }
        var author = message.username ?? message.bot_profile?.name
        if let person = message.user { author = person == me ? "You" : try await name(of: person) }
        return SlackDetails(
            title: title ?? SlackText.title(of: message, names: names), author: author,
            place: try await place(key.channel), permalink: link)
    }

    private func readable(_ text: String) async throws -> String? {
        var names: [String: String] = [:]
        for person in SlackText.people(in: text) { names[person] = try await name(of: person) }
        return SlackText.title(text, names: names)
    }

    private func names(in message: SlackMessage) async throws -> [String: String] {
        let texts = [message.text] + (message.attachments ?? []).map(\.text)
        var names: [String: String] = [:]
        for person in SlackText.people(in: texts.compactMap { $0 }.joined(separator: " ")) {
            names[person] = try await name(of: person)
        }
        return names
    }

    private func name(of person: String) async throws -> String {
        try await cached(person, otherwise: "someone") { try await client.personName(person) }
    }

    private func place(_ channel: String) async throws -> String {
        try await cached(channel, otherwise: "a channel") { try await client.placeName(channel) }
    }

    private func cached(
        _ id: String, otherwise: String, _ load: () async throws -> String
    ) async throws -> String {
        if let known = try await store.slackName(id) { return known }
        do {
            let name = try await load()
            try await store.setSlackName(id, name)
            return name
        } catch SlackError.failed {
            return otherwise
        }
    }
}

struct SlackDetails: Sendable, Equatable {
    let title: String
    let author: String?
    let place: String?
    let permalink: String?
}

struct SlackTodoRow: Sendable, Encodable {
    let ref, title: String
    let channel, ts, permalink, author, place: String?
    let created: Double?
    let is_new: Bool

    init(_ todo: SlackTodo, _ details: SlackDetails, isNew: Bool) {
        ref = todo.id
        title = details.title
        channel = todo.message?.channel
        ts = todo.message?.ts
        permalink = details.permalink
        author = details.author
        place = details.place
        created = todo.date_created
        is_new = isNew
    }
}
