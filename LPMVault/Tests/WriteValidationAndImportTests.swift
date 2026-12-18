import Foundation
import Testing

@testable import LPMVault

@Suite("Vault write validation and hardened single-environment import")
struct WriteValidationAndImportTests {
	private func isolatedDefaults() throws -> UserDefaults {
		let suite = "dev.lpm.vault.tests.write-validation.\(UUID().uuidString)"
		return try #require(UserDefaults(suiteName: suite))
	}

	private func makeProjectFolder(vaultId: String, schemaJSON: String) throws -> URL {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("lpm-vault-write-val-\(UUID().uuidString)")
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
	private func makeStore(
		project: VaultProject,
		service: KeychainService
	) throws -> VaultStore {
		let defaults = try isolatedDefaults()
		let settings = VaultSettings(defaults: defaults)
		let store = VaultStore(
			keychainService: service,
			biometricService: MockBiometricService(),
			apiService: MockAPIService(),
			preferences: defaults,
			settings: settings
		)
		store.isUnlocked = true
		store.projects = [project]
		store.selectedProjectId = project.id
		store.selectedEnvironment = "default"
		return store
	}

	@Test("Vault Add, Edit, Raw Text, and Rename reject invalid pool size without changing values or history and accept valid values")
	@MainActor
	func addEditRawTextAndRenameEnforceSchemaValidation() async throws {
		let vaultId = "proj-write-val-1"
		let dir = try makeProjectFolder(
			vaultId: vaultId,
			schemaJSON: """
			{
				"vars": {
					"DB_POOL_MAX_CONNECTIONS": { "format": "integer", "min": 1 },
					"UNRELATED_REQUIRED": { "required": true }
				}
			}
			"""
		)
		defer { try? FileManager.default.removeItem(at: dir) }

		let service = KeychainService(
			testingService: "dev.lpm.vault.write-val.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: TestBrokerKeychainBackend()
		)
		let project = VaultProject(
			id: vaultId,
			name: "Pool App",
			path: dir.path,
			environments: ["default": ["RAW_ZERO": "0"]]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		let store = try makeStore(project: project, service: service)

		func historyCount() throws -> Int {
			try service.historyTimelineResult(vaultId: vaultId, filter: nil).get()?.rows.count ?? 0
		}

		// 1. Add with invalid value 0 fails and creates no history entry.
		let historyBefore = try historyCount()
		let badAdd = await store.addSecret(
			to: vaultId,
			environment: "default",
			key: "DB_POOL_MAX_CONNECTIONS",
			value: "0"
		)
		guard case .failure(.validationFailed(let addMsg)) = badAdd else {
			Issue.record("Expected validationFailed on Add 0, got \(badAdd)")
			return
		}
		#expect(addMsg.contains("DB_POOL_MAX_CONNECTIONS"))
		#expect(!addMsg.contains("0"))
		#expect(try historyCount() == historyBefore)

		// Valid Add 6 succeeds despite UNRELATED_REQUIRED being unset.
		let goodAdd = await store.addSecret(
			to: vaultId,
			environment: "default",
			key: "DB_POOL_MAX_CONNECTIONS",
			value: "6"
		)
		#expect(goodAdd == .success)
		let historyAfterAdd = try historyCount()
		#expect(historyAfterAdd == historyBefore + 1)

		// 2. Edit 6 -> 0 fails, leaves 6 stored, and creates no history entry.
		let latestAfterAdd = try #require(store.projects.first(where: { $0.id == vaultId }))
		let badEdit = VaultKeyEdit(
			key: "DB_POOL_MAX_CONNECTIONS",
			environments: latestAfterAdd.environments,
			newKey: "DB_POOL_MAX_CONNECTIONS",
			values: ["default": "0"]
		)
		do {
			try await store.saveKeyEdit(badEdit, in: vaultId)
			Issue.record("Expected saveKeyEdit 6 -> 0 to throw")
		} catch {
			#expect(error.localizedDescription.contains("DB_POOL_MAX_CONNECTIONS"))
		}
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["default"]?["DB_POOL_MAX_CONNECTIONS"] == "6")
		#expect(try historyCount() == historyAfterAdd)

		// Valid Edit 6 -> 9 succeeds.
		let goodEdit = VaultKeyEdit(
			key: "DB_POOL_MAX_CONNECTIONS",
			environments: latestAfterAdd.environments,
			newKey: "DB_POOL_MAX_CONNECTIONS",
			values: ["default": "9"]
		)
		try await store.saveKeyEdit(goodEdit, in: vaultId)
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["default"]?["DB_POOL_MAX_CONNECTIONS"] == "9")
		let historyAfterEdit = try historyCount()

		// 3. Raw text mutation setting DB_POOL_MAX_CONNECTIONS=0 fails cleanly with no history entry.
		let latestAfterEdit = try #require(store.projects.first(where: { $0.id == vaultId }))
		let coordinator = VaultPersistenceCoordinator(service: service)
		let rawBad = await coordinator.mutateProject(
			projectId: vaultId,
			expectedName: latestAfterEdit.name,
			expectedPath: latestAfterEdit.path,
			mutation: .restoreEnvironment(
				name: "default",
				expectedSecrets: latestAfterEdit.environments["default"] ?? [:],
				restored: ["RAW_ZERO": "0", "DB_POOL_MAX_CONNECTIONS": "0"],
				source: VaultHistorySource(.rawEdit)
			)
		)
		guard case .validationFailed(let rawMsg) = rawBad else {
			Issue.record("Expected validationFailed on Raw Text 0, got \(rawBad)")
			return
		}
		#expect(rawMsg.contains("DB_POOL_MAX_CONNECTIONS"))
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["default"]?["DB_POOL_MAX_CONNECTIONS"] == "9")
		#expect(try historyCount() == historyAfterEdit)

