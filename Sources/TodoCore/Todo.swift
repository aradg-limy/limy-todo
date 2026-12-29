import Foundation

public enum Source: String, Sendable, CaseIterable {
    case mine, slack, linear
}

public enum Status: String, Sendable {
    case open, done, removed, snoozed
}

public struct Todo: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let source: Source
    public let title: String
    public let status: Status
    public let snoozedUntil: Date?
    public let createdAt: Date
    public let closedAt: Date?
}

public struct PendingAction: Sendable, Equatable {
    public let todoID: UUID
    public let status: Status
    public let expiresAt: Date
}

public struct Snapshot: Sendable, Equatable {
    public var todos: [Todo]
    public var pending: PendingAction?

    public init(todos: [Todo] = [], pending: PendingAction? = nil) {
        self.todos = todos
        self.pending = pending
    }
}

public enum StoreError: Error, Equatable {
    case timedOut
    case newerDatabase(found: Int, supported: Int)
    case unreadable(String)
}
