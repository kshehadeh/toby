import Foundation
import GRDB
import Testing
import TobyAI
@testable import TobyCore
import TobyStore

private final class CountingSource: FeedSource, @unchecked Sendable {
	private let lock = NSLock()
	private var titles: [String]
	private var fetches = 0
	private var failing = false
	let category: String
	var timestamp: Date?
	var allDay = false
	let pollInterval: Duration?

	init(_ category: String, titles: [String], pollInterval: Duration? = nil) {
		self.category = category
		self.titles = titles
		self.pollInterval = pollInterval
	}

	var providerName: String { category }
	var providerDisplayName: String { category }
	var launchURL: String? { nil }
	var itemActions: Set<String> { [] }
	var fetchCount: Int { lock.withLock { fetches } }
	func set(_ titles: [String]) { lock.withLock { self.titles = titles } }
	func fail(_ failing: Bool) { lock.withLock { self.failing = failing } }

	func summary(limit _: Int) async throws -> JSONValue {
		try lock.withLock {
			fetches += 1
			if failing { throw URLError(.timedOut) }
			return ["items": .array(titles.map { title in
				var item: [String: JSONValue] = ["id": .string(title), "title": .string(title), "subtitle": "Ana <ana@x.com>"]
				if let timestamp { item["timestamp"] = .string(TodoRecurrence.isoString(timestamp)) }
				if category == "calendar" { item["event"] = ["attendeeCount": 3, "notes": "Agenda", "allDay": .bool(allDay)] }
				return .object(item)
			})]
		}
	}

	func run(itemAction _: String, itemID _: String) async throws -> String { "" }
}

private final class Counter: @unchecked Sendable {
	private let lock = NSLock()
	private var count = 0
	var value: Int { lock.withLock { count } }
	func bump() { lock.withLock { count += 1 } }
}

private final class TestClock: @unchecked Sendable {
	private let lock = NSLock()
	private var date: Date
	init(_ date: Date) { self.date = date }
	var now: Date { lock.withLock { date } }
	func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}

@Suite("Feed updates")
struct FeedUpdatesTests {
	let home: URL
	let database: TobyDatabase
	let todos: TodoService
	private let ranks = Counter()
	private let updates = Counter()
	private let clock: TestClock

	init() throws {
		home = try temporaryHome()
		database = try TobyDatabase.inMemory()
		todos = TodoService(writer: database.writer, tobyDirectory: home)
		// Midday, so nothing here crosses midnight.
		clock = TestClock(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!)
	}

	private func feed(_ sources: [any FeedSource], rank: (@Sendable () throws -> Void)? = nil) throws -> FeedService {
		try FeedService(
			sources: sources, todos: todos, memory: MemoryService(writer: database.writer), personas: PersonaService(tobyDirectory: home),
			ai: OpenRouterClient(keyProvider: StaticAPIKey("test")), tobyDirectory: home, clock: { [clock] in clock.now },
			rank: { [ranks] _, _ in
				ranks.bump()
				try rank?()
				return ["items": .array((1 ... 3).map { ["key": .string("c\($0)"), "tier": "today", "priority": 50, "reason": "r", "actions": []] })]
			},
			onUpdate: { [updates] in updates.bump() }
		)
	}

