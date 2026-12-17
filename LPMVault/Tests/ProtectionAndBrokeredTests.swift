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
		_ = try service.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: .current).get()

		struct SyncRecord: Encodable {
			let schemaVersion = 3
			let vaultId: String
			let metadata: SyncMetadata
		}
		let now = Date(timeIntervalSince1970: 1_761_171_075)
		let binding = SyncPrincipalBinding(registryURL: "https://lpm.dev", principalID: "usr_1", scope: "personal")
		let meta = SyncMetadata(lastSyncedAt: now, lastAction: "push", lastVersion: 1, isDirty: false, binding: binding)
		let syncData = try JSONEncoder().encode(SyncRecord(vaultId: vaultId, metadata: meta))
		#expect(service.writeData(account: VaultKeychainRecordContract.syncMetadataRecordPrefix + vaultId, data: syncData))

		let result = service.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "Synced",
			bindings: [samplePostgresBinding()],
			secrets: [.init(bindingId: "pg-main", secret: secret("p"))]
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
		let initialProtection = ProtectionRecord(vaultId: vaultId, generation: 2, public: ["default": ["PUBLIC_ONLY"]], destinations: [])
		_ = try service.enableProtectionResult(vaultId: vaultId, record: initialProtection, home: .current).get()
		_ = try service.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "Reconcile",
			bindings: [samplePostgresBinding()],
			secrets: [.init(bindingId: "pg-main", secret: secret("p"))]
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
		_ = try sourceKeychain.enableProtectionResult(
			vaultId: vaultId,
			record: ProtectionRecord(vaultId: vaultId, generation: 3, public: ["default": ["PLAIN"]], destinations: []),
			home: .current
		).get()
		_ = try sourceKeychain.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "Backup V2",
			bindings: [samplePostgresBinding(id: "pg-main", environment: "default", key: "DATABASE_URL")],
			secrets: [.init(bindingId: "pg-main", secret: secret("pw"))]
		)).get()

		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-bk-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let home = try #require(LPMHome.at(folder.appendingPathComponent(".lpm"), userHome: folder))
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
		_ = try keychain.enableProtectionResult(vaultId: vaultId, record: .empty(vaultId: vaultId), home: .current).get()
		_ = try keychain.convertToBrokeredResult(VaultBrokerConversionRequest(
			vaultId: vaultId,
			projectLabel: "Brokered App",
			bindings: [samplePostgresBinding()],
			secrets: [.init(bindingId: "pg-main", secret: secret("pw"))]
		)).get()

		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-v1-sync-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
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
	}
}
