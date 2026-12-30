import Foundation

public struct SlackPost: Sendable, Equatable, Decodable {
    public let channel: String
    public let ts: String
    public let channel_type: String?
    public let thread_ts: String?
    public let parent_user_id: String?
    public let user: String?
    public let text: String?
    public let bot_id: String?
    public let subtype: String?

    public init(
        channel: String, ts: String, channelType: String? = nil, thread: String? = nil,
        parentUser: String? = nil, user: String?, text: String?, bot: String? = nil,
        subtype: String? = nil
    ) {
        self.channel = channel
        self.ts = ts
        channel_type = channelType
        thread_ts = thread
        parent_user_id = parentUser
        self.user = user
        self.text = text
        bot_id = bot
        self.subtype = subtype
    }

    var isDirect: Bool { channel_type == "im" || channel_type == "mpim" }
    var thread: String? { thread_ts == ts ? nil : thread_ts }
    var conversation: String { isDirect ? thread ?? "" : thread_ts ?? ts }
}

enum AskKind: String, Sendable, Codable {
    case dm, group, mention, thread

    var isDirect: Bool { self == .dm || self == .group }
}

enum SlackGate {
    private static let written: Set<String> = ["file_share", "thread_broadcast", "me_message"]

    static func isWrittenByAPerson(user: String?, bot: String?, subtype: String?) -> Bool {
        guard let user, user != "USLACKBOT", bot == nil else { return false }
        return subtype.map(written.contains) ?? true
    }

    static func kind(of post: SlackPost, for me: String, isMyThread: Bool) -> AskKind? {
        guard isWrittenByAPerson(user: post.user, bot: post.bot_id, subtype: post.subtype),
            post.user != me,
            let text = post.text, !text.allSatisfy(\.isWhitespace)
        else { return nil }
        if post.channel_type == "im" { return .dm }
        if post.channel_type == "mpim" { return .group }
        if SlackText.people(in: text).contains(me) { return .mention }
        if post.thread != nil, isMyThread || post.parent_user_id == me { return .thread }
        return nil
    }
}

enum Redactor {
    static func clean(_ text: String) -> String {
        text
            .replacing(
                /-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)/, with: "[hidden]")
            .replacing(/\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*/, with: "[hidden]")
            .replacing(
                /\b(xox[a-z]-|xapp-|sk-|sk_live_|rk_live_|pk_live_|ghp_|gho_|ghs_|github_pat_|glpat-|lin_api_|AKIA|ASIA|AIza|npm_)[A-Za-z0-9_\-]{8,}/,
                with: "[hidden]")
            .replacing(/([a-z][a-z0-9+.\-]*:\/\/[^\s:\/@]+:)[^\s@\/]+@/.ignoresCase()) { "\($0.output.1)[hidden]@" }
            .replacing(
                /\b(password|passwd|pwd|passcode|secret|token|api[ _-]?key|otp|pin|סיסמה|סיסמא|הסיסמה|הסיסמא|קוד)(\s*(?:is|=|:|היא|הוא)\s*)(\S+)/
                    .ignoresCase()
            ) { match in
                let isMarked = match.output.2.contains { $0 == ":" || $0 == "=" }
                let isSecret = match.output.3.count >= 4
                    && (isMarked || match.output.3.contains { !$0.isLetter && !".,!?".contains($0) })
                return isSecret ? "\(match.output.1)\(match.output.2)[hidden]" : String(match.output.0)
            }
    }
}
