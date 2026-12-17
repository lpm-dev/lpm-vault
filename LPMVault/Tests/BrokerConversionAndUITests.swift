import AppKit
import Foundation
import SwiftUI
import Testing

@testable import LPMVault

private final class SpyAgentManager: AgentManaging, @unchecked Sendable {
	private let lock = NSLock()
	var snapshot: AgentManageSnapshot
	var logEntries: [AgentSessionLogEntry] = []
	var invalidatedVaults: [(vaultId: String, generation: UInt64)] = []
	var revokedWindows: [String] = []
	var revokedSessions: [String] = []
	var acknowledgedAlerts: [String] = []
	var releasedBindings: [(vaultId: String, bindingId: String)] = []

	init(snapshot: AgentManageSnapshot) {
		self.snapshot = snapshot
	}

	func listState() throws(AgentManageError) -> AgentManageSnapshot {
		lock.withLock { snapshot }
	}

	func revokeWindow(_ windowId: String) throws(AgentManageError) -> AgentManageResponse {
		lock.withLock {
			revokedWindows.append(windowId)
			let next = AgentManageSnapshot(
				windows: snapshot.windows.filter { $0.windowId != windowId },
				sessions: snapshot.sessions,
				alerts: snapshot.alerts,
				observedHostsByVault: snapshot.observedHostsByVault,
				heldBindings: snapshot.heldBindings,
				lockedCacheProjects: snapshot.lockedCacheProjects,
				lockedCacheBytes: snapshot.lockedCacheBytes,
				screenLocked: snapshot.screenLocked,
				updateDraining: snapshot.updateDraining,
				relayThrottled: snapshot.relayThrottled,
				usedPorts: snapshot.usedPorts,
				heldPorts: snapshot.heldPorts
			)
			snapshot = next
			return AgentManageResponse(ok: true, state: next, revokedSessionIds: [], createdWindowId: nil, error: nil)
		}
	}

	func revokeAllWindows(vaultId: String?) throws(AgentManageError) -> AgentManageResponse {
		lock.withLock {
			let next = AgentManageSnapshot(
				windows: vaultId == nil ? [] : snapshot.windows.filter { $0.vaultId != vaultId },
				sessions: snapshot.sessions,
				alerts: snapshot.alerts,
				observedHostsByVault: snapshot.observedHostsByVault,
				heldBindings: snapshot.heldBindings,
				lockedCacheProjects: 0,
				lockedCacheBytes: 0,
				screenLocked: snapshot.screenLocked,
				updateDraining: snapshot.updateDraining,
				relayThrottled: snapshot.relayThrottled,
				usedPorts: snapshot.usedPorts,
				heldPorts: snapshot.heldPorts
			)
			snapshot = next
			return AgentManageResponse(ok: true, state: next, revokedSessionIds: [], createdWindowId: nil, error: nil)
		}
	}

	func revokeSession(_ sessionId: String) throws(AgentManageError) -> AgentManageResponse {
		lock.withLock {
			revokedSessions.append(sessionId)
			let next = AgentManageSnapshot(
				windows: snapshot.windows,
				sessions: snapshot.sessions.filter { $0.sessionId != sessionId },
				alerts: snapshot.alerts,
				observedHostsByVault: snapshot.observedHostsByVault,
				heldBindings: snapshot.heldBindings,
				lockedCacheProjects: snapshot.lockedCacheProjects,
				lockedCacheBytes: snapshot.lockedCacheBytes,
				screenLocked: snapshot.screenLocked,
				updateDraining: snapshot.updateDraining,
				relayThrottled: snapshot.relayThrottled,
				usedPorts: snapshot.usedPorts,
				heldPorts: snapshot.heldPorts
			)
			snapshot = next
			return AgentManageResponse(ok: true, state: next, revokedSessionIds: [sessionId], createdWindowId: nil, error: nil)
		}
	}

	func revokeAllSessions(vaultId: String?) throws(AgentManageError) -> AgentManageResponse {
		lock.withLock {
			let next = AgentManageSnapshot(
				windows: snapshot.windows,
				sessions: vaultId == nil ? [] : snapshot.sessions.filter { $0.vaultId != vaultId },
				alerts: snapshot.alerts,
				observedHostsByVault: snapshot.observedHostsByVault,
				heldBindings: snapshot.heldBindings,
				lockedCacheProjects: snapshot.lockedCacheProjects,
				lockedCacheBytes: snapshot.lockedCacheBytes,
				screenLocked: snapshot.screenLocked,
				updateDraining: snapshot.updateDraining,
				relayThrottled: snapshot.relayThrottled,
				usedPorts: 0,
				heldPorts: 0
			)
			snapshot = next
			return AgentManageResponse(ok: true, state: next, revokedSessionIds: [], createdWindowId: nil, error: nil)
		}
	}

