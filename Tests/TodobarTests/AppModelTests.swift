import Foundation
import Logging
import PostgresNIO
import Testing
import TodoCore
@testable import Todobar

@Suite(.serialized) struct AppModelTests {
    static let socket = ProcessInfo.processInfo.environment["TODOBAR_TEST_SOCKET"] ?? "/nonexistent"

    func admin(_ sql: String) async throws {
        let logger = Logger(label: "test")
        let connection = try await PostgresConnection.connect(
            configuration: .init(
                unixSocketPath: Self.socket, username: NSUserName(), password: nil, database: "postgres"),
            id: 1, logger: logger)
        try await connection.query(PostgresQuery(unsafeSQL: sql), logger: logger)
        try await connection.close()
    }

    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<150 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    func with(
        _ transport: @escaping LinearClient.Transport = LinearClient.network,
        _ openSocket: @escaping SlackConnector.OpenSocket = { SlackWebSocket($0) },
        _ vault: Vault = SavedSecrets(Secrets()).vault,
        _ detector: any RequestDetector = NoDetector(),
        _ body: (AppModel, String) async throws -> Void
    ) async throws {
        let name = "m_" + UUID().uuidString.replacing("-", with: "").lowercased()
        try await admin("create database \(name)")
        let store = TodoStore(socketPath: Self.socket, database: name, timeout: .seconds(1))
        let model = AppModel(store: store, vault: vault, transport: transport, openSocket: openSocket, detector: detector)
        model.start()
        #expect(await eventually { model.connection == .ready })
        do { try await body(model, name) } catch {
            await store.close()
            throw error
        }
        model.stop()
        await store.close()
        try await admin("drop database \(name) with (force)")
    }

    @Test func pressingReturnTwiceAddsOneTodo() async throws {
        try await with { model, _ in
            model.draft = "Pay rent"
            model.add()
            model.add()
            #expect(await eventually { model.open.count == 1 && model.draft.isEmpty })
            try await Task.sleep(for: .milliseconds(300))
            #expect(model.open.count == 1)
        }
    }

    @Test func quickActionsApplyInOrder() async throws {
        try await with { model, _ in
            model.draft = "Task"
            model.add()
            #expect(await eventually { model.open.count == 1 })
            let todo = try #require(model.open.first)
            model.toggle(todo)
            model.remove(todo)
            #expect(await eventually { model.removed.count == 1 })
            model.undo()
            #expect(await eventually { model.done.count == 1 && model.removed.isEmpty })
        }
    }

    @Test func recoversAfterTheDatabaseGoesAway() async throws {
        try await with { model, name in
            try await admin("alter database \(name) allow_connections false")
            try await admin(
                "select pg_terminate_backend(pid) from pg_stat_activity where datname = '\(name)'")
            model.draft = "Keep this text"
            model.add()
            #expect(await eventually { model.actionError != nil })
            #expect(model.draft == "Keep this text")
            #expect(await eventually { model.isUnavailable })
            try await admin("alter database \(name) allow_connections true")
            #expect(await eventually { model.connection == .ready })
            model.add()
            #expect(await eventually { model.open.count == 1 && model.actionError == nil })
        }
    }
}
