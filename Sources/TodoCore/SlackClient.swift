import Foundation

public struct SlackTokens: Sendable, Equatable, Codable {
    public let user: String
    public let app: String

    public init(user: String, app: String) {
        self.user = user
        self.app = app
    }
}

public enum SlackError: Error, Equatable {
    case unauthorized
    case rateLimited(seconds: Double)
    case failed(String)
    case unexpectedAnswer

    public var isTokenRefusal: Bool {
        switch self {
        case .unauthorized: true
        case .failed(let problem): Self.refusals.contains(problem)
        case .rateLimited, .unexpectedAnswer: false
        }
    }

    var isAboutOneRequest: Bool {
        switch self {
        case .failed, .unexpectedAnswer: true
        case .unauthorized, .rateLimited: false
        }
    }

    var isTemporary: Bool {
        guard case .failed(let problem) = self else { return false }
        return Self.outages.contains(problem)
    }

    private static let refusals: Set<String> = [
        "not_allowed_token_type", "missing_scope", "no_permission", "access_denied",
        "team_access_not_granted",
    ]
    private static let outages: Set<String> = [
        "internal_error", "fatal_error", "service_unavailable", "request_timeout",
    ]
}

public struct SlackIdentity: Sendable, Equatable, Decodable {
    public let user_id: String
    public let team_id: String
    public let team: String?
}

struct SlackMessageKey: Sendable, Hashable, Codable {
    let channel: String
    let ts: String
}

struct SlackMarkKey: Sendable, Hashable, Codable {
    let channel: String
    let ts: String
    let emoji: String
}

struct SlackName: Sendable, Equatable {
    let name: String
    let isBot: Bool
}

struct SlackTodo: Sendable, Equatable, Decodable {
    let id: String
    let title: String?
    let status: String
    let channel_id: String?
    let message_ts: String?
    let permalink: String?
    let date_created: Double?

    var message: SlackMessageKey? {
        guard let channel_id, let message_ts else { return nil }
        return SlackMessageKey(channel: channel_id, ts: message_ts)
    }
}

struct SlackMessage: Sendable, Decodable {
    struct Reaction: Sendable, Decodable {
        let name: String
        let users: [String]?
    }
    struct File: Sendable, Decodable {
        let title: String?
        let name: String?
    }
    struct Attachment: Sendable, Decodable {
        let text: String?
        let fallback: String?
    }
    struct Bot: Sendable, Decodable {
        let name: String?
    }

    let ts: String
    let text: String?
    let user: String?
    let username: String?
    let bot_profile: Bot?
    let reactions: [Reaction]?
    let files: [File]?
    let attachments: [Attachment]?
    let thread_ts: String?
    let parent_user_id: String?
    let bot_id: String?
    let subtype: String?
    let reply_count: Int?

    var time: Double { Double(ts) ?? 0 }
    var isRoot: Bool { thread_ts == nil || thread_ts == ts || subtype == "thread_broadcast" }
    var isFromAPerson: Bool {
        SlackGate.isWrittenByAPerson(user: user, bot: bot_id, subtype: subtype)
    }

    func words(_ names: [String: String]) -> String {
        let files = (files ?? []).compactMap { $0.title ?? $0.name }.map { "[file: \($0)]" }
        let text = SlackText.plain(text ?? "", names: names)
        return String(([text] + files).filter { !$0.isEmpty }.joined(separator: " ").prefix(1500))
    }

    func post(in channel: String, thread: String) -> SlackPost {
        SlackPost(
            channel: channel, ts: ts, channelType: "channel", thread: thread_ts ?? thread,
            parentUser: parent_user_id, user: user, text: text, bot: bot_id, subtype: subtype)
    }

    func isMarked(_ emoji: String, by person: String) -> Bool {
        reactions?.contains { $0.name == emoji && $0.users?.contains(person) == true } == true
    }
}

public struct SlackClient: Sendable {
    public typealias Transport = LinearClient.Transport

    private let tokens: SlackTokens
    private let transport: Transport

    public init(tokens: SlackTokens, transport: @escaping Transport = LinearClient.network) {
        self.tokens = tokens
        self.transport = transport
    }

    public func identity() async throws -> SlackIdentity {
        try await call("auth.test")
    }

