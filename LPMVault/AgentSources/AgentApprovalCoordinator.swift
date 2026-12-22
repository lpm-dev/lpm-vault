import Dispatch
import Foundation
import LocalAuthentication

private struct SendableLAContext: @unchecked Sendable {
	let raw: LAContext
}

enum AgentApprovalOutcome: Equatable, Sendable {
	case approved(windowId: String)
	case declined(retryAfterSecs: UInt64)
	case cancelled
	case macLocked
	case unavailable(String)
}

/// Coordinates single-flight Touch ID / password approval prompts across
/// coalesced waiters, manages evaluated `LAContext` lifetimes per window, and
/// invalidates active prompts immediately when dismissed or disconnected.
final class AgentApprovalCoordinator: @unchecked Sendable {
	private final class PendingWaiter: @unchecked Sendable {
		let waiterId: String
		let semaphore = DispatchSemaphore(value: 0)
		private let outcomeLock = NSLock()
		private var storedOutcome: AgentApprovalOutcome = .cancelled
		private var resolved = false

		init(waiterId: String) {
			self.waiterId = waiterId
		}

		func resolve(with outcome: AgentApprovalOutcome) {
			let shouldSignal: Bool = outcomeLock.withLock {
				guard !resolved else { return false }
				resolved = true
				storedOutcome = outcome
				return true
			}
			if shouldSignal {
				semaphore.signal()
			}
		}

		var outcome: AgentApprovalOutcome {
			outcomeLock.withLock { storedOutcome }
		}
	}

	private final class ActivePrompt {
		let promptId: String
		let context: LAContext
		var waiters: [PendingWaiter] = []

		init(promptId: String, context: LAContext) {
			self.promptId = promptId
			self.context = context
		}
	}

	private let core: AgentCoreEngine
	private let nowProvider: @Sendable () -> UInt64
	private let lock = NSLock()
	private var onCoreStateMutated: (@Sendable (_ extendTickByMs: UInt64?) -> Void)?
	private var activePrompts: [String: ActivePrompt] = [:]
	private var promptByWaiterId: [String: String] = [:]
	private var contextsByWindowId: [String: LAContext] = [:]
	private var resolvedPrompts: [String: AgentApprovalOutcome] = [:]
	private var resolvedPromptOrder: [String] = []
	private var cancelledWaiterIds: Set<String> = []
	private var cancelledWaiterOrder: [String] = []

