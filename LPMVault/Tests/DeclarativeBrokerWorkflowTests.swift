import AppKit
import Foundation
import SwiftUI
import Testing
@testable import LPMVault

@Suite("Declarative brokerRequests parser and policy parity")
struct DeclarativeBrokerRequestsTests {
	static let zoneA = "0123456789abcdef0123456789abcdef"
	static let zoneB = "fedcba9876543210fedcba9876543210"

	private func makeTempProjectFolder(lpmJson: String) throws -> URL {
		let folder = FileManager.default.temporaryDirectory
			.appendingPathComponent("lpm-vault-decl-req-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		try lpmJson.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
		return folder
	}

	@Test("brokerRequests resolves preset, narrowed restrictTo, custom HTTP, aliases, missing inputs, and per-key diagnostics")
	func brokerRequestsEvaluatesPresetCustomAliasesMissingAndDiagnostics() throws {
		let json = """
		{
			"env": {
				"prod": ".env.live"
			},
			"brokerRequests": {
				"version": 1,
				"environments": {
					"dev": {
						"OPENAI_API_KEY": { "presetId": "openai", "action": "use-api" },
						"RESEND_API_KEY": {
							"presetId": "resend",
							"action": "use-api",
							"restrictTo": { "methods": ["POST"], "path": "/emails", "match": "exact" },
							"reason": "Send transactional emails only"
						},
						"CUSTOM_API_KEY": {
							"custom": {
								"hosts": ["api.partner.example"],
								"placement": { "kind": "header", "name": "X-API-Key" },
								"restrictTo": { "methods": ["GET"], "path": "/v1/items", "match": "exact" }
							}
						},
						"DATABASE_URL": { "presetId": "postgresql", "action": "connect-read-only" },
						"BAD_ACTION_KEY": { "presetId": "stripe", "action": "read-dns-records" },
						"DISALLOWED_SECRET_KEY": { "presetId": "openai", "token": "sk-never-allowed" }
					},
					"prod": {
						"CLOUDFLARE_API_TOKEN": { "presetId": "cloudflare", "action": "read-dns-records" }
					}
				}
			}
		}
		"""
		let folder = try makeTempProjectFolder(lpmJson: json)
		defer { try? FileManager.default.removeItem(at: folder) }

		let project = VaultProject(
			id: "proj-decl-parse",
			name: "Declarative Parse",
			path: folder.path,
			environments: ["dev": [:], "live": [:]]
		)
		let protection = ProtectionRecord(vaultId: project.id, generation: 1, public: [:], destinations: [])

		let openai = try #require(BrokerRequests.resolve(
			key: "OPENAI_API_KEY",
			inEnvironment: "dev",
			project: project,
			folder: folder.path,
			protection: protection,
			brokeredBindings: [],
			schemaOverview: nil
		))
		#expect(openai.status == .prepared)
		#expect(openai.proposal?.isBroadGrant == true)
		let openaiScope = BrokerScope(proposal: try #require(openai.proposal), environment: "dev")
		#expect(openaiScope.allowsText == "All API calls this key can make")
		#expect(openaiScope.destinationText == "api.openai.com")

		let resend = try #require(BrokerRequests.resolve(
			key: "RESEND_API_KEY",
			inEnvironment: "dev",
			project: project,
			folder: folder.path,
			protection: protection,
			brokeredBindings: [],
			schemaOverview: nil
		))
		#expect(resend.status == .prepared)
		#expect(resend.proposal?.isBroadGrant == false)
		let resendScope = BrokerScope(proposal: try #require(resend.proposal), environment: "dev")
		#expect(resendScope.allowsText == "POST only · /emails")
		#expect(resendScope.destinationText == "api.resend.com")
		#expect(resend.reason == "Send transactional emails only")

		let custom = try #require(BrokerRequests.resolve(
			key: "CUSTOM_API_KEY",
			inEnvironment: "dev",
			project: project,
			folder: folder.path,
			protection: protection,
			brokeredBindings: [],
			schemaOverview: nil
		))
		#expect(custom.status == .prepared)
		if case .http(let http) = custom.proposal {
			#expect(http.hosts == ["api.partner.example"])
			#expect(http.placements == [.header(name: "x-api-key")])
			#expect(http.pathPolicy == .allowList(allowed: [.init(methods: ["GET"], pathPrefix: "/v1/items", exact: true)]))
		} else {
			Issue.record("Expected HTTP custom proposal")
		}

		let badAction = try #require(BrokerRequests.resolve(
			key: "BAD_ACTION_KEY",
			inEnvironment: "dev",
			project: project,
			folder: folder.path,
			protection: protection,
			brokeredBindings: [],
			schemaOverview: nil
		))
		#expect(badAction.status == .invalid)
		#expect(badAction.diagnostic?.contains("BAD_ACTION_KEY") == true)

		let disallowed = try #require(BrokerRequests.resolve(
			key: "DISALLOWED_SECRET_KEY",
			inEnvironment: "dev",
			project: project,
			folder: folder.path,
			protection: protection,
			brokeredBindings: [],
			schemaOverview: nil
		))
		#expect(disallowed.status == .invalid)
		#expect(disallowed.diagnostic?.contains("disallowed field") == true)

		// Alias `prod` resolves to canonical `live`, and starts as missingInput without public CLOUDFLARE_ZONE_ID.
		let cfMissing = try #require(BrokerRequests.resolve(
			key: "CLOUDFLARE_API_TOKEN",
			inEnvironment: "live",
			project: project,
			folder: folder.path,
			protection: protection,
			brokeredBindings: [],
			schemaOverview: nil
		))
		#expect(cfMissing.canonicalEnvironment == "live")
		#expect(cfMissing.status == .missingInput)
		#expect(cfMissing.missingInputs == ["CLOUDFLARE_ZONE_ID"])

		// Request in `live` must NOT grant or appear in `dev`.
		let cfInDev = BrokerRequests.resolve(
			key: "CLOUDFLARE_API_TOKEN",
			inEnvironment: "dev",
			project: project,
			folder: folder.path,
			protection: protection,
			brokeredBindings: [],
			schemaOverview: nil
		)
		#expect(cfInDev == nil)

		// Once CLOUDFLARE_ZONE_ID is stored and public in `live`, request resolves to exact GET DNS path.
		let projectWithZone = VaultProject(
			id: project.id,
			name: project.name,
			path: folder.path,
			environments: ["dev": [:], "live": ["CLOUDFLARE_ZONE_ID": Self.zoneA]]
		)
		let protectionWithPublicZone = ProtectionRecord(
			vaultId: project.id,
			generation: 2,
			public: ["live": ["CLOUDFLARE_ZONE_ID"]],
			destinations: []
		)
		let cfPrepared = try #require(BrokerRequests.resolve(
			key: "CLOUDFLARE_API_TOKEN",
			inEnvironment: "live",
			project: projectWithZone,
			folder: folder.path,
			protection: protectionWithPublicZone,
			brokeredBindings: [],
			schemaOverview: nil
		))
		#expect(cfPrepared.status == .prepared)
		#expect(BrokerScope(proposal: try #require(cfPrepared.proposal), environment: "live").zone == Self.zoneA)

		// Active binding stays `.active` when scope matches (even if reason changes),
		// and transitions to `.pendingScopeChange` when CLOUDFLARE_ZONE_ID changes.
		guard case .http(let cfProposal) = cfPrepared.proposal else {
			Issue.record("Expected Cloudflare HTTP proposal")
			return
		}
		let activeBinding = cfProposal.makeBindingRecord(
			id: "bind-cf-live",
			key: "CLOUDFLARE_API_TOKEN",
			environment: "live",
			rawSecretForPlaceholder: "cf_secret_token_12345"
		)
		let cfActive = try #require(BrokerRequests.resolve(
			key: "CLOUDFLARE_API_TOKEN",
			inEnvironment: "live",
			project: projectWithZone,
			folder: folder.path,
			protection: protectionWithPublicZone,
			brokeredBindings: [activeBinding],
			schemaOverview: nil
		))
		#expect(cfActive.status == .active)

		let projectWithZoneB = VaultProject(
			id: project.id,
			name: project.name,
			path: folder.path,
			environments: ["dev": [:], "live": ["CLOUDFLARE_ZONE_ID": Self.zoneB]]
		)
		let cfPending = try #require(BrokerRequests.resolve(
			key: "CLOUDFLARE_API_TOKEN",
			inEnvironment: "live",
			project: projectWithZoneB,
			folder: folder.path,
			protection: protectionWithPublicZone,
			brokeredBindings: [activeBinding],
			schemaOverview: nil
		))
		#expect(cfPending.status == .pendingScopeChange)
		let pendingChange = BrokerScopeChange(
			approved: BrokerScope(binding: activeBinding),
			proposed: BrokerScope(proposal: try #require(cfPending.proposal), environment: "live"))
		#expect(pendingChange.approved.zone == Self.zoneA)
		#expect(pendingChange.proposed.zone == Self.zoneB)
		#expect(pendingChange.fields == [.zone])
	}

	@Test("brokerRequests rejects unknown envelope version without breaking existing bindings")
	func brokerRequestsRejectsUnknownVersionGracefully() throws {
		let json = """
		{
			"brokerRequests": {
				"version": 99,
				"environments": {
					"dev": { "OPENAI_API_KEY": { "presetId": "openai" } }
				}
			}
		}
		"""
		let doc = BrokerRequests.parseFromConfigData(Data(json.utf8))
		guard case .envelopeInvalid(let diagnostic) = doc else {
			Issue.record("Expected envelopeInvalid for version 99")
			return
		}
		#expect(diagnostic.contains("unsupported brokerRequests version 99"))
	}
}