    public func socketAddress() async throws -> URL {
        struct Answer: Decodable { let url: String }
        let answer: Answer = try await call("apps.connections.open", token: tokens.app)
        guard let url = URL(string: answer.url), url.scheme == "wss", let host = url.host(),
            host == "slack.com" || host.hasSuffix(".slack.com")
        else { throw SlackError.unexpectedAnswer }
        return url
    }

    func todos(status: String) async throws -> (todos: [SlackTodo], pages: Int) {
        struct Answer: Decodable {
            let todos: [SlackTodo]
            let response_metadata: Paging?
        }
        var found: [SlackTodo] = []
        var pages = 0
        try await eachPage { cursor in
            let answer: Answer = try await call(
                "todos.list",
                ["status": status, "sort_by": "date_created", "limit": "50"].adding("cursor", cursor))
            found += answer.todos
            pages += 1
            return answer.response_metadata?.next_cursor
        }
        return (found, pages)
    }

    func setTodo(_ id: String, isDone: Bool) async throws {
        struct Answer: Decodable {}
        let _: Answer = try await call(
            "todos.update", ["todo_id": id, "status": isDone ? "completed" : "pending"])
    }

    func marks(_ emojis: Set<String>, by person: String) async throws -> Set<SlackMarkKey> {
        struct Item: Decodable {
            let type: String?
            let channel: String?
            let message: SlackMessage?
        }
        struct Answer: Decodable {
            let items: [Item]
            let response_metadata: Paging?
        }
        var found = Set<SlackMarkKey>()
        try await eachPage { cursor in
            let answer: Answer = try await call(
                "reactions.list",
                ["user": person, "full": "true", "limit": "200"].adding("cursor", cursor))
            for item in answer.items where item.type == "message" {
                guard let channel = item.channel, let message = item.message else { continue }
                for emoji in emojis where message.isMarked(emoji, by: person) {
                    found.insert(SlackMarkKey(channel: channel, ts: message.ts, emoji: emoji))
                }
            }
            return answer.response_metadata?.next_cursor
        }
        return found
    }

    func message(_ key: SlackMessageKey) async throws -> SlackMessage {
        struct Answer: Decodable { let message: SlackMessage }
        let answer: Answer = try await call(
            "reactions.get", ["channel": key.channel, "timestamp": key.ts, "full": "true"])
        return answer.message
    }

    func history(_ channel: String, before: String, limit: Int) async throws -> [SlackMessage] {
        struct Answer: Decodable { let messages: [SlackMessage] }
        let answer: Answer = try await call(
            "conversations.history",
            ["channel": channel, "latest": before, "limit": "\(limit)", "inclusive": "false"])
        return answer.messages
    }

    func history(_ channel: String, from: String, to: Double) async throws -> [SlackMessage] {
        struct Answer: Decodable {
            let messages: [SlackMessage]
            let response_metadata: Paging?
        }
        var found: [SlackMessage] = []
        try await eachPage { cursor in
            let answer: Answer = try await call(
                "conversations.history",
                [
                    "channel": channel, "oldest": from, "latest": String(format: "%.6f", to),
                    "limit": "200", "inclusive": "true",
                ].adding("cursor", cursor))
            found += answer.messages
            return answer.response_metadata?.next_cursor
        }
        return found
    }

    func replies(_ channel: String, _ thread: String, since: Double) async throws -> [SlackMessage] {
        struct Answer: Decodable {
            let messages: [SlackMessage]
            let response_metadata: Paging?
        }
        var found: [SlackMessage] = []
        try await eachPage { cursor in
            let answer: Answer = try await call(
                "conversations.replies",
                [
                    "channel": channel, "ts": thread, "limit": "200", "inclusive": "true",
                    "oldest": String(format: "%.6f", max(since, 0)),
                ].adding("cursor", cursor))
            found += answer.messages
            return answer.response_metadata?.next_cursor
        }
        return found
    }

