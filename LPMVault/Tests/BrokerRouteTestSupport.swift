import Foundation
import LocalAuthentication
import Testing

@testable import LPMVault

/// An Agent that reports the sessions a test gives it and counts how often Vault asks.
final class SessionsAgentManager: AgentManaging, @unchecked Sendable {
	private let lock = NSLock()
	private var currentSessions: [AgentActiveSessionSummary]
	private var listCalls = 0

	init(sessions: [AgentActiveSessionSummary] = []) {
		currentSessions = sessions
	}

	var sessions: [AgentActiveSessionSummary] {
		get { lock.withLock { currentSessions } }
		set { lock.withLock { currentSessions = newValue } }
	}

	var listStateCalls: Int { lock.withLock { listCalls } }

	static func session(vaultId: String, environment: String, id: String = UUID().uuidString) -> AgentActiveSessionSummary {
		AgentActiveSessionSummary(
			sessionId: id, vaultId: vaultId, environment: environment, environmentClass: "development",
			appLabel: "Terminal", agentQualifier: nil, projectRoot: nil, commandLabel: "lpm dev",
			openedAtMs: 0, lastUsedAtMs: 0, expiresAtMs: 0, pgBindingCount: 0, httpBindingCount: 1,
			touchedDatabases: [], bindingUseCounts: [:]
		)
	}

	func listState() throws(AgentManageError) -> AgentManageSnapshot {
		lock.withLock {
			listCalls += 1
			return AgentManageSnapshot(
				windows: [], sessions: currentSessions, alerts: [], observedHostsByVault: [:], heldBindings: [:],
				lockedCacheProjects: 0, lockedCacheBytes: 0, screenLocked: false, updateDraining: false,
				relayThrottled: false, usedPorts: 0, heldPorts: 0
			)
		}
	}

	private var ok: AgentManageResponse {
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func revokeWindow(_ windowId: String) throws(AgentManageError) -> AgentManageResponse { ok }
	func revokeAllWindows(vaultId: String?) throws(AgentManageError) -> AgentManageResponse { ok }
	func revokeSession(_ sessionId: String) throws(AgentManageError) -> AgentManageResponse { ok }
	func revokeAllSessions(vaultId: String?) throws(AgentManageError) -> AgentManageResponse { ok }
	func invalidateVault(vaultId: String, newGeneration: UInt64) throws(AgentManageError) -> AgentManageResponse { ok }
	func releaseHeldBinding(vaultId: String, bindingId: String) throws(AgentManageError) -> AgentManageResponse { ok }
	func acknowledgeAlert(_ alertId: String) throws(AgentManageError) -> AgentManageResponse { ok }
	func clearLockedScreenCache(vaultId: String?) throws(AgentManageError) -> AgentManageResponse { ok }
	func beginUpdateDrain() throws(AgentManageError) -> AgentManageResponse { ok }
	func querySessionLog(homeDigest: String, vaultId: String?, sessionId: String?, limit: UInt32?) throws(AgentManageError) -> [AgentSessionLogEntry] { [] }
}

/// A protected project whose lpm.json asks for three keys through LPM: OpenAI in
/// dev, prepared with no key stored; Cloudflare in live, approved for zone A
/// while the public CLOUDFLARE_ZONE_ID now names zone B; and PostgreSQL in live, approved.
enum BrokerRouteFixture {
	static let projectID = "brokerage-demo"
	static let zoneA = "0123456789abcdef0123456789abcdef"
	static let zoneB = "fedcba9876543210fedcba9876543210"
	static let cloudflareBindingID = "bind-cf-route"
	static let postgresBindingID = "bind-pg-route"

	static let lpmJSON = """
		{
			"brokerRequests": {
				"version": 1,
				"environments": {
					"dev": {
						"OPENAI_API_KEY": { "presetId": "openai", "action": "use-api" }
					},
					"live": {
						"CLOUDFLARE_API_TOKEN": { "presetId": "cloudflare", "action": "read-dns-records", "reason": "Reads DNS records for the status page" },
						"DATABASE_URL": { "presetId": "postgresql", "action": "connect-read-only" }
					}
				}
			}
		}
		"""

	struct Made {
		let store: VaultStore
		let project: VaultProject
		let folder: URL
		let agent: SessionsAgentManager
		let biometric: MockBiometricService
		let brokerBackend: GatedBrokerBackend
		let revealGate: BrokerRevealGate
		let defaults: UserDefaults
		let suiteName: String

