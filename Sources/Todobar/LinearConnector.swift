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
    @ObservationIgnored private var hasWarned = false
    @ObservationIgnored private let store: TodoStore
    @ObservationIgnored private var secrets = Secrets()
    @ObservationIgnored private var loop: Task<Void, Never>?

    init(store: TodoStore) {
        self.store = store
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
        guard secrets.linear != nil else {
            state = .off
            return
        }
        state = .connecting
        sync()
    }

    func connect() async {
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, state != .connecting else { return }
        let before = state
        state = .connecting
        connectProblem = nil
        do {
            _ = try await LinearClient(key: key).viewer()
            var updated = secrets
            updated.linear = key
            try await Keychain.save(updated)
            secrets = updated
            keyDraft = ""
            sync()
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
        }
        onChange?()
    }

    func sync() {
        guard let key = secrets.linear else { return }
        loop?.cancel()
        let job = LinearSync(client: LinearClient(key: key), store: store)
        loop = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                var pause = 60.0
                do {
                    try await job.run()
                    try await self?.succeeded()
                    failures = 0
                } catch is CancellationError {
                    return
                } catch LinearError.unauthorized {
                    self?.state = .badKey
                    self?.failed("Linear refused the key")
                    return
                } catch LinearError.rateLimited(let seconds) {
                    pause = seconds
                } catch {
                    guard !Task.isCancelled else { return }
                    failures += 1
                    pause = min(15 * pow(2, Double(min(failures, 6))), 600)
                    if error is LinearError || error is URLError {
                        self?.state = .failing("Linear can't be reached")
                        self?.failed("Linear can't be reached")
                    }
                }
                try? await Task.sleep(for: .seconds(pause), tolerance: .seconds(5))
            }
        }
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
