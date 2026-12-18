import Foundation
import Testing

@testable import LPMVault

/// Keychain items in memory that count each account's reads.
private final class CountingKeychainBackend: KeychainStoreBackend, @unchecked Sendable {
	private let items = InMemoryKeychainBackend()
	private let lock = NSLock()
	private var counts: [String: Int] = [:]

	func reads(of account: String) -> Int { lock.withLock { counts[account] ?? 0 } }
	func resetCounts() { lock.withLock { counts = [:] } }

	func read(service: String, account: String) throws -> Data? {
		lock.withLock { counts[account, default: 0] += 1 }
		return try items.read(service: service, account: account)
	}

	func write(service: String, account: String, data: Data) throws { try items.write(service: service, account: account, data: data) }
	func add(service: String, account: String, data: Data) throws { try items.add(service: service, account: account, data: data) }
	func delete(service: String, account: String) throws -> Bool { try items.delete(service: service, account: account) }
	func accounts(service: String) throws -> [String: VaultCliAccess] { try items.accounts(service: service) }
}

/// A gate a test opens, which stays open.
private actor Gate {
	private var open = false
	private var waiting: [CheckedContinuation<Void, Never>] = []
	private(set) var arrivals = 0

	func wait() async {
		arrivals += 1
		guard !open else { return }
		await withCheckedContinuation { waiting.append($0) }
	}

	func release() {
		open = true
		for continuation in waiting { continuation.resume() }
		waiting = []
	}
}

@MainActor
@Suite("Local history model")
struct VaultLocalHistoryTests {
	private let vaultId = "history-model"

	/// A real coordinator over an in-memory Keychain whose project went from
	/// A=1 to `then`, A=2 unless a test says, and a model on it that confirms
	/// when `confirms` says. Its toast stays until a test ends a timer it
	/// passes: the app's timers run on the wall clock, which would take the
	/// toast away under a test that a loaded runner has paused.
	private func fixture(
		confirms: Bool = true,
		then: (environments: [String: [String: String]], source: VaultHistorySource) = (["default": ["A": "2"]], VaultHistorySource(.editKey)),
		undoTimer: VaultFeedbackTimer = ManualFeedbackTimer().timer,
		resultTimer: VaultFeedbackTimer = ManualFeedbackTimer().timer,
		adjust: (inout VaultLocalHistory.Actions) -> Void = { _ in }
	) throws -> (VaultLocalHistory, KeychainService) {
		let service = KeychainService(testingService: "dev.lpm.vault.history-model.\(UUID().uuidString)", backend: InMemoryKeychainBackend())
		guard case .success = service.createEnvironments(
			vaultId: vaultId, projectName: "Project", projectPath: "", environments: ["default": ["A": "1"]],
			source: VaultHistorySource(.set))
		else { throw KeychainError.encodingFailed }
		guard case .success = service.applyVaultTransaction(
			project: .update(vaultId: vaultId, environments: then.environments, source: then.source), data: [])
		else { throw KeychainError.encodingFailed }
		let coordinator = VaultPersistenceCoordinator(service: service)
		var actions = VaultLocalHistory.Actions.coordinator(
			coordinator,
			mutate: { projectID, mutation in
				switch await coordinator.mutateProject(projectId: projectID, expectedName: "Project", expectedPath: "", mutation: mutation) {
				case .success: .saved
				case .conflict: .changed
				case .targetUnavailable: .unavailable
				case .schemaChanged: .failed("schema changed")
				case .validationFailed(let message): .failed(message)
				case .failure(let error): .failed(error.description)
				}
			},
			confirm: { _ in confirms })
		adjust(&actions)
		return (VaultLocalHistory(actions: actions, undoTimer: undoTimer, resultTimer: resultTimer), service)
	}

	@Test("opening a project reads its state and timeline, newest first")
	func openReadsTheTimeline() async throws {
		let (history, _) = try fixture()
		await history.open(vaultId)
		#expect(history.phase == .loaded)
		#expect(history.state?.history == "on")
		#expect(history.entries.map(\.action) == ["editKey", "set"])
	}