	init(
		core: AgentCoreEngine,
		nowProvider: @escaping @Sendable () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }
	) {
		self.core = core
		self.nowProvider = nowProvider
	}

	func setOnCoreStateMutated(_ handler: (@Sendable (_ extendTickByMs: UInt64?) -> Void)?) {
		lock.withLock { onCoreStateMutated = handler }
	}

	private func notifyCoreStateMutated(extendTickByMs: UInt64? = nil) {
		let handler = lock.withLock { onCoreStateMutated }
		handler?(extendTickByMs)
	}

	var hasActiveState: Bool {
		lock.withLock { !contextsByWindowId.isEmpty || !activePrompts.isEmpty }
	}

	func context(forWindowId windowId: String) -> LAContext? {
		lock.withLock { contextsByWindowId[windowId] }
	}

	func invalidateWindows(_ windowIds: [String]) {
		let contexts: [LAContext] = lock.withLock {
			windowIds.compactMap { contextsByWindowId.removeValue(forKey: $0) }
		}
		for ctx in contexts {
			ctx.invalidate()
		}
	}

	/// Invalidates and drops every cached `LAContext` whose window ID is no
	/// longer present in `liveWindowIds`.
	func retainOnlyWindows(_ liveWindowIds: Set<String>) {
		let stale: [LAContext] = lock.withLock {
			let removedIds = contextsByWindowId.keys.filter { !liveWindowIds.contains($0) }
			return removedIds.compactMap { contextsByWindowId.removeValue(forKey: $0) }
		}
		for ctx in stale {
			ctx.invalidate()
		}
	}

	func invalidateAllWindows() {
		let contexts: [LAContext] = lock.withLock {
			let all = Array(contextsByWindowId.values)
			contextsByWindowId.removeAll()
			return all
		}
		for ctx in contexts {
			ctx.invalidate()
		}
	}

	func dismissPrompts(_ promptIds: [String], outcome: AgentApprovalOutcome = .cancelled) {
		guard !promptIds.isEmpty else { return }
		let prompts: [ActivePrompt] = lock.withLock {
			var removed: [ActivePrompt] = []
			for id in promptIds {
				recordResolvedPromptLocked(id, outcome: outcome)
				if let prompt = activePrompts.removeValue(forKey: id) {
					for waiter in prompt.waiters {
						promptByWaiterId.removeValue(forKey: waiter.waiterId)
					}
					removed.append(prompt)
				}
			}
			return removed
		}
		for prompt in prompts {
			prompt.context.invalidate()
			for waiter in prompt.waiters {
				waiter.resolve(with: outcome)
			}
		}
	}

	func cancelWaiter(_ waiterId: String) {
		let dismissed: [String]
		if let data = try? core.cancelWaiter(waiterId: waiterId) {
			notifyCoreStateMutated()
			if let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
				let ids = parsed["dismissedPromptIds"] as? [String]
			{
				dismissed = ids
			} else {
				dismissed = []
			}
		} else {
			dismissed = []
		}
		if !dismissed.isEmpty {
			dismissPrompts(dismissed, outcome: .cancelled)
		}
		let (cancelledWaiter, orphanedContext): (PendingWaiter?, LAContext?) = lock.withLock {
			guard let promptId = promptByWaiterId.removeValue(forKey: waiterId),
				let prompt = activePrompts[promptId],
				let idx = prompt.waiters.firstIndex(where: { $0.waiterId == waiterId })
			else {
				if cancelledWaiterIds.insert(waiterId).inserted {
					cancelledWaiterOrder.append(waiterId)
					while cancelledWaiterOrder.count > 512 {
						let oldest = cancelledWaiterOrder.removeFirst()
						cancelledWaiterIds.remove(oldest)
					}
				}
				return (nil, nil)
			}
			let waiter = prompt.waiters.remove(at: idx)
			if prompt.waiters.isEmpty {
				activePrompts.removeValue(forKey: promptId)
				recordResolvedPromptLocked(promptId, outcome: .cancelled)
				return (waiter, prompt.context)
			}
			return (waiter, nil)
		}
		orphanedContext?.invalidate()
		cancelledWaiter?.resolve(with: .cancelled)
	}

	private func recordResolvedPromptLocked(_ promptId: String, outcome: AgentApprovalOutcome) {
		if resolvedPrompts[promptId] == nil {
			resolvedPromptOrder.append(promptId)
		}
		resolvedPrompts[promptId] = outcome
		while resolvedPromptOrder.count > 256 {
			let oldest = resolvedPromptOrder.removeFirst()
			resolvedPrompts.removeValue(forKey: oldest)
		}
	}

	private static func sanitizePromptField(_ raw: String, maxChars: Int) -> String {
		let cleaned = raw.unicodeScalars.compactMap { scalar -> Character? in
			let v = scalar.value
			if v == 0x00AD
				|| v == 0x034F
				|| v == 0x061C
				|| v == 0x115F
				|| v == 0x1160
				|| (v >= 0x200B && v <= 0x200F)
				|| (v >= 0x2028 && v <= 0x202E)
				|| (v >= 0x2060 && v <= 0x206F)
				|| v == 0x3164
				|| (v >= 0xFE00 && v <= 0xFE0F)
				|| v == 0xFEFF
				|| v == 0xFFA0
				|| (v >= 0xE0000 && v <= 0xE007F)
			{
				return nil
			}
			if v < 0x20 || (v >= 0x7F && v <= 0x9F) || scalar == "\"" {
				return " "
			}
			return Character(scalar)
		}
		let collapsed = String(cleaned)
			.split(whereSeparator: { $0.isWhitespace })
			.joined(separator: " ")
		if collapsed.count <= maxChars { return collapsed }
		return String(collapsed.prefix(maxChars)) + "…"
	}

	static func promptReason(
		appLabel: String,
		agentQualifier: String?,
		projectLabel: String,
		environmentClass: String,
		environments: [String] = [],
		includesWrites: Bool = false
	) -> String {
		let safeApp = sanitizePromptField(appLabel, maxChars: 48)
		let caller: String
		if let qualifier = agentQualifier, !qualifier.isEmpty {
			let safeQualifier = sanitizePromptField(qualifier, maxChars: 36)
			caller = "\(safeQualifier) in \(safeApp)"
		} else {
			caller = safeApp
		}
		let safeProject = sanitizePromptField(projectLabel, maxChars: 64)
		let classLabel = environmentClass == "production" ? "PRODUCTION" : "development"
		let verb = includesWrites ? "use and update" : "use"
		let safeEnvs = environments.prefix(4).map { sanitizePromptField($0, maxChars: 24) }.filter { !$0.isEmpty }
		let envDetail: String
		if safeEnvs.isEmpty {
			envDetail = ""
		} else if environments.count > 4 {
			envDetail = " (\(safeEnvs.joined(separator: ", ")), …)"
		} else {
			envDetail = " (\(safeEnvs.joined(separator: ", ")))"
		}
		return "let \(caller) \(verb) \"\(safeProject)\" \(classLabel) secrets\(envDetail) for up to 8 hours (until unused for 30 minutes)"
	}

	/// Acquires or opens an approval window for the caller, coalescing concurrent
	/// waiters behind a single `LAContext` prompt when needed.
	func acquireWindow(
		homeDigest: String,
		credentialScope: String?,
		vaultId: String,
		projectLabel: String,
		desktopSessionId: String,
		environmentClass: String,
		environments: [String] = [],
		includesWrites: Bool = false,
		appLabel: String,
		agentQualifier: String?,
		currentGeneration: UInt64,
		nowMs: UInt64,
		waiterId: String = UUID().uuidString,
		promptTimeoutSeconds: TimeInterval = 115,
		onWaiterRegistered: ((String) -> Bool)? = nil,
		evaluate: ((LAContext, String, @escaping @Sendable (Bool, Error?) -> Void) -> Void)? = nil
	) -> AgentApprovalOutcome {
		var homeObj: [String: Any] = ["homeDigest": homeDigest]
		if let credentialScope {
			homeObj["credentialScope"] = credentialScope
		}
		var keyObj: [String: Any] = [
			"home": homeObj,
			"vaultId": vaultId,
			"desktopSessionId": desktopSessionId,
			"environmentClass": environmentClass,
			"appLabel": appLabel,
		]
		if let agentQualifier {
			keyObj["agentQualifier"] = agentQualifier
		}
		let reqObj: [String: Any] = [
			"key": keyObj,
			"waiterId": waiterId,
			"currentGeneration": currentGeneration,
		]
		guard let reqData = try? JSONSerialization.data(withJSONObject: reqObj),
			let respData = try? core.requestWindow(json: reqData, nowMs: nowMs),
			let resp = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
			let decisionObj = resp["decision"] as? [String: Any],
			let decision = decisionObj["decision"] as? String
		else {
			return .unavailable("Failed to evaluate approval window policy.")
		}

		if let dismissed = resp["dismissedPromptIds"] as? [String], !dismissed.isEmpty {
			dismissPrompts(dismissed, outcome: .cancelled)
		}
		notifyCoreStateMutated()

		switch decision {
		case "approved":
			guard let windowId = decisionObj["window_id"] as? String ?? decisionObj["windowId"] as? String else {
				return .unavailable("Missing window ID in approval decision.")
			}
			return .approved(windowId: windowId)

		case "cooldown_active":
			let retryMs = (decisionObj["retry_after_ms"] as? UInt64)
				?? (decisionObj["retryAfterMs"] as? UInt64)
				?? 60_000
			let secs = max(1, (retryMs + 999) / 1000)
			return .declined(retryAfterSecs: secs)

		case "screen_locked":
			return .macLocked

		case "needs_prompt":
			guard let promptId = decisionObj["prompt_id"] as? String ?? decisionObj["promptId"] as? String else {
				return .unavailable("Missing prompt ID in approval decision.")
			}
			return waitForPrompt(
				promptId: promptId,
				waiterId: waiterId,
				reason: Self.promptReason(
					appLabel: appLabel,
					agentQualifier: agentQualifier,
					projectLabel: projectLabel,
					environmentClass: environmentClass,
					environments: environments,
					includesWrites: includesWrites
				),
				promptTimeoutSeconds: promptTimeoutSeconds,
				requestNowMs: nowMs,
				onWaiterRegistered: onWaiterRegistered,
				evaluate: evaluate
			)

		default:
			return .unavailable("Unexpected approval window decision: \(decision)")
		}
	}

	private func waitForPrompt(
		promptId: String,
		waiterId: String,
		reason: String,
		promptTimeoutSeconds: TimeInterval,
		requestNowMs: UInt64,
		onWaiterRegistered: ((String) -> Bool)?,
		evaluate: ((LAContext, String, @escaping @Sendable (Bool, Error?) -> Void) -> Void)?
	) -> AgentApprovalOutcome {
		let waiter = PendingWaiter(waiterId: waiterId)

		// Register the waiter in Swift's active maps BEFORE notifying the peer
		// state so an immediate disconnect cancels cleanly and never pops a
		// ghost Touch ID prompt. Also check `resolvedPrompts` so a late coalesced
		// waiter never opens a duplicate prompt after the leader already finished.
		enum JoinDecision {
			case immediate(AgentApprovalOutcome)
			case leader(LAContext)
			case follower
		}
		let decision: JoinDecision = lock.withLock {
			if cancelledWaiterIds.remove(waiterId) != nil {
				return .immediate(.cancelled)
			}
			if let resolvedOutcome = resolvedPrompts[promptId] {
				return .immediate(resolvedOutcome)
			}
			if let existing = activePrompts[promptId] {
				existing.waiters.append(waiter)
				promptByWaiterId[waiterId] = promptId
				return .follower
			}
			let ctx = LAContext()
			ctx.localizedCancelTitle = "Deny"
			let prompt = ActivePrompt(promptId: promptId, context: ctx)
			prompt.waiters.append(waiter)
			activePrompts[promptId] = prompt
			promptByWaiterId[waiterId] = promptId
			return .leader(ctx)
		}

		switch decision {
		case .immediate(let outcome):
			switch outcome {
			case .cancelled, .unavailable:
				if (try? core.cancelWaiter(waiterId: waiterId)) != nil {
					notifyCoreStateMutated()
				}
			default:
				break
			}
			return outcome
		case .leader(let ctx):
			var leaderStillRegistered = true
			if let onWaiterRegistered, !onWaiterRegistered(waiterId) {
				cancelWaiter(waiterId)
				leaderStillRegistered = false
			}
			// Check whether the prompt still has any surviving waiters separately
			// from whether the leader itself was cancelled, so coalesced followers
			// are never left hanging without an evaluator.
			let promptStillAlive: Bool = lock.withLock {
				if promptByWaiterId[waiterId] != promptId {
					leaderStillRegistered = false
				}
				return activePrompts[promptId] != nil
			}
			guard promptStillAlive else {
				return waiter.outcome
			}

			let boxedCtx = SendableLAContext(raw: ctx)
			let finishEvaluation: @Sendable (Bool, Error?) -> Void = { [weak self] success, error in
				guard let self else {
					boxedCtx.raw.invalidate()
					return
				}
				let stillActive: Bool = self.lock.withLock { self.activePrompts[promptId] != nil }
				guard stillActive else {
					boxedCtx.raw.invalidate()
					return
				}
				let nowMs = max(requestNowMs, self.nowProvider())
				if success {
					if let data = try? self.core.resolvePrompt(promptId: promptId, approved: true, nowMs: nowMs),
						let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
						let resolved = parsed["resolved"] as? [String: Any],
						let windowId = resolved["windowId"] as? String
					{
						self.notifyCoreStateMutated()
						self.finishPrompt(
							promptId: promptId,
							approved: true,
							windowId: windowId,
							context: boxedCtx.raw,
							outcome: .approved(windowId: windowId)
						)
					} else {
						self.notifyCoreStateMutated()
						boxedCtx.raw.invalidate()
						self.finishPrompt(promptId: promptId, approved: false, context: boxedCtx.raw, outcome: .cancelled)
					}
				} else {
					boxedCtx.raw.invalidate()
					// User cancel/deny and failed authentication start the 60s decline
					// cooldown so retry loops cannot stack prompts; system interruptions
					// (systemCancel, appCancel, userFallback) dismiss without cooldown.
					let laCode: LAError.Code? = (error as? LAError)?.code ?? {
						guard let nsErr = error as NSError?, nsErr.domain == LAError.errorDomain else { return nil }
						return LAError.Code(rawValue: nsErr.code)
					}()
					let startsDeclineCooldown = (laCode == .userCancel || laCode == .authenticationFailed || error == nil)
					if startsDeclineCooldown {
						_ = try? self.core.resolvePrompt(promptId: promptId, approved: false, nowMs: nowMs)
						self.notifyCoreStateMutated(extendTickByMs: 70_000)
						self.finishPrompt(promptId: promptId, approved: false, context: boxedCtx.raw, outcome: .declined(retryAfterSecs: 60))
					} else {
						let waiterIds: [String] = self.lock.withLock {
							self.activePrompts[promptId]?.waiters.map(\.waiterId) ?? []
						}
						for wid in waiterIds {
							_ = try? self.core.cancelWaiter(waiterId: wid)
						}
						self.notifyCoreStateMutated()
						self.finishPrompt(promptId: promptId, approved: false, context: boxedCtx.raw, outcome: .cancelled)
					}
				}
			}

			if let evaluate {
				evaluate(ctx, reason, finishEvaluation)
			} else {
				var canEvalError: NSError?
				let policy: LAPolicy = .deviceOwnerAuthentication
				if !ctx.canEvaluatePolicy(policy, error: &canEvalError) {
					let waiterIds: [String] = lock.withLock { activePrompts[promptId]?.waiters.map(\.waiterId) ?? [] }
					for wid in waiterIds { _ = try? core.cancelWaiter(waiterId: wid) }
					notifyCoreStateMutated()
					ctx.invalidate()
					let msg = canEvalError?.localizedDescription ?? "Authentication unavailable"
					finishPrompt(promptId: promptId, approved: false, context: ctx, outcome: .unavailable(msg))
					return leaderStillRegistered ? .unavailable(msg) : waiter.outcome
				}
				ctx.evaluatePolicy(policy, localizedReason: reason, reply: finishEvaluation)
			}

			guard leaderStillRegistered else {
				return waiter.outcome
			}

			let timeoutNanos = max(1, Int(promptTimeoutSeconds * 1_000_000_000))
			let waited = waiter.semaphore.wait(timeout: .now() + .nanoseconds(timeoutNanos))
			if waited == .timedOut {
				// Cancel every remaining waiter (leader + coalesced followers) in core
				// so the prompt does not linger in LPMAgentCore and poison retries.
				let remainingWaiterIds: [String] = lock.withLock {
					var ids = activePrompts[promptId]?.waiters.map(\.waiterId) ?? []
					if !ids.contains(waiterId) { ids.append(waiterId) }
					return ids
				}
				for wid in remainingWaiterIds {
					_ = try? core.cancelWaiter(waiterId: wid)
				}
				notifyCoreStateMutated()
				dismissPrompts([promptId], outcome: .cancelled)
				return .cancelled
			}
			return waiter.outcome

		case .follower:
			if let onWaiterRegistered, !onWaiterRegistered(waiterId) {
				cancelWaiter(waiterId)
				return .cancelled
			}
			let timeoutNanos = max(1, Int(promptTimeoutSeconds * 1_000_000_000))
			let waited = waiter.semaphore.wait(timeout: .now() + .nanoseconds(timeoutNanos))
			if waited == .timedOut {
				cancelWaiter(waiterId)
				return .cancelled
			}
			return waiter.outcome
		}
	}

	private func finishPrompt(
		promptId: String,
		approved: Bool,
		windowId: String? = nil,
		context: LAContext,
		outcome: AgentApprovalOutcome
	) {
		let waitersToWake: [PendingWaiter] = lock.withLock {
			recordResolvedPromptLocked(promptId, outcome: outcome)
			guard let prompt = activePrompts.removeValue(forKey: promptId) else {
				return []
			}
			if approved, let windowId {
				contextsByWindowId[windowId] = context
			}
			for waiter in prompt.waiters {
				promptByWaiterId.removeValue(forKey: waiter.waiterId)
			}
			return prompt.waiters
		}
		if waitersToWake.isEmpty && approved {
			context.invalidate()
		}
		for waiter in waitersToWake {
			waiter.resolve(with: outcome)
		}
	}
}