		@MainActor
		func cleanUp() {
			revealGate.release()
			store.lock()
			defaults.removePersistentDomain(forName: suiteName)
			try? FileManager.default.removeItem(at: folder)
		}
	}

	/// The store with the project loaded, protected, and its two bindings converted.
	/// With `timer`, the store's timers run on it instead of the real clock.
	@MainActor
	static func make(
		lpmJSON: String = lpmJSON,
		approvedZone: String = zoneA,
		extraValues: [String: [String: String]] = [:],
		postgresDiscreteKeys: ProjectBindingsRecord.PgDiscreteKeys? = nil,
		protects: Bool = true,
		agent: SessionsAgentManager = SessionsAgentManager(),
		timer: ManualTimer? = nil
	) async throws -> Made {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-vault-route-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		try lpmJSON.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
		var environments = [
			"dev": ["DB_POOL_MAX_CONNECTIONS": "6"],
			"live": ["CLOUDFLARE_ZONE_ID": zoneB, "DB_POOL_MAX_CONNECTIONS": "12"],
		]
		for (environment, values) in extraValues {
			environments[environment, default: [:]].merge(values) { _, extra in extra }
		}
		let project = VaultProject(id: projectID, name: "Brokerage Demo", path: folder.path, environments: environments)
		let suiteName = "dev.lpm.vault.route.\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: suiteName))
		defaults.removePersistentDomain(forName: suiteName)
		let brokerBackend = GatedBrokerBackend()
		let revealGate = BrokerRevealGate()
		let innerService = KeychainService(testingService: suiteName, backend: InMemoryKeychainBackend(), brokerBackend: brokerBackend)
		let service = GatedRevealKeychainService(inner: innerService, revealGate: revealGate)
		guard case .success = service.createEnvironments(vaultId: project.id, projectName: project.name, projectPath: project.path,
			environments: project.environments, source: VaultHistorySource(.set))
		else { throw KeychainError.encodingFailed }
		let biometric = MockBiometricService()
		let store = VaultStore(
			keychainService: service,
			biometricService: biometric,
			apiService: MockAPIService(),
			preferences: defaults,
			autoLockSleep: { duration in
				if let timer { try await timer.sleep(duration) } else { try await Task.sleep(for: duration) }
			},
			autoLockNow: { timer?.clock.value ?? ProcessInfo.processInfo.systemUptime },
			settings: VaultSettings(defaults: defaults)
		)
		store.agentManageClient = agent
		store.isUnlocked = true
		store.projects = [project]
		// Selected as a test does, without a user's open, which would start the auto-lock and reload the project.
		store.selectedProjectId = project.id
		store.selectedEnvironment = "live"
		// Bindings need secret hiding, so an unprotected project has none.
		if protects {
			_ = await store.setProjectHidingEnabled(true, for: project)
			_ = await store.setKeysPublic(["CLOUDFLARE_ZONE_ID"], in: "live", for: project)
			let parsed = try #require(PostgresCredentialParser.parse("postgresql://reader:pg_route_password@db-a.example:5432/app"))
			let result = await store.convertToBrokered(VaultBrokerConversionRequest(
				vaultId: project.id,
				projectLabel: project.name,
				bindings: [cloudflareBinding(zone: approvedZone), postgresBinding(parsed, discreteKeys: postgresDiscreteKeys)],
				secrets: [
					.init(bindingId: cloudflareBindingID, secret: SecretBytes(utf8: "cf_route_secret_v1")),
					.init(bindingId: postgresBindingID, secret: SecretBytes(utf8: parsed.password)),
				],
				home: store.lpmHome
			))
			guard case .success = result else {
				Issue.record("Converting the fixture's bindings failed: \(result)")
				throw CancellationError()
			}
		}
		return Made(store: store, project: try #require(store.projects.first { $0.id == project.id }), folder: folder, agent: agent,
			biometric: biometric, brokerBackend: brokerBackend, revealGate: revealGate, defaults: defaults, suiteName: suiteName)
	}

	static func cloudflareBinding(zone: String, admin: Bool = false) -> ProjectBindingsRecord.BindingRecord {
		ProjectBindingsRecord.BindingRecord(
			id: cloudflareBindingID,
			generation: 1,
			environment: "live",
			key: "CLOUDFLARE_API_TOKEN",
			label: "Cloudflare · Read DNS records",
			hiddenForm: "cf_lpm*** → api.cloudflare.com",
			placeholderShape: "cf_lpm",
			credentialGroup: nil,
			state: .active,
			policy: .init(),
			spec: .http(.init(
				hosts: ["api.cloudflare.com"],
				placements: [.authorizationBearer],
				pathPolicy: .allowList(allowed: [.init(methods: ["GET"], pathPrefix: "/client/v4/zones/\(zone)/dns_records", exact: true)]),
				presetId: "cloudflare",
				placeholder: .prefixed(prefix: "cf_lpm_", charset: .alphanumeric, length: 40),
				upstreamTrust: .bundledRoots,
				isAdminClass: admin
			))
		)
	}

