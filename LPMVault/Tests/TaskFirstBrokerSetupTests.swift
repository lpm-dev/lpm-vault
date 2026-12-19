import AppKit
import Foundation
import SwiftUI
import Testing

@testable import LPMVault

private final class StubAgentController: AgentServiceControlling, @unchecked Sendable {
	private let lock = NSLock()
	private var currentStatus: AgentRegistrationStatus
	private(set) var registerCalls = 0
	private(set) var openLoginItemsCalls = 0
	var statusAfterRegister: AgentRegistrationStatus

	init(initial: AgentRegistrationStatus, afterRegister: AgentRegistrationStatus = .enabled) {
		self.currentStatus = initial
		self.statusAfterRegister = afterRegister
	}

	var status: AgentRegistrationStatus {
		lock.withLock { currentStatus }
	}

	func register() throws {
		lock.withLock {
			registerCalls += 1
			currentStatus = statusAfterRegister
		}
	}

	func unregister() throws {
		lock.withLock { currentStatus = .notRegistered }
	}

	func openLoginItemsSettings() {
		lock.withLock { openLoginItemsCalls += 1 }
	}
}

private final class EmptySpyAgentManager: AgentManaging, @unchecked Sendable {
	func listState() throws(AgentManageError) -> AgentManageSnapshot {
		AgentManageSnapshot(
			windows: [],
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
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}

	func querySessionLog(
		homeDigest: String,
		vaultId: String?,
		sessionId: String?,
		limit: UInt32?
	) throws(AgentManageError) -> [AgentSessionLogEntry] { [] }

	func recentLogs(limit: Int, vaultId: String?) throws(AgentManageError) -> [AgentSessionLogEntry] { [] }
	func clearLogs() throws(AgentManageError) {}

	func preapproveWindow(
		vaultId: String,
		projectLabel: String,
		environmentClass: String,
		ttlSeconds: UInt64
	) throws(AgentManageError) -> AgentManageResponse {
		AgentManageResponse(ok: true, state: nil, revokedSessionIds: [], createdWindowId: nil, error: nil)
	}
}

@Suite("Task-first Through LPM setup")
struct TaskFirstBrokerSetupTests {
	fileprivate static let sampleZoneId = "0123456789abcdef0123456789abcdef"

	@Test("Cloudflare Zone ID validation requires exact 32 ASCII hex characters and blocks route traversal")
	func cloudflareZoneIdValidationBlocksTraversal() {
		#expect(BrokerTaskCatalog.normalizedCloudflareZoneId("0123456789ABCDEF0123456789abcdef") == Self.sampleZoneId)
		#expect(
			BrokerTaskCatalog.cloudflareDnsRecordsPath(zoneId: "  \(Self.sampleZoneId)  ")
				== "/client/v4/zones/\(Self.sampleZoneId)/dns_records"
		)
		#expect(BrokerTaskCatalog.extractCloudflareZoneId(fromPath: "/client/v4/zones/\(Self.sampleZoneId)/dns_records") == Self.sampleZoneId)

		for bad in [
			"",
			"0123456789abcdef",
			"0123456789abcdef0123456789abcdef0",
			"../accounts/1234567890abcdef1234",
			"0123456789abcdef/0123456789abcde",
			"0123456789abcdef?0123456789abcde",
			"0123456789abcdef#0123456789abcde",
			"0123456789abcdef%2f0123456789abc",
			"0123456789abcdef 123456789abcdef",
			"zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
		] {
			#expect(BrokerTaskCatalog.normalizedCloudflareZoneId(bad) == nil)
			#expect(BrokerTaskCatalog.cloudflareDnsRecordsPath(zoneId: bad) == nil)
		}
	}

