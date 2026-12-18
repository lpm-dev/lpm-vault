import Foundation
import LocalAuthentication
import Security
import Testing

@testable import LPMVault

/// In-memory broker Keychain backend that records writes, access changes, and
/// enforces simulated CLI approval for probe testing.
final class TestBrokerKeychainBackend: BrokerKeychainItemBackend, @unchecked Sendable {
	private let lock = NSLock()
	private var items: [String: Data] = [:]
	private var claims: [String: VaultCliAccess] = [:]
	private var enforced: [String: VaultCliAccess] = [:]
	private var recordedEvents: [String] = []

	var events: [String] { lock.withLock { recordedEvents } }
	var accounts: Set<String> { lock.withLock { Set(items.keys) } }

	func data(_ account: String) -> Data? { lock.withLock { items[account] } }
	func access(_ account: String) -> VaultCliAccess? { lock.withLock { items[account] == nil ? nil : claims[account] ?? .automatic } }

	func store(_ account: String, data: Data, access: VaultCliAccess = .automatic, enforcing: VaultCliAccess? = nil) {
		lock.withLock {
			items[account] = data
			claims[account] = access
			enforced[account] = enforcing ?? access
		}
	}

	func read(account: String) throws -> Data? {
		lock.withLock { items[account] }
	}

	func write(account: String, data: Data, access: VaultCliAccess) throws {
		lock.withLock {
			items[account] = data
			claims[account] = access
			enforced[account] = access
			recordedEvents.append("broker:write:\(account):\(access == .requireApproval ? "approval" : "auto")")
		}
	}

	@discardableResult
	func delete(account: String) throws -> Bool {
		lock.withLock {
			recordedEvents.append("broker:delete:\(account)")
			claims.removeValue(forKey: account)
			enforced.removeValue(forKey: account)
			return items.removeValue(forKey: account) != nil
		}
	}

	func cliAccess(account: String) throws -> VaultCliAccess {
		lock.withLock { claims[account] ?? .automatic }
	}

	@discardableResult
	func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess {
		try lock.withLock {
			guard items[account] != nil else {
				throw KeychainStoreError.status(operation: "change broker item approval", code: errSecItemNotFound)
			}
			claims[account] = access
			enforced[account] = access
			recordedEvents.append("broker:acl:\(account):\(access == .requireApproval ? "approval" : "auto")")
			return access
		}
	}

	func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
		lock.withLock {
			Dictionary(uniqueKeysWithValues: items.keys.map { ($0, .success(claims[$0] ?? .automatic)) })
		}
	}

	func probe(account: String, openAccounts: [String]) -> KeychainProbeOutcome {
		lock.withLock {
			guard items[account] != nil else { return .absent }
			return (enforced[account] ?? .automatic) == .requireApproval ? .protected : .automatic
		}
	}
}

/// Shared-group Keychain backend recording exact ordered operations alongside a
/// broker backend so tests can verify cross-group crash-safe write ordering.
final class RecordingSharedBackend: KeychainStoreBackend, @unchecked Sendable {
	private let lock = NSLock()
	private var items: [String: Data] = [:]
	private var claims: [String: VaultCliAccess] = [:]
	private var enforced: [String: VaultCliAccess] = [:]
	private var log: [String] = []

	var events: [String] { lock.withLock { log } }
	var accounts: Set<String> { lock.withLock { Set(items.keys) } }
	func data(_ account: String) -> Data? { lock.withLock { items[account] } }

	func store(_ account: String, data: Data, access: VaultCliAccess = .automatic, enforcing: VaultCliAccess? = nil) {
		lock.withLock {
			items[account] = data
			claims[account] = access
			enforced[account] = enforcing ?? access
		}
	}

	func read(service: String, account: String) throws -> Data? {
		lock.withLock { items[account] }
	}

	func write(service: String, account: String, data: Data) throws {
		lock.withLock {
			items[account] = data
			if claims[account] == nil { claims[account] = .automatic; enforced[account] = .automatic }
			log.append("shared:write:\(account)")
		}
	}

	func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		lock.withLock {
			items[account] = data
			claims[account] = access
			enforced[account] = access
			log.append("shared:write:\(account):\(access == .requireApproval ? "approval" : "auto")")
		}
	}

	func add(service: String, account: String, data: Data) throws {
		try lock.withLock {
			guard items[account] == nil else {
				throw KeychainStoreError.status(operation: "add", code: errSecDuplicateItem)
			}
			items[account] = data
			claims[account] = .automatic
			enforced[account] = .automatic
			log.append("shared:add:\(account)")
		}
	}

	func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		try lock.withLock {
			guard items[account] == nil else {
				throw KeychainStoreError.status(operation: "add", code: errSecDuplicateItem)
			}
			items[account] = data
			claims[account] = access
			enforced[account] = access
			log.append("shared:add:\(account):\(access == .requireApproval ? "approval" : "auto")")
		}
	}

	@discardableResult
	func delete(service: String, account: String) throws -> Bool {
		lock.withLock {
			log.append("shared:delete:\(account)")
			claims.removeValue(forKey: account)
			enforced.removeValue(forKey: account)
			return items.removeValue(forKey: account) != nil
		}
	}

	func accounts(service: String) throws -> [String: VaultCliAccess] {
		lock.withLock {
			Dictionary(uniqueKeysWithValues: items.keys.map { ($0, claims[$0] ?? .automatic) })
		}
	}

	func cliAccess(service: String, account: String) throws -> VaultCliAccess {
		lock.withLock { claims[account] ?? .automatic }
	}

	func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess {
		try lock.withLock {
			guard items[account] != nil else {
				throw KeychainStoreError.status(operation: "change CLI approval", code: errSecItemNotFound)
			}
			claims[account] = access
			enforced[account] = access
			log.append("shared:acl:\(account):\(access == .requireApproval ? "approval" : "auto")")
			return access
		}
	}

	func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome {
		lock.withLock {
			guard items[account] != nil else { return .absent }
			return (enforced[account] ?? .automatic) == .requireApproval ? .protected : .automatic
		}
	}
}

@Suite("Secret hiding, brokered credentials, and format v2 backups", .serialized)
struct ProtectionAndBrokeredTests {
	private static let testPassphrase = "harbor velvet ninety cactus orbit maple"

	private func samplePostgresBinding(
		id: String = "pg-main",
		environment: String = "default",
		key: String = "DATABASE_URL",
		state: ProjectBindingsRecord.BindingState = .active
	) -> ProjectBindingsRecord.BindingRecord {
		ProjectBindingsRecord.BindingRecord(
			id: id,
			generation: 1,
			environment: environment,
			key: key,
			label: "Supabase Postgres",
			hiddenForm: "postgresql://postgres:[hidden]@db.example.com:5432/postgres",
			placeholderShape: "postgresql://postgres:lpms_...@127.0.0.1:<port>/postgres",
			credentialGroup: nil,
			state: state,
			policy: .init(),
			spec: .postgresql(.init(
				host: "db.example.com",
				port: 5432,
				database: "postgres",
				user: "postgres",
				provider: .generic,
				mode: .direct,
				urlSyntax: .uri,
				upstreamAuth: .scram,
				trust: .bundledRoots
			))
		)
	}

	private func sampleHttpBinding(
		id: String = "stripe-live",
		environment: String = "default",
		key: String = "STRIPE_SECRET_KEY",
		state: ProjectBindingsRecord.BindingState = .active
	) -> ProjectBindingsRecord.BindingRecord {
		ProjectBindingsRecord.BindingRecord(
			id: id,
			generation: 1,
			environment: environment,
			key: key,
			label: "Stripe",
			hiddenForm: "sk_test_[hidden]",
			placeholderShape: "sk_test_lpm...",
			credentialGroup: nil,
			state: state,
			policy: .init(),
			spec: .http(.init(
				hosts: ["api.stripe.com"],
				placements: [.authorizationBearer],
				pathPolicy: .denyList(denied: []),
				presetId: "stripe",
				placeholder: .prefixed(prefix: "sk_test_", charset: .alphanumeric, length: 32)
			))
		)
	}

	private func secret(_ text: String) -> SecretBytes {
		Data(text.utf8).withUnsafeBytes { SecretBytes(copying: $0) }
	}

	// MARK: - Frozen v0.84 marker & entitlements contracts

	@Test("protected marker bytes satisfy frozen v0.84 validator rules and list both protection and brokered kinds")
	func protectedMarkerBytesSatisfyFrozenV084Rules() throws {
		let vaultId = "550e8400-e29b-41d4-a716-446655440000"
		let bytes = try ProtectionMarkerPlanner.markerBytes(vaultId: vaultId, existingMarker: nil, protectedState: "active")
		#expect(bytes.count <= 100 * 1024)

		// Independent frozen v0.84 validator checks:
		let json = try LPMConfigJSON(parsing: bytes, rejectDuplicateKeys: true)
		guard case .object(let rootMembers) = json else { Issue.record("marker must be JSON object"); return }
		let rootKeys = Set(rootMembers.map(\.key))
		#expect(rootKeys == ["schemaVersion", "vaultId", "state", "features"])
		#expect(json["schemaVersion"] == .number("1"))
		#expect(json["vaultId"] == .string(vaultId))
		#expect(json["state"] == .string("active"))

		guard case .object(let features)? = json["features"] else { Issue.record("missing features"); return }
		#expect(features.count == 1 && features.count <= 16)
		let protected = try #require(features.first(where: { $0.key == "protected" })?.value)
		guard case .object(let featureMembers) = protected else { Issue.record("protected must be object"); return }
		#expect(Set(featureMembers.map(\.key)) == ["version", "ifUnsupported", "kinds", "state"])
		#expect(protected["version"] == .number("1"))
		#expect(protected["ifUnsupported"] == .string("refuse"))
		#expect(protected["state"] == .string("active"))
		guard case .array(let kinds)? = protected["kinds"] else { Issue.record("kinds must be array"); return }
		let kindStrings = kinds.compactMap { item -> String? in if case .string(let s) = item { return s }; return nil }
		#expect(kindStrings == ["protection", "brokered"])
		for kind in kindStrings {
			#expect(!kind.isEmpty && kind.count <= 32)
			#expect(kind.first?.isASCII == true && kind.first?.isLowercase == true)
		}

		// Live engine accepts the marker and requires protection read when the record exists:
		let markerAccount = try CompanionEngine.markerAccount(vaultId: vaultId)
		let protectionAccount = try CompanionEngine.recordAccount(kind: "protection", vaultId: vaultId)
		let assessment = try CompanionEngine.assess(
			vaultId: vaultId,
			.init(marker: bytes, inventory: [markerAccount, protectionAccount], hasValues: true)
		)
		#expect(assessment.marker == .valid)
		#expect(assessment.readsProtection)

		// Verify exact byte parity against the vendored rust-client fixtures:
		let fixturesDir = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent()
			.deletingLastPathComponent()
			.appendingPathComponent("Vendor/EnvEngine/fixtures/companion", isDirectory: true)
		struct MarkerFixture: Decodable {
			struct Case: Decodable {
				let name: String
				let vaultId: String
				let json: String
				let validUnderV084: Bool
			}
			let cases: [Case]
		}
		let markerFixture = try JSONDecoder().decode(
			MarkerFixture.self,
			from: try Data(contentsOf: fixturesDir.appendingPathComponent("protected-marker-v1.json"))
		)
		let activeCase = try #require(markerFixture.cases.first { $0.name.contains("active marker") })
		#expect(String(decoding: bytes, as: UTF8.self) == activeCase.json)
		let removingCase = try #require(markerFixture.cases.first { $0.name.contains("removing marker") })
		let removingBytes = try ProtectionMarkerPlanner.markerBytes(vaultId: vaultId, existingMarker: bytes, protectedState: "removing")
		#expect(String(decoding: removingBytes, as: UTF8.self) == removingCase.json)
		for testCase in markerFixture.cases {
			let assessed = try CompanionEngine.assess(vaultId: testCase.vaultId, .init(marker: Data(testCase.json.utf8)))
			#expect((assessed.marker == .valid) == testCase.validUnderV084, "\(testCase.name)")
		}

		struct RecordFixture: Decodable {
			struct Case: Decodable {
				let name: String
				let vaultId: String
				let json: String
				let valid: Bool
				let canonical: Bool
			}
			let cases: [Case]
		}
		let recordFixture = try JSONDecoder().decode(
			RecordFixture.self,
			from: try Data(contentsOf: fixturesDir.appendingPathComponent("protection-record-v1.json"))
		)
		for testCase in recordFixture.cases {
			let parsed = try? ProtectionRecord.parse(vaultId: testCase.vaultId, data: Data(testCase.json.utf8))
			#expect((parsed != nil) == testCase.valid, "\(testCase.name)")
			if testCase.canonical, let parsed {
				let encoded = try parsed.encoded()
				#expect(String(decoding: encoded, as: UTF8.self) == testCase.json, "\(testCase.name)")
			}
		}
	}

	@Test("broker Keychain queries pin broker access group non-synchronizable and entitlements keep shared group first")
	func brokerKeychainQueryAndEntitlementOrdering() throws {
		let query = BrokerKeychainBackend.serviceQuery(VaultConstants.brokerKeychainService)
		#expect(query[kSecAttrAccessGroup as String] as? String == "823S8YKMRW.dev.lpm.vault.broker")
		#expect(query[kSecAttrSynchronizable as String] as? Bool == false)
		#expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)

		let entitlementsURL = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent()
			.deletingLastPathComponent()
			.appendingPathComponent("LPMVault.entitlements")
		let data = try Data(contentsOf: entitlementsURL)
		let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
		let groups = try #require(plist["keychain-access-groups"] as? [String])
		#expect(groups == ["823S8YKMRW.dev.lpm.vault.shared", "823S8YKMRW.dev.lpm.vault.broker"])
	}