	func invalidateVault(vaultId: String, newGeneration: UInt64) throws(AgentManageError) -> AgentManageResponse {
		lock.withLock {
			invalidatedVaults.append((vaultId, newGeneration))
			return AgentManageResponse(ok: true, state: snapshot, revokedSessionIds: [], createdWindowId: nil, error: nil)
		}
	}

	func releaseHeldBinding(vaultId: String, bindingId: String) throws(AgentManageError) -> AgentManageResponse {
		lock.withLock {
			releasedBindings.append((vaultId, bindingId))
			return AgentManageResponse(ok: true, state: snapshot, revokedSessionIds: [], createdWindowId: nil, error: nil)
		}
	}

	func acknowledgeAlert(_ alertId: String) throws(AgentManageError) -> AgentManageResponse {
		lock.withLock {
			acknowledgedAlerts.append(alertId)
			let updatedAlerts = snapshot.alerts.map { alert in
				alert.alertId == alertId
					? AgentSecurityAlert(
						alertId: alert.alertId,
						timestampMs: alert.timestampMs,
						vaultId: alert.vaultId,
						sessionId: alert.sessionId,
						bindingId: alert.bindingId,
						kind: alert.kind,
						summary: alert.summary,
						holdsBinding: alert.holdsBinding,
						acknowledged: true
					)
					: alert
			}
			let next = AgentManageSnapshot(
				windows: snapshot.windows,
				sessions: snapshot.sessions,
				alerts: updatedAlerts,
				observedHostsByVault: snapshot.observedHostsByVault,
				heldBindings: snapshot.heldBindings,
				lockedCacheProjects: snapshot.lockedCacheProjects,
				lockedCacheBytes: snapshot.lockedCacheBytes,
				screenLocked: snapshot.screenLocked,
				updateDraining: snapshot.updateDraining,
				relayThrottled: snapshot.relayThrottled,
				usedPorts: snapshot.usedPorts,
				heldPorts: snapshot.heldPorts
			)
			snapshot = next
			return AgentManageResponse(ok: true, state: next, revokedSessionIds: [], createdWindowId: nil, error: nil)
		}
	}

	func clearLockedScreenCache(vaultId: String?) throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: lock.withLock { snapshot }, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func beginUpdateDrain() throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: lock.withLock { snapshot }, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func querySessionLog(
		homeDigest: String,
		vaultId: String?,
		sessionId: String?,
		limit: UInt32?
	) throws(AgentManageError) -> [AgentSessionLogEntry] {
		lock.withLock { logEntries }
	}
}

@Suite("Secret hiding classification, credential conversion, and broker UI")
struct BrokerConversionAndUITests {
	private static func secretBytes(_ string: String) -> SecretBytes {
		Array(string.utf8).withUnsafeBytes { SecretBytes(copying: $0) }
	}

	static func sampleSnapshot(vaultId: String) -> AgentManageSnapshot {
		AgentManageSnapshot(
			windows: [
				AgentApprovalWindowSummary(
					windowId: "win-1",
					vaultId: vaultId,
					environmentClass: "development",
					appLabel: "Visual Studio Code",
					agentQualifier: "Claude Code",
					approvedAtMs: 1_700_000_000_000,
					lastUsedAtMs: 1_700_000_060_000,
					idleExpiresAtMs: 1_700_001_860_000,
					hardExpiresAtMs: 1_700_028_800_000
				)
			],
			sessions: [
				AgentActiveSessionSummary(
					sessionId: "sess-1",
					vaultId: vaultId,
					environment: "default",
					environmentClass: "development",
					appLabel: "Visual Studio Code",
					agentQualifier: "Claude Code",
					projectRoot: "/Users/dev/my-app",
					commandLabel: "lpm dev",
					openedAtMs: 1_700_000_005_000,
					lastUsedAtMs: 1_700_000_060_000,
					expiresAtMs: 1_700_043_200_000,
					pgBindingCount: 1,
					httpBindingCount: 1,
					touchedDatabases: ["appdb"],
					bindingUseCounts: ["b-http": 4]
				)
			],
			alerts: [
				AgentSecurityAlert(
					alertId: "alert-1",
					timestampMs: 1_700_000_050_000,
					vaultId: vaultId,
					sessionId: "sess-1",
					bindingId: "b-http",
					kind: "credential_endpoint_mismatch",
					summary: "STRIPE_SECRET_KEY stand-in was sent to evil.example.com and blocked.",
					holdsBinding: true,
					acknowledged: false
				)
			],
			observedHostsByVault: [vaultId: ["api.stripe.com", "api.openai.com"]],
			heldBindings: [vaultId: ["b-http"]],
			lockedCacheProjects: 0,
			lockedCacheBytes: 0,
			screenLocked: false,
			updateDraining: false,
			relayThrottled: false,
			usedPorts: 2,
			heldPorts: 0
		)
	}

