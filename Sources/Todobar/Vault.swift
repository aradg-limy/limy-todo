import Foundation

final class Vault {
    typealias Load = @Sendable () async throws -> Secrets
    typealias Save = @Sendable (Secrets) async throws -> Void

    private let read: Load
    private let write: Save
    private var secrets: Secrets?
    private var loading: Task<Secrets, any Error>?
    private var last: Task<Void, Never>?

    init(
        read: @escaping Load = { try await Keychain.load() },
        write: @escaping Save = { try await Keychain.save($0) }
    ) {
        self.read = read
        self.write = write
    }

    func load() async throws -> Secrets {
        if let secrets { return secrets }
        let task = loading ?? Task { [read] in try await read() }
        loading = task
        defer { loading = nil }
        let found = try await task.value
        if let secrets { return secrets }
        secrets = found
        return found
    }

    func change(_ edit: @escaping (inout Secrets) -> Void) async throws {
        let previous = last
        let task = Task {
            await previous?.value
            var updated = try await read()
            edit(&updated)
            try await write(updated)
            secrets = updated
        }
        last = Task { _ = try? await task.value }
        try await task.value
    }
}
