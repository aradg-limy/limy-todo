import Foundation
import Observation
import TodoCore

struct SaveEmoji: Identifiable, Hashable {
    let id: String
    let symbol: String

    static let choices = [
        SaveEmoji(id: "pushpin", symbol: "📌"), SaveEmoji(id: "bookmark", symbol: "🔖"),
        SaveEmoji(id: "memo", symbol: "📝"), SaveEmoji(id: "eyes", symbol: "👀"),
        SaveEmoji(id: "hourglass_flowing_sand", symbol: "⏳"),
    ]
}

@Observable
final class SlackConnector {
    enum State: Equatable {
        case off, needsKeychain, connecting, badKey, working
        case failing(String)
    }

    typealias OpenSocket = @Sendable (URL) -> any SlackSocket

    private(set) var state = State.off
    private(set) var isLive = false
    private(set) var liveProblem: String?
    private(set) var hasTodos = true
    private(set) var workspace: String?
    private(set) var lastSuccess: Date?
    private(set) var failingSince: SuspendingClock.Instant? { didSet { if failingSince == nil { isOverdue = false } } }
    private(set) var isOverdue = false
    private(set) var needsAppToken = false
    private(set) var connectProblem: String?
    var userDraft = ""
    var appDraft = ""
    var emoji = UserDefaults.standard.string(forKey: "saveEmoji") ?? SaveEmoji.choices[0].id {
        didSet {
            guard emoji != oldValue else { return }
            UserDefaults.standard.set(emoji, forKey: "saveEmoji")
            nextScan = .now
            changed()
        }
    }

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onTrouble: ((String) -> Void)?
    @ObservationIgnored var onRefusal: ((Refusal) -> Void)?
    @ObservationIgnored var patience = 1800.0
    @ObservationIgnored private var hasWarned = false
    @ObservationIgnored private let store: TodoStore
    @ObservationIgnored private let vault: Vault
    @ObservationIgnored private let transport: SlackClient.Transport
    @ObservationIgnored private let openSocket: OpenSocket
    @ObservationIgnored private var tokens: SlackTokens?
    @ObservationIgnored private var identity: SlackIdentity?
    @ObservationIgnored let finder: RequestFinder
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    @ObservationIgnored private var pokes = 0
    @ObservationIgnored private var nextTodos = Date.distantPast
    @ObservationIgnored private var nextScan = Date.distantPast
    @ObservationIgnored private var blockedUntil = Date.distantPast

    init(
        store: TodoStore, vault: Vault, transport: @escaping SlackClient.Transport = LinearClient.network,
        openSocket: @escaping OpenSocket = { SlackWebSocket($0) },
        detector: any RequestDetector = NoDetector()
    ) {
        self.store = store
        self.vault = vault
        self.transport = transport
        self.openSocket = openSocket
        finder = RequestFinder(store: store, detector: detector)
    }

    var isConnected: Bool { tokens != nil && state != .off && state != .needsKeychain }

    var needsAttention: Bool {
        switch state {
        case .needsKeychain, .badKey: true
        case .failing: isOverdue
        case .working: liveProblem != nil
        case .off, .connecting: false
        }
    }

    var summary: String {
        switch state {
        case .off: "Not connected"
        case .needsKeychain: "Needs Keychain access"
        case .connecting: "Connecting"
        case .badKey: "Slack refused the user token"
        case .failing(let problem): problem
        case .working:
            liveProblem ?? "Synced "
                + (lastSuccess?.formatted(date: .omitted, time: .shortened) ?? "")
        }
    }

    func start() async {
        do {
            tokens = try await vault.load().slack
        } catch {
            state = .needsKeychain
            return
        }
        guard let tokens else {
            state = .off
            return
        }
        begin(tokens)
    }

    var needsOnlyAppToken: Bool { needsAppToken && tokens != nil && state != .badKey }

