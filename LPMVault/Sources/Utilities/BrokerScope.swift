import Foundation

/// What a brokered credential may reach and do, field by field. The inspector's
/// route, the table's Access column and the scope review are all built from it,
/// so one scope is never described two ways.
struct BrokerScope: Equatable, Sendable {
	enum Kind: Equatable, Sendable {
		case http
		case postgresql
	}

	/// What a scope review compares, in the order it lists them.
	enum Field: CaseIterable, Equatable, Sendable {
		case kind
		case service
		case destination
		case zone
		case database
		case role
		case permissions
	}

	/// Which requests the credential is added to.
	enum Access: Equatable, Sendable {
		/// Every call the key itself can make, except to the paths listed.
		case everything(except: [String])
		/// One allow-listed path.
		case rule(ProjectBindingsRecord.HttpPathRule)
		/// Several allow-listed paths.
		case rules([ProjectBindingsRecord.HttpPathRule])
		/// An empty allow-list.
		case nothing
		/// A database connection, whose permissions come from the role.
		case database
	}

	let kind: Kind
	let environment: String
	/// The provider a preset names, such as "Cloudflare"; nil for a custom service or a database.
	let service: String?
	/// The hosts an HTTP credential is sent to, lowercased.
	let hosts: [String]
	/// A database credential's server as `host:port`, nil until a connection URL names it.
	let server: String?
	let database: String?
	let role: String?
	/// The Cloudflare zone a DNS read is locked to.
	let zone: String?
	/// The built-in task the scope carries out, such as "Read DNS records".
	let task: String?
	let access: Access
	/// Where the credential goes in each request, such as "Authorization: Bearer".
	let placement: String?

	/// Whether the credential is added to every call the key can make.
	var isBroad: Bool {
		if case .everything = access { return true }
		return false
	}
}

extension BrokerScope {
	init(binding: ProjectBindingsRecord.BindingRecord) {
		switch binding.spec {
		case .postgresql(let pg):
			self.init(
				kind: .postgresql,
				environment: binding.environment,
				service: nil,
				hosts: [],
				server: "\(pg.host):\(pg.port)",
				database: pg.database,
				role: pg.user,
				zone: nil,
				task: nil,
				access: .database,
				placement: nil
			)
		case .http(let http):
			let preset = Self.preset(for: http.presetId)
			let zone = Self.cloudflareDnsZone(presetId: preset?.id, policy: http.pathPolicy)
			self.init(
				kind: .http,
				environment: binding.environment,
				service: preset?.displayName,
				hosts: http.hosts.map { $0.lowercased() },
				server: nil,
				database: nil,
				role: nil,
				zone: zone,
				task: zone == nil ? nil : Self.cloudflareDnsTask,
				access: Self.access(for: http.pathPolicy),
				placement: Self.placementLabel(http.placements)
			)
		}
	}

	init(proposal: BrokerRequestProposal, environment: String) {
		switch proposal {
		case .postgresql(let pg):
			self.init(
				kind: .postgresql,
				environment: environment,
				service: nil,
				hosts: [],
				server: nil,
				database: nil,
				role: nil,
				zone: nil,
				task: BrokerTaskCatalog.action(id: pg.actionId, forProviderId: BrokerTaskCatalog.postgresqlProviderId).title,
				access: .database,
				placement: nil
			)
		case .http(let http):
			let preset = Self.preset(for: http.presetId)
			let zone = Self.cloudflareDnsZone(presetId: preset?.id, policy: http.pathPolicy)
			self.init(
				kind: .http,
				environment: environment,
				service: preset?.displayName,
				hosts: http.hosts.map { $0.lowercased() },
				server: nil,
				database: nil,
				role: nil,
				zone: zone,
				task: zone == nil ? nil : Self.cloudflareDnsTask,
				access: Self.access(for: http.pathPolicy),
				placement: Self.placementLabel(http.placements)
			)
		}
	}

	/// The fields `proposed` changes, in review order. A change of kind is the
	/// only change named, since the other fields then don't compare.
	func changes(to proposed: BrokerScope) -> [Field] {
		guard kind == proposed.kind else { return [.kind] }
		var fields: [Field] = []
		if service != proposed.service { fields.append(.service) }
		if hosts.sorted() != proposed.hosts.sorted() || server != proposed.server { fields.append(.destination) }
		if zone != proposed.zone { fields.append(.zone) }
		if database != proposed.database { fields.append(.database) }
		if role != proposed.role { fields.append(.role) }
		if permissionsKey != proposed.permissionsKey || placement != proposed.placement { fields.append(.permissions) }
		return fields
	}