	private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
		for _ in 0 ..< 200 {
			if try await condition() { return true }
			try? await Task.sleep(for: .milliseconds(25))
		}
		return false
	}

	@Test func openingHomeNeitherFetchesNorRanksAgain() async throws {
		let mail = CountingSource("email", titles: ["A"])
		let feed = try feed([mail])
		_ = try await feed.content()
		clock.advance(3600)
		mail.set(["A", "B"])
		let again = try await feed.content()
		#expect(again["items"]?.arrayValue?.count == 1)
		#expect(mail.fetchCount == 1)
		#expect(ranks.value == 1)
	}

	@Test func onlyTheChangedSourceIsFetchedAndRanked() async throws {
		let mail = CountingSource("email", titles: ["A"])
		let chat = CountingSource("chat", titles: ["Hi"])
		let feed = try feed([mail, chat])
		_ = try await feed.content()
		mail.set(["A", "B"])
		await feed.sourcesChanged(["email"])
		let content = try await feed.refresh()
		#expect(content["items"]?.arrayValue?.count == 3)
		#expect(mail.fetchCount == 2)
		#expect(chat.fetchCount == 1)
		#expect(ranks.value == 2)
	}

	@Test func unchangedDataNeverRanks() async throws {
		let mail = CountingSource("email", titles: ["A"])
		let feed = try feed([mail])
		_ = try await feed.content()
		clock.advance(3600)
		await feed.sourcesChanged(["email"])
		_ = try await feed.refresh()
		#expect(mail.fetchCount == 2)
		#expect(ranks.value == 1)
	}

	@Test func actingOnAnItemDoesNotReshuffleTheRest() async throws {
		let mail = CountingSource("email", titles: ["A", "B"])
		let feed = try feed([mail])
		let items = try await feed.content()["items"]?.arrayValue ?? []
		_ = try await feed.perform(itemID: #require(items.first?["id"]?.stringValue), actionID: "dismiss")
		await feed.sourcesChanged(["email"])
		#expect(try await feed.refresh()["items"]?.arrayValue?.count == 1)
		#expect(ranks.value == 1)
	}

	@Test func failedSourceIsRetriedAndFailedRankingIsKept() async throws {
		let mail = CountingSource("email", titles: ["A"])
		let chat = CountingSource("chat", titles: ["Hi"])
		chat.fail(true)
		let feed = try feed([mail, chat])
		_ = try await feed.content()
		#expect(await feed.nextDeadline(now: clock.now) != nil)
		chat.fail(false)
		#expect(try await feed.refresh()["items"]?.arrayValue?.count == 2)
		#expect(chat.fetchCount == 2)
		#expect(mail.fetchCount == 1)
	}

	@Test func rankingFailureIsRetriedWithoutAnotherChange() async throws {
		let fail = Counter()
		let mail = CountingSource("email", titles: ["A"])
		let feed = try feed([mail]) { if fail.value == 1 { fail.bump(); throw URLError(.timedOut) } }
		_ = try await feed.content()
		fail.bump()
		mail.set(["A", "B"])
		await feed.sourcesChanged(["email"])
		await #expect(throws: URLError.self) { try await feed.refresh() }
		#expect(try await feed.refresh()["items"]?.arrayValue?.count == 2)
	}

	@Test func meetingsRankAgainWhenNearAndLeaveAfterTheyStart() async throws {
		let calendar = CountingSource("calendar", titles: ["Review"])
		let start = clock.now.addingTimeInterval(2 * 3600)
		calendar.timestamp = start
		let feed = try feed([calendar])
		#expect(try await feed.content()["items"]?.arrayValue?.count == 1)
		let near = try #require(await feed.nextDeadline(now: clock.now))
		#expect(near.ranks)
		#expect(abs(near.at.timeIntervalSince(start) + 3600) < 1)
		clock.advance(3601)
		let gone = try #require(await feed.nextDeadline(now: clock.now))
		#expect(!gone.ranks)
		clock.advance(2 * 3600)
		#expect(try await feed.content()["items"]?.arrayValue?.isEmpty == true)
		#expect(ranks.value == 1)
	}

	@Test func allDayEventsStayAllDay() async throws {
		let calendar = CountingSource("calendar", titles: ["Conference"])
		calendar.allDay = true
		calendar.timestamp = Calendar.current.startOfDay(for: clock.now)
		let feed = try feed([calendar])
		#expect(try await feed.content()["items"]?.arrayValue?.count == 1)
		clock.advance(3600)
		#expect(try await feed.content()["items"]?.arrayValue?.count == 1)
	}

	@Test func changedInstructionsRankAgain() async throws {
		let mail = CountingSource("email", titles: ["A"])
		let feed = try feed([mail])
		_ = try await feed.content()
		let text = "Put work first"
		_ = try await feed.storage.updateSettings { state in
			state["instructions"] = [["id": "i1", "text": .string(text), "enabled": true, "rule": ["status": "guidance", "hash": .string(FeedRules.hash(text))]]]
		}
		await feed.sourcesChanged(["email"])
		_ = try await feed.refresh()
		#expect(ranks.value == 2)
		// The same settings and data don't rank a third time.
		await feed.sourcesChanged(["email"])
		_ = try await feed.refresh()
		#expect(ranks.value == 2)
	}

	@Test func sourcesThatAreNotSetUpAreNotRetried() async throws {
		final class Unconnected: FeedSource, @unchecked Sendable {
			var category: String { "chat" }
			var providerName: String { "slack" }
			var providerDisplayName: String { "Slack" }
			var launchURL: String? { nil }
			var itemActions: Set<String> { [] }
			func summary(limit _: Int) async throws -> JSONValue { throw SlackError.notConfigured("Slack isn't connected.") }
			func run(itemAction _: String, itemID _: String) async throws -> String { "" }
		}
		let feed = try feed([CountingSource("email", titles: ["A"]), Unconnected()])
		_ = try await feed.content()
		#expect(await feed.failedSources.isEmpty)
	}

	@Test func schedulerFollowsTodoAndMailWrites() async throws {
		_ = try todos.create(["title": "First", "priority": "high"], context: TodoMutationContext(source: "test"))
		let mail = CountingSource("email", titles: ["A"])
		let feed = try feed([mail])
		let scheduler = Task { await feed.runScheduler(settle: .milliseconds(20), isActive: { _ in true }, notify: { _ in }) }
		defer { scheduler.cancel() }
		#expect(await eventually { ranks.value == 1 })
		_ = try todos.create(["title": "Second", "priority": "high"], context: TodoMutationContext(source: "test"))
		#expect(await eventually { ranks.value == 2 })
		#expect(mail.fetchCount == 1)
		mail.set(["A", "B"])
		try await database.writer.write { db in
			try db.execute(sql: "INSERT INTO mail_messages (uid, mailbox, flags) VALUES (1, 'INBOX', '')")
		}
		#expect(await eventually { ranks.value == 3 })
		#expect(updates.value >= 3)
		// Reading a body changes neither the message list nor its flags.
		let fetched = mail.fetchCount
		try await database.writer.write { db in try db.execute(sql: "UPDATE mail_messages SET text_body = 'x', has_body = 1") }
		try await Task.sleep(for: .milliseconds(200))
		#expect(mail.fetchCount == fetched)
	}

	@Test func schedulerPollsSourcesThatCannotPush() async throws {
		let chat = CountingSource("chat", titles: ["Hi"], pollInterval: .milliseconds(50))
		let feed = try feed([chat])
		let scheduler = Task { await feed.runScheduler(settle: .milliseconds(5), isActive: { _ in true }, notify: { _ in }) }
		defer { scheduler.cancel() }
		#expect(await eventually { chat.fetchCount >= 4 })
		#expect(ranks.value == 1)
		chat.set(["Hi", "Hello?"])
		#expect(await eventually { ranks.value == 2 })
	}

	@Test func quietHoursHoldChangesUntilHomeOpens() async throws {
		let mail = CountingSource("email", titles: ["A"])
		let feed = try feed([mail])
		_ = try await feed.content()
		let scheduler = Task { await feed.runScheduler(settle: .milliseconds(5), isActive: { _ in false }, notify: { _ in }) }
		defer { scheduler.cancel() }
		mail.set(["A", "B"])
		await feed.sourcesChanged(["email"])
		try await Task.sleep(for: .milliseconds(200))
		#expect(ranks.value == 1)
		_ = try await feed.content()
		#expect(await eventually { ranks.value == 2 })
	}
}
