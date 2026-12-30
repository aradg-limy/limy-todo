import SwiftUI
import TodoCore

struct RequestsView: View {
    @Bindable var model: AppModel

    private var finder: RequestFinder { model.slack.finder }
    private var isReviewed: Bool {
        finder.found.watch.trial_loaded_at != nil && finder.toReview.isEmpty && finder.found.waiting == 0
            && finder.failed.isEmpty
    }
    private var isRecent: Bool {
        Date.now.timeIntervalSince1970 - (finder.found.watch.trial_loaded_at ?? 0) < 14 * 86400
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let text = finder.saveProblem { note(text) }
            if let text = finder.progress { note(text) }
            if !finder.toReview.isEmpty {
                heading("Is this something you need to do?", count: finder.toReview.count)
                ForEach(finder.toReview) { RequestRow(model: model, request: $0) }
            } else if finder.isOn {
                if finder.failed.isEmpty { note("New requests are added to your list on their own.") }
            } else if isReviewed {
                verdict
            } else if !finder.found.watch.hasTrial {
                note("Requests people send you on Slack will show up here.")
            }
            if !finder.failed.isEmpty {
                HStack(alignment: .lastTextBaseline) {
                    heading("Couldn't check", count: finder.failed.count)
                    ChipButton(title: "Try again") { Task { await finder.checkFailedAgain() } }
                }
                ForEach(finder.failed) { RequestRow(model: model, request: $0) }
            }
            if !finder.skipped.isEmpty {
                heading("Not requests", count: finder.skipped.count)
                note("Add anything that should have been a todo. Kept for 7 days.")
                ForEach(finder.skipped) { RequestRow(model: model, request: $0) }
            }
        }
    }

    @ViewBuilder private var verdict: some View {
        let found = finder.found
        let total = found.trialYes + found.trialNo
        VStack(alignment: .leading, spacing: 10) {
            if isRecent {
                Text(total == 0 ? "No requests were found in the last 3 days."
                : "You kept \(found.trialYes) of \(total)."
                    + (found.trialMissed > 0 ? " You added \(found.trialMissed) that were missed." : ""))
                .font(.system(size: 15, weight: .medium))
            }
            Text((finder.skipped.isEmpty ? "" : "Look through the list below for anything that was missed. ")
                + "If the results are good, new requests can go straight to your list.")
                .foregroundStyle(Theme.soft)
                .fixedSize(horizontal: false, vertical: true)
            ChipButton(title: "Add new requests automatically") { Task { await finder.setOn(true) } }
        }
        .padding(10)
    }

    private func heading(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text("\(count)")
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(Theme.soft)
        .padding(EdgeInsets(top: 14, leading: 10, bottom: 4, trailing: 10))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(Theme.soft)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10).padding(.vertical, 4)
    }
}

struct RequestRow: View {
    let model: AppModel
    let request: FoundRequest

    private var isAsked: Bool { request.state == .ask }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text((isAsked ? request.title : nil) ?? request.snippet ?? "Slack message")
                .font(.system(size: isAsked ? 15 : 14, weight: isAsked ? .medium : .regular))
                .fixedSize(horizontal: false, vertical: true)
            if isAsked, let snippet = request.snippet {
                Text(snippet).font(.system(size: 13)).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(origin).font(.system(size: 13)).foregroundStyle(Theme.soft)
            HStack(spacing: 6) {
                if isAsked {
                    ChipButton(title: "Yes, add it") { answer(true) }
                    ChipButton(title: "No") { answer(false) }
                } else if request.snippet != nil {
                    ChipButton(title: "Add") { answer(true) }
                }
                if let link = request.permalink {
                    ChipButton(title: "Open in Slack") { Links.slack(link) }
                }
            }
            .padding(.top, 4)
        }
        .id(request.id)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }

    private var origin: String {
        var parts = [request.author, request.place].compactMap { $0 }
        if parts.isEmpty { parts.append("Slack") }
        parts.append(request.sentAt.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
        if let due = Due.text(request.due) { parts.append(due) }
        if request.has_replied { parts.append("you replied") }
        return Origin.text(parts)
    }

    private func answer(_ isRequest: Bool) {
        Task { await model.slack.finder.answer(request, isRequest: isRequest) }
    }
}

struct RequestSettings: View {
    let finder: RequestFinder
    let review: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Requests from people")
                    Text(finder.summary).font(.system(size: 13))
                        .foregroundStyle(finder.problem != nil && finder.isActive ? Theme.accent : Theme.soft)
                }
                Spacer()
                if finder.found.watch.hasTrial || finder.isOn {
                    ChipButton(title: "Open list", action: review)
                } else if finder.isLoaded {
                    ChipButton(title: "Check the last 3 days") {
                        Task { await finder.startTrial() }
                        review()
                    }
                }
            }
            Text("Direct messages, mentions of you and threads you're in are sent to Claude through your Claude Code login, to find what people ask you to do.")
                .font(.system(size: 13)).foregroundStyle(Theme.soft)
                .fixedSize(horizontal: false, vertical: true)
            if finder.found.watch.hasTrial || finder.isOn {
                Toggle(isOn: Binding(get: { finder.isOn }, set: { isOn in Task { await finder.setOn(isOn) } })) {
                    Text("Add new requests automatically")
                }
                .toggleStyle(.checkbox)
            }
            ForEach(finder.found.mutes) { mute in
                HStack {
                    Text("Ignoring: \(mute.name)").font(.system(size: 13)).lineLimit(1)
                    Spacer()
                    ChipButton(title: "Check again") { Task { await finder.unmute(mute) } }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }
}

enum Origin {
    static func text(_ parts: [String]) -> String {
        parts.isEmpty ? "" : "\u{200E}" + parts.map { "\u{2068}\($0)\u{2069}" }.joined(separator: ", ")
    }
}

enum Due {
    static func text(_ day: Date?, now: Date = .now, calendar: Calendar = .current) -> String? {
        guard let day else { return nil }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: day).day ?? 0
        return switch days {
        case ..<0: "was due " + day.formatted(.dateTime.day().month(.abbreviated))
        case 0: "due today"
        case 1: "due tomorrow"
        case 2..<7: "due " + day.formatted(.dateTime.weekday(.wide))
        default: "due " + day.formatted(.dateTime.day().month(.abbreviated))
        }
    }
}
