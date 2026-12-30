import Foundation
import Observation
import TodoCore

@Observable
final class LinearConnector {
    enum State: Equatable {
        case off, needsKeychain, connecting, badKey, working
        case failing(String)
    }

    private(set) var state = State.off
    private(set) var lastSuccess: Date?
    private(set) var failingSince: SuspendingClock.Instant? { didSet { if failingSince == nil { isOverdue = false } } }
    private(set) var isOverdue = false
    private(set) var connectProblem: String?
    var keyDraft = ""

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onTrouble: ((String) -> Void)?
    @ObservationIgnored var onRefusal: ((Refusal) -> Void)?
    @ObservationIgnored private var hasWarned = false
    @ObservationIgnored private let store: TodoStore
    @ObservationIgnored private let vault: Vault
    @ObservationIgnored private var key: String?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    @ObservationIgnored private var pokes = 0
    @ObservationIgnored private var nextRun = Date.distantPast
    @ObservationIgnored private var blockedUntil = Date.distantPast
    @ObservationIgnored private let transport: LinearClient.Transport
    private static let interval = 60.0

    init(
        store: TodoStore, vault: Vault,
        transport: @escaping LinearClient.Transport = LinearClient.network
    ) {
        self.store = store
        self.vault = vault
        self.transport = transport
    }

    var isConnected: Bool { state != .off && state != .needsKeychain && key != nil }

    var needsAttention: Bool {
        switch state {
        case .needsKeychain, .badKey: true
        case .failing: isOverdue
        case .off, .connecting, .working: false
        }
    }

    var summary: String {
        switch state {
        case .off: "Not connected"
        case .needsKeychain: "Needs Keychain access"
        case .connecting: "Connecting"
        case .badKey: "Linear refused the key"
        case .failing(let problem): problem
        case .working:
            "Synced " + (lastSuccess?.formatted(date: .omitted, time: .shortened) ?? "")
        }
    }

    func start() async {
        do {
            key = try await vault.load().linear
        } catch {
            state = .needsKeychain
            return
        }
        guard let key else {
            state = .off
            return
        }
        state = .connecting
        begin(key: key)
    }

    func connect() async {
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, state != .connecting else { return }
        let before = state
        state = .connecting
        connectProblem = nil
        do {
            _ = try await LinearClient(key: key, transport: transport).viewer()
            try await vault.change { $0.linear = key }
            self.key = key
            keyDraft = ""
            begin(key: key)
        } catch {
            if state == .connecting { state = before }
            connectProblem = switch error {
            case LinearError.unauthorized: "Linear didn't accept this key."
            case is KeychainError: "The key couldn't be saved in the Keychain."
            default: "Linear couldn't be reached. Try again."
            }
        }
    }

    func disconnect() async {
        let running = loop
        running?.cancel()
        await running?.value
        connectProblem = nil
        do {
            try await store.forgetLinear()
            try await vault.change { $0.linear = nil }
            key = nil
            state = .off
            lastSuccess = nil
            failingSince = nil
        } catch {
            connectProblem = "Couldn't disconnect fully. Try again."
            if let key { begin(key: key) }
        }
        onChange?()
    }

    func sync() {
        if state == .badKey, let key { return begin(key: key) }
        nextRun = .now
        changed()
    }

    func changed() {
        pokes += 1
        sleeper?.cancel()
    }

    func stop() async {
        loop?.cancel()
        await loop?.value
    }

    func begin(key: String) {
        let previous = loop
        previous?.cancel()
        sleeper?.cancel()
        nextRun = .now
        blockedUntil = .distantPast
        let job = LinearSync(client: LinearClient(key: key, transport: transport), store: store)
        loop = Task { [weak self] in
            await previous?.value
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                let seen = self.pokes
                guard await self.step(job, &failures) else { return }
                await self.rest(since: seen)
            }
        }
    }

    private func step(_ job: LinearSync, _ failures: inout Int) async -> Bool {
        guard Date.now >= blockedUntil else { return true }
        let isFull = Date.now >= nextRun
        if isFull { nextRun = .distantFuture }
        var pause = Self.interval
        do {
            try await job.sendChanges { [weak self] in await self?.refused($0) }
            if isFull {
                try await job.run()
                try await succeeded()
            } else {
                onChange?()
            }
            failures = 0
        } catch is CancellationError {
            return false
        } catch LinearError.unauthorized {
            state = .badKey
            failed("Linear refused the key")
            return false
        } catch LinearError.rateLimited(let seconds) {
            pause = seconds
            blockedUntil = .now.addingTimeInterval(seconds)
        } catch {
            guard !Task.isCancelled else { return false }
            failures += 1
            pause = min(15 * pow(2, Double(min(failures, 6))), 600)
            blockedUntil = .now.addingTimeInterval(min(pause, 30))
            if error is LinearError || error is URLError {
                state = .failing("Linear can't be reached")
                failed("Linear can't be reached")
            }
        }
        nextRun = min(nextRun, .now.addingTimeInterval(pause))
        return true
    }

    private func refused(_ refusal: Refusal) {
        onRefusal?(refusal)
        onChange?()
    }

    private func rest(since seen: Int) async {
        let due = (try? await store.nextLinearChange()) ?? nil
        let next = max(min(nextRun, due ?? .distantFuture), blockedUntil)
        let wait = max(next.timeIntervalSinceNow, 0.2)
        guard !Task.isCancelled, seen == pokes else { return }
        let nap = Task { _ = try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(min(wait / 10, 5))) }
        sleeper = nap
        await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
    }

    private func succeeded() async throws {
        state = .working
        lastSuccess = .now
        failingSince = nil
        hasWarned = false
        onChange?()
        try await store.recordSuccess(.linear)
    }

    private func failed(_ problem: String) {
        if failingSince == nil { failingSince = .now }
        if let failingSince, failingSince.duration(to: .now) > .seconds(1800) { isOverdue = true }
        if needsAttention, !hasWarned {
            hasWarned = true
            onTrouble?(problem)
        }
        Task { try? await store.recordFailure(.linear, problem) }
    }
}