    func connect() async {
        guard state != .connecting else { return }
        let user = userDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = SlackTokens(
            user: user.isEmpty && needsOnlyAppToken ? tokens?.user ?? "" : user,
            app: appDraft.trimmingCharacters(in: .whitespacesAndNewlines))
        guard new.user.hasPrefix("xoxp-"), new.app.hasPrefix("xapp-") else {
            connectProblem = needsOnlyAppToken ? "The app token starts with xapp-."
                : "The user token starts with xoxp- and the app token with xapp-."
            return
        }
        let before = state
        state = .connecting
        connectProblem = nil
        let client = SlackClient(tokens: new, transport: transport)
        do {
            do { _ = try await client.identity() } catch SlackError.unauthorized {
                throw ConnectError.refused("Slack didn't accept the user token.")
            }
            do {
                _ = try await client.socketAddress()
            } catch let error as SlackError where error.isTokenRefusal {
                throw ConnectError.refused("Slack didn't accept the app token.")
            }
            try await vault.change { $0.slack = new }
            tokens = new
            userDraft = ""
            appDraft = ""
            begin(new)
        } catch {
            if state == .connecting { state = before }
            connectProblem = switch error {
            case ConnectError.refused(let reason): reason
            case is KeychainError: "The tokens couldn't be saved in the Keychain."
            default: "Slack couldn't be reached. Try again."
            }
        }
    }

    func disconnect() async {
        await stop()
        connectProblem = nil
        do {
            try await store.forgetSlack()
            try await vault.change { $0.slack = nil }
            tokens = nil
            finder.reset()
            state = .off
            lastSuccess = nil
            failingSince = nil
            liveProblem = nil
            needsAppToken = false
            workspace = nil
        } catch {
            connectProblem = "Couldn't disconnect fully. Try again."
            if let tokens { begin(tokens) }
        }
        onChange?()
    }

    func stop() async {
        loop?.cancel()
        listener?.cancel()
        await loop?.value
        await listener?.value
        await finder.stop()
        isLive = false
    }

    func sync() {
        guard let tokens else { return }
        if state == .badKey { return begin(tokens) }
        nextTodos = .now
        nextScan = .now
        if let identity { listen(SlackClient(tokens: tokens, transport: transport), me: identity.user_id) }
        changed()
    }

    func changed() {
        pokes += 1
        sleeper?.cancel()
    }