	@Test("broker account naming and LPMF credentials encoding roundtrip cleanly without exposing secrets to JSON")
	func brokerAccountsAndCredentialsRoundtrip() throws {
		let vaultId = "proj-alpha"
		let spelled = try BrokeredEngine.accounts(spell: [
			.init(role: .bindings, vaultId: vaultId),
			.init(role: .credentials, vaultId: vaultId),
			.init(role: .protection, vaultId: vaultId),
			.init(role: .sessionLog, vaultId: nil),
		]).spelled
		let parsed = try BrokeredEngine.accounts(parse: spelled).parsed
		#expect(parsed.compactMap { $0 } == [
			.init(role: .bindings, vaultId: vaultId),
			.init(role: .credentials, vaultId: vaultId),
			.init(role: .protection, vaultId: vaultId),
			.init(role: .sessionLog, vaultId: nil),
		])

		let bindings = ProjectBindingsRecord(
			vaultId: vaultId,
			generation: 1,
			projectLabel: "Alpha",
			bindings: [samplePostgresBinding(), sampleHttpBinding()]
		)
		let bindingsData = try bindings.encoded()
		let validated = try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: bindingsData)
		#expect(validated.hasExposedBindings)

		let encodedCreds = try BrokeredEngine.encodeCredentials(
			vaultId: vaultId,
			generation: 1,
			bindings: bindingsData,
			entries: [
				.init(bindingId: "pg-main", secret: secret("super-secret-pg-pass")),
				.init(bindingId: "stripe-live", secret: secret("sk_" + "test_0123456789abcdef01234567")),
			]
		)
		let count = try BrokeredEngine.validateCredentials(vaultId: vaultId, bindings: bindingsData, credentials: encodedCreds)
		#expect(count == 2)
		let extracted = try BrokeredEngine.extractBase64Credentials(from: encodedCreds)
		#expect(extracted.map(\.bindingId) == ["pg-main", "stripe-live"])
		let decodedPg = try BrokeredEngine.decodeBase64Secret(extracted[0].base64)
		let decodedPgText = decodedPg.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
		#expect(decodedPgText == "super-secret-pg-pass")
	}

	// MARK: - Hiding on/off & crash-safe write order

	@Test("enabling protection writes marker before protection record and removes legacy vault enc file")
	func enableProtectionWritesMarkerBeforeRecordAndDeletesLegacyFile() throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let service = KeychainService(testingService: "dev.lpm.vault.test", backend: shared, brokerBackend: broker)
		service.recordsHistory = false
		let vaultId = "proj-hide"
		let homeDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-hide-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: homeDir) }
		let vaultsDir = homeDir.appendingPathComponent("vaults", isDirectory: true)
		try FileManager.default.createDirectory(at: vaultsDir, withIntermediateDirectories: true)
		let legacyFile = vaultsDir.appendingPathComponent("\(vaultId).enc")
		try Data("legacy-ciphertext".utf8).write(to: legacyFile)
		let home = try #require(LPMHome.at(homeDir, userHome: homeDir.deletingLastPathComponent()))

		let created = service.createEnvironments(
			vaultId: vaultId, projectName: "Hide Test", projectPath: "",
			environments: ["default": ["SECRET_KEY": "s3cr3t"]], source: VaultHistorySource(.set))
		guard case .success = created else { Issue.record("create failed"); return }

		let record = ProtectionRecord(
			vaultId: vaultId,
			generation: 1,
			public: ["default": ["PUBLIC_URL"]],
			destinations: [.cloudPush(registryOrigin: "https://lpm.dev", principalId: "usr_1", vaultId: vaultId)]
		)
		let enabled = try service.enableProtectionResult(vaultId: vaultId, record: record, home: home).get()
		#expect(enabled == record)
		#expect(!FileManager.default.fileExists(atPath: legacyFile.path))

		let markerAccount = try CompanionEngine.markerAccount(vaultId: vaultId)
		let protectionAccount = try CompanionEngine.recordAccount(kind: "protection", vaultId: vaultId)
		let brokerProtectionAccount = try BrokeredEngine.protectionAccount(vaultId: vaultId)

		#expect(shared.data(markerAccount) != nil)
		#expect(shared.data(protectionAccount) != nil)
		#expect(broker.data(brokerProtectionAccount) != nil)

		let markerWriteIndex = try #require(shared.events.firstIndex { $0.contains("write:\(markerAccount)") })
		let protectionWriteIndex = try #require(shared.events.firstIndex { $0.contains("write:\(protectionAccount)") })
		#expect(markerWriteIndex < protectionWriteIndex, "Active marker must be written before protection record")

		// Non-monotonic generation is refused:
		let staleResult = service.enableProtectionResult(vaultId: vaultId, record: record, home: home)
		guard case .failure(.brokered(let code, _)) = staleResult else {
			Issue.record("expected non-monotonic refusal"); return
		}
		#expect(code == "protection.generation_not_monotonic")

		// Disable marks `removing` first, deletes protection record before marker, and clears broker copy:
		try service.disableProtectionResult(vaultId: vaultId).get()
		#expect(shared.data(markerAccount) == nil)
		#expect(shared.data(protectionAccount) == nil)
		#expect(broker.data(brokerProtectionAccount) == nil)
		let deleteProtectionIdx = try #require(shared.events.lastIndex { $0 == "shared:delete:\(protectionAccount)" })
		let deleteMarkerIdx = try #require(shared.events.lastIndex { $0 == "shared:delete:\(markerAccount)" })
		#expect(deleteProtectionIdx < deleteMarkerIdx, "Protection record must be deleted before marker")
	}

	// MARK: - Level-3 conversion & purge sequence + sync leak-path rules

	@Test("level-3 conversion stages disabled, purges values overrides and history, rotates cache hmac, and activates")
	func level3ConversionPurgesValuesOverridesHistoryAndActivates() throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let store = SharedKeychainStore(
			service: "dev.lpm.vault.test",
			backend: shared,
			brokerStore: BrokerKeychainStore(backend: broker)
		)
		let service = KeychainService(testingService: "dev.lpm.vault.test", backend: shared, brokerBackend: broker)
		let vaultId = "proj-convert"
		let homeDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-conv-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: homeDir) }
		let vaultsDir = homeDir.appendingPathComponent("vaults", isDirectory: true)
		try FileManager.default.createDirectory(at: vaultsDir, withIntermediateDirectories: true)
		let legacyFile = vaultsDir.appendingPathComponent("\(vaultId).enc")
		try Data("legacy".utf8).write(to: legacyFile)
		let home = try #require(LPMHome.at(homeDir, userHome: homeDir.deletingLastPathComponent()))

		let secretUrl = "postgresql://postgres:superSecretPass99@db.example.com:5432/postgres"
		guard case .success = service.createEnvironments(
			vaultId: vaultId,
			projectName: "Convert",
			projectPath: "",
			environments: ["default": [
				"DATABASE_URL": secretUrl,
				"DIRECT_URL": secretUrl,
				"APP_NAME": "demo",
			]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		_ = try service.setCliAccess(vaultId: vaultId, access: .requireApproval).get()
		_ = try service.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: home).get()

		// Seed a personal override on DATABASE_URL so conversion must purge it:
		let markerBefore = try #require(shared.data(try CompanionEngine.markerAccount(vaultId: vaultId)))
		let allNames = Array(shared.accounts).sorted()
		let overridePlan = try OverridesEngine.plan(
			vaultId: vaultId,
			marker: markerBefore,
			record: nil,
			hasValues: true,
			names: allNames,
			edits: [.set(environment: "default", key: "DATABASE_URL", value: secret(secretUrl))]
		)
		guard case .planned(let overrideWrites, _, _) = overridePlan else {
			Issue.record("expected planned override write"); return
		}
		try store.applyVaultTransaction(
			overrideWrites.map { .write(account: $0.account, data: $0.bytes.withUnsafeBytes { Data($0) }) },
			history: nil
		)

		let conversion = try service.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "Convert",
			bindings: [samplePostgresBinding(id: "pg-main", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-main", secret: secret("superSecretPass99"))],
			aliasKeysByEnvironment: ["default": ["DIRECT_URL"]],
			purgeValues: [secret(secretUrl)],
			purgeTokens: [secret("superSecretPass99")],
			home: home
		)).get()

		#expect(conversion.removedRawKeys["default"] == ["DATABASE_URL", "DIRECT_URL"])
		#expect(conversion.purgedOverrideKeys == [.init(environment: "default", key: "DATABASE_URL")])
		#expect(conversion.cacheHmacRotated)
		#expect(shared.data(VaultConstants.cacheHmacKeychainAccount)?.count == 32)
		#expect(!FileManager.default.fileExists(atPath: legacyFile.path))

		// Raw values retain APP_NAME only; DATABASE_URL and DIRECT_URL are gone:
		let loaded = try #require(try service.getProjectResult(vaultId: vaultId).get())
		#expect(loaded.environments["default"] == ["APP_NAME": "demo"])

		// Broker credentials inherited .requireApproval from the values item:
		let credsAccount = try BrokeredEngine.credentialsAccount(vaultId: vaultId)
		#expect(broker.access(credsAccount) == .requireApproval)

		// Active bindings stored and mirror matches:
		let storedBindings = try #require(try service.brokerBindingsResult(vaultId: vaultId).get())
		#expect(storedBindings.bindings.count == 1)
		#expect(storedBindings.bindings[0].state == .active)

		// Disabling protection is refused while brokered binding is active:
		let disableWhileBrokered = service.disableProtectionResult(vaultId: vaultId)
		guard case .failure(.brokered(let disableCode, _)) = disableWhileBrokered else {
			Issue.record("expected disableProtection refusal while brokered is active"); return
		}
		#expect(disableCode == "protection.brokered_still_active")

		// Removing last binding disables brokered feature and clears broker items, allowing disableProtection:
		try service.removeBrokeredBindingResult(vaultId: vaultId, bindingId: "pg-main").get()
		#expect(try service.brokerBindingsResult(vaultId: vaultId).get() == nil)
		#expect(broker.data(credsAccount) == nil)
		try service.disableProtectionResult(vaultId: vaultId).get()
		#expect(try service.protectionRecordResult(vaultId: vaultId).get() == nil)
	}

	@Test("level-3 conversion refuses while cloud sync is enabled")
	func level3ConversionRefusesWhenCloudSyncIsActive() throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let service = KeychainService(testingService: "dev.lpm.vault.test", backend: shared, brokerBackend: broker)
		let vaultId = "proj-synced"
		guard case .success = service.createEnvironments(
			vaultId: vaultId, projectName: "Synced", projectPath: "",
			environments: ["default": ["DATABASE_URL": "postgres://u:p@db.example.com/app"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-sync-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))
		_ = try service.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: home).get()

		struct SyncRecord: Encodable {
			let schemaVersion = 3
			let vaultId: String
			let metadata: SyncMetadata
		}
		let now = Date(timeIntervalSince1970: 1_761_171_075)
		let binding = SyncPrincipalBinding(registryURL: "https://lpm.dev", principalID: "usr_1", scope: "personal")
		let meta = SyncMetadata(lastSyncedAt: now, lastAction: "push", lastVersion: 1, isDirty: false, binding: binding)
		let syncData = try JSONEncoder().encode(SyncRecord(vaultId: vaultId, metadata: meta))
		#expect(service.writeData(account: VaultKeychainRecordContract.syncMetadataAccount(vaultId: vaultId), data: syncData))

		let result = service.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "Synced",
			bindings: [samplePostgresBinding()],
			secrets: [.init(bindingId: "pg-main", secret: secret("p"))],
			home: home
		))
		guard case .failure(.brokered(let code, _)) = result else {
			Issue.record("expected cloud sync incompatibility refusal"); return
		}
		#expect(code == "brokered.cloud_sync_incompatible_with_brokered")
	}

	@Test("CLI approval switch updates broker credentials in crash-safe order and unlock reconcile repairs drift and lost protection")
	func approvalSwitchOrderAndUnlockReconcile() throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let service = KeychainService(testingService: "dev.lpm.vault.test", backend: shared, brokerBackend: broker)
		let vaultId = "proj-reconcile"
		guard case .success = service.createEnvironments(
			vaultId: vaultId, projectName: "Reconcile", projectPath: "",
			environments: ["default": ["DATABASE_URL": "postgres://u:p@db.example.com/app"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-rec-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))
		let initialProtection = ProtectionRecord(vaultId: vaultId, generation: 2, public: ["default": ["PUBLIC_ONLY"]], destinations: [])
		_ = try service.enableProtectionResult(vaultId: vaultId, record: initialProtection, home: home).get()
		_ = try service.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "Reconcile",
			bindings: [samplePostgresBinding()],
			secrets: [.init(bindingId: "pg-main", secret: secret("p"))],
			home: home
		)).get()

		// Turn approval ON: broker credentials protected alongside values item:
		_ = try service.setCliAccess(vaultId: vaultId, access: .requireApproval).get()
		let credsAccount = try BrokeredEngine.credentialsAccount(vaultId: vaultId)
		#expect(broker.access(credsAccount) == .requireApproval)

		// Simulate Vault 1.3 leaving broker credentials weakened while values requires approval,
		// and simulate an old CLI `env repair --yes` deleting the shared marker & protection record:
		let credsData = try #require(broker.data(credsAccount))
		broker.store(credsAccount, data: credsData, access: .automatic, enforcing: .automatic)
		let markerAccount = try CompanionEngine.markerAccount(vaultId: vaultId)
		let protectionAccount = try CompanionEngine.recordAccount(kind: "protection", vaultId: vaultId)
		_ = try shared.delete(service: "dev.lpm.vault.test", account: markerAccount)
		_ = try shared.delete(service: "dev.lpm.vault.test", account: protectionAccount)

		let maintenance = try service.maintainCompanionStorage().get()
		#expect(maintenance.accessFixes >= 1)
		#expect(maintenance.restoredProtectionProjects == [vaultId])
		#expect(broker.access(credsAccount) == .requireApproval)
		#expect(shared.data(markerAccount) != nil)
		let restoredSharedProtection = try ProtectionRecord.parse(vaultId: vaultId, data: try #require(shared.data(protectionAccount)))
		#expect(restoredSharedProtection == initialProtection)

		// Deleting the project cleans up all broker-group records too:
		let deleteResult = service.applyVaultTransaction(project: .delete(vaultId: vaultId, deletePayload: true), data: [])
		guard case .success = deleteResult else { Issue.record("delete failed"); return }
		#expect(broker.accounts.isEmpty)
	}

	// MARK: - Format v2 backup & 4-stage restore safeguards

	@Test("format v2 backup carries protection, bindings, and wiped broker credentials and restores in four stages")
	func formatV2BackupRoundtripAndFourStageRestore() async throws {
		let sourceShared = RecordingSharedBackend()
		let sourceBroker = TestBrokerKeychainBackend()
		let sourceKeychain = KeychainService(testingService: "dev.lpm.vault.src", backend: sourceShared, brokerBackend: sourceBroker)
		let vaultId = "proj-backup-v2"
		guard case .success = sourceKeychain.createEnvironments(
			vaultId: vaultId, projectName: "Backup V2", projectPath: "",
			environments: ["default": ["DATABASE_URL": "postgres://u:pw@db.example.com/db", "PLAIN": "ok"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-bk-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let home = try #require(LPMHome.at(folder.appendingPathComponent(".lpm"), userHome: folder))
		_ = try sourceKeychain.enableProtectionResult(
			vaultId: vaultId,
			record: ProtectionRecord(vaultId: vaultId, generation: 3, public: ["default": ["PLAIN"]], destinations: []),
			home: home
		).get()
		_ = try sourceKeychain.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "Backup V2",
			bindings: [samplePostgresBinding(id: "pg-main", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-main", secret: secret("pw"))],
			home: home
		)).get()
		let coordinator = VaultPersistenceCoordinator(service: sourceKeychain)
		_ = try await coordinator.backupSnapshot().get()
		let exporter = BackupExporter(
			persistence: coordinator,
			publishing: PublishingStore(service: sourceKeychain),
			imagesDirectory: folder,
			keyStore: .inMemory(InMemoryKeychainBackend(), home: home)
		)
		let appState = BackupExporter.AppState(
			settings: .init(
				appearance: .system, keySort: .ascending, quitShortcut: .hold, updateChannel: .stable,
				projectOrder: [], environmentOrders: [:],
				preferences: .init(
					app: VaultSettings.Snapshot(
						security: .init(lockAfter: .fifteenMinutes, valueApproval: .afterFiveMinutes, clipboardClear: .thirtySeconds, rehide: .oneMinute, hidesFromCapture: true),
						newProjectsKeepHistory: true, newProjectsAskBeforeCLIReads: true, remindsToBackUp: true
					),
					updates: .standard
				)
			),
			iconChoices: [:]
		)
		let (file, _) = try await exporter.seal(
			.init(destinations: false, settingsAndIcons: false, syncKeys: false),
			appState: appState,
			producerVersion: "1.4.0",
			deviceName: "Studio",
			passphrase: Self.testPassphrase,
			now: Date(timeIntervalSince1970: 1_761_171_075)
		)

		// Header reports format version 2, openSplit extracts kind-6 brokerCredentials:
		#expect(try BackupEngine.inspect(file).get() == 2)
		let opened = try BackupEngine.openSplit(file, passphrase: Self.testPassphrase).get()
		#expect(opened.keys.brokerCredentials.count == 1)
		#expect(opened.keys.brokerCredentials[0].vaultId == vaultId)
		#expect(opened.keys.brokerCredentials[0].bindingId == "pg-main")

		var contents = try BackupContents.decode(opened.payload)
		contents.keys = opened.keys
		#expect(contents.app?.protection[vaultId]?.generation == 3)
		#expect(contents.app?.brokerBindings[vaultId]?.bindings.count == 1)

		// Restore onto a fresh Mac using the mandatory 4-stage order:
		let targetShared = RecordingSharedBackend()
		let targetBroker = TestBrokerKeychainBackend()
		let targetKeychain = KeychainService(testingService: "dev.lpm.vault.dst", backend: targetShared, brokerBackend: targetBroker)
		let targetCoordinator = VaultPersistenceCoordinator(service: targetKeychain)
		let localInventory = try targetKeychain.backupInventoryResult().get()
		let plan = BackupRestorePlan.make(contents, local: localInventory)
		let expectedStages: [BackupEngine.RestoreStage] = [
			.protectionAndMarker, .stageDisabledBrokerItems, .writeValues, .activateBrokerItems,
		]
		#expect(plan.stages == expectedStages)
		#expect(plan.projects.first?.status == BackupRestorePlan.Status.new)
		#expect(plan.projects.first?.writeGeneration == 4)

		let project = try #require(contents.projects.first)
		let restoredPayload = VaultProtectedRestorePayload(
			protection: contents.app?.protection[vaultId],
			brokerBindings: contents.app?.brokerBindings[vaultId],
			brokerCredentials: contents.keys.brokerCredentials
		)
		let writeResult = await targetCoordinator.restoreProject(
			.create(VaultProject(id: vaultId, name: project.name, path: "", environments: project.environments), listed: true),
			protectedRestore: restoredPayload
		)
		guard case .written = writeResult else { Issue.record("restore failed: \(writeResult)"); return }

		let restoredProtection = try #require(try targetKeychain.protectionRecordResult(vaultId: vaultId).get())
		#expect(restoredProtection.generation == 4)
		let restoredBindings = try #require(try targetKeychain.brokerBindingsResult(vaultId: vaultId).get())
		#expect(restoredBindings.bindings.count == 1 && restoredBindings.bindings[0].state == .active)
		let targetCredsAccount = try BrokeredEngine.credentialsAccount(vaultId: vaultId)
		#expect(targetBroker.access(targetCredsAccount) == .requireApproval)

		// Verify restore refusal safeguards against this now-protected & converted Mac:
		let localAfter = try targetKeychain.backupInventoryResult().get()

		// (a) Unprotected backup targeting a protected local project -> downgrade refused:
		let unprotectedContents = BackupContents(
			createdAt: Date(timeIntervalSince1970: 1_761_171_075),
			producerName: "LPM Vault",
			producerVersion: "1.3.1",
			deviceName: "OldMac",
			projects: [.init(vaultId: vaultId, name: "Backup V2", folder: nil, hidden: false, cliAccess: .automatic, environments: ["default": ["PLAIN": "ok"]], sync: nil)],
			app: nil
		)
		let downgradePlan = BackupRestorePlan.make(unprotectedContents, local: localAfter)
		if case .unusable(let reason) = downgradePlan.projects.first?.status {
			#expect(reason.contains("secret protection"))
		} else {
			Issue.record("expected protected-project downgrade to be refused")
		}

		// (b) Protected backup carrying raw DATABASE_URL for a converted local project -> raw values refused:
		let rawIntoConverted = BackupContents(
			createdAt: Date(timeIntervalSince1970: 1_761_171_075),
			producerName: "LPM Vault",
			producerVersion: "1.4.0",
			deviceName: "OtherMac",
			projects: [.init(vaultId: vaultId, name: "Backup V2", folder: nil, hidden: false, cliAccess: .automatic, environments: ["default": ["DATABASE_URL": "postgres://raw"]], sync: nil)],
			app: BackupAppSection(settings: nil, protection: [vaultId: ProtectionRecord(vaultId: vaultId, generation: 5)])
		)
		let convertedPlan = BackupRestorePlan.make(rawIntoConverted, local: localAfter)
		if case .unusable(let reason) = convertedPlan.projects.first?.status {
			#expect(reason.contains("brokered credentials"))
		} else {
			Issue.record("expected raw values into converted project to be refused")
		}
	}

	// MARK: - Home move

	@Test("home move revokes active sessions and migrates broker group records and cache hmac preserving CLI approval")
	func homeMoveMigratesBrokerRecordsAndCacheHmac() throws {
		let user = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-move-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: user) }
		let resolvedUser = URL(fileURLWithPath: try #require(realpath(user.path, nil).map { String(cString: $0) }), isDirectory: true)
		let source = LPMHome(defaultIn: resolvedUser)
		let target = try #require(LPMHome.at(resolvedUser.appendingPathComponent("custom-lpm"), userHome: resolvedUser))

		let sharedKC = MemoryLPMHomeKeychain()
		let appKC = MemoryLPMHomeKeychain()
		let brokerKC = MemoryLPMHomeKeychain()

		sharedKC.store("0123456789abcdef0123456789abcdef", service: source.service(VaultConstants.keychainService), account: VaultConstants.cacheHmacKeychainAccount, access: .automatic)
		brokerKC.store("bindings-json", service: source.service(VaultConstants.brokerKeychainService), account: "bindings:cHJvag", access: .automatic)
		brokerKC.store("creds-json", service: source.service(VaultConstants.brokerKeychainService), account: "credentials:cHJvag", access: .requireApproval)
		brokerKC.store("prot-json", service: source.service(VaultConstants.brokerKeychainService), account: "protection:cHJvag", access: .automatic)
		brokerKC.store("log-json", service: source.service(VaultConstants.brokerKeychainService), account: "session-log", access: .automatic)

		var revokedBeforeCopy = false
		let move = LPMHomeMove(shared: sharedKC, app: appKC, broker: brokerKC)
		let leftovers = try move.move(
			from: source,
			to: target,
			revokeActiveSessions: {
				#expect(brokerKC.accountNames(service: target.service(VaultConstants.brokerKeychainService)).isEmpty)
				revokedBeforeCopy = true
			},
			adopt: {}
		)
		#expect(revokedBeforeCopy)
		#expect(leftovers.isEmpty)
		#expect(sharedKC.accountNames(service: target.service(VaultConstants.keychainService)) == [VaultConstants.cacheHmacKeychainAccount])
		#expect(brokerKC.accountNames(service: source.service(VaultConstants.brokerKeychainService)).isEmpty)
		#expect(brokerKC.accountNames(service: target.service(VaultConstants.brokerKeychainService)) == [
			"bindings:cHJvag", "credentials:cHJvag", "protection:cHJvag", "session-log",
		])
		let targetBrokerAccounts = try brokerKC.accounts(service: target.service(VaultConstants.brokerKeychainService))
		#expect(targetBrokerAccounts["credentials:cHJvag"] == .requireApproval)
		#expect(targetBrokerAccounts["bindings:cHJvag"] == .automatic)
	}

	@Test("cloud sync push refuses a project that has Level-3 brokered bindings")
	@MainActor
	func cloudSyncPushRefusesBrokeredProject() async throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let keychain = KeychainService(testingService: "dev.lpm.vault.sync-guard", backend: shared, brokerBackend: broker)
		let vaultId = "proj-brokered-sync-guard"
		guard case .success = keychain.createEnvironments(
			vaultId: vaultId,
			projectName: "Brokered App",
			projectPath: "",
			environments: ["default": ["DATABASE_URL": "postgres://u:pw@db.example.com/app"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-sync-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let home = try #require(LPMHome.at(folder.appendingPathComponent(".lpm"), userHome: folder))
		_ = try keychain.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: home).get()
		_ = try keychain.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "Brokered App",
			bindings: [samplePostgresBinding()],
			secrets: [.init(bindingId: "pg-main", secret: secret("pw"))],
			home: home
		)).get()
		let defaults = try #require(UserDefaults(suiteName: folder.lastPathComponent))
		defer { defaults.removePersistentDomain(forName: folder.lastPathComponent) }

		let store = VaultStore(
			keychainService: keychain,
			biometricService: MockBiometricService(),
			apiService: MockAPIService(),
			preferences: defaults
		)
		let project = VaultProject(id: vaultId, name: "Brokered App", path: "", environments: ["default": [:]])
		store.projects = [project]
		store.selectedProjectId = vaultId
		store.selectedAccount = .personal
		store.isUnlocked = true

		await store.pushToCloud()
		#expect(store.error?.contains("brokered credentials") == true)

		store.error = nil
		store.vaultOrgAssociations[vaultId] = "acme"
		store.selectedAccount = .org("acme")
		store.selectedProjectId = vaultId
		let orgResult = await store.pushToOrg(orgSlug: "acme")
		#expect(orgResult == .failed)
		#expect(store.error?.contains("brokered credentials") == true)

		store.error = nil
		store.vaultOrgAssociations[vaultId] = nil
		store.selectedAccount = .personal
		store.selectedProjectId = vaultId
		let pullOk = await store.pullFromCloud()
		#expect(!pullOk)
		#expect(store.error?.contains("brokered credentials") == true)

		store.error = nil
		store.vaultOrgAssociations[vaultId] = "acme"
		store.selectedAccount = .org("acme")
		store.selectedProjectId = vaultId
		await store.pullFromOrg(orgSlug: "acme")
		#expect(store.error?.contains("brokered credentials") == true)
	}

	@Test("conversion purges secret values from history across prior aliases and verifies zero matches remain")
	func conversionPurgesHistoryAcrossPriorAliases() throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let service = KeychainService(testingService: "dev.lpm.vault.hist-purge", backend: shared, brokerBackend: broker)
		service.recordsHistory = true
		let store = SharedKeychainStore(service: "dev.lpm.vault.hist-purge", backend: shared, brokerStore: BrokerKeychainStore(backend: broker))
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-hist-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		let vaultId = "proj-hist-purge"
		let secretUrl = "postgres://postgres:histSecret99@db.example.com:5432/postgres"
		guard case .success = service.createEnvironments(
			vaultId: vaultId,
			projectName: "HistPurge",
			projectPath: "",
			environments: ["default": ["OLD_DB_ALIAS": secretUrl, "APP": "ok"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		// Move the secret from OLD_DB_ALIAS to DATABASE_URL so OLD_DB_ALIAS sits in history:
		guard case .success = service.applyVaultTransaction(
			project: .update(vaultId: vaultId, environments: ["default": ["DATABASE_URL": secretUrl, "APP": "ok"]], source: VaultHistorySource(.set)),
			data: []
		) else { Issue.record("update failed"); return }
		_ = try service.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: home).get()

		let result = try service.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "HistPurge",
			bindings: [samplePostgresBinding(id: "pg-main", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-main", secret: secret("histSecret99"))],
			purgeValues: [secret(secretUrl)],
			purgeTokens: [secret("histSecret99")],
			home: home
		)).get()
		#expect(result.historyEntriesPurged >= 1)

		// Verify history timeline has zero remaining revealable copies of secretUrl:
		try VaultKeychainTransactionLock.withLock {
			let stored = try HistoryOperations.stored(store, vaultId: vaultId)
			let timeline = try HistoryOperations.timeline(store, vaultId: vaultId, filter: nil)
			if let stored, let timeline {
				let ids = timeline.rows.compactMap { row -> String? in
					if case .entry(let entry) = row { return entry.id }
					return nil
				}
				if !ids.isEmpty {
					let revealed = try HistoryEngine.reveal(stored, ids: ids)
					for blob in revealed.blobs.items {
						let text = blob.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
						#expect(!text.contains("histSecret99"))
					}
				}
			}
		}
	}

	@Test("supabaseRoot2021 trust preset round-trips through bundled Rust bindings validator")
	func supabaseTrustPresetRoundTripsThroughRustEngine() throws {
		let pg = ProjectBindingsRecord.PostgresqlBinding(
			host: "aws-0-us-east-1.pooler.supabase.com",
			port: 6543,
			database: "postgres",
			user: "postgres.projref123",
			provider: .supabase,
			mode: .transactionPooler,
			urlSyntax: .uri,
			upstreamAuth: .scram,
			trust: .providerPreset(preset: .supabaseRoot2021)
		)
		let binding = ProjectBindingsRecord.BindingRecord(
			id: "pg-supa",
			generation: 1,
			environment: "default",
			key: "DATABASE_URL",
			label: "Supabase",
			hiddenForm: "postgres://postgres.projref123:[hidden]@aws-0-us-east-1.pooler.supabase.com:6543/postgres",
			placeholderShape: "postgres://postgres:lpms_...@127.0.0.1:<port>/postgres",
			credentialGroup: "supabase-projref123",
			state: .active,
			policy: .init(),
			spec: .postgresql(pg)
		)
		let record = ProjectBindingsRecord(vaultId: "proj-supa", generation: 1, projectLabel: "Supa", bindings: [binding])
		let encoded = try record.encoded()
		let validated = try BrokeredEngine.validateBindings(vaultId: "proj-supa", bindings: encoded)
		let mirror = try JSONDecoder().decode(BrokeredMirror.self, from: validated.mirrorBytes)
		#expect(mirror.environments["default"]?["DATABASE_URL"]?.bindingId == "pg-supa")
		let decoded = try ProjectBindingsRecord.decode(encoded)
		if case .postgresql(let decodedPg) = decoded.bindings[0].spec {
			#expect(decodedPg.trust == .providerPreset(preset: .supabaseRoot2021))
		} else {
			Issue.record("expected postgresql binding")
		}
	}

	@Test("override purge scopes key purges per environment while purging matching secret values across all environments")
	func overridePurgeScopesKeysPerEnvAndValuesProjectWide() throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let service = KeychainService(testingService: "dev.lpm.vault.ovr-scope", backend: shared, brokerBackend: broker)
		let store = SharedKeychainStore(service: "dev.lpm.vault.ovr-scope", backend: shared, brokerStore: BrokerKeychainStore(backend: broker))
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-ovr-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		let vaultId = "proj-ovr-scope"
		let secretA = "sk_" + "test_secretA_9876543210abcdef"
		let secretB = "sk_" + "test_secretB_1234567890fedcba"
		guard case .success = service.createEnvironments(
			vaultId: vaultId,
			projectName: "OvrScope",
			projectPath: "",
			environments: [
				"dev": ["KEY_A": secretA, "KEY_B": "unrelated_dev_b"],
				"prod": ["KEY_B": secretB, "KEY_A": "unrelated_prod_a"],
				"staging": ["COPIED": "unrelated_staging_raw"],
			],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		_ = try service.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: home).get()

		let markerBefore = try #require(shared.data(try CompanionEngine.markerAccount(vaultId: vaultId)))
		let overridePlan = try OverridesEngine.plan(
			vaultId: vaultId,
			marker: markerBefore,
			record: nil,
			hasValues: true,
			names: Array(shared.accounts).sorted(),
			edits: [
				.set(environment: "dev", key: "KEY_A", value: secret(secretA)),
				.set(environment: "dev", key: "KEY_B", value: secret("keep_dev_b")),
				.set(environment: "prod", key: "KEY_B", value: secret(secretB)),
				.set(environment: "prod", key: "KEY_A", value: secret("keep_prod_a")),
				.set(environment: "staging", key: "LEAKED_COPY", value: secret(secretA)),
			]
		)
		guard case .planned(let writes, _, _) = overridePlan else { Issue.record("expected overrides plan"); return }
		try store.applyVaultTransaction(writes.map { .write(account: $0.account, data: $0.bytes.withUnsafeBytes { Data($0) }) }, history: nil)

		let httpBindingA = sampleHttpBinding(id: "http-dev-a", environment: "dev", key: "KEY_A")
		let httpBindingB = sampleHttpBinding(id: "http-prod-b", environment: "prod", key: "KEY_B")

		let result = try service.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "OvrScope",
			bindings: [httpBindingA, httpBindingB],
			secrets: [
				.init(bindingId: "http-dev-a", secret: secret(secretA)),
				.init(bindingId: "http-prod-b", secret: secret(secretB)),
			],
			purgeValues: [secret(secretA), secret(secretB)],
			purgeTokens: [secret(secretA), secret(secretB)],
			home: home
		)).get()

		let purgedSet = Set(result.purgedOverrideKeys.map { "\($0.environment).\($0.key)" })
		#expect(purgedSet.contains("dev.KEY_A"))
		#expect(purgedSet.contains("prod.KEY_B"))
		#expect(purgedSet.contains("staging.LEAKED_COPY"))
		#expect(!purgedSet.contains("dev.KEY_B"))
		#expect(!purgedSet.contains("prod.KEY_A"))
	}

	@Test("ordinary raw write refuses shadowing a brokered key and restore preserves local-only bindings and rolls back on changedSinceReview")
	func rawWriteRefusesBrokerShadowAndRestorePreservesLocalBindingsAndRollsBack() async throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let keychain = KeychainService(testingService: "dev.lpm.vault.shadow-restore", backend: shared, brokerBackend: broker)
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-sr-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		let vaultId = "proj-shadow-restore"
		guard case .success = keychain.createEnvironments(
			vaultId: vaultId,
			projectName: "ShadowRestore",
			projectPath: "",
			environments: ["default": [
				"DATABASE_URL": "postgres://u:pw1@db.example.com/app",
				"PLAIN": "v1",
			]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		let localProt = ProtectionRecord(vaultId: vaultId, generation: 2, public: ["default": ["PLAIN"]], destinations: [])
		_ = try keychain.enableProtectionResult(vaultId: vaultId, record: localProt, home: home).get()
		_ = try keychain.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "ShadowRestore",
			bindings: [samplePostgresBinding(id: "pg-local-only", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-local-only", secret: secret("pw1"))],
			home: home
		)).get()

		// Ordinary raw write trying to re-add DATABASE_URL must be refused:
		let shadowWrite = keychain.applyVaultTransaction(
			project: .update(vaultId: vaultId, environments: ["default": ["DATABASE_URL": "postgres://raw", "PLAIN": "v1"]], source: VaultHistorySource(.set)),
			data: []
		)
		guard case .failure(.brokered(let shadowCode, _)) = shadowWrite else {
			Issue.record("expected raw write to brokered key to be refused"); return
		}
		#expect(shadowCode == "brokered.raw_value_shadows_brokered_key")

		// Merge restore with stale expected values must fail preflight without mutating protection or broker bindings:
		let coordinator = VaultPersistenceCoordinator(service: keychain)
		let backupBinding = sampleHttpBinding(id: "http-backup", environment: "default", key: "STRIPE_SECRET_KEY")
		let backupBindingsRecord = ProjectBindingsRecord(vaultId: vaultId, generation: 1, projectLabel: "ShadowRestore", bindings: [backupBinding])
		let backupCredB64 = Data(("sk_" + "test_backup_1234567890abcdef").utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
		let payload = VaultProtectedRestorePayload(
			protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: ["default": ["PLAIN", "EXTRA_PUBLIC"]], destinations: []),
			brokerBindings: backupBindingsRecord,
			brokerCredentials: [.init(vaultId: vaultId, bindingId: "http-backup", credential: backupCredB64)],
			backupRawEnvironments: ["default": ["PLAIN": "v1"]]
		)
		let staleResult = await coordinator.restoreProject(
			.merge(vaultId: vaultId, expected: ["default": ["PLAIN": "WRONG_STALE"]], merged: ["default": ["PLAIN": "v1"]]),
			protectedRestore: payload
		)
		#expect(staleResult == .changedSinceReview)
		let protAfterStale = try #require(try keychain.protectionRecordResult(vaultId: vaultId).get())
		#expect(protAfterStale.generation == 2)
		let bindingsAfterStale = try #require(try keychain.brokerBindingsResult(vaultId: vaultId).get())
		#expect(bindingsAfterStale.bindings.map(\.id) == ["pg-local-only"])
		#expect(bindingsAfterStale.bindings[0].state == .active)

		// Valid merge restore preserves local-only binding + intersects protection policy (never widening EXTRA_PUBLIC):
		let mergeResult = await coordinator.restoreProject(
			.merge(vaultId: vaultId, expected: ["default": ["PLAIN": "v1"]], merged: ["default": ["PLAIN": "v1"]]),
			protectedRestore: payload
		)
		guard case .written = mergeResult else { Issue.record("expected merge restore success: \(mergeResult)"); return }
		let protAfterMerge = try #require(try keychain.protectionRecordResult(vaultId: vaultId).get())
		#expect(protAfterMerge.generation == 3)
		#expect(protAfterMerge.public["default"] == ["PLAIN"])
		let bindingsAfterMerge = try #require(try keychain.brokerBindingsResult(vaultId: vaultId).get())
		#expect(Set(bindingsAfterMerge.bindings.map(\.id)) == Set(["pg-local-only", "http-backup"]))
		#expect(bindingsAfterMerge.bindings.allSatisfy { $0.state == .active })
	}

	@Test("conversion refuses cross-environment secret duplicates before staging, ignores PG companion values, and succeeds with history off")
	func conversionPreflightRefusesDuplicatesPreservesCompanionsAndHandlesHistoryOff() throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let service = KeychainService(testingService: "dev.lpm.vault.preflight", backend: shared, brokerBackend: broker)
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-pf-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		// 1. Duplicate secret in another environment must be refused BEFORE staging any broker records:
		let dupVault = "proj-dup-env"
		guard case .success = service.createEnvironments(
			vaultId: dupVault,
			projectName: "DupEnv",
			projectPath: "",
			environments: [
				"default": ["DATABASE_URL": "postgres://u:supersecretpw@db.example.com/app"],
				"test": ["DATABASE_URL": "postgres://u:supersecretpw@db.example.com/app"],
			],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		_ = try service.enableProtectionResult(vaultId: dupVault, record: .empty(vaultId: dupVault), home: home).get()
		let dupResult = service.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: dupVault,
			projectLabel: "DupEnv",
			bindings: [samplePostgresBinding(id: "pg-dup", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-dup", secret: secret("supersecretpw"))],
			purgeTokens: [secret("supersecretpw")],
			home: home
		))
		guard case .failure(.brokered(let dupCode, _)) = dupResult else {
			Issue.record("expected secret_still_in_values refusal before staging"); return
		}
		#expect(dupCode == "brokered.secret_still_in_values")
		#expect(try service.brokerBindingsResult(vaultId: dupVault).get() == nil)
		#expect(broker.data(SharedKeychainStore.pendingConversionAccount(vaultId: dupVault)) == nil)

		// 2. Discrete PG companion values (PGHOST=localhost, PGPORT=5432) must NOT trigger value purge
		//    against unrelated keys or fail conversion when history is turned off:
		let compVault = "proj-pg-companion"
		guard case .success = service.createEnvironments(
			vaultId: compVault,
			projectName: "PGCompanion",
			projectPath: "",
			environments: [
				"default": [
					"PGPASSWORD": "unique_pg_secret_99",
					"PGHOST": "localhost",
					"PGPORT": "5432",
					"PGUSER": "postgres",
					"PGDATABASE": "app",
				],
				"staging": ["CACHE_HOST": "localhost", "CACHE_PORT": "5432"],
			],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		_ = try service.setHistoryEnabledResult(vaultId: compVault, enabled: false).get()
		_ = try service.enableProtectionResult(vaultId: compVault, record: .empty(vaultId: compVault), home: home).get()
		var discreteBinding = samplePostgresBinding(id: "pg-discrete", environment: "default", key: "PGPASSWORD")
		if case .postgresql(var pgSpec) = discreteBinding.spec {
			pgSpec.urlSyntax = .discreteVars
			pgSpec.discreteKeys = .init(hostKey: "PGHOST", portKey: "PGPORT", userKey: "PGUSER", databaseKey: "PGDATABASE")
			discreteBinding.spec = .postgresql(pgSpec)
		}
		let convResult = try service.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: compVault,
			projectLabel: "PGCompanion",
			bindings: [discreteBinding],
			secrets: [.init(bindingId: "pg-discrete", secret: secret("unique_pg_secret_99"))],
			purgeTokens: [secret("unique_pg_secret_99")],
			home: home
		)).get()
		#expect(convResult.bindings.bindings.count == 1)
		let projectAfter = try #require(try service.getProjectResult(vaultId: compVault).get())
		#expect(projectAfter.environments["staging"]?["CACHE_HOST"] == "localhost")
		#expect(projectAfter.environments["default"]?["PGHOST"] == nil)
		#expect(projectAfter.environments["default"]?["PGPASSWORD"] == nil)

		// 3. Protection update attempting to make an active brokered key public must be refused:
		let badProt = ProtectionRecord(vaultId: compVault, generation: 2, public: ["default": ["PGPASSWORD"]], destinations: [])
		let badProtResult = service.enableProtectionResult(vaultId: compVault, record: badProt, home: home)
		guard case .failure(.brokered(let protCode, _)) = badProtResult else {
			Issue.record("expected brokered_key_in_public_list refusal"); return
		}
		#expect(protCode == "brokered.brokered_key_in_public_list")
	}

	@Test("unlock reconcile restores broker protection when shared marker is tampered to removing without broker disable intent")
	func unlockReconcileRestoresTamperedRemovingMarker() throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let service = KeychainService(testingService: "dev.lpm.vault.tamper-removing", backend: shared, brokerBackend: broker)
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-tr-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		let vaultId = "proj-tamper"
		guard case .success = service.createEnvironments(
			vaultId: vaultId, projectName: "Tamper", projectPath: "",
			environments: ["default": ["API_KEY": "secret"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		let initial = ProtectionRecord(vaultId: vaultId, generation: 2, public: [:], destinations: [])
		_ = try service.enableProtectionResult(vaultId: vaultId, record: initial, home: home).get()

		// Tamper only the shared marker to protected.state = "removing" without a Vault broker disable-intent:
		let markerAccount = try CompanionEngine.markerAccount(vaultId: vaultId)
		let tamperedMarker = try ProtectionMarkerPlanner.markerBytes(
			vaultId: vaultId,
			existingMarker: shared.data(markerAccount),
			protectedState: "removing"
		)
		try shared.write(service: "dev.lpm.vault.tamper-removing", account: markerAccount, data: tamperedMarker, access: .automatic)

		let maintenance = try service.maintainCompanionStorage().get()
		#expect(maintenance.restoredProtectionProjects == [vaultId])
		let restored = try #require(try service.protectionRecordResult(vaultId: vaultId).get())
		#expect(restored == initial)
	}

	@Test("restore refuses URL aliases of brokered credentials, rolls back values on stage 4 failure, and validates pairing allowances strictly")
	func restoreAliasRefusalRollbackAndPairingAllowanceValidation() async throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let keychain = KeychainService(testingService: "dev.lpm.vault.restore-alias", backend: shared, brokerBackend: broker)
		let coordinator = VaultPersistenceCoordinator(service: keychain)
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-ra-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		let vaultId = "proj-alias-restore"
		guard case .success = keychain.createEnvironments(
			vaultId: vaultId, projectName: "AliasRestore", projectPath: "",
			environments: ["default": ["DATABASE_URL": "postgres://u:p%40ss123@db.example.com/app", "PLAIN": "ok"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		_ = try keychain.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: home).get()
		_ = try keychain.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "AliasRestore",
			bindings: [samplePostgresBinding(id: "pg-alias", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-alias", secret: secret("p@ss123"))],
			purgeTokens: [secret("p@ss123")],
			home: home
		)).get()

		// Attempting to restore DIRECT_URL containing the same percent-encoded PG password
		// (even when the backup carries valid broker items) must be refused by alias detection:
		let incomingBinding = samplePostgresBinding(id: "pg-alias", environment: "default", key: "DATABASE_URL")
		let incomingCredB64 = Data("p@ss123".utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
		let aliasMerge = await coordinator.restoreProject(
			.merge(
				vaultId: vaultId,
				expected: ["default": ["PLAIN": "ok"]],
				merged: ["default": ["PLAIN": "ok", "DIRECT_URL": "postgresql://u:p%40ss123@db.example.com/app"]]
			),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 2),
				brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 2, projectLabel: "AliasRestore", bindings: [incomingBinding]),
				brokerCredentials: [.init(vaultId: vaultId, bindingId: "pg-alias", credential: incomingCredB64)],
				backupRawEnvironments: ["default": ["DIRECT_URL": "postgresql://u:p%40ss123@db.example.com/app"]]
			)
		)
		guard case .failure(.brokered(let aliasCode, _)) = aliasMerge else {
			Issue.record("expected restore refusal for URL alias of brokered credential"); return
		}
		#expect(aliasCode == "backup.restore_refused")

		// Control: restoring an unrelated URL with a different password alongside valid broker items succeeds:
		let controlMerge = await coordinator.restoreProject(
			.merge(
				vaultId: vaultId,
				expected: ["default": ["PLAIN": "ok"]],
				merged: ["default": ["PLAIN": "ok", "OTHER_DB_URL": "postgresql://u:otherSecret99@db2.example.com/app"]]
			),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 2),
				brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 2, projectLabel: "AliasRestore", bindings: [incomingBinding]),
				brokerCredentials: [.init(vaultId: vaultId, bindingId: "pg-alias", credential: incomingCredB64)],
				backupRawEnvironments: ["default": ["OTHER_DB_URL": "postgresql://u:otherSecret99@db2.example.com/app"]]
			)
		)
		guard case .written = controlMerge else {
			Issue.record("expected control restore with unrelated DB password to succeed: \(controlMerge)"); return
		}

		// Pairing allowance must reject lowercase codes, disallowed invisible scalars, and non-canonical origins:
		let validExpiry = UInt64(Date().timeIntervalSince1970) + 300
		if case .success = keychain.writePairingAllowanceResult(code: "abc123", principal: "usr_1", origin: "https://lpm.dev", expiresAt: validExpiry) {
			Issue.record("lowercase pairing code should be rejected")
		}
		if case .success = keychain.writePairingAllowanceResult(code: "ABC123", principal: "usr\u{2800}1", origin: "https://lpm.dev", expiresAt: validExpiry) {
			Issue.record("disallowed Braille blank principal should be rejected")
		}
		if case .success = keychain.writePairingAllowanceResult(code: "ABC123", principal: "usr_1", origin: "https://lpm.dev/", expiresAt: validExpiry) {
			Issue.record("trailing-slash origin should be rejected")
		}
		_ = try keychain.writePairingAllowanceResult(code: "ABC123", principal: "usr_1", origin: "https://lpm.dev", expiresAt: validExpiry).get()

		// BrokeredEngine decodes omitted bindings, spaced credentials JSON, and vaultId == "credentials":
		let omittedBindings = Data(#"{"schemaVersion":1,"vaultId":"proj-1","generation":1,"projectLabel":"P"}"#.utf8)
		#expect(try ProjectBindingsRecord.decode(omittedBindings).bindings.isEmpty)
		let spacedCreds = secret(#"{"schemaVersion":1,"vaultId":"credentials","generation":1,"credentials": {"b1": "c2VjcmV0"}}"#)
		let extracted = try BrokeredEngine.extractBase64Credentials(from: spacedCreds)
		#expect(extracted.count == 1 && extracted[0].bindingId == "b1")
	}

	@Test("failed stage 4 restore rolls back stage 3 values, metadata summaries, and history cleanly")
	func failedStageFourRestoreRollsBackValuesWrite() async throws {
		final class FailSecondBindingsWriteBroker: BrokerKeychainItemBackend, @unchecked Sendable {
			let inner = TestBrokerKeychainBackend()
			var bindingsWrites = 0
			func read(account: String) throws -> Data? { try inner.read(account: account) }
			func readSecret(account: String) throws -> SecretBytes? { try inner.readSecret(account: account) }
			func write(account: String, data: Data, access: VaultCliAccess) throws {
				if account.hasPrefix("bindings:") {
					bindingsWrites += 1
					if bindingsWrites == 2 {
						throw KeychainStoreError.status(operation: "activate bindings", code: errSecIO)
					}
				}
				try inner.write(account: account, data: data, access: access)
			}
			func writeSecret(account: String, secret: SecretBytes, access: VaultCliAccess) throws {
				try inner.writeSecret(account: account, secret: secret, access: access)
			}
			@discardableResult
			func delete(account: String) throws -> Bool { try inner.delete(account: account) }
			func cliAccess(account: String) throws -> VaultCliAccess { try inner.cliAccess(account: account) }
			@discardableResult
			func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess {
				try inner.setCliAccess(account: account, access: access)
			}
			func setCliAccessIfPresent(account: String, access: VaultCliAccess) throws -> Bool {
				try inner.setCliAccessIfPresent(account: account, access: access)
			}
			func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] { try inner.listing() }
			func probe(account: String, openAccounts: [String]) -> KeychainProbeOutcome {
				inner.probe(account: account, openAccounts: openAccounts)
			}
		}

		// Case 1: New protected project fails in Stage 4 -> Stage 3 raw values item is deleted cleanly:
		let sharedNew = RecordingSharedBackend()
		let failingBrokerNew = FailSecondBindingsWriteBroker()
		let keychainNew = KeychainService(testingService: "dev.lpm.vault.rb-new", backend: sharedNew, brokerBackend: failingBrokerNew)
		let coordinatorNew = VaultPersistenceCoordinator(service: keychainNew)
		let newVault = "proj-rb-new"
		let binding = sampleHttpBinding(id: "http-1", environment: "default", key: "STRIPE_SECRET_KEY")
		let credB64 = Data(("sk_" + "test_rb_1234567890abcdef").utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
		let payloadNew = VaultProtectedRestorePayload(
			protection: ProtectionRecord(vaultId: newVault, generation: 1, public: [:], destinations: []),
			brokerBindings: ProjectBindingsRecord(vaultId: newVault, generation: 1, projectLabel: "RBNew", bindings: [binding]),
			brokerCredentials: [.init(vaultId: newVault, bindingId: "http-1", credential: credB64)],
			backupRawEnvironments: ["default": ["SECRET_RAW": "must-not-leak"]]
		)
		let resNew = await coordinatorNew.restoreProject(
			.create(VaultProject(id: newVault, name: "RBNew", path: "", environments: ["default": ["SECRET_RAW": "must-not-leak"]]), listed: true),
			protectedRestore: payloadNew
		)
		guard case .failure = resNew else { Issue.record("expected stage 4 failure"); return }
		#expect(sharedNew.data(newVault) == nil)
		#expect(try keychainNew.protectionRecordResult(vaultId: newVault).get() == nil)
		#expect(try keychainNew.brokerBindingsResult(vaultId: newVault).get() == nil)

		// Case 2: Merge into existing unprotected project adding a new environment fails in Stage 4 ->
		// incoming values, sidebar metadata summaries, and staged history snapshot are all rolled back:
		let sharedMerge = RecordingSharedBackend()
		let failingBrokerMerge = FailSecondBindingsWriteBroker()
		let keychainMerge = KeychainService(testingService: "dev.lpm.vault.rb-merge", backend: sharedMerge, brokerBackend: failingBrokerMerge)
		let coordinatorMerge = VaultPersistenceCoordinator(service: keychainMerge)
		let mergeVault = "proj-rb-merge"
		guard case .success = keychainMerge.createEnvironments(
			vaultId: mergeVault, projectName: "RBMerge", projectPath: "",
			environments: ["default": ["EXISTING": "keep"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		guard case .success = keychainMerge.applyVaultTransaction(
			project: .update(vaultId: mergeVault, environments: ["default": ["EXISTING": "keep", "OTHER": "x"]], source: VaultHistorySource(.editKey)),
			data: []
		) else { Issue.record("edit failed"); return }
		let payloadMerge = VaultProtectedRestorePayload(
			protection: ProtectionRecord(vaultId: mergeVault, generation: 1, public: [:], destinations: []),
			brokerBindings: ProjectBindingsRecord(vaultId: mergeVault, generation: 1, projectLabel: "RBMerge", bindings: [binding]),
			brokerCredentials: [.init(vaultId: mergeVault, bindingId: "http-1", credential: credB64)],
			backupRawEnvironments: [
				"default": ["EXISTING": "keep", "OTHER": "x", "INCOMING_SECRET": "do-not-keep-rb"],
				"staging": ["EXTRA": "staged-secret"],
			]
		)
		let resMerge = await coordinatorMerge.restoreProject(
			.merge(
				vaultId: mergeVault,
				expected: ["default": ["EXISTING": "keep", "OTHER": "x"]],
				merged: [
					"default": ["EXISTING": "keep", "OTHER": "x", "INCOMING_SECRET": "do-not-keep-rb"],
					"staging": ["EXTRA": "staged-secret"],
				]
			),
			protectedRestore: payloadMerge
		)
		guard case .failure = resMerge else { Issue.record("expected stage 4 merge failure"); return }
		let projectAfterFail = try #require(try keychainMerge.getProjectResult(vaultId: mergeVault).get())
		#expect(projectAfterFail.environments == ["default": ["EXISTING": "keep", "OTHER": "x"]])
		#expect(try keychainMerge.protectionRecordResult(vaultId: mergeVault).get() == nil)
		let metadataAfterFail = try keychainMerge.listProjectMetadataResult().get().first { $0.id == mergeVault }
		#expect(metadataAfterFail?.environmentSummaries.map(\.name).sorted() == ["default"])
		if let timeline = try keychainMerge.historyTimelineResult(vaultId: mergeVault, filter: nil).get() {
			let ids: [String] = timeline.rows.compactMap { row in
				if case .entry(let entry) = row { return entry.id }
				return nil
			}
			if !ids.isEmpty {
				let revealed = try keychainMerge.historyRevealResult(vaultId: mergeVault, ids: ids).get()
				let historyValues = revealed.blobs.items.map { blob in blob.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } }
				#expect(!historyValues.contains("do-not-keep-rb"))
				#expect(!historyValues.contains("staged-secret"))
			}
		}
	}

	@Test("conversion uses word-boundary matching for short tokens so unrelated overrides like postgres_admin do not wedge conversion")
	func shortTokenConversionRespectsWordBoundariesInOverrides() throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let keychain = KeychainService(testingService: "dev.lpm.vault.wb-override", backend: shared, brokerBackend: broker)
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-wb-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		let vaultId = "proj-wb-override"
		guard case .success = keychain.createEnvironments(
			vaultId: vaultId, projectName: "WordBoundary", projectPath: "",
			environments: ["default": ["DATABASE_URL": "postgres://u:postgres@db.example.com/app", "PLAIN": "ok"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		_ = try keychain.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: home).get()

		// Seed a personal override containing "postgres_admin" (NOT a word-boundary match for "postgres"):
		let markerAccount = try CompanionEngine.markerAccount(vaultId: vaultId)
		let plan = try OverridesEngine.plan(
			vaultId: vaultId,
			marker: shared.data(markerAccount),
			record: nil,
			hasValues: true,
			names: Array(shared.accounts).sorted(),
			edits: [.set(environment: "default", key: "ADMIN_ROLE", value: secret("postgres_admin"))]
		)
		guard case .planned(let writes, _, _) = plan else { Issue.record("expected override plan"); return }
		for write in writes {
			try shared.write(service: "dev.lpm.vault.wb-override", account: write.account, data: write.bytes.withUnsafeBytes { Data($0) }, access: .automatic)
		}

		let result = try keychain.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "WordBoundary",
			bindings: [samplePostgresBinding(id: "pg-wb", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-wb", secret: secret("postgres"))],
			purgeTokens: [secret("postgres")],
			home: home
		)).get()
		#expect(result.bindings.bindings.first?.state == .active)
		#expect(broker.data(SharedKeychainStore.pendingConversionAccount(vaultId: vaultId)) == nil)
	}

	@Test("all-disabled broker bindings backup restores cleanly and feature-marker-only tampering marks backup state unknown")
	func allDisabledBackupRestoresAndMarkerOnlyTamperMarksInventoryUnknown() async throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let keychain = KeychainService(testingService: "dev.lpm.vault.disabled-restore", backend: shared, brokerBackend: broker)
		let coordinator = VaultPersistenceCoordinator(service: keychain)

		let vaultId = "proj-all-disabled"
		var disabledBinding = sampleHttpBinding(id: "http-disabled", environment: "default", key: "STRIPE_SECRET_KEY")
		disabledBinding.state = .disabled
		let res = await coordinator.restoreProject(
			.create(VaultProject(id: vaultId, name: "AllDisabled", path: "", environments: ["default": ["PLAIN": "ok"]]), listed: true),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
				brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 1, projectLabel: "AllDisabled", bindings: [disabledBinding]),
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["PLAIN": "ok"]]
			)
		)
		guard case .written = res else {
			Issue.record("expected all-disabled restore to succeed: \(res)"); return
		}
		let storedBindings = try #require(try keychain.brokerBindingsResult(vaultId: vaultId).get())
		#expect(storedBindings.bindings.count == 1 && storedBindings.bindings[0].state == .disabled)

		// Feature marker claiming `protected` with NO `__vault_companion_*` record and NO broker protection
		// must still be inspected by backupInventoryResult and marked `protectionStateUnknown == true`:
		let markerOnlyShared = RecordingSharedBackend()
		let markerOnlyBroker = TestBrokerKeychainBackend()
		let markerOnlyService = KeychainService(testingService: "dev.lpm.vault.marker-only", backend: markerOnlyShared, brokerBackend: markerOnlyBroker)
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-mo-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))
		let mv = "proj-marker-only"
		guard case .success = markerOnlyService.createEnvironments(
			vaultId: mv, projectName: "MarkerOnly", projectPath: "",
			environments: ["default": ["KEY": "val"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		_ = try markerOnlyService.enableProtectionResult(vaultId: mv, record: .empty(vaultId: mv), home: home).get()
		// Delete BOTH shared and broker protection records, leaving ONLY the `__vault_features_v1__:` marker:
		let sharedProtAccount = try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.protectionKind, vaultId: mv)
		_ = try markerOnlyShared.delete(service: "dev.lpm.vault.marker-only", account: sharedProtAccount)
		_ = try markerOnlyBroker.delete(account: try BrokeredEngine.protectionAccount(vaultId: mv))
		let inventory = try markerOnlyService.backupInventoryResult().get()
		#expect(!inventory.projects.contains { $0.vaultId == mv && !$0.protectionStateUnknown })
		#expect(
			inventory.companion.excluded.contains { $0.vaultId == mv }
				|| inventory.projects.first { $0.vaultId == mv }?.protectionStateUnknown == true
		)
	}

	@Test("create restore duplicate-item collision never deletes an existing item")
	func createRestoreDuplicateItemCollisionPreservesExistingPayload() async throws {
		final class MissingFromListingSharedBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			let hiddenAccount: String

			init(hiddenAccount: String) {
				self.hiddenAccount = hiddenAccount
			}

			func read(service: String, account: String) throws -> Data? {
				try inner.read(service: service, account: account)
			}
			func write(service: String, account: String, data: Data) throws {
				try inner.write(service: service, account: account, data: data)
			}
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				try inner.write(service: service, account: account, data: data, access: access)
			}
			func add(service: String, account: String, data: Data) throws {
				try inner.add(service: service, account: account, data: data)
			}
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				try inner.add(service: service, account: account, data: data, access: access)
			}
			@discardableResult
			func delete(service: String, account: String) throws -> Bool {
				try inner.delete(service: service, account: account)
			}
			func accounts(service: String) throws -> [String: VaultCliAccess] {
				var all = try inner.accounts(service: service)
				all.removeValue(forKey: hiddenAccount)
				return all
			}
			func cliAccess(service: String, account: String) throws -> VaultCliAccess {
				try inner.cliAccess(service: service, account: account)
			}
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess {
				try inner.setCliAccess(service: service, account: account, access: access)
			}
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome {
				inner.probe(service: service, account: account, openAccounts: openAccounts)
			}
		}

		let vaultId = "proj-dup-preserve"
		let shared = MissingFromListingSharedBackend(hiddenAccount: vaultId)
		let broker = TestBrokerKeychainBackend()
		let keychain = KeychainService(testingService: "dev.lpm.vault.dup-preserve", backend: shared, brokerBackend: broker)
		let coordinator = VaultPersistenceCoordinator(service: keychain)

		// Pre-populate the existing payload directly so listing misses it, but add() collides with errSecDuplicateItem.
		let existingData = Data("{\"environments\":{\"default\":{\"KEEP\":\"precious\"}}}".utf8)
		try shared.write(service: "dev.lpm.vault.dup-preserve", account: vaultId, data: existingData)

		let res = await coordinator.restoreProject(
			.create(VaultProject(id: vaultId, name: "Dup", path: "", environments: ["default": ["NEW": "v"]]), listed: true),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["NEW": "v"]]
			)
		)
		guard case .failure(.duplicateItem) = res else {
			Issue.record("Expected duplicateItem failure, got \(res)")
			return
		}
		// Pre-existing payload MUST survive untouched, while newly staged protection AND marker are rolled back cleanly.
		#expect(shared.inner.data(vaultId) == existingData)
		#expect(try keychain.protectionRecordResult(vaultId: vaultId).get() == nil)
		let markerAccount = try CompanionEngine.markerAccount(vaultId: vaultId)
		#expect(shared.inner.data(markerAccount) == nil)
	}

	@Test("create restore cleans up post-write orphan-metadata collision and preserves pre-existing payload on pre-write auth failure")
	func createRestoreTracksActualPayloadCreationAcrossPostWriteDuplicateAndPreWriteAuthFailure() async throws {
		// 1. Post-write duplicate: indexed project whose values item was removed externally;
		//    restoring as a listed new project writes values, then hits orphan metadata errSecDuplicateItem.
		//    Rollback MUST remove the newly written payload, protection, and marker.
		let sharedOrphan = RecordingSharedBackend()
		let brokerOrphan = TestBrokerKeychainBackend()
		let keychainOrphan = KeychainService(testingService: "dev.lpm.vault.orphan-meta", backend: sharedOrphan, brokerBackend: brokerOrphan)
		let coordinatorOrphan = VaultPersistenceCoordinator(service: keychainOrphan)
		let orphanVault = "proj-orphan-meta"
		guard case .success = keychainOrphan.createEnvironments(
			vaultId: orphanVault, projectName: "OrphanMeta", projectPath: "",
			environments: ["default": ["OLD": "1"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		// Delete ONLY the values item so index metadata and history remain orphaned.
		_ = try sharedOrphan.delete(service: "dev.lpm.vault.orphan-meta", account: orphanVault)
		let orphanMarker = try CompanionEngine.markerAccount(vaultId: orphanVault)
		let priorOrphanMarker = sharedOrphan.data(orphanMarker)
		let priorOrphanAccounts = try sharedOrphan.accounts(service: "dev.lpm.vault.orphan-meta")

		let resOrphan = await coordinatorOrphan.restoreProject(
			.create(VaultProject(id: orphanVault, name: "OrphanMeta", path: "", environments: ["default": ["BACKUP_SECRET": "must-not-linger"]]), listed: true),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: orphanVault, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["BACKUP_SECRET": "must-not-linger"]]
			)
		)
		guard case .failure(.duplicateItem) = resOrphan else {
			Issue.record("Expected duplicateItem from orphan metadata, got \(resOrphan)")
			return
		}
		#expect(sharedOrphan.data(orphanVault) == nil)
		#expect(try keychainOrphan.protectionRecordResult(vaultId: orphanVault).get() == nil)
		#expect(sharedOrphan.data(orphanMarker) == priorOrphanMarker)
		// Every pre-existing orphan record (history, metadata, discovery shard, and automatic marker) MUST survive intact.
		let afterOrphanAccounts = try sharedOrphan.accounts(service: "dev.lpm.vault.orphan-meta")
		#expect(afterOrphanAccounts == priorOrphanAccounts)
		#expect(afterOrphanAccounts[orphanMarker] == .automatic)

		// 1a. Stage 4 rollback over orphan records (both listed and hidden restores):
		//     inject failure on the 2nd broker bindings write so Stage 3 commits and Stage 4 fails.
		//     Every pre-existing record (history key, head, part, marker, and for hidden also metadata + shard)
		//     MUST survive with exact original bytes and access policy, while newly written payload & protection vanish.
		final class FailSecondBindingsWriteBrokerBackend: BrokerKeychainItemBackend, @unchecked Sendable {
			let inner = TestBrokerKeychainBackend()
			private let lock = NSLock()
			var bindingsWrites = 0

			func read(account: String) throws -> Data? { try inner.read(account: account) }
			func write(account: String, data: Data, access: VaultCliAccess) throws {
				if account.hasPrefix("bindings:") {
					let count = lock.withLock { () -> Int in
						bindingsWrites += 1
						return bindingsWrites
					}
					if count == 2 {
						throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
					}
				}
				try inner.write(account: account, data: data, access: access)
			}
			@discardableResult
			func delete(account: String) throws -> Bool { try inner.delete(account: account) }
			func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] { try inner.listing() }
			func cliAccess(account: String) throws -> VaultCliAccess { try inner.cliAccess(account: account) }
			func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(account: account, access: access) }
		}

		for (caseName, listed, dropIndexMembership) in [("listed", true, true), ("hidden", false, false)] {
			let svcName = "dev.lpm.vault.stage4-orphan-\(caseName)"
			let sharedS4 = RecordingSharedBackend()
			let brokerS4 = FailSecondBindingsWriteBrokerBackend()
			let kcS4 = KeychainService(testingService: svcName, backend: sharedS4, brokerBackend: brokerS4)
			let coordS4 = VaultPersistenceCoordinator(service: kcS4)
			let vId = "proj-s4-orphan-\(caseName)"
			guard case .success = kcS4.createEnvironments(
				vaultId: vId, projectName: "Stage4Orphan", projectPath: "",
				environments: ["default": ["ORIG": "1"]],
				source: VaultHistorySource(.set)
			) else { Issue.record("seed create failed"); return }
			if dropIndexMembership {
				// Remove metadata and deactivate the empty shard via the real sidebar-removal path
				// while keeping orphan history + marker intact, then delete the payload so Stage 3
				// succeeds and Stage 4 hits the injected 2nd bindings write failure.
				#expect(kcS4.removeFromSidebar(vaultId: vId))
			}
			_ = try sharedS4.delete(service: svcName, account: vId)
			let beforeAccess = try sharedS4.accounts(service: svcName)
			var beforeBytes: [String: Data] = [:]
			for acct in beforeAccess.keys {
				beforeBytes[acct] = sharedS4.data(acct)
			}

			let incomingBinding = sampleHttpBinding(id: "http-s4", environment: "default", key: "API_KEY")
			let incomingCred = Data(("sk_" + "test_stage4_orphan_123456").utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
			let resS4 = await coordS4.restoreProject(
				.create(VaultProject(id: vId, name: "Stage4Orphan", path: "", environments: ["default": ["NEW": "2"]]), listed: listed),
				protectedRestore: VaultProtectedRestorePayload(
					protection: ProtectionRecord(vaultId: vId, generation: 1, public: [:], destinations: []),
					brokerBindings: ProjectBindingsRecord(vaultId: vId, generation: 1, projectLabel: "Stage4Orphan", bindings: [incomingBinding]),
					brokerCredentials: [.init(vaultId: vId, bindingId: "http-s4", credential: incomingCred)],
					backupRawEnvironments: ["default": ["NEW": "2"]]
				)
			)
			guard case .failure(.keychainLocked) = resS4 else {
				Issue.record("Expected Stage 4 keychainLocked failure for \(caseName) orphan restore, got \(resS4)")
				return
			}
			#expect(brokerS4.bindingsWrites == 2)
			let afterAccess = try sharedS4.accounts(service: svcName)
			#expect(afterAccess == beforeAccess)
			for (acct, expectedData) in beforeBytes {
				if acct == VaultKeychainRecordContract.projectIndexMarkerAccount {
					let actualObj = try JSONSerialization.jsonObject(with: try #require(sharedS4.data(acct)))
					let expectedObj = try JSONSerialization.jsonObject(with: expectedData)
					let actualCanon = try JSONSerialization.data(withJSONObject: actualObj, options: [.sortedKeys])
					let expectedCanon = try JSONSerialization.data(withJSONObject: expectedObj, options: [.sortedKeys])
					#expect(actualCanon == expectedCanon)
				} else {
					#expect(sharedS4.data(acct) == expectedData)
				}
			}
			#expect(sharedS4.data(vId) == nil)
			#expect(try kcS4.protectionRecordResult(vaultId: vId).get() == nil)
		}

		// 1a-extra. Rollback MUST NOT delete unrelated accounts written concurrently, MUST delete records
		//           created before a failed read-back verification, MUST fail closed on contradictory writable shard,
		//           and MUST NOT be blocked by unreadable unrelated project metadata.
		final class ScopedRollbackProbeBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			private let lock = NSLock()
			var injectUnrelatedOnWriteAccount: String?
			var unrelatedAccount = "second-project"
			var unrelatedPayload = Data("{\"environments\":{\"default\":{\"OTHER\":\"keep\"}}}".utf8)
			var corruptReadBackAccount: String?
			var unreadableAccounts = Set<String>()
			var contradictoryListingAccounts = Set<String>()

			func read(service: String, account: String) throws -> Data? {
				let unreadable = lock.withLock { unreadableAccounts.contains(account) }
				if unreadable { throw KeychainStoreError.status(operation: "read", code: errSecAuthFailed) }
				let data = try inner.read(service: service, account: account)
				guard let data else { return nil }
				let shouldCorrupt = lock.withLock { () -> Bool in
					guard corruptReadBackAccount == account else { return false }
					corruptReadBackAccount = nil
					return true
				}
				return shouldCorrupt ? (data + Data([0x00])) : data
			}
			func write(service: String, account: String, data: Data) throws { try inner.write(service: service, account: account, data: data) }
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				let shouldInject = lock.withLock { () -> Bool in
					guard injectUnrelatedOnWriteAccount == account else { return false }
					injectUnrelatedOnWriteAccount = nil
					return true
				}
				if shouldInject {
					try inner.add(service: service, account: unrelatedAccount, data: unrelatedPayload, access: .automatic)
				}
				try inner.write(service: service, account: account, data: data, access: access)
			}
			func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
			@discardableResult
			func delete(service: String, account: String) throws -> Bool { try inner.delete(service: service, account: account) }
			func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
			func listing(service: String, versions: Bool) throws -> KeychainListing {
				var list = try inner.listing(service: service, versions: versions)
				let bad = lock.withLock { contradictoryListingAccounts }
				for acct in bad where list.readings[acct] != nil {
					list.readings[acct] = .failure(.contradictoryApproval)
				}
				return list
			}
			func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
		}

		let probeSvc = "dev.lpm.vault.scoped-rollback"
		let probeShared = ScopedRollbackProbeBackend()
		let probeBroker = TestBrokerKeychainBackend()
		let probeKC = KeychainService(testingService: probeSvc, backend: probeShared, brokerBackend: probeBroker)
		let probeCoord = VaultPersistenceCoordinator(service: probeKC)
		let probeVault = "proj-stage1-verify-fail"
		let probeProtAcct = try CompanionEngine.recordAccount(kind: "protection", vaultId: probeVault)
		probeShared.injectUnrelatedOnWriteAccount = probeProtAcct
		probeShared.corruptReadBackAccount = probeProtAcct
		// Add an unrelated project metadata record that fails reads — MUST NOT block restore.
		let unrelatedMetaAcct = "\(VaultKeychainRecordContract.projectMetadataPrefix)unrelated-storage:unrelated-vault"
		try probeShared.inner.add(service: probeSvc, account: unrelatedMetaAcct, data: Data("{}".utf8), access: .automatic)
		probeShared.unreadableAccounts.insert(unrelatedMetaAcct)

		let resVerifyFail = await probeCoord.restoreProject(
			.create(VaultProject(id: probeVault, name: "VerifyFail", path: "", environments: ["default": ["A": "1"]]), listed: true),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: probeVault, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["A": "1"]]
			)
		)
		guard case .failure(.unexpectedStatus(errSecInternalComponent)) = resVerifyFail else {
			Issue.record("Expected integrity validation failure on Stage 1 protection read-back mismatch, got \(resVerifyFail)")
			return
		}
		// Unrelated concurrently created account survives; newly created protection companion & marker are cleaned up.
		#expect(probeShared.inner.data("second-project") == probeShared.unrelatedPayload)
		#expect(probeShared.inner.data(probeProtAcct) == nil)
		#expect(probeShared.inner.data(try CompanionEngine.markerAccount(vaultId: probeVault)) == nil)

		// Contradictory writable discovery shard MUST refuse listed restore before staging anything.
		let shardVault = "proj-bad-shard"
		guard case .success = probeKC.createEnvironments(
			vaultId: "seed-proj", projectName: "Seed", projectPath: "",
			environments: ["default": ["K": "V"]], source: VaultHistorySource(.set)
		) else { Issue.record("seed project failed"); return }
		let shardAccts = try probeShared.inner.accounts(service: probeSvc).keys.filter {
			$0.hasPrefix(VaultKeychainRecordContract.projectDiscoveryPrefix)
		}
		for s in shardAccts { probeShared.contradictoryListingAccounts.insert(s) }
		let resBadShard = await probeCoord.restoreProject(
			.create(VaultProject(id: shardVault, name: "BadShard", path: "", environments: ["default": ["A": "1"]]), listed: true),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: shardVault, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["A": "1"]]
			)
		)
		guard case .failure(.contradictoryApproval) = resBadShard else {
			Issue.record("Expected listed restore with contradictory writable shard to fail with contradictoryApproval before staging, got \(resBadShard)")
			return
		}
		#expect(probeShared.inner.data(try CompanionEngine.markerAccount(vaultId: shardVault)) == nil)
		#expect(probeShared.inner.data(try CompanionEngine.recordAccount(kind: "protection", vaultId: shardVault)) == nil)

		// Concurrent discovery membership added to an existing writable shard during Stage 1 MUST survive
		// Stage 1 verification failure AND Stage 4 failure, and a concurrently created shard MUST NOT be deleted.
		let concSvc = "dev.lpm.vault.concurrent-shard"
		final class ConcurrentShardProbeBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			private let lock = NSLock()
			var onWriteAccount: String?
			var onWriteAction: (@Sendable () -> Void)?
			var failNextDeleteAccount: String?

			func read(service: String, account: String) throws -> Data? { try inner.read(service: service, account: account) }
			func write(service: String, account: String, data: Data) throws { try inner.write(service: service, account: account, data: data) }
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				let action = lock.withLock { () -> (@Sendable () -> Void)? in
					guard onWriteAccount == account else { return nil }
					onWriteAccount = nil
					let a = onWriteAction
					onWriteAction = nil
					return a
				}
				action?()
				try inner.write(service: service, account: account, data: data, access: access)
			}
			func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
			@discardableResult
			func delete(service: String, account: String) throws -> Bool {
				let shouldFail = lock.withLock { () -> Bool in
					guard failNextDeleteAccount == account else { return false }
					failNextDeleteAccount = nil
					return true
				}
				if shouldFail { throw KeychainStoreError.status(operation: "delete", code: errSecInteractionNotAllowed) }
				return try inner.delete(service: service, account: account)
			}
			func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
			func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
		}

		let concShared = ConcurrentShardProbeBackend()
		let concBroker = FailSecondBindingsWriteBrokerBackend()
		let concKC = KeychainService(testingService: concSvc, backend: concShared, brokerBackend: concBroker)
		let concCoord = VaultPersistenceCoordinator(service: concKC)
		let concVault = "proj-conc-stage4"
		let concProtAcct = try CompanionEngine.recordAccount(kind: "protection", vaultId: concVault)
		// During Stage 1 write of protection, a competing writer creates a brand-new index + discovery shard for `second-project`.
		concShared.onWriteAccount = concProtAcct
		concShared.onWriteAction = {
			let helperKC = KeychainService(testingService: concSvc, backend: concShared.inner, brokerBackend: TestBrokerKeychainBackend())
			_ = helperKC.createEnvironments(
				vaultId: "second-project", projectName: "Second", projectPath: "",
				environments: ["default": ["S": "2"]], source: VaultHistorySource(.set)
			)
		}
		let concBinding = sampleHttpBinding(id: "http-conc", environment: "default", key: "API_KEY")
		let concCred = Data(("sk_" + "test_conc_shard_123456").utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
		let resConc = await concCoord.restoreProject(
			.create(VaultProject(id: concVault, name: "ConcStage4", path: "", environments: ["default": ["A": "1"]]), listed: true),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: concVault, generation: 1, public: [:], destinations: []),
				brokerBindings: ProjectBindingsRecord(vaultId: concVault, generation: 1, projectLabel: "ConcStage4", bindings: [concBinding]),
				brokerCredentials: [.init(vaultId: concVault, bindingId: "http-conc", credential: concCred)],
				backupRawEnvironments: ["default": ["A": "1"]]
			)
		)
		guard case .failure(.keychainLocked) = resConc else {
			Issue.record("Expected Stage 4 failure on concurrent shard test, got \(resConc)")
			return
		}
		// `second-project`'s discovery shard MUST survive with `second-project` intact and `concVault` removed.
		let remainingShards = try concShared.inner.accounts(service: concSvc).keys.filter {
			$0.hasPrefix(VaultKeychainRecordContract.projectDiscoveryPrefix)
		}
		#expect(!remainingShards.isEmpty)
		for shardAcct in remainingShards {
			let raw = try #require(concShared.inner.data(shardAcct))
			let obj = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
			let ids = try #require(obj["ids"] as? [String])
			#expect(ids.contains("second-project"))
			#expect(!ids.contains(concVault))
		}
		#expect(concShared.inner.data(concVault) == nil)
		#expect(concShared.inner.data(concProtAcct) == nil)
		#expect(concShared.inner.data(try CompanionEngine.markerAccount(vaultId: concVault)) == nil)

		// 1b. Competing insertion between pre-check read and atomic add: rollback MUST NOT delete the competing writer's payload.
		final class CompetingWriterOnAddBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			let targetAccount: String
			let competingPayload: Data
			private let lock = NSLock()
			var injected = false

			init(targetAccount: String, competingPayload: Data) {
				self.targetAccount = targetAccount
				self.competingPayload = competingPayload
			}

			func read(service: String, account: String) throws -> Data? { try inner.read(service: service, account: account) }
			func write(service: String, account: String, data: Data) throws { try inner.write(service: service, account: account, data: data) }
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.write(service: service, account: account, data: data, access: access) }
			func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				if account == targetAccount {
					let shouldInject = lock.withLock { () -> Bool in
						guard !injected else { return false }
						injected = true
						return true
					}
					if shouldInject {
						try inner.add(service: service, account: account, data: competingPayload, access: .requireApproval)
					}
				}
				try inner.add(service: service, account: account, data: data, access: access)
			}
			@discardableResult
			func delete(service: String, account: String) throws -> Bool { try inner.delete(service: service, account: account) }
			func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
			func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
		}

		let raceVault = "proj-competing-add"
		let competingPayload = Data("{\"environments\":{\"default\":{\"WINNER\":\"competing-writer\"}}}".utf8)
		let sharedRace = CompetingWriterOnAddBackend(targetAccount: raceVault, competingPayload: competingPayload)
		let brokerRace = TestBrokerKeychainBackend()
		let keychainRace = KeychainService(testingService: "dev.lpm.vault.competing-add", backend: sharedRace, brokerBackend: brokerRace)
		let coordinatorRace = VaultPersistenceCoordinator(service: keychainRace)
		let resRace = await coordinatorRace.restoreProject(
			.create(VaultProject(id: raceVault, name: "RaceAdd", path: "", environments: ["default": ["LOSER": "backup"]]), listed: true),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: raceVault, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["LOSER": "backup"]]
			)
		)
		guard case .failure(.duplicateItem) = resRace else {
			Issue.record("Expected duplicateItem from competing writer add, got \(resRace)")
			return
		}
		#expect(sharedRace.inner.data(raceVault) == competingPayload)
		#expect(try keychainRace.protectionRecordResult(vaultId: raceVault).get() == nil)
		let raceMarker = try CompanionEngine.markerAccount(vaultId: raceVault)
		#expect(sharedRace.inner.data(raceMarker) == nil)

		// 2. Pre-write auth failure on hidden-listing existing item: rollback MUST NOT delete existing payload.
		final class HiddenListingFailFirstReadBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			let targetAccount: String
			private let lock = NSLock()
			var failNextRead = false

			init(targetAccount: String) { self.targetAccount = targetAccount }

			func read(service: String, account: String) throws -> Data? {
				if account == targetAccount {
					let shouldFail = lock.withLock { () -> Bool in
						guard failNextRead else { return false }
						failNextRead = false
						return true
					}
					if shouldFail {
						throw KeychainStoreError.status(operation: "read", code: errSecAuthFailed)
					}
				}
				return try inner.read(service: service, account: account)
			}
			func write(service: String, account: String, data: Data) throws { try inner.write(service: service, account: account, data: data) }
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.write(service: service, account: account, data: data, access: access) }
			func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
			@discardableResult
			func delete(service: String, account: String) throws -> Bool { try inner.delete(service: service, account: account) }
			func accounts(service: String) throws -> [String: VaultCliAccess] {
				var all = try inner.accounts(service: service)
				all.removeValue(forKey: targetAccount)
				return all
			}
			func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
		}

		let authVault = "proj-prewrite-auth"
		let sharedAuth = HiddenListingFailFirstReadBackend(targetAccount: authVault)
		let brokerAuth = TestBrokerKeychainBackend()
		let keychainAuth = KeychainService(testingService: "dev.lpm.vault.prewrite-auth", backend: sharedAuth, brokerBackend: brokerAuth)
		let coordinatorAuth = VaultPersistenceCoordinator(service: keychainAuth)
		let existingAuthData = Data("{\"environments\":{\"default\":{\"KEEP\":\"precious-auth\"}}}".utf8)
		try sharedAuth.inner.write(service: "dev.lpm.vault.prewrite-auth", account: authVault, data: existingAuthData)
		sharedAuth.failNextRead = true

		let resAuth = await coordinatorAuth.restoreProject(
			.create(VaultProject(id: authVault, name: "AuthFail", path: "", environments: ["default": ["NEW": "v"]]), listed: true),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: authVault, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["NEW": "v"]]
			)
		)
		guard case .failure(.accessDenied) = resAuth else {
			Issue.record("Expected accessDenied from pre-write read failure, got \(resAuth)")
			return
		}
		#expect(sharedAuth.inner.data(authVault) == existingAuthData)
		#expect(try keychainAuth.protectionRecordResult(vaultId: authVault).get() == nil)
		let authMarker = try CompanionEngine.markerAccount(vaultId: authVault)
		#expect(sharedAuth.inner.data(authMarker) == nil)
	}

	@Test("all-disabled merge over active binding clears stale mirror so ordinary writes succeed")
	func allDisabledMergeOverExposedBindingClearsStaleMirrorAndAllowsWrites() async throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let keychain = KeychainService(testingService: "dev.lpm.vault.disable-merge", backend: shared, brokerBackend: broker)
		let coordinator = VaultPersistenceCoordinator(service: keychain)
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-dm-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		let vaultId = "proj-disable-merge"
		guard case .success = keychain.createEnvironments(
			vaultId: vaultId, projectName: "DisableMerge", projectPath: "",
			environments: ["default": ["DATABASE_URL": "postgres://app:pw@db.example.com:5432/app", "PLAIN": "1"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		_ = try keychain.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: home).get()
		_ = try keychain.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "DisableMerge",
			bindings: [samplePostgresBinding(id: "pg-x", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-x", secret: secret("pw"))],
			purgeTokens: [secret("pw")],
			home: home
		)).get()

		var disabledPg = samplePostgresBinding(id: "pg-x", environment: "default", key: "DATABASE_URL")
		disabledPg.state = .disabled
		let res = await coordinator.restoreProject(
			.merge(
				vaultId: vaultId,
				expected: ["default": ["PLAIN": "1"]],
				merged: ["default": ["PLAIN": "1", "ADDED": "2"]]
			),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 2, public: [:], destinations: []),
				brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 2, projectLabel: "DisableMerge", bindings: [disabledPg]),
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["ADDED": "2"]]
			)
		)
		guard case .written = res else {
			Issue.record("Expected all-disabled merge restore to succeed, got \(res)")
			return
		}
		// Stale shared brokered mirror must be gone, and subsequent ordinary writes must succeed.
		let mirrorAccount = try CompanionEngine.recordAccount(kind: "brokered", vaultId: vaultId)
		#expect(shared.data(mirrorAccount) == nil)
		let writeAfter = keychain.applyVaultTransaction(
			project: .update(vaultId: vaultId, environments: ["default": ["PLAIN": "1", "ADDED": "2", "NEXT": "3"]], source: VaultHistorySource(.editKey)),
			data: []
		)
		guard case .success = writeAfter else {
			Issue.record("Expected ordinary write after all-disabled merge to succeed, got \(writeAfter)")
			return
		}
	}

	@Test("wrong-vault local broker credentials fail closed during restore alias detection and preservation")
	func wrongVaultLocalCredentialsFailClosedDuringRestore() async throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let keychain = KeychainService(testingService: "dev.lpm.vault.bad-creds", backend: shared, brokerBackend: broker)
		let coordinator = VaultPersistenceCoordinator(service: keychain)
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-bc-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		let vaultId = "proj-bad-creds"
		guard case .success = keychain.createEnvironments(
			vaultId: vaultId, projectName: "BadCreds", projectPath: "",
			environments: ["default": ["DATABASE_URL": "postgres://app:pw@db.example.com:5432/app", "PLAIN": "1"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		_ = try keychain.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: home).get()
		_ = try keychain.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "BadCreds",
			bindings: [samplePostgresBinding(id: "pg-1", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-1", secret: secret("pw"))],
			purgeTokens: [secret("pw")],
			home: home
		)).get()

		// Overwrite local credentials with a record claiming a DIFFERENT vaultId.
		let credsAccount = try BrokeredEngine.credentialsAccount(vaultId: vaultId)
		let wrongVaultJSON = Data("""
		{"schemaVersion":1,"vaultId":"foreign-vault-id","generation":1,"credentials":{"pg-1":"\(Data("pw".utf8).base64EncodedString())"}}
		""".utf8)
		try broker.write(account: credsAccount, data: wrongVaultJSON, access: .requireApproval)

		let incomingBinding = sampleHttpBinding(id: "http-2", environment: "default", key: "STRIPE_SECRET_KEY")
		let incomingCred = Data(("sk_" + "test_incoming_1234567890").utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
		// 1. Alias-detection path (non-empty raw + incoming broker item): fails closed on wrong-vault local creds.
		let resWithRaw = await coordinator.restoreProject(
			.merge(
				vaultId: vaultId,
				expected: ["default": ["PLAIN": "1"]],
				merged: ["default": ["PLAIN": "1", "EXTRA": "safe"]]
			),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 2, public: [:], destinations: []),
				brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 2, projectLabel: "BadCreds", bindings: [incomingBinding]),
				brokerCredentials: [.init(vaultId: vaultId, bindingId: "http-2", credential: incomingCred)],
				backupRawEnvironments: ["default": ["EXTRA": "safe"]]
			)
		)
		guard case .failure(.brokered(let aliasErrCode, _)) = resWithRaw, aliasErrCode == "backup.restore_refused" else {
			Issue.record("Expected backup.restore_refused for wrong-vault local credentials (alias path), got \(resWithRaw)")
			return
		}
		// 2. Preservation path (empty incoming raw + incoming broker item preserving local pg-1): also fails closed.
		let resPreservationOnly = await coordinator.restoreProject(
			.merge(
				vaultId: vaultId,
				expected: ["default": ["PLAIN": "1"]],
				merged: ["default": ["PLAIN": "1"]]
			),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 2, public: [:], destinations: []),
				brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 2, projectLabel: "BadCreds", bindings: [incomingBinding]),
				brokerCredentials: [.init(vaultId: vaultId, bindingId: "http-2", credential: incomingCred)],
				backupRawEnvironments: [:]
			)
		)
		guard case .failure(.brokered(let preserveErrCode, _)) = resPreservationOnly, preserveErrCode == "brokered.invalid_credentials" else {
			Issue.record("Expected brokered.invalid_credentials for wrong-vault local credentials (preservation path), got \(resPreservationOnly)")
			return
		}
	}

	@Test("one-shot project index read error aborts protected merge restore before staging")
	func oneShotIndexReadErrorAbortsProtectedMergeBeforeStaging() async throws {
		final class FailIndexOnceSharedBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			private let lock = NSLock()
			var failNextIndexRead = false

			func read(service: String, account: String) throws -> Data? {
				if account == VaultKeychainRecordContract.projectIndexMarkerAccount {
					let shouldFail = lock.withLock { () -> Bool in
						guard failNextIndexRead else { return false }
						failNextIndexRead = false
						return true
					}
					if shouldFail {
						throw KeychainStoreError.status(operation: "read", code: errSecAuthFailed)
					}
				}
				return try inner.read(service: service, account: account)
			}
			func write(service: String, account: String, data: Data) throws {
				try inner.write(service: service, account: account, data: data)
			}
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				try inner.write(service: service, account: account, data: data, access: access)
			}
			func add(service: String, account: String, data: Data) throws {
				try inner.add(service: service, account: account, data: data)
			}
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				try inner.add(service: service, account: account, data: data, access: access)
			}
			@discardableResult
			func delete(service: String, account: String) throws -> Bool {
				try inner.delete(service: service, account: account)
			}
			func accounts(service: String) throws -> [String: VaultCliAccess] {
				try inner.accounts(service: service)
			}
			func cliAccess(service: String, account: String) throws -> VaultCliAccess {
				try inner.cliAccess(service: service, account: account)
			}
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess {
				try inner.setCliAccess(service: service, account: account, access: access)
			}
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome {
				inner.probe(service: service, account: account, openAccounts: openAccounts)
			}
		}

		let shared = FailIndexOnceSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let keychain = KeychainService(testingService: "dev.lpm.vault.idx-fail", backend: shared, brokerBackend: broker)
		let coordinator = VaultPersistenceCoordinator(service: keychain)
		let vaultId = "proj-idx-fail"
		guard case .success = keychain.createEnvironments(
			vaultId: vaultId, projectName: "IdxFail", projectPath: "",
			environments: ["default": ["EXISTING": "keep"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }

		shared.failNextIndexRead = true
		let res = await coordinator.restoreProject(
			.merge(
				vaultId: vaultId,
				expected: ["default": ["EXISTING": "keep"]],
				merged: ["default": ["EXISTING": "keep"], "staging": ["S": "1"]]
			),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["staging": ["S": "1"]]
			)
		)
		guard case .failure = res else {
			Issue.record("Expected one-shot index read failure to abort restore before staging, got \(res)")
			return
		}
		#expect(try keychain.protectionRecordResult(vaultId: vaultId).get() == nil)
	}

	@Test("short token followed by Unicode combining mark U+0301 matches Rust word-boundary semantics during history purge")
	func shortTokenFollowedByCombiningMarkMatchesWordBoundaryLikeRust() throws {
		let shared = RecordingSharedBackend()
		let broker = TestBrokerKeychainBackend()
		let keychain = KeychainService(testingService: "dev.lpm.vault.u0301", backend: shared, brokerBackend: broker)
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-u0301-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		let vaultId = "proj-u0301"
		guard case .success = keychain.createEnvironments(
			vaultId: vaultId, projectName: "CombiningMark", projectPath: "",
			environments: ["default": ["DATABASE_URL": "postgres://u:sec99@db.example.com/app", "NOTE": "sec99\u{0301}", "PUA_NOTE": "sec99\u{F882}"]],
			source: VaultHistorySource(.set)
		) else { Issue.record("create failed"); return }
		// Edit NOTE and PUA_NOTE so both "sec99\u{0301}" and "sec99\u{F882}" are recorded in history and cleared from active raw values.
		guard case .success = keychain.applyVaultTransaction(
			project: .update(vaultId: vaultId, environments: ["default": ["DATABASE_URL": "postgres://u:sec99@db.example.com/app", "NOTE": "clean", "PUA_NOTE": "clean"]], source: VaultHistorySource(.editKey)),
			data: []
		) else { Issue.record("update failed"); return }
		_ = try keychain.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: home).get()

		let result = try keychain.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "CombiningMark",
			bindings: [samplePostgresBinding(id: "pg-u0301", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-u0301", secret: secret("sec99"))],
			purgeTokens: [secret("sec99")],
			home: home
		)).get()
		#expect(result.bindings.bindings.first?.state == .active)
		// History entries holding "sec99\u{0301}" and "sec99\u{F882}" must BOTH have been purged cleanly!
		if let timeline = try keychain.historyTimelineResult(vaultId: vaultId, filter: nil).get() {
			let ids: [String] = timeline.rows.compactMap { row in
				if case .entry(let e) = row { return e.id }
				return nil
			}
			if !ids.isEmpty {
				let revealed = try keychain.historyRevealResult(vaultId: vaultId, ids: ids).get()
				let strings = revealed.blobs.items.map { $0.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } }
				#expect(!strings.contains("sec99\u{0301}"))
				#expect(!strings.contains("sec99\u{F882}"))
			}
		}
	}

	@Test("post-write index-marker read-back failure during Stage 3 recovers and never deletes pre-existing project index on Stage 4 rollback")
	func postWriteIndexMarkerReadBackFailureNeverDeletesPreExistingIndexDuringRollback() async throws {
		final class FailIndexMarkerReadOnWriteBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			private let lock = NSLock()
			var armOnDiscoveryWrite = false
			var failNextIndexMarkerRead = false
			var indexMarkerReadFaultFired = false

			func read(service: String, account: String) throws -> Data? {
				let shouldFail = lock.withLock { () -> Bool in
					guard failNextIndexMarkerRead, account == VaultKeychainRecordContract.projectIndexMarkerAccount else { return false }
					failNextIndexMarkerRead = false
					indexMarkerReadFaultFired = true
					return true
				}
				if shouldFail {
					throw KeychainStoreError.status(operation: "read", code: errSecInteractionNotAllowed)
				}
				return try inner.read(service: service, account: account)
			}
			func write(service: String, account: String, data: Data) throws {
				lock.withLock {
					// Arm immediately when Stage 3 roll-forward writes the newly allocated discovery shard;
					// because projectIndexMarkerAccount is excluded from restore creation tracking, the very
					// next read of projectIndexMarkerAccount is writeVerifiedUnlocked's post-write verification.
					if armOnDiscoveryWrite, account.hasPrefix(VaultKeychainRecordContract.projectDiscoveryPrefix) {
						armOnDiscoveryWrite = false
						failNextIndexMarkerRead = true
					}
				}
				try inner.write(service: service, account: account, data: data)
			}
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				try inner.write(service: service, account: account, data: data, access: access)
			}
			func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
			@discardableResult
			func delete(service: String, account: String) throws -> Bool { try inner.delete(service: service, account: account) }
			func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
			func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
		}

		final class FailSecondBindingsWriteBroker: BrokerKeychainItemBackend, @unchecked Sendable {
			let inner = TestBrokerKeychainBackend()
			private let lock = NSLock()
			var bindingsWrites = 0
			func read(account: String) throws -> Data? { try inner.read(account: account) }
			func write(account: String, data: Data, access: VaultCliAccess) throws {
				if account.hasPrefix("bindings:") {
					let count = lock.withLock { () -> Int in
						bindingsWrites += 1
						return bindingsWrites
					}
					if count == 2 {
						throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
					}
				}
				try inner.write(account: account, data: data, access: access)
			}
			@discardableResult
			func delete(account: String) throws -> Bool { try inner.delete(account: account) }
			func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] { try inner.listing() }
			func cliAccess(account: String) throws -> VaultCliAccess { try inner.cliAccess(account: account) }
			func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(account: account, access: access) }
		}

		let svc = "dev.lpm.vault.index-read-fail-128"
		let shared = FailIndexMarkerReadOnWriteBackend()
		let broker = FailSecondBindingsWriteBroker()
		let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
		let coord = VaultPersistenceCoordinator(service: kc)

		// Fill a full 128-project discovery shard so Stage 3 must allocate a new shard and update the index marker.
		var expectedSeededIds = Set<String>()
		for i in 0..<128 {
			let seededId = String(format: "existing-%03d", i)
			expectedSeededIds.insert(seededId)
			guard case .success = kc.createEnvironments(
				vaultId: seededId,
				projectName: "Existing \(i)",
				projectPath: "",
				environments: ["default": ["K": "\(i)"]],
				source: VaultHistorySource(.set)
			) else {
				Issue.record("Failed seeding existing project \(i)")
				return
			}
		}
		shared.armOnDiscoveryWrite = true

		let newVault = "proj-129-restored"
		let cred = Data(("sk_" + "test_index_marker_read_123456").utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
		let res = await coord.restoreProject(
			.create(VaultProject(id: newVault, name: "Restored129", path: "", environments: ["default": ["A": "1"]]), listed: true),
			protectedRestore: VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: newVault, generation: 1, public: [:], destinations: []),
				brokerBindings: ProjectBindingsRecord(vaultId: newVault, generation: 1, projectLabel: "Restored129", bindings: [sampleHttpBinding(id: "h-129", environment: "default", key: "API_KEY")]),
				brokerCredentials: [.init(vaultId: newVault, bindingId: "h-129", credential: cred)],
				backupRawEnvironments: ["default": ["A": "1"]]
			)
		)
		guard case .failure(.keychainLocked) = res else {
			Issue.record("Expected Stage 4 failure after Stage 3 index-marker read fault recovery, got \(res)")
			return
		}
		#expect(broker.bindingsWrites == 2)
		#expect(shared.indexMarkerReadFaultFired)
		// Pre-existing index marker and all 128 seeded projects MUST remain intact and listable.
		#expect(shared.inner.data(VaultKeychainRecordContract.projectIndexMarkerAccount) != nil)
		let listed = try kc.listProjectMetadataResult().get()
		#expect(Set(listed.map(\.id)) == expectedSeededIds)
	}

	@Test("listed create rollback atomically reconciles index marker and discovery shards under concurrent writers")
	func listedCreateRollbackReconcilesIndexMarkerAndShardsUnderConcurrentWriters() async throws {
		final class FailSecondBindingsBroker: BrokerKeychainItemBackend, @unchecked Sendable {
			let inner = TestBrokerKeychainBackend()
			private let lock = NSLock()
			var bindingsWrites = 0
			var onSecondBindingsWriteBeforeThrow: (@Sendable () -> Void)?

			func read(account: String) throws -> Data? { try inner.read(account: account) }
			func write(account: String, data: Data, access: VaultCliAccess) throws {
				if account.hasPrefix("bindings:") {
					let (count, hook) = lock.withLock { () -> (Int, (@Sendable () -> Void)?) in
						bindingsWrites += 1
						return (bindingsWrites, bindingsWrites == 2 ? onSecondBindingsWriteBeforeThrow : nil)
					}
					if count == 2 {
						hook?()
						throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
					}
				}
				try inner.write(account: account, data: data, access: access)
			}
			@discardableResult
			func delete(account: String) throws -> Bool { try inner.delete(account: account) }
			func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] { try inner.listing() }
			func cliAccess(account: String) throws -> VaultCliAccess { try inner.cliAccess(account: account) }
			func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(account: account, access: access) }
		}

		final class HookedSharedBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			private let lock = NSLock()
			var onWriteAccount: String?
			var onWriteAction: (@Sendable () -> Void)?

			func read(service: String, account: String) throws -> Data? { try inner.read(service: service, account: account) }
			func write(service: String, account: String, data: Data) throws { try inner.write(service: service, account: account, data: data) }
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				let hook = lock.withLock { () -> (@Sendable () -> Void)? in
					guard onWriteAccount == account else { return nil }
					onWriteAccount = nil
					let action = onWriteAction
					onWriteAction = nil
					return action
				}
				hook?()
				try inner.write(service: service, account: account, data: data, access: access)
			}
			func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
			@discardableResult
			func delete(service: String, account: String) throws -> Bool { try inner.delete(service: service, account: account) }
			func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
			func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
		}

		let cred = Data(("sk_" + "test_concurrent_index_123456").utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }

		// Case A: Concurrent project created AFTER Stage 3 (right before Stage 4 fails).
		do {
			let svc = "dev.lpm.vault.conc-after-stage3"
			let shared = HookedSharedBackend()
			let broker = FailSecondBindingsBroker()
			let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
			let coord = VaultPersistenceCoordinator(service: kc)
			let vaultId = "proj-after-s3"
			broker.onSecondBindingsWriteBeforeThrow = {
				let helper = KeychainService(testingService: svc, backend: shared.inner, brokerBackend: TestBrokerKeychainBackend())
				_ = helper.createEnvironments(
					vaultId: "concurrent-after-s3", projectName: "ConcurrentAfterS3", projectPath: "",
					environments: ["default": ["C": "1"]], source: VaultHistorySource(.set)
				)
			}
			let res = await coord.restoreProject(
				.create(VaultProject(id: vaultId, name: "RestoredA", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: VaultProtectedRestorePayload(
					protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
					brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 1, projectLabel: "RestoredA", bindings: [sampleHttpBinding(id: "h-a", environment: "default", key: "API_KEY")]),
					brokerCredentials: [.init(vaultId: vaultId, bindingId: "h-a", credential: cred)],
					backupRawEnvironments: ["default": ["A": "1"]]
				)
			)
			guard case .failure(.keychainLocked) = res else { Issue.record("Expected Stage 4 failure, got \(res)"); return }
			let listed = try kc.listProjectMetadataResult().get()
			#expect(listed.map(\.id) == ["concurrent-after-s3"])
		}

		// Case B: Concurrent writer fills a 127-project shard to 128 during Stage 1.
		do {
			let svc = "dev.lpm.vault.conc-fill-127"
			let shared = HookedSharedBackend()
			let broker = FailSecondBindingsBroker()
			let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
			let coord = VaultPersistenceCoordinator(service: kc)
			for i in 0..<127 {
				guard case .success = kc.createEnvironments(
					vaultId: String(format: "seed-%03d", i), projectName: "Seed \(i)", projectPath: "",
					environments: ["default": ["K": "\(i)"]], source: VaultHistorySource(.set)
				) else { Issue.record("seed \(i) failed"); return }
			}
			let vaultId = "proj-fill-127"
			shared.onWriteAccount = try CompanionEngine.recordAccount(kind: "protection", vaultId: vaultId)
			shared.onWriteAction = {
				let helper = KeychainService(testingService: svc, backend: shared.inner, brokerBackend: TestBrokerKeychainBackend())
				_ = helper.createEnvironments(
					vaultId: "seed-127", projectName: "Seed 127", projectPath: "",
					environments: ["default": ["K": "127"]], source: VaultHistorySource(.set)
				)
			}
			let res = await coord.restoreProject(
				.create(VaultProject(id: vaultId, name: "RestoredB", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: VaultProtectedRestorePayload(
					protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
					brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 1, projectLabel: "RestoredB", bindings: [sampleHttpBinding(id: "h-b", environment: "default", key: "API_KEY")]),
					brokerCredentials: [.init(vaultId: vaultId, bindingId: "h-b", credential: cred)],
					backupRawEnvironments: ["default": ["A": "1"]]
				)
			)
			guard case .failure(.keychainLocked) = res else { Issue.record("Expected Stage 4 failure, got \(res)"); return }
			#expect(try kc.listProjectMetadataResult().get().count == 128)
			guard case .success = kc.createEnvironments(
				vaultId: "post-rollback-new", projectName: "PostRollback", projectPath: "",
				environments: ["default": ["P": "1"]], source: VaultHistorySource(.set)
			) else {
				Issue.record("Subsequent project creation failed after rollback of 127->128 shard fill")
				return
			}
			#expect(try kc.listProjectMetadataResult().get().count == 129)
		}

		// Case C: Concurrent writer creates a brand-new full 128-project index during Stage 1.
		do {
			let svc = "dev.lpm.vault.conc-new-128"
			let shared = HookedSharedBackend()
			let broker = FailSecondBindingsBroker()
			let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
			let coord = VaultPersistenceCoordinator(service: kc)
			let vaultId = "proj-new-128"
			shared.onWriteAccount = try CompanionEngine.recordAccount(kind: "protection", vaultId: vaultId)
			shared.onWriteAction = {
				let helper = KeychainService(testingService: svc, backend: shared.inner, brokerBackend: TestBrokerKeychainBackend())
				for i in 0..<128 {
					_ = helper.createEnvironments(
						vaultId: String(format: "race-%03d", i), projectName: "Race \(i)", projectPath: "",
						environments: ["default": ["R": "\(i)"]], source: VaultHistorySource(.set)
					)
				}
			}
			let res = await coord.restoreProject(
				.create(VaultProject(id: vaultId, name: "RestoredC", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: VaultProtectedRestorePayload(
					protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
					brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 1, projectLabel: "RestoredC", bindings: [sampleHttpBinding(id: "h-c", environment: "default", key: "API_KEY")]),
					brokerCredentials: [.init(vaultId: vaultId, bindingId: "h-c", credential: cred)],
					backupRawEnvironments: ["default": ["A": "1"]]
				)
			)
			guard case .failure(.keychainLocked) = res else { Issue.record("Expected Stage 4 failure, got \(res)"); return }
			#expect(try kc.listProjectMetadataResult().get().count == 128)
			guard case .success = kc.createEnvironments(
				vaultId: "post-race-new", projectName: "PostRace", projectPath: "",
				environments: ["default": ["P": "1"]], source: VaultHistorySource(.set)
			) else {
				Issue.record("Subsequent project creation failed after rollback of concurrent 128-project index")
				return
			}
			#expect(try kc.listProjectMetadataResult().get().count == 129)
		}
	}

	@Test("failed discovery shard read or write during rollback keeps metadata and discovery consistent and reports indeterminate outcome")
	func failedDiscoveryShardDuringRollbackKeepsIndexConsistentAndReportsIndeterminate() async throws {
		final class FailRollbackShardBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			private let lock = NSLock()
			var failDiscoveryReads = false
			var failJournalWrites = false
			var failDiscoveryWrites = false
			var discoveryReadFaults = 0
			var journalWriteFaults = 0
			var discoveryWriteFaults = 0

			func read(service: String, account: String) throws -> Data? {
				let shouldFail = lock.withLock { () -> Bool in
					guard failDiscoveryReads, account.hasPrefix(VaultKeychainRecordContract.projectDiscoveryPrefix) else { return false }
					discoveryReadFaults += 1
					return true
				}
				if shouldFail {
					throw KeychainStoreError.status(operation: "read", code: errSecInteractionNotAllowed)
				}
				return try inner.read(service: service, account: account)
			}
			func write(service: String, account: String, data: Data) throws {
				let shouldFail = lock.withLock { () -> Bool in
					if failJournalWrites, account == "__vault_transaction_v3__" {
						journalWriteFaults += 1
						return true
					}
					if failDiscoveryWrites, account.hasPrefix(VaultKeychainRecordContract.projectDiscoveryPrefix) {
						discoveryWriteFaults += 1
						return true
					}
					return false
				}
				if shouldFail {
					throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
				}
				try inner.write(service: service, account: account, data: data)
			}
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				try inner.write(service: service, account: account, data: data, access: access)
			}
			func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
			@discardableResult
			func delete(service: String, account: String) throws -> Bool { try inner.delete(service: service, account: account) }
			func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
			func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
		}

		final class TriggerOnStage4Broker: BrokerKeychainItemBackend, @unchecked Sendable {
			let inner = TestBrokerKeychainBackend()
			private let lock = NSLock()
			var bindingsWrites = 0
			var onStage4Failure: (@Sendable () -> Void)?

			func read(account: String) throws -> Data? { try inner.read(account: account) }
			func write(account: String, data: Data, access: VaultCliAccess) throws {
				if account.hasPrefix("bindings:") {
					let (count, hook) = lock.withLock { () -> (Int, (@Sendable () -> Void)?) in
						bindingsWrites += 1
						return (bindingsWrites, bindingsWrites == 2 ? onStage4Failure : nil)
					}
					if count == 2 {
						hook?()
						throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
					}
				}
				try inner.write(account: account, data: data, access: access)
			}
			@discardableResult
			func delete(account: String) throws -> Bool { try inner.delete(account: account) }
			func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] { try inner.listing() }
			func cliAccess(account: String) throws -> VaultCliAccess { try inner.cliAccess(account: account) }
			func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(account: account, access: access) }
		}

		let cred = Data(("sk_" + "test_shard_rollback_fail_123456").utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }

		for mode in ["read-fail", "journal-write-fail", "shard-target-write-fail"] {
			let svc = "dev.lpm.vault.rollback-shard-\(mode)"
			let shared = FailRollbackShardBackend()
			let broker = TriggerOnStage4Broker()
			let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
			let coord = VaultPersistenceCoordinator(service: kc)

			guard case .success = kc.createEnvironments(
				vaultId: "seed-shared", projectName: "SeedShared", projectPath: "",
				environments: ["default": ["S": "1"]], source: VaultHistorySource(.set)
			) else { Issue.record("seed failed"); return }

			broker.onStage4Failure = {
				switch mode {
				case "read-fail":
					shared.failDiscoveryReads = true
				case "journal-write-fail":
					shared.failJournalWrites = true
				default:
					shared.failDiscoveryWrites = true
				}
			}
			let vaultId = "proj-shard-fail-\(mode)"
			let payload = VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
				brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 1, projectLabel: "ShardFail", bindings: [sampleHttpBinding(id: "h-sf", environment: "default", key: "API_KEY")]),
				brokerCredentials: [.init(vaultId: vaultId, bindingId: "h-sf", credential: cred)],
				backupRawEnvironments: ["default": ["A": "1"]]
			)
			let res = await coord.restoreProject(
				.create(VaultProject(id: vaultId, name: "ShardFail", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: payload
			)
			guard case .failure(.transactionOutcomeIndeterminate) = res else {
				Issue.record("Expected transactionOutcomeIndeterminate when rollback shard \(mode) fails, got \(res)")
				return
			}
			// Verify the intended fault location actually fired.
			switch mode {
			case "read-fail": #expect(shared.discoveryReadFaults > 0)
			case "journal-write-fail": #expect(shared.journalWriteFaults > 0)
			default: #expect(shared.discoveryWriteFaults > 0)
			}

			// Clear injected fault.
			shared.failDiscoveryReads = false
			shared.failJournalWrites = false
			shared.failDiscoveryWrites = false

			if mode == "shard-target-write-fail" {
				// The rollback journal committed before the target shard write failed; unlock maintenance
				// recovers the committed journal, sweeps orphan companions/broker records, and retry succeeds.
				let maint = try kc.maintainCompanionStorage().get()
				#expect(maint.orphanDeletions > 0)
				let listedAfterRecovery = try kc.listProjectMetadataResult().get()
				#expect(listedAfterRecovery.map(\.id) == ["seed-shared"])
				let retryCreate = await coord.restoreProject(
					.create(VaultProject(id: vaultId, name: "ShardFail", path: "", environments: ["default": ["A": "1"]]), listed: true),
					protectedRestore: payload
				)
				guard case .written = retryCreate else {
					Issue.record("Expected create retry to succeed after shard-target recovery, got \(retryCreate)")
					return
				}
			} else {
				// Values rollback failed before commit: metadata, discovery, protection, AND broker
				// bindings/credentials MUST all remain intact so merge retry succeeds once fault clears.
				let listed = try kc.listProjectMetadataResult().get()
				#expect(Set(listed.map(\.id)) == ["seed-shared", vaultId])
				#expect(try kc.protectionRecordResult(vaultId: vaultId).get() != nil)
				#expect(try broker.read(account: try BrokeredEngine.bindingsAccount(vaultId: vaultId)) != nil)
				#expect(try broker.read(account: try BrokeredEngine.credentialsAccount(vaultId: vaultId)) != nil)
				let retryMerge = await coord.restoreProject(
					.merge(
						vaultId: vaultId,
						expected: ["default": ["A": "1"]],
						merged: ["default": ["A": "1"]]
					),
					protectedRestore: payload
				)
				guard case .written = retryMerge else {
					Issue.record("Expected merge retry to succeed after \(mode) fault cleared, got \(retryMerge)")
					return
				}
			}
		}

		// Missing live metadata while discovery membership still exists MUST refuse payload-only rollback.
		do {
			let svc = "dev.lpm.vault.missing-meta-rollback"
			let shared = FailRollbackShardBackend()
			let broker = TriggerOnStage4Broker()
			let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
			let coord = VaultPersistenceCoordinator(service: kc)
			let vaultId = "proj-missing-meta"
			broker.onStage4Failure = {
				if let accounts = try? shared.inner.accounts(service: svc) {
					for acct in accounts.keys where acct.hasPrefix(VaultKeychainRecordContract.projectMetadataPrefix) {
						_ = try? shared.inner.delete(service: svc, account: acct)
					}
				}
			}
			let res = await coord.restoreProject(
				.create(VaultProject(id: vaultId, name: "MissingMeta", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: VaultProtectedRestorePayload(
					protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
					brokerBindings: ProjectBindingsRecord(vaultId: vaultId, generation: 1, projectLabel: "MissingMeta", bindings: [sampleHttpBinding(id: "h-mm", environment: "default", key: "API_KEY")]),
					brokerCredentials: [.init(vaultId: vaultId, bindingId: "h-mm", credential: cred)],
					backupRawEnvironments: ["default": ["A": "1"]]
				)
			)
			guard case .failure(.transactionOutcomeIndeterminate) = res else {
				Issue.record("Expected transactionOutcomeIndeterminate when metadata is missing with live discovery membership, got \(res)")
				return
			}
			// Payload and protection MUST remain intact rather than leaving dangling discovery without payload.
			#expect(shared.inner.data(vaultId) != nil)
			#expect(try kc.protectionRecordResult(vaultId: vaultId).get() != nil)
		}
	}

	@Test("journaled cleanup retries transient journal failures and preserves retryability when permanently blocked")
	func journaledCleanupRetriesTransientFailureAndPreservesRetryabilityWhenBlocked() async throws {
		final class JournalFaultSharedBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			private let lock = NSLock()
			var failNextJournalWrites = 0
			var failPayloadAddOnce = false

			func read(service: String, account: String) throws -> Data? { try inner.read(service: service, account: account) }
			func write(service: String, account: String, data: Data) throws {
				let shouldFail = lock.withLock { () -> Bool in
					guard account == "__vault_transaction_v3__", failNextJournalWrites > 0 else { return false }
					failNextJournalWrites -= 1
					return true
				}
				if shouldFail {
					throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
				}
				try inner.write(service: service, account: account, data: data)
			}
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				try inner.write(service: service, account: account, data: data, access: access)
			}
			func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				let shouldFail = lock.withLock { () -> Bool in
					guard failPayloadAddOnce, !account.hasPrefix("__") else { return false }
					failPayloadAddOnce = false
					return true
				}
				if shouldFail {
					throw KeychainStoreError.status(operation: "add", code: errSecInteractionNotAllowed)
				}
				try inner.add(service: service, account: account, data: data, access: access)
			}
			@discardableResult
			func delete(service: String, account: String) throws -> Bool { try inner.delete(service: service, account: account) }
			func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
			func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
		}

		// Case 1: Single transient cleanup journal write failure retries cleanly and leaves zero stale records.
		do {
			let svc = "dev.lpm.vault.cleanup-journal-retry-1"
			let vaultId = "proj-cleanup-retry"
			let protPayload = VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["A": "1"]]
			)
			final class ArmOnAddFailureBackend: KeychainStoreBackend, @unchecked Sendable {
				let base = JournalFaultSharedBackend()
				let cleanupFailures: Int
				init(cleanupFailures: Int) { self.cleanupFailures = cleanupFailures }
				func read(service: String, account: String) throws -> Data? { try base.read(service: service, account: account) }
				func write(service: String, account: String, data: Data) throws { try base.write(service: service, account: account, data: data) }
				func write(service: String, account: String, data: Data, access: VaultCliAccess) throws { try base.write(service: service, account: account, data: data, access: access) }
				func add(service: String, account: String, data: Data) throws { try base.add(service: service, account: account, data: data) }
				func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
					do {
						try base.add(service: service, account: account, data: data, access: access)
					} catch {
						base.failNextJournalWrites = cleanupFailures
						throw error
					}
				}
				@discardableResult
				func delete(service: String, account: String) throws -> Bool { try base.delete(service: service, account: account) }
				func accounts(service: String) throws -> [String: VaultCliAccess] { try base.accounts(service: service) }
				func cliAccess(service: String, account: String) throws -> VaultCliAccess { try base.cliAccess(service: service, account: account) }
				func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try base.setCliAccess(service: service, account: account, access: access) }
				func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { base.probe(service: service, account: account, openAccounts: openAccounts) }
			}

			let transientShared = ArmOnAddFailureBackend(cleanupFailures: 1)
			transientShared.base.failPayloadAddOnce = true
			let transientBroker = TestBrokerKeychainBackend()
			let transientKC = KeychainService(testingService: svc, backend: transientShared, brokerBackend: transientBroker)
			let transientCoord = VaultPersistenceCoordinator(service: transientKC)
			let res1 = await transientCoord.restoreProject(
				.create(VaultProject(id: vaultId, name: "CleanupRetry", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: protPayload
			)
			guard case .failure(.keychainLocked) = res1 else {
				Issue.record("Expected Stage 3 keychainLocked after clean retry of transient cleanup journal failure, got \(res1)")
				return
			}
			// Zero leftover protection or marker records, and retrying restore succeeds immediately!
			#expect(transientShared.base.inner.data(try CompanionEngine.recordAccount(kind: "protection", vaultId: vaultId)) == nil)
			#expect(transientShared.base.inner.data(try CompanionEngine.markerAccount(vaultId: vaultId)) == nil)
			let retry1 = await transientCoord.restoreProject(
				.create(VaultProject(id: vaultId, name: "CleanupRetry", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: protPayload
			)
			guard case .written = retry1 else {
				Issue.record("Expected retry after transient cleanup failure to succeed, got \(retry1)")
				return
			}

			// Case 2: Repeated cleanup journal write failures (2+) fall back to ordered verified
			// deletes of newly created records so retrying the restore still succeeds!
			let permSvc = "dev.lpm.vault.cleanup-journal-perm"
			let permShared = ArmOnAddFailureBackend(cleanupFailures: 2)
			permShared.base.failPayloadAddOnce = true
			let permBroker = TestBrokerKeychainBackend()
			let permKC = KeychainService(testingService: permSvc, backend: permShared, brokerBackend: permBroker)
			let permCoord = VaultPersistenceCoordinator(service: permKC)
			let permVault = "proj-cleanup-perm"
			let permPayload = VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: permVault, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["A": "1"]]
			)
			let res2 = await permCoord.restoreProject(
				.create(VaultProject(id: permVault, name: "CleanupPerm", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: permPayload
			)
			guard case .failure(.keychainLocked) = res2 else {
				Issue.record("Expected Stage 3 keychainLocked after fallback cleanup succeeds, got \(res2)")
				return
			}
			#expect(permShared.base.inner.data(try CompanionEngine.recordAccount(kind: "protection", vaultId: permVault)) == nil)
			#expect(permShared.base.inner.data(try CompanionEngine.markerAccount(vaultId: permVault)) == nil)
			let retry2 = await permCoord.restoreProject(
				.create(VaultProject(id: permVault, name: "CleanupPerm", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: permPayload
			)
			guard case .written = retry2 else {
				Issue.record("Expected retry after fallback cleanup to succeed, got \(retry2)")
				return
			}

			// Case 3: When BOTH journaled cleanup and direct deletes are blocked, rollback MUST
			// report transactionOutcomeIndeterminate and keep broker protection aligned with shared protection.
			final class FailAllCleanupBackend: KeychainStoreBackend, @unchecked Sendable {
				let base = JournalFaultSharedBackend()
				private let lock = NSLock()
				var blockAllDeletes = false
				func read(service: String, account: String) throws -> Data? { try base.read(service: service, account: account) }
				func write(service: String, account: String, data: Data) throws { try base.write(service: service, account: account, data: data) }
				func write(service: String, account: String, data: Data, access: VaultCliAccess) throws { try base.write(service: service, account: account, data: data, access: access) }
				func add(service: String, account: String, data: Data) throws { try base.add(service: service, account: account, data: data) }
				func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
					do {
						try base.add(service: service, account: account, data: data, access: access)
					} catch {
						lock.withLock {
							base.failNextJournalWrites = 10
							blockAllDeletes = true
						}
						throw error
					}
				}
				@discardableResult
				func delete(service: String, account: String) throws -> Bool {
					if lock.withLock({ blockAllDeletes }) {
						throw KeychainStoreError.status(operation: "delete", code: errSecInteractionNotAllowed)
					}
					return try base.delete(service: service, account: account)
				}
				func accounts(service: String) throws -> [String: VaultCliAccess] { try base.accounts(service: service) }
				func cliAccess(service: String, account: String) throws -> VaultCliAccess { try base.cliAccess(service: service, account: account) }
				func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try base.setCliAccess(service: service, account: account, access: access) }
				func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { base.probe(service: service, account: account, openAccounts: openAccounts) }
			}
			let blockedSvc = "dev.lpm.vault.cleanup-totally-blocked"
			let blockedShared = FailAllCleanupBackend()
			blockedShared.base.failPayloadAddOnce = true
			let blockedBroker = TestBrokerKeychainBackend()
			let blockedKC = KeychainService(testingService: blockedSvc, backend: blockedShared, brokerBackend: blockedBroker)
			let blockedCoord = VaultPersistenceCoordinator(service: blockedKC)
			let blockedVault = "proj-cleanup-blocked"
			let res3 = await blockedCoord.restoreProject(
				.create(VaultProject(id: blockedVault, name: "CleanupBlocked", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: VaultProtectedRestorePayload(
					protection: ProtectionRecord(vaultId: blockedVault, generation: 1, public: [:], destinations: []),
					brokerBindings: nil,
					brokerCredentials: [],
					backupRawEnvironments: ["default": ["A": "1"]]
				)
			)
			guard case .failure(.transactionOutcomeIndeterminate) = res3 else {
				Issue.record("Expected transactionOutcomeIndeterminate when all cleanup paths fail, got \(res3)")
				return
			}
			// Broker protection must NOT have been deleted while shared protection remained behind.
			#expect(try blockedBroker.read(account: try BrokeredEngine.protectionAccount(vaultId: blockedVault)) != nil)

			// Case 4: Selective companion-delete fault (block journal writes + block ONLY deleting
			// protectionAccount): direct fallback MUST stop before deleting markerAccount, and recovery
			// via maintainCompanionStorage clears orphans so retry succeeds.
			final class SelectiveDeleteBlockBackend: KeychainStoreBackend, @unchecked Sendable {
				let base = JournalFaultSharedBackend()
				private let lock = NSLock()
				var blockedDeleteAccount: String?
				var blockOnAddFailure = false
				func read(service: String, account: String) throws -> Data? { try base.read(service: service, account: account) }
				func write(service: String, account: String, data: Data) throws { try base.write(service: service, account: account, data: data) }
				func write(service: String, account: String, data: Data, access: VaultCliAccess) throws { try base.write(service: service, account: account, data: data, access: access) }
				func add(service: String, account: String, data: Data) throws { try base.add(service: service, account: account, data: data) }
				func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
					do {
						try base.add(service: service, account: account, data: data, access: access)
					} catch {
						lock.withLock {
							if blockOnAddFailure {
								base.failNextJournalWrites = 10
							}
						}
						throw error
					}
				}
				@discardableResult
				func delete(service: String, account: String) throws -> Bool {
					if lock.withLock({ blockedDeleteAccount == account }) {
						throw KeychainStoreError.status(operation: "delete", code: errSecInteractionNotAllowed)
					}
					return try base.delete(service: service, account: account)
				}
				func accounts(service: String) throws -> [String: VaultCliAccess] { try base.accounts(service: service) }
				func cliAccess(service: String, account: String) throws -> VaultCliAccess { try base.cliAccess(service: service, account: account) }
				func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try base.setCliAccess(service: service, account: account, access: access) }
				func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { base.probe(service: service, account: account, openAccounts: openAccounts) }
			}

			let selSvc = "dev.lpm.vault.cleanup-selective-delete"
			let selVault = "proj-cleanup-selective"
			let selProtAcct = try CompanionEngine.recordAccount(kind: "protection", vaultId: selVault)
			let selMarkerAcct = try CompanionEngine.markerAccount(vaultId: selVault)
			let selShared = SelectiveDeleteBlockBackend()
			selShared.base.failPayloadAddOnce = true
			selShared.blockOnAddFailure = true
			selShared.blockedDeleteAccount = selProtAcct
			let selBroker = TestBrokerKeychainBackend()
			let selKC = KeychainService(testingService: selSvc, backend: selShared, brokerBackend: selBroker)
			let selCoord = VaultPersistenceCoordinator(service: selKC)
			let selPayload = VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: selVault, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["A": "1"]]
			)
			let res4 = await selCoord.restoreProject(
				.create(VaultProject(id: selVault, name: "SelectiveBlock", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: selPayload
			)
			guard case .failure(.transactionOutcomeIndeterminate) = res4 else {
				Issue.record("Expected transactionOutcomeIndeterminate when protectionAccount delete fails, got \(res4)")
				return
			}
			// Feature marker and broker protection MUST BOTH stay intact (never orphaned).
			#expect(selShared.base.inner.data(selProtAcct) != nil)
			#expect(selShared.base.inner.data(selMarkerAcct) != nil)
			#expect(try selBroker.read(account: try BrokeredEngine.protectionAccount(vaultId: selVault)) != nil)
			// Clear faults, run unlock maintenance, and verify retry succeeds.
			selShared.blockedDeleteAccount = nil
			selShared.base.failNextJournalWrites = 0
			_ = try selKC.maintainCompanionStorage().get()
			let retry4 = await selCoord.restoreProject(
				.create(VaultProject(id: selVault, name: "SelectiveBlock", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: selPayload
			)
			guard case .written = retry4 else {
				Issue.record("Expected retry after selective-delete recovery to succeed, got \(retry4)")
				return
			}

			// Case 5: Blocking deletion of the committed cleanup transaction journal MUST report
			// transactionOutcomeIndeterminate (never masked by direct fallback), and recovery allows retry.
			let indetSvc = "dev.lpm.vault.cleanup-journal-indet"
			let indetVault = "proj-cleanup-indet"
			let indetPayload = VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: indetVault, generation: 1, public: [:], destinations: []),
				brokerBindings: nil,
				brokerCredentials: [],
				backupRawEnvironments: ["default": ["A": "1"]]
			)
			// Arm journal-delete blocking ONLY after Stage 3 add fails so Stage 1's marker transaction commits cleanly.
			final class BlockJournalDeleteAfterAddFailBackend: KeychainStoreBackend, @unchecked Sendable {
				let inner = RecordingSharedBackend()
				private let lock = NSLock()
				var failPayloadAddOnce = true
				var blockJournalDelete = false
				func read(service: String, account: String) throws -> Data? { try inner.read(service: service, account: account) }
				func write(service: String, account: String, data: Data) throws { try inner.write(service: service, account: account, data: data) }
				func write(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.write(service: service, account: account, data: data, access: access) }
				func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
				func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
					let shouldFail = lock.withLock { () -> Bool in
						guard failPayloadAddOnce, !account.hasPrefix("__") else { return false }
						failPayloadAddOnce = false
						blockJournalDelete = true
						return true
					}
					if shouldFail {
						throw KeychainStoreError.status(operation: "add", code: errSecInteractionNotAllowed)
					}
					try inner.add(service: service, account: account, data: data, access: access)
				}
				@discardableResult
				func delete(service: String, account: String) throws -> Bool {
					if lock.withLock({ blockJournalDelete }), account == "__vault_transaction_v3__" {
						throw KeychainStoreError.status(operation: "delete", code: errSecInteractionNotAllowed)
					}
					return try inner.delete(service: service, account: account)
				}
				func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
				func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
				func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
				func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
			}
			let jDelShared = BlockJournalDeleteAfterAddFailBackend()
			let jDelBroker = TestBrokerKeychainBackend()
			let jDelKC = KeychainService(testingService: indetSvc, backend: jDelShared, brokerBackend: jDelBroker)
			let jDelCoord = VaultPersistenceCoordinator(service: jDelKC)
			let res5 = await jDelCoord.restoreProject(
				.create(VaultProject(id: indetVault, name: "JournalDelIndet", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: indetPayload
			)
			guard case .failure(.transactionOutcomeIndeterminate) = res5 else {
				Issue.record("Expected transactionOutcomeIndeterminate when cleanup journal delete fails, got \(res5)")
				return
			}
			#expect(jDelShared.inner.data("__vault_transaction_v3__") != nil)
			jDelShared.blockJournalDelete = false
			_ = try jDelKC.maintainCompanionStorage().get()
			#expect(try jDelKC.listProjectMetadataResult().get().isEmpty)
			let retry5 = await jDelCoord.restoreProject(
				.create(VaultProject(id: indetVault, name: "JournalDelIndet", path: "", environments: ["default": ["A": "1"]]), listed: true),
				protectedRestore: indetPayload
			)
			guard case .written = retry5 else {
				Issue.record("Expected retry after cleanup journal recovery to succeed, got \(retry5)")
				return
			}
		}
	}

	@Test("existing-project merge preserves prior broker credentials, protection policy, mirror, and history isolation when rollback is indeterminate")
	func existingProjectMergePreservesPriorBrokerCredentialsWhenValuesRollbackJournalDeleteFails() async throws {
		final class BlockRollbackBackend: KeychainStoreBackend, @unchecked Sendable {
			let inner = RecordingSharedBackend()
			private let lock = NSLock()
			var blockJournalDelete = false
			var blockMirrorWriteAccount: String?
			var faultCount = 0

			func read(service: String, account: String) throws -> Data? { try inner.read(service: service, account: account) }
			func write(service: String, account: String, data: Data) throws {
				let shouldBlock = lock.withLock { () -> Bool in
					guard blockMirrorWriteAccount == account else { return false }
					faultCount += 1
					return true
				}
				if shouldBlock {
					throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
				}
				try inner.write(service: service, account: account, data: data)
			}
			func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
				let shouldBlock = lock.withLock { () -> Bool in
					guard blockMirrorWriteAccount == account else { return false }
					faultCount += 1
					return true
				}
				if shouldBlock {
					throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
				}
				try inner.write(service: service, account: account, data: data, access: access)
			}
			func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
			func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
			@discardableResult
			func delete(service: String, account: String) throws -> Bool {
				let shouldBlock = lock.withLock { () -> Bool in
					guard blockJournalDelete, account == "__vault_transaction_v3__" else { return false }
					faultCount += 1
					return true
				}
				if shouldBlock {
					throw KeychainStoreError.status(operation: "delete", code: errSecInteractionNotAllowed)
				}
				return try inner.delete(service: service, account: account)
			}
			func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
			func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
			func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
			func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
		}

		final class FailActivationBrokerBackend: BrokerKeychainItemBackend, @unchecked Sendable {
			let inner = TestBrokerKeychainBackend()
			private let lock = NSLock()
			var armed = false
			var mergeBindingsWrites = 0
			var onActivationFailure: (@Sendable () -> Void)?

			func read(account: String) throws -> Data? { try inner.read(account: account) }
			func write(account: String, data: Data, access: VaultCliAccess) throws {
				if account.hasPrefix("bindings:") {
					let (shouldFail, hook) = lock.withLock { () -> (Bool, (@Sendable () -> Void)?) in
						guard armed else { return (false, nil) }
						mergeBindingsWrites += 1
						return (mergeBindingsWrites == 2, mergeBindingsWrites == 2 ? onActivationFailure : nil)
					}
					if shouldFail {
						hook?()
						throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
					}
				}
				try inner.write(account: account, data: data, access: access)
			}
			@discardableResult
			func delete(account: String) throws -> Bool { try inner.delete(account: account) }
			func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] { try inner.listing() }
			func cliAccess(account: String) throws -> VaultCliAccess { try inner.cliAccess(account: account) }
			func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(account: account, access: access) }
		}

		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-merge-indet-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }
		let home = try #require(LPMHome.at(tempDir.appendingPathComponent(".lpm"), userHome: tempDir))

		let origSecretPlain = "sk_" + "live_original_credential_111111"
		let replacementSecretPlain = "sk_" + "live_replacement_credential_222222"
		let origBindingId = "http-orig-binding"

		// Part 1: Existing converted project (seeded without history, then history enabled for merge,
		// with a gen-1 policy declaring PLAIN_KEEP public) across BOTH binding variants and BOTH
		// rollback faults (journal deletion AND interrupted mirror write).
		for (variant, incomingDisabled) in [("active-replacement", false), ("all-disabled", true)] {
			for faultKind in ["journal-delete", "mirror-write"] {
				let svc = "dev.lpm.vault.merge-preserve-\(variant)-\(faultKind)"
				let shared = BlockRollbackBackend()
				let broker = FailActivationBrokerBackend()
				let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
				let coord = VaultPersistenceCoordinator(service: kc)
				let vaultId = "proj-merge-\(variant)-\(faultKind)"
				let mirrorAccount = try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.brokeredKind, vaultId: vaultId)

				// Seed without history first, then enable history right before the merge so Stage 3 queues
				// pending history that MUST NOT flush over the committed rollback journal.
				kc.recordsHistory = false
				guard case .success = kc.createEnvironments(
					vaultId: vaultId, projectName: "MergePreserve", projectPath: "",
					environments: ["default": ["PLAIN_KEEP": "orig-val", "API_KEY": origSecretPlain]],
					source: VaultHistorySource(.set)
				) else { Issue.record("seed create failed"); return }
				let origPolicy = ProtectionRecord(
					vaultId: vaultId,
					generation: 1,
					public: ["default": ["PLAIN_KEEP"]],
					destinations: []
				)
				_ = try kc.enableProtectionResult(vaultId: vaultId, record: origPolicy, home: home).get()
				let converted = try kc.convertToBrokeredResult(VaultBrokerConversionRequest(
					vaultId: vaultId,
					projectLabel: "MergePreserve",
					bindings: [sampleHttpBinding(id: origBindingId, environment: "default", key: "API_KEY")],
					secrets: [.init(bindingId: origBindingId, secret: secret(origSecretPlain))],
					purgeTokens: [secret(origSecretPlain)],
					home: home
				)).get()
				let expectedGeneration = converted.bindings.generation
				kc.recordsHistory = true

				broker.armed = true
				broker.onActivationFailure = {
					if faultKind == "journal-delete" {
						shared.blockJournalDelete = true
					} else {
						shared.blockMirrorWriteAccount = mirrorAccount
					}
				}

				var incomingBinding = sampleHttpBinding(id: origBindingId, environment: "default", key: "API_KEY")
				if incomingDisabled {
					incomingBinding.state = .disabled
				}
				let replacementCredB64 = Data(replacementSecretPlain.utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
				let mergeRes = await coord.restoreProject(
					.merge(
						vaultId: vaultId,
						expected: ["default": ["PLAIN_KEEP": "orig-val"]],
						merged: ["default": ["PLAIN_KEEP": "merged-val", "NEW_KEY": "new-val"]]
					),
					protectedRestore: VaultProtectedRestorePayload(
						protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
						brokerBindings: ProjectBindingsRecord(
							vaultId: vaultId,
							generation: 1,
							projectLabel: "MergePreserve",
							bindings: [incomingBinding]
						),
						brokerCredentials: [.init(vaultId: vaultId, bindingId: origBindingId, credential: replacementCredB64)],
						backupRawEnvironments: ["default": ["NEW_KEY": "new-val"]]
					)
				)
				guard case .failure(.transactionOutcomeIndeterminate) = mergeRes else {
					Issue.record("Expected transactionOutcomeIndeterminate for \(variant)/\(faultKind), got \(mergeRes)")
					return
				}
				#expect(shared.faultCount > 0)
				#expect(shared.inner.data("__vault_transaction_v3__") != nil)

				// Clear fault and run unlock maintenance: committed rollback journal recovers
				// original values, shared broker mirror, protection policy, and marker in lockstep!
				shared.blockJournalDelete = false
				shared.blockMirrorWriteAccount = nil
				_ = try kc.maintainCompanionStorage().get()

				let restoredProject = try kc.getProjectResult(vaultId: vaultId).get()
				#expect(restoredProject?.environments["default"] == ["PLAIN_KEEP": "orig-val"])

				// History MUST NOT contain the failed merge's incoming values.
				let timeline = try kc.historyTimelineResult(vaultId: vaultId, filter: nil).get()
				#expect(timeline == nil || timeline?.rows.isEmpty == true)

				let brokerStore = BrokerKeychainStore(backend: broker.inner)
				let survivingBindings = try #require(try brokerStore.readBindings(vaultId: vaultId))
				#expect(survivingBindings.record.generation == expectedGeneration)
				let survivingBinding = try #require(survivingBindings.record.bindings.first { $0.id == origBindingId })
				#expect(survivingBinding.state == .active)

				let survivingCreds = try #require(try brokerStore.readCredentials(vaultId: vaultId))
				let extracted = try BrokeredEngine.extractBase64Credentials(from: survivingCreds)
				let origEntry = try #require(extracted.first { $0.bindingId == origBindingId })
				let origB64Data = origEntry.base64.withUnsafeBytes { Data($0) }
				let decodedOrig = try #require(Data(base64Encoded: origB64Data))
				#expect(String(decoding: decodedOrig, as: UTF8.self) == origSecretPlain)

				// BOTH shared and broker protection copies MUST preserve generation 1 AND PLAIN_KEEP public!
				let sharedProtection = try #require(try kc.protectionRecordResult(vaultId: vaultId).get())
				let brokerProtection = try #require(try brokerStore.readProtection(vaultId: vaultId))
				#expect(sharedProtection.generation == 1)
				#expect(brokerProtection.generation == 1)
				#expect(sharedProtection.public["default"] == ["PLAIN_KEEP"])
				#expect(brokerProtection.public["default"] == ["PLAIN_KEEP"])

				// Shared brokered mirror MUST exist and match authoritative bindings (zero mirror_mismatch).
				let mirrorBytes = try #require(shared.inner.data(mirrorAccount))
				let validated = try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: survivingBindings.raw)
				#expect(mirrorBytes == validated.mirrorBytes)

				// Shared feature marker MUST still list both `protected` and `brokered`.
				let markerAccount = try CompanionEngine.markerAccount(vaultId: vaultId)
				let markerBytes = try #require(shared.inner.data(markerAccount))
				let parsedMarker = try LPMConfigJSON(parsing: markerBytes, rejectDuplicateKeys: true)
				if case .object(let features)? = parsedMarker["features"] {
					#expect(features.contains { $0.key == ProtectionMarkerPlanner.featureName })
					#expect(features.contains { $0.key == ProtectionMarkerPlanner.brokeredFeatureName })
				} else {
					Issue.record("Expected features object in restored marker for \(variant)/\(faultKind)")
				}

				// Subsequent ordinary edit MUST succeed cleanly without brokered.mirror_mismatch!
				guard case .success = kc.applyVaultTransaction(
					project: .update(
						vaultId: vaultId,
						environments: ["default": ["PLAIN_KEEP": "edited-after-recovery"]],
						source: VaultHistorySource(.editKey)
					),
					data: []
				) else {
					Issue.record("Expected ordinary edit after recovery to succeed for \(variant)/\(faultKind)")
					return
				}
				let afterEdit = try kc.getProjectResult(vaultId: vaultId).get()
				#expect(afterEdit?.environments["default"] == ["PLAIN_KEEP": "edited-after-recovery"])
			}
		}

		// Part 2: Initially UNPROTECTED existing project whose merge rollback journal deletion fails
		// MUST NOT end up protected or retain staged bindings/credentials after maintenance.
		do {
			let svc = "dev.lpm.vault.merge-preserve-unprotected"
			let shared = BlockRollbackBackend()
			let broker = FailActivationBrokerBackend()
			let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
			let coord = VaultPersistenceCoordinator(service: kc)
			let vaultId = "proj-merge-unprotected"

			guard case .success = kc.createEnvironments(
				vaultId: vaultId, projectName: "UnprotMerge", projectPath: "",
				environments: ["default": ["PLAIN_KEEP": "orig-val"]],
				source: VaultHistorySource(.set)
			) else { Issue.record("seed create failed"); return }

			broker.armed = true
			broker.onActivationFailure = {
				shared.blockJournalDelete = true
			}
			let stagedCredB64 = Data(replacementSecretPlain.utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
			let mergeRes = await coord.restoreProject(
				.merge(
					vaultId: vaultId,
					expected: ["default": ["PLAIN_KEEP": "orig-val"]],
					merged: ["default": ["PLAIN_KEEP": "merged-val", "NEW_KEY": "new-val"]]
				),
				protectedRestore: VaultProtectedRestorePayload(
					protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
					brokerBindings: ProjectBindingsRecord(
						vaultId: vaultId,
						generation: 1,
						projectLabel: "UnprotMerge",
						bindings: [sampleHttpBinding(id: origBindingId, environment: "default", key: "API_KEY")]
					),
					brokerCredentials: [.init(vaultId: vaultId, bindingId: origBindingId, credential: stagedCredB64)],
					backupRawEnvironments: ["default": ["NEW_KEY": "new-val"]]
				)
			)
			guard case .failure(.transactionOutcomeIndeterminate) = mergeRes else {
				Issue.record("Expected transactionOutcomeIndeterminate for unprotected merge, got \(mergeRes)")
				return
			}
			#expect(shared.faultCount > 0)
			shared.blockJournalDelete = false
			_ = try kc.maintainCompanionStorage().get()

			let restoredProject = try kc.getProjectResult(vaultId: vaultId).get()
			#expect(restoredProject?.environments["default"] == ["PLAIN_KEEP": "orig-val"])
			#expect(try kc.protectionRecordResult(vaultId: vaultId).get() == nil)
			let brokerStore = BrokerKeychainStore(backend: broker.inner)
			#expect(try brokerStore.readProtection(vaultId: vaultId) == nil)
			#expect(try brokerStore.readBindings(vaultId: vaultId) == nil)
			#expect(try brokerStore.readCredentials(vaultId: vaultId) == nil)
			guard case .success = kc.applyVaultTransaction(
				project: .update(
					vaultId: vaultId,
					environments: ["default": ["PLAIN_KEEP": "edited-unprot"]],
					source: VaultHistorySource(.editKey)
				),
				data: []
			) else {
				Issue.record("Expected ordinary edit after unprotected merge recovery to succeed")
				return
			}
		}

		// Part 3: A failed journal read AFTER verified rollback commit MUST NOT discard commit
		// confirmation and reinstate the failed merge's protection or retain staged broker items.
		do {
			final class FailJournalReadAfterDeleteBlockBackend: KeychainStoreBackend, @unchecked Sendable {
				let inner = RecordingSharedBackend()
				private let lock = NSLock()
				var blockJournalDelete = false
				var failJournalReadsAfterDeleteBlock = false
				var journalReadBlockedCount = 0

				func read(service: String, account: String) throws -> Data? {
					let shouldFail = lock.withLock { () -> Bool in
						guard failJournalReadsAfterDeleteBlock, account == "__vault_transaction_v3__" else { return false }
						journalReadBlockedCount += 1
						return true
					}
					if shouldFail {
						throw KeychainStoreError.status(operation: "read", code: errSecInteractionNotAllowed)
					}
					return try inner.read(service: service, account: account)
				}
				func write(service: String, account: String, data: Data) throws { try inner.write(service: service, account: account, data: data) }
				func write(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.write(service: service, account: account, data: data, access: access) }
				func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
				func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
				@discardableResult
				func delete(service: String, account: String) throws -> Bool {
					let shouldBlock = lock.withLock { () -> Bool in
						guard blockJournalDelete, account == "__vault_transaction_v3__" else { return false }
						failJournalReadsAfterDeleteBlock = true
						return true
					}
					if shouldBlock {
						throw KeychainStoreError.status(operation: "delete", code: errSecInteractionNotAllowed)
					}
					return try inner.delete(service: service, account: account)
				}
				func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
				func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
				func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
				func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
			}

			let svc = "dev.lpm.vault.merge-unprot-read-fail-after-commit"
			let shared = FailJournalReadAfterDeleteBlockBackend()
			let broker = FailActivationBrokerBackend()
			let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
			let coord = VaultPersistenceCoordinator(service: kc)
			let vaultId = "proj-unprot-read-fail"

			guard case .success = kc.createEnvironments(
				vaultId: vaultId, projectName: "UnprotReadFail", projectPath: "",
				environments: ["default": ["PLAIN_KEEP": "orig-val"]],
				source: VaultHistorySource(.set)
			) else { Issue.record("seed create failed"); return }

			broker.armed = true
			broker.onActivationFailure = {
				shared.blockJournalDelete = true
			}
			let stagedCredB64 = Data(replacementSecretPlain.utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
			let mergeRes = await coord.restoreProject(
				.merge(
					vaultId: vaultId,
					expected: ["default": ["PLAIN_KEEP": "orig-val"]],
					merged: ["default": ["PLAIN_KEEP": "merged-val", "NEW_KEY": "new-val"]]
				),
				protectedRestore: VaultProtectedRestorePayload(
					protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
					brokerBindings: ProjectBindingsRecord(
						vaultId: vaultId,
						generation: 1,
						projectLabel: "UnprotReadFail",
						bindings: [sampleHttpBinding(id: origBindingId, environment: "default", key: "API_KEY")]
					),
					brokerCredentials: [.init(vaultId: vaultId, bindingId: origBindingId, credential: stagedCredB64)],
					backupRawEnvironments: ["default": ["NEW_KEY": "new-val"]]
				)
			)
			guard case .failure(.transactionOutcomeIndeterminate) = mergeRes else {
				Issue.record("Expected transactionOutcomeIndeterminate, got \(mergeRes)")
				return
			}
			shared.blockJournalDelete = false
			shared.failJournalReadsAfterDeleteBlock = false
			_ = try kc.maintainCompanionStorage().get()

			let restoredProject = try kc.getProjectResult(vaultId: vaultId).get()
			#expect(restoredProject?.environments["default"] == ["PLAIN_KEEP": "orig-val"])
			#expect(try kc.protectionRecordResult(vaultId: vaultId).get() == nil)
			let brokerStore = BrokerKeychainStore(backend: broker.inner)
			#expect(try brokerStore.readProtection(vaultId: vaultId) == nil)
			#expect(try brokerStore.readBindings(vaultId: vaultId) == nil)
			#expect(try brokerStore.readCredentials(vaultId: vaultId) == nil)
		}

		// Part 3b: Failing ONLY the rollback committed-journal post-write verification read
		// (while allowing recovery's read) MUST still confirm the rollback commit even when
		// either journal deletion OR recovery's live feature-marker read fails.
		do {
			final class FailCommitVerifyReadOnceBackend: KeychainStoreBackend, @unchecked Sendable {
				let inner = RecordingSharedBackend()
				private let lock = NSLock()
				var armed = false
				var failNextJournalRead = false
				var blockJournalDelete = false
				var failFeatureMarkerReadOnceAccount: String?
				var commitVerifyReadFailed = false
				var featureMarkerReadFailed = false

				func read(service: String, account: String) throws -> Data? {
					let shouldFail = lock.withLock { () -> Bool in
						if failNextJournalRead, account == "__vault_transaction_v3__" {
							failNextJournalRead = false
							commitVerifyReadFailed = true
							return true
						}
						if commitVerifyReadFailed, failFeatureMarkerReadOnceAccount == account {
							failFeatureMarkerReadOnceAccount = nil
							featureMarkerReadFailed = true
							return true
						}
						return false
					}
					if shouldFail {
						throw KeychainStoreError.status(operation: "read", code: errSecInteractionNotAllowed)
					}
					return try inner.read(service: service, account: account)
				}
				func write(service: String, account: String, data: Data) throws {
					try inner.write(service: service, account: account, data: data)
					if account == "__vault_transaction_v3__",
						let text = String(data: data, encoding: .utf8),
						text.contains("\"committed\"")
					{
						lock.withLock {
							if armed {
								armed = false
								failNextJournalRead = true
							}
						}
					}
				}
				func write(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.write(service: service, account: account, data: data, access: access) }
				func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
				func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
				@discardableResult
				func delete(service: String, account: String) throws -> Bool {
					if lock.withLock({ blockJournalDelete }), account == "__vault_transaction_v3__" {
						throw KeychainStoreError.status(operation: "delete", code: errSecInteractionNotAllowed)
					}
					return try inner.delete(service: service, account: account)
				}
				func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
				func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
				func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
				func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
			}

			for subMode in ["block-journal-delete", "fail-feature-marker-read"] {
				let svc = "dev.lpm.vault.merge-unprot-commit-verify-\(subMode)"
				let shared = FailCommitVerifyReadOnceBackend()
				let broker = FailActivationBrokerBackend()
				let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
				let coord = VaultPersistenceCoordinator(service: kc)
				let vaultId = "proj-unprot-commit-verify-\(subMode)"
				let markerAcct = try CompanionEngine.markerAccount(vaultId: vaultId)

				guard case .success = kc.createEnvironments(
					vaultId: vaultId, projectName: "UnprotCommitVerify", projectPath: "",
					environments: ["default": ["PLAIN_KEEP": "orig-val"]],
					source: VaultHistorySource(.set)
				) else { Issue.record("seed create failed"); return }

				broker.armed = true
				broker.onActivationFailure = {
					shared.armed = true
					if subMode == "block-journal-delete" {
						shared.blockJournalDelete = true
					} else {
						shared.failFeatureMarkerReadOnceAccount = markerAcct
					}
				}
				let stagedCredB64 = Data(replacementSecretPlain.utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
				let mergeRes = await coord.restoreProject(
					.merge(
						vaultId: vaultId,
						expected: ["default": ["PLAIN_KEEP": "orig-val"]],
						merged: ["default": ["PLAIN_KEEP": "merged-val", "NEW_KEY": "new-val"]]
					),
					protectedRestore: VaultProtectedRestorePayload(
						protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
						brokerBindings: ProjectBindingsRecord(
							vaultId: vaultId,
							generation: 1,
							projectLabel: "UnprotCommitVerify",
							bindings: [sampleHttpBinding(id: origBindingId, environment: "default", key: "API_KEY")]
						),
						brokerCredentials: [.init(vaultId: vaultId, bindingId: origBindingId, credential: stagedCredB64)],
						backupRawEnvironments: ["default": ["NEW_KEY": "new-val"]]
					)
				)
				guard case .failure(.transactionOutcomeIndeterminate) = mergeRes else {
					Issue.record("Expected transactionOutcomeIndeterminate on \(subMode), got \(mergeRes)")
					return
				}
				#expect(shared.commitVerifyReadFailed)
				if subMode == "fail-feature-marker-read" {
					#expect(shared.featureMarkerReadFailed)
				}
				shared.blockJournalDelete = false
				shared.failFeatureMarkerReadOnceAccount = nil
				_ = try kc.maintainCompanionStorage().get()

				let restoredProject = try kc.getProjectResult(vaultId: vaultId).get()
				#expect(restoredProject?.environments["default"] == ["PLAIN_KEEP": "orig-val"])
				#expect(try kc.protectionRecordResult(vaultId: vaultId).get() == nil)
				let brokerStore = BrokerKeychainStore(backend: broker.inner)
				#expect(try brokerStore.readProtection(vaultId: vaultId) == nil)
				#expect(try brokerStore.readBindings(vaultId: vaultId) == nil)
				#expect(try brokerStore.readCredentials(vaultId: vaultId) == nil)
			}
		}

		// Part 4: A committed Stage 4 forward journal that blocks rollback preparation MUST NOT be
		// mistaken for a committed rollback; staged broker items and protection MUST be preserved.
		do {
			final class BlockFromStage4MirrorWriteBackend: KeychainStoreBackend, @unchecked Sendable {
				let inner = RecordingSharedBackend()
				private let lock = NSLock()
				let triggerMirrorAccount: String
				var blockAllWrites = false
				var triggered = false

				init(triggerMirrorAccount: String) {
					self.triggerMirrorAccount = triggerMirrorAccount
				}
				func read(service: String, account: String) throws -> Data? { try inner.read(service: service, account: account) }
				func write(service: String, account: String, data: Data) throws {
					let shouldBlock = lock.withLock { () -> Bool in
						if !triggered, account == triggerMirrorAccount {
							blockAllWrites = true
							triggered = true
						}
						return blockAllWrites
					}
					if shouldBlock {
						throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
					}
					try inner.write(service: service, account: account, data: data)
				}
				func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
					let shouldBlock = lock.withLock { () -> Bool in
						if !triggered, account == triggerMirrorAccount {
							blockAllWrites = true
							triggered = true
						}
						return blockAllWrites
					}
					if shouldBlock {
						throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
					}
					try inner.write(service: service, account: account, data: data, access: access)
				}
				func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
				func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
				@discardableResult
				func delete(service: String, account: String) throws -> Bool { try inner.delete(service: service, account: account) }
				func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
				func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
				func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
				func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
			}

			let svc = "dev.lpm.vault.stage4-journal-not-rollback"
			let vaultId = "proj-stage4-journal"
			let mirrorAccount = try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.brokeredKind, vaultId: vaultId)
			let shared = BlockFromStage4MirrorWriteBackend(triggerMirrorAccount: mirrorAccount)
			let broker = TestBrokerKeychainBackend()
			let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
			let coord = VaultPersistenceCoordinator(service: kc)

			guard case .success = kc.createEnvironments(
				vaultId: vaultId, projectName: "Stage4Journal", projectPath: "",
				environments: ["default": ["PLAIN_KEEP": "orig-val"]],
				source: VaultHistorySource(.set)
			) else { Issue.record("seed create failed"); return }

			let stagedCredB64 = Data(replacementSecretPlain.utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
			let mergePayload = VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
				brokerBindings: ProjectBindingsRecord(
					vaultId: vaultId,
					generation: 1,
					projectLabel: "Stage4Journal",
					bindings: [sampleHttpBinding(id: origBindingId, environment: "default", key: "API_KEY")]
				),
				brokerCredentials: [.init(vaultId: vaultId, bindingId: origBindingId, credential: stagedCredB64)],
				backupRawEnvironments: ["default": ["NEW_KEY": "new-val"]]
			)
			let mergeRes = await coord.restoreProject(
				.merge(
					vaultId: vaultId,
					expected: ["default": ["PLAIN_KEEP": "orig-val"]],
					merged: ["default": ["PLAIN_KEEP": "merged-val", "NEW_KEY": "new-val"]]
				),
				protectedRestore: mergePayload
			)
			guard case .failure(.transactionOutcomeIndeterminate) = mergeRes else {
				Issue.record("Expected transactionOutcomeIndeterminate when Stage 4 mirror write blocks rollback, got \(mergeRes)")
				return
			}
			#expect(shared.triggered)

			// Stage 4's committed forward journal MUST NOT have caused rollback to delete staged broker items!
			let brokerStore = BrokerKeychainStore(backend: broker)
			#expect(try brokerStore.readProtection(vaultId: vaultId) != nil)
			#expect(try brokerStore.readBindings(vaultId: vaultId) != nil)
			#expect(try brokerStore.readCredentials(vaultId: vaultId) != nil)

			// Clear write block and run maintenance: Stage 4's forward journal completes cleanly,
			// merged values survive, and retrying the merge completes activation so ordinary edits work.
			shared.blockAllWrites = false
			_ = try kc.maintainCompanionStorage().get()
			let recovered = try kc.getProjectResult(vaultId: vaultId).get()
			#expect(recovered?.environments["default"] == ["PLAIN_KEEP": "merged-val", "NEW_KEY": "new-val"])
			let retryMerge = await coord.restoreProject(
				.merge(
					vaultId: vaultId,
					expected: ["default": ["PLAIN_KEEP": "merged-val", "NEW_KEY": "new-val"]],
					merged: ["default": ["PLAIN_KEEP": "merged-val", "NEW_KEY": "new-val"]]
				),
				protectedRestore: mergePayload
			)
			guard case .written = retryMerge else {
				Issue.record("Expected retry merge after Stage 4 journal recovery to succeed, got \(retryMerge)")
				return
			}
			guard case .success = kc.applyVaultTransaction(
				project: .update(
					vaultId: vaultId,
					environments: ["default": ["PLAIN_KEEP": "edited-after-stage4", "NEW_KEY": "new-val"]],
					source: VaultHistorySource(.editKey)
				),
				data: []
			) else {
				Issue.record("Expected ordinary edit after Stage 4 recovery + retry to succeed")
				return
			}
		}

		// Part 4b: Transient write block spanning Stage 4 mirror write, its recovery attempt, and the
		// first rollback write (then immediately clearing) MUST NEVER mistake Stage 4 forward recovery
		// for rollback success and leave merged values with deleted broker/protection records.
		do {
			final class TransientStage4WriteBlockBackend: KeychainStoreBackend, @unchecked Sendable {
				let inner = RecordingSharedBackend()
				private let lock = NSLock()
				let triggerMirrorAccount: String
				var remainingBlockedWrites = 0
				var triggered = false

				init(triggerMirrorAccount: String) {
					self.triggerMirrorAccount = triggerMirrorAccount
				}
				func read(service: String, account: String) throws -> Data? { try inner.read(service: service, account: account) }
				func write(service: String, account: String, data: Data) throws {
					let shouldBlock = lock.withLock { () -> Bool in
						if !triggered, account == triggerMirrorAccount {
							triggered = true
							remainingBlockedWrites = 3
						}
						if remainingBlockedWrites > 0 {
							remainingBlockedWrites -= 1
							return true
						}
						return false
					}
					if shouldBlock {
						throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
					}
					try inner.write(service: service, account: account, data: data)
				}
				func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
					let shouldBlock = lock.withLock { () -> Bool in
						if !triggered, account == triggerMirrorAccount {
							triggered = true
							remainingBlockedWrites = 3
						}
						if remainingBlockedWrites > 0 {
							remainingBlockedWrites -= 1
							return true
						}
						return false
					}
					if shouldBlock {
						throw KeychainStoreError.status(operation: "write", code: errSecInteractionNotAllowed)
					}
					try inner.write(service: service, account: account, data: data, access: access)
				}
				func add(service: String, account: String, data: Data) throws { try inner.add(service: service, account: account, data: data) }
				func add(service: String, account: String, data: Data, access: VaultCliAccess) throws { try inner.add(service: service, account: account, data: data, access: access) }
				@discardableResult
				func delete(service: String, account: String) throws -> Bool { try inner.delete(service: service, account: account) }
				func accounts(service: String) throws -> [String: VaultCliAccess] { try inner.accounts(service: service) }
				func cliAccess(service: String, account: String) throws -> VaultCliAccess { try inner.cliAccess(service: service, account: account) }
				func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess { try inner.setCliAccess(service: service, account: account, access: access) }
				func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome { inner.probe(service: service, account: account, openAccounts: openAccounts) }
			}

			let svc = "dev.lpm.vault.stage4-transient-forward-not-rollback"
			let vaultId = "proj-stage4-transient"
			let mirrorAccount = try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.brokeredKind, vaultId: vaultId)
			let shared = TransientStage4WriteBlockBackend(triggerMirrorAccount: mirrorAccount)
			let broker = TestBrokerKeychainBackend()
			let kc = KeychainService(testingService: svc, backend: shared, brokerBackend: broker)
			let coord = VaultPersistenceCoordinator(service: kc)

			guard case .success = kc.createEnvironments(
				vaultId: vaultId, projectName: "Stage4Transient", projectPath: "",
				environments: ["default": ["PLAIN_KEEP": "orig-val"]],
				source: VaultHistorySource(.set)
			) else { Issue.record("seed create failed"); return }

			let stagedCredB64 = Data(replacementSecretPlain.utf8).base64EncodedData().withUnsafeBytes { SecretBytes(copying: $0) }
			let mergePayload = VaultProtectedRestorePayload(
				protection: ProtectionRecord(vaultId: vaultId, generation: 1, public: [:], destinations: []),
				brokerBindings: ProjectBindingsRecord(
					vaultId: vaultId,
					generation: 1,
					projectLabel: "Stage4Transient",
					bindings: [sampleHttpBinding(id: origBindingId, environment: "default", key: "API_KEY")]
				),
				brokerCredentials: [.init(vaultId: vaultId, bindingId: origBindingId, credential: stagedCredB64)],
				backupRawEnvironments: ["default": ["NEW_KEY": "new-val"]]
			)
			let mergeRes = await coord.restoreProject(
				.merge(
					vaultId: vaultId,
					expected: ["default": ["PLAIN_KEEP": "orig-val"]],
					merged: ["default": ["PLAIN_KEEP": "merged-val", "NEW_KEY": "new-val"]]
				),
				protectedRestore: mergePayload
			)
			guard case .failure = mergeRes else {
				Issue.record("Expected failure on transient Stage 4 write block, got \(mergeRes)")
				return
			}
			#expect(shared.triggered)
			_ = try kc.maintainCompanionStorage().get()

			// After clearing the transient block, rollback actually recovered Stage 4 and rolled back
			// cleanly to the original unprotected values, AND retrying the exact same merge succeeds!
			let afterRecovery = try kc.getProjectResult(vaultId: vaultId).get()
			#expect(afterRecovery?.environments["default"] == ["PLAIN_KEEP": "orig-val"])
			#expect(try kc.protectionRecordResult(vaultId: vaultId).get() == nil)
			let brokerStore = BrokerKeychainStore(backend: broker)
			#expect(try brokerStore.readProtection(vaultId: vaultId) == nil)
			#expect(try brokerStore.readBindings(vaultId: vaultId) == nil)
			#expect(try brokerStore.readCredentials(vaultId: vaultId) == nil)

			let retryMerge = await coord.restoreProject(
				.merge(
					vaultId: vaultId,
					expected: ["default": ["PLAIN_KEEP": "orig-val"]],
					merged: ["default": ["PLAIN_KEEP": "merged-val", "NEW_KEY": "new-val"]]
				),
				protectedRestore: mergePayload
			)
			guard case .written = retryMerge else {
				Issue.record("Expected retry merge after transient Stage 4 block to succeed, got \(retryMerge)")
				return
			}
		}
	}
}
