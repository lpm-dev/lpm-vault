import AppKit
import Foundation
import Security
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
	func secretClassifierFlagsFrameworkPrefixesAndSettingValuesWithoutExposingSecrets() {
		#expect(VaultSecretClassifier.hasPublicPrefix("NEXT_PUBLIC_API_URL"))
		#expect(VaultSecretClassifier.hasPublicPrefix("VITE_APP_NAME"))
		#expect(VaultSecretClassifier.hasPublicPrefix("react_app_title"))
		#expect(!VaultSecretClassifier.hasPublicPrefix("STRIPE_SECRET_KEY"))

		#expect(VaultSecretClassifier.isSettingShaped("true"))
		#expect(VaultSecretClassifier.isSettingShaped("production"))
		#expect(VaultSecretClassifier.isSettingShaped("3000"))
		#expect(!VaultSecretClassifier.isSettingShaped("sk_" + "live_999888777666555"))

		let suggestions = VaultSecretClassifier.reviewSuggestions(
			environment: "default",
			values: [
				"NEXT_PUBLIC_URL": "https://example.com",
				"NODE_ENV": "development",
				"PORT": "3000",
				"STRIPE_SECRET_KEY": "sk_" + "live_secret123",
				"SCHEMA_HINT": "custom-endpoint",
			],
			existingPublic: [],
			brokeredKeys: ["STRIPE_SECRET_KEY"],
			schemaPublicHints: ["SCHEMA_HINT"]
		)
		#expect(suggestions.map(\.key) == ["NODE_ENV", "PORT", "SCHEMA_HINT"])
	}

	@Test("PostgreSQL credential parser covers URI, JDBC, keyword-value, IPv6, Neon, Supabase, ambiguity, discrete groups, and strict rejection")
	func postgresParserHandlesAllFormatsDiscreteGroupsAndRejectsUnsafeInputs() throws {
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
		let aliases = PostgresCredentialParser.findCredentialGroupAliasesAcrossEnvironments(
			primaryEnvironment: "default",
			primaryKey: "DATABASE_URL",
			primary: supabasePooler,
			environments: [
				"default": [
					"DATABASE_URL": "postgresql://postgres.projref123:s3cr3t%21@aws-0-us-east-1.pooler.supabase.com:6543/postgres?pgbouncer=true",
					"DIRECT_URL": supabaseDirect,
					"DB_HOST": "db.projref123.supabase.co",
					"DB_PORT": "5432",
					"DB_USER": "postgres",
					"DB_NAME": "postgres",
					"DB_PASSWORD": "s3cr3t!",
					"SMTP_PASSWORD": "s3cr3t!",
					"OTHER_DB": "postgresql://other:different@db.other.example:5432/app",
				],
				"staging": [
					"STAGING_DIRECT_URL": supabaseDirect,
				],
			]
		)
		let bindingKeys = aliases.filter(\.createsBinding).map { "\($0.environment):\($0.key)" }
		#expect(bindingKeys.contains("default:DATABASE_URL"))
		#expect(bindingKeys.contains("default:DIRECT_URL"))
		#expect(bindingKeys.contains("staging:STAGING_DIRECT_URL"))
		let discreteMatch = try #require(aliases.first(where: { $0.key == "DB_PASSWORD" }))
		#expect(discreteMatch.createsBinding == true)
		#expect(discreteMatch.discreteKeys?.hostKey == "DB_HOST")
		#expect(discreteMatch.discreteKeys?.databaseKey == "DB_NAME")
		// Unrelated non-PostgreSQL password key with same value is never touched.
		#expect(!aliases.contains(where: { $0.key == "SMTP_PASSWORD" }))
		#expect(!supabasePooler.credentialGroupKey.contains(":"))

		let neon = try #require(PostgresCredentialParser.parse(
			"postgresql://appuser:pw@ep-cool-pooler.us-east-2.aws.neon.tech/neondb?options=endpoint%3Dep-cool%20-c%20search_path%3Dpublic&sslmode=require&channel_binding=require"
		))
		let neonDirect = try #require(PostgresCredentialParser.parse(
			"postgresql://appuser:pw@ep-cool.us-east-2.aws.neon.tech/neondb?sslmode=require"
		))
		#expect(neon.provider == .neon)
		#expect(neon.connectionMode == .transactionPooler)
		#expect(neon.neonEndpointId == "ep-cool")
		#expect(neon.routingOptions == "endpoint=ep-cool")
		#expect(neon.credentialGroupKey == neonDirect.credentialGroupKey)
		#expect(neon.requireChannelBinding == true)
		#expect(neon.keptParameters["sslmode"] == nil)
		#expect(neon.keptParameters["options"] == nil)
		#expect(neon.keptParameters["channel_binding"] == nil)
		#expect(!neon.isSuperuserRole)

		let withRootCert = try #require(PostgresCredentialParser.parse(
			"postgresql://app:pw@db.corp.example:5432/app?sslmode=verify-full&sslrootcert=/etc/ssl/corp-ca.pem"
		))
		#expect(withRootCert.sslRootCertPath == "/etc/ssl/corp-ca.pem")

		let jdbc = try #require(PostgresCredentialParser.parse(
			"jdbc:postgresql://[::1]:5433/mydb?user=appuser&password=pass&sslmode=disable"
		))
		#expect(jdbc.rawForm == .jdbc)
		#expect(jdbc.host == "::1")
		#expect(jdbc.port == 5433)
		#expect(jdbc.provider == .local)
		#expect(jdbc.plaintextLoopback == true)

		let kv = try #require(PostgresCredentialParser.parse(
			"host = db.internal port = 5432 user = svc password = 'my secret' dbname = orders"
		))
		#expect(kv.rawForm == .keywordValue)
		#expect(kv.password == "my secret")

		// Reject multi-host, query host override, socket paths, unsupported require_auth,
		// spoofed loopback suffix with sslmode=disable, invalid port, and remote sslmode=disable.
		#expect(PostgresCredentialParser.parse("postgresql://u:p@h1:5432,h2:5432/db") == nil)
		#expect(PostgresCredentialParser.parse("postgresql://u:p@good.host:5432/db?host=evil.host") == nil)
		#expect(PostgresCredentialParser.parse("postgresql://u:p@/var/run/postgresql/db") == nil)
		#expect(PostgresCredentialParser.parse("postgresql://u:p@good.host:5432/db?require_auth=md5") == nil)
		#expect(PostgresCredentialParser.parse("postgresql://u:p@127.0.0.1.attacker.example:5432/db?sslmode=disable") == nil)
		#expect(PostgresCredentialParser.parse("postgresql://u:p@good.host:0/db") == nil)
		#expect(PostgresCredentialParser.parse("postgresql://u:p@remote.example.com:5432/db?sslmode=disable") == nil)

		let ambiguous = try #require(PostgresCredentialParser.parse(
			"postgresql://app:p@ss#word@db.example.com:5432/app"
		))
		#expect(ambiguous.ambiguousCharacters.contains("@"))
		#expect(ambiguous.ambiguousCharacters.contains("#"))
	}

	@Test("BrokerConversionSheet resolves Supabase, RDS, custom CA, and system TLS trust accurately")
	@MainActor
	func brokerConversionSheetResolvesPostgresTrustChoices() {
		#expect(
			BrokerConversionSheet.resolvePostgresTrust(choice: ProjectBindingsRecord.PgTrustPreset.supabaseRoot2021.rawValue)
				== .providerPreset(preset: .supabaseRoot2021)
		)
		#expect(
			BrokerConversionSheet.resolvePostgresTrust(choice: ProjectBindingsRecord.PgTrustPreset.rdsGlobalBundle.rawValue)
				== .providerPreset(preset: .rdsGlobalBundle)
		)
		#expect(
			BrokerConversionSheet.resolvePostgresTrust(choice: "system") == .bundledRoots
		)
		let pem = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----"
		#expect(BrokerConversionSheet.isValidCustomCaPem(pem))
		#expect(!BrokerConversionSheet.isValidCustomCaPem("not a pem"))
		#expect(
			BrokerConversionSheet.resolvePostgresTrust(choice: "custom-ca", customCaPem: pem)
				== .customCa(caPem: pem)
		)
		let longHosts = (0..<30).map { "api\($0).example.com" }
		let hidden = BrokerConversionSheet.makeHttpHiddenForm(prefix: "lpm_", hosts: longHosts)
		#expect(hidden.utf8.count <= 256)
		#expect(!hidden.contains("\n"))
	}

	@Test("Stripe test, live, and restricted keys preserve their mode prefix in stand-ins")
	func stripeModeAndRestrictedKeyStandInPrefixes() throws {
		let cases: [(key: String, value: String, expectedPrefix: String, expectedPreview: String)] = [
			("STRIPE_SECRET_KEY", "sk_" + "test_51fakekey0123456789abcdef", "sk_test_", "sk_test_lpm"),
			("STRIPE_SECRET_KEY", "sk_" + "live_51fakekey0123456789abcdef", "sk_live_", "sk_live_lpm"),
			("STRIPE_RESTRICTED_KEY", "rk_" + "test_51fakekey0123456789abcdef", "rk_test_", "rk_test_lpm"),
			("STRIPE_RESTRICTED_KEY", "rk_" + "live_51fakekey0123456789abcdef", "rk_live_", "rk_live_lpm"),
			("CLERK_SECRET_KEY", "sk_" + "test_clerkfake0123456789abcdef", "sk_test_", "sk_test_lpm"),
			("GITHUB_TOKEN", "github_pat_" + "11fake0123456789abcdef", "github_pat_", "github_pat_lpm"),
			("SENTRY_AUTH_TOKEN", "sntryu_" + "fake0123456789abcdef012345", "sntryu_", "sntryu_lpm"),
		]
		let vaultId = "0123456789abcdef0123456789abcdef"
		for sample in cases {
			let detected = try #require(ApiKeyProviderCatalog.detect(keyName: sample.key, value: sample.value))
			#expect(detected.placeholderPreviewPrefix == sample.expectedPreview)
			guard case .prefixed(let prefix, _, _) = detected.placeholder else {
				Issue.record("Expected prefixed placeholder for \(sample.key)")
				continue
			}
			#expect(prefix == sample.expectedPrefix)
			let record = ProjectBindingsRecord(
				vaultId: vaultId,
				generation: 1,
				projectLabel: "Prefix Validation",
				bindings: [
					.init(
						id: "b-\(sample.expectedPrefix.replacingOccurrences(of: "_", with: "-"))",
						generation: 1,
						environment: "default",
						key: sample.key,
						label: detected.displayName,
						hiddenForm: "\(detected.placeholderPreviewPrefix)***",
						placeholderShape: detected.placeholderPreviewPrefix,
						credentialGroup: nil,
						state: .active,
						policy: .init(),
						spec: .http(.init(
							hosts: detected.defaultHosts,
							placements: detected.defaultPlacements,
							pathPolicy: detected.defaultPathPolicy,
							presetId: detected.rustPresetId,
							placeholder: detected.validatedPlaceholder(),
							isAdminClass: detected.isAdminClass
						))
					)
				]
			)
			let validated = try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: try record.encoded())
			#expect(!validated.mirrorBytes.isEmpty)
		}
	}

	@Test("switching away from a detected preset to Custom resets the placeholder prefix and preset defaults")
	func switchingFromDetectedPresetToCustomClearsPreviousPresetPrefixAndHosts() throws {
		let testStripeKey = "sk_" + "test_51fakekey0123456789abcdef"
		let initial = BrokerConversionSheet.PresetFormState(
			hostsText: "",
			customPlaceholderPrefix: BrokerConversionSheet.defaultCustomPlaceholderPrefix,
			pathPrefix: "",
			previousAppliedPresetId: nil,
			previousAppliedHostsText: nil,
			previousAppliedPathPrefix: nil
		)

		let (afterStripe, stripePreset) = BrokerConversionSheet.transitionPresetFormState(
			initial,
			to: "stripe",
			rawValue: testStripeKey,
			environmentValues: [:]
		)
		#expect(stripePreset?.id == "stripe")
		#expect(afterStripe.hostsText == "api.stripe.com")
		#expect(afterStripe.customPlaceholderPrefix == "sk_test_")

		let stripeResolved = BrokerConversionSheet.resolveApiKeyPlaceholder(
			preset: stripePreset,
			rawValue: testStripeKey,
			customPrefix: afterStripe.customPlaceholderPrefix
		)
		#expect(stripeResolved.previewPrefix == "sk_test_lpm")
		#expect(stripeResolved.placeholder == .prefixed(prefix: "sk_test_", charset: .alphanumeric, length: 48))

		// Switching to Custom clears the Stripe prefix and default host instead of retaining `sk_live_` / `sk_test_`.
		let (afterCustom, customPreset) = BrokerConversionSheet.transitionPresetFormState(
			afterStripe,
			to: "custom",
			rawValue: testStripeKey,
			environmentValues: [:]
		)
		#expect(customPreset == nil)
		#expect(afterCustom.customPlaceholderPrefix == "lpm_")
		#expect(afterCustom.hostsText.isEmpty)

		let customResolved = BrokerConversionSheet.resolveApiKeyPlaceholder(
			preset: customPreset,
			rawValue: testStripeKey,
			customPrefix: afterCustom.customPlaceholderPrefix
		)
		#expect(customResolved.previewPrefix == "lpm_lpm")
		#expect(customResolved.placeholder == .prefixed(prefix: "lpm_", charset: .alphanumeric, length: 48))

		// If the user already typed a fixture host before switching to Custom, keep the typed host while resetting the prefix.
		var editedStripe = afterStripe
		editedStripe.hostsText = "stripe-fixture.test"
		let (afterCustomPreservingHost, _) = BrokerConversionSheet.transitionPresetFormState(
			editedStripe,
			to: "custom",
			rawValue: testStripeKey,
			environmentValues: [:]
		)
		#expect(afterCustomPreservingHost.hostsText == "stripe-fixture.test")
		#expect(afterCustomPreservingHost.customPlaceholderPrefix == "lpm_")
	}

	@Test("every API key preset and parsed PostgreSQL binding passes vendored Rust validateBindings")
	func allApiPresetsAndParsedPostgresValidateThroughRustEngine() throws {
		let vaultId = "0123456789abcdef0123456789abcdef"
		#expect(ApiKeyProviderCatalog.presets.count == 21)

		for preset in ApiKeyProviderCatalog.presets {
			let hosts: [String]
			if preset.requiresTenantHost {
				switch preset.id {
				case "supabase-secret", "supabase-legacy": hosts = ["projref123.supabase.co"]
				case "upstash": hosts = ["my-redis.upstash.io"]
				case "turso": hosts = ["mydb-org.turso.io"]
				case "algolia": hosts = ["myapp-dsn.algolia.net"]
				default: hosts = ["tenant.example.com"]
				}
			} else {
				hosts = preset.defaultHosts
			}
			let httpBinding = ProjectBindingsRecord.BindingRecord(
				id: "preset-\(preset.id)",
				generation: 1,
				environment: "default",
				key: "TEST_KEY",
				label: preset.displayName,
				hiddenForm: "\(preset.placeholderPreviewPrefix)***",
				placeholderShape: preset.placeholderPreviewPrefix,
				credentialGroup: nil,
				state: .active,
				policy: .init(),
				spec: .http(.init(
					hosts: hosts,
					placements: preset.defaultPlacements,
					pathPolicy: preset.defaultPathPolicy,
					presetId: preset.rustPresetId,
					placeholder: preset.validatedPlaceholder(),
					isAdminClass: preset.isAdminClass
				))
			)
			let record = ProjectBindingsRecord(
				vaultId: vaultId,
				generation: 1,
				projectLabel: "Preset Validation",
				bindings: [httpBinding]
			)
			let raw = try record.encoded()
			let validated = try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: raw)
			#expect(!validated.mirrorBytes.isEmpty)
		}

		// Validate parsed Supabase, Neon, RDS, and local loopback PG bindings through Rust FFI.
		let pgSamples = [
			"postgresql://postgres.projref123:pw@aws-0-us-east-1.pooler.supabase.com:6543/postgres?pgbouncer=true&sslmode=require",
			"postgresql://appuser:pw@ep-cool-pooler.us-east-2.aws.neon.tech/neondb?options=endpoint%3Dep-cool&sslmode=require&channel_binding=require",
			"postgresql://app:pw@mydb.abc123.us-east-1.rds.amazonaws.com:5432/app?sslmode=verify-full",
			"postgresql://app:pw@127.0.0.1:5432/app?sslmode=disable",
		]
		for (idx, url) in pgSamples.enumerated() {
			let pg = try #require(PostgresCredentialParser.parse(url))
			let pgBinding = ProjectBindingsRecord.BindingRecord(
				id: "pg-\(idx)",
				generation: 1,
				environment: "default",
				key: "DATABASE_URL",
				label: pg.targetLabel,
				hiddenForm: pg.hiddenDisplayForm,
				placeholderShape: "postgresql-stand-in",
				credentialGroup: pg.credentialGroupKey,
				state: .active,
				policy: .init(),
				spec: .postgresql(.init(
					host: pg.host,
					port: pg.port,
					database: pg.database,
					user: pg.username,
					provider: pg.provider,
					mode: pg.connectionMode,
					urlSyntax: .uri,
					keptParams: pg.keptParameters,
					upstreamAuth: pg.upstreamAuth,
					requireChannelBinding: pg.requireChannelBinding,
					requireAuth: pg.requireAuth,
					plaintextLoopback: pg.plaintextLoopback,
					trust: pg.trustPreset,
					routingOptions: pg.routingOptions
				))
			)
			let record = ProjectBindingsRecord(
				vaultId: vaultId,
				generation: 1,
				projectLabel: "PG Validation",
				bindings: [pgBinding]
			)
			let raw = try record.encoded()
			let validated = try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: raw)
			#expect(!validated.mirrorBytes.isEmpty)
		}
	}

	@Test("API key provider catalog rejects non-secret URLs/SIDs, prefers API tenant URLs, and flags lookalike/spoofed hosts")
	func apiKeyCatalogDetectsPresetsInfersSafeTenantHostsAndFlagsSpoofs() {
		#expect(ApiKeyProviderCatalog.presets.count == 21)
		#expect(ApiKeyProviderCatalog.detect(keyName: "STRIPE_SECRET_KEY", value: "sk_" + "live_abc")?.id == "stripe")
		#expect(ApiKeyProviderCatalog.detect(keyName: "OPENAI_ADMIN_KEY", value: "sk-admin-xyz")?.isAdminClass == true)
		#expect(ApiKeyProviderCatalog.detect(keyName: "ANTHROPIC_API_KEY", value: "sk-ant-api03-xyz")?.id == "anthropic")
		#expect(ApiKeyProviderCatalog.detect(keyName: "CLERK_SECRET_KEY", value: "sk_" + "test_clerk123")?.id == "clerk")
		#expect(ApiKeyProviderCatalog.detect(keyName: "SUPABASE_SECRET_KEY", value: "sb_secret_xyz")?.id == "supabase-secret")
		#expect(ApiKeyProviderCatalog.detect(keyName: "SUPABASE_SERVICE_ROLE_KEY", value: "eyJabc")?.id == "supabase-legacy")
		#expect(ApiKeyProviderCatalog.detect(keyName: "TWILIO_API_KEY_SID", value: "SK" + "0123456789abcdef0123456789abcdef") == nil)
		#expect(ApiKeyProviderCatalog.detect(keyName: "UPSTASH_REDIS_REST_URL", value: "https://my-redis.upstash.io") == nil)
		#expect(ApiKeyProviderCatalog.detect(keyName: "VERCEL_URL", value: "my-app.vercel.app") == nil)
		#expect(ApiKeyProviderCatalog.detect(keyName: "ALGOLIA_APP_ID", value: "APP123456") == nil)
		#expect(ApiKeyProviderCatalog.lookalikeWarning(forHosts: ["api.strlpe.com"]) != nil)
		#expect(ApiKeyProviderCatalog.lookalikeWarning(forHosts: ["api.stripe.com.evil.example"]) != nil)
		#expect(ApiKeyProviderCatalog.lookalikeWarning(forHosts: ["api.stripe.com"]) == nil)

		// Supabase tenant host inference prefers API URL over DB URL and rejects multi-label hosts.
		let inferredSupabase = ApiKeyProviderCatalog.inferTenantHost(
			presetId: "supabase-secret",
			environmentValues: [
				"SUPABASE_DB_URL": "postgresql://postgres:pw@db.projref123.supabase.co:5432/postgres",
				"NEXT_PUBLIC_SUPABASE_URL": "https://projref123.supabase.co",
			]
		)
		#expect(inferredSupabase == "projref123.supabase.co")
		let rejectedMultiLabel = ApiKeyProviderCatalog.inferTenantHost(
			presetId: "supabase-secret",
			environmentValues: ["SUPABASE_URL": "https://db.projref123.supabase.co"]
		)
		#expect(rejectedMultiLabel == nil)

		let prisma = ApiKeyProviderCatalog.detect(keyName: "DATABASE_URL", value: "prisma+postgres://accelerate.prisma-data.net/?api_key=abc123")
		#expect(prisma?.recommendedInProcess == true)

		let webhook = ApiKeyProviderCatalog.detect(keyName: "STRIPE_WEBHOOK_SECRET", value: "whsec_123")
		#expect(webhook?.recommendedInProcess == true)

		let sbp = ApiKeyProviderCatalog.detect(keyName: "SUPABASE_ACCESS_TOKEN", value: "sbp_123")
		#expect(sbp?.recommendedInProcess == true)
	}

	@Test("env file comment cleaner avoids false positives on short passwords and keeps unterminated quotes single-line")
	func envFileCommentCleanupIgnoresShortNonSecretMatchesAndHandlesUnterminatedQuotes() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-env-cleaner-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let envFile = dir.appendingPathComponent(".env.local")
		let templateFile = dir.appendingPathComponent(".env.example")
		let original = """
		# Existing comment
		DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:5432/app
		POSTGRES_USER=postgres
		POSTGRES_DB=postgres
		BROKEN_QUOTE="unterminated
		OTHER_KEY=keep_me
		export DIRECT_URL="postgresql://postgres:postgres@127.0.0.1:5432/app"
		ROTATED_DB=postgresql://postgres:differentpw@127.0.0.1:5432/app
		PUBLIC_TITLE=hello
		"""
		try original.write(to: envFile, atomically: true, encoding: .utf8)
		try "DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:5432/app\n".write(
			to: templateFile, atomically: true, encoding: .utf8
		)

		let matches = EnvFileCommentCleaner.scan(
			projectFolder: dir,
			keysAndHiddenForms: [
				"DATABASE_URL": "postgresql://postgres:[hidden]@127.0.0.1:5432/app",
				"DIRECT_URL": "postgresql://postgres:[hidden]@127.0.0.1:5432/app",
				"ROTATED_DB": "postgresql://postgres:[hidden]@127.0.0.1:5432/app",
			],
			secretValues: ["postgres"]
		)
		#expect(matches.map(\.key) == ["DATABASE_URL", "DIRECT_URL"])
		#expect(matches.allSatisfy { $0.fileURL.lastPathComponent == ".env.local" })

		let snapshot = try EnvFileCommentCleaner.apply(matches)
		let updated = try String(contentsOf: envFile, encoding: .utf8)
		#expect(updated.contains("# DATABASE_URL is hidden by LPM Vault: postgresql://postgres:[hidden]@127.0.0.1:5432/app"))
		#expect(updated.contains("# DIRECT_URL is hidden by LPM Vault: postgresql://postgres:[hidden]@127.0.0.1:5432/app"))
		#expect(updated.contains("POSTGRES_USER=postgres"))
		#expect(updated.contains("POSTGRES_DB=postgres"))
		#expect(updated.contains("OTHER_KEY=keep_me"))
		#expect(updated.contains("ROTATED_DB=postgresql://postgres:differentpw@127.0.0.1:5432/app"))
		#expect(!updated.contains("\nDATABASE_URL="))
		#expect(updated.contains("PUBLIC_TITLE=hello"))

		// Undo succeeds when untouched, and refuses if the user modified the file afterward.
		try EnvFileCommentCleaner.undo(snapshot)
		let restored = try String(contentsOf: envFile, encoding: .utf8)
		#expect(restored == original)

		let snapshot2 = try EnvFileCommentCleaner.apply(matches)
		try (updated + "\nMANUAL_EDIT=1\n").write(to: envFile, atomically: true, encoding: .utf8)
		#expect(throws: EnvFileCleanupError.modifiedSinceCleanup(".env.local")) {
			try EnvFileCommentCleaner.undo(snapshot2)
		}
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

	@Test("VaultStore manages hiding, public batches, Level-3 bindings, protected export filtering, and Touch ID browser pairing")
	@MainActor
	func vaultStoreEnforcesProtectionLifecycleFilteredExportAndTouchIDPairing() async throws {
		let defaults = try isolatedDefaults()
		let sharedBackend = InMemoryKeychainBackend()
		let brokerBackend = TestBrokerKeychainBackend()
		let serviceName = "dev.lpm.vault.broker-lifecycle.\(UUID().uuidString)"
		let service = KeychainService(
			testingService: serviceName,
			backend: sharedBackend,
			brokerBackend: brokerBackend
		)
		let project = VaultProject(
			id: "proj-broker-lifecycle",
			name: "Broker App",
			path: "",
			environments: [
				"default": [
					"DATABASE_URL": "postgresql://app:pw@db.example.com:5432/app",
					"STRIPE_SECRET_KEY": "sk_" + "live_1234567890",
					"NEXT_PUBLIC_API": "https://api.example.com",
					"NEXT_PUBLIC_TAINTED": "prefix-" + "sk_" + "live_1234567890",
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

		// Turning hiding on starts with empty `public` so no key is exposed without review.
		let enableResult = await store.setProjectHidingEnabled(true, for: project)
		guard case .success = enableResult else {
			Issue.record("Expected enableProtection to succeed: \(enableResult)")
			return
		}
		#expect(store.isProjectProtected(project.id))
		#expect(store.hasLoadedProtectionState(for: project.id))
		#expect(store.protectionBadge(for: "NODE_ENV", in: "default", projectId: project.id) == .hidden)
		#expect(store.protectionBadge(for: "STRIPE_SECRET_KEY", in: "default", projectId: project.id) == .hidden)
		// Stricter user Security setting (`valueApproval = .afterFiveMinutes`) is never weakened.
		#expect(store.valueAccess.needsApproval)
		// Session log home digest is full 64-character lowercase SHA-256 hex.
		let digest = VaultStore.lpmHomeDigest(store.lpmHome)
		#expect(digest.count == 64)
		#expect(digest.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") })

		// Protected export without includeHiddenValues excludes hidden keys AND any
		// public-prefixed key containing an embedded hidden secret, and reports a warning.
		let exportDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-protected-export-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: exportDir) }
		let exportFile = exportDir.appendingPathComponent(".env")
		let exportWarnings = try await store.exportEnvironment(
			projectId: project.id,
			environment: "default",
			to: exportFile,
			includeHiddenValues: false
		)
		let exportedText = try String(contentsOf: exportFile, encoding: .utf8)
		#expect(exportedText.contains("NEXT_PUBLIC_API=") && exportedText.contains("https://api.example.com"))
		#expect(!exportedText.contains("STRIPE_SECRET_KEY"))
		#expect(!exportedText.contains("NEXT_PUBLIC_TAINTED"))
		#expect(!exportedText.contains("NODE_ENV"))
		#expect(exportWarnings.contains { $0.contains("omitted because secret hiding is enabled") })

		// Toggling CLI access must preserve in-memory protection and broker state.
		await store.changeCliAccess(to: .requireApproval)
		#expect(store.isProjectProtected(project.id))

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
			hiddenForm: "sk_" + "live_lpm*** → api.stripe.com",
			placeholderShape: "sk_" + "live_lpm",
			credentialGroup: nil,
			state: .active,
			policy: .init(),
			spec: .http(.init(
				hosts: ["api.stripe.com"],
				placements: [.authorizationBearer],
				presetId: "stripe",
				placeholder: .prefixed(prefix: "sk_" + "live_lpm", charset: .alphanumeric, length: 48)
			))
		)
		let convertResult = await store.convertToBrokered(VaultBrokerConversionRequest(
			vaultId: project.id,
			projectLabel: project.name,
			bindings: [httpBinding],
			secrets: [.init(bindingId: "b-stripe", secret: Self.secretBytes("sk_" + "live_1234567890"))],
			purgeValues: [Self.secretBytes("sk_" + "live_1234567890")]
		))
		guard case .success = convertResult else {
			Issue.record("Expected convertToBrokered to succeed: \(convertResult)")
			return
		}
		#expect(store.protectionBadge(for: "STRIPE_SECRET_KEY", in: "default", projectId: project.id) == .throughLPM)

		// Collision-free effectiveVaultGeneration matches 64-bit SHA-256 hash over (protection, bindings).
		let protGen = try #require(store.protectionRecords[project.id]?.generation)
		let bindingsGen = try #require(store.brokerBindingsByProject[project.id]?.generation)
		#expect(store.effectiveVaultGeneration(for: project.id) == VaultStore.combineGenerations(protection: protGen, bindings: bindingsGen))
		#expect(VaultStore.combineGenerations(protection: 0, bindings: 0) == 0)
		#expect(VaultStore.combineGenerations(protection: 1, bindings: 0) != VaultStore.combineGenerations(protection: 4_294_967_297, bindings: 0))
		#expect(spyAgent.invalidatedVaults.contains { $0.vaultId == project.id })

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
			code: "PAIR1234", principal: "user-1", origin: "https://lpm.dev"
		)
		if case .success = deniedPairing {
			Issue.record("Expected browser pairing to fail when Touch ID is cancelled")
		}
		biometrics.shouldSucceed = true
		let approvedPairing = await store.authorizeAndWriteBrowserPairingAllowance(
			code: "PAIR1234", principal: "user-1", origin: "https://lpm.dev"
		)
		guard case .success = approvedPairing else {
			Issue.record("Expected browser pairing to succeed after Touch ID: \(approvedPairing)")
			return
		}

		// Agent manage state, alert acknowledge, window & session revocation, and refresh spinner reset.
		async let r1: Void = store.refreshAgentState()
		async let r2: Void = store.acknowledgeAgentAlert("alert-1")
		_ = await (r1, r2)
		#expect(store.isRefreshingAgentState == false)
		#expect(store.unacknowledgedAlerts(for: project.id).isEmpty)
		await store.revokeAgentSession("sess-1")
		await store.revokeAgentWindow("win-1")
		#expect(!store.hasActiveAgentActivity)
	}

	@Test("exportEnvironment fails closed when authoritative protection lookup fails")
	@MainActor
	func exportEnvironmentFailsClosedOnProtectionReadError() async throws {
		final class FailingBrokerBackend: BrokerKeychainItemBackend, @unchecked Sendable {
			func read(account: String) throws -> Data? {
				throw KeychainStoreError.status(operation: "read", code: errSecAuthFailed)
			}
			func write(account: String, data: Data, access: VaultCliAccess) throws {
				throw KeychainStoreError.status(operation: "write", code: errSecAuthFailed)
			}
			@discardableResult
			func delete(account: String) throws -> Bool {
				throw KeychainStoreError.status(operation: "delete", code: errSecAuthFailed)
			}
			func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
				throw KeychainStoreError.status(operation: "list", code: errSecAuthFailed)
			}
			func cliAccess(account: String) throws -> VaultCliAccess {
				throw KeychainStoreError.status(operation: "cliAccess", code: errSecAuthFailed)
			}
			func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess {
				throw KeychainStoreError.status(operation: "setCliAccess", code: errSecAuthFailed)
			}
		}

		let defaults = try isolatedDefaults()
		let service = KeychainService(
			testingService: "dev.lpm.vault.fail-closed.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: FailingBrokerBackend()
		)
		let project = VaultProject(
			id: "proj-fail-closed",
			name: "Fail Closed App",
			path: "",
			environments: ["default": ["SECRET_KEY": "top-secret-value"]]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		let store = VaultStore(
			keychainService: service,
			biometricService: MockBiometricService(),
			apiService: MockAPIService(),
			preferences: defaults,
			settings: VaultSettings(defaults: defaults)
		)
		store.isUnlocked = true
		store.projects = [project]
		store.selectedProjectId = project.id
		store.selectedEnvironment = "default"

		await store.loadProtectionAndBrokerState(for: project.id)
		#expect(!store.hasLoadedProtectionState(for: project.id))

		let exportURL = FileManager.default.temporaryDirectory
			.appendingPathComponent("lpm-fail-closed-\(UUID().uuidString).env")
		defer { try? FileManager.default.removeItem(at: exportURL) }
		await #expect(throws: KeychainError.self) {
			_ = try await store.exportEnvironment(
				projectId: project.id,
				environment: "default",
				to: exportURL,
				includeHiddenValues: false
			)
		}
		#expect(!FileManager.default.fileExists(atPath: exportURL.path))
	}

	@Test("PostgreSQL parser handles case-colliding env keys, defaults missing discrete port, purges bare DB passwords, and enforces UTF-8 metadata cap")
	func postgresParserHandlesCaseCollisionsHostOnlyDiscretePortBarePasswordAndMultibyteMetadata() throws {
		let primary = try #require(PostgresCredentialParser.parse(
			"postgresql://app:secretpw@db.example.com:5432/app"
		))
		let aliases = PostgresCredentialParser.findCredentialGroupAliasesAcrossEnvironments(
			primaryEnvironment: "default",
			primaryKey: "DATABASE_URL",
			primary: primary,
			environments: [
				"default": [
					"DATABASE_URL": "postgresql://app:secretpw@db.example.com:5432/app",
					"FOO": "1",
					"foo": "2",
					"http_proxy": "http://127.0.0.1:8080",
					"HTTP_PROXY": "http://127.0.0.1:8080",
					"PGHOST": "db.example.com",
					"PGUSER": "app",
					"PGDATABASE": "app",
					"PGPASSWORD": "secretpw",
					"SMTP_PASSWORD": "secretpw",
				],
				"docker": [
					"POSTGRES_PASSWORD": "secretpw",
					"MAIL_PASSWORD": "secretpw",
				],
			]
		)

		let discreteMatch = try #require(aliases.first { $0.environment == "default" && $0.key == "PGPASSWORD" })
		#expect(discreteMatch.createsBinding == true)
		#expect(discreteMatch.discreteKeys?.hostKey == "PGHOST")
		#expect(discreteMatch.discreteKeys?.portKey == "PGPORT")
		#expect(discreteMatch.discreteKeys?.userKey == "PGUSER")
		#expect(discreteMatch.discreteKeys?.databaseKey == "PGDATABASE")

		// Validate the host-only discrete binding through the vendored Rust engine.
		let discreteParsed = try #require(discreteMatch.parsed)
		let vaultId = "0123456789abcdef0123456789abcdef"
		let discreteRecord = ProjectBindingsRecord(
			vaultId: vaultId,
			generation: 1,
			projectLabel: "Discrete PG",
			bindings: [
				ProjectBindingsRecord.BindingRecord(
					id: "pg-discrete",
					generation: 1,
					environment: "default",
					key: "PGPASSWORD",
					label: discreteParsed.targetLabel,
					hiddenForm: discreteParsed.hiddenDisplayForm,
					placeholderShape: "postgresql-stand-in",
					credentialGroup: discreteParsed.credentialGroupKey,
					state: .active,
					policy: .init(),
					spec: .postgresql(.init(
						host: discreteParsed.host,
						port: discreteParsed.port,
						database: discreteParsed.database,
						user: discreteParsed.username,
						provider: discreteParsed.provider,
						mode: discreteParsed.connectionMode,
						urlSyntax: .discreteVars,
						keptParams: discreteParsed.keptParameters,
						upstreamAuth: discreteParsed.upstreamAuth,
						requireChannelBinding: discreteParsed.requireChannelBinding,
						requireAuth: discreteParsed.requireAuth,
						plaintextLoopback: discreteParsed.plaintextLoopback,
						trust: discreteParsed.trustPreset,
						routingOptions: discreteParsed.routingOptions,
						discreteKeys: discreteMatch.discreteKeys
					))
				)
			]
		)
		let validatedDiscrete = try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: try discreteRecord.encoded())
		#expect(!validatedDiscrete.mirrorBytes.isEmpty)

		// Standalone POSTGRES_PASSWORD without POSTGRES_HOST is marked for purge without creating a broken binding.
		let bareMatch = try #require(aliases.first { $0.environment == "docker" && $0.key == "POSTGRES_PASSWORD" })
		#expect(bareMatch.createsBinding == false)
		#expect(!aliases.contains { $0.key == "SMTP_PASSWORD" })
		#expect(!aliases.contains { $0.key == "MAIL_PASSWORD" })

		// Multibyte UTF-8 database name + bidi/blank disallowed scalars stay <= 256 bytes and validate in Rust.
		let longDb = String(repeating: "é", count: 160) + "\u{202E}\u{2800}db"
		let multibytePg = try #require(PostgresCredentialParser.parse(
			"postgresql://app:pw@db.example.com:5432/\(longDb)"
		))
		let hidden = multibytePg.hiddenDisplayForm
		#expect(hidden.utf8.count <= 256)
		#expect(!hidden.contains("\u{202E}"))
		#expect(!hidden.contains("\u{2800}"))
	}

	@Test("API key catalog ignores publishable keys and conversion sheet blocks detected Prisma URLs even after picker change")
	@MainActor
	func apiKeyCatalogIgnoresPublishableKeysAndBlocksDetectedPrisma() throws {
		#expect(ApiKeyProviderCatalog.detect(keyName: "CLERK_PUBLISHABLE_KEY", value: "pk_test_12345678901234567890") == nil)
		#expect(ApiKeyProviderCatalog.detect(keyName: "NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY", value: "pk_live_12345678901234567890") == nil)

		let prisma = try #require(ApiKeyProviderCatalog.presets.first { $0.id == "prisma-accelerate" })
		let stripe = try #require(ApiKeyProviderCatalog.presets.first { $0.id == "stripe" })
		#expect(BrokerConversionSheet.isUnsupportedPreset(activePreset: stripe, detectedPreset: prisma))
		#expect(BrokerConversionSheet.isUnsupportedPreset(activePreset: nil, detectedPreset: prisma))
		#expect(!BrokerConversionSheet.isUnsupportedPreset(activePreset: stripe, detectedPreset: stripe))

		let sanitizedHttp = BrokerConversionSheet.makeHttpHiddenForm(
			prefix: "sk_\u{202E}\u{2800}",
			hosts: ["api.\u{200B}stripe.com"]
		)
		#expect(!sanitizedHttp.contains("\u{202E}"))
		#expect(!sanitizedHttp.contains("\u{2800}"))
		#expect(!sanitizedHttp.contains("\u{200B}"))
	}

	@Test("env file comment cleaner cleans closed multi-line values containing equals and scopes PG URLs to the credential group")
	func envFileCommentCleanerHandlesClosedMultilineEqualsAndCredentialGroupScope() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-env-cleaner-group-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let envFile = dir.appendingPathComponent(".env")
		let secretToken = "very-long-multiline-secret-token-1234567890"
		let original = """
		MULTILINE_KEY="header
		INNER_KV=value
		\(secretToken)"
		PRIMARY_DB=postgresql://app:devpw@primary.example.com:5432/app
		OTHER_HOST_DB=postgresql://other:devpw@unrelated.example.com:5432/other
		"""
		try original.write(to: envFile, atomically: true, encoding: .utf8)

		let primaryPg = try #require(PostgresCredentialParser.parse("postgresql://app:devpw@primary.example.com:5432/app"))
		let matches = EnvFileCommentCleaner.scan(
			projectFolder: dir,
			keysAndHiddenForms: [
				"MULTILINE_KEY": "[hidden]",
				"PRIMARY_DB": primaryPg.hiddenDisplayForm,
			],
			secretValues: [secretToken, "devpw"],
			pgCredentialGroupKey: primaryPg.credentialGroupKey
		)
		#expect(matches.map(\.key) == ["MULTILINE_KEY", "PRIMARY_DB"])
		#expect(matches.first?.lineNumber == 1)
		#expect(matches.first?.endLineNumber == 3)
	}

	@Test("lpmHomeDigest resolves /tmp symlinks consistently with realpath even for non-existent leaves")
	@MainActor
	func lpmHomeDigestResolvesTmpSymlinkLikeRealpath() {
		let leaf = "lpm-digest-test-\(UUID().uuidString)"
		let tmpHome = LPMHome(defaultIn: URL(fileURLWithPath: "/tmp/\(leaf)"))
		let privateTmpHome = LPMHome(defaultIn: URL(fileURLWithPath: "/private/tmp/\(leaf)"))
		#expect(VaultStore.lpmHomeDigest(tmpHome) == VaultStore.lpmHomeDigest(privateTmpHome))
	}

	@Test("failed protection refresh clears stale disclosure permissions and export filters cross-environment and short secrets")
	@MainActor
	func failedProtectionRefreshClearsStaleStateAndExportFiltersCrossEnvAndShortSecrets() async throws {
		final class ToggleFailBrokerBackend: BrokerKeychainItemBackend, @unchecked Sendable {
			private let inner = TestBrokerKeychainBackend()
			private let lock = NSLock()
			var shouldFailReads = false

			func read(account: String) throws -> Data? {
				if lock.withLock({ shouldFailReads }) {
					throw KeychainStoreError.status(operation: "read", code: errSecAuthFailed)
				}
				return try inner.read(account: account)
			}
			func write(account: String, data: Data, access: VaultCliAccess) throws {
				try inner.write(account: account, data: data, access: access)
			}
			@discardableResult
			func delete(account: String) throws -> Bool {
				try inner.delete(account: account)
			}
			func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
				try inner.listing()
			}
			func cliAccess(account: String) throws -> VaultCliAccess {
				try inner.cliAccess(account: account)
			}
			func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess {
				try inner.setCliAccess(account: account, access: access)
			}
		}

		let defaults = try isolatedDefaults()
		let brokerBackend = ToggleFailBrokerBackend()
		let service = KeychainService(
			testingService: "dev.lpm.vault.stale-refresh.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: brokerBackend
		)
		let project = VaultProject(
			id: "proj-stale-refresh",
			name: "Stale Refresh App",
			path: "",
			environments: [
				"default": [
					"SHORT_SECRET": "pw12",
					"NEXT_PUBLIC_SHORT_LEAK": "pw12",
					"NEXT_PUBLIC_CROSS_ENV_LEAK": "https://user:prod%2Fsecret%2B99@example.com",
					"NEXT_PUBLIC_CLEAN": "https://safe.example.com",
				],
				"production": [
					"PROD_SECRET": "prod/secret+99",
				],
			]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)

		let store = VaultStore(
			keychainService: service,
			biometricService: MockBiometricService(),
			apiService: MockAPIService(),
			preferences: defaults,
			settings: VaultSettings(defaults: defaults)
		)
		store.isUnlocked = true
		store.projects = [project]
		store.selectedProjectId = project.id
		store.selectedEnvironment = "default"

		_ = await store.setProjectHidingEnabled(true, for: project)
		_ = await store.setKeysPublic(["SHORT_SECRET"], in: "default", for: project)
		#expect(store.hasLoadedProtectionState(for: project.id))
		#expect(store.protectionRecords[project.id] != nil)

		// Now hide SHORT_SECRET again so export tests both short exact-match and cross-env percent-encoded taint.
		_ = await store.setKeyHidden("SHORT_SECRET", in: "default", for: project)

		let exportDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-export-taint-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: exportDir) }
		let exportFile = exportDir.appendingPathComponent(".env")

		let warnings = try await store.exportEnvironment(
			projectId: project.id,
			environment: "default",
			to: exportFile,
			includeHiddenValues: false
		)
		let exported = try String(contentsOf: exportFile, encoding: .utf8)
		#expect(exported.contains("NEXT_PUBLIC_CLEAN=") && exported.contains("https://safe.example.com"))
		#expect(!exported.contains("SHORT_SECRET"))
		#expect(!exported.contains("NEXT_PUBLIC_SHORT_LEAK"))
		#expect(!exported.contains("NEXT_PUBLIC_CROSS_ENV_LEAK"))
		#expect(warnings.contains { $0.contains("hidden secret was omitted") })
		#expect(warnings.contains { $0.contains("public keys were omitted because their values matched a hidden secret") })

		// Subsequent failed protection refresh must clear stale records fail-closed.
		brokerBackend.shouldFailReads = true
		await store.loadProtectionAndBrokerState(for: project.id)
		#expect(!store.hasLoadedProtectionState(for: project.id))
		#expect(store.protectionRecords[project.id] == nil)
		#expect(store.brokerBindingsByProject[project.id] == nil)
	}

	@Test("exportEnvironment aborts with CancellationError when selected project switches during protection lookup")
	@MainActor
	func exportEnvironmentAbortsWhenSelectionChangesDuringProtectionRead() async throws {
		final class BlockingBrokerBackend: BrokerKeychainItemBackend, @unchecked Sendable {
			private let inner = TestBrokerKeychainBackend()
			let readEntered = DispatchSemaphore(value: 0)
			let allowReadFinish = DispatchSemaphore(value: 0)
			private let lock = NSLock()
			var blockNextRead = false

			func read(account: String) throws -> Data? {
				let shouldBlock = lock.withLock { () -> Bool in
					guard blockNextRead else { return false }
					blockNextRead = false
					return true
				}
				if shouldBlock {
					readEntered.signal()
					_ = allowReadFinish.wait(timeout: .now() + .seconds(30))
				}
				return try inner.read(account: account)
			}
			func write(account: String, data: Data, access: VaultCliAccess) throws {
				try inner.write(account: account, data: data, access: access)
			}
			@discardableResult
			func delete(account: String) throws -> Bool {
				try inner.delete(account: account)
			}
			func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
				try inner.listing()
			}
			func cliAccess(account: String) throws -> VaultCliAccess {
				try inner.cliAccess(account: account)
			}
			func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess {
				try inner.setCliAccess(account: account, access: access)
			}
		}

		let defaults = try isolatedDefaults()
		let brokerBackend = BlockingBrokerBackend()
		let service = KeychainService(
			testingService: "dev.lpm.vault.export-switch.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: brokerBackend
		)
		let projectA = VaultProject(
			id: "proj-a",
			name: "Project A",
			path: "",
			environments: ["default": ["PUBLIC_A": "1"]]
		)
		let projectB = VaultProject(
			id: "proj-b",
			name: "Project B",
			path: "",
			environments: ["default": ["SECRET_B": "top-secret-b"]]
		)
		_ = service.applyVaultTransaction(
			project: .create(projectA, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		_ = service.applyVaultTransaction(
			project: .create(projectB, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		let store = VaultStore(
			keychainService: service,
			biometricService: MockBiometricService(),
			apiService: MockAPIService(),
			preferences: defaults,
			settings: VaultSettings(defaults: defaults)
		)
		store.isUnlocked = true
		store.projects = [projectA, projectB]
		store.selectedProjectId = projectA.id
		store.selectedEnvironment = "default"
		// Drain the background protection/bindings lookup started by selecting projectA
		// so it cannot consume `blockNextRead` ahead of `exportEnvironment`.
		try #require(try await waitUntil { store.hasLoadedProtectionState(for: projectA.id) })

		let exportDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-export-switch-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: exportDir) }
		let exportFile = exportDir.appendingPathComponent(".env")

		brokerBackend.blockNextRead = true
		defer { brokerBackend.allowReadFinish.signal() }
		let exportTask = Task { @MainActor in
			try await store.exportEnvironment(
				projectId: projectA.id,
				environment: "default",
				to: exportFile,
				includeHiddenValues: false
			)
		}

		// Wait until exportEnvironment is inside persistence.protectionRecord, then switch selection to projectB.
		let entered = await BlockingWork.run {
			brokerBackend.readEntered.wait(timeout: .now() + .seconds(30)) == .success
		}
		#expect(entered)
		store.selectedProjectId = projectB.id
		brokerBackend.allowReadFinish.signal()

		await #expect(throws: CancellationError.self) {
			_ = try await exportTask.value
		}
		#expect(!FileManager.default.fileExists(atPath: exportFile.path))
	}

	@Test("bare DB password with conflicting host or user is never purged while standalone PG_PASSWORD is")
	func bareDbPasswordWithForeignHostOrUserIsNotPurged() throws {
		let primary = try #require(PostgresCredentialParser.parse(
			"postgresql://postgres:sharedpw@localhost:5432/app"
		))
		let aliases = PostgresCredentialParser.findCredentialGroupAliasesAcrossEnvironments(
			primaryEnvironment: "default",
			primaryKey: "DATABASE_URL",
			primary: primary,
			environments: [
				"default": [
					"DATABASE_URL": "postgresql://postgres:sharedpw@localhost:5432/app",
				],
				"test": [
					"DB_HOST": "test-db.internal",
					"DB_USER": "postgres",
					"DB_PASSWORD": "sharedpw",
				],
				"other_user": [
					"DB_USER": "different_role",
					"DB_PASSWORD": "sharedpw",
				],
				"docker": [
					"PG_PASSWORD": "sharedpw",
				],
			]
		)
		#expect(!aliases.contains { $0.environment == "test" && $0.key == "DB_PASSWORD" })
		#expect(!aliases.contains { $0.environment == "other_user" && $0.key == "DB_PASSWORD" })
		let standalone = try #require(aliases.first { $0.environment == "docker" && $0.key == "PG_PASSWORD" })
		#expect(standalone.createsBinding == false)
	}

	@Test("hiddenDisplayForm strips Rust-disallowed Unicode scalars like U+FE0F and validates through Rust FFI")
	func hiddenDisplayFormStripsFullRustDisallowedScalarsAndValidatesThroughFFI() throws {
		let parsed = try #require(PostgresCredentialParser.parse(
			"postgresql://app:pw@db.example.com:5432/app?application_name=foo%EF%B8%8Fbar%C2%A0baz%E3%80%80qux"
		))
		let hidden = parsed.hiddenDisplayForm
		#expect(!hidden.contains("\u{FE0F}"))
		#expect(!hidden.contains("\u{00A0}"))
		#expect(!hidden.contains("\u{3000}"))
		#expect(hidden.utf8.count <= 256)

		let vaultId = "0123456789abcdef0123456789abcdef"
		let record = ProjectBindingsRecord(
			vaultId: vaultId,
			generation: 1,
			projectLabel: "Sanitized Metadata",
			bindings: [
				ProjectBindingsRecord.BindingRecord(
					id: "pg-sanitized",
					generation: 1,
					environment: "default",
					key: "DATABASE_URL",
					label: parsed.targetLabel,
					hiddenForm: hidden,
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
						urlSyntax: .uri,
						keptParams: [:],
						upstreamAuth: parsed.upstreamAuth,
						requireChannelBinding: parsed.requireChannelBinding,
						requireAuth: parsed.requireAuth,
						plaintextLoopback: parsed.plaintextLoopback,
						trust: parsed.trustPreset,
						routingOptions: parsed.routingOptions
					))
				)
			]
		)
		let validated = try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: try record.encoded())
		#expect(!validated.mirrorBytes.isEmpty)
	}

	@Test("env file comment cleaner rejects conflicting PG credential groups even with same key or long password and avoids comment-quote consumption")
	func envFileCommentCleanerRejectsConflictingPgGroupsAndQuotedCommentsAfterUnterminatedQuotes() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-env-cleaner-r4-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let longSharedPw = "twenty_byte_shared_pw_1234"
		let envFile = dir.appendingPathComponent(".env")
		let original = """
		DATABASE_URL=postgresql://other:short@other.example.com:5432/other
		OTHER_LONG_DB=postgresql://other:\(longSharedPw)@other.example.com:5432/other
		BROKEN="\(longSharedPw)
		KEEP=true
		# comment with "quoted" text
		MATCHING_DB=postgresql://app:\(longSharedPw)@primary.example.com:5432/app
		"""
		try original.write(to: envFile, atomically: true, encoding: .utf8)

		let primary = try #require(PostgresCredentialParser.parse("postgresql://app:\(longSharedPw)@primary.example.com:5432/app"))
		let matches = EnvFileCommentCleaner.scan(
			projectFolder: dir,
			keysAndHiddenForms: ["DATABASE_URL": primary.hiddenDisplayForm],
			secretValues: ["short", longSharedPw],
			pgCredentialGroupKey: primary.credentialGroupKey
		)
		// Conflicting-group DATABASE_URL and OTHER_LONG_DB must NOT match; BROKEN stays single-line so KEEP=true survives.
		#expect(!matches.contains { $0.key == "DATABASE_URL" })
		#expect(!matches.contains { $0.key == "OTHER_LONG_DB" })
		#expect(matches.contains { $0.key == "MATCHING_DB" })
		let broken = try #require(matches.first(where: { $0.key == "BROKEN" }))
		#expect(broken.lineNumber == 3 && broken.endLineNumber == 3)
		_ = try EnvFileCommentCleaner.apply(matches)
		let updated = try String(contentsOf: envFile, encoding: .utf8)
		#expect(updated.contains("KEEP=true"))
		#expect(updated.contains("DATABASE_URL=postgresql://other:short@other.example.com:5432/other"))
		#expect(updated.contains("OTHER_LONG_DB=postgresql://other:\(longSharedPw)@other.example.com:5432/other"))

		// Empty RHS, spaced assignment, and inline comment quote after an unterminated quote must all survive.
		let edgeFile = dir.appendingPathComponent(".env.edge")
		let edgeContent = """
		BROKEN_EMPTY="\(longSharedPw)
		KEEP_EMPTY=
		# comment "quoted"
		BROKEN_SPACED="\(longSharedPw)
		KEEP_SPACED = true
		# comment "quoted"
		BROKEN_INLINE="\(longSharedPw)
		KEEP_INLINE=true # "quoted"
		VALID_MULTILINE="header
		\(longSharedPw)
		SCOPE=read # only"
		RAW_URL=postgresql://app:exact-api-secret@db.example.com:5432/app
		"""
		try edgeContent.write(to: edgeFile, atomically: true, encoding: .utf8)
		let edgeMatches = EnvFileCommentCleaner.scan(
			projectFolder: dir,
			keysAndHiddenForms: ["RAW_URL": "[hidden]", "VALID_MULTILINE": "[hidden]"],
			secretValues: [longSharedPw, "postgresql://app:exact-api-secret@db.example.com:5432/app"],
			pgCredentialGroupKey: nil
		).filter { $0.fileURL.lastPathComponent == ".env.edge" }
		for key in ["BROKEN_EMPTY", "BROKEN_SPACED", "BROKEN_INLINE", "RAW_URL"] {
			let m = try #require(edgeMatches.first(where: { $0.key == key }))
			#expect(m.lineNumber == m.endLineNumber)
		}
		let validMultiline = try #require(edgeMatches.first(where: { $0.key == "VALID_MULTILINE" }))
		#expect(validMultiline.endLineNumber - validMultiline.lineNumber == 2)
		_ = try EnvFileCommentCleaner.apply(edgeMatches)
		let updatedEdge = try String(contentsOf: edgeFile, encoding: .utf8)
		#expect(updatedEdge.contains("KEEP_EMPTY="))
		#expect(updatedEdge.contains("KEEP_SPACED = true"))
		#expect(updatedEdge.contains("KEEP_INLINE=true # \"quoted\""))
		#expect(!updatedEdge.contains("SCOPE=read # only\""))
		#expect(!updatedEdge.contains("exact-api-secret"))

		// Sibling PG URLs on a different port (including `?port=5433`), broker-ineligible `?sslmode=disable`,
		// default Unix socket, query-credential URLs, and multi-host/per-host-port keyword strings must NOT match in PG mode.
		let siblingFile = dir.appendingPathComponent(".env.siblings")
		let siblingContent = """
		DIFF_PORT_DB=postgresql://app:\(longSharedPw)@primary.example.com:5433/app
		QUERY_PORT_DB=postgresql://app:\(longSharedPw)@primary.example.com/app?port=5433
		INELIGIBLE_SSL_DB=postgresql://app:\(longSharedPw)@other.internal:5432/app?sslmode=disable
		UNIX_SOCK_DB=postgresql://app:\(longSharedPw)@/app
		QUERY_CREDS_DB=postgresql://other.internal:5432/app?user=app&password=\(longSharedPw)
		MULTI_KW_DB="host=h1,h2 port=5432,5433 user=app password=\(longSharedPw)"
		SAME_PORT_DB=postgresql://app:\(longSharedPw)@primary.example.com:5432/app
		"""
		try siblingContent.write(to: siblingFile, atomically: true, encoding: .utf8)
		let siblingMatches = EnvFileCommentCleaner.scan(
			projectFolder: dir,
			keysAndHiddenForms: ["SAME_PORT_DB": primary.hiddenDisplayForm],
			secretValues: [longSharedPw],
			pgCredentialGroupKey: primary.credentialGroupKey
		).filter { $0.fileURL.lastPathComponent == ".env.siblings" }
		#expect(siblingMatches.map(\.key) == ["SAME_PORT_DB"])

		// Multiline secret with CRLF endings and trailing `# note` comment after closing quote MUST match all 3 lines.
		let crlfFile = dir.appendingPathComponent(".env.crlf")
		let crlfContent = "CRLF_MULTI=\"header\r\n\(longSharedPw)\r\nSCOPE=read # only\" # note\r\nKEEP_AFTER=ok\r\n"
		try crlfContent.write(to: crlfFile, atomically: true, encoding: .utf8)
		let crlfMatches = EnvFileCommentCleaner.scan(
			projectFolder: dir,
			keysAndHiddenForms: ["CRLF_MULTI": "[hidden]"],
			secretValues: [longSharedPw],
			pgCredentialGroupKey: nil
		).filter { $0.fileURL.lastPathComponent == ".env.crlf" }
		let crlfMatch = try #require(crlfMatches.first(where: { $0.key == "CRLF_MULTI" }))
		#expect(crlfMatch.lineNumber == 1 && crlfMatch.endLineNumber == 3)
		_ = try EnvFileCommentCleaner.apply(crlfMatches)
		let updatedCrlf = try String(contentsOf: crlfFile, encoding: .utf8)
		#expect(!updatedCrlf.contains(longSharedPw))
		#expect(updatedCrlf.contains("KEEP_AFTER=ok\r\n"))
		#expect(updatedCrlf.hasPrefix("# CRLF_MULTI is hidden by LPM Vault: [hidden]\r\n"))
		// Zero bare LF without preceding CR in the CRLF file.
		let withoutCRLF = updatedCrlf.replacingOccurrences(of: "\r\n", with: "")
		#expect(!withoutCRLF.contains("\n"))
	}

	@Test("standalone bare PostgreSQL password detection skips conflicting user companions, case-colliding hosts, and sibling environments with different PG URLs")
	func standaloneBarePostgresPasswordSkipsConflictingCompanionsCaseCollisionsAndOtherGroupUrls() throws {
		let primary = try #require(PostgresCredentialParser.parse("postgresql://app:sharedpw@primary.example.com:5432/app"))
		let aliases = PostgresCredentialParser.findCredentialGroupAliasesAcrossEnvironments(
			primaryEnvironment: "default",
			primaryKey: "DATABASE_URL",
			primary: primary,
			environments: [
				"default": [
					"DATABASE_URL": "postgresql://app:sharedpw@primary.example.com:5432/app",
				],
				"conflicting-user": [
					"DB_USER": "app",
					"DB_USERNAME": "other",
					"DB_PASSWORD": "sharedpw",
				],
				"case-colliding-host": [
					"db_host": "",
					"DB_HOST": "other.internal",
					"DB_PASSWORD": "sharedpw",
				],
				"test-other-db": [
					"DATABASE_URL": "postgresql://app:sharedpw@postgres:5432/app_test",
					"POSTGRES_PASSWORD": "sharedpw",
				],
				"diff-port-same-host": [
					"DATABASE_URL": "postgresql://app:sharedpw@primary.example.com:5433/app",
					"POSTGRES_PASSWORD": "sharedpw",
				],
				"query-port-same-host": [
					"DATABASE_URL": "postgresql://app:sharedpw@primary.example.com/app?port=5433",
					"POSTGRES_PASSWORD": "sharedpw",
				],
				"unix-socket-sibling": [
					"DATABASE_URL": "postgresql://app:sharedpw@/app",
					"POSTGRES_PASSWORD": "sharedpw",
				],
				"query-creds-sibling": [
					"DATABASE_URL": "postgresql://other.internal:5432/app?user=app&password=sharedpw",
					"POSTGRES_PASSWORD": "sharedpw",
				],
				"multi-kw-sibling": [
					"DATABASE_URL": "host=h1,h2 port=5432,5433 user=app password=sharedpw",
					"POSTGRES_PASSWORD": "sharedpw",
				],
				"ineligible-ssl-disable": [
					"DATABASE_URL": "postgresql://app:sharedpw@docker-pg:5432/app?sslmode=disable",
					"POSTGRES_PASSWORD": "sharedpw",
				],
				"docker-standalone": [
					"POSTGRES_PASSWORD": "sharedpw",
				],
			]
		)
		#expect(!aliases.contains { $0.environment == "conflicting-user" })
		#expect(!aliases.contains { $0.environment == "case-colliding-host" })
		#expect(!aliases.contains { $0.environment == "test-other-db" })
		#expect(!aliases.contains { $0.environment == "diff-port-same-host" })
		#expect(!aliases.contains { $0.environment == "query-port-same-host" })
		#expect(!aliases.contains { $0.environment == "unix-socket-sibling" })
		#expect(!aliases.contains { $0.environment == "query-creds-sibling" })
		#expect(!aliases.contains { $0.environment == "multi-kw-sibling" })
		#expect(!aliases.contains { $0.environment == "ineligible-ssl-disable" })
		let dockerMatch = try #require(aliases.first { $0.environment == "docker-standalone" && $0.key == "POSTGRES_PASSWORD" })
		#expect(dockerMatch.createsBinding == false)

		// Long DNS hostnames (> 120 bytes) MUST NOT truncate port or username in credentialGroupKey.
		let longHost = String(repeating: "a", count: 60) + "." + String(repeating: "b", count: 60) + ".example.com"
		let long5432 = try #require(PostgresCredentialParser.parse("postgresql://app:sharedpw@\(longHost):5432/app"))
		let long5433 = try #require(PostgresCredentialParser.parse("postgresql://app:sharedpw@\(longHost):5433/app"))
		#expect(long5432.credentialGroupKey.utf8.count <= 120)
		#expect(long5432.credentialGroupKey != long5433.credentialGroupKey)

		// Deterministic host + hostaddr recognition (both URI and keyword-value) differs from clean host-only target.
		let withHostAddrURI = try #require(PostgresCredentialParser.parse(
			"postgresql://app:sharedpw@primary.example.com:5432/app?host=primary.example.com&hostaddr=10.0.0.9",
			enforceBrokerPolicy: false
		))
		let withHostAddrKW = try #require(PostgresCredentialParser.parse(
			"host=primary.example.com hostaddr=10.0.0.9 port=5432 user=app password=sharedpw",
			enforceBrokerPolicy: false
		))
		#expect(withHostAddrURI.credentialGroupKey != primary.credentialGroupKey)
		#expect(withHostAddrKW.credentialGroupKey == withHostAddrURI.credentialGroupKey)

		// Empty query port `?port=` conflicts with `:6543` in broker mode and resolves to 5432 in libpq recognition;
		// leading-zero numeric `:5432?port=05432` matches port 5432 cleanly.
		#expect(PostgresCredentialParser.parse("postgresql://app:sharedpw@primary.example.com:6543/app?port=") == nil)
		let emptyQueryPort = try #require(PostgresCredentialParser.parse(
			"postgresql://app:sharedpw@primary.example.com:6543/app?port=",
			enforceBrokerPolicy: false
		))
		#expect(emptyQueryPort.port == 5432)
		let leadingZeroPort = try #require(PostgresCredentialParser.parse(
			"postgresql://app:sharedpw@primary.example.com:5432/app?port=05432"
		))
		#expect(leadingZeroPort.port == 5432)
		#expect(leadingZeroPort.credentialGroupKey == primary.credentialGroupKey)

		// Query credentials override authority credentials in recognition mode and reject conflicts in broker mode.
		let queryUserOverride = try #require(PostgresCredentialParser.parse(
			"postgresql://app@primary.example.com:5432/app?user=other&password=sharedpw",
			enforceBrokerPolicy: false
		))
		#expect(queryUserOverride.username == "other")
		#expect(queryUserOverride.credentialGroupKey != primary.credentialGroupKey)
		#expect(PostgresCredentialParser.parse("postgresql://app:old@primary.example.com:5432/app?password=sharedpw") == nil)

		// Default-socket, omitted-credential, bare `password=`, and `?host=` empty overrides all recognize with distinct groups.
		let edgePgForms = [
			"postgresql://app:sharedpw@:5433/app",
			"postgresql://:sharedpw@other.internal/app",
			"postgresql://app:@other.internal/app?password=sharedpw",
			"password=sharedpw",
			"postgresql://app:sharedpw@primary.example.com:5432/app?host=",
		]
		for form in edgePgForms {
			let parsed = try #require(PostgresCredentialParser.parse(form, enforceBrokerPolicy: false))
			#expect(parsed.password == "sharedpw")
			#expect(parsed.credentialGroupKey != primary.credentialGroupKey)
		}

		// Multi-host Neon URL (both literal and percent-encoded `%2C`) MUST NOT collapse into single-host Neon grouping.
		let neonSingle = try #require(PostgresCredentialParser.parse("postgresql://app:sharedpw@ep-one.us-east-2.aws.neon.tech:5432/neondb"))
		let neonMulti = try #require(PostgresCredentialParser.parse(
			"postgresql://app:sharedpw@ep-one.us-east-2.aws.neon.tech,ep-two.us-east-2.aws.neon.tech:5432/neondb",
			enforceBrokerPolicy: false
		))
		#expect(neonMulti.credentialGroupKey != neonSingle.credentialGroupKey)
		#expect(PostgresCredentialParser.parse(
			"postgresql://app:sharedpw@ep-one.us-east-2.aws.neon.tech%2Cep-two.us-east-2.aws.neon.tech:5432/neondb"
		) == nil)
		let neonEncodedMulti = try #require(PostgresCredentialParser.parse(
			"postgresql://app:sharedpw@ep-one.us-east-2.aws.neon.tech%2Cep-two.us-east-2.aws.neon.tech:5432/neondb",
			enforceBrokerPolicy: false
		))
		#expect(neonEncodedMulti.credentialGroupKey != neonSingle.credentialGroupKey)

		// Empty authority ports (`other:/db`, `:/db`), empty query password (`?password=`), and byte-distinct UTF-8 usernames.
		for emptyPortForm in ["postgresql://app:sharedpw@other.internal:/app", "postgresql://app:sharedpw@:/app"] {
			let parsed = try #require(PostgresCredentialParser.parse(emptyPortForm, enforceBrokerPolicy: false))
			#expect(parsed.port == 5432)
			#expect(parsed.credentialGroupKey != primary.credentialGroupKey)
		}
		let clearedPw = try #require(PostgresCredentialParser.parse(
			"postgresql://app:very-long-shared-password-1234567890@other.internal/app?password=",
			enforceBrokerPolicy: false
		))
		#expect(clearedPw.password.isEmpty)
		// Byte-distinct NFC (`%C3%A9`) vs NFD (`e%CC%81`) usernames MUST be rejected as conflicting in broker mode.
		#expect(PostgresCredentialParser.parse("postgresql://%C3%A9:sharedpw@primary.example.com:5432/app?user=e%CC%81") == nil)

		// Supabase direct (5432) and pooler (6543) STILL group together via provider-specific project ref.
		let supaDirect = try #require(PostgresCredentialParser.parse("postgresql://postgres:sharedpw@db.abc123def.supabase.co:5432/postgres"))
		let supaPooler = try #require(PostgresCredentialParser.parse("postgresql://postgres.abc123def:sharedpw@aws-0-us-east-1.pooler.supabase.com:6543/postgres"))
		#expect(supaDirect.credentialGroupKey == supaPooler.credentialGroupKey)

		// Valid libpq percent-encoded colons in authority hosts (`2001%3Adb8%3A%3A1:5432` and `%2Ftmp%2Fpg%3Adev`)
		// MUST parse structural delimiters before decoding, keeping them isolated in BOTH alias detection and `.env` cleanup.
		let longShared = "very-long-shared-password-1234567890"
		let primaryLong = try #require(PostgresCredentialParser.parse("postgresql://app:\(longShared)@primary.example.com:5432/app"))
		let ipv6EncodedURL = "postgresql://app:\(longShared)@2001%3Adb8%3A%3A1:5432/app"
		let sockEncodedURL = "postgresql://app:\(longShared)@%2Ftmp%2Fpg%3Adev/app"
		let parsedIPv6 = try #require(PostgresCredentialParser.parse(ipv6EncodedURL, enforceBrokerPolicy: false))
		#expect(parsedIPv6.host == "2001:db8::1")
		#expect(parsedIPv6.port == 5432)
		#expect(parsedIPv6.credentialGroupKey != primaryLong.credentialGroupKey)
		let parsedSock = try #require(PostgresCredentialParser.parse(sockEncodedURL, enforceBrokerPolicy: false))
		#expect(parsedSock.host == "/tmp/pg:dev")
		#expect(parsedSock.port == 5432)
		#expect(parsedSock.credentialGroupKey != primaryLong.credentialGroupKey)
		#expect(PostgresCredentialParser.parse(sockEncodedURL, enforceBrokerPolicy: true) == nil)

		// Alias detection MUST NOT pull in `POSTGRES_PASSWORD` or either encoded-colon URL when converting `primaryLong`.
		let encodedHostEnvs: [String: [String: String]] = [
			"default": [
				"DATABASE_URL": "postgresql://app:\(longShared)@primary.example.com:5432/app",
			],
			"ipv6-sibling": [
				"DATABASE_URL": ipv6EncodedURL,
				"POSTGRES_PASSWORD": longShared,
			],
			"sock-sibling": [
				"DATABASE_URL": sockEncodedURL,
				"POSTGRES_PASSWORD": longShared,
			],
		]
		let encodedAliases = PostgresCredentialParser.findCredentialGroupAliasesAcrossEnvironments(
			primaryEnvironment: "default",
			primaryKey: "DATABASE_URL",
			primary: primaryLong,
			environments: encodedHostEnvs
		)
		#expect(encodedAliases.map { "\($0.environment):\($0.key)" } == ["default:DATABASE_URL"])

		// `.env` cleanup MUST NOT select either unrelated encoded-colon URL entry through substring fallback.
		let envDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-enc-colon-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: envDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: envDir) }
		let envContent = """
		DATABASE_URL=postgresql://app:\(longShared)@primary.example.com:5432/app
		IPV6_DATABASE_URL=\(ipv6EncodedURL)
		SOCK_DATABASE_URL=\(sockEncodedURL)
		"""
		try envContent.write(to: envDir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
		let envMatches = EnvFileCommentCleaner.scan(
			projectFolder: envDir,
			keysAndHiddenForms: ["DATABASE_URL": "[brokered]"],
			secretValues: [longShared],
			pgCredentialGroupKey: primaryLong.credentialGroupKey
		)
		#expect(envMatches.map(\.key) == ["DATABASE_URL"])
	}

	@Test("exportEnvironment enforces schema-secret rules even when keyDescriptions are unverified and catches mixed stray percent with lowercase escapes")
	@MainActor
	func exportEnvironmentEnforcesSchemaSecretsAndMixedStrayPercentLowercaseEscapes() async throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-export-schema-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let vaultId = "proj-schema-export"
		let importedSchema = """
		{
		  "vars": {
		    "IMPORTED_SCHEMA_SECRET": { "secret": true }
		  }
		}
		"""
		try importedSchema.write(to: dir.appendingPathComponent("shared-schema.json"), atomically: true, encoding: .utf8)
		let lpmJson = """
		{
		  "vault": "\(vaultId)",
		  "envSchema": {
		    "extends": ["./shared-schema.json"],
		    "vars": {
		      "EXPLICIT_PUBLIC_SCHEMA_SECRET": { "secret": true }
		    }
		  }
		}
		"""
		try lpmJson.write(to: dir.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)

		let defaults = try isolatedDefaults()
		let service = KeychainService(
			testingService: "dev.lpm.vault.schema-export.\(UUID().uuidString)",
			backend: InMemoryKeychainBackend(),
			brokerBackend: TestBrokerKeychainBackend()
		)
		let project = VaultProject(
			id: vaultId,
			name: "Schema Export App",
			path: dir.path,
			environments: [
				"default": [
					"EXPLICIT_PUBLIC_SCHEMA_SECRET": "must-stay-hidden-by-schema",
					"IMPORTED_SCHEMA_SECRET": "must-stay-hidden-by-imported-schema",
					"NEXT_PUBLIC_MIXED_LOWER": "100% ready: prod%2fsecret",
					"NEXT_PUBLIC_STRAY_PCT": "postgres://u:my-pass_word%401@h/db?note=100%",
					"NEXT_PUBLIC_SAFE": "clean-value",
				],
				"production": [
					"PROD_SLASH": "prod/secret",
					"PROD_AT": "my-pass_word@1",
				],
			]
		)
		_ = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: []
		)
		let store = VaultStore(
			keychainService: service,
			biometricService: MockBiometricService(),
			apiService: MockAPIService(),
			preferences: defaults,
			settings: VaultSettings(defaults: defaults)
		)
		store.isUnlocked = true
		store.projects = [project]
		store.selectedProjectId = project.id
		store.selectedEnvironment = "default"
		// Deliberately leave keyDescriptions unloaded/unverified to verify export reads lpm.json itself.
		#expect(store.keyDescriptions[project.id] == nil)

		_ = await store.setProjectHidingEnabled(true, for: project)
		_ = await store.setKeysPublic(["EXPLICIT_PUBLIC_SCHEMA_SECRET", "IMPORTED_SCHEMA_SECRET"], in: "default", for: project)

		let exportFile = dir.appendingPathComponent(".env.out")
		_ = try await store.exportEnvironment(
			projectId: project.id,
			environment: "default",
			to: exportFile,
			includeHiddenValues: false
		)
		let exported = try String(contentsOf: exportFile, encoding: .utf8)
		#expect(exported.contains("NEXT_PUBLIC_SAFE=") && exported.contains("clean-value"))
		#expect(!exported.contains("EXPLICIT_PUBLIC_SCHEMA_SECRET"))
		#expect(!exported.contains("IMPORTED_SCHEMA_SECRET"))
		#expect(!exported.contains("NEXT_PUBLIC_MIXED_LOWER"))
		#expect(!exported.contains("NEXT_PUBLIC_STRAY_PCT"))

		// Deterministic folder retarget during composed-schema resolution MUST fail closed instead of returning `.loaded`.
		let swappedDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-export-swap-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: swappedDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: swappedDir) }
		try "{ \"vars\": {} }".write(to: swappedDir.appendingPathComponent("shared-schema.json"), atomically: true, encoding: .utf8)
		try lpmJson.write(to: swappedDir.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
		let parkedOrig = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-export-parked-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: parkedOrig) }
		var swapMovedOriginal = false
		var swapInstalledReplacement = false
		let swappedLoaded = ProjectEnvSchemaFile.load(inFolder: dir.path, vaultID: vaultId) {
			do {
				try FileManager.default.moveItem(at: dir, to: parkedOrig)
				swapMovedOriginal = true
				try FileManager.default.moveItem(at: swappedDir, to: dir)
				swapInstalledReplacement = true
			} catch {
				Issue.record("Failed to install deterministic replacement folder during schema swap test: \(error)")
			}
		}
		#expect(swapMovedOriginal)
		#expect(swapInstalledReplacement)
		if case .loaded = swappedLoaded.schema {
			Issue.record("Expected deterministic folder retarget during composed-schema resolution to fail closed")
		}
		// Restore original folder before running the offline-folder export assertion.
		try FileManager.default.removeItem(at: dir)
		try FileManager.default.moveItem(at: parkedOrig, to: dir)

		// Moving the configured project folder offline (or swapping it mid-verification) MUST fail closed
		// instead of exporting without verified schema rules.
		let backupDir = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-export-moved-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: backupDir) }
		try FileManager.default.moveItem(at: dir, to: backupDir)
		let offlineExportFile = FileManager.default.temporaryDirectory
			.appendingPathComponent("lpm-offline-export-\(UUID().uuidString).env")
		defer { try? FileManager.default.removeItem(at: offlineExportFile) }
		await #expect(throws: VaultSyncError.self) {
			_ = try await store.exportEnvironment(
				projectId: project.id,
				environment: "default",
				to: offlineExportFile,
				includeHiddenValues: false
			)
		}
		#expect(!FileManager.default.fileExists(atPath: offlineExportFile.path))

		// Restore directory, then race removal concurrently against exportEnvironment; either verification sees
		// the intact folder (omitting EXPLICIT_PUBLIC_SCHEMA_SECRET) or fails closed (never leaking it).
		try FileManager.default.moveItem(at: backupDir, to: dir)
		let raceExportFile = FileManager.default.temporaryDirectory
			.appendingPathComponent("lpm-race-export-\(UUID().uuidString).env")
		defer { try? FileManager.default.removeItem(at: raceExportFile) }
		let remover = Task.detached {
			try? FileManager.default.removeItem(at: dir)
		}
		let raceResult = try? await store.exportEnvironment(
			projectId: project.id,
			environment: "default",
			to: raceExportFile,
			includeHiddenValues: false
		)
		_ = await remover.value
		if raceResult != nil {
			let raceExported = try String(contentsOf: raceExportFile, encoding: .utf8)
			#expect(!raceExported.contains("EXPLICIT_PUBLIC_SCHEMA_SECRET"))
		} else {
			#expect(!FileManager.default.fileExists(atPath: raceExportFile.path))
		}
	}
}

