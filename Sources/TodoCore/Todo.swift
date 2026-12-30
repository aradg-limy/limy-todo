import Foundation

public enum Source: String, Sendable, CaseIterable {
    case mine, slack, linear, meeting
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
    public let meeting: MeetingInfo?
    public let message: MessageInfo?

    public var isWaiting: Bool { issue?.isWaiting == true || message?.isWaiting == true }
    public var problem: String? { issue?.problem ?? message?.problem }

    public init(
        id: UUID, source: Source, title: String, status: Status, snoozedUntil: Date?,
        createdAt: Date, closedAt: Date?, planned: Bool = false,
        issue: IssueInfo? = nil, meeting: MeetingInfo? = nil, message: MessageInfo? = nil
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
        self.meeting = meeting
        self.message = message
    }
}

public struct MessageInfo: Sendable, Equatable {
    public let author: String?
    public let place: String?
    public let permalink: String?
    public let isSlackTodo: Bool
    public let isWaiting: Bool
    public let problem: String?
    public let isAsk: Bool
    public let hasReplied: Bool
    public let isIgnored: Bool
    public let due: Date?

    public init(
        author: String?, place: String?, permalink: String?, isSlackTodo: Bool = false,
        isWaiting: Bool = false, problem: String? = nil, isAsk: Bool = false, hasReplied: Bool = false,
        isIgnored: Bool = false, due: Date? = nil
    ) {
        self.author = author
        self.place = place
        self.permalink = permalink
        self.isSlackTodo = isSlackTodo
        self.isWaiting = isWaiting
        self.problem = problem
        self.isAsk = isAsk
        self.hasReplied = hasReplied
        self.isIgnored = isIgnored
        self.due = due
    }
}

public struct Refusal: Sendable, Equatable {
    public let title: String
    public let reason: String
}

public struct MeetingInfo: Sendable, Equatable {
    public let key: String
    public let startsAt: Date
    public let endsAt: Date
    public let joinURL: String?
    public let answered: Bool

    public init(key: String, startsAt: Date, endsAt: Date, joinURL: String?, answered: Bool) {
        self.key = key
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.joinURL = joinURL
        self.answered = answered
    }
}

public struct IssueInfo: Sendable, Equatable {
    public let identifier: String
    public let url: String
    public let stateName: String
    public let stateType: String
    public let priority: Int
    public let hasCycle: Bool
    public let assignedToMe: Bool
    public let assigneeName: String?
    public let isWaiting: Bool
    public let problem: String?

    public init(
        identifier: String, url: String, stateName: String, stateType: String, priority: Int,
        hasCycle: Bool = false, assignedToMe: Bool = true, assigneeName: String? = nil,
        isWaiting: Bool = false, problem: String? = nil
    ) {
        self.identifier = identifier
        self.url = url
        self.stateName = stateName
        self.stateType = stateType
        self.priority = priority
        self.hasCycle = hasCycle
        self.assignedToMe = assignedToMe
        self.assigneeName = assigneeName
        self.isWaiting = isWaiting
        self.problem = problem
    }

    public var isActive: Bool { stateType != "backlog" && stateType != "triage" }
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