    func search(_ words: String, since: Double) async throws -> [SlackPost] {
        struct Answer: Decodable {
            struct Found: Decodable {
                struct Match: Decodable {
                    struct Channel: Decodable {
                        let id: String
                        let is_mpim: Bool?
                    }
                    let type: String?
                    let channel: Channel
                    let ts: String
                    let user: String?
                    let text: String?
                    let permalink: String?
                }
                struct Pagination: Decodable { let page_count: Int }
                let matches: [Match]
                let pagination: Pagination?
            }
            let messages: Found
        }
        let day = Date(timeIntervalSince1970: since - 2 * 86400)
            .formatted(.iso8601.year().month().day())
        var found: [SlackPost] = []
        for page in 1...30 {
            let answer: Answer = try await call(
                "search.messages",
                [
                    "query": "\(words) after:\(day)", "count": "100", "page": "\(page)",
                    "sort": "timestamp", "sort_dir": "desc",
                ])
            for match in answer.messages.matches where Double(match.ts) ?? 0 >= since {
                let items = match.permalink.flatMap(URLComponents.init(string:))?.queryItems
                found.append(SlackPost(
                    channel: match.channel.id, ts: match.ts,
                    channelType: match.channel.is_mpim == true ? "mpim" : match.type == "im" ? "im" : "channel",
                    thread: items?.first { $0.name == "thread_ts" }?.value, user: match.user,
                    text: match.text))
            }
            let oldest = answer.messages.matches.last.flatMap { Double($0.ts) } ?? 0
            guard oldest >= since, page < answer.messages.pagination?.page_count ?? 0 else { break }
        }
        return found
    }

    func permalink(_ key: SlackMessageKey) async throws -> String {
        struct Answer: Decodable { let permalink: String }
        let answer: Answer = try await call(
            "chat.getPermalink", ["channel": key.channel, "message_ts": key.ts])
        return answer.permalink
    }

    func person(_ id: String) async throws -> SlackName {
        struct Answer: Decodable {
            struct User: Decodable {
                struct Profile: Decodable {
                    let display_name: String?
                    let real_name: String?
                }
                let name: String?
                let is_bot: Bool?
                let profile: Profile?
            }
            let user: User
        }
        let user = (try await call("users.info", ["user": id]) as Answer).user
        let name = [user.profile?.display_name, user.profile?.real_name, user.name]
            .compactMap { $0 }.first { !$0.isEmpty } ?? "someone"
        return SlackName(name: name, isBot: user.is_bot == true)
    }

    func placeName(_ id: String) async throws -> String {
        struct Answer: Decodable {
            struct Channel: Decodable {
                let name: String?
                let is_im: Bool?
                let is_mpim: Bool?
            }
            let channel: Channel
        }
        let channel = (try await call("conversations.info", ["channel": id]) as Answer).channel
        if channel.is_im == true { return "direct message" }
        if channel.is_mpim == true { return "group message" }
        return channel.name.map { "#" + $0 } ?? "a channel"
    }

    private struct Paging: Decodable { let next_cursor: String? }

    private struct Verdict: Decodable {
        let ok: Bool
        let error: String?
    }

    private func eachPage(_ load: (String?) async throws -> String?) async throws {
        var cursor: String?
        for _ in 0..<50 {
            let next = try await load(cursor)
            guard let next, !next.isEmpty else { return }
            guard next != cursor else { throw SlackError.unexpectedAnswer }
            cursor = next
        }
        throw SlackError.unexpectedAnswer
    }

    private func call<Value: Decodable>(
        _ method: String, _ parameters: [String: String] = [:], token: String? = nil
    ) async throws -> Value {
        var request = URLRequest(url: URL(string: "https://slack.com/api/\(method)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(token ?? tokens.user)", forHTTPHeaderField: "Authorization")
        request.setValue(
            "application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.form(parameters).utf8)
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw SlackError.unexpectedAnswer }
        let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 60
        if http.statusCode == 429 { throw SlackError.rateLimited(seconds: min(max(wait, 1), 3600)) }
        guard let verdict = try? JSONDecoder().decode(Verdict.self, from: data) else {
            throw SlackError.unexpectedAnswer
        }
        guard verdict.ok else {
            switch verdict.error ?? "" {
            case "invalid_auth", "not_authed", "token_revoked", "token_expired", "account_inactive":
                throw SlackError.unauthorized
            case "ratelimited", "rate_limited":
                throw SlackError.rateLimited(seconds: min(max(wait, 1), 3600))
            case let problem: throw SlackError.failed(problem)
            }
        }
        guard let value = try? JSONDecoder().decode(Value.self, from: data) else {
            throw SlackError.unexpectedAnswer
        }
        return value
    }

    private static func form(_ parameters: [String: String]) -> String {
        let safe = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return parameters.sorted { $0.key < $1.key }.map {
            "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: safe) ?? "")"
        }.joined(separator: "&")
    }
}

extension [String: String] {
    fileprivate func adding(_ key: String, _ value: String?) -> [String: String] {
        guard let value else { return self }
        return merging([key: value]) { $1 }
    }
}
