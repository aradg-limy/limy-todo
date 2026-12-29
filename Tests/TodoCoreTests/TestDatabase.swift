import Foundation
import Logging
import PostgresNIO
@testable import TodoCore

struct TestDatabase {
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
