import SwiftUI
import TodoCore

struct PanelView: View {
    static let size = CGSize(width: 410, height: 620)
    @Bindable var model: AppModel
    @FocusState private var field: Field?

    enum Field { case add, search }

    var body: some View {
        VStack(spacing: 0) {
            header
            if model.screen == .today { entry }
            if case .unavailable(let reason) = model.connection {
                warning(reason)
            } else if let problem = model.actionError {
                warning(problem)
            }
            ForEach(model.refusals.suffix(3), id: \.title) { warning("\($0.title). \($0.reason)") }
            if model.refusals.count > 3 {
                warning("\(model.refusals.count - 3) more changes weren't made.")
            }
            ScrollView {
                Group {
                    switch model.screen {
                    case .today: TodayView(model: model)
                    case .removed: RemovedView(model: model)
                    case .settings: SettingsView(model: model)
                    case .requests: RequestsView(model: model)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 70)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            footer
        }
        .overlay(alignment: .bottom) { toast }
        .font(.system(size: 14))
        .foregroundStyle(Theme.ink)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Theme.panel, in: .rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line) }
        .clipShape(.rect(cornerRadius: 14))
        .onChange(of: model.focusRequest, initial: true) {
            field = model.search == nil ? .add : .search
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if model.screen != .today {
                IconButton(symbol: "chevron.left", label: "Back") { model.goBack() }
            }
            Text(title).font(.system(size: 19, weight: .semibold))
            if model.screen == .today {
                Text(model.now, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated))
                    .font(.system(size: 13)).foregroundStyle(Theme.soft)
            }
            Spacer()
            if model.screen == .today {
                IconButton(symbol: "magnifyingglass", label: "Search") { model.toggleSearch() }
                IconButton(symbol: "slider.horizontal.3", label: "Settings") { model.screen = .settings }
            }
        }
        .padding(EdgeInsets(top: 12, leading: 16, bottom: 8, trailing: 12))
    }

    private var title: String {
        switch model.screen {
        case .today: "Today"
        case .removed: "Removed"
        case .settings: "Settings"
        case .requests: "Slack requests"
        }
    }

    private var entry: some View {
        VStack(spacing: 6) {
            if model.search != nil {
                input("Search todos", text: Binding(
                    get: { model.search ?? "" }, set: { if model.search != nil { model.search = $0 } }))
                    .focused($field, equals: .search)
            }
            input("Add a todo, then press Return", text: $model.draft)
                .focused($field, equals: .add)
                .onSubmit {
                    model.add()
                    field = .add
                }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func input(_ prompt: String, text: Binding<String>) -> some View {
        TextField(prompt, text: text, prompt: Text(prompt).foregroundStyle(Theme.soft))
            .textFieldStyle(.plain)
            .font(.system(size: 15))
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(Theme.field, in: .rect(cornerRadius: 9))
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Theme.warnInk)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Theme.warnBack, in: .rect(cornerRadius: 10))
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Button("Removed (\(model.removed.count))") { model.screen = .removed }
                .buttonStyle(.plain)
            if model.slack.isConnected, model.slack.finder.isOn {
                Button(model.slack.finder.failed.isEmpty ? "Skipped (\(model.slack.finder.skipped.count))"
                    : "Couldn't check (\(model.slack.finder.failed.count))") { model.screen = .requests }
                    .buttonStyle(.plain)
                    .padding(.leading, 8)
            }
            Spacer()
            Circle().fill(isHealthy ? Theme.good : Theme.accent).frame(width: 8, height: 8)
            switch model.connection {
            case .starting: Text("Starting")
            case .ready: Text(sourceStatus)
            case .unavailable: Text("Database unavailable")
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(Theme.soft)
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(Theme.panel)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }

    private func removedMessage(_ source: Source) -> String {
        switch source {
        case .linear: "Hidden here. Linear is unchanged."
        case .meeting: "Hidden here. Your calendar is unchanged."
        case .slack: "Hidden here. Slack is unchanged."
        case .mine: "Deleted"
        }
    }

    private var isHealthy: Bool {
        guard model.connection == .ready else { return false }
        return problem == nil
    }

    private var problem: String? {
        switch model.linear.state {
        case .needsKeychain, .badKey, .failing: return "Linear: " + model.linear.summary
        case .off, .connecting, .working: break
        }
        switch model.slack.state {
        case .needsKeychain, .badKey, .failing: return "Slack: " + model.slack.summary
        case .off, .connecting, .working: break
        }
        if let text = model.slack.liveProblem, model.slack.isConnected { return text }
        if model.slack.isConnected, model.slack.finder.isActive, let text = model.slack.finder.problem {
            return text
        }
        switch model.calendar.state {
        case .failing(let text): return text
        case .denied where model.calendar.needsAttention: return model.calendar.summary
        case .off, .denied, .connecting, .working: return nil
        }
    }

    private var sourceStatus: String {
        if let problem { return problem }
        if model.linear.state == .connecting { return "Connecting to Linear" }
        if model.slack.state == .connecting { return "Connecting to Slack" }
        let times = [model.linear.lastSuccess, model.calendar.lastSuccess, model.slack.lastSuccess]
            .compactMap { $0 }
        guard let oldest = times.min() else { return "Saved on this Mac" }
        return "Synced " + oldest.formatted(date: .omitted, time: .shortened)
    }

    @ViewBuilder private var toast: some View {
        if let pending = model.snapshot.pending, model.undoSeconds > 0 {
            HStack {
                Text(message(pending))
                Spacer()
                Button("Undo \(model.undoSeconds)") { model.undo() }
                    .buttonStyle(.plain)
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.toastAction)
                    .monospacedDigit()
            }
            .foregroundStyle(Theme.toastInk)
            .padding(.horizontal, 14)
            .frame(height: 42)
            .background(Theme.toastBack, in: .rect(cornerRadius: 11))
            .padding(.horizontal, 12)
            .padding(.bottom, 54)
        }
    }

    private func message(_ pending: PendingAction) -> String {
        let isWaiting = model.snapshot.todos.first { $0.id == pending.todoID }?.isWaiting == true
        let place = pending.source == .slack ? "Slack" : "Linear"
        return switch pending.status {
        case .done where isWaiting: "Marking done in \(place)"
        case .open where isWaiting: "Reopening in \(place)"
        case .done: "Done"
        case .removed: removedMessage(pending.source)
        case .snoozed: "Snoozed"
        case .open: "Reopened"
        }
    }
}

struct IconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.soft)
                .frame(width: 34, height: 34)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct ChipButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(Theme.field, in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line) }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
