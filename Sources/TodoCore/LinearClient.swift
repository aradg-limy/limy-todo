import Foundation

public struct LinearIssue: Sendable, Equatable, Codable {
    public struct State: Sendable, Equatable, Codable {
        public let id: String
        public let name: String
        public let type: String
    }
    public struct Reference: Sendable, Equatable, Codable {
        public let id: String
    }
    public struct Person: Sendable, Equatable, Codable {
        public let id: String
        public let name: String?
    }
    public struct Cycle: Sendable, Equatable, Codable {
        public let id: String
        public let isActive: Bool
    }

    public let id: String
    public let identifier: String
    public let title: String
    public let url: String
    public let priority: Int
    public let state: State
    public let team: Reference
    public let assignee: Person?
    public let creator: Reference?
    public let cycle: Cycle?
    public let trashed: Bool?
    public let archivedAt: String?
    public let completedAt: String?

    func belongs(to user: String) -> Bool {
        assignee?.id == user || creator?.id == user
    }

    func isInScope(for user: String) -> Bool {
        cycle == nil ? belongs(to: user) : cycle?.isActive == true && assignee?.id == user
    }
}

public enum LinearError: Error, Equatable {
    case unauthorized
    case rateLimited(seconds: Double)
    case rejected(String)
    case unexpectedAnswer
}

public struct LinearClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public struct Viewer: Sendable, Equatable, Decodable {
        public let id: String
        public let name: String
    }

    private let key: String
    private let transport: Transport

    public init(key: String, transport: @escaping Transport = LinearClient.network) {
        self.key = key
        self.transport = transport
    }

    public static let network: Transport = { request in
        try await URLSession.shared.data(for: request)
    }

    private static let fields = """
        fragment F on Issue {
          id identifier title url priority trashed archivedAt completedAt
          assignee { id name } creator { id } cycle { id isActive } state { id name type } team { id }
        }
        """

    public func viewer() async throws -> Viewer {
        struct Answer: Decodable { let viewer: Viewer }
        return try await send("query Me { viewer { id name } }", Answer.self).viewer
    }

    public func openIssues() async throws -> [LinearIssue] {
        let query = """
            query Open($after: String) {
              issues(first: 100, after: $after, orderBy: updatedAt, filter: {
                state: { type: { nin: ["completed", "canceled", "duplicate"] } },
                or: [
                  { assignee: { isMe: { eq: true } }, cycle: { isActive: { eq: true } } },
                  { assignee: { isMe: { eq: true } }, cycle: { null: true } },
                  { creator: { isMe: { eq: true } }, cycle: { null: true } }
                ]
              }) { nodes { ...F } pageInfo { hasNextPage endCursor } }
            }
            \(Self.fields)
            """
        var found: [LinearIssue] = []
        var after: String?
        for _ in 0..<50 {
            let page = try await send(query, ["after": after], Page.self).issues
            found += page.nodes
            guard page.pageInfo.hasNextPage else {
                var seen = Set<String>()
                return found.filter { seen.insert($0.id).inserted }
            }
            guard let next = page.pageInfo.endCursor, next != after else {
                throw LinearError.unexpectedAnswer
            }
            after = next
        }
        throw LinearError.unexpectedAnswer
    }

    public func issues(ids: [String]) async throws -> [LinearIssue] {
        let query = """
            query Missing($ids: [ID!]!) {
              issues(first: 100, includeArchived: true, filter: { id: { in: $ids } }) {
                nodes { ...F } pageInfo { hasNextPage endCursor }
              }
            }
            \(Self.fields)
            """
        var found: [LinearIssue] = []
        for start in stride(from: 0, to: ids.count, by: 100) {
            let part = Array(ids[start..<min(start + 100, ids.count)])
            found += try await send(query, ["ids": part], Page.self).issues.nodes
        }
        return found
    }

    private struct Page: Decodable {
        struct Issues: Decodable {
            struct Info: Decodable {
                let hasNextPage: Bool
                let endCursor: String?
            }
            let nodes: [LinearIssue]
            let pageInfo: Info
        }
        let issues: Issues
    }

    private struct Envelope<Value: Decodable>: Decodable {
        struct Problem: Decodable {
            struct Extensions: Decodable { let code: String? }
            let message: String
            let extensions: Extensions?
        }
        let data: Value?
        let errors: [Problem]?
    }

    private struct NoVariables: Encodable {}

    private struct Body<Variables: Encodable>: Encodable {
        let query: String
        let variables: Variables
    }

    private func send<Value: Decodable>(_ query: String, _ type: Value.Type) async throws -> Value {
        try await send(query, NoVariables(), type)
    }

    private func send<Variables: Encodable, Value: Decodable>(
        _ query: String, _ variables: Variables, _ type: Value.Type
    ) async throws -> Value {
        var request = URLRequest(url: URL(string: "https://api.linear.app/graphql")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue(key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Body(query: query, variables: variables))
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw LinearError.unexpectedAnswer }
        if http.statusCode == 401 { throw LinearError.unauthorized }
        let answer = try? JSONDecoder().decode(Envelope<Value>.self, from: data)
        if let problem = answer?.errors?.first {
            switch problem.extensions?.code {
            case "AUTHENTICATION_ERROR": throw LinearError.unauthorized
            case "RATELIMITED": throw LinearError.rateLimited(seconds: Self.wait(http))
            default: throw LinearError.rejected(problem.message)
            }
        }
        if http.statusCode == 429 { throw LinearError.rateLimited(seconds: Self.wait(http)) }
        guard http.statusCode == 200, let value = answer?.data else { throw LinearError.unexpectedAnswer }
        return value
    }

    private static func wait(_ response: HTTPURLResponse) -> Double {
        let header = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
        return min(max(header ?? 300, 60), 3600)
    }
}
