import AppKit
import Foundation
import TodoCore
import UserNotifications

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let isAvailable = Bundle.main.bundleIdentifier != nil
    private static let prefix = "meeting-"

    var onOpen: (() -> Void)?
    var onAsk: ((UUID, _ isDone: Bool) -> Void)?
    private lazy var center = UNUserNotificationCenter.current()

    func prepare() {
        guard Self.isAvailable else { return }
        let join = UNNotificationAction(identifier: "join", title: "Join")
        let done = UNNotificationAction(identifier: "done", title: "Done")
        let hide = UNNotificationAction(identifier: "hide", title: "Not relevant")
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "meeting-link", actions: [join], intentIdentifiers: []),
            UNNotificationCategory(identifier: "ask", actions: [done, hide], intentIdentifiers: []),
        ])
        center.delegate = self
    }

    func requestAccess() async {
        guard Self.isAvailable else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    func isAllowed() async -> Bool {
        guard Self.isAvailable else { return false }
        return await center.notificationSettings().authorizationStatus == .authorized
    }

    func schedule(_ meetings: [Meeting], minutesBefore: Int?, now: Date = .now) async {
        guard Self.isAvailable else { return }
        let wanted = minutesBefore.map { Reminder.plan(meetings, minutesBefore: $0, now: now) } ?? []
        let ids = Set(wanted.map { Self.prefix + $0.key })
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        center.removePendingNotificationRequests(
            withIdentifiers: pending.filter { $0.hasPrefix(Self.prefix) && !ids.contains($0) })
        let current = Set(meetings.map { Self.prefix + $0.key })
        let delivered = await center.deliveredNotifications().map(\.request.identifier)
        center.removeDeliveredNotifications(
            withIdentifiers: delivered.filter { $0.hasPrefix(Self.prefix) && !current.contains($0) })
        for reminder in wanted {
            let content = UNMutableNotificationContent()
            content.title = reminder.title
            content.body = reminder.body
            content.sound = .default
            if let link = reminder.joinURL {
                content.categoryIdentifier = "meeting-link"
                content.userInfo = ["join": link]
            }
            let parts = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute, .second], from: reminder.date)
            try? await center.add(UNNotificationRequest(
                identifier: Self.prefix + reminder.key, content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
        }
    }

    func trouble(_ source: String, _ text: String) {
        guard Self.isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(source) stopped syncing"
        content.body = text
        center.add(UNNotificationRequest(identifier: "trouble-\(source)", content: content, trigger: nil))
    }

    func asked(_ asks: [NewAsk]) {
        guard Self.isAvailable else { return }
        let requests = AskNotice.plan(asks).map { notice in
            let content = UNMutableNotificationContent()
            content.title = notice.title
            content.body = notice.body
            content.sound = .default
            if let todo = notice.todo {
                content.categoryIdentifier = "ask"
                content.userInfo = ["todo": todo.uuidString]
            }
            return UNNotificationRequest(
                identifier: "ask-\(notice.todo?.uuidString ?? "many")", content: content, trigger: nil)
        }
        guard !requests.isEmpty else { return }
        Task {
            await requestAccess()
            for request in requests { try? await center.add(request) }
        }
    }

    func refused(_ refusal: Refusal) {
        guard Self.isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = refusal.title
        content.body = refusal.reason
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "refused-\(refusal.title)", content: content, trigger: nil)
        Task {
            await requestAccess()
            try? await center.add(request)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        let link = response.notification.request.content.userInfo["join"] as? String
        let todo = (response.notification.request.content.userInfo["todo"] as? String).flatMap(UUID.init)
        await respond(action, link, todo)
    }

    private func respond(_ action: String, _ link: String?, _ todo: UUID?) {
        if let todo, action == "done" || action == "hide" { onAsk?(todo, action == "done") }
        else if action == "join" { Links.join(link) } else if action != UNNotificationDismissActionIdentifier { onOpen?() }
    }
}

struct AskNotice: Equatable {
    let title: String
    let body: String
    let todo: UUID?

    static func plan(_ asks: [NewAsk]) -> [AskNotice] {
        let urgent = asks.filter(\.isUrgent)
        guard urgent.count <= 3 else {
            return [AskNotice(
                title: "\(urgent.count) new requests on Slack",
                body: urgent.prefix(3).map(\.title).joined(separator: "\n"), todo: nil)]
        }
        return urgent.map {
            AskNotice(title: "\($0.author ?? "Someone") on Slack", body: $0.title, todo: $0.todo)
        }
    }
}

enum Links {
    static func slack(_ link: String) {
        guard let url = URL(string: link), url.scheme == "https",
            url.host()?.hasSuffix(".slack.com") == true
        else { return }
        NSWorkspace.shared.open(url)
    }

    static func join(_ link: String?) {
        guard let link, let url = URL(string: link), MeetingLink.isAllowed(url) else { return }
        NSWorkspace.shared.open(url)
    }
}

struct Reminder: Equatable {
    let key: String
    let title: String
    let body: String
    let joinURL: String?
    let date: Date

    static func plan(_ meetings: [Meeting], minutesBefore: Int, now: Date) -> [Reminder] {
        meetings.prefix(40).compactMap { meeting in
            let date = meeting.startsAt.addingTimeInterval(Double(-minutesBefore * 60))
            guard date > now.addingTimeInterval(1) else { return nil }
            let start = meeting.startsAt.formatted(date: .omitted, time: .shortened)
            let end = meeting.endsAt.formatted(date: .omitted, time: .shortened)
            return Reminder(
                key: meeting.key, title: "\(start) \(meeting.title)", body: "Until \(end)",
                joinURL: meeting.joinURL, date: date)
        }
    }
}
