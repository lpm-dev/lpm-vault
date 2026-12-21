import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Broker route, scope review and Access column", .serialized)
	@MainActor
	struct BrokerRouteInteractionTests {
		private func inspector(_ made: BrokerRouteFixture.Made, environment: String, key: String,
			onOpenBrokerSheet: @escaping (BrokerConversionTarget) -> Void = { _ in }) -> some View
		{
			VaultInspectorView(
				store: made.store,
				project: made.project,
				environments: ["dev", "live"],
				mode: .environment(environment),
				selectedKey: key,
				revealedKeys: .constant([]),
				onClose: {},
				onCopy: { _ in },
				onDelete: { _, _ in },
				onAddElsewhere: { _, _ in },
				onRenamed: { _, _ in },
				onOpenBrokerSheet: onOpenBrokerSheet,
				agentRegistration: AgentRegistrationService(controller: EnabledHelperController())
			)
		}

		private func review(_ made: BrokerRouteFixture.Made) -> BrokerScopeReviewSheet {
			BrokerScopeReviewSheet(store: made.store, project: made.project, target: BrokerConversionTarget(
				projectId: made.project.id,
				environment: "live",
				key: "CLOUDFLARE_API_TOKEN",
				existingBindingId: BrokerRouteFixture.cloudflareBindingID,
				purpose: .reviewScopeChange
			))
		}

		private func approvedPath(_ store: VaultStore) -> String? {
			guard let binding = store.brokerBindings(for: BrokerRouteFixture.projectID).first(where: { $0.id == BrokerRouteFixture.cloudflareBindingID }),
				case .http(let http) = binding.spec, case .allowList(let rules) = http.pathPolicy
			else { return nil }
			return rules.first?.pathPrefix
		}

		@Test("an approved key's route shows its stand-in, sessions, credential and scope, and its pending zone opens the review")
		func approvedRouteWithPendingZone() async throws {
			let made = try await BrokerRouteFixture.make(agent: SessionsAgentManager(sessions: [
				SessionsAgentManager.session(vaultId: BrokerRouteFixture.projectID, environment: "live"),
			]))
			defer { made.cleanUp() }
			var opened: BrokerConversionTarget?
			let host = SheetTestHost(inspector(made, environment: "live", key: "CLOUDFLARE_API_TOKEN") { opened = $0 },
				size: NSSize(width: 340, height: 820))
			defer { host.window.close() }

			#expect(try await host.waitForText("lpm.json proposes a new zone"))
			#expect(try await host.waitForText("1 active session"), "Opening an approved key asks the Agent for its sessions")
			#expect(made.agent.listStateCalls > 0)
			let text = try await host.text()
			for expected in ["Route, .env.live, Open", "Your app and agents", "cf_lpm***", "LPM Vault on this Mac", "Token stored",
				"Reveal", "Replace token…", "api.cloudflare.com", "Read DNS records · GET only", "Zone \(BrokerRouteFixture.zoneA)",
				"Live only", BrokerRouteFixture.zoneB, "Not in force yet", "Change scope…"]
			{
				#expect(text.contains(expected), "The route says \(expected)")
			}
			#expect(!text.contains("STORED ON THIS MAC"), "The route stands in for Stored on this Mac")
			#expect(!text.contains("cf_route_secret_v1"))

			try await host.click("Review change…")
			#expect(opened?.purpose == .reviewScopeChange)
			#expect(opened?.existingBindingId == BrokerRouteFixture.cloudflareBindingID)
			#expect(opened?.environment == "live")
		}

		@Test("a database route names its server, database and role, and Change scope opens the binding")
		func databaseRoute() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			var opened: BrokerConversionTarget?
			let host = SheetTestHost(inspector(made, environment: "live", key: "DATABASE_URL") { opened = $0 },
				size: NSSize(width: 340, height: 820))
			defer { host.window.close() }

			#expect(try await host.waitForText("Connection URL stored"))
			let text = try await host.text()
			#expect(text.contains("db-a.example:5432"))
			#expect(text.contains("Database app · role reader"))
			#expect(text.contains("Reveal password"))
			#expect(!text.contains("lpm.json proposes"))
			try await host.click("Change scope…")
			#expect(opened?.purpose == .configure)
			#expect(opened?.existingBindingId == BrokerRouteFixture.postgresBindingID)
		}

		@Test("a prepared key draws a route that isn't open yet, and Save & allow opens it once a key is pasted")
		func preparedRouteSavesAndOpens() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(inspector(made, environment: "dev", key: "OPENAI_API_KEY"), size: NSSize(width: 340, height: 820))
			defer { host.window.close() }

			#expect(try await host.waitForText("Save & allow"))
			let text = try await host.text()
			for expected in ["Not stored yet · prepared in lpm.json", "Prepared · Through LPM", "Route, .env.dev, Not open yet",
				"Get a stand-in in place of the key.", "Holds the real key and adds it to allowed requests.", "api.openai.com",
				"All API calls this key can make", "Broad", "Dev only",
				"Saving stores the key in Vault and opens this route. Nothing else can use the key."]
			{
				#expect(text.contains(expected), "The prepared route says \(expected)")
			}
			#expect(!text.contains("STORED ON THIS MAC"))
			#expect(try await host.waitForElement(saying: "Save & allow").isEnabledNow == false, "Nothing to save before a key is pasted")

			try host.enterText("sk-proj-route-saved-12345", placeholder: "Paste OpenAI API key or token")
			#expect(try await host.waitUntil { AccessibilityTree.elements(in: host.view).first { $0.says("Save & allow") }?.isEnabledNow == true })
			try await host.click("Save & allow")
			#expect(try await host.waitUntil { made.store.binding(for: "OPENAI_API_KEY", in: "dev", projectId: made.project.id) != nil })
			#expect(try await host.waitForText("Route, .env.dev, Open"))
			#expect(try await host.waitForText("Token stored"))
		}

		@Test("the review compares the scopes, prefills the zone, and approving moves the binding to the new zone alone")
		func reviewApproves() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(review(made), size: NSSize(width: 640, height: 640))
			defer { host.window.close() }

			#expect(try await host.waitForText("Approve scope change"))
			let text = try await host.text()
			for expected in [
				"lpm.json now asks for a different Cloudflare zone because CLOUDFLARE_ZONE_ID changed in .env.live. Nothing changes until you approve.",
				"Environment: Live (.env.live)", "Destination: api.cloudflare.com",
				"Zone, changed: approved now \(BrokerRouteFixture.zoneA); proposed \(BrokerRouteFixture.zoneB)",
				"Prefilled from public CLOUDFLARE_ZONE_ID in .env.live.", "Stays the same: stored token, stand-in", "cf_lpm***",
				"Reads DNS records for the status page",
			] {
				#expect(text.contains(expected), "The review says \(expected)")
			}
			#expect(made.store.environmentsWithPendingScopeChanges(of: made.project) == ["live"])

			try await host.click("Approve change")
			#expect(try await host.waitUntil { approvedPath(made.store) == "/client/v4/zones/\(BrokerRouteFixture.zoneB)/dns_records" })
			#expect(made.store.environmentsWithPendingScopeChanges(of: made.project).isEmpty)
			let secret = await made.store.revealBrokeredCredential(vaultId: made.project.id, bindingId: BrokerRouteFixture.cloudflareBindingID)
			guard case .success(let bytes) = secret else {
				Issue.record("Expected the credential to stay readable: \(secret)")
				return
			}
			#expect(bytes.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } == "cf_route_secret_v1", "Approving a scope keeps the credential")
		}

		@Test("approving refuses a scope lpm.json changed after the review showed it")
		func reviewRefusesDrift() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(review(made), size: NSSize(width: 640, height: 640))
			defer { host.window.close() }
			#expect(try await host.waitForText("Approve scope change"))
			try await host.settle()

			let approve = try await host.clickLater("Approve change")
			try BrokerRouteFixture.lpmJSON
				.replacingOccurrences(of: #""action": "read-dns-records""#, with: #""action": "use-api""#)
				.write(to: made.folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
			try approve()

			#expect(try await host.waitForText("changed while this sheet was open"))
			#expect(approvedPath(made.store) == "/client/v4/zones/\(BrokerRouteFixture.zoneA)/dns_records")
		}

		@Test("a protected environment's table says each key's access, its header counts what needs you, and the sidebar marks a pending change")
		func accessColumnCountsAndSidebar() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			await made.loadAsUnlocking()
			let defaults = try #require(UserDefaults(suiteName: "dev.lpm.vault.route-table.\(UUID().uuidString)"))
			let host = SheetTestHost(
				VaultWorkspaceView(store: made.store)
					.environment(UpdateChecker())
					.environment(VaultAppearanceSettings(defaults: defaults))
					.environment(VaultQuitSettings(defaults: defaults)),
				size: NSSize(width: 1120, height: 700),
				keepsRequestedSize: true,
				usesHostingView: true
			)
			defer { host.window.close() }
			#expect(try await host.waitUntil { made.store.workspaceSnapshots[BrokerRouteFixture.projectID] != nil })

			_ = try await host.clickSidebarEnvironment(".env.live")
			#expect(try await host.waitForText("Access", exactly: true))
			#expect(try await host.waitForText("1 change pending"))
			func row(_ key: String) -> String? {
				AccessibilityTree.elements(in: host.view).first { $0.label?.hasPrefix("\(key),") == true }?.label
			}
			#expect(row("CLOUDFLARE_API_TOKEN")?.contains("through LPM to api.cloudflare.com, change pending") == true)
			#expect(row("DATABASE_URL")?.contains("through LPM to db-a.example:5432") == true)
			#expect(row("CLOUDFLARE_ZONE_ID")?.contains("public") == true)
			#expect(row("DB_POOL_MAX_CONNECTIONS")?.contains("hidden") == true)
			let live = AccessibilityTree.elements(in: host.view).first { $0.label == ".env.live" && $0.value != nil }
			#expect(live?.value?.contains("scope change to review") == true)
			let dev = AccessibilityTree.elements(in: host.view).first { $0.label == ".env.dev" && $0.value != nil }
			#expect(dev?.value?.contains("scope change") == false)

			_ = try await host.clickSidebarEnvironment(".env.dev")
			#expect(try await host.waitForText("1 needs a key"))
			#expect(row("OPENAI_API_KEY")?.contains("through LPM to api.openai.com, not open yet") == true)
			#expect(try await host.text().contains("Not set"))
		}
	}
}