extension SheetInteractionTests {
	@Suite("Unified sidebar Through LPM, reveal, replace, and banner removal", .serialized)
	@MainActor
	struct UnifiedSidebarBrokerTests {
		private final class StubHelperController: AgentServiceControlling, @unchecked Sendable {
			private let lock = NSLock()
			private var currentStatus: AgentRegistrationStatus
			var statusAfterRegister: AgentRegistrationStatus

			init(initial: AgentRegistrationStatus, afterRegister: AgentRegistrationStatus = .enabled) {
				self.currentStatus = initial
				self.statusAfterRegister = afterRegister
			}

			var status: AgentRegistrationStatus { lock.withLock { currentStatus } }
			func register() throws { lock.withLock { currentStatus = statusAfterRegister } }
			func unregister() throws { lock.withLock { currentStatus = .notRegistered } }
			func openLoginItemsSettings() {}
		}

		private final class FailingSecondWriteBrokerBackend: BrokerKeychainItemBackend, @unchecked Sendable {
			private let inner = TestBrokerKeychainBackend()
			var failCredentialWrites = false

			func read(account: String) throws -> Data? { try inner.read(account: account) }
			func readSecret(account: String) throws -> SecretBytes? { try inner.readSecret(account: account) }
			func write(account: String, data: Data, access: VaultCliAccess) throws {
				try inner.write(account: account, data: data, access: access)
			}
			func writeSecret(account: String, secret: SecretBytes, access: VaultCliAccess) throws {
				if failCredentialWrites {
					throw KeychainStoreError.status(operation: "write broker credentials", code: errSecIO)
				}
				try inner.writeSecret(account: account, secret: secret, access: access)
			}
			func delete(account: String) throws -> Bool { try inner.delete(account: account) }
			func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] { try inner.listing() }
			func cliAccess(account: String) throws -> VaultCliAccess { try inner.cliAccess(account: account) }
			@discardableResult
			func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess {
				try inner.setCliAccess(account: account, access: access)
			}
		}

