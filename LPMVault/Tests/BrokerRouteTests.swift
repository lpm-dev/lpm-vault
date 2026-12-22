import Foundation
import Testing

@testable import LPMVault

@Suite("Broker routes: scope, changes, routes and access")
struct BrokerRouteTests {
	private static let zoneA = BrokerRouteFixture.zoneA
	private static let zoneB = BrokerRouteFixture.zoneB

	private static let project = VaultProject(
		id: "route-unit",
		name: "Route Unit",
		path: "",
		environments: [
			"dev": ["DB_POOL_MAX_CONNECTIONS": "6"],
			"live": ["CLOUDFLARE_ZONE_ID": zoneB, "DB_POOL_MAX_CONNECTIONS": "12"],
		]
	)

	private static let publicZone = ProtectionRecord(vaultId: project.id, generation: 1, public: ["live": ["CLOUDFLARE_ZONE_ID"]], destinations: [])

	private static func proposal(_ entry: String, key: String = "KEY", environment: String = "live", zone: String? = nil) throws -> BrokerRequestProposal {
		let document = BrokerRequests.parseFromConfigData(Data("""
			{"brokerRequests":{"version":1,"environments":{"\(environment)":{"\(key)":\(entry)}}}}
			""".utf8))
		let request = try #require(BrokerRequests.evaluate(
			document: document, key: key, environment: environment, project: project, protection: nil,
			brokeredBindings: [], schemaOverview: nil, overrideCloudflareZoneId: zone))
		return try #require(request.proposal)
	}

	private static func postgresBinding(discrete: ProjectBindingsRecord.PgDiscreteKeys? = nil) throws -> ProjectBindingsRecord.BindingRecord {
		var binding = BrokerRouteFixture.postgresBinding(try #require(PostgresCredentialParser.parse("postgresql://reader:pw@db-a.example:5432/app")))
		if case .postgresql(var pg) = binding.spec {
			pg.discreteKeys = discrete
			binding.spec = .postgresql(pg)
		}
		return binding
	}

	private static func folder(_ json: String) throws -> URL {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-vault-route-unit-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		try json.write(to: folder.appendingPathComponent("lpm.json"), atomically: true, encoding: .utf8)
		return folder
	}

	// MARK: - Scope

	@Test("an approved Cloudflare DNS read reads as its task, zone, environment and exact path")
	func cloudflareBindingScope() {
		let scope = BrokerScope(binding: BrokerRouteFixture.cloudflareBinding(zone: Self.zoneA))
		#expect(scope.kind == .http)
		#expect(scope.service == "Cloudflare")
		#expect(scope.destinationText == "api.cloudflare.com")
		#expect(scope.zone == Self.zoneA)
		#expect(scope.allowsText == "Read DNS records · GET only")
		#expect(scope.environmentText == "Live only")
		#expect(!scope.isBroad)
		#expect(scope.permissionLines().map(\.text) == ["GET only · exact path", "/client/v4/zones/01234567…/dns_records", "Authorization: Bearer"])
		#expect(BrokerScope.shortZone(Self.zoneA) == "01234567…89abcdef")
	}

	@Test("a preset's every-call grant is broad, and a narrowed one names its method and path")
	func presetScopes() throws {
		let openAI = BrokerScope(proposal: try Self.proposal(#"{"presetId":"openai","action":"use-api"}"#), environment: "dev")
		#expect(openAI.destinationText == "api.openai.com")
		#expect(openAI.allowsText == "All API calls this key can make")
		#expect(openAI.isBroad)
		#expect(openAI.environmentText == "Dev only")

		let resend = BrokerScope(proposal: try Self.proposal(
			#"{"presetId":"resend","action":"use-api","restrictTo":{"methods":["POST"],"path":"/emails","match":"exact"}}"#), environment: "dev")
		#expect(resend.destinationText == "api.resend.com")
		#expect(resend.allowsText == "POST only · /emails")
		#expect(!resend.isBroad)
	}

	@Test("a path prefix reads with a trailing wildcard, and many hosts collapse to a count")
	func prefixesAndHosts() {
		let scope = BrokerScope(
			kind: .http, environment: "dev", presetId: nil, service: nil, hosts: ["a.example", "b.example", "c.example"], server: nil, database: nil,
			role: nil, zone: nil, task: nil, access: .rule(.init(methods: [], pathPrefix: "/v1", exact: false)), placement: nil)
		#expect(scope.allowsText == "Any method · /v1/*")
		#expect(scope.pathText(.init(pathPrefix: "/v1/", exact: false)) == "/v1/*")
		#expect(scope.destinationText == "a.example +2")
		let denying = BrokerScope(
			kind: .http, environment: "dev", presetId: nil, service: nil, hosts: ["a.example"], server: nil, database: nil, role: nil, zone: nil,
			task: nil, access: .everything(except: [.init(methods: ["DELETE"], pathPrefix: "/admin", exact: false)]), placement: nil)
		#expect(denying.allowsText == "All API calls this key can make, except DELETE /admin/*")
		#expect(denying.isBroad)
	}

	@Test("a database binding reads as its server, database and role; a proposal as its task")
	func postgresScopes() throws {
		let bound = BrokerScope(binding: try Self.postgresBinding())
		#expect(bound.kind == .postgresql)
		#expect(bound.destinationText == "db-a.example:5432")
		#expect(bound.allowsText == "Database app · role reader")
		let proposed = BrokerScope(proposal: try Self.proposal(#"{"presetId":"postgresql","action":"connect-read-only"}"#), environment: "live")
		#expect(proposed.allowsText == "Connect with a read-only role")
		#expect(proposed.destinationText == nil)
	}

	@Test("a new zone is one change; a new host, method, service or kind each name theirs")
	func changes() throws {
		let approved = BrokerScope(binding: BrokerRouteFixture.cloudflareBinding(zone: Self.zoneA))
		let newZone = BrokerScope(binding: BrokerRouteFixture.cloudflareBinding(zone: Self.zoneB))
		#expect(approved.changes(to: newZone) == [.zone])
		#expect(approved.changes(to: approved).isEmpty)

		let openAI = BrokerScope(proposal: try Self.proposal(#"{"presetId":"openai","action":"use-api"}"#), environment: "live")
		let custom = BrokerScope(proposal: try Self.proposal(#"{"custom":{"hosts":["api.openai.com"],"placement":{"kind":"bearer"}}}"#), environment: "live")
		#expect(openAI.changes(to: custom).contains(.service))

		let narrowed = BrokerScope(proposal: try Self.proposal(
			#"{"presetId":"openai","action":"use-api","restrictTo":{"methods":["GET"],"path":"/v1/models","match":"exact"}}"#), environment: "live")
		#expect(openAI.changes(to: narrowed) == [.permissions])

		let database = BrokerScope(binding: try Self.postgresBinding())
		#expect(approved.changes(to: database) == [.kind])
	}

	// MARK: - Change wording

	@Test("the pending box and the review name the one field that moves, and why when Vault knows")
	func changeWording() throws {
		let zone = BrokerScopeChange(
			approved: BrokerScope(binding: BrokerRouteFixture.cloudflareBinding(zone: Self.zoneA)),
			proposed: BrokerScope(binding: BrokerRouteFixture.cloudflareBinding(zone: Self.zoneB)))
		#expect(zone.headline == "lpm.json proposes a new zone")
		#expect(zone.proposedValue == Self.zoneB)
		#expect(zone.blocker == nil)
		#expect(zone.explanation(key: "CLOUDFLARE_API_TOKEN", zoneSource: "live")
			== "lpm.json now asks for a different Cloudflare zone because CLOUDFLARE_ZONE_ID changed in .env.live. Nothing changes until you approve.")
		#expect(zone.explanation(key: "CLOUDFLARE_API_TOKEN", zoneSource: nil)
			== "lpm.json now asks for a different Cloudflare zone. Nothing changes until you approve.")

		let openAI = BrokerScope(proposal: try Self.proposal(#"{"presetId":"openai","action":"use-api"}"#), environment: "live")
		let moved = BrokerScope(proposal: try Self.proposal(
			#"{"custom":{"hosts":["api.example.com"],"placement":{"kind":"bearer"},"restrictTo":{"methods":["GET"],"path":"/v1","match":"prefix"}}}"#),
			environment: "live")
		let several = BrokerScopeChange(approved: openAI, proposed: moved)
		#expect(several.headline == "lpm.json proposes a new scope")
		#expect(several.proposedValue == "Service, destination and permissions change")

		let kind = BrokerScopeChange(approved: openAI, proposed: BrokerScope(binding: try Self.postgresBinding()))
		#expect(kind.headline == "lpm.json asks for a database connection")
		#expect(kind.blocker?.contains("Remove the binding, then set it up again") == true)
	}

	// MARK: - Routes

	@Test("routes say open, pending, needs a key, requested, invalid, held and off, and a database's discrete keys share one")
	func routeStates() throws {
		let folder = try Self.folder(BrokerRouteFixture.lpmJSON)
		defer { try? FileManager.default.removeItem(at: folder) }
		let discrete = ProjectBindingsRecord.PgDiscreteKeys(hostKey: "PGHOST", portKey: nil, userKey: nil, databaseKey: nil)
		let bindings = [BrokerRouteFixture.cloudflareBinding(zone: Self.zoneA), try Self.postgresBinding(discrete: discrete)]

		let live = BrokerRoutes.routes(in: "live", project: Self.project, folder: folder.path, protection: Self.publicZone,
			bindings: bindings, schemaOverview: nil)
		#expect(live["CLOUDFLARE_API_TOKEN"]?.state == .changePending)
		#expect(live["CLOUDFLARE_API_TOKEN"]?.destination == "api.cloudflare.com")
		#expect(live["DATABASE_URL"]?.state == .open)
		#expect(live["DATABASE_URL"]?.destination == "db-a.example:5432")
		#expect(live["PGHOST"]?.binding?.id == BrokerRouteFixture.postgresBindingID)
		#expect(live["DB_POOL_MAX_CONNECTIONS"] == nil)

		let dev = BrokerRoutes.routes(in: "dev", project: Self.project, folder: folder.path, protection: Self.publicZone,
			bindings: bindings, schemaOverview: nil)
		#expect(dev["OPENAI_API_KEY"]?.state == .needsKey)
		#expect(dev["OPENAI_API_KEY"]?.destination == "api.openai.com")
		#expect(dev["OPENAI_API_KEY"]?.isUnstored == true)

		var stored = Self.project
		stored.environments["dev"]?["OPENAI_API_KEY"] = "sk-plain"
		let requested = BrokerRoutes.routes(in: "dev", project: stored, folder: folder.path, protection: Self.publicZone,
			bindings: bindings, schemaOverview: nil)
		#expect(requested["OPENAI_API_KEY"]?.state == .requested)
		#expect(requested["OPENAI_API_KEY"]?.isUnstored == false)

		var held = BrokerRouteFixture.cloudflareBinding(zone: Self.zoneB)
		held.state = .held(reason: "stand-in sent to evil.example.com")
		var off = try Self.postgresBinding()
		off.state = .disabled
		let heldRoutes = BrokerRoutes.routes(in: "live", project: Self.project, folder: folder.path, protection: Self.publicZone,
			bindings: [held, off], schemaOverview: nil)
		#expect(heldRoutes["CLOUDFLARE_API_TOKEN"]?.state == .held(reason: "stand-in sent to evil.example.com"))
		#expect(heldRoutes["DATABASE_URL"]?.state == .off)

		let invalidFolder = try Self.folder(#"{"brokerRequests":{"version":1,"environments":{"dev":{"OPENAI_API_KEY":{"presetId":"no-such-preset"}}}}}"#)
		defer { try? FileManager.default.removeItem(at: invalidFolder) }
		let invalid = BrokerRoutes.routes(in: "dev", project: Self.project, folder: invalidFolder.path, protection: nil, bindings: [],
			schemaOverview: nil)
		guard case .invalid(let diagnostic)? = invalid["OPENAI_API_KEY"]?.state else {
			Issue.record("Expected an invalid route, got \(String(describing: invalid["OPENAI_API_KEY"]))")
			return
		}
		#expect(diagnostic.contains("no-such-preset"))
	}

	@Test("a Cloudflare key whose zone isn't public yet still names its fixed host")
	func missingZoneDestination() throws {
		let folder = try Self.folder(BrokerRouteFixture.lpmJSON)
		defer { try? FileManager.default.removeItem(at: folder) }
		let routes = BrokerRoutes.routes(in: "live", project: Self.project, folder: folder.path, protection: nil, bindings: [],
			schemaOverview: nil)
		#expect(routes["CLOUDFLARE_API_TOKEN"]?.state == .needsKey)
		#expect(routes["CLOUDFLARE_API_TOKEN"]?.request?.status == .missingInput)
		#expect(routes["CLOUDFLARE_API_TOKEN"]?.destination == "api.cloudflare.com")
	}

	@Test("the sidebar marks the environments whose approved scope lpm.json no longer matches")
	func pendingEnvironments() throws {
		let folder = try Self.folder(BrokerRouteFixture.lpmJSON)
		defer { try? FileManager.default.removeItem(at: folder) }
		let pending = BrokerRoutes.environmentsWithPendingChanges(project: Self.project, folder: folder.path,
			protection: Self.publicZone, bindings: [BrokerRouteFixture.cloudflareBinding(zone: Self.zoneA)], schemaOverview: nil)
		#expect(pending == ["live"])
		let current = BrokerRoutes.environmentsWithPendingChanges(project: Self.project, folder: folder.path,
			protection: Self.publicZone, bindings: [BrokerRouteFixture.cloudflareBinding(zone: Self.zoneB)], schemaOverview: nil)
		#expect(current.isEmpty)
		#expect(BrokerRoutes.environmentsWithPendingChanges(project: Self.project, folder: folder.path,
			protection: Self.publicZone, bindings: [], schemaOverview: nil).isEmpty)
	}

	// MARK: - Access

	@Test("the Access column says who gets the value, where LPM sends it, and what needs a look")
	func access() {
		func route(_ state: VaultBrokerRoute.State, storesValue: Bool = false, pending: Bool = false) -> VaultBrokerRoute {
			VaultBrokerRoute(state: state, hasPendingChange: pending, destination: "api.example.com", storesValue: storesValue, binding: nil, request: nil)
		}
		#expect(VaultKeyAccess(route: nil, badge: .hidden) == VaultKeyAccess(kind: .hidden))
		#expect(VaultKeyAccess(route: nil, badge: .publicValue).spokenText == "public")
		let open = VaultKeyAccess(route: route(.open), badge: .throughLPM)
		#expect(open.isOpen && open.notes.isEmpty)
		#expect(open.spokenText == "through LPM to api.example.com")
		#expect(VaultKeyAccess(route: route(.changePending, pending: true), badge: .throughLPM).spokenText == "through LPM to api.example.com, change pending")
		#expect(VaultKeyAccess(route: route(.needsKey), badge: .hidden).spokenText == "through LPM to api.example.com, not open yet")
		let requested = VaultKeyAccess(route: route(.requested, storesValue: true), badge: .publicValue)
		#expect(requested.kind == .publicValue && requested.notes == [.requested])
		#expect(VaultKeyAccess(route: route(.invalid(diagnostic: "bad"), storesValue: true), badge: .hidden).kind == .hidden)
		#expect(VaultKeyAccess(route: route(.invalid(diagnostic: "bad")), badge: .hidden).kind == .throughLPM)
		#expect(VaultKeyAccess(route: route(.held(reason: "x")), badge: .throughLPM).notes == [.held])
	}

	@Test("the Access column's width is saved by name and read back")
	func accessColumnWidth() throws {
		#expect(VaultTableColumn(savedName: VaultTableColumn.access.savedName) == .access)
		let layout = VaultTableColumnLayout(columns: [.key, .value, .access, .actions], available: 900)
		var widths = VaultTableColumnWidths()
		widths.resize(.access, to: 340, in: layout)
		let decoded = try JSONDecoder().decode(VaultTableColumnWidths.self, from: try JSONEncoder().encode(widths))
		#expect(decoded.requested[.access] == 340)
		widths.resize(.access, to: 20, in: layout)
		#expect(widths.requested[.access] == VaultTableColumn.access.minimumWidth)
	}

	// MARK: - Review

	private static func review(approvedZone: String = zoneA, admin: Bool = false, entry: String? = nil) throws -> BrokerScopeReviewSheet.Review? {
		let binding = BrokerRouteFixture.cloudflareBinding(zone: approvedZone, admin: admin)
		let document = BrokerRequests.parseFromConfigData(Data((entry.map {
			#"{"brokerRequests":{"version":1,"environments":{"live":{"CLOUDFLARE_API_TOKEN":\#($0)}}}}"#
		} ?? BrokerRouteFixture.lpmJSON).utf8))
		let request = try #require(BrokerRequests.evaluate(
			document: document, key: "CLOUDFLARE_API_TOKEN", environment: "live", project: project, protection: publicZone,
			brokeredBindings: [binding], schemaOverview: nil))
		return BrokerScopeReviewSheet.Review(binding: binding, request: request)
	}

	@Test("the review compares environment, destination, zone and permissions, marking only the zone")
	func reviewRows() throws {
		let review = try #require(try Self.review())
		#expect(review.confirmsZone)
		let rows = BrokerScopeReviewSheet.rows(for: review.change)
		#expect(rows.map(\.title) == ["Environment", "Destination", "Zone", "Permissions"])
		#expect(rows.filter(\.changed).map(\.title) == ["Zone"])
		let zone = try #require(rows.first { $0.title == "Zone" })
		#expect(zone.spokenLabel == "Zone, changed: approved now \(Self.zoneA); proposed \(Self.zoneB)")
		#expect(rows[0].spokenLabel == "Environment: Live (.env.live)")
		#expect(try Self.review(approvedZone: Self.zoneB) == nil, "Nothing to review once the approved zone is the proposed one")
	}

	@Test("approving keeps the binding's credential, stand-in and state, and takes the proposed scope")
	func approvedBinding() throws {
		let review = try #require(try Self.review())
		let current = BrokerRouteFixture.cloudflareBinding(zone: Self.zoneA)
		let updated = try #require(review.approvedBinding(from: current))
		#expect(updated.id == current.id)
		#expect(updated.placeholderShape == current.placeholderShape)
		#expect(updated.hiddenForm == "cf_lpm*** → api.cloudflare.com")
		#expect(updated.state == .active)
		guard case .http(let before) = current.spec, case .http(let after) = updated.spec else {
			Issue.record("Expected HTTP bindings")
			return
		}
		#expect(after.placeholder == before.placeholder)
		#expect(after.upstreamTrust == before.upstreamTrust)
		#expect(after.pathPolicy == .allowList(allowed: [.init(methods: ["GET"], pathPrefix: "/client/v4/zones/\(Self.zoneB)/dns_records", exact: true)]))
		#expect(BrokerScope(binding: updated) == review.change.proposed)
	}

	@Test("cached broker requests avoid repeated disk lookups during workspace queries and refresh when invalidated")
	@MainActor
	func cachedBrokerRequestsAvoidRepeatedDiskLookups() async throws {
		let made = try await BrokerRouteFixture.make()
		defer { made.cleanUp() }
		let folder = made.store.projectFolder(for: made.project)
		made.store.reloadKeyDescriptions()
		try #require(try await waitUntil { made.store.brokerRequestsDocuments[made.project.id] != nil })

		let readsAfterWarm = BrokerRequests.folderReads(of: folder)
		let snapshot = VaultWorkspaceSnapshot(project: made.project)
		let envs = made.store.orderedEnvironmentNames(for: made.project)
		for _ in 0..<20 {
			_ = made.store.brokerRoutes(in: "live", of: made.project)
			_ = made.store.unstoredBrokerKeys(in: envs, of: made.project)
			_ = made.store.environmentsWithPendingScopeChanges(of: made.project)
			_ = made.store.workspaceContentPresentation(
				for: made.project,
				snapshot: snapshot,
				environments: envs,
				selectedEnvironment: "live",
				isMatrix: true
			)
		}
		#expect(BrokerRequests.folderReads(of: folder) == readsAfterWarm)

		made.store.invalidateBrokerRequestsCache(for: made.project.id)
		_ = made.store.brokerRoutes(in: "live", of: made.project)
		#expect(BrokerRequests.folderReads(of: folder) == readsAfterWarm + 1)
	}

	@Test("workspace presentation cache validates project identity, filters displayed environments, and clears on close")
	@MainActor
	func workspacePresentationIdentityFilterAndEviction() async throws {
		let made = try await BrokerRouteFixture.make()
		defer { made.cleanUp() }

		// 1. Project identity check: adding a hidden occurrence of a previously-public key
		//    must never inherit the cached `publicKeys` from an older snapshot.
		var projectV1 = VaultProject(
			id: made.project.id,
			name: made.project.name,
			path: made.project.path,
			environments: ["dev": ["TOKEN": "pub-val"], "live": [:]]
		)
		let snapshotV1 = VaultWorkspaceSnapshot(project: projectV1)
		made.store.protectionLoadStates[projectV1.id] = .loaded
		made.store.protectionRecords[projectV1.id] = ProtectionRecord(
			vaultId: projectV1.id,
			generation: 1,
			public: ["dev": ["TOKEN"]],
			destinations: []
		)
		let pres1 = made.store.workspaceContentPresentation(
			for: projectV1,
			snapshot: snapshotV1,
			environments: ["dev", "live"],
			selectedEnvironment: "dev",
			isMatrix: true
		)
		#expect(pres1.publicKeys.contains("TOKEN"))

		// Mutate project (hidden TOKEN added to `live`) while still passing the older `snapshotV1`.
		projectV1.environments["live"] = ["TOKEN": "super-secret"]
		let pres2 = made.store.workspaceContentPresentation(
			for: projectV1,
			snapshot: snapshotV1,
			environments: ["dev", "live"],
			selectedEnvironment: "dev",
			isMatrix: true
		)
		#expect(!pres2.publicKeys.contains("TOKEN"))

		// 2. Orphaned binding in an undisplayed environment ("staging") must NOT be counted
		//    in `brokeredHiddenFormsByKey`, preventing false All Keys Through-LPM row shields.
		let liveBinding = BrokerRouteFixture.cloudflareBinding(zone: Self.zoneA)
		var orphanBinding = BrokerRouteFixture.cloudflareBinding(zone: Self.zoneA)
		orphanBinding.id = "orphan-staging-binding"
		orphanBinding.environment = "staging"
		made.store.brokerBindingsByProject[projectV1.id] = ProjectBindingsRecord(
			vaultId: projectV1.id,
			generation: 1,
			projectLabel: projectV1.name,
			bindings: [liveBinding, orphanBinding]
		)
		let pres3 = made.store.workspaceContentPresentation(
			for: projectV1,
			snapshot: snapshotV1,
			environments: ["dev", "live"],
			selectedEnvironment: "dev",
			isMatrix: true
		)
		let rowForms = pres3.brokeredHiddenFormsByKey["CLOUDFLARE_API_TOKEN"] ?? [:]
		#expect(Set(rowForms.keys) == ["live"])

		// 3. Closing or deleting a project clears `workspaceContentPresentationCache` and prunes broker cache.
		#expect(made.store.workspaceContentPresentationCache != nil)
		made.store.closeProject()
		#expect(made.store.workspaceContentPresentationCache == nil)
		made.store.projects = []
		#expect(made.store.brokerRequestsDocuments.isEmpty)
	}

	@Test("an admin credential can't be approved for every call, and stays an admin credential")
	func adminStaysAllowListed() throws {
		let broad = try #require(try Self.review(admin: true, entry: #"{"presetId":"cloudflare","action":"use-api"}"#))
		#expect(broad.blocker?.contains("admin credential") == true)
		#expect(!broad.canApprove)
		#expect(broad.approvedBinding(from: BrokerRouteFixture.cloudflareBinding(zone: Self.zoneA, admin: true)) == nil)

		let narrowed = try #require(try Self.review(admin: true))
		let updated = try #require(narrowed.approvedBinding(from: BrokerRouteFixture.cloudflareBinding(zone: Self.zoneA, admin: true)))
		guard case .http(let spec) = updated.spec else {
			Issue.record("Expected an HTTP binding")
			return
		}
		#expect(spec.isAdminClass)
	}
}
