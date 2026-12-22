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

		private func workspace(_ made: BrokerRouteFixture.Made, width: CGFloat) throws -> SheetTestHost<some View> {
			let defaults = try #require(UserDefaults(suiteName: "dev.lpm.vault.route-consistency.\(UUID().uuidString)"))
			return SheetTestHost(
				VaultWorkspaceView(store: made.store)
					.environment(UpdateChecker())
					.environment(VaultAppearanceSettings(defaults: defaults))
					.environment(VaultQuitSettings(defaults: defaults)),
				size: NSSize(width: width, height: 700), keepsRequestedSize: true, usesHostingView: true)
		}

		private func inspectorDivider(in view: NSView) -> VaultResizeTrackingView? {
			if let divider = view as? VaultResizeTrackingView, divider.accessibilityLabel() == "Resize inspector" { return divider }
			return view.subviews.lazy.compactMap { inspectorDivider(in: $0) }.first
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

		@Test("the review reads lpm.json again when Vault comes back from where it was edited")
		func reviewFollowsEdits() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(review(made), size: NSSize(width: 640, height: 640))
			defer { host.window.close() }
			#expect(try await host.waitForText("lpm.json: Reads DNS records for the status page"))
			let edited = BrokerRouteFixture.lpmJSON.replacingOccurrences(of: "for the status page", with: "for the new status page")
			try edited.write(to: made.folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
			NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
			#expect(try await host.waitForText("lpm.json: Reads DNS records for the new status page"))
		}

		@Test("a change of credential kind leaves no empty host list in Advanced")
		func kindChangeDetails() async throws {
			let made = try await BrokerRouteFixture.make(lpmJSON: """
				{"brokerRequests":{"version":1,"environments":{"live":{"CLOUDFLARE_API_TOKEN":{"presetId":"postgresql","action":"connect"}}}}}
				""")
			defer { made.cleanUp() }
			let host = SheetTestHost(review(made), size: NSSize(width: 640, height: 640))
			defer { host.window.close() }
			#expect(try await host.waitForText("lpm.json now asks for a database connection"))
			try host.scrollToEnd()
			try await host.click("Advanced")
			#expect(try await host.waitForText("Binding"))
			#expect(try await !host.text().contains("Allowed hosts"))
		}

		@Test("in All Keys, a key stored somewhere isn't badged as prepared because of the environment last shown")
		func allKeysPreparedBadge() async throws {
			let made = try await BrokerRouteFixture.make(extraValues: ["live": ["OPENAI_API_KEY": "sk-live-plain"]])
			defer { made.cleanUp() }
			made.store.selectedEnvironment = "dev"
			let host = SheetTestHost(inspector(made, mode: .matrix, key: "OPENAI_API_KEY"), size: NSSize(width: 340, height: 900))
			defer { host.window.close() }
			#expect(try await host.waitForText("Route, .env.dev, Not open yet"))
			let text = try await host.text()
			#expect(!text.contains("Prepared · Through LPM") && !text.contains("Prepared Through LPM"))
			#expect(!text.contains("Not stored yet"))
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

		@Test("Save & allow opens the route and asks the Agent for its sessions")
		func savedRouteRefreshesSessions() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(inspector(made, mode: .environment("dev"), key: "OPENAI_API_KEY"), size: NSSize(width: 340, height: 900))
			defer { host.window.close() }
			#expect(try await host.waitForText("Save & allow"))
			let before = made.agent.listStateCalls
			try host.enterText("sk-proj-route-sessions-1", placeholder: "Paste OpenAI API key or token")
			try await host.clickOnceEnabled("Save & allow")
			#expect(try await host.waitForText("Route, .env.dev, Open"))
			#expect(try await host.waitUntil { made.agent.listStateCalls > before })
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

		@Test("raw text counts only what it lists; a database's discrete keys count as one pending change")
		func headerCounts() async throws {
			let made = try await BrokerRouteFixture.make(
				lpmJSON: """
					{"brokerRequests":{"version":1,"environments":{
						"dev":{"OPENAI_API_KEY":{"presetId":"openai","action":"use-api"}},
						"live":{"DATABASE_URL":{"presetId":"openai","action":"use-api"}}}}}
					""",
				postgresDiscreteKeys: .init(hostKey: "PGHOST", portKey: "PGPORT", userKey: nil, databaseKey: nil))
			defer { made.cleanUp() }
			let host = try workspace(made, width: 1120)
			defer { host.window.close() }
			#expect(try await host.waitUntil { made.store.workspaceSnapshots[BrokerRouteFixture.projectID] != nil })
			_ = try await host.clickSidebarEnvironment(".env.live")
			#expect(try await host.waitForText("1 change pending"))
			_ = try await host.clickSidebarEnvironment(".env.dev")
			#expect(try await host.waitForText("1 needs a key"))
			try await host.click("Raw Text")
			#expect(try await host.waitForTextToDisappear("needs a key"))
		}

		@Test("a narrow table keeps every column whole, with each key's access beside its name instead of in its own column")
		func narrowTableKeepsColumns() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = try workspace(made, width: 1040)
			defer { host.window.close() }
			#expect(try await host.waitUntil { made.store.workspaceSnapshots[BrokerRouteFixture.projectID] != nil })
			_ = try await host.clickSidebarEnvironment(".env.live")
			#expect(try await host.waitForText("Access: through LPM to db-a.example:5432"))
			try await host.click("Inspect Through LPM credential for DATABASE_URL")
			#expect(try await host.waitForText("Connection URL stored"))
			// The widest inspector in the narrowest window leaves the table less than every column's minimum.
			let divider = try #require(inspectorDivider(in: host.view))
			divider.onDragChanged?(-VaultMetrics.inspectorMaximum)
			divider.onDragEnded?(-VaultMetrics.inspectorMaximum)
			#expect(try await host.waitUntil { divider.accessibilityValue() as? String == "\(Int(VaultMetrics.inspectorMaximum)) points" })
			#expect(try await host.waitForTextToDisappear("Access: "))
			let inspect = try await host.waitForElement(saying: "Inspect Through LPM credential for CLOUDFLARE_API_TOKEN")
			#expect(inspect.visibleFrame.width >= inspect.frame.width - 0.5, "Row actions stay in view")
			let row = try #require(AccessibilityTree.elements(in: host.view).first { $0.label?.hasPrefix("CLOUDFLARE_API_TOKEN,") == true })
			#expect(row.label == "CLOUDFLARE_API_TOKEN, through LPM, value hidden", "The key's badge takes the Access column's place")
		}

		@Test("narrow routes keep every control inside the inspector")
		func narrowRoutesFit() async throws {
			let protected = try await BrokerRouteFixture.make()
			defer { protected.cleanUp() }
			let unprotected = try await BrokerRouteFixture.make(extraValues: ["dev": ["OPENAI_API_KEY": "sk-plain-value"]], protects: false)
			defer { unprotected.cleanUp() }
			let cases: [(BrokerRouteFixture.Made, String, String, String)] = [
				(protected, "OPENAI_API_KEY", "dev", "Check Again"),
				(unprotected, "OPENAI_API_KEY", "dev", "Turn On Secret Hiding"),
				(protected, "CLOUDFLARE_API_TOKEN", "live", "Replace token…"),
			]
			for (made, key, environment, control) in cases {
				let host = SheetTestHost(inspector(made, mode: .environment(environment), key: key, helper: SettableHelperController(.requiresApproval)),
					size: NSSize(width: 280, height: 900))
				defer { host.window.close() }
				#expect(try await host.waitForText(control))
				for element in AccessibilityTree.elements(in: host.view) where element.isInteractive {
					#expect(element.frame.maxX <= host.view.bounds.maxX + 0.5, "\(element.label ?? "?") runs past the inspector's edge")
				}
			}
		}

		@Test("a narrow Access cell shortens a long destination instead of dropping it")
		func narrowAccessKeepsDestination() async throws {
			let access = VaultKeyAccess(kind: .throughLPM, destination: "prod-db-primary.us-east-1.rds.amazonaws.com:5432", isOpen: true)
			let host = SheetTestHost(VaultAccessCell(access: access).frame(width: 176, alignment: .leading).padding(.horizontal, 12),
				size: NSSize(width: 200, height: 40), keepsRequestedSize: true)
			defer { host.window.close() }
			try await host.settle()
			let drawn = try await host.drawnFrame(saying: "Access: through LPM to prod-db-primary.us-east-1.rds.amazonaws.com:5432")
			#expect(drawn.width > 0.8 * 176 / 200, "The cell draws the destination across its width, shortened in the middle")
		}

		@Test("a long revealed credential shows whole")
		func longRevealShowsWhole() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let token = "sk-proj-" + String(repeating: "abcdefghij", count: 16)
			guard case .success = await made.store.replaceBrokeredCredential(vaultId: made.project.id,
				bindingId: BrokerRouteFixture.cloudflareBindingID, newSecret: SecretBytes(utf8: token))
			else { Issue.record("Replacing the credential failed"); return }
			let host = SheetTestHost(inspector(made, mode: .environment("live"), key: "CLOUDFLARE_API_TOKEN"), size: NSSize(width: 280, height: 900))
			defer { host.window.close() }
			try await host.click("Reveal")
			let shown = try await host.waitForElement(saying: token)
			#expect(shown.frame.height > 60, "A \(token.count)-character credential needs more than three lines at this width")
		}

		@Test("VoiceOver hears the route's destination named, the badge as it reads, and no symbol names")
		func spokenNames() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let live = SheetTestHost(inspector(made, mode: .environment("live"), key: "CLOUDFLARE_API_TOKEN"), size: NSSize(width: 340, height: 900))
			defer { live.window.close() }
			#expect(try await live.waitForText("Destination: api.cloudflare.com"))

			let dev = SheetTestHost(inspector(made, mode: .environment("dev"), key: "OPENAI_API_KEY"), size: NSSize(width: 340, height: 900))
			defer { dev.window.close() }
			#expect(try await dev.waitForText("Prepared · Through LPM"))

			let table = try workspace(made, width: 1120)
			defer { table.window.close() }
			#expect(try await table.waitUntil { made.store.workspaceSnapshots[BrokerRouteFixture.projectID] != nil })
			_ = try await table.clickSidebarEnvironment(".env.dev")
			#expect(try await table.waitForText("Not set"))
			let row = try #require(AccessibilityTree.elements(in: table.view).first { $0.label?.hasPrefix("OPENAI_API_KEY,") == true })
			#expect(row.label?.contains("through LPM to api.openai.com, not open yet") == true)
			#expect(row.label?.contains("not set") == true)
			let text = try await table.text()
			#expect(!text.contains("minus"), "A symbol's name is read beside Not set")
		}

		@Test("the review's title is a heading")
		func reviewHeading() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(review(made), size: NSSize(width: 640, height: 640))
			defer { host.window.close() }
			let title = try await host.waitForElement(saying: "Approve scope change")
			#expect(title.isHeader)
		}
	}
}
