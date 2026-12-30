import SwiftUI
import TodoCore

struct TodayView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.slack.finder.toReview.isEmpty { reviewButton(model.slack.finder.toReview.count) }
            if model.connection == .starting {
                note("Opening your list...")
            } else if model.hasNothingLeft, model.search == nil, !model.isUnavailable {
                if !model.meetings.isEmpty {
                    heading("Meetings", count: model.meetings.count)
                    ForEach(model.meetings) { TodoRow(model: model, todo: $0) }
                }
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.circle").font(.system(size: 38, weight: .light))
                        .foregroundStyle(Theme.accent).padding(.bottom, 8)
                    Text("Nothing left today").font(.system(size: 19, weight: .semibold))
                    Text("Add a todo above.").foregroundStyle(Theme.soft)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
            } else if model.open.isEmpty, model.meetings.isEmpty, model.search != nil {
                note("Nothing matches your search.")
            } else {
                if !model.meetings.isEmpty {
                    heading("Meetings", count: model.meetings.count)
                    ForEach(model.meetings) { TodoRow(model: model, todo: $0) }
                }
                if !model.messages.isEmpty {
                    heading("Slack", count: model.messages.count)
                    ForEach(model.messages) { TodoRow(model: model, todo: $0) }
                }
                if !model.activeIssues.isEmpty {
                    heading("Linear", count: model.activeIssues.count)
                    ForEach(model.activeIssues) { TodoRow(model: model, todo: $0) }
                }
                fold("Backlog and triage", model.backlogIssues, isOpen: $model.showBacklog)
                if !model.mine.isEmpty {
                    heading("Mine", count: model.mine.count)
                    ForEach(model.mine) { TodoRow(model: model, todo: $0) }
                }
            }
            fold("Snoozed", model.snoozed, isOpen: $model.showSnoozed)
            fold("Done today", model.doneTodos, isOpen: $model.showDone)
        }
    }

    private func reviewButton(_ count: Int) -> some View {
        Button { model.screen = .requests } label: {
            HStack {
                Text(count == 1 ? "1 possible request from Slack" : "\(count) possible requests from Slack")
                    .fontWeight(.medium)
                Spacer()
                Text("Review").fontWeight(.semibold).foregroundStyle(Theme.accent)
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Theme.field, in: .rect(cornerRadius: 9))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }

    private func heading(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            if count > 0 { Text("\(count)") }
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(Theme.soft)
        .padding(EdgeInsets(top: 12, leading: 8, bottom: 4, trailing: 8))
    }

    @ViewBuilder private func fold(_ title: String, _ todos: [Todo], isOpen: Binding<Bool>) -> some View {
        if !todos.isEmpty {
            Button { isOpen.wrappedValue.toggle() } label: {
                HStack {
                    Text("\(title) (\(todos.count))")
                    Spacer()
                    Text(isOpen.wrappedValue ? "Hide" : "Show")
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.soft)
                .padding(EdgeInsets(top: 14, leading: 8, bottom: 4, trailing: 8))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if isOpen.wrappedValue {
                ForEach(todos) { TodoRow(model: model, todo: $0) }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).foregroundStyle(Theme.soft).padding(10)
    }
}

struct TodoRow: View {
    @Bindable var model: AppModel
    let todo: Todo

    private var isOpen: Bool { model.selected == todo.id }
    private var hasEnded: Bool { model.hasEnded(todo) }
    private var isDone: Bool { todo.status == .done || hasEnded }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 4) {
                if let issue = todo.issue, !issue.assignedToMe {
                    Image(systemName: isDone ? "checkmark.circle.fill" : "circle.dashed")
                        .font(.system(size: 16, weight: .light))
                        .foregroundStyle(Theme.soft)
                        .frame(width: 30, height: 34)
                        .help("Not assigned to you, so it can't be ticked off here.")
                        .accessibilityLabel(issue.stateName)
                } else {
                    Button { model.toggle(todo) } label: {
                        Image(systemName: isDone ? "checkmark.circle.fill"
                            : todo.issue?.stateType == "started" ? "circle.lefthalf.filled" : "circle")
                            .font(.system(size: 18, weight: .light))
                            .foregroundStyle(Theme.soft)
                            .frame(width: 30, height: 34)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(hasEnded)
                    .accessibilityLabel("Done: \(todo.title)")
                    .accessibilityValue(isDone ? "Checked" : "Not checked")
                }
                Button { model.select(todo) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(todo.title)
                            .font(.system(size: 15, weight: .medium))
                            .strikethrough(todo.status == .done)
                            .foregroundStyle(isDone ? Theme.soft : Theme.ink)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(subtitle).font(.system(size: 13)).foregroundStyle(Theme.soft)
                        if let problem = todo.problem {
                            Text(problem).font(.system(size: 13)).foregroundStyle(Theme.accent)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                if let meeting = todo.meeting { timing(meeting) }
            }
            if isOpen, todo.meeting == nil || !isDone { actions }
        }
        .padding(.trailing, 6)
        .background(isOpen || model.hovered == todo.id ? Theme.hover : .clear, in: .rect(cornerRadius: 10))
        .onHover { inside in
            if inside { model.hovered = todo.id } else if model.hovered == todo.id { model.hovered = nil }
        }
    }

    private var subtitle: String {
        if let until = todo.snoozedUntil {
            return (todo.issue.map { $0.identifier + ", back " } ?? "Back ")
                + until.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
        }
        if let meeting = todo.meeting {
            let start = meeting.startsAt.formatted(date: .omitted, time: .shortened)
            let end = meeting.endsAt.formatted(date: .omitted, time: .shortened)
            return "\(start) to \(end)" + (meeting.answered ? "" : ", not answered")
        }
        if let message = todo.message {
            if message.isWaiting { return "Not sent to Slack yet" }
            let origin = Origin.text([
                message.author, message.place, Due.text(message.due, now: model.now),
                message.hasReplied ? "you replied" : nil,
            ].compactMap { $0 })
            return origin.isEmpty ? "Slack to-do" : origin
        }
        if let issue = todo.issue {
            if issue.isWaiting { return "\(issue.identifier), not sent to Linear yet" }
            let owner = issue.assignedToMe ? "" : ", " + (issue.assigneeName.map { "assigned to " + $0 } ?? "unassigned")
            return "\(issue.identifier), \(issue.stateName)" + owner + (todo.planned ? ", planned for today" : "")
        }
        return "Added " + todo.createdAt.formatted(.dateTime.day().month(.abbreviated))
    }

    private func timing(_ meeting: MeetingInfo) -> some View {
        let wait = meeting.startsAt.timeIntervalSince(model.now)
        return HStack(spacing: 6) {
            Text(isDone ? "Ended" : wait <= 0 ? "Now" : wait < 3600
                ? "in \(Int((wait / 60).rounded(.up))) min"
                : meeting.startsAt.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 13)).foregroundStyle(Theme.soft)
            if !isDone, wait <= 1800, let link = meeting.joinURL {
                Button { Links.join(link) } label: {
                    Text("Join").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.panel)
                        .padding(.horizontal, 11).frame(height: 26)
                        .background(Theme.accent, in: .capsule)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(height: 34)
    }

    private func open(_ issue: IssueInfo) {
        guard let url = URL(string: issue.url), url.scheme == "https", url.host() == "linear.app"
        else { return }
        NSWorkspace.shared.open(url)
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if todo.status == .open, todo.source == .linear {
                    ChipButton(title: todo.planned ? "Remove from today" : "Plan for today") {
                        model.plan(todo)
                    }
                }
                if todo.status == .open, todo.meeting == nil {
                    ChipButton(title: "Snooze") {
                        model.snoozing = model.snoozing == todo.id ? nil : todo.id
                    }
                } else if todo.meeting == nil, todo.issue?.assignedToMe != false || todo.status == .snoozed {
                    ChipButton(title: "Back to open") { model.reopen(todo) }
                }
                if todo.source == .mine {
                    ChipButton(title: "Delete") { model.remove(todo) }
                } else if !isDone {
                    ChipButton(title: "Not relevant") { model.remove(todo) }
                }
            }
            if let issue = todo.issue {
                ChipButton(title: "Open in Linear") { open(issue) }
            }
            if let link = todo.message?.permalink {
                HStack(spacing: 6) {
                    ChipButton(title: "Open in Slack") { Links.slack(link) }
                    if todo.message?.isAsk == true {
                        if todo.message?.isIgnored == true {
                            Text("Conversation ignored").font(.system(size: 13)).foregroundStyle(Theme.soft)
                        } else {
                            ChipButton(title: "Ignore conversation") {
                                Task { await model.slack.finder.mute(todo.id) }
                            }
                            .help("Stop looking for requests in this conversation.")
                        }
                    }
                }
            }
            if model.snoozing == todo.id {
                HStack(spacing: 6) {
                    ForEach(Snooze.allCases) { choice in
                        ChipButton(title: choice.rawValue) { model.snooze(todo, choice) }
                    }
                }
            }
        }
        .padding(.leading, 34)
        .padding(.bottom, 9)
    }
}

struct RemovedView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(model.removed.isEmpty ? "Nothing removed."
                : "Your own todos are kept for 30 days. Hidden Slack and Linear items stay here while they are open there.")
                .foregroundStyle(Theme.soft).padding(10)
            ForEach(model.removed) { todo in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(todo.title)
                        if let detail = todo.issue?.identifier ?? todo.message?.author {
                            Text(detail).font(.system(size: 13)).foregroundStyle(Theme.soft)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    ChipButton(title: "Put back") { model.reopen(todo) }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
            }
        }
    }
}

