import Foundation
import Synchronization

public protocol SlackSocket: Sendable {
    func receive() async throws -> String
    func send(_ text: String) async throws
    func ping(_ onAnswer: @escaping @Sendable () -> Void)
    func close()
}

public final class SlackWebSocket: SlackSocket {
    private let task: URLSessionWebSocketTask

    public init(_ url: URL) {
        task = URLSession.shared.webSocketTask(with: url)
        task.maximumMessageSize = 16 << 20
        task.resume()
    }

    public func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): text
        case .data(let data): String(decoding: data, as: UTF8.self)
        @unknown default: ""
        }
    }

    public func send(_ text: String) async throws { try await task.send(.string(text)) }

    public func ping(_ onAnswer: @escaping @Sendable () -> Void) {
        task.sendPing { if $0 == nil { onAnswer() } }
    }

    public func close() { task.cancel(with: .goingAway, reason: nil) }
}

public struct SlackReaction: Sendable, Equatable {
    public let channel: String
    public let ts: String
    public let emoji: String
    public let person: String
    public let isAdded: Bool
    public let at: Double
}

public struct SlackLive: Sendable {
    public enum Ending: Sendable, Equatable { case refresh, disabled }

    private let socket: any SlackSocket
    private let heartbeat: Duration

    public init(socket: any SlackSocket, heartbeat: Duration = .seconds(30)) {
        self.socket = socket
        self.heartbeat = heartbeat
    }

    public func run(
        onReady: @Sendable () async -> Void,
        onReaction: @Sendable (SlackReaction) async throws -> Void,
        onPost: @Sendable (SlackPost) async throws -> Void = { _ in }
    ) async throws -> Ending {
        let isAnswered = Mutex(true)
        let monitor = Task { [socket, heartbeat] in
            while !Task.isCancelled {
                try await Task.sleep(for: heartbeat)
                guard isAnswered.withLock({ $0 }) else { return socket.close() }
                isAnswered.withLock { $0 = false }
                socket.ping { isAnswered.withLock { $0 = true } }
            }
        }
        defer {
            monitor.cancel()
            socket.close()
        }
        return try await withTaskCancellationHandler {
            while true {
                let text = try await socket.receive()
                try Task.checkCancellation()
                isAnswered.withLock { $0 = true }
                guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(text.utf8))
                else { continue }
                if envelope.type == "hello" { await onReady() }
                if envelope.type == "disconnect" {
                    return envelope.reason == "link_disabled" ? .disabled : .refresh
                }
                guard let id = envelope.envelope_id else { continue }
                if let reaction = envelope.payload?.event?.reaction {
                    do { try await onReaction(reaction) } catch { continue }
                }
                if let post = envelope.payload?.event?.post {
                    do { try await onPost(post) } catch { continue }
                }
                try await socket.send(#"{"envelope_id":"\#(id)"}"#)
            }
        } onCancel: {
            socket.close()
        }
    }

    private struct Envelope: Decodable {
        struct Payload: Decodable { let event: Event? }
        struct Event: Decodable {
            struct Item: Decodable {
                let type: String?
                let channel: String?
                let ts: String?
            }
            let type: String?
            let user: String?
            let emoji: String?
            let item: Item?
            let event_ts: String?
            let post: SlackPost?

            enum CodingKeys: String, CodingKey {
                case type, user, item, event_ts
                case emoji = "reaction"
            }

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                type = try? values.decodeIfPresent(String.self, forKey: .type)
                user = try? values.decodeIfPresent(String.self, forKey: .user)
                emoji = try? values.decodeIfPresent(String.self, forKey: .emoji)
                item = try? values.decodeIfPresent(Item.self, forKey: .item)
                event_ts = try? values.decodeIfPresent(String.self, forKey: .event_ts)
                post = type == "message" ? try? SlackPost(from: decoder) : nil
            }

            var reaction: SlackReaction? {
                guard type == "reaction_added" || type == "reaction_removed", item?.type == "message",
                    let user, let emoji, let channel = item?.channel, let ts = item?.ts,
                    let at = event_ts.flatMap(Double.init)
                else { return nil }
                return SlackReaction(
                    channel: channel, ts: ts, emoji: emoji, person: user,
                    isAdded: type == "reaction_added", at: at)
            }
        }
        let type: String?
        let envelope_id: String?
        let reason: String?
        let payload: Payload?

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            type = try values.decodeIfPresent(String.self, forKey: .type)
            envelope_id = try values.decodeIfPresent(String.self, forKey: .envelope_id)
            reason = try? values.decodeIfPresent(String.self, forKey: .reason)
            payload = try? values.decodeIfPresent(Payload.self, forKey: .payload)
        }

        enum Key: String, CodingKey { case type, envelope_id, reason, payload }
    }
}
