import Foundation
import Testing
@testable import LPMVault

private final class FakeServiceController: AgentServiceControlling, @unchecked Sendable {
	private let lock = NSLock()
	var currentStatus: AgentRegistrationStatus
	var registerCalls = 0
	var unregisterCalls = 0

	init(status: AgentRegistrationStatus) {
		self.currentStatus = status
	}

	var status: AgentRegistrationStatus {
		lock.withLock { currentStatus }
	}

	func register() throws {
		lock.withLock {
			registerCalls += 1
			currentStatus = .enabled
		}
	}

	func unregister() throws {
		lock.withLock {
			unregisterCalls += 1
			currentStatus = .notRegistered
		}
	}

	func openLoginItemsSettings() {}
}

private final class FakeAgentManager: AgentManaging, @unchecked Sendable {
	private let lock = NSLock()
	var snapshot: AgentManageSnapshot
	var listStateError: AgentManageError?
	var beginUpdateDrainCalls = 0

	init(snapshot: AgentManageSnapshot, listStateError: AgentManageError? = nil) {
		self.snapshot = snapshot
		self.listStateError = listStateError
	}

	func listState() throws(AgentManageError) -> AgentManageSnapshot {
		let state = lock.withLock { (snapshot, listStateError) }
		if let error = state.1 {
			throw error
		}
		return state.0
	}

	func revokeWindow(_ windowId: String) throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func revokeAllWindows(vaultId: String?) throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func revokeSession(_ sessionId: String) throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [sessionId], createdWindowId: nil, error: nil)
	}

	func revokeAllSessions(vaultId: String?) throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func invalidateVault(vaultId: String, newGeneration: UInt64) throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func releaseHeldBinding(vaultId: String, bindingId: String) throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func acknowledgeAlert(_ alertId: String) throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func clearLockedScreenCache(vaultId: String?) throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func beginUpdateDrain() throws(AgentManageError) -> AgentManageResponse {
		lock.withLock { beginUpdateDrainCalls += 1 }
		return AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func querySessionLog(homeDigest: String, vaultId: String?, sessionId: String?, limit: UInt32?) throws(AgentManageError) -> [AgentSessionLogEntry] {
		[]
	}
}

@Suite("Agent registration, manage client, and helper packaging contracts")
struct AgentManagementTests {
	private static func emptySnapshot(withOpenWindow: Bool = false) -> AgentManageSnapshot {
		let windows: [AgentApprovalWindowSummary] = withOpenWindow
			? [
				AgentApprovalWindowSummary(
					windowId: "win-1",
					vaultId: "vault-1",
					environmentClass: "development",
					appLabel: "Terminal",
					agentQualifier: nil,
					approvedAtMs: 1_000,
					lastUsedAtMs: 2_000,
					idleExpiresAtMs: 1_800_000,
					hardExpiresAtMs: 28_800_000
				)
			]
			: []
		return AgentManageSnapshot(
			windows: windows,
			sessions: [],
			alerts: [],
			observedHostsByVault: [:],
			heldBindings: [:],
			lockedCacheProjects: 0,
			lockedCacheBytes: 0,
			screenLocked: false,
			updateDraining: false,
			relayThrottled: false,
			usedPorts: 0,
			heldPorts: 0
		)
	}

	@Test func updateReregistrationDefersWhileWindowsAreOpenAndProceedsOnceIdle() throws {
		let controller = FakeServiceController(status: .enabled)
		let service = AgentRegistrationService(controller: controller)
		let busyManager = FakeAgentManager(snapshot: Self.emptySnapshot(withOpenWindow: true))

		let deferred = try service.reregisterAfterUpdateIfIdle(manageClient: busyManager)
		#expect(deferred == .deferredUntilApprovalsEnd)
		#expect(service.isUpdateReregistrationDeferred == true)
		#expect(busyManager.beginUpdateDrainCalls == 1)
		#expect(controller.registerCalls == 0)

		let idleManager = FakeAgentManager(snapshot: Self.emptySnapshot(withOpenWindow: false))
		let completed = try service.reregisterAfterUpdateIfIdle(manageClient: idleManager)
		#expect(completed == .reregistered)
		#expect(service.isUpdateReregistrationDeferred == false)
		#expect(controller.unregisterCalls == 1)
		#expect(controller.registerCalls == 1)
	}

