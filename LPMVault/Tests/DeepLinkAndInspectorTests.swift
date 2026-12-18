import Foundation
import Testing

@testable import LPMVault

@Suite("Vault deep links and Stored on this Mac inspector summary")
struct DeepLinkAndInspectorTests {
	@Test("deep link parser accepts validated open links and rejects unknown params, paths, or invalid identifiers")
	func deepLinkParserEnforcesStrictGrammar() throws {
		let valid = try #require(URL(string: "lpm-vault://open?vault=proj-1_a.b&env=live&key=CLOUDFLARE_API_TOKEN"))
		#expect(
			VaultDeepLink.parse(valid)
				== VaultDeepLink.Target(vaultId: "proj-1_a.b", environment: "live", key: "CLOUDFLARE_API_TOKEN")
		)

		let rejected = [
			"https://open?vault=proj&env=default&key=API_KEY",
			"lpm-vault://reveal?vault=proj&env=default&key=API_KEY",
			"lpm-vault://open/extra?vault=proj&env=default&key=API_KEY",
			"lpm-vault://open?vault=proj&env=default&key=API_KEY&reveal=1",
			"lpm-vault://open?vault=proj&env=default&key=API_KEY&path=/etc/passwd",
			"lpm-vault://open?vault=proj&env=default",
			"lpm-vault://open?vault=proj&vault=proj2&env=default&key=API_KEY",
			"lpm-vault://open?vault=../escape&env=default&key=API_KEY",
			"lpm-vault://open?vault=proj&env=bad%20env&key=API_KEY",
			"lpm-vault://open?vault=proj&env=default&key=1BAD",
			"lpm-vault://open?vault=proj&env=default&key=API_KEY#frag",
		]
		for raw in rejected {
			let url = try #require(URL(string: raw))
			#expect(VaultDeepLink.parse(url) == nil, "Expected rejection for \(raw)")
		}
	}

	@Test("pending deep link defers while locked or editing, keeps latest within TTL, and expires after TTL")
	@MainActor
	func deepLinkDefersWhileLockedOrEditingAndHonorsTTL() throws {
		let defaults = try #require(UserDefaults(suiteName: "dev.lpm.vault.tests.deeplink.\(UUID().uuidString)"))
		let keychain = MockKeychainService()
		let project = VaultProject(
			id: "proj-cf",
			name: "Cloudflare Demo",
			path: "/tmp/cf-demo",
			environments: [
				"default": ["API_URL": "https://example.com"],
				"live": ["CLOUDFLARE_ZONE_ID": "zone_123"],
			]
		)
		let store = VaultStore(
			keychainService: keychain,
			biometricService: MockBiometricService(),
			apiService: MockAPIService(),
			preferences: defaults
		)
		store.projects = [project]
		store.isUnlocked = false

		let t0 = Date(timeIntervalSince1970: 1_000_000)
		let first = try #require(URL(string: "lpm-vault://open?vault=proj-cf&env=default&key=API_URL"))
		let second = try #require(URL(string: "lpm-vault://open?vault=proj-cf&env=live&key=CLOUDFLARE_ZONE_ID"))
		let bad = try #require(URL(string: "lpm-vault://open?vault=proj-cf&env=live&key=CLOUDFLARE_ZONE_ID&extra=1"))

		#expect(store.handleIncomingURL(first, now: t0) == true)
		#expect(store.handleIncomingURL(second, now: t0.addingTimeInterval(2)) == true)
		// Invalid URL must not overwrite a valid pending target.
		#expect(store.handleIncomingURL(bad, now: t0.addingTimeInterval(3)) == false)

		// Locked: deferred.
		#expect(store.consumePendingDeepLink(hasBlockingUI: false, now: t0.addingTimeInterval(5)) == nil)

		// Unlocked but blocking UI active (unsaved edits / sheet): deferred.
		store.isUnlocked = true
		#expect(store.consumePendingDeepLink(hasBlockingUI: true, now: t0.addingTimeInterval(6)) == nil)

		// Unlocked and clear: latest target applies and selects project + env without revealing.
		let consumed = store.consumePendingDeepLink(hasBlockingUI: false, now: t0.addingTimeInterval(10))
		#expect(consumed == VaultDeepLink.Target(vaultId: "proj-cf", environment: "live", key: "CLOUDFLARE_ZONE_ID"))
		#expect(store.selectedProjectId == "proj-cf")
		#expect(store.selectedEnvironment == "live")

		// Expired target is dropped cleanly.
		#expect(store.handleIncomingURL(first, now: t0) == true)
		#expect(store.consumePendingDeepLink(hasBlockingUI: false, now: t0.addingTimeInterval(VaultDeepLink.defaultTTL + 1)) == nil)
		#expect(store.pendingDeepLink.pending == nil)
	}

	@Test("Stored on this Mac summary distinguishes overrides, whole-env default fallback, schema default, and Through LPM")
	func storedOnThisMacBreakdownMatchesLocalPrecedence() {
		let envs: [String: [String: String]] = [
			"default": ["POOL_SIZE": "4", "ONLY_DEFAULT": "abc"],
			"empty_env": [:],
			"staging": ["OTHER": "1"],
		]

		// 1. Empty env falls back to `default` for the whole environment.
		let fallback = VaultStoredOnThisMacSummary.build(
			key: "POOL_SIZE",
			environment: "empty_env",
			environments: envs,
			overrides: [:],
			brokerBindings: [],
			isProtected: true,
			isExplicitlyPublic: true,
			isSchemaSecret: false,
			hasSchemaDefault: false
		)
		#expect(fallback.winner == .vaultDefaultFallback)
		#expect(fallback.setupStatus == .public)
		#expect(fallback.fallbackNote != nil)

		// 2. Non-empty env does NOT fall back to `default` even though `default` has the key.
		let noFallback = VaultStoredOnThisMacSummary.build(
			key: "ONLY_DEFAULT",
			environment: "staging",
			environments: envs,
			overrides: [:],
			brokerBindings: [],
			isProtected: false,
			isExplicitlyPublic: false,
			isSchemaSecret: false,
			hasSchemaDefault: false
		)
		#expect(noFallback.winner == .missing)
		#expect(noFallback.setupStatus == .missing)
		#expect(noFallback.fallbackNote?.contains("does not fall back") == true)

		// 3. Personal override set overrides stored value and marks hidden when protected & not public.
		let overrideSet = VaultStoredOnThisMacSummary.build(
			key: "POOL_SIZE",
			environment: "staging",
			environments: envs,
			overrides: ["staging": PersonalOverrideKeyPresence(setKeys: ["POOL_SIZE"], unsetKeys: [])],
			brokerBindings: [],
			isProtected: true,
			isExplicitlyPublic: false,
			isSchemaSecret: false,
			hasSchemaDefault: false
		)
		#expect(overrideSet.winner == .personalOverrideSet(environment: "staging"))
		#expect(overrideSet.setupStatus == .hidden)

		// 4. Personal override unset drops stored value cleanly.
		let overrideUnset = VaultStoredOnThisMacSummary.build(
			key: "POOL_SIZE",
			environment: "default",
			environments: envs,
			overrides: ["default": PersonalOverrideKeyPresence(setKeys: [], unsetKeys: ["POOL_SIZE"])],
			brokerBindings: [],
			isProtected: false,
			isExplicitlyPublic: false,
			isSchemaSecret: false,
			hasSchemaDefault: false
		)
		#expect(overrideUnset.winner == .personalOverrideUnset(environment: "default"))
		#expect(overrideUnset.setupStatus == .missing)
		#expect(overrideUnset.overrideNote?.contains("inherited shell") == true)

		// 5. Schema default applies when missing from Vault and overrides.
		let schemaDefault = VaultStoredOnThisMacSummary.build(
			key: "LOG_LEVEL",
			environment: "staging",
			environments: envs,
			overrides: [:],
			brokerBindings: [],
			isProtected: false,
			isExplicitlyPublic: false,
			isSchemaSecret: false,
			hasSchemaDefault: true
		)
		#expect(schemaDefault.winner == .schemaDefault)
		#expect(schemaDefault.setupStatus == .public)

		// 6. Broker-only target environment blocks default fallback; disabled bindings do not.
		let activeTargetBinding = ProjectBindingsRecord.BindingRecord(
			id: "b-active",
			generation: 1,
			environment: "empty_env",
			key: "OTHER_TOKEN",
			label: "Stripe",
			hiddenForm: "sk_***",
			placeholderShape: "sk_",
			credentialGroup: nil,
			state: .active,
			policy: .init(),
			spec: .http(.init(
				hosts: ["api.stripe.com"],
				placements: [.authorizationBearer],
				presetId: "stripe",
				placeholder: .prefixed(prefix: "sk_", charset: .alphanumeric, length: 32)
			))
		)
		let disabledTargetBinding = ProjectBindingsRecord.BindingRecord(
			id: "b-disabled",
			generation: 1,
			environment: "empty_env",
			key: "POOL_SIZE",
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
		let blockedByOwnBinding = VaultStoredOnThisMacSummary.build(
			key: "POOL_SIZE",
			environment: "empty_env",
			environments: envs,
			overrides: [:],
			brokerBindings: [activeTargetBinding],
			isProtected: false,
			isExplicitlyPublic: false,
			isSchemaSecret: false,
			hasSchemaDefault: false
		)
		#expect(blockedByOwnBinding.winner == .missing)
		#expect(blockedByOwnBinding.fallbackNote?.contains("does not fall back") == true)

		let disabledIgnored = VaultStoredOnThisMacSummary.build(
			key: "POOL_SIZE",
			environment: "empty_env",
			environments: envs,
			overrides: [:],
			brokerBindings: [disabledTargetBinding],
			isProtected: true,
			isExplicitlyPublic: false,
			isExplicitlyPublicInDefault: true,
			isSchemaSecret: false,
			hasSchemaDefault: false
		)
		#expect(disabledIgnored.winner == .vaultDefaultFallback)
		#expect(disabledIgnored.setupStatus == .public)

		// 7. Unavailable overrides and protection fail closed to Hidden with an explicit note.
		let unavailable = VaultStoredOnThisMacSummary.build(
			key: "POOL_SIZE",
			environment: "default",
			environments: envs,
			overrides: [:],
			brokerBindings: [],
			isProtected: false,
			isExplicitlyPublic: true,
			isSchemaSecret: false,
			hasSchemaDefault: false,
			overridesUnavailable: true,
			protectionUnavailable: true
		)
		#expect(unavailable.setupStatus == .hidden)
		#expect(unavailable.overrideNote?.contains("could not be verified") == true)
	}

	@Test("deep link to unloaded project opens via openProject and lock clears buffered deep link state")
	@MainActor
	func deepLinkOpensUnloadedProjectAndLockClearsPendingState() throws {
		let defaults = try #require(UserDefaults(suiteName: "dev.lpm.vault.tests.deeplink-unloaded.\(UUID().uuidString)"))
		let keychain = MockKeychainService()
		let unloaded = VaultProject(
			metadata: VaultProjectMetadata(
				id: "proj-unloaded",
				name: "Unloaded App",
				path: "/tmp/unloaded",
				environmentSummaries: [
					VaultProjectEnvironmentSummary(name: "default", keyCount: 1),
					VaultProjectEnvironmentSummary(name: "live", keyCount: 1),
				]
			)
		)
		let store = VaultStore(
			keychainService: keychain,
			biometricService: MockBiometricService(),
			apiService: MockAPIService(),
			preferences: defaults
		)
		store.projects = [unloaded]
		store.isUnlocked = true

		let t0 = Date(timeIntervalSince1970: 2_000_000)
		let url = try #require(URL(string: "lpm-vault://open?vault=proj-unloaded&env=live&key=API_KEY"))
		let deadlineBefore = store.autoLockDeadline
		#expect(store.handleIncomingURL(url, now: t0) == true)
		let target = store.consumePendingDeepLink(hasBlockingUI: false, now: t0.addingTimeInterval(1))
		#expect(target == VaultDeepLink.Target(vaultId: "proj-unloaded", environment: "live", key: "API_KEY"))
		#expect(store.selectedProjectId == "proj-unloaded")
		#expect(store.activeDeepLinkTarget == target)
		// Deep link navigation must NOT reset the idle auto-lock deadline.
		#expect(store.autoLockDeadline == deadlineBefore)

		// Queue another pending link, then lock: both pending and active deep links must clear.
		#expect(store.handleIncomingURL(url, now: t0.addingTimeInterval(2)) == true)
		store.lock()
		#expect(store.pendingDeepLink.pending == nil)
		#expect(store.activeDeepLinkTarget == nil)
	}

	@Test("schema overview hasDefault matches direct defaults and runtime-compatible defaultsIn scopes")
	func schemaOverviewHasDefaultMatchesScopedDefaults() throws {
		let effectiveJSON = """
		{
			"vars": {
				"ALWAYS_DEFAULT": { "default": "fallback" },
				"LIVE_ONLY_DEFAULT": {
					"defaultsIn": [
						{ "when": { "environment": ["live"] }, "value": "live-val" }
					]
				},
				"BUILD_ONLY_DEFAULT": {
					"defaultsIn": [
						{ "when": { "environment": ["live"], "stage": ["build"] }, "value": "build-val" }
					]
				},
				"SERVICE_ONLY_DEFAULT": {
					"defaultsIn": [
						{ "when": { "service": ["worker"] }, "value": "worker-val" }
					]
				}
			}
		}
		"""
		let effective = try LPMConfigJSON(parsing: Data(effectiveJSON.utf8))
		let resolution = try RustSchemaEngine.resolve(effective, inFolder: FileManager.default.temporaryDirectory.path)
		let overview = ProjectEnvSchemaOverview(resolution: resolution)

		#expect(overview.hasDefault(for: "ALWAYS_DEFAULT", in: "dev") == true)
		#expect(overview.hasDefault(for: "LIVE_ONLY_DEFAULT", in: "live") == true)
		#expect(overview.hasDefault(for: "LIVE_ONLY_DEFAULT", in: "dev") == false)
		#expect(overview.hasDefault(for: "BUILD_ONLY_DEFAULT", in: "live") == false)
		#expect(overview.hasDefault(for: "SERVICE_ONLY_DEFAULT", in: "live") == false)
	}

	@Test("deep link specifying nonexistent environment on loaded project keeps valid selection")
	@MainActor
	func deepLinkNonexistentEnvironmentKeepsValidSelection() throws {
		let suite = "com.lpm.vault.tests.deeplink-missing.\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: suite))
		defer { defaults.removePersistentDomain(forName: suite) }

		let loaded = VaultProject(
			id: "proj-loaded",
			name: "Loaded",
			path: "/tmp/loaded",
			environments: ["default": ["APP_NAME": "demo"]]
		)
		let store = VaultStore(
			keychainService: KeychainService(testingService: "test-\(UUID().uuidString)", backend: InMemoryKeychainBackend()),
			biometricService: MockBiometricService(),
			apiService: MockAPIService(),
			preferences: defaults
		)
		store.projects = [loaded]
		store.isUnlocked = true
		store.openProject(id: "proj-loaded")
		#expect(store.selectedEnvironment == "default")

		let t0 = Date(timeIntervalSince1970: 2_000_500)
		let missingEnvURL = try #require(URL(string: "lpm-vault://open?vault=proj-loaded&env=nonexistent&key=APP_NAME"))
		#expect(store.handleIncomingURL(missingEnvURL, now: t0) == true)
		_ = store.consumePendingDeepLink(hasBlockingUI: false, now: t0.addingTimeInterval(1))
		#expect(store.selectedProjectId == "proj-loaded")
		#expect(store.selectedEnvironment == "default")
	}
}