    func begin(_ tokens: SlackTokens) {
        let previous = loop
        previous?.cancel()
        listener?.cancel()
        sleeper?.cancel()
        self.tokens = tokens
        state = .connecting
        isLive = false
        liveProblem = nil
        needsAppToken = false
        identity = nil
        nextTodos = .distantPast
        nextScan = .distantPast
        blockedUntil = .distantPast
        let client = SlackClient(tokens: tokens, transport: transport)
        loop = Task { [weak self] in
            await previous?.value
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                let seen = self.pokes
                guard await self.step(client, &failures) else { return }
                await self.rest(since: seen)
            }
        }
    }

    private func step(_ client: SlackClient, _ failures: inout Int) async -> Bool {
        guard Date.now >= blockedUntil else { return true }
        var problem = "Slack can't be reached"
        do {
            let me = try await signIn(client)
            let job = SlackSync(client: client, store: store, me: me)
            try await job.sendChanges { [weak self] in await self?.refused($0) }
            try await job.addMarkedMessages()
            var trouble: SlackError?
            var isChecked = false
            if Date.now >= nextTodos {
                nextTodos = .distantFuture
                do {
                    hasTodos = try await job.syncTodos()
                    nextTodos = min(nextTodos, .now.addingTimeInterval(hasTodos ? 60 : 3600))
                    isChecked = true
                } catch let error as SlackError where error.isAboutOneMethod {
                    trouble = error
                }
            }
            if Date.now >= nextScan {
                nextScan = .distantFuture
                try await job.scanMarks(emoji)
                nextScan = min(nextScan, .now.addingTimeInterval(isLive ? 600 : 120))
                isChecked = true
            }
            if let trouble {
                problem = "Slack's to-do list can't be loaded"
                throw trouble
            }
            failures = 0
            onChange?()
            guard isChecked else { return true }
            state = .working
            lastSuccess = .now
            failingSince = nil
            hasWarned = false
            try await store.recordSuccess(.slack)
        } catch is CancellationError {
            return false
        } catch SlackError.unauthorized {
            state = .badKey
            failed("Slack refused the user token")
            listener?.cancel()
            await finder.stop()
            return false
        } catch SlackError.rateLimited(let seconds) {
            retry(after: seconds)
            onChange?()
        } catch {
            guard !Task.isCancelled else { return false }
            failures += 1
            retry(after: failures == 1 ? 15 : 30)
            onChange?()
            if error is SlackError || error is URLError {
                if error as? SlackError == .failed("missing_scope") {
                    problem = "The Slack token is missing a permission"
                }
                state = .failing(problem)
                failed(problem)
            }
        }
        return true
    }

    private func signIn(_ client: SlackClient) async throws -> String {
        if let identity { return identity.user_id }
        let found = try await client.identity()
        identity = found
        workspace = found.team
        finder.attach(client, me: found.user_id)
        listen(client, me: found.user_id)
        return found.user_id
    }

    private func retry(after seconds: Double) {
        blockedUntil = .now.addingTimeInterval(seconds)
        nextTodos = min(nextTodos, blockedUntil)
        if nextScan == .distantFuture { nextScan = blockedUntil }
    }

    private func rest(since seen: Int) async {
        let due = (try? await store.nextSlackChange()) ?? nil
        let next = max(min(nextTodos, nextScan, due ?? .distantFuture), blockedUntil)
        let wait = max(next.timeIntervalSinceNow, 0.2)
        guard !Task.isCancelled, seen == pokes else { return }
        let nap = Task { _ = try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(min(wait / 10, 5))) }
        sleeper = nap
        await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
    }

    private func listen(_ client: SlackClient, me: String) {
        let previous = listener
        previous?.cancel()
        let openSocket = openSocket
        listener = Task { [weak self] in
            await previous?.value
            var failures = 0
            while !Task.isCancelled {
                let began = Date.now
                var wait = 1.0
                do {
                    let socket = openSocket(try await client.socketAddress())
                    let ending = try await SlackLive(socket: socket).run(
                        onReady: { [weak self] in await self?.ready() },
                        onReaction: { [weak self] in try await self?.received($0, me: me) },
                        onPost: { [weak self] in try await self?.finder.received($0) })
                    if ending == .disabled {
                        self?.liveProblem = "Socket Mode is off in your Slack app"
                        wait = 300
                    }
                } catch let error as SlackError where error.isTokenRefusal {
                    self?.liveProblem = "Slack refused the app token"
                    self?.needsAppToken = true
                    wait = 300
                } catch SlackError.rateLimited(let seconds) {
                    wait = seconds
                } catch {}
                self?.isLive = false
                guard !Task.isCancelled else { return }
                failures = Date.now.timeIntervalSince(began) > 60 ? 0 : failures + 1
                wait = max(wait, failures == 0 ? 0 : min(pow(2, Double(failures)), 60))
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    private func ready() {
        isLive = true
        liveProblem = nil
        needsAppToken = false
        nextScan = .now
        changed()
        finder.connected()
    }

    private func received(_ reaction: SlackReaction, me: String) async throws {
        let isChosen = reaction.emoji == emoji
        guard reaction.person == me, isChosen || !reaction.isAdded else { return }
        try await store.record(reaction, onlyIfKnown: !isChosen)
        changed()
    }

    private func refused(_ refusal: Refusal) {
        onRefusal?(refusal)
        onChange?()
    }

    private func failed(_ problem: String) {
        if failingSince == nil { failingSince = .now }
        if let failingSince, failingSince.duration(to: .now) > .seconds(patience) { isOverdue = true }
        if needsAttention, !hasWarned {
            hasWarned = true
            onTrouble?(problem)
        }
        Task { try? await store.recordFailure(.slack, problem) }
    }
}

struct NoDetector: RequestDetector {
    func requests(in question: AskQuestion) async throws -> [AskAnswer] { throw DetectorError.notInstalled }
}

extension SlackError {
    fileprivate var isAboutOneMethod: Bool {
        switch self {
        case .failed, .unexpectedAnswer: true
        case .unauthorized, .rateLimited: false
        }
    }
}

private enum ConnectError: Error {
    case refused(String)
}
