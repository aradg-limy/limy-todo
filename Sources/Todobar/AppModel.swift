import AppKit
import Foundation
import Observation
import TodoCore

@Observable
final class AppModel {
    enum Screen { case today, removed, settings, requests }
    enum Connection: Equatable {
        case starting, ready
        case unavailable(String)
    }

    private(set) var snapshot = Snapshot()
    private(set) var connection = Connection.starting
    private(set) var now = Date.now
    private(set) var actionError: String?
    private(set) var refusals: [Refusal] = []
    var screen = Screen.today
    var draft = ""
    var search: String?
    var selected: UUID?
    var snoozing: UUID?
    var hovered: UUID?
    var showDone = false
    var showBacklog = false
    var showSnoozed = false
    var hotKeyWorks = true
    var shortcut = Shortcut.saved {
        didSet {
            guard shortcut != oldValue else { return }
            shortcut.save()
            onShortcutChange?()
        }
    }
    var focusRequest = 0

    let slack: SlackConnector
    let linear: LinearConnector
    let calendar: CalendarConnector
    @ObservationIgnored var onShortcutChange: (() -> Void)?
    @ObservationIgnored let store: TodoStore
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var migrated = false
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var last: Task<Void, Never>?
    @ObservationIgnored private var adding: (title: String, id: UUID)?

    init(
        store: TodoStore, vault: Vault,
        transport: @escaping LinearClient.Transport = LinearClient.network,
        openSocket: @escaping SlackConnector.OpenSocket = { SlackWebSocket($0) },
        detector: any RequestDetector = NoDetector()
    ) {
        self.store = store
        self.slack = SlackConnector(
            store: store, vault: vault, transport: transport, openSocket: openSocket,
            detector: detector)
        self.linear = LinearConnector(store: store, vault: vault, transport: transport)
        self.calendar = CalendarConnector(store: store)
        linear.onChange = { [weak self] in self?.start() }
        linear.onTrouble = { [weak self] in self?.calendar.notifier.trouble("Linear", $0) }
        linear.onRefusal = { [weak self] in self?.refused($0) }
        slack.onChange = { [weak self] in self?.start() }
        slack.onTrouble = { [weak self] in self?.calendar.notifier.trouble("Slack", $0) }
        slack.onRefusal = { [weak self] in self?.refused($0) }
        slack.finder.onChange = { [weak self] in self?.start() }
        slack.finder.onNew = { [weak self] in self?.calendar.notifier.asked($0) }
        slack.finder.onTrouble = { [weak self] in self?.calendar.notifier.trouble("Finding requests", $0) }
        calendar.notifier.onAsk = { [weak self] id, isDone in
            self?.perform { _ = isDone ? try await $0.complete(id) : try await $0.remove(id) }
        }
        calendar.onChange = { [weak self] in self?.start() }
    }

    private func refused(_ refusal: Refusal) {
        refusals.removeAll { $0.title == refusal.title }
        refusals.append(refusal)
        calendar.notifier.refused(refusal)
    }

    var open: [Todo] { filtered(.open) }
    var snoozed: [Todo] { filtered(.snoozed) }
    var done: [Todo] { filtered(.done) }
    var removed: [Todo] {
        snapshot.todos.filter { $0.status == .removed }
            .sorted { ($0.closedAt ?? .distantPast) > ($1.closedAt ?? .distantPast) }
    }
    var meetings: [Todo] {
        (open + done).filter { $0.source == .meeting }
            .sorted { ($0.meeting?.startsAt ?? .now) < ($1.meeting?.startsAt ?? .now) }
    }
    var doneTodos: [Todo] { done.filter { $0.source != .meeting } }
    var hasNothingLeft: Bool { !open.contains { !hasEnded($0) } }
    func waitingChanges(_ source: Source) -> Int {
        snapshot.todos.count { $0.source == source && $0.isWaiting }
    }
    func hasEnded(_ todo: Todo) -> Bool { todo.meeting.map { $0.endsAt <= now } ?? false }
    var mine: [Todo] { open.filter { $0.source == .mine } }
    var messages: [Todo] { open.filter { $0.source == .slack } }
    var activeIssues: [Todo] { issues.filter { $0.issue?.isActive == true } }
    var backlogIssues: [Todo] { issues.filter { $0.issue?.isActive != true } }
    var badge: Int {
        snapshot.todos.count { $0.status == .open && $0.source != .meeting && ($0.source != .linear || $0.planned) }
    }
    private var issues: [Todo] {
        open.filter { $0.source == .linear }.sorted { rank($0) < rank($1) }
    }
    private func rank(_ todo: Todo) -> (Int, Int, Int, Date) {
        let priority = todo.issue?.priority ?? 0
        return (
            todo.planned ? 0 : 1, todo.issue?.stateType == "started" ? 0 : 1,
            priority == 0 ? 5 : priority, todo.createdAt)
    }
    var isUnavailable: Bool {
        if case .unavailable = connection { return true }
        return false
    }

