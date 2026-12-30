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
                /-----BEGIN [A-Z ]{0,30}PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(-----END [A-Z ]{0,30}PRIVATE KEY(?: BLOCK)?-----|$)/,
                with: "[hidden]")
            .replacing(/eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]*/, with: "[hidden]")
            .replacing(
                /(^|[^A-Za-z0-9])((?:AKIA|ASIA)[A-Z0-9]{12,}|sk-[A-Za-z0-9_\-]{16,}|(?:xox[a-z][.\-]|xapp-|[srp]k_live_|[srp]k_test_|gh[a-z]_|github_pat_|glpat-|lin_api_|AIza|npm_|hf_|dop_v1_|SG\.)[A-Za-z0-9_.\-]{8,})/
            ) { "\($0.output.1)[hidden]" }
            .replacing(/(Bearer|Basic)(\s{1,5})([A-Za-z0-9._~+\/=\-]{12,})/.ignoresCase()) { match in
                match.output.3.contains { $0.isNumber || "=+/".contains($0) }
                    ? "\(match.output.1)\(match.output.2)[hidden]" : String(match.output.0)
            }
            .replacing(/(:\/\/[^\s:\/@]{0,100}:)[^\s@]{1,200}@/) { "\($0.output.1)[hidden]@" }
            .replacing(
                /(password|passwd|passcode|passphrase|secret(?!ar)|token|credential|(?:api|access|private|auth)[ _\-]?key|סיסמה|סיסמא|סיסמת|(?:^|[^A-Za-zא-ת])(?:pwd|pass|pin|otp|קוד|הקוד)(?![A-Za-zא-ת]))([A-Za-z0-9_\-]{0,40}(?:\s(?:for|to|of|on)\s[^\s:=]{1,30})?["'*`_]{0,3}\s{0,5})(is\s{0,3}:|=>|is\b|are\b|=|:|-|–|היא\s{0,3}:?|הוא\s{0,3}:?|)([\s"'*`_]{0,5})([^\s"'`*]+)/
                    .ignoresCase()
            ) { match in
                let (name, sign, value) = (match.output.1.lowercased(), match.output.3, match.output.5)
                let kept = "\(match.output.1)\(match.output.2)\(sign)\(match.output.4)"
                return isSecret(value, name: name, sign: sign) ? kept + "[hidden]" : String(match.output.0)
            }
    }

    private static func isSecret(_ value: Substring, name: String, sign: Substring) -> Bool {
        let isPassword = ["pass", "pwd", "סיסמ"].contains { name.contains($0) }
        let hasDigit = value.contains(where: \.isNumber)
        let isOdd = hasDigit || value.dropLast().contains { !$0.isLetter && !".,!?'’".contains($0) }
        if !isPassword, value.hasPrefix("@") || value.contains("://") { return false }
        if sign.isEmpty || sign == "-" || sign == "–" {
            return isPassword && hasDigit && value.count >= 6 && value.contains(where: \.isLetter)
        }
        let isMarked = sign.contains { ":=".contains($0) }
        return value.count >= 3
            && (isOdd || sign.contains("=") || isMarked && (isPassword || value.count >= 16))
    }
}
