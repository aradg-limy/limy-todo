import Foundation

enum SlackText {
    static let limit = 200

    static func people(in text: String) -> Set<String> {
        Set(text.matches(of: /<@([A-Z0-9]+)(?:\|[^<>]*)?>/).map { String($0.output.1) })
    }

    static func plain(_ text: String, names: [String: String] = [:]) -> String {
        text.replacing(/<([^<>]+)>/) { match in
            let parts = match.output.1.split(separator: "|", maxSplits: 1).map(String.init)
            let target = parts.first ?? ""
            let label = parts.count > 1 ? parts[1] : nil
            if target.hasPrefix("@") {
                return "@" + (names[String(target.dropFirst())] ?? label ?? "someone")
            }
            if target.hasPrefix("#") { return "#" + (label ?? "channel") }
            if target.hasPrefix("!subteam") { return label ?? "@group" }
            if target.hasPrefix("!") { return label ?? "@" + target.dropFirst().prefix { $0 != "^" } }
            return label ?? target
        }
        .replacing("```", with: " ")
        .replacing("&lt;", with: "<").replacing("&gt;", with: ">").replacing("&amp;", with: "&")
    }

    static func day(_ text: String) -> Date? {
        guard text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        format.isLenient = false
        return format.date(from: text)
    }

    static func title(_ text: String, names: [String: String] = [:]) -> String? {
        let words = plain(text, names: names).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > limit ? words.prefix(limit - 1) + "…" : words
    }

    static func title(of message: SlackMessage, names: [String: String] = [:]) -> String {
        let candidates = [message.text]
            + (message.attachments ?? []).flatMap { [$0.text, $0.fallback] }
            + (message.files ?? []).map { $0.title ?? $0.name }
        for case let text? in candidates {
            if let title = title(text, names: names) { return title }
        }
        return "Slack message"
    }
}
