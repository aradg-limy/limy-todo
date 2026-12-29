import Foundation
import Testing
@testable import TodoCore

@Suite struct TodoStoreTests {
    let now = Date(timeIntervalSince1970: 1_798_553_700)

    func only(_ store: TodoStore, _ at: Date? = nil) async throws -> Todo {
        let todos = try await store.load(now: at ?? now).todos
        return try #require(todos.count == 1 ? todos.first : nil)
    }

    @Test func addsTrimmedTodosAndSkipsBlankOnes() async throws {
        try await TestDatabase.with { store, _ in
            try await store.add("  Book flights ", now: now)
            try await store.add("   ", now: now)
            let todo = try await only(store)
            #expect(todo.title == "Book flights")
            #expect(todo.status == .open)
            #expect(todo.source == .mine)
        }
    }

    @Test func storesHebrewAndSQLTextAsWritten() async throws {
        try await TestDatabase.with { store, _ in
            let title = "לעבור על המצגת'); drop table todos; --"
            try await store.add(title, now: now)
            #expect(try await only(store).title == title)
        }
    }

    @Test func survivesAReconnect() async throws {
        try await TestDatabase.with { store, database in
            try await store.add("Keep me", now: now)
            let second = TodoStore(socketPath: TestDatabase.socket, database: database.name)
            try await second.migrate()
            #expect(try await only(second).title == "Keep me")
            await second.close()
        }
    }

    @Test func undoRestoresEachAction() async throws {
        try await TestDatabase.with { store, _ in
            try await store.add("Task", now: now)
            let id = try await only(store).id
            #expect(try await store.complete(id, now: now))
            #expect(try await store.load(now: now).pending?.status == .done)
            #expect(try await store.undo(id))
            #expect(try await only(store).status == .open)
            #expect(try await store.remove(id, now: now))
            #expect(try await store.undo(id))
            #expect(try await only(store).status == .open)
            #expect(try await store.snooze(id, until: now.addingTimeInterval(3600), now: now))
            #expect(try await store.undo(id))
            let todo = try await only(store)
            #expect(todo.status == .open)
            #expect(todo.snoozedUntil == nil)
        }
    }

    @Test func undoReturnsToTheStateBeforeTheLastAction() async throws {
        try await TestDatabase.with { store, _ in
            try await store.add("Task", now: now)
            let id = try await only(store).id
            let until = now.addingTimeInterval(3600)
            try await store.snooze(id, until: until, now: now)
            try await store.complete(id, now: now)
            try await store.undo(id)
            let todo = try await only(store)
            #expect(todo.status == .snoozed)
            #expect(todo.snoozedUntil == until)
        }
    }

    @Test func undoStopsWorkingOnceSettled() async throws {
        try await TestDatabase.with { store, _ in
            try await store.add("Task", now: now)
            let id = try await only(store).id
            try await store.complete(id, now: now)
            try await store.settle(now: now.addingTimeInterval(9))
            #expect(try await store.load(now: now).pending != nil)
            try await store.settle(now: now.addingTimeInterval(11))
            #expect(try await store.load(now: now).pending == nil)
            #expect(try await store.undo(id) == false)
            #expect(try await only(store).status == .done)
        }
    }

    @Test func repeatingAnActionKeepsTheUndo() async throws {
        try await TestDatabase.with { store, _ in
            try await store.add("Task", now: now)
            let id = try await only(store).id
            try await store.complete(id, now: now)
            #expect(try await store.complete(id, now: now) == false)
            try await store.undo(id)
            #expect(try await only(store).status == .open)
        }
    }

    @Test func snoozedTodosComeBack() async throws {
        try await TestDatabase.with { store, _ in
            try await store.add("Task", now: now)
            let id = try await only(store).id
            try await store.snooze(id, until: now.addingTimeInterval(3600), now: now)
            try await store.settle(now: now.addingTimeInterval(3000))
            #expect(try await only(store).status == .snoozed)
            try await store.settle(now: now.addingTimeInterval(3601))
            #expect(try await only(store).status == .open)
        }
    }