	static func postgresBinding(_ parsed: ParsedPostgresCredential, discreteKeys: ProjectBindingsRecord.PgDiscreteKeys? = nil)
		-> ProjectBindingsRecord.BindingRecord
	{
		ProjectBindingsRecord.BindingRecord(
			id: postgresBindingID,
			generation: 1,
			environment: "live",
			key: "DATABASE_URL",
			label: parsed.targetLabel,
			hiddenForm: parsed.hiddenDisplayForm,
			placeholderShape: "postgresql-stand-in",
			credentialGroup: parsed.credentialGroupKey,
			state: .active,
			policy: .init(),
			spec: .postgresql(.init(
				host: parsed.host,
				port: parsed.port,
				database: parsed.database,
				user: parsed.username,
				provider: parsed.provider,
				mode: parsed.connectionMode,
				urlSyntax: discreteKeys == nil ? .uri : .discreteVars,
				keptParams: parsed.keptParameters,
				upstreamAuth: parsed.upstreamAuth,
				requireChannelBinding: parsed.requireChannelBinding,
				requireAuth: parsed.requireAuth,
				plaintextLoopback: parsed.plaintextLoopback,
				trust: .bundledRoots,
				routingOptions: parsed.routingOptions,
				discreteKeys: discreteKeys
			))
		)
	}
}

/// A background helper that's always on, so setup never waits on Login Items.
struct EnabledHelperController: AgentServiceControlling {
	var status: AgentRegistrationStatus { .enabled }
	func register() throws {}
	func unregister() throws {}
	func openLoginItemsSettings() {}
}

/// Suspends brokered credential reveals outside `VaultKeychainTransactionLock`
/// so parallel tests acquiring the transaction lock on MainActor never deadlock.
final class BrokerRevealGate: @unchecked Sendable {
	private let lock = NSLock()
	private var gate: DispatchSemaphore?
	private var held = false

	var isHolding: Bool { lock.withLock { held } }

	func hold() { lock.withLock { gate = DispatchSemaphore(value: 0) } }

	func release() {
		let waiting = lock.withLock { () -> DispatchSemaphore? in
			defer { gate = nil }
			return gate
		}
		waiting?.signal()
	}

	func waitIfHeld() {
		let waiting = lock.withLock { () -> DispatchSemaphore? in
			held = gate != nil
			return gate
		}
		waiting?.wait()
		lock.withLock { held = false }
	}
}

/// Forwarding KeychainService wrapper that applies `BrokerRevealGate` before
/// entering the inner `KeychainService` transaction lock.
final class GatedRevealKeychainService: KeychainServiceProtocol, @unchecked Sendable {
	private let inner: KeychainService
	private let revealGate: BrokerRevealGate

	init(inner: KeychainService, revealGate: BrokerRevealGate) {
		self.inner = inner
		self.revealGate = revealGate
	}

