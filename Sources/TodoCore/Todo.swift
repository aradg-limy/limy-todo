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
    public let planned: Bool
    public let issue: IssueInfo?

    public init(
        id: UUID, source: Source, title: String, status: Status, snoozedUntil: Date?,
        createdAt: Date, closedAt: Date?, planned: Bool, issue: IssueInfo?
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.status = status
        self.snoozedUntil = snoozedUntil
        self.createdAt = createdAt
        self.closedAt = closedAt
        self.planned = planned
        self.issue = issue
    }
}

public struct IssueInfo: Sendable, Equatable {
    public let identifier: String
    public let url: String
    public let stateName: String
    public let stateType: String
    public let priority: Int

    public init(identifier: String, url: String, stateName: String, stateType: String, priority: Int) {
        self.identifier = identifier
        self.url = url
        self.stateName = stateName
        self.stateType = stateType
        self.priority = priority
    }

    public var isActive: Bool { stateType == "started" || stateType == "unstarted" }
}

public struct PendingAction: Sendable, Equatable {
    public let todoID: UUID
    public let source: Source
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
