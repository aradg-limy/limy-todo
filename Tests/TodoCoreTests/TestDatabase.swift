import Foundation
import Logging
import PostgresNIO
@testable import TodoCore

actor Turnstile {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ size: Int) { free = size }

    func enter() async {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
    }

    func leave() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}

struct TestDatabase {
    private static let turnstile = Turnstile(12)
    static let socket = ProcessInfo.processInfo.environment["TODOBAR_TEST_SOCKET"] ?? "/nonexistent"
    let name = "t_" + UUID().uuidString.replacing("-", with: "").lowercased()

    func admin(_ sql: String, database: String = "postgres") async throws {
        let logger = Logger(label: "test")
        let connection = try await PostgresConnection.connect(
            configuration: .init(
                unixSocketPath: Self.socket, username: NSUserName(), password: nil, database: database),
            id: 1, logger: logger)
        do {
            try await connection.query(PostgresQuery(unsafeSQL: sql), logger: logger)
            try await connection.close()
        } catch {
            try? await connection.close()
            throw error
        }
    }

    static func with(_ body: (TodoStore, TestDatabase) async throws -> Void) async throws {
        await turnstile.enter()
        do {
            try await run(body)
        } catch {
            await turnstile.leave()
            throw error
        }
        await turnstile.leave()
    }

    private static func run(_ body: (TodoStore, TestDatabase) async throws -> Void) async throws {
        let database = TestDatabase()
        try await database.admin("create database \(database.name)")
        let store = TodoStore(socketPath: socket, database: database.name)
        do {
            try await store.migrate()
            try await body(store, database)
        } catch {
            await store.close()
            try? await database.admin("drop database \(database.name) with (force)")
            throw error
        }
        await store.close()
        try await database.admin("drop database \(database.name) with (force)")
    }
}