extension SheetInteractionTests {
	@Suite("Broker and protection UI, rendered")
	@MainActor
	struct BrokerUIInteractionTests {
		@Test("protection badges, Sessions sheet, conversion sheet, and onboarding sheet render cleanly")
		func protectionAndBrokerSheetsRenderCleanly() async throws {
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
				environments: ["default": ["STRIPE_SECRET_KEY": "sk_" + "live_testvalue"]]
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

		@Test("Anthropic conversion sheet preserves both x-api-key and Authorization Bearer placements on submit")
		func anthropicConversionSheetPreservesDualDefaultPlacements() async throws {
			let defaults = try isolatedDefaults()
			let sharedBackend = InMemoryKeychainBackend()
			let brokerBackend = TestBrokerKeychainBackend()
			let service = KeychainService(
				testingService: "dev.lpm.vault.anthropic-sheet.\(UUID().uuidString)",
				backend: sharedBackend,
				brokerBackend: brokerBackend
			)
			let project = VaultProject(
				id: "proj-anthropic-ui",
				name: "Anthropic App",
				path: "",
				environments: ["default": ["ANTHROPIC_API_KEY": "sk-ant-api03-" + "abcdefghijklmnop12345678"]]
			)
			_ = service.applyVaultTransaction(
				project: .create(project, source: VaultHistorySource(.createEnvironment)),
				data: []
			)
			let store = VaultStore(
				keychainService: service,
				biometricService: MockBiometricService(),
				apiService: MockAPIService(),
				preferences: defaults,
				settings: VaultSettings(defaults: defaults)
			)
			store.isUnlocked = true
			store.projects = [project]
			store.selectedProjectId = project.id
			store.selectedEnvironment = "default"
			store.agentManageClient = SpyAgentManager(snapshot: BrokerConversionAndUITests.sampleSnapshot(vaultId: project.id))
			_ = await store.setProjectHidingEnabled(true, for: project)

			let host = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "default", key: "ANTHROPIC_API_KEY")
				),
				size: NSSize(width: 580, height: 610)
			)
			defer { host.window.close() }
			try await host.settle()
			#expect(try await host.waitForText("Send ANTHROPIC_API_KEY through LPM"))
			try await host.click("Send Through LPM")
			#expect(try await host.waitForText("Converted 1 key to Through LPM"))

