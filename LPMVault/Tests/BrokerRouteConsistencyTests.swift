import AppKit
import Foundation
import SwiftUI
import Testing

@testable import LPMVault

@Suite("Broker routes: one answer on every surface")
struct BrokerRouteConsistencyTests {
	private static let project = VaultProject(id: "route-consistency", name: "Route Consistency", path: "",
		environments: ["live": ["CLOUDFLARE_ZONE_ID": BrokerRouteFixture.zoneB]])
	private static let publicZone = ProtectionRecord(vaultId: project.id, generation: 1, public: ["live": ["CLOUDFLARE_ZONE_ID"]], destinations: [])

	private static func folder(_ json: String) throws -> URL {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-vault-route-consistency-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		try json.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
		return folder
	}

	private static func http(
		_ binding: ProjectBindingsRecord.BindingRecord, presetId: String?, policy: ProjectBindingsRecord.HttpPathPolicy
	) -> (ProjectBindingsRecord.BindingRecord, BrokerRequestProposal) {
		var bound = binding
		guard case .http(var spec) = bound.spec else { return (bound, .postgresql(.init(actionId: "connect", readOnlyRoleExpected: false, secretInputPrompt: ""))) }
		spec.presetId = presetId
		spec.pathPolicy = policy
		bound.spec = .http(spec)
		let proposal = BrokerRequestProposal.http(BrokerRequestHttpProposal(
			presetId: nil, actionId: BrokerTaskCatalog.customActionId, displayName: "Custom HTTP service", bindingLabel: "x",
			hosts: spec.hosts, placements: spec.placements, pathPolicy: policy, isAdminClass: false,
			isBroadGrant: { if case .denyList = policy { true } else { false } }(), restrictTo: nil, cloudflareZoneId: nil,
			secretInputPrompt: ""))
		return (bound, proposal)
	}

	@Test("a scope is pending exactly when the review can name what changes")
	func pendingMeansAChangeToShow() {
		let base = BrokerRouteFixture.cloudflareBinding(zone: BrokerRouteFixture.zoneA)
		let cases: [(String, ProjectBindingsRecord.BindingRecord, BrokerRequestProposal)] = [
			{
				let (binding, _) = Self.http(base, presetId: nil, policy: .allowList(allowed: [.init(methods: ["GET", "GET"], pathPrefix: "/a", exact: true)]))
				let (_, proposal) = Self.http(base, presetId: nil, policy: .allowList(allowed: [.init(methods: ["GET"], pathPrefix: "/a", exact: true)]))
				return ("repeated methods", binding, proposal)
			}(),
			{
				let (binding, _) = Self.http(base, presetId: nil, policy: .denyList(denied: [.init(methods: ["POST"], pathPrefix: "/admin", exact: false)]))
				let (_, proposal) = Self.http(base, presetId: nil, policy: .denyList(denied: [.init(methods: [], pathPrefix: "/admin", exact: false)]))
				return ("denied methods", binding, proposal)
			}(),
			{
				let (binding, _) = Self.http(base, presetId: "no-such-provider", policy: .denyList(denied: []))
				let (_, proposal) = Self.http(base, presetId: nil, policy: .denyList(denied: []))
				return ("unknown provider", binding, proposal)
			}(),
		]
		for (name, binding, proposal) in cases {
			let pending = !BrokerRequests.matchesApprovedBinding(binding, proposal: proposal)
			let fields = BrokerScope(binding: binding).changes(to: BrokerScope(proposal: proposal, environment: binding.environment))
			#expect(pending == !fields.isEmpty, "\(name): pending \(pending), changes \(fields)")
		}
	}

