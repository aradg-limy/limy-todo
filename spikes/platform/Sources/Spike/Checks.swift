import AppKit
import EventKit
import Foundation
import Logging
import Observation
import PostgresNIO
import Security
import UserNotifications

@MainActor
@Observable
final class Checks: NSObject, UNUserNotificationCenterDelegate {
    var lines: [String] = []

    @ObservationIgnored private let events = EKEventStore()
    @ObservationIgnored private let folder = FileManager.default
        .homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/LimyTodoSpike")

    func record(_ name: String, _ result: String) {
        let line = "\(Date.now.formatted(.iso8601)) \(name): \(result)"
        lines.append(line)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "results.log")
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: file)
        }
    }

    func prepareNotifications() {
        let drop = UNNotificationAction(identifier: "drop", title: "Not relevant")
        let done = UNNotificationAction(identifier: "done", title: "Done")
        let category = UNNotificationCategory(
            identifier: "ask", actions: [drop, done], intentIdentifiers: [])
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories([category])
        center.delegate = self
    }

    func notifications() async {
        let center = UNUserNotificationCenter.current()
        let before = await center.notificationSettings().authorizationStatus.rawValue
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            record("notifications", "status before \(before), granted \(granted)")
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Dana asked you"
            content.body = "Send the Q4 numbers (sample)"
            content.categoryIdentifier = "ask"
            try await center.add(UNNotificationRequest(
                identifier: UUID().uuidString, content: content, trigger: nil))
            record("notifications", "sent")
        } catch {
            record("notifications", "FAILED \(error)")
        }
    }

    func remembered() async {
        let status = await UNUserNotificationCenter.current().notificationSettings()
        record("remembered", "notifications \(status.authorizationStatus.rawValue), alerts \(status.alertSetting.rawValue)")
        let access = EKEventStore.authorizationStatus(for: .event)
        record("remembered", "calendar \(access.rawValue), calendars \(events.calendars(for: .event).count)")
        let started = Date.now
        let code = await Task.detached {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "local.limytodo.spike",
                kSecAttrAccount as String: "sample",
                kSecReturnData as String: true,
            ]
            var found: CFTypeRef?
            return SecItemCopyMatching(query as CFDictionary, &found)
        }.value
        let seconds = Date.now.timeIntervalSince(started).formatted(.number.precision(.fractionLength(1)))
        record("remembered", "keychain \(code) after \(seconds)s")
    }

    func calendar() async {
        let before = EKEventStore.authorizationStatus(for: .event).rawValue
        do {
            let granted = try await events.requestFullAccessToEvents()
            record("calendar", "status before \(before), granted \(granted), sources \(events.sources.count), calendars \(events.calendars(for: .event).count)")
        } catch {
            record("calendar", "FAILED \(error)")
        }
    }

    func keychain() {
        let key: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.limytodo.spike",
            kSecAttrAccount as String: "sample",
        ]
        var query = key
        query[kSecReturnData as String] = true
        var found: CFTypeRef?
        let read = SecItemCopyMatching(query as CFDictionary, &found)
        if read == errSecSuccess {
            record("keychain", "read existing item")
            return
        }
        var item = key
        item[kSecValueData as String] = Data("sample".utf8)
        let write = SecItemAdd(item as CFDictionary, nil)
        record("keychain", "read \(read), wrote \(write)")
    }

    func postgres() async {
        let socket = ProcessInfo.processInfo.environment["SPIKE_PG_SOCKET"]
            ?? folder.appending(path: "run/.s.PGSQL.5432").path
        let configuration = PostgresConnection.Configuration(
            unixSocketPath: socket, username: NSUserName(), password: nil, database: "postgres")
        do {
            let logger = Logger(label: "spike")
            let connection = try await PostgresConnection.connect(
                configuration: configuration, id: 1, logger: logger)
            let rows = try await connection.query(
                "select current_setting('server_version'), current_setting('listen_addresses')",
                logger: logger)
            for try await (version, listen) in rows.decode((String, String).self) {
                record("postgres", "connected, version \(version), listen_addresses '\(listen)'")
            }
            try await connection.close()
        } catch {
            record("postgres", "FAILED \(String(reflecting: error))")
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
        await record("notification action", action)
    }
}