	@Test func updateReregistrationFailsClosedWhenAgentStateCannotBeConfirmed() throws {
		let controller = FakeServiceController(status: .enabled)
		let service = AgentRegistrationService(controller: controller)
		let timedOutManager = FakeAgentManager(snapshot: Self.emptySnapshot(), listStateError: .timedOut)

		let outcome = try service.reregisterAfterUpdateIfIdle(manageClient: timedOutManager)
		#expect(outcome == .deferredUntilApprovalsEnd)
		#expect(service.isUpdateReregistrationDeferred == true)
		#expect(controller.registerCalls == 0)

		let stoppedManager = FakeAgentManager(snapshot: Self.emptySnapshot(), listStateError: .unavailable)
		let whenStopped = try service.reregisterAfterUpdateIfIdle(manageClient: stoppedManager)
		#expect(whenStopped == .reregistered)
		#expect(controller.registerCalls == 1)
	}

	@Test func manageClientEncodesSnakeCaseFieldsMatchingRustManageRequest() {
		#expect(AgentManageClient.revokeWindowBody("w1")["window_id"] as? String == "w1")
		#expect(AgentManageClient.revokeAllWindowsBody(vaultId: "v1")["vault_id"] as? String == "v1")
		#expect(AgentManageClient.revokeSessionBody("s1")["session_id"] as? String == "s1")
		#expect(AgentManageClient.revokeAllSessionsBody(vaultId: "v1")["vault_id"] as? String == "v1")
		let inv = AgentManageClient.invalidateVaultBody(vaultId: "v1", newGeneration: 7)
		#expect(inv["vault_id"] as? String == "v1")
		#expect(inv["new_generation"] as? UInt64 == 7)
		let rel = AgentManageClient.releaseHeldBindingBody(vaultId: "v1", bindingId: "b1")
		#expect(rel["vault_id"] as? String == "v1")
		#expect(rel["binding_id"] as? String == "b1")
		#expect(AgentManageClient.acknowledgeAlertBody("a1")["alert_id"] as? String == "a1")
		#expect(AgentManageClient.clearLockedScreenCacheBody(vaultId: "v1")["vault_id"] as? String == "v1")
	}

	@Test func agentAndRelayEntitlementsAndLaunchAgentPlistMatchSpec() throws {
		let packageRoot = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent()
			.deletingLastPathComponent()

		let agentEntitlementsData = try Data(contentsOf: packageRoot.appendingPathComponent("LPMVaultAgent.entitlements"))
		let agentPlist = try #require(
			try PropertyListSerialization.propertyList(from: agentEntitlementsData, format: nil) as? [String: Any]
		)
		#expect(agentPlist["com.apple.application-identifier"] as? String == "823S8YKMRW.dev.lpm.vault.agent")
		#expect(
			agentPlist["keychain-access-groups"] as? [String]
				== ["823S8YKMRW.dev.lpm.vault.broker", "823S8YKMRW.dev.lpm.vault.shared"]
		)
		#expect(agentPlist["com.apple.security.app-sandbox"] == nil)

		let relayEntitlementsData = try Data(contentsOf: packageRoot.appendingPathComponent("LPMVaultRelay.entitlements"))
		let relayPlist = try #require(
			try PropertyListSerialization.propertyList(from: relayEntitlementsData, format: nil) as? [String: Any]
		)
		#expect(relayPlist["com.apple.security.app-sandbox"] as? Bool == true)
		#expect(relayPlist["com.apple.security.network.client"] as? Bool == true)
		#expect(relayPlist["com.apple.security.network.server"] as? Bool == true)
		#expect(relayPlist["com.apple.application-identifier"] == nil)
		#expect(relayPlist["keychain-access-groups"] == nil)

		let launchAgentData = try Data(contentsOf: packageRoot.appendingPathComponent("LaunchAgents/dev.lpm.vault.agent.plist"))
		let launchAgent = try #require(
			try PropertyListSerialization.propertyList(from: launchAgentData, format: nil) as? [String: Any]
		)
		#expect(launchAgent["Label"] as? String == "dev.lpm.vault.agent")
		#expect(launchAgent["EnableTransactions"] as? Bool == true)
		#expect(launchAgent["EnablePressuredExit"] == nil)
		let machServices = try #require(launchAgent["MachServices"] as? [String: Bool])
		#expect(machServices["dev.lpm.vault.agent"] == true)
		#expect(machServices["dev.lpm.vault.agent.manage"] == true)
	}

	@Test func vaultAgentPeerRequirementTargetsExactTeamAndAgentIdentifier() {
		let req = VaultAgentPeerRequirements.agentRequirement
		#expect(req.contains("823S8YKMRW"))
		#expect(req.contains("dev.lpm.vault.agent"))
		#if !DEBUG
			#expect(req.contains("and notarized"))
		#endif
	}
}