		private func makeIsolatedStore(
			project: VaultProject,
			enableHiding: Bool = true,
			publicKeysByEnv: [String: [String]] = [:],
			brokerBackend: any BrokerKeychainItemBackend = TestBrokerKeychainBackend()
		) async throws -> (VaultStore, KeychainService, SpyAgentManager) {
			let suiteName = "dev.lpm.vault.unified-sidebar.\(UUID().uuidString)"
			let defaults = try #require(UserDefaults(suiteName: suiteName))
			defaults.removePersistentDomain(forName: suiteName)
			let sharedBackend = InMemoryKeychainBackend()
			let service = KeychainService(
				testingService: suiteName,
				backend: sharedBackend,
				brokerBackend: brokerBackend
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
			let spyAgent = SpyAgentManager()
			store.isUnlocked = true
			store.projects = [project]
			store.selectedProjectId = project.id
			store.selectedEnvironment = project.environments.keys.sorted().first ?? "default"
			store.agentManageClient = spyAgent
			if enableHiding {
				_ = await store.setProjectHidingEnabled(true, for: project)
				for (env, keys) in publicKeysByEnv where !keys.isEmpty {
					_ = await store.setKeysPublic(Set(keys), in: env, for: project)
				}
			}
			return (store, service, spyAgent)
		}

		private final class SpyAgentManager: AgentManaging, @unchecked Sendable {
			private let lock = NSLock()
			private var _invalidatedVaultIds: [String] = []
			var invalidatedVaultIds: [String] { lock.withLock { _invalidatedVaultIds } }
			func clearInvalidated() { lock.withLock { _invalidatedVaultIds.removeAll() } }

			func listState() throws(AgentManageError) -> AgentManageSnapshot {
				AgentManageSnapshot(
					windows: [], sessions: [], alerts: [], observedHostsByVault: [:], heldBindings: [:],
					lockedCacheProjects: 0, lockedCacheBytes: 0, screenLocked: false, updateDraining: false,
					relayThrottled: false, usedPorts: 0, heldPorts: 0
				)
			}
			func revokeWindow(_ windowId: String) throws(AgentManageError) -> AgentManageResponse {
				AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
			}
			func revokeAllWindows(vaultId: String?) throws(AgentManageError) -> AgentManageResponse {
				AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
			}
			func revokeSession(_ sessionId: String) throws(AgentManageError) -> AgentManageResponse {
				AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
			}
			func revokeAllSessions(vaultId: String?) throws(AgentManageError) -> AgentManageResponse {
				AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
			}
			func invalidateVault(vaultId: String, newGeneration: UInt64) throws(AgentManageError) -> AgentManageResponse {
				lock.withLock { _invalidatedVaultIds.append(vaultId) }
				return AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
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
				AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
			}
			func querySessionLog(homeDigest: String, vaultId: String?, sessionId: String?, limit: UInt32?) throws(AgentManageError) -> [AgentSessionLogEntry] { [] }
			func recentLogs(limit: Int, vaultId: String?) throws(AgentManageError) -> [AgentSessionLogEntry] { [] }
			func clearLogs() throws(AgentManageError) {}
			func preapproveWindow(vaultId: String, projectLabel: String, environmentClass: String, ttlSeconds: UInt64) throws(AgentManageError) -> AgentManageResponse {
				AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
			}
		}

		private func secretBytes(_ text: String) -> SecretBytes {
			let utf8 = Array(text.utf8)
			return SecretBytes(count: utf8.count) { buf in
				utf8.withUnsafeBytes { src in
					guard let dstBase = buf.baseAddress, let srcBase = src.baseAddress, !utf8.isEmpty else { return }
					dstBase.copyMemory(from: srcBase, byteCount: utf8.count)
				}
			}
		}

		@Test("Atomic credential replacement updates secret, preserves scope, invalidates Agent, and rolls back cleanly on write failure")
		func atomicCredentialReplacementPreservesScopeAndRollsBackOnFailure() async throws {
			let failingBackend = FailingSecondWriteBrokerBackend()
			let project = VaultProject(
				id: "proj-atomic-swap",
				name: "Atomic Swap App",
				path: "",
				environments: ["live": ["CLOUDFLARE_ZONE_ID": DeclarativeBrokerRequestsTests.zoneA]]
			)
			let (store, _, spyAgent) = try await makeIsolatedStore(
				project: project,
				publicKeysByEnv: ["live": ["CLOUDFLARE_ZONE_ID"]],
				brokerBackend: failingBackend
			)

			let initialPolicy = ProjectBindingsRecord.HttpPathPolicy.allowList(allowed: [
				.init(
					methods: ["GET"],
					pathPrefix: "/client/v4/zones/\(DeclarativeBrokerRequestsTests.zoneA)/dns_records",
					exact: true
				)
			])
			let binding = ProjectBindingsRecord.BindingRecord(
				id: "bind-cf-swap",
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
					pathPolicy: initialPolicy,
					presetId: "cloudflare",
					placeholder: .prefixed(prefix: "cf_lpm_", charset: .alphanumeric, length: 40),
					upstreamTrust: .bundledRoots,
					isAdminClass: false
				))
			)
			let convertOutcome = await store.convertToBrokered(
				VaultBrokerConversionRequest(
					vaultId: project.id,
					projectLabel: project.name,
					bindings: [binding],
					secrets: [.init(bindingId: binding.id, secret: secretBytes("cf_token_v1_original"))],
					home: store.lpmHome
				)
			)
			guard case .success = convertOutcome else {
				Issue.record("Initial conversion failed: \(convertOutcome)")
				return
			}
			spyAgent.clearInvalidated()

			// 1. Atomic replacement succeeds, preserves approved path policy, and invalidates Agent.
			let swapResult = await store.replaceBrokeredCredential(
				vaultId: project.id,
				bindingId: binding.id,
				newSecret: secretBytes("cf_token_v2_rotated")
			)
			guard case .success(let updatedRecord) = swapResult else {
				Issue.record("Replacement failed: \(swapResult)")
				return
			}
			#expect(spyAgent.invalidatedVaultIds.contains(project.id))
			let updatedBinding = try #require(updatedRecord.bindings.first { $0.id == binding.id })
			if case .http(let http) = updatedBinding.spec {
				#expect(http.pathPolicy == initialPolicy)
				#expect(http.hosts == ["api.cloudflare.com"])
			} else {
				Issue.record("Expected HTTP binding")
			}

