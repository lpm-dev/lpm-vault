import AppKit
import Foundation
import SwiftUI
import Testing

@testable import LPMVault

@Suite("Broker routes: what approval shows and keeps")
struct BrokerRouteSafetyTests {
	private static let project = VaultProject(id: "route-safety", name: "Route Safety", path: "", environments: ["dev": [:]])

	private static func request(_ entry: String, key: String = "KEY", binding: ProjectBindingsRecord.BindingRecord? = nil) throws -> ResolvedBrokerRequest {
		let document = BrokerRequests.parseFromConfigData(Data("""
			{"brokerRequests":{"version":1,"environments":{"dev":{"\(key)":\(entry)}}}}
			""".utf8))
		return try #require(BrokerRequests.evaluate(document: document, key: key, environment: "dev", project: project, protection: nil,
			brokeredBindings: binding.map { [$0] } ?? [], schemaOverview: nil))
	}

	@Test("a brokerRequests version past Int's range is refused, not trapped on")
	func versionPastIntRange() {
		for version in ["9223372036854775807", "9223372036854775808", "1e300", "1.5", "true"] {
			let document = BrokerRequests.parseFromConfigData(Data(#"{"brokerRequests":{"version":\#(version),"environments":{}}}"#.utf8))
			guard case .envelopeInvalid = document else {
				Issue.record("Version \(version) should be refused, got \(document)")
				continue
			}
		}
	}

	@Test("a query placement's path prefix is part of the scope: it changes the fingerprint, the match and the words")
	func queryPrefixIsScope() throws {
		let narrow = #"{"custom":{"hosts":["api.example.com"],"placement":{"kind":"query","name":"key","pathPrefix":"/v1/read"}}}"#
		let wide = #"{"custom":{"hosts":["api.example.com"],"placement":{"kind":"query","name":"key"}}}"#
		let narrowRequest = try Self.request(narrow)
		let wideRequest = try Self.request(wide)
		#expect(narrowRequest.scopeFingerprint != wideRequest.scopeFingerprint)

		guard case .http(let proposal) = narrowRequest.proposal else { Issue.record("Expected an HTTP proposal"); return }
		let binding = proposal.makeBindingRecord(id: "bind-query", key: "KEY", environment: "dev", rawSecretForPlaceholder: "secret")
		#expect(try Self.request(wide, binding: binding).status == .pendingScopeChange, "Dropping the prefix widens where the key goes")
		#expect(try Self.request(narrow, binding: binding).status == .active)

		let scope = BrokerScope(binding: binding)
		#expect(scope.placement?.contains("/v1/read") == true)
		#expect(scope.changes(to: BrokerScope(proposal: try #require(wideRequest.proposal), environment: "dev")).contains(.permissions))
	}

	@Test("every placement field that limits where a key goes tells placements apart")
	func placementsCompareWhole() {
		let pairs: [(ProjectBindingsRecord.HttpPlacement, ProjectBindingsRecord.HttpPlacement)] = [
			(.queryParam(name: "key", pathPrefix: "/a"), .queryParam(name: "key", pathPrefix: nil)),
			(.basicPassword(username: "reader"), .basicPassword(username: "admin")),
			(.websocketJsonField(pathPrefix: "/ws", events: ["auth"], fieldPath: ["token"]),
				.websocketJsonField(pathPrefix: "/ws", events: ["auth", "resume"], fieldPath: ["token"])),
			(.websocketJsonField(pathPrefix: "/ws", events: ["auth"], fieldPath: ["token"]),
				.websocketJsonField(pathPrefix: "/ws", events: ["auth"], fieldPath: ["session", "token"])),
		]
		for (one, other) in pairs {
			#expect(one.displayLabel != other.displayLabel, "\(one) and \(other) read the same")
			#expect(BrokerRequests.placementKey(one) != BrokerRequests.placementKey(other), "\(one) and \(other) fingerprint the same")
		}
	}

	@Test("SecretBytes copies every kind of string's UTF-8 exactly")
	func secretBytesCopiesEveryString() {
		let bridged = NSString(string: "ключ-🔑-token") as String
		#expect(bridged.utf8.withContiguousStorageIfAvailable { _ in true } == nil, "The bridged string is read byte by byte")
		for text in ["", "a", "plain-token", "ключ-🔑-token", String(repeating: "x", count: 100_000), bridged,
			NSMutableString(string: "mutable-bridged").copy() as! String]
		{
			let bytes = SecretBytes(utf8: text)
			#expect(bytes.withUnsafeBytes { Array($0) } == Array(text.utf8))
		}
	}

	@Test("a change of service can't be approved over the binding, which keeps its provider")
	func serviceChangeIsRefused() throws {
		let custom = try Self.request(#"{"custom":{"hosts":["api.openai.com"],"placement":{"kind":"bearer"}}}"#, key: "OPENAI_API_KEY")
		guard case .http(let proposal) = custom.proposal else { Issue.record("Expected an HTTP proposal"); return }
		var binding = proposal.makeBindingRecord(id: "bind-openai", key: "OPENAI_API_KEY", environment: "dev", rawSecretForPlaceholder: "sk-x")
		binding.environment = "dev"
		let preset = try Self.request(#"{"presetId":"openai","action":"use-api"}"#, key: "OPENAI_API_KEY", binding: binding)
		let review = try #require(BrokerScopeReviewSheet.Review(binding: binding, request: preset))
		#expect(review.change.fields.contains(.service))
		#expect(review.blocker?.contains("different service") == true)
		#expect(review.approvedBinding(from: binding) == nil)
	}

	@Test("what lpm.json names reads with its hidden characters escaped, in words, help and VoiceOver alike")
	func scopeTextEscapesHiddenCharacters() throws {
		let request = try Self.request(
			#"{"custom":{"hosts":["api.example.com"],"placement":{"kind":"bearer"},"restrictTo":{"methods":["GET"],"path":"/v1/ad\u200Bmin","match":"exact"}}}"#)
		let proposed = BrokerScope(proposal: try #require(request.proposal), environment: "dev")
		#expect(!proposed.allowsText.contains("\u{200B}"))
		#expect(proposed.allowsText.contains("\\u{200b}"))
		#expect(proposed.permissionLines().allSatisfy { !$0.text.contains("\u{200B}") })
		let rows = BrokerScopeReviewSheet.rows(for: BrokerScopeChange(approved: proposed, proposed: proposed))
		#expect(rows.allSatisfy { !$0.spokenLabel.contains("\u{200B}") })
	}

	@MainActor
	@Test("a binding update made from an older copy is refused, leaving the newer binding as it is")
	func staleUpdateIsRefused() async throws {
		let made = try await BrokerRouteFixture.make()
		defer { made.cleanUp() }
		let store = made.store
		let stale = try #require(store.brokerBindings(for: made.project.id).first { $0.id == BrokerRouteFixture.cloudflareBindingID })

		var narrowed = stale
		guard case .http(var spec) = narrowed.spec else { Issue.record("Expected an HTTP binding"); return }
		spec.upstreamTrust = .systemTrustedCerts
		narrowed.spec = .http(spec)
		guard case .success = await store.updateBrokeredBinding(narrowed, for: made.project) else {
			Issue.record("The first update should land"); return
		}

		var fromStale = stale
		guard case .http(var staleSpec) = fromStale.spec else { return }
		staleSpec.pathPolicy = .allowList(allowed: [
			.init(methods: ["GET"], pathPrefix: "/client/v4/zones/\(BrokerRouteFixture.zoneB)/dns_records", exact: true),
		])
		fromStale.spec = .http(staleSpec)
		guard case .failure = await store.updateBrokeredBinding(fromStale, for: made.project) else {
			Issue.record("An update made from the older copy should be refused"); return
		}
		let current = try #require(store.brokerBindings(for: made.project.id).first { $0.id == BrokerRouteFixture.cloudflareBindingID })
		guard case .http(let currentSpec) = current.spec else { return }
		#expect(currentSpec.pathPolicy == .allowList(allowed: [
			.init(methods: ["GET"], pathPrefix: "/client/v4/zones/\(BrokerRouteFixture.zoneA)/dns_records", exact: true),
		]))
		#expect(currentSpec.upstreamTrust == .systemTrustedCerts, "The newer trust isn't put back by the older copy")
	}
}

extension SheetInteractionTests {
	@Suite("Broker route safety in the inspector", .serialized)
	@MainActor
	struct BrokerRouteSafetyInteractionTests {
		private func inspector(_ made: BrokerRouteFixture.Made, environment: String, key: String,
			onOpenBrokerSheet: @escaping (BrokerConversionTarget) -> Void = { _ in }) -> some View
		{
			VaultInspectorView(
				store: made.store,
				project: made.store.projects.first { $0.id == made.project.id } ?? made.project,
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

		@Test("a prepared route lists every host lpm.json would send the key to")
		func preparedRouteListsEveryHost() async throws {
			let made = try await BrokerRouteFixture.make(lpmJSON: """
				{"brokerRequests":{"version":1,"environments":{"dev":{"PARTNER_KEY":{"custom":{
					"hosts":["api.example.com","backup.example.com","third-party.example.org"],"placement":{"kind":"bearer"}}}}}}}
				""")
			defer { made.cleanUp() }
			let host = SheetTestHost(inspector(made, environment: "dev", key: "PARTNER_KEY"), size: NSSize(width: 300, height: 900))
			defer { host.window.close() }
			#expect(try await host.waitForText("Save & allow"))
			let text = try await host.text()
			for destination in ["api.example.com", "backup.example.com", "third-party.example.org"] {
				#expect(text.contains(destination), "The route names \(destination) before it's approved")
			}
			#expect(text.contains("Authorization: Bearer"), "The route says where the key goes in each request")
		}

		@Test("enabling LPM for a stored value shows the zone, placement and database it would allow")
		func offerShowsWholeScope() async throws {
			let made = try await BrokerRouteFixture.make(
				lpmJSON: """
					{"brokerRequests":{"version":1,"environments":{"dev":{
						"CLOUDFLARE_API_TOKEN":{"presetId":"cloudflare","action":"read-dns-records"},
						"DATABASE_URL":{"presetId":"postgresql","action":"connect-read-only"}}}}}
					""",
				extraValues: ["dev": [
					"CLOUDFLARE_API_TOKEN": "cf-plain-token", "CLOUDFLARE_ZONE_ID": BrokerRouteFixture.zoneA,
					"DATABASE_URL": "postgresql://reader:plain-pw@db-x.example:6543/orders",
				]])
			defer { made.cleanUp() }
			_ = await made.store.setKeysPublic(["CLOUDFLARE_ZONE_ID"], in: "dev", for: made.project)

			let cloudflare = SheetTestHost(inspector(made, environment: "dev", key: "CLOUDFLARE_API_TOKEN"), size: NSSize(width: 300, height: 900))
			defer { cloudflare.window.close() }
			#expect(try await cloudflare.waitForText("lpm.json asks to send this key through LPM"))
			let cloudflareText = try await cloudflare.text()
			#expect(cloudflareText.contains("Zone \(BrokerRouteFixture.zoneA)"))
			#expect(cloudflareText.contains("Authorization: Bearer"))

			let database = SheetTestHost(inspector(made, environment: "dev", key: "DATABASE_URL"), size: NSSize(width: 300, height: 900))
			defer { database.window.close() }
			#expect(try await database.waitForText("lpm.json asks to send this key through LPM"))
			let databaseText = try await database.text()
			#expect(databaseText.contains("db-x.example:6543"))
			#expect(databaseText.contains("Database orders · role reader"))
			#expect(!databaseText.contains("plain-pw"))
		}

		@Test("revealing a stored credential asks for approval as any reveal does, and reads nothing when declined")
		func revealAsksForApproval() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			made.store.settings.valueApproval = .afterFiveMinutes
			made.biometric.shouldSucceed = false
			#expect(made.store.valueAccess.needsApproval)
			let host = SheetTestHost(inspector(made, environment: "live", key: "CLOUDFLARE_API_TOKEN"), size: NSSize(width: 300, height: 900))
			defer { host.window.close() }
			#expect(try await host.waitForText("Token stored"))
			let readsBefore = made.brokerBackend.secretReads

			try await host.click("Reveal")
			#expect(try await host.waitUntil { made.biometric.confirmationReasons == [VaultValueAccess.reason] })
			try await quietPeriod()
			#expect(made.brokerBackend.secretReads == readsBefore, "A declined approval reads no credential")
			#expect(try await !host.text().contains("cf_route_secret_v1"))
		}

		@Test("a revealed credential is masked again with the project's other values, when their time is up")
		func revealMaskedWithOtherValues() async throws {
			let timer = ManualTimer(clock: LockedTime(0))
			let made = try await BrokerRouteFixture.make(timer: timer)
			defer { made.cleanUp() }
			let host = SheetTestHost(inspector(made, environment: "live", key: "CLOUDFLARE_API_TOKEN"), size: NSSize(width: 300, height: 900))
			defer { host.window.close() }
			#expect(try await host.waitForText("Token stored"))
			try await host.click("Reveal")
			#expect(try await host.waitForText("cf_route_secret_v1"))
			// A protected project's shown values are masked again 30 seconds after they're shown.
			#expect(try await waitUntil { await timer.requests.contains(.seconds(30)) })

			timer.clock.value += 29
			await timer.advance()
			try await quietPeriod()
			#expect(try await host.text().contains("cf_route_secret_v1"), "The credential stays shown while the project's values do")

			timer.clock.value += 1
			await timer.advance()
			#expect(try await host.waitForTextToDisappear("cf_route_secret_v1"))
			await timer.finish()
		}

		@Test("hiding values while a reveal is still reading keeps the credential hidden")
		func hideDuringPendingReveal() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(inspector(made, environment: "live", key: "CLOUDFLARE_API_TOKEN"), size: NSSize(width: 300, height: 900))
			defer { host.window.close() }
			#expect(try await host.waitForText("Token stored"))

			made.revealGate.hold()
			defer { made.revealGate.release() }
			try await host.click("Reveal")
			#expect(try await host.waitUntil { made.revealGate.isHolding })
			// Synchronous KeychainService setup on MainActor must succeed while a reveal is suspended.
			let concurrentService = KeychainService(
				testingService: "dev.lpm.vault.route.concurrent.\(UUID().uuidString)",
				backend: InMemoryKeychainBackend()
			)
			let concurrentResult = concurrentService.createEnvironments(
				vaultId: "concurrent-setup",
				projectName: "Concurrent Setup",
				projectPath: "",
				environments: ["default": ["TOKEN": "ok"]],
				source: VaultHistorySource(.set)
			)
			guard case .success = concurrentResult else {
				Issue.record("Concurrent MainActor KeychainService setup failed while reveal was suspended: \(concurrentResult)")
				return
			}
			made.store.valueAccess.hideRevealed()
			made.revealGate.release()
			#expect(try await host.waitUntil { !made.revealGate.isHolding })
			try await quietPeriod()
			#expect(try await !host.text().contains("cf_route_secret_v1"))
		}

		@Test("a revealed credential isn't selectable text, which would copy it past the clipboard's guard")
		func revealedCredentialIsNotSelectable() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let host = SheetTestHost(inspector(made, environment: "live", key: "CLOUDFLARE_API_TOKEN"), size: NSSize(width: 300, height: 900))
			defer { host.window.close() }
			try await host.click("Reveal")
			#expect(try await host.waitForText("cf_route_secret_v1"))
			let shown = AccessibilityTree.elements(in: host.view).filter { $0.texts.contains("cf_route_secret_v1") }
			#expect(!shown.isEmpty)
			#expect(!shown.contains { $0.selectsText })
		}

		@Test("a new binding for the same key forgets what the old one revealed and the replacement typed for it")
		func newBindingForgetsReveal() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			let store = made.store
			let host = SheetTestHost(inspector(made, environment: "live", key: "CLOUDFLARE_API_TOKEN"), size: NSSize(width: 300, height: 900))
			defer { host.window.close() }
			try await host.click("Reveal")
			#expect(try await host.waitForText("cf_route_secret_v1"))

			guard case .success = await store.removeBrokeredBinding(vaultId: made.project.id, bindingId: BrokerRouteFixture.cloudflareBindingID)
			else { Issue.record("Removing the binding failed"); return }
			var replacement = BrokerRouteFixture.cloudflareBinding(zone: BrokerRouteFixture.zoneB)
			replacement.id = "bind-cf-route-2"
			guard case .success = await store.convertToBrokered(VaultBrokerConversionRequest(
				vaultId: made.project.id, projectLabel: made.project.name, bindings: [replacement],
				secrets: [.init(bindingId: replacement.id, secret: SecretBytes(utf8: "cf_route_secret_v2"))], home: store.lpmHome))
			else { Issue.record("Converting the new binding failed"); return }

			#expect(try await host.waitUntil { store.binding(for: "CLOUDFLARE_API_TOKEN", in: "live", projectId: made.project.id)?.id == replacement.id })
			try await host.settle()
			let text = try await host.text()
			#expect(!text.contains("cf_route_secret_v1"))
			#expect(!text.contains("cf_route_secret_v2"))
		}

		@Test("a replacement URL that changes the database's routing or trust goes to review instead of replacing the password")
		func replacementRoutingGoesToReview() async throws {
			let made = try await BrokerRouteFixture.make()
			defer { made.cleanUp() }
			var opened: BrokerConversionTarget?
			let host = SheetTestHost(inspector(made, environment: "live", key: "DATABASE_URL") { opened = $0 },
				size: NSSize(width: 300, height: 900))
			defer { host.window.close() }
			for (index, url) in [
				"postgresql://reader:new-pw@db-a.example:5432/app?options=endpoint%3Dother-endpoint",
				"postgresql://reader:new-pw@db-a.example:5432/app?sslrootcert=/tmp/ca.pem",
			].enumerated() {
				opened = nil
				try await host.click("Replace connection URL…")
				try host.enterText(url, placeholder: "Paste replacement PostgreSQL URL")
				try await host.settle()
				try await host.clickOnceEnabled("Save")
				#expect(try await host.waitUntil { opened != nil }, "Replacement \(index) opens the review")
				#expect(opened?.prefilledReplacementSecret == url)
				try await host.click("Cancel")
			}
			let password = await made.store.revealBrokeredCredential(vaultId: made.project.id, bindingId: BrokerRouteFixture.postgresBindingID)
			guard case .success(let bytes) = password else { Issue.record("Expected the password to stay readable"); return }
			#expect(bytes.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } == "pg_route_password")
		}

		@Test("a prepared database URL naming its own CA certificate is set up in the sheet, not saved without it")
		func preparedCustomCertificateNeedsTheSheet() async throws {
			let made = try await BrokerRouteFixture.make(lpmJSON: """
				{"brokerRequests":{"version":1,"environments":{"dev":{"DATABASE_URL":{"presetId":"postgresql","action":"connect-read-only"}}}}}
				""")
			defer { made.cleanUp() }
			let host = SheetTestHost(inspector(made, environment: "dev", key: "DATABASE_URL"), size: NSSize(width: 300, height: 900))
			defer { host.window.close() }
			#expect(try await host.waitForText("Save & allow"))
			try host.enterText("postgresql://reader:pw@db-c.example:5432/app?sslrootcert=/tmp/ca.pem",
				placeholder: "Paste read-only PostgreSQL URL (postgresql://…)")
			#expect(try await host.waitForText("sslrootcert"))
			#expect(try await host.waitForElement(saying: "Save & allow").isEnabledNow == false)
		}
	}
}