	func cliAccessResult(vaultId: String) -> Result<VaultCliAccess, KeychainError> { inner.cliAccessResult(vaultId: vaultId) }
	func cliAccessResults(vaultIds: [String]) -> Result<[String: VaultCliAccess], KeychainError> { inner.cliAccessResults(vaultIds: vaultIds) }
	func readableCliAccess(vaultIds: [String]) -> Result<[String: VaultCliAccess], KeychainError> { inner.readableCliAccess(vaultIds: vaultIds) }
	func setCliAccess(vaultId: String, access: VaultCliAccess) -> Result<VaultCliAccess, KeychainError> { inner.setCliAccess(vaultId: vaultId, access: access) }
	func setAuthenticationContext(_ context: LAContext?) { inner.setAuthenticationContext(context) }
	func withKeychainTransaction<T>(_ operation: () -> T) -> Result<T, KeychainError> { inner.withKeychainTransaction(operation) }
	func listProjectMetadataResult() -> Result<[VaultProjectMetadata], KeychainError> { inner.listProjectMetadataResult() }
	func projectMetadataResult(vaultId: String) -> Result<VaultProjectMetadata?, KeychainError> { inner.projectMetadataResult(vaultId: vaultId) }
	func getProjectResult(vaultId: String) -> Result<VaultProject?, KeychainError> { inner.getProjectResult(vaultId: vaultId) }
	func getProjectResultWithoutPrompting(vaultId: String) -> Result<VaultProject?, KeychainError> { inner.getProjectResultWithoutPrompting(vaultId: vaultId) }
	func projectStatesResult(vaultIds: [String]) -> Result<VaultProjectStates, KeychainError> { inner.projectStatesResult(vaultIds: vaultIds) }
	func repairCompanionData(vaultId: String, reviewed: CompanionEngine.Assessment) -> Result<CompanionRepairOutcome, KeychainError> { inner.repairCompanionData(vaultId: vaultId, reviewed: reviewed) }
	func maintainCompanionStorage() -> Result<CompanionMaintenance, KeychainError> { inner.maintainCompanionStorage() }
	func authorizeValuesLeaving(vaultId: String) -> Result<Void, KeychainError> { inner.authorizeValuesLeaving(vaultId: vaultId) }
	func backupCompanionNotesResult() -> Result<VaultBackupCompanionNotes, KeychainError> { inner.backupCompanionNotesResult() }
	func createEnvironments(vaultId: String, projectName: String, projectPath: String, environments: [String: [String: String]], source: VaultHistorySource) -> KeychainResult {
		inner.createEnvironments(vaultId: vaultId, projectName: projectName, projectPath: projectPath, environments: environments, source: source)
	}
	func removeFromSidebar(vaultId: String) -> Bool { inner.removeFromSidebar(vaultId: vaultId) }
	func backupInventoryResult() -> Result<VaultBackupInventory, KeychainError> { inner.backupInventoryResult() }
	func storedVaultIdsResult() -> Result<Set<String>, KeychainError> { inner.storedVaultIdsResult() }
	func createRestoredProjectResult(_ project: VaultProject, listed: Bool, source: VaultHistorySource) -> KeychainResult {
		inner.createRestoredProjectResult(project, listed: listed, source: source)
	}
	func mergeRestoredProjectResult(vaultId: String, expected: [String: [String: String]], merged: [String: [String: String]], additionalMutations: [VaultKeychainMutation], source: VaultHistorySource) -> VaultRestoreWriteResult {
		inner.mergeRestoredProjectResult(vaultId: vaultId, expected: expected, merged: merged, additionalMutations: additionalMutations, source: source)
	}
	func existingVaultPayloads(vaultIds: [String]) -> Result<Set<String>, KeychainError> { inner.existingVaultPayloads(vaultIds: vaultIds) }
	func isCLIFolderLinkedResult(_ folder: String, vaultId: String) -> Result<Bool, KeychainError> { inner.isCLIFolderLinkedResult(folder, vaultId: vaultId) }
	func linkCLIFolderResult(_ folder: String, vaultId: String, unlinkingFrom previousVaultId: String?) -> Result<Void, KeychainError> {
		inner.linkCLIFolderResult(folder, vaultId: vaultId, unlinkingFrom: previousVaultId)
	}
	func takeHistoryOutcomes() -> [String: VaultHistoryOutcome] { inner.takeHistoryOutcomes() }
	func historyStateResult(vaultId: String) -> Result<VaultHistoryState, KeychainError> { inner.historyStateResult(vaultId: vaultId) }
	func historyUsageResult() -> Result<VaultHistoryUsage?, KeychainError> { inner.historyUsageResult() }
	func historyTimelineResult(vaultId: String, filter: HistoryEngine.Filter?) -> Result<HistoryEngine.Timeline?, KeychainError> { inner.historyTimelineResult(vaultId: vaultId, filter: filter) }
	func historyOverviewResult(vaultId: String, filter: HistoryEngine.Filter?) -> Result<VaultHistoryOverview, KeychainError> { inner.historyOverviewResult(vaultId: vaultId, filter: filter) }
	func historyKeyChangesResult(vaultId: String, key: String, environments: [String], limit: Int) -> Result<[String: [HistoryEngine.Entry]], KeychainError> {
		inner.historyKeyChangesResult(vaultId: vaultId, key: key, environments: environments, limit: limit)
	}
	func historyRevealResult(vaultId: String, ids: [String]) -> Result<HistoryEngine.Answer<[HistoryEngine.Entry]>, KeychainError> { inner.historyRevealResult(vaultId: vaultId, ids: ids) }
	func historyRollbackPlanResult(vaultId: String, target: HistoryEngine.RollbackTarget) -> Result<HistoryEngine.Answer<HistoryEngine.Plan>, KeychainError> { inner.historyRollbackPlanResult(vaultId: vaultId, target: target) }
	func historyRolledBackEnvironmentsResult(vaultId: String, target: HistoryEngine.RollbackTarget, fingerprint: String, skipped: [(environment: Int, row: Int)], keepEmpty: [Int]) -> Result<HistoryOperations.RolledBack, KeychainError> {
		inner.historyRolledBackEnvironmentsResult(vaultId: vaultId, target: target, fingerprint: fingerprint, skipped: skipped, keepEmpty: keepEmpty)
	}
	func historyRemovalReviewResult(vaultId: String, entry: String, environment: String, key: String, side: String) -> Result<HistoryEngine.Review, KeychainError> {
		inner.historyRemovalReviewResult(vaultId: vaultId, entry: entry, environment: environment, key: key, side: side)
	}
	func removeFromHistoryResult(vaultId: String, review: HistoryEngine.Review, selection: [Int]) -> Result<Void, KeychainError> {
		inner.removeFromHistoryResult(vaultId: vaultId, review: review, selection: selection)
	}
	func setHistoryEnabledResult(vaultId: String, enabled: Bool) -> Result<Void, KeychainError> { inner.setHistoryEnabledResult(vaultId: vaultId, enabled: enabled) }
	func historyUpkeepResult(raising: Bool) -> Result<HistoryOperations.Upkeep, KeychainError> { inner.historyUpkeepResult(raising: raising) }
	func maintainAfterUnlockResult(raisingHistoryRings: Bool) -> (companion: Result<CompanionMaintenance, KeychainError>, history: Result<HistoryOperations.Upkeep, KeychainError>) {
		inner.maintainAfterUnlockResult(raisingHistoryRings: raisingHistoryRings)
	}
	func applyVaultTransaction(project: VaultProjectKeychainMutation?, data: [VaultKeychainMutation]) -> KeychainResult {
		inner.applyVaultTransaction(project: project, data: data)
	}
	func readDataResult(account: String) -> Result<Data?, KeychainError> { inner.readDataResult(account: account) }
	@discardableResult func writeData(account: String, data: Data) -> Bool { inner.writeData(account: account, data: data) }
	@discardableResult func deleteData(account: String) -> Bool { inner.deleteData(account: account) }
	func readAppItem(_ store: AppKeychainStore, account: String) -> Result<Data?, KeychainError> { inner.readAppItem(store, account: account) }
	func writeAppItem(_ store: AppKeychainStore, account: String, data: Data) -> Result<Void, KeychainError> { inner.writeAppItem(store, account: account, data: data) }
	func insertAppItem(_ store: AppKeychainStore, account: String, data: Data) -> Result<Bool, KeychainError> { inner.insertAppItem(store, account: account, data: data) }
	func deleteAppItem(_ store: AppKeychainStore, account: String) -> Result<Void, KeychainError> { inner.deleteAppItem(store, account: account) }
	func appItemAccounts(_ store: AppKeychainStore) -> Result<[String], KeychainError> { inner.appItemAccounts(store) }
	func enableProtectionResult(vaultId: String, record: ProtectionRecord, home: LPMHome) -> Result<ProtectionRecord, KeychainError> {
		inner.enableProtectionResult(vaultId: vaultId, record: record, home: home)
	}
	func disableProtectionResult(vaultId: String) -> Result<Void, KeychainError> { inner.disableProtectionResult(vaultId: vaultId) }
	func protectionRecordResult(vaultId: String) -> Result<ProtectionRecord?, KeychainError> { inner.protectionRecordResult(vaultId: vaultId) }
	func brokerBindingsResult(vaultId: String) -> Result<ProjectBindingsRecord?, KeychainError> { inner.brokerBindingsResult(vaultId: vaultId) }
	func personalOverridePresenceResult(vaultId: String) -> Result<[String: PersonalOverrideKeyPresence], KeychainError> { inner.personalOverridePresenceResult(vaultId: vaultId) }
	func protectionAndBrokerStateResult(vaultId: String) -> (protection: Result<ProtectionRecord?, KeychainError>, bindings: Result<ProjectBindingsRecord?, KeychainError>) {
		inner.protectionAndBrokerStateResult(vaultId: vaultId)
	}
	func hasBrokeredBindingsResult(vaultId: String) -> Result<Bool, KeychainError> { inner.hasBrokeredBindingsResult(vaultId: vaultId) }
	func convertToBrokeredResult(_ request: VaultBrokerConversionRequest) -> Result<VaultBrokerConversionResult, KeychainError> { inner.convertToBrokeredResult(request) }
	func updateBrokeredBindingResult(vaultId: String, binding: ProjectBindingsRecord.BindingRecord) -> Result<ProjectBindingsRecord, KeychainError> {
		inner.updateBrokeredBindingResult(vaultId: vaultId, binding: binding)
	}
	func replaceBrokeredCredentialResult(vaultId: String, bindingId: String, newSecret: SecretBytes, updatedBinding: ProjectBindingsRecord.BindingRecord?) -> Result<ProjectBindingsRecord, KeychainError> {
		inner.replaceBrokeredCredentialResult(vaultId: vaultId, bindingId: bindingId, newSecret: newSecret, updatedBinding: updatedBinding)
	}
	func revealBrokeredCredentialResult(vaultId: String, bindingId: String) -> Result<SecretBytes, KeychainError> {
		revealGate.waitIfHeld()
		return inner.revealBrokeredCredentialResult(vaultId: vaultId, bindingId: bindingId)
	}
	func removeBrokeredBindingResult(vaultId: String, bindingId: String) -> Result<Void, KeychainError> {
		inner.removeBrokeredBindingResult(vaultId: vaultId, bindingId: bindingId)
	}
	func backupBrokerCredentialsResult(vaultIds: [String]) -> Result<[BackupKeys.BrokerCredential], KeychainError> { inner.backupBrokerCredentialsResult(vaultIds: vaultIds) }
	func preflightCreateRestoredProjectResult(_ project: VaultProject) -> VaultRestoreWriteResult? { inner.preflightCreateRestoredProjectResult(project) }
	func preflightMergeRestoredProjectResult(vaultId: String, expected: [String: [String: String]], merged: [String: [String: String]]) -> VaultRestoreWriteResult? {
		inner.preflightMergeRestoredProjectResult(vaultId: vaultId, expected: expected, merged: merged)
	}
	func restoreProtectedProjectResult(vaultId: String, backupRawEnvironments: [String: [String: String]], finalRawEnvironments: [String: [String: String]], payload: VaultProtectedRestorePayload, isNewProject: Bool, isListedCreate: Bool, preflightValues: () -> VaultRestoreWriteResult?, writeValues: () -> VaultRestoreWriteResult) -> VaultRestoreWriteResult {
		inner.restoreProtectedProjectResult(vaultId: vaultId, backupRawEnvironments: backupRawEnvironments, finalRawEnvironments: finalRawEnvironments, payload: payload, isNewProject: isNewProject, isListedCreate: isListedCreate, preflightValues: preflightValues, writeValues: writeValues)
	}
	func writePairingAllowanceResult(code: String, principal: String, origin: String, expiresAt: UInt64) -> Result<Void, KeychainError> {
		inner.writePairingAllowanceResult(code: code, principal: principal, origin: origin, expiresAt: expiresAt)
	}
}

/// Counts credential reads in the broker backend without holding the transaction lock.
final class GatedBrokerBackend: BrokerKeychainItemBackend, @unchecked Sendable {
	private let inner = TestBrokerKeychainBackend()
	private let lock = NSLock()
	private var reads = 0

	/// How many credentials were read.
	var secretReads: Int { lock.withLock { reads } }

	func read(account: String) throws -> Data? { try inner.read(account: account) }

	func readSecret(account: String) throws -> SecretBytes? {
		lock.withLock { reads += 1 }
		return try inner.readSecret(account: account)
	}

	func write(account: String, data: Data, access: VaultCliAccess) throws { try inner.write(account: account, data: data, access: access) }
	func writeSecret(account: String, secret: SecretBytes, access: VaultCliAccess) throws {
		try inner.writeSecret(account: account, secret: secret, access: access)
	}
	func delete(account: String) throws -> Bool { try inner.delete(account: account) }
	func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] { try inner.listing() }
	func cliAccess(account: String) throws -> VaultCliAccess { try inner.cliAccess(account: account) }
	@discardableResult
	func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess {
		try inner.setCliAccess(account: account, access: access)
	}
	func setCliAccessIfPresent(account: String, access: VaultCliAccess) throws -> Bool {
		try inner.setCliAccessIfPresent(account: account, access: access)
	}
	func probe(account: String, openAccounts: [String]) -> KeychainProbeOutcome {
		inner.probe(account: account, openAccounts: openAccounts)
	}
}