	@Test("secret classifier identifies framework public prefixes, setting-shaped values, and review candidates")
	func secretClassifierRules() {
		#expect(VaultSecretClassifier.hasPublicPrefix("NEXT_PUBLIC_API_URL"))
		#expect(VaultSecretClassifier.hasPublicPrefix("VITE_APP_NAME"))
		#expect(VaultSecretClassifier.hasPublicPrefix("react_app_title"))
		#expect(!VaultSecretClassifier.hasPublicPrefix("STRIPE_SECRET_KEY"))

		#expect(VaultSecretClassifier.isSettingShaped("true"))
		#expect(VaultSecretClassifier.isSettingShaped("production"))
		#expect(VaultSecretClassifier.isSettingShaped("3000"))
		#expect(!VaultSecretClassifier.isSettingShaped("sk_live_999888777666555"))

		let suggestions = VaultSecretClassifier.reviewSuggestions(
			environment: "default",
			values: [
				"NEXT_PUBLIC_URL": "https://example.com",
				"NODE_ENV": "development",
				"PORT": "3000",
				"STRIPE_SECRET_KEY": "sk_live_secret123",
				"SCHEMA_HINT": "custom-endpoint",
			],
			existingPublic: [],
			brokeredKeys: ["STRIPE_SECRET_KEY"],
			schemaPublicHints: ["SCHEMA_HINT"]
		)
		#expect(suggestions.map(\.key) == ["NODE_ENV", "PORT", "SCHEMA_HINT"])
	}