struct SettingsView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            section("Sources")
            SlackSettings(slack: model.slack, waiting: model.waitingChanges(.slack))
            if model.slack.isConnected {
                RequestSettings(finder: model.slack.finder) { model.screen = .requests }
            }
            LinearSettings(linear: model.linear, waiting: model.waitingChanges(.linear))
            CalendarSettings(calendar: model.calendar)
            section("General")
            HStack {
                Text("Open from anywhere")
                Spacer()
                Picker("Open from anywhere", selection: Binding(
                    get: { model.shortcut }, set: { model.shortcut = $0 })) {
                    ForEach(Shortcut.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 42)
            .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
            if !model.hotKeyWorks {
                Text("Another app is using this shortcut. Pick a different one.")
                    .font(.system(size: 13)).foregroundStyle(Theme.accent).padding(10)
            }
            line("Starts at login", "Set by the installer")
            line("Storage", "Postgres, on this Mac only")
            HStack {
                ChipButton(title: "Quit Todobar") { NSApp.terminate(nil) }
            }
            .padding(.top, 18)
            .padding(.horizontal, 10)
        }
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.soft)
            .padding(EdgeInsets(top: 16, leading: 10, bottom: 2, trailing: 10))
    }

    private func line(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text(value).foregroundStyle(Theme.soft)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 42)
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }
}

