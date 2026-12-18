import Foundation
import Testing

@testable import LPMVault

@Suite("Multi-environment atomic bulk import")
struct MultiEnvImportTests {
	private func makeProjectFolder(vaultId: String, schemaJSON: String) throws -> URL {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("lpm-vault-multi-import-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		let lpmJSON = """
		{
			"vault": "\(vaultId)",
			"envSchema": \(schemaJSON)
		}
		"""
		try lpmJSON.write(to: dir.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
		return dir
	}

	@MainActor
	private func makeStore(project: VaultProject, service: KeychainService) throws -> VaultStore {
		let defaults = try #require(UserDefaults(suiteName: "dev.lpm.vault.tests.multi-import.\(UUID().uuidString)"))
		let store = VaultStore(
			keychainService: service,
			biometricService: MockBiometricService(),
			apiService: MockAPIService(),
			preferences: defaults
		)
		store.isUnlocked = true
		store.projects = [project]
		store.selectedProjectId = project.id
		store.selectedEnvironment = "dev"
		return store
	}

	@Test("Multi-env import requires Production confirmation, aborts all targets on one baseline mismatch or schema error, commits atomically with one history entry, and Undo restores all")
	@MainActor
	func multiEnvImportIsAtomicAndSupportsUndo() async throws {
		let vaultId = "proj-multi-import-1"
		let dir = try makeProjectFolder(
			vaultId: vaultId,
			schemaJSON: """
			{
				"vars": {
					"DB_POOL_MAX_CONNECTIONS": { "format": "integer", "min": 1 }
				}
			}
			"""
		)
		defer { try? FileManager.default.removeItem(at: dir) }

		let service = KeychainService(
			testingService: "dev.lpm.vault.multi-import.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: TestBrokerKeychainBackend()
		)
		let project = VaultProject(
			id: vaultId,
			name: "Multi App",
			path: dir.path,
			environments: [
				"dev": ["EXISTING_DEV": "dev-old", "SHARED": "same"],
				"live": ["EXISTING_LIVE": "live-old", "SHARED": "diff-in-live"],
				"staging": ["UNSELECTED": "untouched"],
			]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		let store = try makeStore(project: project, service: service)

		func historyCount() throws -> Int {
			try service.historyTimelineResult(vaultId: vaultId, filter: nil).get()?.rows.count ?? 0
		}

		let imported = ImportedEnvFile(secrets: [
			"DB_POOL_MAX_CONNECTIONS": "8",
			"SHARED": "same",
			"NEW_KEY": "added-val",
		])
		let source = EnvImportSource.file(URL(fileURLWithPath: "/tmp/multi-import.env"))

		// 1. Prepare review targeting ONLY `dev` and `live` (`staging` unselected).
		let review = try await store.prepareMultiEnvImport(
			imported, from: source, to: vaultId, environments: ["dev", "live"]
		).get()
		#expect(review.environments == ["dev", "live"])
		#expect(review.requiresProductionConfirmation == true)
		#expect(review.productionTargetEnvironments == ["live"])
		#expect(review.perEnvironment["dev"]?.unchanged.map(\.key) == ["SHARED"])
		#expect(review.perEnvironment["live"]?.changed.map(\.key) == ["SHARED"])

		// 2. Refuses commit without explicit Production confirmation.
		let unconfirmed = await store.applyMultiEnvImport(review, confirmedProduction: false)
		guard case .failure(.validationFailed) = unconfirmed else {
			Issue.record("Expected Production confirmation refusal, got \(unconfirmed)")
			return
		}

		// 3. Invalid schema value in one target aborts ALL targets cleanly.
		let badImported = ImportedEnvFile(secrets: ["DB_POOL_MAX_CONNECTIONS": "0", "OK_KEY": "ok"])
		let badReview = try await store.prepareMultiEnvImport(
			badImported, from: source, to: vaultId, environments: ["dev", "live"]
		).get()
		#expect(badReview.validation().isBlocked == true)
		let badCommit = await store.applyMultiEnvImport(badReview, confirmedProduction: true)
		guard case .failure(.validationFailed) = badCommit else {
			Issue.record("Expected schema validation refusal on multi-env commit, got \(badCommit)")
			return
		}
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["dev"]?["OK_KEY"] == nil)
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["live"]?["OK_KEY"] == nil)

		// 4. Baseline mismatch in `live` aborts BOTH `dev` and `live` with zero changes.
		var mutatedLive = project.environments
		mutatedLive["live"]?["CLI_TOUCH"] = "from-cli"
		_ = service.applyVaultTransaction(
			project: .update(vaultId: vaultId, environments: mutatedLive, source: VaultHistorySource(.set)),
			data: []
		)
		let staleCommit = await store.applyMultiEnvImport(review, confirmedProduction: true)
		#expect(staleCommit == .failure(.reviewChanged))
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["dev"]?["NEW_KEY"] == nil)

		// 5. Fresh review commits BOTH `dev` and `live` atomically in ONE history entry while leaving `staging` untouched.
		let freshReview = try await store.prepareMultiEnvImport(
			imported, from: source, to: vaultId, environments: ["dev", "live"]
		).get()
		let historyBeforeCommit = try historyCount()
		let receipt = try await store.applyMultiEnvImport(
			freshReview,
			replacingByEnv: ["live": ["SHARED"]],
			confirmedProduction: true
		).get()

		#expect(receipt.isMultiEnvironment == true)
		#expect(receipt.environments == ["dev", "live"])
		#expect(try historyCount() == historyBeforeCommit + 1)

		let afterCommit = try #require(try service.getProjectResult(vaultId: vaultId).get())
		#expect(afterCommit.environments["dev"]?["NEW_KEY"] == "added-val")
		#expect(afterCommit.environments["dev"]?["DB_POOL_MAX_CONNECTIONS"] == "8")
		#expect(afterCommit.environments["live"]?["NEW_KEY"] == "added-val")
		#expect(afterCommit.environments["live"]?["SHARED"] == "same")
		#expect(afterCommit.environments["staging"] == ["UNSELECTED": "untouched"])

		// 6. Undo restores BOTH `dev` and `live` atomically.
		let undoOutcome = await store.undoEnvironmentChange(receipt)
		#expect(undoOutcome == .saved)
		let afterUndo = try #require(try service.getProjectResult(vaultId: vaultId).get())
		#expect(afterUndo.environments["dev"]?["NEW_KEY"] == nil)
		#expect(afterUndo.environments["live"]?["NEW_KEY"] == nil)
		#expect(afterUndo.environments["live"]?["SHARED"] == "diff-in-live")
		#expect(afterUndo.environments["staging"] == ["UNSELECTED": "untouched"])
	}

	@Test("Multi-env preflight rejects payloads exceeding the 90 KiB Keychain cap or 32-op transaction cap")
	func multiEnvPreflightEnforcesPayloadAndOpCaps() {
		let huge = String(repeating: "x", count: 50_000)
		let overPayload = MultiEnvImportReview.preflightLimits(
			mergedEnvironments: ["dev": ["A": huge], "live": ["A": huge]],
			targetEnvironmentCount: 2
		)
		#expect(overPayload?.contains("90 KiB") == true)

		let overOps = MultiEnvImportReview.preflightLimits(
			mergedEnvironments: ["dev": ["A": "1"]],
			targetEnvironmentCount: 31
		)
		#expect(overOps?.contains("Too many target environments") == true)

		let ok = MultiEnvImportReview.preflightLimits(
			mergedEnvironments: ["dev": ["A": "1"], "live": ["A": "1"]],
			targetEnvironmentCount: 2
		)
		#expect(ok == nil)

		// Boundary check: raw map fits in 90 KiB, but {"environments":...} envelope pushes it over 90 KiB.
		struct Envelope: Encodable { let environments: [String: [String: String]] }
		let emptyEnvelopeBytes = (try? JSONEncoder().encode(Envelope(environments: ["dev": ["A": ""]])).count) ?? 0
		let exactBoundaryValue = String(repeating: "a", count: max(0, 90 * 1024 - emptyEnvelopeBytes + 1))
		let rawMapBytes = (try? JSONEncoder().encode(["dev": ["A": exactBoundaryValue]]).count) ?? 0
		#expect(rawMapBytes <= 90 * 1024)
		let envelopeOver = MultiEnvImportReview.preflightLimits(
			mergedEnvironments: ["dev": ["A": exactBoundaryValue]],
			targetEnvironmentCount: 1
		)
		#expect(envelopeOver?.contains("90 KiB") == true)
	}

	@Test("Multi-env import refuses commit when authority cancels the in-flight request")
	func multiEnvImportHonorsLocalEnvImportAuthorityCancellation() async throws {
		let vaultId = "proj-multi-cancel-1"
		let dir = try makeProjectFolder(vaultId: vaultId, schemaJSON: #"{ "vars": {} }"#)
		defer { try? FileManager.default.removeItem(at: dir) }

		let service = KeychainService(
			testingService: "dev.lpm.vault.multi-cancel.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: TestBrokerKeychainBackend()
		)
		let project = VaultProject(
			id: vaultId,
			name: "Cancel App",
			path: dir.path,
			environments: ["dev": ["A": "1"], "staging": ["B": "2"]]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		let coordinator = VaultPersistenceCoordinator(service: service)
		let authority = LocalEnvImportAuthority()
		let requestId = UUID()
		let targets = [
			LocalEnvImportTarget(projectId: vaultId, environment: "dev"),
			LocalEnvImportTarget(projectId: vaultId, environment: "staging"),
		]
		for target in targets {
			authority.begin(target, requestId: requestId)
		}
		// Cancel one target before persistence commits.
		authority.cancel(targets[1], requestId: requestId)

		let result = await coordinator.importSecretsMultiEnvironment(
			projectId: vaultId,
			projectName: project.name,
			projectPath: project.path,
			schemaFolder: dir.path,
			baselinesByEnvironment: ["dev": ["A": "1"], "staging": ["B": "2"]],
			secretsByEnvironment: ["dev": ["NEW": "v"], "staging": ["NEW": "v"]],
			replacingByEnvironment: [:],
			requestId: requestId,
			authority: authority,
			source: VaultHistorySource(.import),
			expectedSchemaSnapshot: nil
		)
		guard case .cancelled = result else {
			Issue.record("Expected .cancelled when authority cancels a target, got \(result)")
			return
		}
		let stored = try #require(try service.getProjectResult(vaultId: vaultId).get())
		#expect(stored.environments["dev"]?["NEW"] == nil)
		#expect(stored.environments["staging"]?["NEW"] == nil)
	}
}