			let revealedAfterSwap = await store.revealBrokeredCredential(vaultId: project.id, bindingId: binding.id)
			guard case .success(let revealedBytes) = revealedAfterSwap else {
				Issue.record("Reveal after swap failed: \(revealedAfterSwap)")
				return
			}
			let revealedText = revealedBytes.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
			#expect(revealedText == "cf_token_v2_rotated")

			// 2. Failed credential write rolls back and preserves v2 credential & binding untouched.
			failingBackend.failCredentialWrites = true
			let failedSwap = await store.replaceBrokeredCredential(
				vaultId: project.id,
				bindingId: binding.id,
				newSecret: secretBytes("cf_token_v3_should_rollback")
			)
			guard case .failure = failedSwap else {
				Issue.record("Expected failure when broker backend rejects credential write")
				return
			}
			failingBackend.failCredentialWrites = false
			let revealedAfterFailure = await store.revealBrokeredCredential(vaultId: project.id, bindingId: binding.id)
			guard case .success(let preservedBytes) = revealedAfterFailure else {
				Issue.record("Reveal after failed swap failed: \(revealedAfterFailure)")
				return
			}
			let preservedText = preservedBytes.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
			#expect(preservedText == "cf_token_v2_rotated")
		}

		@Test("Prepared missing OPENAI_API_KEY and RESEND_API_KEY save directly from sidebar without raw value or Advanced, and Save rechecks lpm.json drift")
		func preparedKeysSaveDirectlyFromSidebarAndRefuseDriftedConfig() async throws {
			let folder = FileManager.default.temporaryDirectory
				.appendingPathComponent("lpm-vault-sidebar-prep-\(UUID().uuidString)")
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: folder) }

			let initialJson = """
			{
				"brokerRequests": {
					"version": 1,
					"environments": {
						"dev": {
							"OPENAI_API_KEY": { "presetId": "openai", "action": "use-api" },
							"RESEND_API_KEY": {
								"presetId": "resend",
								"action": "use-api",
								"restrictTo": { "methods": ["POST"], "path": "/emails", "match": "exact" }
							}
						}
					}
				}
			}
			"""
			try initialJson.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)

			let project = VaultProject(
				id: "proj-sidebar-prepared",
				name: "Sidebar Prepared App",
				path: folder.path,
				environments: ["dev": ["APP_NAME": "demo"]]
			)
			let (store, _, _) = try await makeIsolatedStore(project: project)
			let stubHelper = AgentRegistrationService(
				controller: StubHelperController(initial: .enabled)
			)

			// 1. Open sidebar on missing OPENAI_API_KEY, paste secret, click Save once.
			var revealedKeys: Set<String> = []
			let openaiHost = SheetTestHost(
				VaultInspectorView(
					store: store,
					project: project,
					environments: ["dev"],
					mode: .environment("dev"),
					selectedKey: "OPENAI_API_KEY",
					revealedKeys: Binding(get: { revealedKeys }, set: { revealedKeys = $0 }),
					onClose: {},
					onCopy: { _ in },
					onDelete: { _, _ in },
					onAddElsewhere: { _, _ in },
					onRenamed: { _, _ in },
					agentRegistration: stubHelper
				),
				size: NSSize(width: 400, height: 760)
			)
			defer { openaiHost.window.close() }
			try await openaiHost.settle()

			let openaiText = try await openaiHost.text()
			#expect(openaiText.contains("All API calls this key can make"))
			#expect(openaiText.contains("api.openai.com"))

			try openaiHost.enterText("sk-proj-synthetic-openai-12345", placeholder: "Paste OpenAI API key or token")
			try await openaiHost.settle()
			try await openaiHost.clickOnceEnabled("Save & allow")

			let openaiCreated = try await openaiHost.waitUntil {
				store.binding(for: "OPENAI_API_KEY", in: "dev", projectId: project.id) != nil
			}
			#expect(openaiCreated)
			let reloadedProject = try #require(store.projects.first { $0.id == project.id })
			#expect(reloadedProject.value(for: "OPENAI_API_KEY", in: "dev") == nil)

			// 2. Open sidebar on RESEND_API_KEY, mutate lpm.json before Save -> must refuse silent approval!
			let resendHost = SheetTestHost(
				VaultInspectorView(
					store: store,
					project: reloadedProject,
					environments: ["dev"],
					mode: .environment("dev"),
					selectedKey: "RESEND_API_KEY",
					revealedKeys: Binding(get: { revealedKeys }, set: { revealedKeys = $0 }),
					onClose: {},
					onCopy: { _ in },
					onDelete: { _, _ in },
					onAddElsewhere: { _, _ in },
					onRenamed: { _, _ in },
					agentRegistration: stubHelper
				),
				size: NSSize(width: 400, height: 760)
			)
			defer { resendHost.window.close() }
			try await resendHost.settle()

			let resendText = try await resendHost.text()
			#expect(resendText.contains("POST only · /emails"))
			#expect(resendText.contains("api.resend.com"))
			try resendHost.enterText("re_synthetic_resend_key_12345", placeholder: "Paste Resend API key or token")
			try await resendHost.settle()

			// Widen scope in lpm.json while sidebar is open (change exact POST /emails -> broad use-api).
			let driftedJson = """
			{
				"brokerRequests": {
					"version": 1,
					"environments": {
						"dev": {
							"RESEND_API_KEY": { "presetId": "resend", "action": "use-api" }
						}
					}
				}
			}
			"""
			try driftedJson.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)

			try await resendHost.clickOnceEnabled("Save & allow")
			try await resendHost.settle()
			let driftedText = try await resendHost.text()
			#expect(driftedText.contains("changed while this panel was open"))
			#expect(store.binding(for: "RESEND_API_KEY", in: "dev", projectId: project.id) == nil)
		}

		@Test("Inline Turn On Secret Hiding and Enable Helper in sidebar retain pasted credential draft")
		func inlineHidingAndHelperEnableInSidebarRetainDraft() async throws {
			let folder = FileManager.default.temporaryDirectory
				.appendingPathComponent("lpm-vault-sidebar-inline-blockers-\(UUID().uuidString)")
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: folder) }

			let json = """
			{
				"brokerRequests": {
					"version": 1,
					"environments": {
						"dev": {
							"OPENAI_API_KEY": { "presetId": "openai", "action": "use-api" }
						}
					}
				}
			}
			"""
			try json.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)

			let project = VaultProject(
				id: "proj-sidebar-blockers",
				name: "Inline Blockers App",
				path: folder.path,
				environments: ["dev": ["APP_NAME": "demo"]]
			)
			let (store, _, _) = try await makeIsolatedStore(project: project, enableHiding: false)
			let helperService = AgentRegistrationService(
				controller: StubHelperController(initial: .notRegistered, afterRegister: .enabled)
			)

			var revealedKeys: Set<String> = []
			let host = SheetTestHost(
				VaultInspectorView(
					store: store,
					project: project,
					environments: ["dev"],
					mode: .environment("dev"),
					selectedKey: "OPENAI_API_KEY",
					revealedKeys: Binding(get: { revealedKeys }, set: { revealedKeys = $0 }),
					onClose: {},
					onCopy: { _ in },
					onDelete: { _, _ in },
					onAddElsewhere: { _, _ in },
					onRenamed: { _, _ in },
					agentRegistration: helperService
				),
				size: NSSize(width: 420, height: 760)
			)
			defer { host.window.close() }
			try await host.settle()

			try host.enterText("sk-proj-retained-across-blockers-99", placeholder: "Paste OpenAI API key or token")
			try await host.settle()

			#expect(try await host.waitForText("Turn On Secret Hiding"))
			try await host.click("Turn On Secret Hiding")
			#expect(try await host.waitUntil { store.isProjectProtected(project.id) })

			#expect(try await host.waitForText("Enable Helper"))
			try await host.click("Enable Helper")
			#expect(try await host.waitUntil { helperService.status == .enabled })

			// Save succeeds using the retained draft without retyping!
			try await host.clickOnceEnabled("Save & allow")
			#expect(try await host.waitUntil {
				store.binding(for: "OPENAI_API_KEY", in: "dev", projectId: project.id) != nil
			})
		}

		@Test("Active brokered sidebar supports local Reveal with hideGeneration remasking, inline HTTP replacement, and PG destination-change scope review")
		func activeSidebarRevealRemaskAndInlineReplacement() async throws {
			let folder = FileManager.default.temporaryDirectory
				.appendingPathComponent("lpm-vault-sidebar-active-\(UUID().uuidString)")
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: folder) }

			let json = """
			{
				"brokerRequests": {
					"version": 1,
					"environments": {
						"live": {
							"CLOUDFLARE_API_TOKEN": { "presetId": "cloudflare", "action": "read-dns-records" }
						}
					}
				}
			}
			"""
			try json.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)

			let project = VaultProject(
				id: "proj-sidebar-active",
				name: "Active Sidebar App",
				path: folder.path,
				environments: [
					"live": ["CLOUDFLARE_ZONE_ID": DeclarativeBrokerRequestsTests.zoneB]
				]
			)
			let (store, _, _) = try await makeIsolatedStore(
				project: project,
				publicKeysByEnv: ["live": ["CLOUDFLARE_ZONE_ID"]]
			)

			// Seed active Cloudflare binding scoped to zoneA (while public CLOUDFLARE_ZONE_ID is zoneB -> Pending scope change!).
			let cfBinding = ProjectBindingsRecord.BindingRecord(
				id: "bind-cf-active",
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
					pathPolicy: .allowList(allowed: [
						.init(methods: ["GET"], pathPrefix: "/client/v4/zones/\(DeclarativeBrokerRequestsTests.zoneA)/dns_records", exact: true)
					]),
					presetId: "cloudflare",
					placeholder: .prefixed(prefix: "cf_lpm_", charset: .alphanumeric, length: 40),
					upstreamTrust: .bundledRoots,
					isAdminClass: false
				))
			)
			let parsedPg = try #require(PostgresCredentialParser.parse("postgresql://reader:pg_canary_password_v1@db-a.example:5432/app"))
			let pgBinding = ProjectBindingsRecord.BindingRecord(
				id: "bind-pg-active",
				generation: 1,
				environment: "live",
				key: "DATABASE_URL",
				label: parsedPg.targetLabel,
				hiddenForm: parsedPg.hiddenDisplayForm,
				placeholderShape: "postgresql-stand-in",
				credentialGroup: parsedPg.credentialGroupKey,
				state: .active,
				policy: .init(),
				spec: .postgresql(.init(
					host: parsedPg.host,
					port: parsedPg.port,
					database: parsedPg.database,
					user: parsedPg.username,
					provider: parsedPg.provider,
					mode: parsedPg.connectionMode,
					urlSyntax: .uri,
					keptParams: parsedPg.keptParameters,
					upstreamAuth: parsedPg.upstreamAuth,
					requireChannelBinding: parsedPg.requireChannelBinding,
					requireAuth: parsedPg.requireAuth,
					plaintextLoopback: parsedPg.plaintextLoopback,
					trust: .bundledRoots,
					routingOptions: parsedPg.routingOptions,
					discreteKeys: nil
				))
			)
			_ = await store.convertToBrokered(
				VaultBrokerConversionRequest(
					vaultId: project.id,
					projectLabel: project.name,
					bindings: [cfBinding, pgBinding],
					secrets: [
						.init(bindingId: cfBinding.id, secret: secretBytes("cf_canary_secret_v1_alpha")),
						.init(bindingId: pgBinding.id, secret: secretBytes("pg_canary_password_v1")),
					],
					home: store.lpmHome
				)
			)

			var revealedKeys: Set<String> = []
			let cfHost = SheetTestHost(
				VaultInspectorView(
					store: store,
					project: project,
					environments: ["live"],
					mode: .environment("live"),
					selectedKey: "CLOUDFLARE_API_TOKEN",
					revealedKeys: Binding(get: { revealedKeys }, set: { revealedKeys = $0 }),
					onClose: {},
					onCopy: { _ in },
					onDelete: { _, _ in },
					onAddElsewhere: { _, _ in },
					onRenamed: { _, _ in }
				),
				size: NSSize(width: 420, height: 760)
			)
			defer { cfHost.window.close() }
			try await cfHost.settle()

			// Masked by default; the stand-in shows on the app's stop; the pending change names both zones.
			let initialText = try await cfHost.text()
			#expect(initialText.contains("Token stored"))
			#expect(!initialText.contains("cf_canary_secret_v1_alpha"))
			#expect(initialText.contains("cf_lpm***"))
			#expect(initialText.contains("lpm.json proposes a new zone"))
			#expect(initialText.contains(DeclarativeBrokerRequestsTests.zoneA))
			#expect(initialText.contains(DeclarativeBrokerRequestsTests.zoneB))

			// Local Reveal exposes synthetic canary; lock/hideGeneration re-masks immediately.
			try await cfHost.click("Reveal")
			#expect(try await cfHost.waitForText("cf_canary_secret_v1_alpha"))

			store.valueAccess.hideRevealed()
			try await cfHost.settle()
			let remaskedText = try await cfHost.text()
			#expect(!remaskedText.contains("cf_canary_secret_v1_alpha"))

			// Inline HTTP Replace swaps secret while preserving approved zoneA path.
			try await cfHost.click("Replace token…")
			try await cfHost.settle()
			try cfHost.enterText("cf_canary_secret_v2_beta", placeholder: "Paste replacement token")
			try await cfHost.settle()
			try await cfHost.clickOnceEnabled("Save")
			#expect(try await cfHost.waitForText("Token replaced."))

			let revealedAfter = await store.revealBrokeredCredential(vaultId: project.id, bindingId: cfBinding.id)
			if case .success(let bytes) = revealedAfter {
				#expect(bytes.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } == "cf_canary_secret_v2_beta")
			} else {
				Issue.record("Expected v2 secret after inline replace")
			}

			// PostgreSQL destination change during inline Replace must open scope review sheet instead of silently swapping!
			var openedSheetTarget: BrokerConversionTarget? = nil
			let pgHost = SheetTestHost(
				VaultInspectorView(
					store: store,
					project: project,
					environments: ["live"],
					mode: .environment("live"),
					selectedKey: "DATABASE_URL",
					revealedKeys: Binding(get: { revealedKeys }, set: { revealedKeys = $0 }),
					onClose: {},
					onCopy: { _ in },
					onDelete: { _, _ in },
					onAddElsewhere: { _, _ in },
					onRenamed: { _, _ in },
					onOpenBrokerSheet: { openedSheetTarget = $0 }
				),
				size: NSSize(width: 420, height: 760)
			)
			defer { pgHost.window.close() }
			try await pgHost.settle()

			try await pgHost.click("Reveal password")
			#expect(try await pgHost.waitForText("pg_canary_password_v1"))

			try await pgHost.click("Replace connection URL…")
			try await pgHost.settle()
			try pgHost.enterText("postgresql://other_role:new_pw@db-b.example:5432/other_db", placeholder: "Paste replacement PostgreSQL URL")
			try await pgHost.settle()
			try await pgHost.clickOnceEnabled("Save")
			try await pgHost.settle()

			#expect(openedSheetTarget?.existingBindingId == pgBinding.id)
			#expect(openedSheetTarget?.prefilledReplacementSecret == "postgresql://other_role:new_pw@db-b.example:5432/other_db")
			// Original PG password must remain untouched because scope review wasn't confirmed yet!
			let pgStillV1 = await store.revealBrokeredCredential(vaultId: project.id, bindingId: pgBinding.id)
			if case .success(let bytes) = pgStillV1 {
				#expect(bytes.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } == "pg_canary_password_v1")
			} else {
				Issue.record("Expected original PG password preserved until scope review confirmed")
			}
		}

		@Test("Public-key review banner is removed, brokered table values are masked, and Make Public applies only to selected environment")
		func publicKeyReviewBannerRemovedAndTableMasksBrokeredValues() async throws {
			let project = VaultProject(
				id: "proj-no-banner",
				name: "No Banner App",
				path: "",
				environments: [
					"dev": ["DB_POOL_MAX_CONNECTIONS": "6"],
					"live": [
						"DB_POOL_MAX_CONNECTIONS": "12",
						"CLOUDFLARE_ZONE_ID": DeclarativeBrokerRequestsTests.zoneA,
					],
				]
			)
			let (store, _, _) = try await makeIsolatedStore(
				project: project,
				publicKeysByEnv: ["live": ["CLOUDFLARE_ZONE_ID"]]
			)

			// Seed active brokered binding in `live` only.
			let cfBinding = ProjectBindingsRecord.BindingRecord(
				id: "bind-cf-mask-table",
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
					pathPolicy: .allowList(allowed: [
						.init(methods: ["GET"], pathPrefix: "/client/v4/zones/\(DeclarativeBrokerRequestsTests.zoneA)/dns_records", exact: true)
					]),
					presetId: "cloudflare",
					placeholder: .prefixed(prefix: "cf_lpm_", charset: .alphanumeric, length: 40),
					upstreamTrust: .bundledRoots,
					isAdminClass: false
				))
			)
			_ = await store.convertToBrokered(
				VaultBrokerConversionRequest(
					vaultId: project.id,
					projectLabel: project.name,
					bindings: [cfBinding],
					secrets: [.init(bindingId: cfBinding.id, secret: secretBytes("cf_live_hidden_table_token"))],
					home: store.lpmHome
				)
			)

			// 1. Render VaultWorkspaceView: verify zero public-key review banner and zero stand-in prefix in table.
			let envDefaults = UserDefaults(suiteName: "dev.lpm.vault.no-banner-test")!
			let workspaceHost = SheetTestHost(
				VaultWorkspaceView(store: store)
					.environment(UpdateChecker())
					.environment(VaultAppearanceSettings(defaults: envDefaults))
					.environment(VaultQuitSettings(defaults: envDefaults)),
				size: NSSize(width: 1120, height: 700),
				keepsRequestedSize: true,
				usesHostingView: true
			)
			defer { workspaceHost.window.close() }
			try await workspaceHost.settle()

			#expect(try await workspaceHost.waitUntil { store.workspaceSnapshots[project.id] != nil })
			try await workspaceHost.settle()

			let workspaceText = try await workspaceHost.text()
			#expect(!workspaceText.contains("Review 1 key"))
			#expect(!workspaceText.contains("Keep Hidden"))
			#expect(!workspaceText.contains("Mark 1 Public"))
			#expect(!workspaceText.contains("cf_lpm***"))
			#expect(!workspaceText.contains("cf_live_hidden_table_token"))

			// Before Reveal All, VoiceOver must report the brokered matrix row as hidden.
			let contentView = try #require(workspaceHost.window.contentView)
			let cfRowBefore = AccessibilityTree.elements(in: contentView).first {
				$0.label?.hasPrefix("CLOUDFLARE_API_TOKEN,") == true
			}
			#expect(cfRowBefore?.label?.contains("values hidden") == true)

			// Pressing Reveal All reveals brokered values for the Vault owner and updates VoiceOver accurately.
			let revealAllMatrix = try await workspaceHost.waitForElement(saying: "Reveal all values")
			revealAllMatrix.press()
			#expect(try await workspaceHost.waitUntil {
				AccessibilityTree.elements(in: contentView)
					.first { $0.label?.hasPrefix("CLOUDFLARE_API_TOKEN,") == true }?
					.label?.contains("values shown") == true
			})

			// Hiding re-masks the brokered value and restores VoiceOver "values hidden".
			store.valueAccess.hideRevealed()
			try await workspaceHost.settle()
			let cfRowAfterHide = AccessibilityTree.elements(in: contentView).first {
				$0.label?.hasPrefix("CLOUDFLARE_API_TOKEN,") == true
			}
			#expect(cfRowAfterHide?.label?.contains("values hidden") == true)

			// Switch to .env.live single-environment view and verify Reveal All renders the actual secret in the Value column.
			try await workspaceHost.click(".env.live")
			try await workspaceHost.settle()
			let liveMasked = try await workspaceHost.text()
			#expect(!liveMasked.contains("cf_live_hidden_table_token"))
			let revealAllLive = try await workspaceHost.waitForElement(saying: "Reveal all values")
			revealAllLive.press()
			#expect(try await workspaceHost.waitForText("cf_live_hidden_table_token"))

			store.valueAccess.hideRevealed()
			try await workspaceHost.settle()
			let liveHiddenAgain = try await workspaceHost.text()
			#expect(!liveHiddenAgain.contains("cf_live_hidden_table_token"))

			// 2. DB_POOL_MAX_CONNECTIONS stays Hidden in dev and live; Make Public in dev applies ONLY to dev.
			#expect(store.protectionBadge(for: "DB_POOL_MAX_CONNECTIONS", in: "dev", projectId: project.id) == .hidden)
			#expect(store.protectionBadge(for: "DB_POOL_MAX_CONNECTIONS", in: "live", projectId: project.id) == .hidden)

			_ = await store.setKeysPublic(["DB_POOL_MAX_CONNECTIONS"], in: "dev", for: project)
			#expect(store.protectionBadge(for: "DB_POOL_MAX_CONNECTIONS", in: "dev", projectId: project.id) == .publicValue)
			#expect(store.protectionBadge(for: "DB_POOL_MAX_CONNECTIONS", in: "live", projectId: project.id) == .hidden)
		}

		@Test("PostgreSQL prepared sidebar updates summary for superuser override and clears it when destination changes")
		func postgresPreparedSidebarUpdatesSummaryForSuperuserOverride() async throws {
			let folder = FileManager.default.temporaryDirectory
				.appendingPathComponent("lpm-vault-sidebar-pg-override-\(UUID().uuidString)")
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: folder) }

			let json = """
			{
				"brokerRequests": {
					"version": 1,
					"environments": {
						"live": {
							"DATABASE_URL": { "presetId": "postgresql", "action": "connect-read-only" }
						}
					}
				}
			}
			"""
			try json.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)

			let project = VaultProject(
				id: "proj-sidebar-pg-override",
				name: "PG Sidebar Override App",
				path: folder.path,
				environments: ["live": ["APP_NAME": "demo"]]
			)
			let (store, _, _) = try await makeIsolatedStore(project: project)
			let stubHelper = AgentRegistrationService(controller: StubHelperController(initial: .enabled))

			var revealedKeys: Set<String> = []
			let host = SheetTestHost(
				VaultInspectorView(
					store: store,
					project: project,
					environments: ["live"],
					mode: .environment("live"),
					selectedKey: "DATABASE_URL",
					revealedKeys: Binding(get: { revealedKeys }, set: { revealedKeys = $0 }),
					onClose: {},
					onCopy: { _ in },
					onDelete: { _, _ in },
					onAddElsewhere: { _, _ in },
					onRenamed: { _, _ in },
					agentRegistration: stubHelper
				),
				size: NSSize(width: 420, height: 760)
			)
			defer { host.window.close() }
			try await host.settle()

			try host.enterText("postgresql://postgres:secret@host-a.example:5432/db_a", placeholder: "Paste read-only PostgreSQL URL (postgresql://…)")
			try await host.settle()
			let beforeOverride = try await host.text()
			#expect(beforeOverride.contains("Superuser role (postgres) requires confirmation before saving."))
			#expect(!beforeOverride.contains("Connect with a read-only role"))

			let toggle = try await host.waitForElement(saying: "Proceed with postgres anyway")
			toggle.press()
			try await host.settle()
			let afterOverride = try await host.text()
			#expect(afterOverride.contains("Connect with superuser role (override)"))
			#expect(!afterOverride.contains("Connect with a read-only role"))

			// Changing destination must reset the superuser override and revert the summary.
			try host.enterText("postgresql://postgres:secret@host-b.example:5432/db_b", placeholder: "Paste read-only PostgreSQL URL (postgresql://…)")
			try await host.settle()
			let afterDestinationChange = try await host.text()
			#expect(afterDestinationChange.contains("Superuser role (postgres) requires confirmation before saving."))
			#expect(!afterDestinationChange.contains("Connect with superuser role (override)"))
		}

		@Test("Broker binding sheet Advanced row toggles on full header click and PostgreSQL TLS picker stays within sheet width with helper banner")
		func brokerBindingSheetAdvancedToggleAndPostgresTlsStayWithinBounds() async throws {
			let project = VaultProject(
				id: "proj-pg-advanced-bounds",
				name: "PG Advanced Bounds App",
				path: "",
				environments: ["dev": ["APP_NAME": "demo"]]
			)
			let (store, _, _) = try await makeIsolatedStore(project: project)
			let parsedPg = try #require(PostgresCredentialParser.parse("postgresql://reader:pw@db-a.example:5432/app"))
			let pgBinding = ProjectBindingsRecord.BindingRecord(
				id: "bind-pg-bounds",
				generation: 1,
				environment: "dev",
				key: "DATABASE_URL",
				label: parsedPg.targetLabel,
				hiddenForm: parsedPg.hiddenDisplayForm,
				placeholderShape: "postgresql-stand-in",
				credentialGroup: parsedPg.credentialGroupKey,
				state: .active,
				policy: .init(),
				spec: .postgresql(.init(
					host: parsedPg.host,
					port: parsedPg.port,
					database: parsedPg.database,
					user: parsedPg.username,
					provider: parsedPg.provider,
					mode: parsedPg.connectionMode,
					urlSyntax: .uri,
					keptParams: parsedPg.keptParameters,
					upstreamAuth: parsedPg.upstreamAuth,
					requireChannelBinding: parsedPg.requireChannelBinding,
					requireAuth: parsedPg.requireAuth,
					plaintextLoopback: parsedPg.plaintextLoopback,
					trust: .bundledRoots,
					routingOptions: parsedPg.routingOptions,
					discreteKeys: nil
				))
			)
			_ = await store.convertToBrokered(
				VaultBrokerConversionRequest(
					vaultId: project.id,
					projectLabel: project.name,
					bindings: [pgBinding],
					secrets: [.init(bindingId: pgBinding.id, secret: secretBytes("pw"))],
					home: store.lpmHome
				)
			)
			let helperOff = AgentRegistrationService(controller: StubHelperController(initial: .notRegistered))

			let host = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(
						projectId: project.id,
						environment: "dev",
						key: "DATABASE_URL",
						existingBindingId: pgBinding.id
					),
					agentRegistration: helperOff
				),
				size: NSSize(width: 600, height: 640)
			)
			defer { host.window.close() }
			try await host.settle()

			// Clicking the "Advanced" header button (not just a chevron) must expand TLS Trust.
			let beforeExpand = try await host.text()
			#expect(!beforeExpand.contains("TLS TRUST"))
			try await host.click("Advanced")
			#expect(try await host.waitForText("TLS TRUST"))

			// Expanding PostgreSQL TLS with the helper banner visible must never widen or clip the left edge.
			let contentView = try #require(host.window.contentView)
			contentView.layoutSubtreeIfNeeded()
			let removeButton = try #require(
				AccessibilityTree.elements(in: contentView).first { $0.label == "Remove Binding…" }
			)
			let removeCenter = AccessibilityTree.center(of: removeButton, in: host.window)
			#expect(removeCenter.x > 0 && removeCenter.x < contentView.bounds.width)
			let advancedToggle = try #require(
				AccessibilityTree.elements(in: contentView).first { $0.label == "Advanced" }
			)
			#expect(advancedToggle.value == "Expanded")
		}

		@Test("Prepared row with zero stored values omits reveal state and action in All Keys after Reveal All")
		func preparedZeroValueRowOmitsRevealStateAfterRevealAll() async throws {
			let folder = FileManager.default.temporaryDirectory
				.appendingPathComponent("lpm-vault-prepared-vo-\(UUID().uuidString)")
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: folder) }

			let json = """
			{
				"brokerRequests": {
					"version": 1,
					"environments": {
						"dev": {
							"DATABASE_URL": { "presetId": "postgresql", "action": "connect-read-only" }
						}
					}
				}
			}
			"""
			try json.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)

			let project = VaultProject(
				id: "proj-prepared-vo",
				name: "Prepared VO App",
				path: folder.path,
				environments: [
					"dev": ["APP_SECRET": "dev_secret_value"],
					"live": ["APP_SECRET": "live_secret_value"],
				]
			)
			let (store, _, _) = try await makeIsolatedStore(project: project)
			let envDefaults = UserDefaults(suiteName: "dev.lpm.vault.prepared-vo-test")!
			let host = SheetTestHost(
				VaultWorkspaceView(store: store)
					.environment(UpdateChecker())
					.environment(VaultAppearanceSettings(defaults: envDefaults))
					.environment(VaultQuitSettings(defaults: envDefaults)),
				size: NSSize(width: 1120, height: 700),
				keepsRequestedSize: true,
				usesHostingView: true
			)
			defer { host.window.close() }
			#expect(try await host.waitUntil { store.workspaceSnapshots[project.id] != nil })
			try await host.settle()

			let revealAll = try await host.waitForElement(saying: "Reveal all values")
			revealAll.press()
			try await host.settle()

			let contentView = try #require(host.window.contentView)
			let dbRow = try #require(
				AccessibilityTree.elements(in: contentView).first {
					$0.label?.hasPrefix("DATABASE_URL,") == true
				}
			)
			let label = try #require(dbRow.label)
			#expect(label.contains("set in 0 of 2 environments"))
			#expect(label.contains("prepared"))
			#expect(!label.contains("values shown"))
			#expect(!label.contains("values hidden"))
		}
	}
}
