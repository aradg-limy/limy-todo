import SwiftUI
import TodoCore

struct TodayView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.connection == .starting {
                note("Opening your list...")
            } else if model.open.isEmpty, model.search == nil, !model.isUnavailable {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.circle").font(.system(size: 38, weight: .light))
                        .foregroundStyle(Theme.accent).padding(.bottom, 8)
                    Text("Nothing left today").font(.system(size: 19, weight: .semibold))
                    Text("Add a todo above.").foregroundStyle(Theme.soft)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
            } else if !model.open.isEmpty || !model.isUnavailable {
                heading("Mine", count: model.open.count)
                if model.open.isEmpty {
                    note(model.search == nil ? "Nothing to show." : "Nothing matches your search.")
                }
                ForEach(model.open) { TodoRow(model: model, todo: $0) }
            }
            fold("Snoozed", model.snoozed, isOpen: $model.showSnoozed)
            fold("Done today", model.done, isOpen: $model.showDone)
        }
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
    private var isDone: Bool { todo.status == .done }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 4) {
                Button { model.toggle(todo) } label: {
                    Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18, weight: .light))
                        .foregroundStyle(Theme.soft)
                        .frame(width: 30, height: 34)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Done: \(todo.title)")
                .accessibilityValue(isDone ? "Checked" : "Not checked")
                Button { model.select(todo) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(todo.title)
                            .font(.system(size: 15, weight: .medium))
                            .strikethrough(isDone)
                            .foregroundStyle(isDone ? Theme.soft : Theme.ink)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(subtitle).font(.system(size: 13)).foregroundStyle(Theme.soft)
                    }
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            if isOpen { actions }
        }
        .padding(.trailing, 6)
        .background(isOpen || model.hovered == todo.id ? Theme.hover : .clear, in: .rect(cornerRadius: 10))
        .onHover { inside in
            if inside { model.hovered = todo.id } else if model.hovered == todo.id { model.hovered = nil }
        }
    }

    private var subtitle: String {
        if let until = todo.snoozedUntil {
            return "Back " + until.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
        }
        return "Added " + todo.createdAt.formatted(.dateTime.day().month(.abbreviated))
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if todo.status == .open {
                    ChipButton(title: "Snooze") {
                        model.snoozing = model.snoozing == todo.id ? nil : todo.id
                    }
                } else {
                    ChipButton(title: "Back to open") { model.reopen(todo) }
                }
                ChipButton(title: "Delete") { model.remove(todo) }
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
            Text(model.removed.isEmpty ? "Nothing removed." : "Kept for 30 days.")
                .foregroundStyle(Theme.soft).padding(10)
            ForEach(model.removed) { todo in
                HStack {
                    Text(todo.title).frame(maxWidth: .infinity, alignment: .leading)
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
            line("Slack", "Not connected yet")
            line("Linear", "Not connected yet")
            line("Google Calendar", "Not connected yet")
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