		// 4. Coordinated Rename of RAW_ZERO=0 onto a key whose schema rule requires min: 1 fails without mutating Keychain or lpm.json.
		let schemaWithTarget = """
		{
			"vault": "\(vaultId)",
			"envSchema": {
				"vars": {
					"DB_POOL_MAX_CONNECTIONS": { "format": "integer", "min": 1 },
					"TARGET_MIN_ONE": { "format": "integer", "min": 1 },
					"UNRELATED_REQUIRED": { "required": true }
				}
			}
		}
		"""
		try schemaWithTarget.write(to: dir.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
		let lpmBeforeRename = try String(contentsOf: dir.appendingPathComponent("lpm.json"), encoding: .utf8)
		let renameEdit = VaultKeyEdit(
			key: "RAW_ZERO",
			environments: latestAfterEdit.environments,
			newKey: "TARGET_MIN_ONE",
			values: [:]
		)
		let renameResult = coordinator.coordinatedKeyRename(
			project: latestAfterEdit,
			edit: renameEdit,
			change: ProjectEnvSchemaFile.Change(rename: .init(from: "RAW_ZERO", to: "TARGET_MIN_ONE")),
			folder: dir.path
		)
		guard case .failure(.refused(let renameMsg)) = renameResult else {
			Issue.record("Expected refused on invalid rename, got \(renameResult)")
			return
		}
		#expect(renameMsg.contains("TARGET_MIN_ONE"))
		#expect(try String(contentsOf: dir.appendingPathComponent("lpm.json"), encoding: .utf8) == lpmBeforeRename)
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["default"]?["RAW_ZERO"] == "0")
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["default"]?["TARGET_MIN_ONE"] == nil)
	}

	@Test("Single-environment import classifies add, change, unchanged, invalid, and Through LPM blocked rows and enforces validation when review is skipped")
	@MainActor
	func singleEnvironmentImportValidationAndBrokeredBlocking() async throws {
		let vaultId = "proj-import-val-1"
		let dir = try makeProjectFolder(
			vaultId: vaultId,
			schemaJSON: """
			{
				"vars": {
					"DB_POOL_MAX_CONNECTIONS": { "format": "integer", "min": 1 },
					"API_URL": { "format": "url" },
					"APP_NAME": {}
				}
			}
			"""
		)
		defer { try? FileManager.default.removeItem(at: dir) }

		let service = KeychainService(
			testingService: "dev.lpm.vault.import-val.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: TestBrokerKeychainBackend()
		)
		let project = VaultProject(
			id: vaultId,
			name: "Import App",
			path: dir.path,
			environments: [
				"default": [
					"DB_POOL_MAX_CONNECTIONS": "6",
					"UNCHANGED_KEY": "same",
					"STRIPE_SECRET_KEY": "sk_" + "test_1234567890",
				]
			]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		let store = try makeStore(project: project, service: service)
		let enable = await store.setProjectHidingEnabled(true, for: project)
		guard case .success = enable else {
			Issue.record("Expected hiding enable to succeed: \(enable)")
			return
		}
		let stripeBinding = ProjectBindingsRecord.BindingRecord(
			id: "b-stripe",
			generation: 1,
			environment: "default",
			key: "STRIPE_SECRET_KEY",
			label: "Stripe",
			hiddenForm: "sk_" + "test_lpm*** → api.stripe.com",
			placeholderShape: "sk_" + "test_lpm",
			credentialGroup: nil,
			state: .active,
			policy: .init(),
			spec: .http(.init(
				hosts: ["api.stripe.com"],
				placements: [.authorizationBearer],
				presetId: "stripe",
				placeholder: .prefixed(prefix: "sk_" + "test_lpm", charset: .alphanumeric, length: 48)
			))
		)
		let secretRaw = "sk_" + "test_1234567890"
		let secretBytes = Data(secretRaw.utf8).withUnsafeBytes { SecretBytes(copying: $0) }
		let convertResult = await store.convertToBrokered(VaultBrokerConversionRequest(
			vaultId: project.id,
			projectLabel: project.name,
			bindings: [stripeBinding],
			secrets: [.init(bindingId: "b-stripe", secret: secretBytes)],
			purgeValues: [secretBytes]
		))
		guard case .success = convertResult else {
			Issue.record("Expected conversion to succeed: \(convertResult)")
			return
		}

		let canary = "CANARY_SECRET_NOT_URL_999"
		let imported = ImportedEnvFile(
			secrets: [
				"APP_NAME": "demo",
				"API_URL": canary,
				"DB_POOL_MAX_CONNECTIONS": "0",
				"UNCHANGED_KEY": "same",
				"STRIPE_SECRET_KEY": "sk_" + "test_overwrite_attempt",
			],
			byteCount: 128
		)
		let prepared = await store.prepareEnvImport(
			imported, from: .pastedText, to: vaultId, environment: "default", creating: false
		)
		guard case .success(let review) = prepared else {
			Issue.record("Expected prepareEnvImport to succeed, got \(prepared)")
			return
		}
		#expect(review.addedKeys == ["APP_NAME", "API_URL"])
		#expect(review.changedKeys == ["DB_POOL_MAX_CONNECTIONS"])
		#expect(review.unchanged.map(\.key) == ["UNCHANGED_KEY"])
		#expect(review.blockedBrokered.map(\.key) == ["STRIPE_SECRET_KEY"])

		// With API_URL selected, validation blocks and never echoes canary.
		let initialValidation = review.validation()
		#expect(initialValidation.isBlocked)
		#expect(initialValidation.blockingByKey["API_URL"]?.isEmpty == false)
		#expect(initialValidation.shadowedBrokered == ["STRIPE_SECRET_KEY"])
		let msg = initialValidation.blockingByKey["API_URL"]?.map(\.message).joined(separator: "\n") ?? ""
		#expect(!msg.contains(canary))

		// Persistence refuses applying while invalid API_URL is included (also covers reviewsFirst == false).
		let rejected = await store.applyEnvFileImport(review, replacingKeys: [], skippingKeys: [])
		guard case .failure(.validationFailed(let errMsg)) = rejected else {
			Issue.record("Expected validationFailed, got \(rejected)")
			return
		}
		#expect(!errMsg.contains(canary))
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["default"]?["APP_NAME"] == nil)

		// Deselecting API_URL unblocks; APP_NAME is written, DB_POOL_MAX_CONNECTIONS stays 6, STRIPE_SECRET_KEY is not written.
		let unblockedValidation = review.validation(replacing: [], skipping: ["API_URL"])
		#expect(!unblockedValidation.isBlocked)
		let applied = await store.applyEnvFileImport(review, replacingKeys: [], skippingKeys: ["API_URL"])
		guard case .success = applied else {
			Issue.record("Expected applyEnvFileImport to succeed after skipping API_URL, got \(applied)")
			return
		}
		let finalEnv = try #require(service.getProjectResult(vaultId: vaultId).get()?.environments["default"])
		#expect(finalEnv["APP_NAME"] == "demo")
		#expect(finalEnv["API_URL"] == nil)
		#expect(finalEnv["DB_POOL_MAX_CONNECTIONS"] == "6")
		#expect(finalEnv["STRIPE_SECRET_KEY"] == nil)
	}

	@Test("Schema or Keychain change while import review is open triggers stale state and aborts commit")
	@MainActor
	func schemaOrKeychainChangeWhileReviewIsOpenAbortsCommit() async throws {
		let vaultId = "proj-import-stale-1"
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
			testingService: "dev.lpm.vault.import-stale.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: TestBrokerKeychainBackend()
		)
		let project = VaultProject(
			id: vaultId,
			name: "Stale App",
			path: dir.path,
			environments: ["default": ["EXISTING": "one"]]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		let store = try makeStore(project: project, service: service)

		let imported = ImportedEnvFile(secrets: ["DB_POOL_MAX_CONNECTIONS": "3"], byteCount: 32)
		guard case .success(let review) = await store.prepareEnvImport(
			imported, from: .pastedText, to: vaultId, environment: "default", creating: false
		) else {
			Issue.record("Expected prepareEnvImport to succeed")
			return
		}
		#expect(store.isCurrentEnvFileImportReview(review))

		// Tighten lpm.json on disk while review is open -> commit must abort with .schemaChanged.
		let tightened = """
		{
			"vault": "\(vaultId)",
			"envSchema": {
				"vars": {
					"DB_POOL_MAX_CONNECTIONS": { "format": "integer", "min": 5 }
				}
			}
		}
		"""
		try tightened.write(to: dir.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
		let staleSchemaCommit = await store.applyEnvFileImport(review, replacingKeys: [], skippingKeys: [])
		#expect(staleSchemaCommit == .failure(.schemaChanged))
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["default"]?["DB_POOL_MAX_CONNECTIONS"] == nil)

		// Re-prepare against tightened schema with valid value 6, then mutate Keychain externally -> .reviewChanged.
		let validImport = ImportedEnvFile(secrets: ["DB_POOL_MAX_CONNECTIONS": "6"], byteCount: 32)
		guard case .success(let review2) = await store.prepareEnvImport(
			validImport, from: .pastedText, to: vaultId, environment: "default", creating: false
		) else {
			Issue.record("Expected second prepareEnvImport to succeed")
			return
		}
		_ = service.applyVaultTransaction(
			project: .update(
				vaultId: vaultId,
				environments: ["default": ["EXISTING": "mutated-by-cli"]],
				source: VaultHistorySource(.set)
			),
			data: []
		)
		let staleValuesCommit = await store.applyEnvFileImport(review2, replacingKeys: [], skippingKeys: [])
		#expect(staleValuesCommit == .failure(.reviewChanged))
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["default"]?["DB_POOL_MAX_CONNECTIONS"] == nil)
	}

	@Test("previewWrite warns about dropped default fallback keys on first write to an empty named environment")
	func previewWriteReportsFallbackDroppedKeys() throws {
		let schema = Data("""
		{
			"vars": {
				"APP_NAME": {},
				"DB_HOST": {}
			}
		}
		""".utf8)
		let preview = try #require(RustSchemaEngine.previewWrite(
			schema: schema,
			environment: "staging",
			environments: [
				"default": ["DB_HOST": "localhost", "API_URL": "https://example.com"],
				"staging": [:],
			],
			edits: [.set("APP_NAME", "staging-app")],
			brokeredKeys: [:]
		))
		#expect(!preview.isBlocked)
		#expect(preview.readsDefaultEnvironmentBefore)
		#expect(!preview.readsDefaultEnvironmentAfter)
		#expect(preview.fallbackDroppedKeys == ["API_URL", "DB_HOST"])
		let warning = try #require(VaultSchemaWriteGate.formatFallbackWarning(
			environment: "staging", droppedKeys: preview.fallbackDroppedKeys
		))
		#expect(warning.contains("2 keys"))
		#expect(warning.contains("API_URL"))
		#expect(warning.contains("DB_HOST"))
	}

	@Test("Import drops case-variant brokered keys from persisted payload and coordinated rename with description edit still validates destination constraints")
	@MainActor
	func importDropsCaseVariantBrokeredKeyAndRenameWithDescriptionEditValidatesDestination() async throws {
		let vaultId = "proj-broker-case-1"
		let dir = try makeProjectFolder(
			vaultId: vaultId,
			schemaJSON: """
			{
				"vars": {
					"TARGET_MIN_ONE": { "format": "integer", "min": 1 },
					"OTHER": {}
				}
			}
			"""
		)
		defer { try? FileManager.default.removeItem(at: dir) }

		let service = KeychainService(
			testingService: "dev.lpm.vault.broker-case.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: TestBrokerKeychainBackend()
		)
		let project = VaultProject(
			id: vaultId,
			name: "Broker Case App",
			path: dir.path,
			environments: [
				"default": [
					"RAW_ZERO": "0",
					"STRIPE_SECRET_KEY": "sk_" + "test_1234567890",
				]
			]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		let store = try makeStore(project: project, service: service)
		guard case .success = await store.setProjectHidingEnabled(true, for: project) else {
			Issue.record("Expected hiding enable to succeed")
			return
		}
		let stripeBinding = ProjectBindingsRecord.BindingRecord(
			id: "b-stripe-case",
			generation: 1,
			environment: "default",
			key: "STRIPE_SECRET_KEY",
			label: "Stripe",
			hiddenForm: "sk_" + "test_lpm*** → api.stripe.com",
			placeholderShape: "sk_" + "test_lpm",
			credentialGroup: nil,
			state: .active,
			policy: .init(),
			spec: .http(.init(
				hosts: ["api.stripe.com"],
				placements: [.authorizationBearer],
				presetId: "stripe",
				placeholder: .prefixed(prefix: "sk_" + "test_lpm", charset: .alphanumeric, length: 48)
			))
		)
		let secretRaw = "sk_" + "test_1234567890"
		let secretBytes = Data(secretRaw.utf8).withUnsafeBytes { SecretBytes(copying: $0) }
		guard case .success = await store.convertToBrokered(VaultBrokerConversionRequest(
			vaultId: project.id,
			projectLabel: project.name,
			bindings: [stripeBinding],
			secrets: [.init(bindingId: "b-stripe-case", secret: secretBytes)],
			purgeValues: [secretBytes]
		)) else {
			Issue.record("Expected broker conversion to succeed")
			return
		}

		// 1. Lowercase variant `stripe_secret_key` must be classified blocked and NEVER persisted.
		let imported = ImportedEnvFile(
			secrets: ["stripe_secret_key": "overwrite", "OTHER": "safe"],
			byteCount: 48
		)
		guard case .success(let review) = await store.prepareEnvImport(
			imported, from: .pastedText, to: vaultId, environment: "default", creating: false
		) else {
			Issue.record("Expected prepareEnvImport to succeed")
			return
		}
		#expect(review.blockedBrokered.map(\.key) == ["stripe_secret_key"])
		guard case .success = await store.applyEnvFileImport(review, replacingKeys: [], skippingKeys: []) else {
			Issue.record("Expected applyEnvFileImport of non-blocked keys to succeed")
			return
		}
		let storedAfterImport = try #require(try service.getProjectResult(vaultId: vaultId).get())
		#expect(storedAfterImport.environments["default"]?["OTHER"] == "safe")
		#expect(storedAfterImport.environments["default"]?["stripe_secret_key"] == nil)
		#expect(storedAfterImport.environments["default"]?["STRIPE_SECRET_KEY"] == nil)

		// 2. Coordinated rename onto already-declared TARGET_MIN_ONE WITH a description edit
		// must NOT bypass destination schema validation (movedOwnSchemaRule is false).
		let coordinator = VaultPersistenceCoordinator(service: service)
		let renameEdit = VaultKeyEdit(
			key: "RAW_ZERO",
			environments: storedAfterImport.environments,
			newKey: "TARGET_MIN_ONE",
			values: [:]
		)
		let renameWithDescription = coordinator.coordinatedKeyRename(
			project: storedAfterImport,
			edit: renameEdit,
			change: ProjectEnvSchemaFile.Change(
				rename: .init(from: "RAW_ZERO", to: "TARGET_MIN_ONE"),
				description: .init(key: "TARGET_MIN_ONE", text: "Updated description")
			),
			folder: dir.path
		)
		guard case .failure(.refused(let message)) = renameWithDescription else {
			Issue.record("Expected coordinatedKeyRename with description edit to refuse invalid value 0, got \(renameWithDescription)")
			return
		}
		#expect(message.contains("TARGET_MIN_ONE"))
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["default"]?["RAW_ZERO"] == "0")
		#expect(try service.getProjectResult(vaultId: vaultId).get()?.environments["default"]?["TARGET_MIN_ONE"] == nil)
	}

	@Test("Changing project folder invalidates single and multi-env import reviews and disabled bindings are excluded from live brokeredKeys")
	@MainActor
	func folderChangeInvalidatesReviewsAndDisabledBindingsExcludedFromLiveBrokeredKeys() async throws {
		let vaultId = "proj-folder-change-1"
		let folderA = try makeProjectFolder(vaultId: vaultId, schemaJSON: #"{ "vars": { "PORT": {} } }"#)
		let folderB = try makeProjectFolder(vaultId: vaultId, schemaJSON: #"{ "vars": { "PORT": { "format": "port" } } }"#)
		defer {
			try? FileManager.default.removeItem(at: folderA)
			try? FileManager.default.removeItem(at: folderB)
		}

		let service = KeychainService(
			testingService: "dev.lpm.vault.folder-change.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: TestBrokerKeychainBackend()
		)
		let project = VaultProject(
			id: vaultId,
			name: "Folder Switch App",
			path: folderA.path,
			environments: ["default": ["A": "1"], "dev": ["B": "2"]]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		let store = try makeStore(project: project, service: service)

		let imported = ImportedEnvFile(secrets: ["PORT": "not-a-port"], byteCount: 32)
		let singleReview = try await store.prepareEnvImport(
			imported, from: .pastedText, to: vaultId, environment: "default", creating: false
		).get()
		let createReview = try await store.prepareEnvImport(
			imported, from: .pastedText, to: vaultId, environment: "qa", creating: true
		).get()
		let multiReview = try await store.prepareMultiEnvImport(
			imported, from: .pastedText, to: vaultId, environments: ["default", "dev"]
		).get()

		// Switch linked folder to restrictive folderB while all reviews are open.
		store.chooseProjectFolder(folderB.path, for: vaultId)
		#expect(store.isCurrentEnvFileImportReview(singleReview) == false)
		let singleCommit = await store.applyEnvFileImport(singleReview, replacingKeys: [])
		#expect(singleCommit == .failure(.schemaChanged))
		let createCommit = await store.createEnvironment(from: createReview)
		guard case .failure(.schemaChanged) = createCommit else {
			Issue.record("Expected createEnvironment to fail with .schemaChanged, got \(createCommit)")
			return
		}
		let multiCommit = await store.applyMultiEnvImport(multiReview, confirmedProduction: true)
		#expect(multiCommit == .failure(.schemaChanged))

		// Disabled bindings must be excluded from live `store.brokeredKeys(in:projectId:)`.
		let disabledBinding = ProjectBindingsRecord.BindingRecord(
			id: "b-disabled-live",
			generation: 1,
			environment: "default",
			key: "DISABLED_KEY",
			label: "Disabled",
			hiddenForm: "x",
			placeholderShape: "x",
			credentialGroup: nil,
			state: .disabled,
			policy: .init(),
			spec: .http(.init(
				hosts: ["api.stripe.com"],
				placements: [.authorizationBearer],
				presetId: "stripe",
				placeholder: .prefixed(prefix: "sk_", charset: .alphanumeric, length: 32)
			))
		)
		store.brokerBindingsByProject[vaultId] = ProjectBindingsRecord(
			vaultId: vaultId,
			generation: 1,
			projectLabel: project.name,
			bindings: [disabledBinding]
		)
		#expect(!store.brokeredKeys(in: "default", projectId: vaultId).contains("DISABLED_KEY"))
	}
}