    @Test func doneTodosLeaveTheListAtMidnight() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Jerusalem"))
        let midnight = calendar.startOfDay(for: now)
        let nextMidnight = try #require(calendar.date(byAdding: .day, value: 1, to: midnight))
        try await TestDatabase.with { store, _ in
            try await store.add("Early", now: midnight)
            try await store.complete(try await only(store).id, now: midnight.addingTimeInterval(60))
            let evening = nextMidnight.addingTimeInterval(-60)
            #expect(try await store.load(now: evening, calendar: calendar).todos.count == 1)
            let after = nextMidnight.addingTimeInterval(60)
            #expect(try await store.load(now: after, calendar: calendar).todos.isEmpty)
        }
    }

    @Test func reopeningCanBeUndoneWithItsSnoozeDate() async throws {
        try await TestDatabase.with { store, _ in
            try await store.add("Task", now: now)
            let id = try await only(store).id
            let until = now.addingTimeInterval(3 * 86400)
            try await store.snooze(id, until: until, now: now)
            try await store.settle(now: now.addingTimeInterval(11))
            try await store.reopen(id, now: now.addingTimeInterval(20))
            #expect(try await only(store).status == .open)
            #expect(try await store.undo(id))
            #expect(try await only(store).snoozedUntil == until)
        }
    }

    @Test func addingTheSameDraftTwiceStoresItOnce() async throws {
        try await TestDatabase.with { store, _ in
            let id = UUID()
            try await store.add("Pay rent", id: id, now: now)
            try await store.add("Pay rent", id: id, now: now)
            #expect(try await store.load(now: now).todos.count == 1)
        }
    }

    @Test func aTimedOutSaveIsNotStored() async throws {
        try await TestDatabase.with { _, database in
            let store = TodoStore(
                socketPath: TestDatabase.socket, database: database.name, timeout: .seconds(1))
            try await store.migrate()
            async let lock: Void = database.admin(
                "do $$ begin lock table todos; perform pg_sleep(3); end $$", database: database.name)
            try await Task.sleep(for: .milliseconds(400))
            let started = ContinuousClock.now
            await #expect(throws: (any Error).self) { try await store.add("Stuck", now: now) }
            #expect(ContinuousClock.now - started < .seconds(1.5))
            try await lock
            #expect(try await store.load(now: now).todos.isEmpty)
            await store.close()
        }
    }

    @Test func aLostConnectionDuringMigrationFailsAndRecovers() async throws {
        try await TestDatabase.with { _, database in
            let store = TodoStore(
                socketPath: TestDatabase.socket, database: database.name, timeout: .seconds(2))
            async let lock: Void = database.admin(
                "do $$ begin perform pg_advisory_xact_lock(740021); perform pg_sleep(3); end $$",
                database: database.name)
            try await Task.sleep(for: .milliseconds(400))
            let migration = Task { try await store.migrate() }
            try await Task.sleep(for: .milliseconds(400))
            try await database.admin(
                "select pg_terminate_backend(pid) from pg_stat_activity where datname = '\(database.name)' and wait_event = 'advisory'")
            let started = ContinuousClock.now
            await #expect(throws: (any Error).self) { try await migration.value }
            #expect(ContinuousClock.now - started < .seconds(2.5))
            try await lock
            try await store.migrate()
            await store.close()
        }
    }

    @Test func removedTodosAreKeptForThirtyDays() async throws {
        try await TestDatabase.with { store, _ in
            try await store.add("Task", now: now)
            let id = try await only(store).id
            try await store.remove(id, now: now)
            try await store.settle(now: now.addingTimeInterval(29 * 86400))
            #expect(try await only(store).status == .removed)
            #expect(try await store.reopen(id))
            #expect(try await only(store).status == .open)
            try await store.remove(id, now: now)
            try await store.settle(now: now.addingTimeInterval(31 * 86400))
            #expect(try await store.load(now: now).todos.isEmpty)
        }
    }

    @Test func refusesADatabaseFromANewerVersion() async throws {
        try await TestDatabase.with { store, database in
            try await database.admin(
                "insert into schema_migrations (version) values (99)", database: database.name)
            await #expect(throws: StoreError.newerDatabase(found: 99, supported: Migrations.all.count)) {
                try await store.migrate()
            }
        }
    }

    @Test func failsQuicklyWhenPostgresIsDown() async throws {
        let store = TodoStore(
            socketPath: "/tmp/no-such-todobar-socket", database: "none", timeout: .seconds(1))
        let started = ContinuousClock.now
        await #expect(throws: (any Error).self) { try await store.load() }
        #expect(ContinuousClock.now - started < .seconds(2))
        await store.close()
    }
}

@Suite struct SnoozeTests {
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Jerusalem")!
        return calendar
    }

    func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    @Test func picksTheNextMorning() {
        #expect(Snooze.tomorrow.date(from: at(12, 29, 16), calendar: calendar) == at(12, 30, 9))
        #expect(Snooze.tomorrow.date(from: at(12, 29, 1), calendar: calendar) == at(12, 30, 9))
    }

    @Test func picksTheNextMondayNeverToday() {
        let monday = at(1, 4, 9, year: 2027)
        #expect(Snooze.monday.date(from: at(12, 29, 16), calendar: calendar) == monday)
        #expect(Snooze.monday.date(from: at(12, 28, 7), calendar: calendar) == monday)
        #expect(Snooze.monday.date(from: at(12, 28, 12), calendar: calendar) == monday)
    }
}