	@Test("a revealed entry's values go when the selection changes")
	func revealedValuesFollowTheSelection() async throws {
		let (history, _) = try fixture()
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		history.select(edit.id)
		await history.reveal(edit.id)
		#expect(history.revealed[edit.id]?.environments.first?.first == .init(before: "1", after: "2"))
		history.select(history.entries.last?.id)
		#expect(history.revealed.isEmpty)
	}

	@Test("an undo reviewed and applied puts the value back and records the undo")
	func undoIsReviewedThenApplied() async throws {
		let (history, service) = try fixture()
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		#expect(await history.reviewRollback(.undo(entry: edit.id, only: nil)) == nil)
		let review = try #require(history.rollbackReview)
		#expect(review.changing == 1)
		#expect(review.values.first?.first?.current == "2" && review.values.first?.first?.target == "1")
		#expect(await history.applyRollback() == .saved)
		#expect(history.rollbackReview == nil)
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments == ["default": ["A": "1"]])
		#expect(history.entries.first?.action == "undo")
	}

	@Test("a renamed key's two rows switch together, and an unknown row can't be switched on")
	func linkedRowsSwitchTogether() async throws {
		let (history, _) = try fixture(then: (
			["default": ["B": "1"]],
			VaultHistorySource(.renameKey, renames: [.key(environment: "default", from: "A", to: "B")])))
		await history.open(vaultId)
		let created = try #require(history.entries.last)
		#expect(await history.reviewRollback(.environment("default", entry: created.id, side: "after")) == nil)
		var review = try #require(history.rollbackReview)
		let rows = try #require(review.plan.environments.first?.rows)
		#expect(Set(rows.map(\.key)) == ["A", "B"] && rows.allSatisfy { $0.linked.count == 1 })
		#expect(review.changing == 2 && review.changesAnything)
		review.setApplies(false, environment: 0, row: 0)
		#expect(!review.applies(environment: 0, row: 0) && !review.applies(environment: 0, row: 1))
		#expect(review.changing == 0 && !review.changesAnything)
		review.setApplies(true, environment: 0, row: 1)
		#expect(review.changing == 2)
	}

	@Test("a rollback offers its undo, which puts the values back at once and says so for its own short while")
	func appliedRollbackCanBeUndone() async throws {
		let result = ManualFeedbackTimer()
		let (history, service) = try fixture(resultTimer: result.timer)
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		#expect(await history.reviewRollback(.undo(entry: edit.id, only: nil)) == nil)
		#expect(await history.applyRollback() == .saved)
		let applied = try #require(history.applied)
		#expect(applied.isUndo && applied.keys == 1 && applied.undo == .available)
		#expect(history.entries.first?.id == applied.entry, "the toast undoes the entry the rollback recorded")

		await history.undoApplied()
		#expect(history.applied?.undo == .undone)
		#expect(history.rollbackReview == nil, "an exact undo needs no review")
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments == ["default": ["A": "2"]])
		#expect(history.entries.first?.related?.id == applied.entry)

		_ = try await waitUntil { result.started == 1 }
		result.expire()
		_ = try await waitUntil { history.applied == nil }
	}

	@Test("the offer to undo a rollback ends with the undo window, and nothing is undone after it")
	func undoOfferEndsWithItsWindow() async throws {
		let window = ManualFeedbackTimer()
		let (history, service) = try fixture(undoTimer: window.timer)
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		#expect(await history.reviewRollback(.undo(entry: edit.id, only: nil)) == nil)
		#expect(await history.applyRollback() == .saved)
		let offered = try #require(history.applied)
		#expect(offered.undo == .available)

		_ = try await waitUntil { window.started == 1 }
		window.expire()
		_ = try await waitUntil { history.applied == nil }
		await history.undoApplied()
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments == ["default": ["A": "1"]])
		#expect(history.entries.first?.id == offered.entry, "no undo was recorded")
	}

	@Test("undoing a rollback after the values changed again opens its review instead")
	func undoAfterAnotherChangeIsReviewed() async throws {
		let (history, service) = try fixture()
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		#expect(await history.reviewRollback(.undo(entry: edit.id, only: nil)) == nil)
		#expect(await history.applyRollback() == .saved)
		guard case .success = service.applyVaultTransaction(
			project: .update(vaultId: vaultId, environments: ["default": ["A": "3"]], source: VaultHistorySource(.set)), data: [])
		else { throw KeychainError.encodingFailed }
		await history.undoApplied()
		#expect(history.applied?.undo == .reviewing)
		let review = try #require(history.rollbackReview)
		#expect(review.plan.kind == "undo" && review.plan.environments.first?.rows.first?.changedAgain != nil)
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments == ["default": ["A": "3"]])
	}

	@Test("a rollback reviewed before the values changed is refused as changed, and its review stays to be made again")
	func staleRollbackIsChanged() async throws {
		let (history, service) = try fixture()
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		#expect(await history.reviewRollback(.undo(entry: edit.id, only: nil)) == nil)
		let id = try #require(history.rollbackReview?.id)
		guard case .success = service.applyVaultTransaction(
			project: .update(vaultId: vaultId, environments: ["default": ["A": "3"]], source: VaultHistorySource(.set)), data: [])
		else { throw KeychainError.encodingFailed }
		#expect(await history.applyRollback() == .changed)
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments == ["default": ["A": "3"]])
		#expect(await history.reviewRollback(.undo(entry: edit.id, only: nil)) == nil)
		#expect(history.rollbackReview?.id == id, "made again, it keeps its sheet")
		#expect(history.rollbackReview?.plan.environments.first?.rows.first?.changedAgain != nil)
	}

	@Test("locking ends the offer to undo a rollback")
	func lockingEndsTheUndoOffer() async throws {
		let (history, _) = try fixture()
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		#expect(await history.reviewRollback(.undo(entry: edit.id, only: nil)) == nil)
		#expect(await history.applyRollback() == .saved)
		#expect(history.applied != nil)
		history.reset()
		#expect(history.applied == nil && history.rollbackReview == nil)
	}

	@Test("covering the window while values are read drops them, and a copy waiting on them gives nothing")
	func coveringDropsValuesInFlight() async throws {
		let gate = Gate()
		let (history, _) = try fixture { actions in
			let reveal = actions.reveal
			actions.reveal = { projectID, ids in
				await gate.wait()
				return await reveal(projectID, ids)
			}
		}
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		history.select(edit.id)
		let side = try #require(history.side(entry: edit.id, environment: "default", key: "A", side: "before"))
		let copy = Task { await history.valueToCopy(side) }
		_ = try await waitUntil { await gate.arrivals == 1 }
		history.hideRevealed()
		await gate.release()
		#expect(await copy.value == nil)
		#expect(history.revealed.isEmpty && history.shown.isEmpty)
	}

	@Test("revealing one side shows only it, and a copy reads a value without showing it")
	func revealIsPerSide() async throws {
		let (history, _) = try fixture()
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		history.select(edit.id)
		let before = try #require(history.side(entry: edit.id, environment: "default", key: "A", side: "before"))
		let after = try #require(history.side(entry: edit.id, environment: "default", key: "A", side: "after"))
		#expect(await history.valueToCopy(after) == "2")
		#expect(history.shown.isEmpty, "copying shows nothing")
		await history.show(before)
		#expect(history.shown == [before])
		#expect(history.value(of: before) == "1")
		history.hide(before)
		#expect(history.shown.isEmpty)
	}

	@Test("a removal review, a rollback review or an applied rollback that comes back after locking opens nothing")
	func lateAnswersAfterLockingOpenNothing() async throws {
		let gate = Gate()
		let (history, _) = try fixture { actions in
			let reviewRemoval = actions.reviewRemoval
			actions.reviewRemoval = { projectID, entry, environment, key, side in
				await gate.wait()
				return await reviewRemoval(projectID, entry, environment, key, side)
			}
			let planRollback = actions.planRollback
			actions.planRollback = { projectID, target in
				await gate.wait()
				return await planRollback(projectID, target)
			}
		}
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		let removal = Task { await history.reviewRemoval(entry: edit.id, environment: "default", key: "A", side: "before") }
		let rollback = Task { await history.reviewRollback(.undo(entry: edit.id, only: nil)) }
		_ = try await waitUntil { await gate.arrivals == 2 }
		history.reset()
		await gate.release()
		_ = await removal.value
		_ = await rollback.value
		#expect(history.removalReview == nil && history.rollbackReview == nil)
	}

	@Test("a rollback whose write finishes after locking offers no Undo after unlock")
	func rollbackFinishingAfterLockingOffersNothing() async throws {
		let gate = Gate()
		let (history, _) = try fixture { actions in
			let mutate = actions.mutate
			actions.mutate = { projectID, mutation in
				await gate.wait()
				return await mutate(projectID, mutation)
			}
		}
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		#expect(await history.reviewRollback(.undo(entry: edit.id, only: nil)) == nil)
		let apply = Task { await history.applyRollback() }
		_ = try await waitUntil { await gate.arrivals == 1 }
		history.reset()
		await gate.release()
		#expect(await apply.value == .saved)
		#expect(history.applied == nil && history.rollbackReview == nil)
	}

	@Test("the Undo offer keeps its toast while the undo runs, then shows the result for its own short while")
	func undoOfferFollowsItsPhase() async throws {
		let undoWindow = ManualFeedbackTimer()
		let resultWindow = ManualFeedbackTimer()
		let gate = Gate()
		final class Holding: @unchecked Sendable { var mutations = 0 }
		let holding = Holding()
		let (history, _) = try fixture(undoTimer: undoWindow.timer, resultTimer: resultWindow.timer) { actions in
			let mutate = actions.mutate
			actions.mutate = { projectID, mutation in
				holding.mutations += 1
				if holding.mutations == 2 { await gate.wait() }
				return await mutate(projectID, mutation)
			}
		}
		await history.open(vaultId)
		let edit = try #require(history.entries.first)
		#expect(await history.reviewRollback(.undo(entry: edit.id, only: nil)) == nil)
		#expect(await history.applyRollback() == .saved)
		_ = try await waitUntil { undoWindow.started == 1 }
		let undo = Task { await history.undoApplied() }
		_ = try await waitUntil { await gate.arrivals == 1 }
		undoWindow.expire()
		#expect(history.applied?.undo == .undoing, "the undo window doesn't end an undo that's running")
		await gate.release()
		await undo.value
		#expect(history.applied?.undo == .undone)
		_ = try await waitUntil { resultWindow.started == 1 }
		resultWindow.expire()
		_ = try await waitUntil { history.applied == nil }
	}

	@Test("Roll Back to This Point… on a renamed environment names it as it is now")
	func rollbackNamesTheEnvironmentNow() async throws {
		let (history, _) = try fixture(then: (
			["live": ["A": "1"]],
			VaultHistorySource(.renameEnvironment, renames: [.environment(from: "default", to: "live")])))
		await history.open(vaultId)
		let created = try #require(history.entries.last)
		#expect(await history.reviewRollback(.environment("live", entry: created.id, side: "after")) != nil,
			"at the point it was named default")
		#expect(await history.reviewRollback(.environment("live", entry: created.id, side: "after", namedNow: true)) == nil)
		#expect(history.rollbackReview?.plan.environments.first?.current == "live")
	}

	@Test("removing a value asks for authentication and does nothing without it")
	func removalNeedsAuthentication() async throws {
		let (refused, _) = try fixture(confirms: false)
		await refused.open(vaultId)
		let edit = try #require(refused.entries.first)
		#expect(await refused.reviewRemoval(entry: edit.id, environment: "default", key: "A", side: "before") == nil)
		#expect(await refused.remove() == nil)
		#expect(refused.removalReview != nil, "nothing was removed, so the review stays")

		let (history, _) = try fixture()
		await history.open(vaultId)
		let entry = try #require(history.entries.first)
		#expect(await history.reviewRemoval(entry: entry.id, environment: "default", key: "A", side: "before") == nil)
		#expect(await history.remove() == nil)
		#expect(history.removalReview == nil)
		history.select(entry.id)
		await history.reveal(entry.id)
		#expect(history.revealed[entry.id]?.environments.first?.first?.before == nil)
	}

	@Test("turning history off asks for authentication and deletes it")
	func turningOffDeletesHistory() async throws {
		let (history, _) = try fixture()
		await history.open(vaultId)
		#expect(await history.setEnabled(false, projectID: vaultId) == nil)
		#expect(history.state?.history == "off")
		#expect(history.timeline == nil)
	}

	@Test("a project's summary counts every change, whatever the page is filtered to, and lists no rows")
	func summaryIgnoresThePageFilter() async throws {
		let (history, _) = try fixture()
		await history.open(vaultId)
		history.filter.source = .cli
		history.filter.keyContains = "NOTHING"
		await history.reload()
		#expect(history.entries.isEmpty)
		let summary = try await history.summary(of: vaultId).get()
		#expect(summary.state.history == "on")
		#expect(summary.timeline?.readable == 2 && summary.timeline?.rows.isEmpty == true && summary.timeline?.oldest != nil)
		#expect(await history.setEnabled(false, projectID: vaultId) == nil)
		#expect(try await history.summary(of: vaultId).get() == .init(state: .init(history: "off", damage: []), timeline: nil))
	}

	@Test("opening the page reads each history record once for its state and its timeline together")
	func openReadsEachRecordOnce() async throws {
		let backend = CountingKeychainBackend()
		let service = KeychainService(testingService: "dev.lpm.vault.history-reads.\(UUID().uuidString)", backend: backend)
		guard case .success = service.createEnvironments(
			vaultId: vaultId, projectName: "Project", projectPath: "", environments: ["default": ["A": "1"]],
			source: VaultHistorySource(.set))
		else { throw KeychainError.encodingFailed }
		let coordinator = VaultPersistenceCoordinator(service: service)
		let history = VaultLocalHistory(actions: .coordinator(coordinator, mutate: { _, _ in .unavailable }, confirm: { _ in false }))
		backend.resetCounts()
		await history.open(vaultId)
		#expect(history.phase == .loaded && history.entries.count == 1)
		for account in [try HistoryRecorder.account("history-head", vaultId), try HistoryRecorder.account("key", vaultId),
			try HistoryRecorder.account("history", vaultId, part: 0)]
		{
			#expect(backend.reads(of: account) == 1, "\(account) read \(backend.reads(of: account)) times")
		}
	}

	@Test("a reload that a newer one supersedes never reads storage once its turn comes")
	func supersededReloadReadsNothing() async throws {
		let gate = Gate()
		final class Reads: @unchecked Sendable {
			let lock = NSLock()
			var filters: [HistoryEngine.Filter?] = []
		}
		let reads = Reads()
		var actions = VaultLocalHistory.Actions.coordinator(
			VaultPersistenceCoordinator(service: MockKeychainService()), mutate: { _, _ in .unavailable }, confirm: { _ in false })
		actions.overview = { _, filter in
			await gate.wait()
			guard !Task.isCancelled else { return .failure(.accessDenied) }
			reads.lock.withLock { reads.filters.append(filter) }
			return .success(VaultHistoryOverview(state: .init(history: "on", damage: []), timeline: nil))
		}
		let history = VaultLocalHistory(actions: actions)
		let first = Task { await history.open(vaultId) }
		_ = try await waitUntil { await gate.arrivals == 1 }
		history.filter.keyContains = "B"
		let second = Task { await history.reload() }
		_ = try await waitUntil { await gate.arrivals == 2 }
		await gate.release()
		await first.value
		await second.value
		#expect(reads.lock.withLock { reads.filters } == [HistoryEngine.Filter(keyContains: "B")])
		#expect(history.phase == .loaded)
	}

	@Test("asking to show the page records the request and filter; the page's own open reads once")
	func showLeavesTheReadToThePage() async throws {
		let (history, _) = try fixture()
		await history.open(vaultId)
		history.show(vaultId, key: "A")
		#expect(history.showRequest != nil)
		#expect(history.filter.exactKey == nil, "nothing changes until the page opens it")
		await history.open(vaultId)
		#expect(history.filter.exactKey == "A")
		#expect(history.entries.map(\.action) == ["editKey", "set"])
	}

	@Test("the timeline is grouped by day once, each day with its own ID, and entries are found by ID")
	func timelineIsGroupedByDay() async throws {
		var calendar = Calendar(identifier: .gregorian)
		calendar.timeZone = TimeZone(identifier: "UTC")!
		let service = KeychainService(testingService: "dev.lpm.vault.history-days.\(UUID().uuidString)", backend: InMemoryKeychainBackend())
		let earlier = VaultHistorySource(.set, at: Date(timeIntervalSince1970: 1_800_000_000))
		guard case .success = service.createEnvironments(
			vaultId: vaultId, projectName: "Project", projectPath: "", environments: ["default": ["A": "1"]], source: earlier)
		else { throw KeychainError.encodingFailed }
		let later = VaultHistorySource(.set, at: Date(timeIntervalSince1970: 1_800_000_000 + 2 * 86_400))
		guard case .success = service.applyVaultTransaction(
			project: .update(vaultId: vaultId, environments: ["default": ["A": "2"]], source: later), data: [])
		else { throw KeychainError.encodingFailed }
		let history = VaultLocalHistory(
			actions: .coordinator(VaultPersistenceCoordinator(service: service), mutate: { _, _ in .unavailable }, confirm: { _ in false }),
			calendar: calendar)
		await history.open(vaultId)
		#expect(history.days.map(\.id) == [0, 1])
		#expect(history.days.map { $0.rows.map(\.id) } == [[later.id], [earlier.id]])
		#expect(history.entry(earlier.id)?.action == "set" && history.entry("missing") == nil)
	}

	@Test("a change history didn't record leaves its reason for the project until a later one records")
	func notRecordedOutcomesAreKept() async {
		final class Outcomes: @unchecked Sendable {
			var pending: [String: VaultHistoryOutcome] = [:]
		}
		let outcomes = Outcomes()
		var actions = VaultLocalHistory.Actions.coordinator(
			VaultPersistenceCoordinator(service: MockKeychainService()),
			mutate: { _, _ in .unavailable }, confirm: { _ in false })
		actions.takeOutcomes = {
			defer { outcomes.pending = [:] }
			return outcomes.pending
		}
		let history = VaultLocalHistory(actions: actions)
		outcomes.pending = ["p": .notRecorded(reason: "limit", message: "This Mac holds too many LPM records.")]
		await history.collectOutcomes()
		#expect(history.notRecorded["p"] == .init(reason: "limit", message: "This Mac holds too many LPM records."))
		outcomes.pending = ["p": .recorded(entry: nil, gap: false, crowded: nil)]
		await history.collectOutcomes()
		#expect(history.notRecorded["p"] == nil)
		#expect(history.crowded == nil)

		outcomes.pending = ["p": .recorded(entry: nil, gap: false, crowded: 4_200)]
		await history.collectOutcomes()
		#expect(history.crowded == 4_200, "a ring that started smaller says the Mac is crowded")
		history.noteCrowded(nil)
		#expect(history.crowded == nil, "until the pass after unlock finds it isn't")
	}
}