	@Test("PostgreSQL credential parser covers URI, JDBC, keyword-value, IPv6, Neon, Supabase, ambiguity, and aliases")
	func postgresParserCoverage() throws {
		let supabasePooler = try #require(PostgresCredentialParser.parse(
			"postgresql://postgres.projref123:s3cr3t%21@aws-0-us-east-1.pooler.supabase.com:6543/postgres?pgbouncer=true&sslmode=require"
		))
		#expect(supabasePooler.provider == .supabase)
		#expect(supabasePooler.connectionMode == .transactionPooler)
		#expect(supabasePooler.trustPreset == .providerPreset(preset: .supabaseRoot2021))
		#expect(supabasePooler.password == "s3cr3t!")
		#expect(supabasePooler.isSuperuserRole)
		#expect(supabasePooler.ambiguousCharacters.isEmpty)
		#expect(supabasePooler.supabaseProjectRef == "projref123")
		#expect(supabasePooler.hiddenDisplayForm.contains(":[hidden]@"))

		let supabaseDirect = "postgresql://postgres:s3cr3t%21@db.projref123.supabase.co:5432/postgres"
		let aliases = PostgresCredentialParser.findCredentialGroupAliases(
			primaryKey: "DATABASE_URL",
			primary: supabasePooler,
			values: [
				"DATABASE_URL": "postgresql://postgres.projref123:s3cr3t%21@aws-0-us-east-1.pooler.supabase.com:6543/postgres?pgbouncer=true",
				"DIRECT_URL": supabaseDirect,
				"DB_PASSWORD": "s3cr3t!",
				"OTHER_DB": "postgresql://other:different@db.other.example:5432/app",
			]
		)
		#expect(aliases.contains("DATABASE_URL"))
		#expect(aliases.contains("DB_PASSWORD"))

		let neon = try #require(PostgresCredentialParser.parse(
			"postgresql://appuser:pw@ep-cool-pooler.us-east-2.aws.neon.tech/neondb?options=endpoint%3Dep-cool"
		))
		#expect(neon.provider == .neon)
		#expect(neon.connectionMode == .transactionPooler)
		#expect(neon.neonEndpointId == "ep-cool")
		#expect(!neon.isSuperuserRole)

		let jdbc = try #require(PostgresCredentialParser.parse(
			"jdbc:postgresql://appuser:pass@[::1]:5433/mydb?sslmode=disable"
		))
		#expect(jdbc.rawForm == .jdbc)
		#expect(jdbc.host == "::1")
		#expect(jdbc.port == 5433)
		#expect(jdbc.provider == .local)

		let kv = try #require(PostgresCredentialParser.parse(
			"host=db.internal port=5432 user=svc password='my secret' dbname=orders"
		))
		#expect(kv.rawForm == .keywordValue)
		#expect(kv.password == "my secret")

		let ambiguous = try #require(PostgresCredentialParser.parse(
			"postgresql://app:p@ss#word@db.example.com:5432/app"
		))
		#expect(ambiguous.ambiguousCharacters.contains("@"))
		#expect(ambiguous.ambiguousCharacters.contains("#"))
	}

	@Test("API key provider catalog covers v1 presets, admin-class flags, and kept-in-process warnings")
	func apiKeyCatalogDetection() {
		#expect(ApiKeyProviderCatalog.presets.count == 20)
		#expect(ApiKeyProviderCatalog.detect(keyName: "STRIPE_SECRET_KEY", value: "sk_live_abc")?.id == "stripe")
		#expect(ApiKeyProviderCatalog.detect(keyName: "OPENAI_ADMIN_KEY", value: "sk-admin-xyz")?.isAdminClass == true)
		#expect(ApiKeyProviderCatalog.detect(keyName: "ANTHROPIC_API_KEY", value: "sk-ant-api03-xyz")?.id == "anthropic")
		#expect(ApiKeyProviderCatalog.detect(keyName: "SUPABASE_SECRET_KEY", value: "sb_secret_xyz")?.id == "supabase-secret")
		#expect(ApiKeyProviderCatalog.detect(keyName: "SUPABASE_SERVICE_ROLE_KEY", value: "eyJabc")?.id == "supabase-legacy")

		let webhook = ApiKeyProviderCatalog.detect(keyName: "STRIPE_WEBHOOK_SECRET", value: "whsec_123")
		#expect(webhook?.recommendedInProcess == true)

		let sbp = ApiKeyProviderCatalog.detect(keyName: "SUPABASE_ACCESS_TOKEN", value: "sbp_123")
		#expect(sbp?.recommendedInProcess == true)
	}

	@Test("env file comment cleaner replaces assignments with comments, never writes live hidden values, and undoes cleanly")
	func envFileCommentCleanupAndUndo() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-env-cleaner-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let envFile = dir.appendingPathComponent(".env.local")
		let original = """
		# Existing comment
		DATABASE_URL=postgresql://postgres:secret@db.example.com:5432/app
		export DIRECT_URL=postgresql://postgres:secret@db.example.com:5432/app
		PUBLIC_TITLE=hello
		"""
		try original.write(to: envFile, atomically: true, encoding: .utf8)

		let matches = EnvFileCommentCleaner.scan(
			projectFolder: dir,
			keysAndHiddenForms: [
				"DATABASE_URL": "postgresql://postgres:[hidden]@db.example.com:5432/app",
				"DIRECT_URL": "postgresql://postgres:[hidden]@db.example.com:5432/app",
			]
		)
		#expect(matches.count == 2)

		let snapshot = try EnvFileCommentCleaner.apply(matches)
		let updated = try String(contentsOf: envFile, encoding: .utf8)
		#expect(updated.contains("# DATABASE_URL is hidden by LPM Vault: postgresql://postgres:[hidden]@db.example.com:5432/app"))
		#expect(updated.contains("# DIRECT_URL is hidden by LPM Vault: postgresql://postgres:[hidden]@db.example.com:5432/app"))
		#expect(!updated.contains("\nDATABASE_URL="))
		#expect(updated.contains("PUBLIC_TITLE=hello"))

		try EnvFileCommentCleaner.undo(snapshot)
		let restored = try String(contentsOf: envFile, encoding: .utf8)
		#expect(restored == original)
	}

	@Test("new VaultSettings defaults enable hiding on new projects and keep Mac trusted certs opt-in")
	@MainActor
	func newVaultSettingsDefaults() throws {
		let defaults = try isolatedDefaults()
		let settings = VaultSettings(defaults: defaults)
		#expect(settings.newProjectsHideSecretsFromAgents == true)
		#expect(settings.useMacTrustedCertificates == false)

		settings.newProjectsHideSecretsFromAgents = false
		settings.useMacTrustedCertificates = true
		let reloaded = VaultSettings(defaults: defaults)
		#expect(reloaded.newProjectsHideSecretsFromAgents == false)
		#expect(reloaded.useMacTrustedCertificates == true)
	}

	@Test("VaultStore manages hiding, public batches, Level-3 bindings, protected reveal rules, and Touch ID browser pairing")
	@MainActor
	func storeProtectionAndBrokerLifecycle() async throws {
		let defaults = try isolatedDefaults()
		let sharedBackend = InMemoryKeychainBackend()
		let brokerBackend = TestBrokerKeychainBackend()
		let serviceName = "dev.lpm.vault.v3-test.\(UUID().uuidString)"
		let service = KeychainService(
			testingService: serviceName,
			backend: sharedBackend,
			brokerBackend: brokerBackend
		)
		let project = VaultProject(
			id: "proj-v3",
			name: "V3 App",
			path: "",
			environments: [
				"default": [
					"DATABASE_URL": "postgresql://app:pw@db.example.com:5432/app",
					"STRIPE_SECRET_KEY": "sk_live_1234567890",
					"NODE_ENV": "development",
				]
			]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)

		let biometrics = MockBiometricService()
		let settings = VaultSettings(defaults: defaults)
		settings.valueApproval = .afterFiveMinutes
		let store = VaultStore(
			keychainService: service,
			biometricService: biometrics,
			apiService: MockAPIService(),
			preferences: defaults,
			settings: settings
		)
		let spyAgent = SpyAgentManager(snapshot: Self.sampleSnapshot(vaultId: project.id))
		store.agentManageClient = spyAgent
		store.isUnlocked = true
		store.projects = [project]
		store.selectedProjectId = project.id

		// Turning hiding on asks no extra Touch ID and initializes public setting-shaped keys.
		let enableResult = await store.setProjectHidingEnabled(true, for: project)
		guard case .success = enableResult else {
			Issue.record("Expected enableProtection to succeed: \(enableResult)")
			return
		}
		#expect(store.isProjectProtected(project.id))
		#expect(store.protectionBadge(for: "NODE_ENV", in: "default", projectId: project.id) == .publicValue)
		#expect(store.protectionBadge(for: "STRIPE_SECRET_KEY", in: "default", projectId: project.id) == .hidden)
		// Protected project reveals inside unlocked Vault ask no extra Touch ID.
		#expect(!store.valueAccess.needsApproval)

		// Batch mark public & return to hidden.
		_ = await store.setKeysPublic(["STRIPE_SECRET_KEY"], in: "default", for: project)
		#expect(store.protectionBadge(for: "STRIPE_SECRET_KEY", in: "default", projectId: project.id) == .publicValue)
		_ = await store.setKeyHidden("STRIPE_SECRET_KEY", in: "default", for: project)
		#expect(store.protectionBadge(for: "STRIPE_SECRET_KEY", in: "default", projectId: project.id) == .hidden)

		// Convert STRIPE_SECRET_KEY to Level-3 HTTP binding.
		let httpBinding = ProjectBindingsRecord.BindingRecord(
			id: "b-stripe",
			generation: 1,
			environment: "default",
			key: "STRIPE_SECRET_KEY",
			label: "Stripe",
			hiddenForm: "sk_live_lpm*** → api.stripe.com",
			placeholderShape: "sk_live_lpm",
			credentialGroup: nil,
			state: .active,
			policy: .init(),
			spec: .http(.init(
				hosts: ["api.stripe.com"],
				placements: [.authorizationBearer],
				presetId: "stripe",
				placeholder: .prefixed(prefix: "sk_live_lpm", charset: .alphanumeric, length: 48)
			))
		)
		let convertResult = await store.convertToBrokered(VaultBrokerConversionRequest(
			vaultId: project.id,
			projectLabel: project.name,
			bindings: [httpBinding],
			secrets: [.init(bindingId: "b-stripe", secret: Self.secretBytes("sk_live_1234567890"))],
			purgeValues: [Self.secretBytes("sk_live_1234567890")]
		))
		guard case .success = convertResult else {
			Issue.record("Expected convertToBrokered to succeed: \(convertResult)")
			return
		}
		#expect(store.protectionBadge(for: "STRIPE_SECRET_KEY", in: "default", projectId: project.id) == .throughLPM)

		// Turning hiding off refuses while Level-3 bindings exist.
		let disableWhileBound = await store.setProjectHidingEnabled(false, for: project)
		if case .success = disableWhileBound {
			Issue.record("Expected disableProtection to refuse while brokered bindings exist")
		}

		// Widening an existing binding succeeds without extra Touch ID.
		var widened = try #require(store.binding(for: "STRIPE_SECRET_KEY", in: "default", projectId: project.id))
		if case .http(var http) = widened.spec {
			http.hosts = ["api.stripe.com", "files.stripe.com"]
			widened.spec = ProjectBindingsRecord.BindingKind.http(http)
		}
		let updateResult = await store.updateBrokeredBinding(widened, for: project)
		guard case .success(let updatedRecord) = updateResult else {
			Issue.record("Expected updateBrokeredBinding to succeed: \(updateResult)")
			return
		}
		if case .http(let http)? = updatedRecord.bindings.first?.spec {
			#expect(http.hosts == ["api.stripe.com", "files.stripe.com"])
		} else {
			Issue.record("Expected updated HTTP binding")
		}

		// Removing last binding lets hiding be turned off cleanly.
		_ = await store.removeBrokeredBinding(vaultId: project.id, bindingId: "b-stripe")
		#expect(store.brokerBindings(for: project.id).isEmpty)
		let disableAfterRemove = await store.setProjectHidingEnabled(false, for: project)
		guard case .success = disableAfterRemove else {
			Issue.record("Expected disableProtection to succeed once bindings are removed: \(disableAfterRemove)")
			return
		}
		#expect(!store.isProjectProtected(project.id))

		// Browser pairing ALWAYS requires Touch ID: denied fails, approved writes allowance.
		biometrics.shouldSucceed = false
		let deniedPairing = await store.authorizeAndWriteBrowserPairingAllowance(
			code: "PAIR-1234", principal: "user-1", origin: "https://lpm.dev"
		)
		if case .success = deniedPairing {
			Issue.record("Expected browser pairing to fail when Touch ID is cancelled")
		}
		biometrics.shouldSucceed = true
		let approvedPairing = await store.authorizeAndWriteBrowserPairingAllowance(
			code: "PAIR-1234", principal: "user-1", origin: "https://lpm.dev"
		)
		guard case .success = approvedPairing else {
			Issue.record("Expected browser pairing to succeed after Touch ID: \(approvedPairing)")
			return
		}

		// Agent manage state, alert acknowledge, window & session revocation.
		await store.refreshAgentState()
		#expect(store.hasActiveAgentActivity)
		#expect(store.unacknowledgedAlerts(for: project.id).count == 1)
		await store.acknowledgeAgentAlert("alert-1")
		#expect(store.unacknowledgedAlerts(for: project.id).isEmpty)
		await store.revokeAgentSession("sess-1")
		await store.revokeAgentWindow("win-1")
		#expect(!store.hasActiveAgentActivity)
	}
}

