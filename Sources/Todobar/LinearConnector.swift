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
    private(set) var failingSince: Date?
    private(set) var connectProblem: String?
    var keyDraft = ""

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onTrouble: ((String) -> Void)?
    @ObservationIgnored var onRefusal: ((LinearRefusal) -> Void)?
    @ObservationIgnored private var hasWarned = false
    @ObservationIgnored private let store: TodoStore
    @ObservationIgnored private var secrets = Secrets()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    @ObservationIgnored private var pokes = 0
    @ObservationIgnored private var nextRun = Date.distantPast
    @ObservationIgnored private var blockedUntil = Date.distantPast
    @ObservationIgnored private let transport: LinearClient.Transport
    private static let interval = 60.0

    init(store: TodoStore, transport: @escaping LinearClient.Transport = LinearClient.network) {
        self.store = store
        self.transport = transport
    }

    var isConnected: Bool { state != .off && state != .needsKeychain && secrets.linear != nil }

    var needsAttention: Bool {
        switch state {
        case .needsKeychain, .badKey: true
        case .failing: Date.now.timeIntervalSince(failingSince ?? .now) > 1800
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
            secrets = try await Keychain.load()
        } catch {
            state = .needsKeychain
            return
        }
        guard let key = secrets.linear else {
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
            var updated = secrets
            updated.linear = key
            try await Keychain.save(updated)
            secrets = updated
            keyDraft = ""
            begin(key: key)
        } catch {
            state = before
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
        var updated = secrets
        updated.linear = nil
        do {
            try await Keychain.save(updated)
            secrets = updated
            state = .off
            lastSuccess = nil
            failingSince = nil
            try await store.forgetLinear()
        } catch {
            connectProblem = "Couldn't disconnect fully. Try again."
            if let key = secrets.linear { begin(key: key) }
        }
        onChange?()
    }

    func sync() {
        if state == .badKey, let key = secrets.linear { return begin(key: key) }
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
                guard let self, await self.step(job, &failures) else { return }
                await self.rest()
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

    private func refused(_ refusal: LinearRefusal) {
        onRefusal?(refusal)
        onChange?()
    }

    private func rest() async {
        let seen = pokes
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
        if needsAttention, !hasWarned {
            hasWarned = true
            onTrouble?(problem)
        }
        Task { try? await store.recordFailure(.linear, problem) }
    }
}