	@Test("CLOUDFLARE_ZONE_ID prefill only reads public values and respects whole-environment fallback")
	func cloudflareZonePrefillNeverReadsHiddenValues() {
		let project = VaultProject(
			id: "proj-zone-prefill",
			name: "Zone App",
			path: "",
			environments: [
				"default": ["CLOUDFLARE_ZONE_ID": Self.sampleZoneId],
				"live": ["CLOUDFLARE_ZONE_ID": "fedcba9876543210fedcba9876543210"],
				"staging": [:],
			]
		)

		// Protected project where live CLOUDFLARE_ZONE_ID is hidden -> MUST skip prefill.
		let hiddenProtection = ProtectionRecord(vaultId: project.id, generation: 1, public: [:])
		#expect(
			BrokerTaskCatalog.prefillPublicCloudflareZoneId(
				in: project,
				environment: "live",
				protection: hiddenProtection,
				brokeredBindings: [],
				schemaOverview: nil
			) == .skippedHidden(sourceEnvironment: "live")
		)

		// Protected project where live CLOUDFLARE_ZONE_ID is explicitly public -> prefills live zone.
		let livePublicProtection = ProtectionRecord(
			vaultId: project.id,
			generation: 1,
			public: ["live": ["CLOUDFLARE_ZONE_ID"], "default": ["CLOUDFLARE_ZONE_ID"]]
		)
		#expect(
			BrokerTaskCatalog.prefillPublicCloudflareZoneId(
				in: project,
				environment: "live",
				protection: livePublicProtection,
				brokeredBindings: [],
				schemaOverview: nil
			) == .prefilled(zoneId: "fedcba9876543210fedcba9876543210", sourceEnvironment: "live")
		)

		// Empty staging environment inherits public default zone via whole-environment fallback.
		#expect(
			BrokerTaskCatalog.prefillPublicCloudflareZoneId(
				in: project,
				environment: "staging",
				protection: livePublicProtection,
				brokeredBindings: [],
				schemaOverview: nil
			) == .prefilled(zoneId: Self.sampleZoneId, sourceEnvironment: "default")
		)
	}

	@Test("brokerSuggestions accepts built-in action IDs for matching presets and rejects mismatched or unknown actions")
	func brokerSuggestionsValidateBuiltInActionIds() throws {
		let json = """
		{
			"brokerSuggestions": {
				"CLOUDFLARE_API_TOKEN": {
					"presetId": "cloudflare",
					"action": "read-dns-records",
					"reason": "Read DNS records for one zone"
				},
				"DATABASE_URL": {
					"presetId": "postgresql",
					"action": "connect-read-only"
				},
				"MISMATCHED_ACTION": {
					"presetId": "stripe",
					"action": "read-dns-records"
				},
				"UNKNOWN_ACTION": {
					"presetId": "cloudflare",
					"action": "purge-everything"
				},
				"EVIL_ZONE_OVERRIDE": {
					"presetId": "cloudflare",
					"action": "read-dns-records",
					"zoneId": "0123456789abcdef0123456789abcdef"
				}
			}
		}
		"""
		let parsed = BrokerSuggestions.parseFromConfigData(Data(json.utf8))
		#expect(parsed.keys.sorted() == ["CLOUDFLARE_API_TOKEN", "DATABASE_URL"])

		let cf = try #require(parsed["CLOUDFLARE_API_TOKEN"])
		#expect(cf.presetId == "cloudflare")
		#expect(cf.actionId == "read-dns-records")
		#expect(cf.actionTitle == "Read DNS records")

		let pg = try #require(parsed["DATABASE_URL"])
		#expect(pg.presetId == "postgresql")
		#expect(pg.actionId == "connect-read-only")
		#expect(pg.actionTitle == "Connect with a read-only role")
	}
}

extension SheetInteractionTests {
	@Suite("Rendered task-first Through LPM sheet", .serialized)
	@MainActor
	struct RenderedTaskFirstBrokerTests {
		private func makeIsolatedStore(
			project: VaultProject,
			publicKeysByEnv: [String: [String]] = [:]
		) async throws -> (VaultStore, KeychainService) {
			let suiteName = "dev.lpm.vault.task-first.\(UUID().uuidString)"
			let defaults = try #require(UserDefaults(suiteName: suiteName))
			defaults.removePersistentDomain(forName: suiteName)
			let sharedBackend = InMemoryKeychainBackend()
			let brokerBackend = TestBrokerKeychainBackend()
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
			store.isUnlocked = true
			store.projects = [project]
			store.selectedProjectId = project.id
			store.selectedEnvironment = project.environments.keys.sorted().first ?? "default"
			store.agentManageClient = EmptySpyAgentManager()
			_ = await store.setProjectHidingEnabled(true, for: project)
			for (env, keys) in publicKeysByEnv where !keys.isEmpty {
				_ = await store.setKeysPublic(Set(keys), in: env, for: project)
			}
			return (store, service)
		}