	/// The permissions with the zone taken out, so a new zone reads as one change, not two.
	private var permissionsKey: Access {
		guard let zone, case .rule(var rule) = access else { return access }
		rule.pathPrefix = rule.pathPrefix.replacingOccurrences(of: zone, with: "{zone}")
		return .rule(rule)
	}

	private static let cloudflareDnsTask = "Read DNS records"

	private static func preset(for presetId: String?) -> ApiKeyProviderPreset? {
		guard let presetId else { return nil }
		return ApiKeyProviderCatalog.presets.first { $0.id == presetId || $0.rustPresetId == presetId }
	}

	/// The zone of a Cloudflare credential locked to exact GETs of one zone's DNS records.
	private static func cloudflareDnsZone(presetId: String?, policy: ProjectBindingsRecord.HttpPathPolicy) -> String? {
		guard presetId == BrokerTaskCatalog.cloudflareProviderId,
			case .allowList(let rules) = policy,
			rules.count == 1,
			rules[0].exact,
			rules[0].methods.map({ $0.uppercased() }) == ["GET"]
		else { return nil }
		return BrokerTaskCatalog.extractCloudflareZoneId(fromPath: rules[0].pathPrefix)
	}

	private static func access(for policy: ProjectBindingsRecord.HttpPathPolicy) -> Access {
		switch policy {
		case .denyList(let denied):
			return .everything(except: denied.map(\.pathPrefix))
		case .allowList(let rules):
			switch rules.count {
			case 0: return .nothing
			case 1: return .rule(normalized(rules[0]))
			default: return .rules(rules.map(normalized))
			}
		}
	}

	private static func normalized(_ rule: ProjectBindingsRecord.HttpPathRule) -> ProjectBindingsRecord.HttpPathRule {
		ProjectBindingsRecord.HttpPathRule(
			methods: Array(Set(rule.methods.map { $0.uppercased() })).sorted(),
			pathPrefix: rule.pathPrefix,
			exact: rule.exact
		)
	}

	private static func placementLabel(_ placements: [ProjectBindingsRecord.HttpPlacement]) -> String? {
		placements.isEmpty ? nil : placements.map(\.displayLabel).joined(separator: ", ")
	}
}

// MARK: - Wording

extension BrokerScope {
	/// Where the credential goes: its hosts, two at most before a count, or its database server.
	var destinationText: String? {
		switch kind {
		case .postgresql:
			return server
		case .http:
			guard let first = hosts.first else { return nil }
			return hosts.count <= 2 ? hosts.joined(separator: ", ") : "\(first) +\(hosts.count - 1)"
		}
	}

	/// What the credential may do, in one line: "Read DNS records · GET only",
	/// "POST only · /emails" or "All API calls this key can make".
	var allowsText: String {
		switch access {
		case .database:
			if let task { return task }
			return [database.map { "Database \($0)" }, role.map { "role \($0)" }].compactMap { $0 }.joined(separator: " · ")
		case .everything(let except):
			return except.isEmpty
				? Self.everythingText
				: "\(Self.everythingText), except \(except.joined(separator: ", "))"
		case .rule(let rule):
			let methods = Self.methodsText(rule.methods)
			if let task { return "\(task) · \(methods)" }
			return "\(methods) · \(pathText(rule))"
		case .rules(let rules):
			return "\(rules.count) allowed paths"
		case .nothing:
			return "No requests allowed"
		}
	}

	/// The environment the scope applies in, as "Live only".
	var environmentText: String {
		"\(BrokerTaskCatalog.reviewEnvironmentLabel(for: environment)) only"
	}

	/// The scope's permissions as a review lists them: what may be sent, the
	/// path when there's one, and where the credential goes in the request.
	var permissionLines: [String] {
		var lines: [String] = []
		switch access {
		case .database:
			lines.append(task ?? "Permissions come from the database role")
		case .everything:
			lines.append(allowsText)
		case .rule(let rule):
			lines.append("\(Self.methodsText(rule.methods)) · \(rule.exact ? "exact path" : "path prefix")")
			lines.append(pathText(rule))
		case .rules(let rules):
			lines.append("\(rules.count) allowed paths")
			lines.append(contentsOf: rules.map { "\(Self.methodsText($0.methods)) \(pathText($0))" })
		case .nothing:
			lines.append(allowsText)
		}
		if let placement { lines.append(placement) }
		return lines
	}

	/// A rule's path, a prefix ending in `/*`, with the zone shortened.
	func pathText(_ rule: ProjectBindingsRecord.HttpPathRule) -> String {
		var path = rule.pathPrefix
		if let zone { path = path.replacingOccurrences(of: zone, with: Self.leadingZone(zone)) }
		if rule.exact { return path }
		return path.hasSuffix("/") ? "\(path)*" : "\(path)/*"
	}

	static let everythingText = "All API calls this key can make"

