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
/// invalidates active prompts immediately when dismissed.
final class AgentApprovalCoordinator: @unchecked Sendable {
	private struct PendingWaiter {
		let waiterId: String
		let semaphore: DispatchSemaphore
		var outcome: AgentApprovalOutcome?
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
	private let lock = NSLock()
	private var activePrompts: [String: ActivePrompt] = [:]
	private var promptByWaiterId: [String: String] = [:]
	private var contextsByWindowId: [String: LAContext] = [:]

	init(core: AgentCoreEngine) {
		self.core = core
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
			for idx in prompt.waiters.indices {
				prompt.waiters[idx].outcome = outcome
				prompt.waiters[idx].semaphore.signal()
			}
		}
	}

	func cancelWaiter(_ waiterId: String) {
		let dismissed: [String]
		if let data = try? core.cancelWaiter(waiterId: waiterId),
			let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			let ids = parsed["dismissedPromptIds"] as? [String]
		{
			dismissed = ids
		} else {
			dismissed = []
		}
		if !dismissed.isEmpty {
			dismissPrompts(dismissed, outcome: .cancelled)
		}
		let waiterSem: DispatchSemaphore? = lock.withLock {
			guard let promptId = promptByWaiterId.removeValue(forKey: waiterId),
				let prompt = activePrompts[promptId],
				let idx = prompt.waiters.firstIndex(where: { $0.waiterId == waiterId })
			else {
				return nil
			}
			var waiter = prompt.waiters.remove(at: idx)
			waiter.outcome = .cancelled
			return waiter.semaphore
		}
		waiterSem?.signal()
	}

	static func promptReason(
		appLabel: String,
		agentQualifier: String?,
		projectLabel: String,
		environmentClass: String
	) -> String {
		let caller: String
		if let qualifier = agentQualifier, !qualifier.isEmpty {
			caller = "\(qualifier) in \(appLabel)"
		} else {
			caller = appLabel
		}
		let classLabel = environmentClass == "production" ? "production" : "development"
		return "Allow \(caller) to use and update \(classLabel) secrets for \(projectLabel) for up to 30 minutes of use"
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
		appLabel: String,
		agentQualifier: String?,
		currentGeneration: UInt64,
		nowMs: UInt64
	) -> AgentApprovalOutcome {
		let waiterId = UUID().uuidString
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
			let coalesced = (decisionObj["coalesced_waiter"] as? Bool)
				?? (decisionObj["coalescedWaiter"] as? Bool)
				?? false
			return waitForPrompt(
				promptId: promptId,
				waiterId: waiterId,
				coalesced: coalesced,
				reason: Self.promptReason(
					appLabel: appLabel,
					agentQualifier: agentQualifier,
					projectLabel: projectLabel,
					environmentClass: environmentClass
				)
			)

		default:
			return .unavailable("Unexpected approval window decision: \(decision)")
		}
	}

	private func waitForPrompt(
		promptId: String,
		waiterId: String,
		coalesced: Bool,
		reason: String
	) -> AgentApprovalOutcome {
		final class OutcomeBox: @unchecked Sendable {
			var outcome: AgentApprovalOutcome = .cancelled
		}
		let semaphore = DispatchSemaphore(value: 0)
		let waiter = PendingWaiter(waiterId: waiterId, semaphore: semaphore, outcome: nil)

		let (isLeader, contextToEvaluate): (Bool, LAContext?) = lock.withLock {
			if let existing = activePrompts[promptId] {
				existing.waiters.append(waiter)
				promptByWaiterId[waiterId] = promptId
				return (false, nil)
			}
			let ctx = LAContext()
			ctx.localizedCancelTitle = "Deny"
			let prompt = ActivePrompt(promptId: promptId, context: ctx)
			prompt.waiters.append(waiter)
			activePrompts[promptId] = prompt
			promptByWaiterId[waiterId] = promptId
			return (!coalesced, ctx)
		}

		if isLeader, let ctx = contextToEvaluate {
			var canEvalError: NSError?
			let policy: LAPolicy = .deviceOwnerAuthentication
			if !ctx.canEvaluatePolicy(policy, error: &canEvalError) {
				let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
				_ = try? core.resolvePrompt(promptId: promptId, approved: false, nowMs: nowMs)
				finishPrompt(promptId: promptId, approved: false, context: ctx, fallbackOutcome: .unavailable(canEvalError?.localizedDescription ?? "Authentication unavailable"))
				return .unavailable(canEvalError?.localizedDescription ?? "Authentication unavailable")
			}

			let evalBox = OutcomeBox()
			let evalDone = DispatchSemaphore(value: 0)
			let boxedCtx = SendableLAContext(raw: ctx)
			ctx.evaluatePolicy(policy, localizedReason: reason) { success, error in
				let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
				if success {
					if let data = try? self.core.resolvePrompt(promptId: promptId, approved: true, nowMs: nowMs),
						let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
						let resolved = parsed["resolved"] as? [String: Any],
						let windowId = resolved["windowId"] as? String
					{
						evalBox.outcome = .approved(windowId: windowId)
						self.finishPrompt(promptId: promptId, approved: true, windowId: windowId, context: boxedCtx.raw, fallbackOutcome: .approved(windowId: windowId))
					} else {
						boxedCtx.raw.invalidate()
						evalBox.outcome = .cancelled
						self.finishPrompt(promptId: promptId, approved: false, context: boxedCtx.raw, fallbackOutcome: .cancelled)
					}
				} else {
					boxedCtx.raw.invalidate()
					let laCode = (error as? LAError)?.code
					let outcome: AgentApprovalOutcome
					if laCode == .userCancel || laCode == .appCancel || laCode == .systemCancel {
						_ = try? self.core.resolvePrompt(promptId: promptId, approved: false, nowMs: nowMs)
						outcome = .declined(retryAfterSecs: 60)
					} else {
						_ = try? self.core.resolvePrompt(promptId: promptId, approved: false, nowMs: nowMs)
						outcome = .declined(retryAfterSecs: 60)
					}
					evalBox.outcome = outcome
					self.finishPrompt(promptId: promptId, approved: false, context: boxedCtx.raw, fallbackOutcome: outcome)
				}
				evalDone.signal()
			}
			_ = evalDone.wait(timeout: .now() + .seconds(115))
			return evalBox.outcome
		}

		let waited = semaphore.wait(timeout: .now() + .seconds(115))
		if waited == .timedOut {
			cancelWaiter(waiterId)
			return .cancelled
		}
		return lock.withLock {
			let prompt = activePrompts[promptId]
			return prompt?.waiters.first(where: { $0.waiterId == waiterId })?.outcome ?? .cancelled
		}
	}

	private func finishPrompt(
		promptId: String,
		approved: Bool,
		windowId: String? = nil,
		context: LAContext,
		fallbackOutcome: AgentApprovalOutcome
	) {
		let waitersToWake: [PendingWaiter] = lock.withLock {
			if approved, let windowId {
				contextsByWindowId[windowId] = context
			}
			guard let prompt = activePrompts.removeValue(forKey: promptId) else {
				return []
			}
			for idx in prompt.waiters.indices {
				promptByWaiterId.removeValue(forKey: prompt.waiters[idx].waiterId)
				prompt.waiters[idx].outcome = fallbackOutcome
			}
			return prompt.waiters
		}
		for waiter in waitersToWake {
			waiter.semaphore.signal()
		}
	}
}
