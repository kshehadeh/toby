import Foundation
import GRDB
import TobyAI

/// Background updates. The Feed follows its sources: each one reports when its
/// data changes, and only changed sources are fetched again. Nothing re-ranks
/// on a fixed interval.
extension FeedService {
	public static let activeHours = 7 ..< 22
	static let retryInterval: TimeInterval = 15 * 60
	static let pendingActionInterval: TimeInterval = 5 * 60

	/// Report that sources in these categories have new data.
	public func sourcesChanged(_ categories: Set<String>) {
		pendingCategories.formUnion(categories)
		wakes.continuation.yield()
	}

	/// Rank again with the data on hand.
	func rerankSoon() {
		needsRank = true
		wakes.continuation.yield()
	}

	/// The user changed what shapes the ranking (instructions, feedback,
	/// persona, memories or model). Rank again now, even outside active hours.
	public func settingsChanged() {
		homeOpened = true
		rerankSoon()
	}

	/// Source data to compare across refreshes. Calendar urgency is left out
	/// because it moves with the clock; `nextDeadline` handles that.
	static func fingerprint(_ candidates: [FeedCandidate]) -> Set<FeedCandidate> {
		Set(candidates.map { candidate in
			guard candidate.category == "calendar" else { return candidate }
			var candidate = candidate
			candidate.urgency = nil
			return candidate
		})
	}

	/// Follow source changes until cancelled; notify new "now" items once.
	/// Changes outside active hours wait until morning or until Home is opened.
	/// `settle` lets a burst of changes share one update.
	public func runScheduler(
		settle: Duration = .seconds(10),
		isActive: @escaping @Sendable (Date) -> Bool = { FeedService.activeHours.contains(Calendar.current.component(.hour, from: $0)) },
		notify: @escaping @Sendable (JSONValue) async -> Void,
	) async {
		let observers = observeDatabase()
		let polls = sources.compactMap { source in
			source.pollInterval.map { interval in pollTask(source, every: interval) }
		}
		defer {
			observers.forEach { $0.cancel() }
			polls.forEach { $0.cancel() }
			deadlineTask?.cancel()
		}
		wakes.continuation.yield()
		for await _ in wakes.stream {
			try? await Task.sleep(for: settle)
			guard !Task.isCancelled else { return }
			if isActive(clock()) || homeOpened {
				await runRefresh(notify: notify)
				scheduleDeadline()
			} else {
				scheduleWake(at: Self.nextActiveStart(after: clock()), ranks: true)
			}
		}
	}

	private func runRefresh(notify: @escaping @Sendable (JSONValue) async -> Void) async {
		do {
			let content = try await refresh()
			if content["status"] == "error" {
				TobyLog.shared.warn("feed", "feed_refresh_failed", ["error": content["error"] ?? .null])
			}
			try await notifyNewItems(content, notify: notify)
		} catch {
			TobyLog.shared.warn("feed", "feed_refresh_failed", ["error": .string((error as? LocalizedError)?.errorDescription ?? "\(error)")])
		}
	}

	/// Fetch the changed sources, and re-rank only when their data differs.
	@discardableResult
	func refresh() async throws -> JSONValue {
		let categories = pendingCategories
		let clockChanged = clockPending
		pendingCategories = []
		clockPending = false
		homeOpened = false
		do {
			let content = try visible(await build(force: false, awaitRerank: true, now: clock(), refreshing: categories, clockChanged: clockChanged))
			let ids = (content["items"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
			if ids != lastVisibleIDs { onUpdate() }
			lastVisibleIDs = ids
			return content
		} catch {
			pendingCategories.formUnion(categories)
			clockPending = clockPending || clockChanged
			throw error
		}
	}

	// MARK: Change signals

	/// Mail sync and every todo writer (app, chat, flows, device sync) commit here.
	private func observeDatabase() -> [AnyDatabaseCancellable] {
		let tracked = [
			("email", "SELECT uid, mailbox, flags FROM mail_messages"),
			("todos", "SELECT data FROM todo_entities"),
		]
		return tracked.map { category, sql in
			DatabaseRegionObservation(tracking: SQLRequest<Row>(sql: sql)).start(in: storage.writer, onError: { error in
				TobyLog.shared.warn("feed", "source_observation_failed", ["category": .string(category), "error": .string(error.localizedDescription)])
			}, onChange: { [weak self] _ in
				Task { await self?.sourcesChanged([category]) }
			})
		}
	}

	private func pollTask(_ source: any FeedSource, every interval: Duration) -> Task<Void, Never> {
		Task { [weak self] in
			while true {
				do { try await Task.sleep(for: interval) } catch { return }
				// Connecting the source later is picked up by the next poll.
				guard source.isConnected else { continue }
				await self?.sourcesChanged([source.category])
			}
		}
	}

	// MARK: Deadlines

	/// The next moment the Feed changes without any source changing. `ranks` is
	/// false when a card only has to disappear.
	func nextDeadline(now: Date) -> (at: Date, ranks: Bool)? {
		var moments: [(at: Date, ranks: Bool)] = []
		for candidate in lastGood.values.flatMap(\.candidates) {
			guard let at = candidate.timestamp.flatMap(TodoRecurrence.parseISO) else { continue }
			switch candidate.category {
			case "calendar" where candidate.event?["allDay"] != true && !FeedPrefilter.isCalendarHold(candidate):
				moments.append((at.addingTimeInterval(-FeedPrefilter.hour), true))
				moments.append((at.addingTimeInterval(FeedPrefilter.calendarGrace), false))
			case "tasks":
				moments.append((at, true))
			default:
				break
			}
		}
		if let midnight = Calendar.current.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime) {
			moments.append((midnight, true))
		}
		for entry in ((try? loadState(now: now)["items"]?.objectValue) ?? [:]).values where entry["kind"] == "snoozed" {
			if let until = entry["until"]?.stringValue.flatMap(TodoRecurrence.parseISO) { moments.append((until, true)) }
		}
		if needsRank || !failedSources.isEmpty { moments.append((now.addingTimeInterval(Self.retryInterval), false)) }
		if (try? storage.pendingActions().isEmpty) == false { moments.append((now.addingTimeInterval(Self.pendingActionInterval), false)) }
		return moments.filter { $0.at > now }.min { $0.at != $1.at ? $0.at < $1.at : $0.ranks && !$1.ranks }
	}

	func scheduleDeadline() {
		guard let next = nextDeadline(now: clock()) else { return }
		scheduleWake(at: next.at, ranks: next.ranks)
	}

	private func scheduleWake(at date: Date, ranks: Bool) {
		deadlineTask?.cancel()
		// A second late, so comparisons against the deadline have flipped.
		let delay = max(0, date.timeIntervalSince(clock())) + 1
		deadlineTask = Task { [weak self] in
			do { try await Task.sleep(for: .seconds(delay)) } catch { return }
			await self?.deadlineReached(ranks: ranks)
		}
	}

	private func deadlineReached(ranks: Bool) {
		guard ranks else { wakes.continuation.yield(); return }
		clockPending = true
		sourcesChanged(["calendar", "tasks"])
	}

	static func nextActiveStart(after date: Date) -> Date {
		Calendar.current.nextDate(after: date, matching: DateComponents(hour: activeHours.lowerBound, minute: 0, second: 0), matchingPolicy: .nextTime)
			?? date.addingTimeInterval(retryInterval)
	}
}