			let binding = try #require(store.binding(for: "ANTHROPIC_API_KEY", in: "default", projectId: project.id))
			guard case .http(let http) = binding.spec else {
				Issue.record("Expected HTTP binding for Anthropic key")
				return
			}
			#expect(http.placements == [.header(name: "x-api-key"), .authorizationBearer])
		}

		@Test("Stripe test-mode conversion sheet writes sk_test_ stand-in prefix instead of sk_live_")
		func stripeTestKeyConversionSheetUsesTestStandInPrefix() async throws {
			let defaults = try isolatedDefaults()
			let sharedBackend = InMemoryKeychainBackend()
			let brokerBackend = TestBrokerKeychainBackend()
			let service = KeychainService(
				testingService: "dev.lpm.vault.stripe-test-sheet.\(UUID().uuidString)",
				backend: sharedBackend,
				brokerBackend: brokerBackend
			)
			let project = VaultProject(
				id: "proj-stripe-test-ui",
				name: "Stripe Test App",
				path: "",
				environments: ["default": ["STRIPE_SECRET_KEY": "sk_" + "test_51fakekey0123456789abcdef"]]
			)
			_ = service.applyVaultTransaction(
				project: .create(project, source: VaultHistorySource(.createEnvironment)),
				data: []
			)
			let store = VaultStore(
				keychainService: service,
				biometricService: MockBiometricService(),
				apiService: MockAPIService(),
				preferences: defaults,
				settings: VaultSettings(defaults: defaults)
			)
			store.isUnlocked = true
			store.projects = [project]
			store.selectedProjectId = project.id
			store.selectedEnvironment = "default"
			store.agentManageClient = SpyAgentManager(snapshot: BrokerConversionAndUITests.sampleSnapshot(vaultId: project.id))
			_ = await store.setProjectHidingEnabled(true, for: project)

			let host = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "default", key: "STRIPE_SECRET_KEY")
				),
				size: NSSize(width: 580, height: 610)
			)
			defer { host.window.close() }
			try await host.settle()
			#expect(try await host.waitForText("Send STRIPE_SECRET_KEY through LPM"))
			try await host.click("Send Through LPM")
			#expect(try await host.waitForText("Converted 1 key to Through LPM"))

			let binding = try #require(store.binding(for: "STRIPE_SECRET_KEY", in: "default", projectId: project.id))
			#expect(binding.placeholderShape == "sk_test_lpm")
			#expect(binding.hiddenForm.hasPrefix("sk_test_lpm***"))
			guard case .http(let http) = binding.spec else {
				Issue.record("Expected HTTP binding for Stripe test key")
				return
			}
			#expect(http.placeholder == .prefixed(prefix: "sk_test_", charset: .alphanumeric, length: 48))
		}
	}
}