    var undoSeconds: Int {
        guard let pending = snapshot.pending else { return 0 }
        return max(0, Int(pending.expiresAt.timeIntervalSince(now).rounded(.up)))
    }

    private func filtered(_ status: Status) -> [Todo] {
        let text = search?.trimmingCharacters(in: .whitespaces) ?? ""
        return snapshot.todos.filter {
            $0.status == status && (text.isEmpty || $0.title.localizedStandardContains(text)
                || $0.issue?.identifier.localizedStandardContains(text) == true
                || $0.message?.author?.localizedStandardContains(text) == true
                || $0.message?.place?.localizedStandardContains(text) == true)
        }
    }

    func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                let quick = self.snapshot.pending != nil
                try? await Task.sleep(
                    for: quick ? .seconds(1) : self.isUnavailable ? .seconds(3) : .seconds(30),
                    tolerance: quick ? .milliseconds(100) : .seconds(1))
            }
        }
    }

    func stop() {
        loop?.cancel()
    }

    private func refresh() async {
        let started = revision
        do {
            if !migrated {
                try await store.migrate()
                migrated = true
            }
            now = .now
            if snapshot.pending == nil || undoSeconds == 0 { try await store.settle() }
            let loaded = try await store.load()
            await slack.finder.loadIfNeeded()
            guard started == revision else { return }
            apply(loaded)
        } catch is CancellationError {
            return
        } catch {
            fail(error)
        }
    }

    func show(_ loaded: Snapshot) {
        snapshot = loaded
    }

    private func apply(_ loaded: Snapshot) {
        now = .now
        if snapshot != loaded { snapshot = loaded }
        if connection != .ready { connection = .ready }
    }

    private func fail(_ error: any Error) {
        guard !Task.isCancelled else { return }
        if case StoreError.newerDatabase = error {
            connection = .unavailable("The database was made by a newer version of this app.")
        } else {
            connection = .unavailable("The database isn't answering. Nothing can be saved until it's back.")
        }
    }

    private func perform(_ work: @escaping (TodoStore) async throws -> Void, then: (() -> Void)? = nil) {
        revision += 1
        let previous = last
        last = Task {
            await previous?.value
            do {
                try await work(store)
                actionError = nil
                then?()
            } catch {
                actionError = "That change wasn't saved. Try again."
            }
            revision += 1
            start()
            linear.changed()
            slack.changed()
            if calendar.isConnected { try? await calendar.remind() }
        }
    }

    func add() {
        let title = draft
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let id = adding.flatMap { $0.title == title ? $0.id : nil } ?? UUID()
        adding = (title, id)
        perform({ try await $0.add(title, id: id) }, then: { [self] in
            guard adding?.id == id else { return }
            adding = nil
            if draft == title { draft = "" }
        })
    }

    func toggle(_ todo: Todo) {
        guard todo.issue?.assignedToMe != false else { return }
        if todo.status == .done { return reopen(todo) }
        close(todo)
        perform { try await $0.complete(todo.id) }
    }

    func remove(_ todo: Todo) {
        close(todo)
        perform { try await $0.remove(todo.id) }
    }

    func snooze(_ todo: Todo, _ choice: Snooze) {
        close(todo)
        perform { try await $0.snooze(todo.id, until: choice.date(from: .now)) }
    }

    func reopen(_ todo: Todo) {
        close(todo)
        perform { try await $0.reopen(todo.id) }
    }

    func plan(_ todo: Todo) {
        perform { try await $0.setPlanned(todo.id, !todo.planned) }
    }

    func undo() {
        guard let id = snapshot.pending?.todoID else { return }
        perform { try await $0.undo(id) }
    }

    func select(_ todo: Todo) {
        selected = selected == todo.id ? nil : todo.id
        snoozing = nil
    }

    func toggleSearch() {
        search = search == nil ? "" : nil
        focusRequest += 1
    }

    func escape() -> Bool {
        if search != nil { search = nil }
        else if screen != .today { screen = .today }
        else if selected != nil { selected = nil; snoozing = nil }
        else { return false }
        focusRequest += 1
        return true
    }

    func goBack() {
        screen = .today
        focusRequest += 1
    }

    func panelClosed() {
        if screen != .requests || slack.finder.toReview.isEmpty { screen = .today }
        search = nil
        actionError = nil
        refusals = []
    }

    func undoFromKeyboard() -> Bool {
        guard draft.isEmpty, search == nil, undoSeconds > 0 else { return false }
        undo()
        return true
    }

    private func close(_ todo: Todo) {
        if selected == todo.id { selected = nil }
        snoozing = nil
    }
}
