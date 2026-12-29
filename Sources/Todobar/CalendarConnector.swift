import AppKit
import EventKit
import Foundation
import Observation
import TodoCore

@Observable
final class CalendarConnector {
    enum State: Equatable {
        case off, denied, connecting, working
        case failing(String)
    }

    private(set) var state = State.off
    private(set) var calendars: [CalendarInfo] = []
    private(set) var hidden: Set<String> = []
    private(set) var lastSuccess: Date?
    private(set) var remindersAllowed = true
    var minutesBefore: Int = UserDefaults.standard.object(forKey: "minutesBefore") as? Int ?? 5 {
        didSet {
            UserDefaults.standard.set(minutesBefore, forKey: "minutesBefore")
            refresh()
        }
    }

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored let notifier = Notifier()
    @ObservationIgnored private let store: TodoStore
    @ObservationIgnored private let reader = CalendarReader()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var failingSince: Date?

    init(store: TodoStore) {
        self.store = store
    }

    var isConnected: Bool { state != .off && state != .denied }

    var needsAttention: Bool {
        switch state {
        case .denied: UserDefaults.standard.bool(forKey: "calendarConnected")
        case .failing: Date.now.timeIntervalSince(failingSince ?? .now) > 1800
        case .off, .connecting, .working: false
        }
    }

    var summary: String {
        switch state {
        case .off: "Not connected"
        case .denied: "Calendar access is off"
        case .connecting: "Connecting"
        case .failing(let problem): problem
        case .working: "Synced " + (lastSuccess?.formatted(date: .omitted, time: .shortened) ?? "")
        }
    }

    func start() {
        notifier.prepare()
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: begin()
        case .notDetermined: state = .off
        default: state = .denied
        }
    }

    func connect() async {
        state = .connecting
        let granted = (try? await reader.requestAccess()) ?? false
        guard granted else {
            state = EKEventStore.authorizationStatus(for: .event) == .notDetermined ? .off : .denied
            return
        }
        await notifier.requestAccess()
        begin()
    }

    func openPrivacySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
        else { return }
        NSWorkspace.shared.open(url)
    }

    func setCalendar(_ calendar: CalendarInfo, shown: Bool) {
        Task {
            try? await store.setCalendar(calendar.id, hidden: !shown)
            refresh()
        }
    }

    func refresh() {
        guard isConnected else { return }
        begin()
    }

    private func begin() {
        UserDefaults.standard.set(true, forKey: "calendarConnected")
        if state != .working { state = .connecting }
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync()
                try? await Task.sleep(for: .seconds(300), tolerance: .seconds(20))
            }
        }
    }

    private func sync() async {
        let now = Date.now
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 2, to: start) ?? start.addingTimeInterval(172_800)
        do {
            let hidden = try await store.hiddenCalendars()
            let found = try await reader.meetings(from: start, to: end, hiding: hidden)
            let calendars = await reader.calendars()
            try await store.applyMeetings(found, from: start, to: end, now: now)
            try await remind(now: now)
            try await store.recordSuccess(.meeting, now: now)
            guard !Task.isCancelled else { return }
            if self.hidden != hidden { self.hidden = hidden }
            if self.calendars != calendars { self.calendars = calendars }
            state = .working
            lastSuccess = now
            failingSince = nil
            onChange?()
            await reader.askForFreshData()
        } catch CalendarError.noAccess {
            state = .denied
            loop?.cancel()
        } catch CalendarError.noCalendars {
            fail("No calendars on this Mac")
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            fail("Calendar couldn't be saved")
        }
    }

    func remind(now: Date = .now) async throws {
        let next = try await store.upcomingMeetings(from: now, to: now.addingTimeInterval(86400))
        await notifier.schedule(next, minutesBefore: minutesBefore > 0 ? minutesBefore : nil, now: now)
        remindersAllowed = await notifier.isAllowed()
    }

    private func fail(_ problem: String) {
        if failingSince == nil { failingSince = .now }
        state = .failing(problem)
        Task { try? await store.recordFailure(.meeting, problem) }
    }
}