	@Test("a held binding's pending change counts in the table and the sidebar as in the inspector")
	func heldBindingPendingChange() throws {
		let folder = try Self.folder(BrokerRouteFixture.lpmJSON)
		defer { try? FileManager.default.removeItem(at: folder) }
		var held = BrokerRouteFixture.cloudflareBinding(zone: BrokerRouteFixture.zoneA)
		held.state = .held(reason: "stand-in sent elsewhere")
		let route = try #require(BrokerRoutes.routes(in: "live", project: Self.project, folder: folder.path, protection: Self.publicZone,
			bindings: [held], schemaOverview: nil)["CLOUDFLARE_API_TOKEN"])
		#expect(route.hasPendingChange)
		#expect(VaultKeyAccess(route: route, badge: .throughLPM).notes == [.held, .changePending])
		#expect(BrokerRoutes.environmentsWithPendingChanges(project: Self.project, folder: folder.path, protection: Self.publicZone,
			bindings: [held], schemaOverview: nil) == ["live"])
	}

	@Test("an lpm.json whose brokerRequests can't be read names no key, in routes or in the inspector's requests")
	func documentErrorNamesNoKey() throws {
		for json in [
			#"{"brokerRequests":{"version":2,"environments":{}}}"#,
			#"{"brokerRequests":{"version":1,"environments":{"live":"not an object"}}}"#,
		] {
			let folder = try Self.folder(json)
			defer { try? FileManager.default.removeItem(at: folder) }
			let request = BrokerRequests.resolve(key: "DB_POOL_MAX_CONNECTIONS", inEnvironment: "live", project: Self.project, folder: folder.path,
				protection: nil, brokeredBindings: [], schemaOverview: nil)
			#expect(request == nil || request?.isDocumentLevel == true)
			#expect(BrokerRoutes.routes(in: "live", project: Self.project, folder: folder.path, protection: nil, bindings: [], schemaOverview: nil).isEmpty)
		}
	}

	@Test("an approved scope's display form names its hosts as a new binding's does")
	func approvedHiddenFormMatchesNewBinding() throws {
		let document = BrokerRequests.parseFromConfigData(Data("""
			{"brokerRequests":{"version":1,"environments":{"live":{"CLOUDFLARE_API_TOKEN":{"custom":{
				"hosts":["a.example.com","b.example.com","c.example.com"],"placement":{"kind":"bearer"}}}}}}}
			""".utf8))
		var binding = BrokerRouteFixture.cloudflareBinding(zone: BrokerRouteFixture.zoneA)
		if case .http(var spec) = binding.spec { spec.presetId = nil; binding.spec = .http(spec) }
		let request = try #require(BrokerRequests.evaluate(document: document, key: "CLOUDFLARE_API_TOKEN", environment: "live",
			project: Self.project, protection: nil, brokeredBindings: [binding], schemaOverview: nil))
		let review = try #require(BrokerScopeReviewSheet.Review(binding: binding, request: request))
		let approved = try #require(review.approvedBinding(from: binding))
		guard case .http(let proposal) = request.proposal else { Issue.record("Expected an HTTP proposal"); return }
		let fresh = proposal.makeBindingRecord(key: "CLOUDFLARE_API_TOKEN", environment: "live", rawSecretForPlaceholder: "x",
			customPlaceholderPrefix: binding.placeholderShape)
		#expect(approved.hiddenForm.components(separatedBy: " → ").last == fresh.hiddenForm.components(separatedBy: " → ").last)
		#expect(approved.hiddenForm == "cf_lpm*** → a.example.com +2")
	}

	@Test("the review reads permission paths whole to VoiceOver, both sides when they read differently")
	func reviewSpeaksWholePaths() throws {
		let change = BrokerScopeChange(
			approved: BrokerScope(binding: BrokerRouteFixture.cloudflareBinding(zone: BrokerRouteFixture.zoneA)),
			proposed: BrokerScope(binding: BrokerRouteFixture.cloudflareBinding(zone: BrokerRouteFixture.zoneB)))
		let permissions = try #require(BrokerScopeReviewSheet.rows(for: change).first { $0.title == "Permissions" })
		#expect(permissions.spokenLabel.contains("/client/v4/zones/\(BrokerRouteFixture.zoneA)/dns_records"))
		#expect(permissions.spokenLabel.contains("/client/v4/zones/\(BrokerRouteFixture.zoneB)/dns_records"))
	}

	@Test("an access reads Through LPM with LPM's capitals")
	func accessSpokenCasing() {
		let access = VaultKeyAccess(route: VaultBrokerRoute(state: .open, destination: "api.example.com", storesValue: false,
			binding: nil, request: nil), badge: .throughLPM)
		#expect(access.spokenText == "through LPM to api.example.com")
	}

	@MainActor
	@Test("the Access column is at least as wide as its symbol and its widest status")
	func accessColumnFitsItsWidestNote() {
		#expect(VaultTableColumn.access.minimumWidth >= VaultAccessCell.narrowestWidth)
	}
}

extension SheetInteractionTests {
	@Suite("Broker routes agree across the inspector, the table and the review", .serialized)
	@MainActor
	struct BrokerRouteConsistencyInteractionTests {
		private func inspector(_ made: BrokerRouteFixture.Made, mode: VaultWorkspaceMode, key: String,
			helper: any AgentServiceControlling = EnabledHelperController()) -> some View
		{
			VaultInspectorView(
				store: made.store,
				project: made.store.projects.first { $0.id == made.project.id } ?? made.project,
				environments: ["dev", "live"],
				mode: mode,
				selectedKey: key,
				revealedKeys: .constant([]),
				onClose: {},
				onCopy: { _ in },
				onDelete: { _, _ in },
				onAddElsewhere: { _, _ in },
				onRenamed: { _, _ in },
				onOpenBrokerSheet: { _ in },
				agentRegistration: AgentRegistrationService(controller: helper)
			)
		}

		private func review(_ made: BrokerRouteFixture.Made) -> some View {
			BrokerScopeReviewSheet(store: made.store, project: made.project, target: BrokerConversionTarget(
				projectId: made.project.id, environment: "live", key: "CLOUDFLARE_API_TOKEN",
				existingBindingId: BrokerRouteFixture.cloudflareBindingID, purpose: .reviewScopeChange))
		}