struct LinearSettings: View {
    @Bindable var linear: LinearConnector
    let waiting: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Linear")
                    Text(waiting == 0 ? linear.summary
                        : "\(linear.summary). \(waiting) not sent yet.")
                        .font(.system(size: 13)).foregroundStyle(Theme.soft)
                }
                Spacer()
                if linear.isConnected {
                    ChipButton(title: "Disconnect") { Task { await linear.disconnect() } }
                } else if linear.state == .needsKeychain {
                    ChipButton(title: "Try again") { Task { await linear.start() } }
                }
            }
            if linear.state == .badKey || (!linear.isConnected && linear.state != .needsKeychain) {
                HStack(spacing: 6) {
                    SecureField("Linear API key", text: $linear.keyDraft, prompt:
                        Text("Paste your Linear API key").foregroundStyle(Theme.soft))
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(Theme.field, in: .rect(cornerRadius: 8))
                        .onSubmit { Task { await linear.connect() } }
                    ChipButton(title: linear.state == .connecting ? "Checking" : "Connect") {
                        Task { await linear.connect() }
                    }
                }
            }
            if let problem = linear.connectProblem {
                Text(problem).font(.system(size: 13)).foregroundStyle(Theme.accent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }
}

struct CalendarSettings: View {
    @Bindable var calendar: CalendarConnector

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Calendar")
                    Text(calendar.summary).font(.system(size: 13)).foregroundStyle(Theme.soft)
                }
                Spacer()
                if calendar.state == .off {
                    ChipButton(title: "Connect") { Task { await calendar.connect() } }
                } else if calendar.state == .denied {
                    ChipButton(title: "Open System Settings") { calendar.openPrivacySettings() }
                }
            }
            if calendar.isConnected {
                ForEach(calendar.calendars) { info in
                    Toggle(isOn: Binding(
                        get: { !calendar.hidden.contains(info.id) },
                        set: { calendar.setCalendar(info, shown: $0) })) {
                        Text(info.account.isEmpty ? info.title : "\(info.title) (\(info.account))")
                            .lineLimit(1)
                    }
                    .toggleStyle(.checkbox)
                }
                HStack {
                    Text("Remind me")
                    Spacer()
                    Picker("Remind me", selection: $calendar.minutesBefore) {
                        Text("Never").tag(0)
                        ForEach([2, 5, 10, 15], id: \.self) { Text("\($0) minutes before").tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if !calendar.remindersAllowed {
                    Text("Notifications are off for Todobar in System Settings.")
                        .font(.system(size: 13)).foregroundStyle(Theme.accent)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }
}

struct SlackSettings: View {
    @Bindable var slack: SlackConnector
    let waiting: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Slack")
                    Text(waiting == 0 ? slack.summary : "\(slack.summary). \(waiting) not sent yet.")
                        .font(.system(size: 13)).foregroundStyle(Theme.soft)
                }
                Spacer()
                if slack.isConnected {
                    ChipButton(title: "Disconnect") { Task { await slack.disconnect() } }
                } else if slack.state == .needsKeychain {
                    ChipButton(title: "Try again") { Task { await slack.start() } }
                }
            }
            if slack.isConnected {
                HStack {
                    Text("Save messages marked with")
                    Spacer()
                    Picker("Save messages marked with", selection: $slack.emoji) {
                        ForEach(SaveEmoji.choices) { Text($0.symbol).tag($0.id) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Text("Only messages you mark from now on are added.")
                    .font(.system(size: 13)).foregroundStyle(Theme.soft)
                if !slack.hasTodos {
                    Text("Slack's own to-dos aren't available. Your workspace may not have them, or the Slack app wasn't given the to-do permissions.")
                        .font(.system(size: 13)).foregroundStyle(Theme.soft)
                }
            }
            if slack.state == .badKey || slack.needsAppToken
                || (!slack.isConnected && slack.state != .needsKeychain) {
                if !slack.needsOnlyAppToken {
                    token("User token, starts with xoxp-", $slack.userDraft)
                }
                HStack(spacing: 6) {
                    token("App token, starts with xapp-", $slack.appDraft)
                    ChipButton(title: slack.state == .connecting ? "Checking" : "Connect") {
                        Task { await slack.connect() }
                    }
                }
            }
            if let problem = slack.connectProblem {
                Text(problem).font(.system(size: 13)).foregroundStyle(Theme.accent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }

    private func token(_ name: String, _ text: Binding<String>) -> some View {
        SecureField(name, text: text, prompt: Text(name).foregroundStyle(Theme.soft))
            .textFieldStyle(.plain)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(Theme.field, in: .rect(cornerRadius: 8))
            .onSubmit { Task { await slack.connect() } }
    }
}