	static func methodsText(_ methods: [String]) -> String {
		methods.isEmpty ? "Any method" : "\(methods.joined(separator: ", ")) only"
	}

	/// A zone's first and last eight characters, which tell zones apart at a glance.
	static func shortZone(_ zone: String) -> String {
		zone.count > 20 ? "\(zone.prefix(8))…\(zone.suffix(8))" : zone
	}

	/// A zone's first eight characters, as a path names it.
	static func leadingZone(_ zone: String) -> String {
		zone.count > 12 ? "\(zone.prefix(8))…" : zone
	}
}

/// How lpm.json's proposed scope differs from the approved one, in the words
/// the route's pending box and the scope review use.
struct BrokerScopeChange: Equatable, Sendable {
	let approved: BrokerScope
	let proposed: BrokerScope
	let fields: [BrokerScope.Field]

	init(approved: BrokerScope, proposed: BrokerScope) {
		self.approved = approved
		self.proposed = proposed
		fields = approved.changes(to: proposed)
	}

	/// Why the proposal can't be approved over the existing binding: it asks
	/// for a different kind of credential, which needs setting up again.
	var blocker: String? {
		if fields.contains(.kind) {
			return proposed.kind == .postgresql
				? "lpm.json now asks for a database connection, while this key goes through LPM as an API key. Remove the binding, then set it up again."
				: "lpm.json now asks for an API key, while this key goes through LPM as a database connection. Remove the binding, then set it up again."
		}
		return nil
	}

	/// What the route's pending box says, naming the one thing that moved.
	var headline: String {
		switch fields {
		case [.zone]: "lpm.json proposes a new zone"
		case [.destination]: "lpm.json proposes a new destination"
		case [.permissions]: "lpm.json proposes new permissions"
		case [.service]: "lpm.json proposes a different service"
		case [.kind]: proposed.kind == .postgresql ? "lpm.json asks for a database connection" : "lpm.json asks for an API key"
		default: "lpm.json proposes a new scope"
		}
	}

	/// The proposed value of the one field that changes, or the fields when several do.
	var proposedValue: String? {
		switch fields {
		case []: nil
		case [.zone]: proposed.zone
		case [.destination]: proposed.destinationText
		case [.permissions]: proposed.allowsText
		case [.service]: proposed.service ?? "Custom HTTP service"
		case [.kind]: nil
		default: Self.list(fields.map(\.title)) + " change"
		}
	}

	/// The review's first sentence: what lpm.json asks for now, and why when Vault knows.
	/// `zoneSource` is the environment whose public CLOUDFLARE_ZONE_ID gave the proposed zone.
	func explanation(key: String, zoneSource: String?) -> String {
		let ending = "Nothing changes until you approve."
		switch fields {
		case [.zone]:
			if let zoneSource {
				return "lpm.json now asks for a different Cloudflare zone because CLOUDFLARE_ZONE_ID changed in \(VaultProject.displayName(for: zoneSource)). \(ending)"
			}
			return "lpm.json now asks for a different Cloudflare zone. \(ending)"
		case [.destination]:
			return "lpm.json now sends \(key) to a different destination. \(ending)"
		case [.permissions]:
			return "lpm.json now asks for different permissions for \(key). \(ending)"
		default:
			return blocker ?? "lpm.json now asks for a different scope for \(key). \(ending)"
		}
	}

	/// "A", "A and B", or "A, B and C", with only the first capitalized.
	private static func list(_ items: [String]) -> String {
		guard let first = items.first else { return "" }
		let rest = items.dropFirst().map { $0.lowercased() }
		switch rest.count {
		case 0: return first
		case 1: return "\(first) and \(rest[0])"
		default: return "\(first), \(rest.dropLast().joined(separator: ", ")) and \(rest[rest.count - 1])"
		}
	}
}

extension BrokerScope.Field {
	/// The field's name as the review's rows label it.
	var title: String {
		switch self {
		case .kind: "Credential"
		case .service: "Service"
		case .destination: "Destination"
		case .zone: "Zone"
		case .database: "Database"
		case .role: "Role"
		case .permissions: "Permissions"
		}
	}
}

extension ProjectBindingsRecord.HttpPlacement {
	/// Where the credential goes in a request, as a review names it.
	var displayLabel: String {
		switch self {
		case .authorizationBearer: "Authorization: Bearer"
		case .rawAuthorization: "Authorization"
		case .authorizationScheme(let scheme): "Authorization: \(scheme)"
		case .basicUsername: "HTTP Basic (username)"
		case .basicPassword: "HTTP Basic (password)"
		case .header(let name): "Header: \(name)"
		case .queryParam(let name, _): "Query: \(name)"
		case .websocketJsonField: "WebSocket JSON field"
		}
	}
}