		@Test("confirming the zone checks it against lpm.json's, never puts another zone in its place, and typing it reads nothing")
		func zoneConfirmationConfirms() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(review(made), size: NSSize(width: 640, height: 640))
			defer { host.window.close() }
			#expect(try await host.waitForText("Approve scope change"))
			try await host.settle()
			let folder = made.store.projectFolder(for: made.project)
			let reads = BrokerRequests.folderReads(of: folder)
			let other = "abcdefabcdefabcdefabcdefabcdefab"

			try host.enterText(other, placeholder: "32-character Cloudflare Zone ID")
			#expect(try await host.waitForText("doesn’t match the zone lpm.json asks for"))
			#expect(try await host.waitForElement(saying: "Approve change").isEnabledNow == false)
			#expect(try await host.text().contains("Zone, changed: approved now \(BrokerRouteFixture.zoneA); proposed \(BrokerRouteFixture.zoneB)"))

			try host.enterText(BrokerRouteFixture.zoneA, placeholder: "32-character Cloudflare Zone ID")
			#expect(try await host.waitForText("This is the zone already approved"))
			#expect(try await host.waitForElement(saying: "Approve change").isEnabledNow == false)

			try host.enterText(BrokerRouteFixture.zoneB, placeholder: "32-character Cloudflare Zone ID")
			#expect(try await host.waitUntil { AccessibilityTree.elements(in: host.view).first { $0.says("Approve change") }?.isEnabledNow == true })
			#expect(BrokerRequests.folderReads(of: folder) == reads, "Typing the zone looks up lpm.json")
		}

		@Test("with an unreadable brokerRequests, an ordinary key isn't offered to LPM")
		func documentErrorOffersNothing() async throws {
			let made = try await BrokerRouteFixture.make(lpmJSON: #"{"brokerRequests":{"version":2,"environments":{}}}"#)
			defer { made.cleanUp() }
			let host = SheetTestHost(inspector(made, mode: .environment("live"), key: "DB_POOL_MAX_CONNECTIONS"), size: NSSize(width: 340, height: 900))
			defer { host.window.close() }
			#expect(try await host.waitForText("VALUE", exactly: true))
			#expect(try await !host.text().contains("lpm.json asks to send this key through LPM"))
		}

		@Test("All Keys asks the Agent for sessions once for a key going through LPM in two environments")
		func oneAgentRefreshPerKey() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			var devBinding = BrokerRouteFixture.cloudflareBinding(zone: BrokerRouteFixture.zoneA)
			devBinding.id = "bind-cf-dev"
			devBinding.environment = "dev"
			guard case .success = await made.store.convertToBrokered(VaultBrokerConversionRequest(
				vaultId: made.project.id, projectLabel: made.project.name, bindings: [devBinding],
				secrets: [.init(bindingId: devBinding.id, secret: SecretBytes(utf8: "cf_dev"))], home: made.store.lpmHome))
			else { Issue.record("Converting the dev binding failed"); return }
			let before = made.agent.listStateCalls
			let host = SheetTestHost(inspector(made, mode: .matrix, key: "CLOUDFLARE_API_TOKEN"), size: NSSize(width: 340, height: 1200))
			defer { host.window.close() }
			#expect(try await host.waitForText("Route, .env.dev, Open"))
			#expect(try await host.waitForText("Route, .env.live, Open"))
			#expect(try await host.waitUntil { made.agent.listStateCalls > before })
			try await quietPeriod()
			#expect(made.agent.listStateCalls == before + 1)
		}

		@Test("typing a key reads lpm.json no more than before it")
		func typingReadsNothing() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(inspector(made, mode: .environment("dev"), key: "OPENAI_API_KEY"), size: NSSize(width: 340, height: 900))
			defer { host.window.close() }
			#expect(try await host.waitForText("Save & allow"))
			// Typed as a person types: the field keeps focus, and each character changes only what it holds.
			try host.typeText("s", placeholder: "Paste OpenAI API key or token")
			try await host.settle()
			let folder = made.store.projectFolder(for: made.project)
			let before = BrokerRequests.folderReads(of: folder)
			for prefix in ["sk", "sk-", "sk-p", "sk-pr"] {
				try host.keepTyping(prefix)
				try await host.settle()
			}
			#expect(BrokerRequests.folderReads(of: folder) == before, "Typing in the key's field re-reads lpm.json")
		}

		@Test("Cancel throws away a pasted key")
		func cancelDiscardsPastedKey() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(inspector(made, mode: .environment("dev"), key: "OPENAI_API_KEY"), size: NSSize(width: 340, height: 900))
			defer { host.window.close() }
			#expect(try await host.waitForText("Save & allow"))
			try host.enterText("sk-proj-to-discard", placeholder: "Paste OpenAI API key or token")
			try await host.click("Cancel")
			#expect(try await host.waitUntil {
				AccessibilityTree.elements(in: host.view).first { $0.says("Save & allow") }?.isEnabledNow == false
			})
		}

	}
}