extension SheetInteractionTests {
	@Suite("Broker and protection UI, rendered")
	@MainActor
	struct BrokerUIInteractionTests {
		@Test("protection badges, Sessions sheet, conversion sheet, and onboarding sheet render cleanly")
		func v3ViewsRender() async throws {
			let defaults = try isolatedDefaults()
			let store = VaultStore(
				keychainService: MockKeychainService(),
				biometricService: MockBiometricService(),
				apiService: MockAPIService(),
				preferences: defaults,
				settings: VaultSettings(defaults: defaults)
			)
			let project = VaultProject(
				id: "proj-ui",
				name: "UI App",
				path: "",
				environments: ["default": ["STRIPE_SECRET_KEY": "sk_live_testvalue"]]
			)
			store.isUnlocked = true
			store.projects = [project]
			store.selectedProjectId = project.id
			store.agentManageClient = SpyAgentManager(snapshot: BrokerConversionAndUITests.sampleSnapshot(vaultId: project.id))
			await store.refreshAgentState()

			let sessionsHost = SheetTestHost(VaultSessionsSheet(store: store), size: NSSize(width: 700, height: 580))
			try await sessionsHost.settle()
			#expect(try await sessionsHost.waitForText("Active Sessions & Approvals"))
			sessionsHost.window.close()

			let conversionHost = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "default", key: "STRIPE_SECRET_KEY")
				),
				size: NSSize(width: 580, height: 600)
			)
			try await conversionHost.settle()
			#expect(try await conversionHost.waitForText("Send STRIPE_SECRET_KEY through LPM"))
			conversionHost.window.close()

			let onboardingHost = SheetTestHost(AgentOnboardingSheet(store: store), size: NSSize(width: 500, height: 360))
			try await onboardingHost.settle()
			#expect(try await onboardingHost.waitForText("Enable LPM Vault Agent"))
			onboardingHost.window.close()
		}
	}
}