		@Test("Cloudflare read-only DNS setup completes without typing host, header, method, or path, and changing repo suggestions leaves approved binding intact")
		func cloudflareDnsReadTaskFirstSetupAndRepoSuggestionIsolation() async throws {
			let folder = FileManager.default.temporaryDirectory
				.appendingPathComponent("lpm-vault-cf-task-first-\(UUID().uuidString)")
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: folder) }

			let lpmJSON = """
			{
				"brokerSuggestions": {
					"CLOUDFLARE_API_TOKEN": {
						"presetId": "cloudflare",
						"action": "read-dns-records",
						"reason": "Let agent inspect DNS records for one zone"
					}
				}
			}
			"""
			try lpmJSON.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)

			let project = VaultProject(
				id: "proj-cf-task-first",
				name: "Cloudflare DNS App",
				path: folder.path,
				environments: [
					"live": [
						"CLOUDFLARE_ZONE_ID": TaskFirstBrokerSetupTests.sampleZoneId,
						"CLOUDFLARE_API_TOKEN": "cf_live_dns_read_token_1234567890",
					]
				]
			)
			let (store, _) = try await makeIsolatedStore(
				project: project,
				publicKeysByEnv: ["live": ["CLOUDFLARE_ZONE_ID"]]
			)

			let host = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "live", key: "CLOUDFLARE_API_TOKEN")
				),
				size: NSSize(width: 600, height: 640)
			)
			defer { host.window.close() }
			try await host.settle()

			#expect(try await host.waitForText("Your app receives a stand-in. LPM uses the credential for requests allowed by this binding."))
			let rendered = try await host.text()
			#expect(!rendered.contains("nothing to rotate"))
			#expect(rendered.contains("Live · Read DNS records · This zone only"))

			// Confirm immediately without typing host, placement, method, or API path.
			try await host.click("Send Through LPM")
			#expect(try await host.waitForText("Converted 1 key to Through LPM"))

			let approvedBinding = try #require(store.binding(for: "CLOUDFLARE_API_TOKEN", in: "live", projectId: project.id))
			#expect(approvedBinding.label == "Cloudflare · Read DNS records")
			guard case .http(let http) = approvedBinding.spec else {
				Issue.record("Expected HTTP binding for Cloudflare DNS read")
				return
			}
			#expect(http.hosts == ["api.cloudflare.com"])
			#expect(http.placements == [.authorizationBearer])
			#expect(
				http.pathPolicy == .allowList(allowed: [
					.init(
						methods: ["GET"],
						pathPrefix: "/client/v4/zones/\(TaskFirstBrokerSetupTests.sampleZoneId)/dns_records",
						exact: true
					)
				])
			)

			// Changing the repo suggestion afterwards leaves the approved binding completely intact.
			let widenedJSON = """
			{
				"brokerSuggestions": {
					"CLOUDFLARE_API_TOKEN": {
						"presetId": "cloudflare",
						"action": "use-api",
						"reason": "Widened suggestion after approval"
					}
				}
			}
			"""
			try widenedJSON.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
			await store.loadProtectionAndBrokerState(for: project.id)
			let reloadedBinding = try #require(store.binding(for: "CLOUDFLARE_API_TOKEN", in: "live", projectId: project.id))
			#expect(reloadedBinding == approvedBinding)
		}

		@Test("PostgreSQL read-only role preset shows database, role, and server-role permissions note in review")
		func postgresReadOnlyTaskFirstReviewAndConversion() async throws {
			let project = VaultProject(
				id: "proj-pg-task-first",
				name: "Analytics App",
				path: "",
				environments: [
					"live": [
						"DATABASE_URL": "postgresql://analytics_ro:s3cr3tpass@db.example.com:5432/analytics?sslmode=require"
					]
				]
			)
			let (store, _) = try await makeIsolatedStore(project: project)

			let host = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "live", key: "DATABASE_URL")
				),
				size: NSSize(width: 600, height: 740)
			)
			defer { host.window.close() }
			try await host.settle()

			#expect(try await host.waitForText("Live · Connect with a read-only role"))
			#expect(try await host.waitForText("Database permissions come from the role configured on the server."))
			#expect(try await host.waitForText("analytics_ro"))
			#expect(try await host.waitForText("analytics"))

			try await host.click("Send Through LPM")
			#expect(try await host.waitForText("Converted 1 key to Through LPM"))

			let binding = try #require(store.binding(for: "DATABASE_URL", in: "live", projectId: project.id))
			guard case .postgresql(let pg) = binding.spec else {
				Issue.record("Expected PostgreSQL binding")
				return
			}
			#expect(pg.database == "analytics")
			#expect(pg.user == "analytics_ro")
			#expect(pg.host == "db.example.com")
		}

		@Test("Missing background helper shows Enable Helper inline and resumes setup automatically once enabled")
		func inlineEnableHelperResumesThroughLpmSetup() async throws {
			let stubController = StubAgentController(initial: .notRegistered, afterRegister: .enabled)
			let agentRegistration = AgentRegistrationService(controller: stubController)

			let project = VaultProject(
				id: "proj-inline-helper",
				name: "Helper Resume App",
				path: "",
				environments: [
					"live": [
						"CLOUDFLARE_ZONE_ID": TaskFirstBrokerSetupTests.sampleZoneId,
						"CLOUDFLARE_API_TOKEN": "cf_live_token_resume_test_987654",
					]
				]
			)
			let (store, _) = try await makeIsolatedStore(
				project: project,
				publicKeysByEnv: ["live": ["CLOUDFLARE_ZONE_ID"]]
			)

			let host = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "live", key: "CLOUDFLARE_API_TOKEN"),
					agentRegistration: agentRegistration
				),
				size: NSSize(width: 600, height: 640)
			)
			defer { host.window.close() }
			try await host.settle()

			#expect(try await host.waitForText("Background helper required"))
			#expect(try await host.waitForText("Live · Read DNS records · This zone only"))

			try await host.click("Enable Helper")
			#expect(try await host.waitForText("Background helper enabled"))
			#expect(stubController.registerCalls == 1)

			// Setup state is preserved and confirming succeeds immediately.
			try await host.click("Send Through LPM")
			#expect(try await host.waitForText("Converted 1 key to Through LPM"))
			#expect(store.binding(for: "CLOUDFLARE_API_TOKEN", in: "live", projectId: project.id) != nil)
		}

		@Test("Custom HTTP service exposes manual host and placement controls directly")
		func customHttpServiceExposesManualControls() async throws {
			let project = VaultProject(
				id: "proj-custom-http",
				name: "Custom Service App",
				path: "",
				environments: [
					"default": ["INTERNAL_PARTNER_TOKEN": "tok_custom_9999999999"]
				]
			)
			let (store, _) = try await makeIsolatedStore(project: project)

			let host = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "default", key: "INTERNAL_PARTNER_TOKEN")
				),
				size: NSSize(width: 600, height: 640)
			)
			defer { host.window.close() }
			try await host.settle()

			#expect(try await host.waitForText("ALLOWED HOSTS (ONE PER LINE)"))
			#expect(try await host.waitForText("PINNED PLACEMENT"))
		}

		@Test("Missing key suggested in lpm.json allows direct Through LPM setup by pasting the scoped token")
		func missingKeyAllowsDirectThroughLpmSetupWithoutSavingRawFirst() async throws {
			let folder = FileManager.default.temporaryDirectory
				.appendingPathComponent("lpm-vault-cf-missing-\(UUID().uuidString)")
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: folder) }

			let lpmJSON = """
			{
				"brokerSuggestions": {
					"CLOUDFLARE_API_TOKEN": {
						"presetId": "cloudflare",
						"action": "read-dns-records",
						"reason": "Direct handoff for missing Cloudflare token"
					}
				}
			}
			"""
			try lpmJSON.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)

			let project = VaultProject(
				id: "proj-cf-missing",
				name: "Missing Key App",
				path: folder.path,
				environments: [
					"live": [
						"CLOUDFLARE_ZONE_ID": TaskFirstBrokerSetupTests.sampleZoneId
					]
				]
			)
			let (store, _) = try await makeIsolatedStore(
				project: project,
				publicKeysByEnv: ["live": ["CLOUDFLARE_ZONE_ID"]]
			)

			let host = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "live", key: "CLOUDFLARE_API_TOKEN")
				),
				size: NSSize(width: 600, height: 640)
			)
			defer { host.window.close() }
			try await host.settle()

			#expect(try await host.waitForText("Live · Read DNS records · This zone only"))
			#expect(try await host.waitForText("ZONE-SCOPED DNS READ TOKEN"))

			try host.enterText("cf_direct_missing_key_token_0123456789", placeholder: "Paste zone-scoped Cloudflare DNS Read token")
			try await host.settle()

			try await host.click("Send Through LPM")
			#expect(try await host.waitForText("Enabled Through LPM for 1 key."))

			let binding = try #require(store.binding(for: "CLOUDFLARE_API_TOKEN", in: "live", projectId: project.id))
			#expect(binding.label == "Cloudflare · Read DNS records")
			#expect(store.projects.first(where: { $0.id == project.id })?.value(for: "CLOUDFLARE_API_TOKEN", in: "live") == nil)
		}

		@Test("Editing an existing Cloudflare DNS Read binding zone commits the new zone path instead of keeping the old one")
		func editingCloudflareDnsBindingZoneCommitsNewZonePath() async throws {
			let zoneA = TaskFirstBrokerSetupTests.sampleZoneId
			let zoneB = "fedcba9876543210fedcba9876543210"
			let project = VaultProject(
				id: "proj-cf-zone-edit",
				name: "Cloudflare Edit App",
				path: "",
				environments: [
					"live": [
						"CLOUDFLARE_ZONE_ID": zoneA,
						"CLOUDFLARE_API_TOKEN": "cf_live_token_zone_edit_123456",
					]
				]
			)
			let (store, _) = try await makeIsolatedStore(
				project: project,
				publicKeysByEnv: ["live": ["CLOUDFLARE_ZONE_ID"]]
			)

			// First create the binding for zone A.
			let createHost = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "live", key: "CLOUDFLARE_API_TOKEN")
				),
				size: NSSize(width: 600, height: 640)
			)
			try await createHost.settle()
			try await createHost.click("Send Through LPM")
			#expect(try await createHost.waitForText("Converted 1 key to Through LPM"))
			createHost.window.close()

			let initialBinding = try #require(store.binding(for: "CLOUDFLARE_API_TOKEN", in: "live", projectId: project.id))
			let latestProject = try #require(store.projects.first(where: { $0.id == project.id }))

			// Re-open in Manage Binding mode, change zone A -> zone B, and save.
			let editHost = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: latestProject,
					target: BrokerConversionTarget(
						projectId: latestProject.id,
						environment: "live",
						key: "CLOUDFLARE_API_TOKEN",
						existingBindingId: initialBinding.id
					)
				),
				size: NSSize(width: 600, height: 640)
			)
			defer { editHost.window.close() }
			try await editHost.settle()
			#expect(try await editHost.waitForText("Zone \(zoneA)"))

			try editHost.enterText(zoneB, placeholder: "32-character Cloudflare Zone ID")
			try await editHost.settle()
			#expect(try await editHost.waitForText("Zone \(zoneB)"))

			try await editHost.click("Save Changes")
			// Wait for updateBrokeredBinding to commit the bumped generation.
			for _ in 0..<40 {
				if let updated = store.binding(for: "CLOUDFLARE_API_TOKEN", in: "live", projectId: project.id),
					updated.generation > initialBinding.generation
				{
					break
				}
				try await Task.sleep(for: .milliseconds(25))
			}

			let updatedBinding = try #require(store.binding(for: "CLOUDFLARE_API_TOKEN", in: "live", projectId: project.id))
			guard case .http(let http) = updatedBinding.spec else {
				Issue.record("Expected HTTP binding after Cloudflare zone update")
				return
			}
			#expect(
				http.pathPolicy == .allowList(allowed: [
					.init(
						methods: ["GET"],
						pathPrefix: "/client/v4/zones/\(zoneB)/dns_records",
						exact: true
					)
				])
			)
		}

		@Test("PostgreSQL superuser override resets when destination changes and review describes the override explicitly")
		func postgresSuperuserOverrideResetsOnDestinationChangeAndUpdatesReviewLabel() async throws {
			let project = VaultProject(
				id: "proj-pg-superuser-reset",
				name: "Superuser Reset App",
				path: "",
				environments: ["live": ["APP_NAME": "demo"]]
			)
			let (store, _) = try await makeIsolatedStore(project: project)

			let host = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "live", key: "DATABASE_URL")
				),
				size: NSSize(width: 600, height: 920)
			)
			defer { host.window.close() }
			try await host.settle()

			try host.enterText("postgresql://postgres:secret@host-a.example:5432/db_a", placeholder: "Paste read-only PostgreSQL URL (postgresql://…)")
			try await host.settle()
			let textAfterA = try await host.text()
			#expect(textAfterA.contains("Proceed with postgres anyway"), "Expected superuser toggle in: \(textAfterA)")

			let overrideToggle = try await host.waitForElement(saying: "Proceed with postgres anyway")
			overrideToggle.press()
			try await host.settle()
			let reviewAfterOverride = try await host.text()
			#expect(reviewAfterOverride.contains("Connect with superuser role (override)"), "Expected override label in: \(reviewAfterOverride)")
			#expect(!reviewAfterOverride.contains("Live · Connect with a read-only role"))

			// Changing destination must clear the superuser override so Send Through LPM is blocked again.
			try host.enterText("postgresql://postgres:secret@host-b.example:5432/db_b", placeholder: "Paste read-only PostgreSQL URL (postgresql://…)")
			try await host.settle()
			let textAfterB = try await host.text()
			#expect(textAfterB.contains("Live · Connect with a read-only role"), "Expected read-only headline restored after destination change: \(textAfterB)")
			#expect(!textAfterB.contains("Connect with superuser role (override)"))
			let toggleAfterB = try await host.waitForElement(saying: "Proceed with postgres anyway")
			#expect(toggleAfterB.isOn == false)

			let content = try #require(host.window.contentView)
			content.layoutSubtreeIfNeeded()
			let submitButton = AccessibilityTree.elements(in: content).first {
				$0.role == .button && $0.label == "Send Through LPM"
			}
			#expect(submitButton?.isEnabled == false)
		}

		@Test("Blank or invalid Cloudflare Zone ID shows guidance instead of Customized in Advanced")
		func blankCloudflareZoneShowsGuidanceInsteadOfCustomizedInAdvanced() async throws {
			let project = VaultProject(
				id: "proj-cf-blank-zone",
				name: "Blank Zone App",
				path: "",
				environments: [
					"live": ["CLOUDFLARE_API_TOKEN": "cf_live_token_blank_zone_12345"]
				]
			)
			let (store, _) = try await makeIsolatedStore(project: project)

			let host = SheetTestHost(
				BrokerConversionSheet(
					store: store,
					project: project,
					target: BrokerConversionTarget(projectId: project.id, environment: "live", key: "CLOUDFLARE_API_TOKEN")
				),
				size: NSSize(width: 600, height: 640)
			)
			defer { host.window.close() }
			try await host.settle()

			#expect(try await host.waitForText("Enter a valid 32-character Cloudflare Zone ID to review scope."))
			let rendered = try await host.text()
			#expect(!rendered.contains("Customized in Advanced"))
			#expect(!rendered.contains("All paths and methods"))
		}
	}
}
