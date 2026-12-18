import Darwin
import Foundation
import LPMEnv

/// Per-project secret protection policy stored in both the shared companion
/// `protection` record and the authoritative broker-group `protection:<b64url>`
/// record. Mirrors `lpm_env_companion::protection::ProtectionRecord`.
struct ProtectionRecord: Equatable, Sendable {
	static let schemaVersion: UInt8 = 1
	static let maxRecordBytes = 100 * 1024
	static let maxGeneration: UInt64 = UInt64(Int64.max)
	static let maxPublicEnvironments = 256
	static let maxPublicKeysPerEnvironment = 4_096
	static let maxDestinations = 512
	static let maxDestinationFieldBytes = 256

	enum DestinationKind: String, Codable, Equatable, Hashable, Comparable, Sendable {
		case connect
		case push
		case cloudPush
		case cloudShare
		case oidc
		case ciPolicy

		static func < (lhs: Self, rhs: Self) -> Bool {
			lhs.order < rhs.order
		}

		private var order: Int {
			switch self {
			case .connect: 0
			case .push: 1
			case .cloudPush: 2
			case .cloudShare: 3
			case .oidc: 4
			case .ciPolicy: 5
			}
		}
	}

	struct ApprovedDestination: Codable, Equatable, Hashable, Comparable, Sendable {
		let kind: DestinationKind
		let provider: String
		let account: String
		let project: String
		let environment: String

		static func < (lhs: Self, rhs: Self) -> Bool {
			if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
			if lhs.provider != rhs.provider { return lhs.provider < rhs.provider }
			if lhs.account != rhs.account { return lhs.account < rhs.account }
			if lhs.project != rhs.project { return lhs.project < rhs.project }
			return lhs.environment < rhs.environment
		}

		var isValid: Bool {
			for value in [provider, account, project, environment] {
				if value.isEmpty || value.utf8.count > ProtectionRecord.maxDestinationFieldBytes { return false }
				if value.trimmingCharacters(in: .whitespacesAndNewlines) != value { return false }
				if value.unicodeScalars.contains(where: ProtectionRecord.isDisallowedMetadataChar) { return false }
			}
			return true
		}

		static func cloudPush(registryOrigin: String, principalId: String, vaultId: String) -> Self {
			Self(kind: .cloudPush, provider: "lpm@\(registryOrigin)", account: principalId, project: vaultId, environment: "all")
		}

		static func cloudShare(registryOrigin: String, organizationId: String, vaultId: String) -> Self {
			Self(kind: .cloudShare, provider: "lpm@\(registryOrigin)", account: organizationId, project: vaultId, environment: "all")
		}
	}

	let schemaVersion: UInt8
	let vaultId: String
	var generation: UInt64
	/// Explicitly public keys per environment, stored sorted and deduplicated.
	var `public`: [String: [String]]
	/// Approved outbound destinations, stored sorted and deduplicated.
	var destinations: [ApprovedDestination]

	init(
		schemaVersion: UInt8 = ProtectionRecord.schemaVersion,
		vaultId: String,
		generation: UInt64 = 1,
		public publicKeys: [String: [String]] = [:],
		destinations: [ApprovedDestination] = []
	) {
		self.schemaVersion = schemaVersion
		self.vaultId = vaultId
		self.generation = generation
		self.`public` = publicKeys.mapValues { Array(Set($0)).sorted() }
		self.destinations = Array(Set(destinations)).sorted()
	}

	static func empty(vaultId: String, generation: UInt64 = 1) -> Self {
		Self(vaultId: vaultId, generation: generation)
	}

	/// Whether `other` is strictly weaker than `self` (lower generation, extra
	/// public keys, or extra approved destinations).
	func isStricterOrNewer(than other: ProtectionRecord) -> Bool {
		if other.generation < generation { return true }
		for (environment, otherKeys) in other.`public` {
			let myKeys = Set(`public`[environment] ?? [])
			if otherKeys.contains(where: { !myKeys.contains($0) }) { return true }
		}
		let myDestinations = Set(destinations)
		if other.destinations.contains(where: { !myDestinations.contains($0) }) { return true }
		return false
	}

	func validate(expectedVaultId: String? = nil) throws(BrokeredEngine.Failure) {
		guard schemaVersion == Self.schemaVersion else {
			throw .init(code: "protection.invalid_record", message: "The protection record schema version is unknown.")
		}
		guard EnvValidation.isSafeVaultId(vaultId) else {
			throw .init(code: "protection.invalid_record", message: "The protection record env project ID is invalid.")
		}
		if let expectedVaultId, vaultId != expectedVaultId {
			throw .init(code: "protection.invalid_record", message: "The protection record names another env project.")
		}
		guard generation > 0, generation <= Self.maxGeneration else {
			throw .init(code: "protection.invalid_record", message: "The protection record generation is out of range.")
		}
		guard `public`.count <= Self.maxPublicEnvironments else {
			throw .init(code: "protection.invalid_record", message: "The protection record lists too many environments.")
		}
		for (environment, keys) in `public` {
			guard EnvValidation.isValidEnvironmentName(environment) else {
				throw .init(code: "protection.invalid_record", message: "The protection record names an invalid environment.")
			}
			guard keys.count <= Self.maxPublicKeysPerEnvironment else {
				throw .init(code: "protection.invalid_record", message: "The protection record lists too many public keys.")
			}
			guard Set(keys).count == keys.count, keys.allSatisfy(EnvValidation.isValidVariableName) else {
				throw .init(code: "protection.invalid_record", message: "The protection record lists an invalid or duplicate public key.")
			}
		}
		guard destinations.count <= Self.maxDestinations,
			Set(destinations).count == destinations.count,
			destinations.allSatisfy(\.isValid)
		else {
			throw .init(code: "protection.invalid_record", message: "The protection record lists invalid or duplicate destinations.")
		}
	}

	/// Canonical compact JSON matching `ProtectionRecord::encode` in `lpm-env-companion`.
	func encoded() throws(BrokeredEngine.Failure) -> Data {
		try validate()
		var publicMembers: [LPMConfigJSON.Member] = []
		for env in `public`.keys.sorted() {
			let keys = Array(Set(`public`[env] ?? [])).sorted()
			publicMembers.append(.init(key: env, value: .array(keys.map(LPMConfigJSON.string))))
		}
		let destinationValues: [LPMConfigJSON] = Array(Set(destinations)).sorted().map { destination in
			.object([
				.init(key: "kind", value: .string(destination.kind.rawValue)),
				.init(key: "provider", value: .string(destination.provider)),
				.init(key: "account", value: .string(destination.account)),
				.init(key: "project", value: .string(destination.project)),
				.init(key: "environment", value: .string(destination.environment)),
			])
		}
		let root = LPMConfigJSON.object([
			.init(key: "schemaVersion", value: .number(String(schemaVersion))),
			.init(key: "vaultId", value: .string(vaultId)),
			.init(key: "generation", value: .number(String(generation))),
			.init(key: "public", value: .object(publicMembers)),
			.init(key: "destinations", value: .array(destinationValues)),
		])
		let data: Data
		do { data = try root.compactData(maximumBytes: Self.maxRecordBytes) } catch {
			throw .init(code: "protection.invalid_record", message: "The protection record couldn’t be encoded within the size limit.")
		}
		return data
	}

	static func parse(vaultId: String, data: Data) throws(BrokeredEngine.Failure) -> ProtectionRecord {
		guard data.count <= maxRecordBytes else {
			throw .init(code: "protection.invalid_record", message: "The protection record is too large.")
		}
		let json: LPMConfigJSON
		do { json = try LPMConfigJSON(parsing: data, rejectDuplicateKeys: true) } catch {
			throw .init(code: "protection.invalid_record", message: "The protection record is malformed.")
		}
		return try parse(vaultId: vaultId, json: json)
	}

	static func parse(vaultId: String, json: LPMConfigJSON) throws(BrokeredEngine.Failure) -> ProtectionRecord {
		guard case .object(let members) = json else {
			throw .init(code: "protection.invalid_record", message: "The protection record must be an object.")
		}
		let allowedKeys: Set<String> = ["schemaVersion", "vaultId", "generation", "public", "destinations"]
		for member in members where !allowedKeys.contains(member.key) {
			throw .init(code: "protection.invalid_record", message: "The protection record contains an unknown field.")
		}
		guard case .number(let verRaw)? = json["schemaVersion"], let ver = UInt8(verRaw),
			case .string(let recordVaultId)? = json["vaultId"],
			case .number(let genRaw)? = json["generation"], let gen = UInt64(genRaw)
		else {
			throw .init(code: "protection.invalid_record", message: "The protection record is missing required fields.")
		}
		var publicMap: [String: [String]] = [:]
		if let publicJSON = json["public"] {
			guard case .object(let envMembers) = publicJSON else {
				throw .init(code: "protection.invalid_record", message: "The protection record public map is malformed.")
			}
			guard envMembers.count <= maxPublicEnvironments else {
				throw .init(code: "protection.invalid_record", message: "The protection record lists too many environments.")
			}
			for envMember in envMembers {
				guard case .array(let keyItems) = envMember.value else {
					throw .init(code: "protection.invalid_record", message: "The protection record public key list is malformed.")
				}
				var seen = Set<String>()
				var keys: [String] = []
				for item in keyItems {
					guard case .string(let key) = item, seen.insert(key).inserted else {
						throw .init(code: "protection.invalid_record", message: "The protection record lists a malformed or duplicate public key.")
					}
					keys.append(key)
				}
				publicMap[envMember.key] = keys.sorted()
			}
		}
		var destinations: [ApprovedDestination] = []
		if let destJSON = json["destinations"] {
			guard case .array(let destItems) = destJSON else {
				throw .init(code: "protection.invalid_record", message: "The protection record destinations list is malformed.")
			}
			var seen = Set<ApprovedDestination>()
			for item in destItems {
				guard case .object(let fields) = item else {
					throw .init(code: "protection.invalid_record", message: "A protection record destination is malformed.")
				}
				let allowedDestKeys: Set<String> = ["kind", "provider", "account", "project", "environment"]
				guard fields.count == allowedDestKeys.count, fields.allSatisfy({ allowedDestKeys.contains($0.key) }),
					case .string(let kindRaw)? = item["kind"], let kind = DestinationKind(rawValue: kindRaw),
					case .string(let provider)? = item["provider"],
					case .string(let account)? = item["account"],
					case .string(let project)? = item["project"],
					case .string(let environment)? = item["environment"]
				else {
					throw .init(code: "protection.invalid_record", message: "A protection record destination has invalid fields.")
				}
				let dest = ApprovedDestination(kind: kind, provider: provider, account: account, project: project, environment: environment)
				guard seen.insert(dest).inserted else {
					throw .init(code: "protection.invalid_record", message: "The protection record lists a duplicate destination.")
				}
				destinations.append(dest)
			}
		}
		let record = ProtectionRecord(
			schemaVersion: ver,
			vaultId: recordVaultId,
			generation: gen,
			public: publicMap,
			destinations: destinations
		)
		try record.validate(expectedVaultId: vaultId)
		return record
	}

	func jsonValue() throws(BrokeredEngine.Failure) -> LPMConfigJSON {
		let data = try encoded()
		do { return try LPMConfigJSON(parsing: data, rejectDuplicateKeys: true) } catch {
			throw .init(code: "protection.invalid_record", message: "The protection record couldn’t be parsed.")
		}
	}

	fileprivate static func isDisallowedMetadataChar(_ scalar: Unicode.Scalar) -> Bool {
		if scalar.properties.generalCategory == .control { return true }
		if scalar != " ", scalar.properties.isWhitespace { return true }
		switch scalar.value {
		case 0x00AD, 0x034F, 0x0600...0x0605, 0x061C, 0x06DD, 0x070F,
			0x0890...0x0891, 0x08E2, 0x115F...0x1160, 0x17B4...0x17B5,
			0x180B...0x180F, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x206F,
			0x2800, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFFB,
			0x110BD, 0x110CD, 0x13430...0x1343F, 0x1BCA0...0x1BCA3,
			0x1D173...0x1D17A, 0xE0000...0xE0FFF:
			return true
		default:
			return false
		}
	}
}

/// Shared-group `brokered` companion mirror: `{ env: { KEY: BrokeredKeyEntry } }`.
struct BrokeredMirror: Equatable, Sendable, Codable {
	struct Entry: Equatable, Sendable, Codable {
		let bindingId: String
		let generation: UInt64
		let kind: String
		let label: String
		let hiddenForm: String
		let placeholderShape: String
	}

	var environments: [String: [String: Entry]]

	init(_ environments: [String: [String: Entry]] = [:]) {
		self.environments = environments
	}

	init(from decoder: any Decoder) throws {
		let container = try decoder.singleValueContainer()
		environments = try container.decode([String: [String: Entry]].self)
	}

	func encode(to encoder: any Encoder) throws {
		var container = encoder.singleValueContainer()
		try container.encode(environments)
	}

	var isEmpty: Bool {
		environments.values.allSatisfy(\.isEmpty)
	}

	/// Every converted key name per environment.
	var keysByEnvironment: [String: [String]] {
		environments.compactMapValues { entries in
			entries.isEmpty ? nil : entries.keys.sorted()
		}
	}
}

/// Authoritative per-project Level-3 bindings record stored in the broker
/// Keychain group (`bindings:<b64url(vaultId)>`). Mirrors
/// `lpm_env_companion::brokered::ProjectBindingsRecord` 1:1.
struct ProjectBindingsRecord: Equatable, Sendable, Codable {
	static let schemaVersion: UInt8 = 1

	enum PgProvider: String, Equatable, Sendable, Codable {
		case generic, supabase, neon, rds, railway, local
	}

	enum PgConnectionMode: String, Equatable, Sendable, Codable {
		case direct
		case sessionPooler = "session-pooler"
		case transactionPooler = "transaction-pooler"
		case dedicatedPooler = "dedicated-pooler"
	}

	enum PgUrlSyntax: String, Equatable, Sendable, Codable {
		case uri
		case keywordValue = "keyword-value"
		case jdbc
		case discreteVars = "discrete-vars"
	}

	enum PgUpstreamAuth: String, Equatable, Sendable, Codable {
		case scram
		case scramPlus = "scram-plus"
		case cleartextOverTls = "cleartext-over-tls"
	}

	enum PgTrustPreset: String, Equatable, Sendable, Codable {
		case supabaseRoot2021 = "supabase-root2021"
		case rdsGlobalBundle = "rds-global-bundle"
	}

	enum PgPinMethod: String, Equatable, Sendable, Codable {
		case spkiSha256 = "spki-sha256"
	}

	enum PgUpstreamTrust: Equatable, Sendable, Codable {
		case bundledRoots
		case providerPreset(preset: PgTrustPreset)
		case customCa(caPem: String)
		case firstContactPin(spkiSha256: String, method: PgPinMethod)

		private enum CodingKeys: String, CodingKey { case kind, preset, caPem, spkiSha256, method }

		init(from decoder: any Decoder) throws {
			let container = try decoder.container(keyedBy: CodingKeys.self)
			switch try container.decode(String.self, forKey: .kind) {
			case "bundled-roots":
				self = .bundledRoots
			case "provider-preset":
				self = .providerPreset(preset: try container.decode(PgTrustPreset.self, forKey: .preset))
			case "custom-ca":
				self = .customCa(caPem: try container.decode(String.self, forKey: .caPem))
			case "first-contact-pin":
				self = .firstContactPin(
					spkiSha256: try container.decode(String.self, forKey: .spkiSha256),
					method: try container.decode(PgPinMethod.self, forKey: .method)
				)
			default:
				throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "Unknown PgUpstreamTrust kind")
			}
		}

		func encode(to encoder: any Encoder) throws {
			var container = encoder.container(keyedBy: CodingKeys.self)
			switch self {
			case .bundledRoots:
				try container.encode("bundled-roots", forKey: .kind)
			case .providerPreset(let preset):
				try container.encode("provider-preset", forKey: .kind)
				try container.encode(preset, forKey: .preset)
			case .customCa(let caPem):
				try container.encode("custom-ca", forKey: .kind)
				try container.encode(caPem, forKey: .caPem)
			case .firstContactPin(let spkiSha256, let method):
				try container.encode("first-contact-pin", forKey: .kind)
				try container.encode(spkiSha256, forKey: .spkiSha256)
				try container.encode(method, forKey: .method)
			}
		}
	}

	struct PgReadabilityProbe: Equatable, Sendable, Codable {
		let pgAuthidReadable: Bool
		let cronJobReadable: Bool
		let probedAt: UInt64
	}

	enum PgCredentialMode: String, Equatable, Sendable, Codable {
		case `static`
	}

	struct PgDiscreteKeys: Equatable, Sendable, Codable {
		var hostKey: String?
		var portKey: String?
		var userKey: String?
		var databaseKey: String?

		var allKeys: [String] {
			[hostKey, portKey, userKey, databaseKey].compactMap { $0 }
		}
	}

	struct PostgresqlBinding: Equatable, Sendable, Codable {
		var host: String
		var port: UInt16
		var unixSocketPath: String?
		var database: String
		var user: String
		var provider: PgProvider
		var mode: PgConnectionMode
		var urlSyntax: PgUrlSyntax
		var keptParams: [String: String]
		var upstreamAuth: PgUpstreamAuth
		var requireChannelBinding: Bool
		var requireAuth: String?
		var plaintextLoopback: Bool
		var allowLocalVmBridgePlaintext: Bool
		var trust: PgUpstreamTrust
		var serverVersionMajor: UInt16?
		var readability: PgReadabilityProbe?
		var credentialMode: PgCredentialMode
		var routingOptions: String?
		var discreteKeys: PgDiscreteKeys?

		init(
			host: String,
			port: UInt16,
			unixSocketPath: String? = nil,
			database: String,
			user: String,
			provider: PgProvider = .generic,
			mode: PgConnectionMode = .direct,
			urlSyntax: PgUrlSyntax = .uri,
			keptParams: [String: String] = [:],
			upstreamAuth: PgUpstreamAuth = .scram,
			requireChannelBinding: Bool = false,
			requireAuth: String? = nil,
			plaintextLoopback: Bool = false,
			allowLocalVmBridgePlaintext: Bool = false,
			trust: PgUpstreamTrust = .bundledRoots,
			serverVersionMajor: UInt16? = nil,
			readability: PgReadabilityProbe? = nil,
			credentialMode: PgCredentialMode = .static,
			routingOptions: String? = nil,
			discreteKeys: PgDiscreteKeys? = nil
		) {
			self.host = host
			self.port = port
			self.unixSocketPath = unixSocketPath
			self.database = database
			self.user = user
			self.provider = provider
			self.mode = mode
			self.urlSyntax = urlSyntax
			self.keptParams = keptParams
			self.upstreamAuth = upstreamAuth
			self.requireChannelBinding = requireChannelBinding
			self.requireAuth = requireAuth
			self.plaintextLoopback = plaintextLoopback
			self.allowLocalVmBridgePlaintext = allowLocalVmBridgePlaintext
			self.trust = trust
			self.serverVersionMajor = serverVersionMajor
			self.readability = readability
			self.credentialMode = credentialMode
			self.routingOptions = routingOptions
			self.discreteKeys = discreteKeys
		}

		private enum CodingKeys: String, CodingKey {
			case host, port, unixSocketPath, database, user, provider, mode, urlSyntax
			case keptParams, upstreamAuth, requireChannelBinding, requireAuth
			case plaintextLoopback, allowLocalVmBridgePlaintext, trust, serverVersionMajor
			case readability, credentialMode, routingOptions, discreteKeys
		}

		init(from decoder: any Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			host = try c.decode(String.self, forKey: .host)
			port = try c.decode(UInt16.self, forKey: .port)
			unixSocketPath = try c.decodeIfPresent(String.self, forKey: .unixSocketPath)
			database = try c.decode(String.self, forKey: .database)
			user = try c.decode(String.self, forKey: .user)
			provider = try c.decode(PgProvider.self, forKey: .provider)
			mode = try c.decode(PgConnectionMode.self, forKey: .mode)
			urlSyntax = try c.decode(PgUrlSyntax.self, forKey: .urlSyntax)
			keptParams = try c.decodeIfPresent([String: String].self, forKey: .keptParams) ?? [:]
			upstreamAuth = try c.decode(PgUpstreamAuth.self, forKey: .upstreamAuth)
			requireChannelBinding = try c.decodeIfPresent(Bool.self, forKey: .requireChannelBinding) ?? false
			requireAuth = try c.decodeIfPresent(String.self, forKey: .requireAuth)
			plaintextLoopback = try c.decodeIfPresent(Bool.self, forKey: .plaintextLoopback) ?? false
			allowLocalVmBridgePlaintext = try c.decodeIfPresent(Bool.self, forKey: .allowLocalVmBridgePlaintext) ?? false
			trust = try c.decode(PgUpstreamTrust.self, forKey: .trust)
			serverVersionMajor = try c.decodeIfPresent(UInt16.self, forKey: .serverVersionMajor)
			readability = try c.decodeIfPresent(PgReadabilityProbe.self, forKey: .readability)
			credentialMode = try c.decodeIfPresent(PgCredentialMode.self, forKey: .credentialMode) ?? .static
			routingOptions = try c.decodeIfPresent(String.self, forKey: .routingOptions)
			discreteKeys = try c.decodeIfPresent(PgDiscreteKeys.self, forKey: .discreteKeys)
		}
	}

	enum HttpPlacement: Equatable, Sendable, Codable {
		case authorizationBearer
		case rawAuthorization
		case authorizationScheme(scheme: String)
		case header(name: String)
		case basicUsername
		case basicPassword(username: String?)
		case queryParam(name: String, pathPrefix: String?)
		case websocketJsonField(pathPrefix: String, events: [String], fieldPath: [String])

		private enum CodingKeys: String, CodingKey {
			case kind, scheme, name, username, pathPrefix, events, fieldPath
		}

		init(from decoder: any Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			switch try c.decode(String.self, forKey: .kind) {
			case "authorization-bearer":
				self = .authorizationBearer
			case "raw-authorization":
				self = .rawAuthorization
			case "authorization-scheme":
				self = .authorizationScheme(scheme: try c.decode(String.self, forKey: .scheme))
			case "header":
				self = .header(name: try c.decode(String.self, forKey: .name))
			case "basic-username":
				self = .basicUsername
			case "basic-password":
				self = .basicPassword(username: try c.decodeIfPresent(String.self, forKey: .username))
			case "query-param":
				self = .queryParam(
					name: try c.decode(String.self, forKey: .name),
					pathPrefix: try c.decodeIfPresent(String.self, forKey: .pathPrefix)
				)
			case "websocket-json-field":
				self = .websocketJsonField(
					pathPrefix: try c.decode(String.self, forKey: .pathPrefix),
					events: try c.decode([String].self, forKey: .events),
					fieldPath: try c.decode([String].self, forKey: .fieldPath)
				)
			default:
				throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown HttpPlacement kind")
			}
		}

		func encode(to encoder: any Encoder) throws {
			var c = encoder.container(keyedBy: CodingKeys.self)
			switch self {
			case .authorizationBearer:
				try c.encode("authorization-bearer", forKey: .kind)
			case .rawAuthorization:
				try c.encode("raw-authorization", forKey: .kind)
			case .authorizationScheme(let scheme):
				try c.encode("authorization-scheme", forKey: .kind)
				try c.encode(scheme, forKey: .scheme)
			case .header(let name):
				try c.encode("header", forKey: .kind)
				try c.encode(name, forKey: .name)
			case .basicUsername:
				try c.encode("basic-username", forKey: .kind)
			case .basicPassword(let username):
				try c.encode("basic-password", forKey: .kind)
				try c.encodeIfPresent(username, forKey: .username)
			case .queryParam(let name, let pathPrefix):
				try c.encode("query-param", forKey: .kind)
				try c.encode(name, forKey: .name)
				try c.encodeIfPresent(pathPrefix, forKey: .pathPrefix)
			case .websocketJsonField(let pathPrefix, let events, let fieldPath):
				try c.encode("websocket-json-field", forKey: .kind)
				try c.encode(pathPrefix, forKey: .pathPrefix)
				try c.encode(events, forKey: .events)
				try c.encode(fieldPath, forKey: .fieldPath)
			}
		}
	}

	struct HttpPathRule: Equatable, Sendable, Codable {
		var methods: [String]
		var pathPrefix: String
		var exact: Bool

		init(methods: [String] = [], pathPrefix: String, exact: Bool = false) {
			self.methods = methods
			self.pathPrefix = pathPrefix
			self.exact = exact
		}

		private enum CodingKeys: String, CodingKey { case methods, pathPrefix, exact }

		init(from decoder: any Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			methods = try c.decodeIfPresent([String].self, forKey: .methods) ?? []
			pathPrefix = try c.decode(String.self, forKey: .pathPrefix)
			exact = try c.decodeIfPresent(Bool.self, forKey: .exact) ?? false
		}
	}

	enum HttpPathPolicy: Equatable, Sendable, Codable {
		case denyList(denied: [HttpPathRule])
		case allowList(allowed: [HttpPathRule])

		private enum CodingKeys: String, CodingKey { case mode, denied, allowed }

		init(from decoder: any Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			switch try c.decode(String.self, forKey: .mode) {
			case "deny-list":
				self = .denyList(denied: try c.decodeIfPresent([HttpPathRule].self, forKey: .denied) ?? [])
			case "allow-list":
				self = .allowList(allowed: try c.decode([HttpPathRule].self, forKey: .allowed))
			default:
				throw DecodingError.dataCorruptedError(forKey: .mode, in: c, debugDescription: "Unknown HttpPathPolicy mode")
			}
		}

		func encode(to encoder: any Encoder) throws {
			var c = encoder.container(keyedBy: CodingKeys.self)
			switch self {
			case .denyList(let denied):
				try c.encode("deny-list", forKey: .mode)
				try c.encode(denied, forKey: .denied)
			case .allowList(let allowed):
				try c.encode("allow-list", forKey: .mode)
				try c.encode(allowed, forKey: .allowed)
			}
		}
	}

	enum PlaceholderCharset: String, Equatable, Sendable, Codable {
		case alphanumeric
		case base64Url = "base64-url"
		case hexLower = "hex-lower"
		case hexUpper = "hex-upper"
		case uuidLower = "uuid-lower"
	}

	enum HttpPlaceholderKind: Equatable, Sendable, Codable {
		case prefixed(prefix: String, charset: PlaceholderCharset, length: UInt16)
		case sameClassRandom(charset: PlaceholderCharset, length: UInt16)
		case jwtStandIn(issuerHint: String?, preservedClaims: [String])

		private enum CodingKeys: String, CodingKey {
			case kind, prefix, charset, length, issuerHint, preservedClaims
		}

		init(from decoder: any Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			switch try c.decode(String.self, forKey: .kind) {
			case "prefixed":
				self = .prefixed(
					prefix: try c.decode(String.self, forKey: .prefix),
					charset: try c.decode(PlaceholderCharset.self, forKey: .charset),
					length: try c.decode(UInt16.self, forKey: .length)
				)
			case "same-class-random":
				self = .sameClassRandom(
					charset: try c.decode(PlaceholderCharset.self, forKey: .charset),
					length: try c.decode(UInt16.self, forKey: .length)
				)
			case "jwt-stand-in":
				self = .jwtStandIn(
					issuerHint: try c.decodeIfPresent(String.self, forKey: .issuerHint),
					preservedClaims: try c.decodeIfPresent([String].self, forKey: .preservedClaims) ?? []
				)
			default:
				throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown HttpPlaceholderKind")
			}
		}

		func encode(to encoder: any Encoder) throws {
			var c = encoder.container(keyedBy: CodingKeys.self)
			switch self {
			case .prefixed(let prefix, let charset, let length):
				try c.encode("prefixed", forKey: .kind)
				try c.encode(prefix, forKey: .prefix)
				try c.encode(charset, forKey: .charset)
				try c.encode(length, forKey: .length)
			case .sameClassRandom(let charset, let length):
				try c.encode("same-class-random", forKey: .kind)
				try c.encode(charset, forKey: .charset)
				try c.encode(length, forKey: .length)
			case .jwtStandIn(let issuerHint, let preservedClaims):
				try c.encode("jwt-stand-in", forKey: .kind)
				try c.encodeIfPresent(issuerHint, forKey: .issuerHint)
				try c.encode(preservedClaims, forKey: .preservedClaims)
			}
		}
	}

	enum HttpUpstreamTrust: Equatable, Sendable, Codable {
		case bundledRoots
		case systemTrustedCerts
		case customCa(caPem: String)

		private enum CodingKeys: String, CodingKey { case kind, caPem }

		init(from decoder: any Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			switch try c.decode(String.self, forKey: .kind) {
			case "bundled-roots":
				self = .bundledRoots
			case "system-trusted-certs":
				self = .systemTrustedCerts
			case "custom-ca":
				self = .customCa(caPem: try c.decode(String.self, forKey: .caPem))
			default:
				throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown HttpUpstreamTrust kind")
			}
		}

		func encode(to encoder: any Encoder) throws {
			var c = encoder.container(keyedBy: CodingKeys.self)
			switch self {
			case .bundledRoots:
				try c.encode("bundled-roots", forKey: .kind)
			case .systemTrustedCerts:
				try c.encode("system-trusted-certs", forKey: .kind)
			case .customCa(let caPem):
				try c.encode("custom-ca", forKey: .kind)
				try c.encode(caPem, forKey: .caPem)
			}
		}
	}

	struct HttpBinding: Equatable, Sendable, Codable {
		var hosts: [String]
		var placements: [HttpPlacement]
		var pathPolicy: HttpPathPolicy
		var presetId: String?
		var placeholder: HttpPlaceholderKind
		var upstreamTrust: HttpUpstreamTrust
		var redactResponseFields: [String]
		var isAdminClass: Bool

		init(
			hosts: [String],
			placements: [HttpPlacement],
			pathPolicy: HttpPathPolicy = .denyList(denied: []),
			presetId: String? = nil,
			placeholder: HttpPlaceholderKind,
			upstreamTrust: HttpUpstreamTrust = .bundledRoots,
			redactResponseFields: [String] = [],
			isAdminClass: Bool = false
		) {
			self.hosts = hosts
			self.placements = placements
			self.pathPolicy = pathPolicy
			self.presetId = presetId
			self.placeholder = placeholder
			self.upstreamTrust = upstreamTrust
			self.redactResponseFields = redactResponseFields
			self.isAdminClass = isAdminClass
		}

		private enum CodingKeys: String, CodingKey {
			case hosts, placements, pathPolicy, presetId, placeholder, upstreamTrust, redactResponseFields, isAdminClass
		}

		init(from decoder: any Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			hosts = try c.decode([String].self, forKey: .hosts)
			placements = try c.decode([HttpPlacement].self, forKey: .placements)
			pathPolicy = try c.decode(HttpPathPolicy.self, forKey: .pathPolicy)
			presetId = try c.decodeIfPresent(String.self, forKey: .presetId)
			placeholder = try c.decode(HttpPlaceholderKind.self, forKey: .placeholder)
			upstreamTrust = try c.decodeIfPresent(HttpUpstreamTrust.self, forKey: .upstreamTrust) ?? .bundledRoots
			redactResponseFields = try c.decodeIfPresent([String].self, forKey: .redactResponseFields) ?? []
			isAdminClass = try c.decodeIfPresent(Bool.self, forKey: .isAdminClass) ?? false
		}
	}

	enum BindingState: Equatable, Sendable, Codable {
		case active
		case disabled
		case held(reason: String)

		private enum CodingKeys: String, CodingKey { case status, reason }

		init(from decoder: any Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			switch try c.decode(String.self, forKey: .status) {
			case "active": self = .active
			case "disabled": self = .disabled
			case "held": self = .held(reason: try c.decode(String.self, forKey: .reason))
			default:
				throw DecodingError.dataCorruptedError(forKey: .status, in: c, debugDescription: "Unknown BindingState status")
			}
		}

		func encode(to encoder: any Encoder) throws {
			var c = encoder.container(keyedBy: CodingKeys.self)
			switch self {
			case .active:
				try c.encode("active", forKey: .status)
			case .disabled:
				try c.encode("disabled", forKey: .status)
			case .held(let reason):
				try c.encode("held", forKey: .status)
				try c.encode(reason, forKey: .reason)
			}
		}
	}

	struct BindingPolicy: Equatable, Sendable, Codable {
		var maxLifetimeSecs: UInt64
		var maxConnections: UInt32
		var allowTunnel: Bool
		var revokeOnScreenLock: Bool
		var scripts: [String]?
		var tools: Bool
		var exec: Bool

		init(
			maxLifetimeSecs: UInt64 = 12 * 60 * 60,
			maxConnections: UInt32 = 32,
			allowTunnel: Bool = false,
			revokeOnScreenLock: Bool = false,
			scripts: [String]? = nil,
			tools: Bool = false,
			exec: Bool = false
		) {
			self.maxLifetimeSecs = maxLifetimeSecs
			self.maxConnections = maxConnections
			self.allowTunnel = allowTunnel
			self.revokeOnScreenLock = revokeOnScreenLock
			self.scripts = scripts
			self.tools = tools
			self.exec = exec
		}

		private enum CodingKeys: String, CodingKey {
			case maxLifetimeSecs, maxConnections, allowTunnel, revokeOnScreenLock, scripts, tools, exec
		}

		init(from decoder: any Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			maxLifetimeSecs = try c.decode(UInt64.self, forKey: .maxLifetimeSecs)
			maxConnections = try c.decode(UInt32.self, forKey: .maxConnections)
			allowTunnel = try c.decodeIfPresent(Bool.self, forKey: .allowTunnel) ?? false
			revokeOnScreenLock = try c.decodeIfPresent(Bool.self, forKey: .revokeOnScreenLock) ?? false
			scripts = try c.decodeIfPresent([String].self, forKey: .scripts)
			tools = try c.decodeIfPresent(Bool.self, forKey: .tools) ?? false
			exec = try c.decodeIfPresent(Bool.self, forKey: .exec) ?? false
		}
	}

	enum BindingKind: Equatable, Sendable, Codable {
		case postgresql(PostgresqlBinding)
		case http(HttpBinding)

		private enum CodingKeys: String, CodingKey { case kind }

		init(from decoder: any Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			switch try c.decode(String.self, forKey: .kind) {
			case "postgresql":
				self = .postgresql(try PostgresqlBinding(from: decoder))
			case "http":
				self = .http(try HttpBinding(from: decoder))
			default:
				throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown BindingKind")
			}
		}

		func encode(to encoder: any Encoder) throws {
			var c = encoder.container(keyedBy: CodingKeys.self)
			switch self {
			case .postgresql(let pg):
				try c.encode("postgresql", forKey: .kind)
				try pg.encode(to: encoder)
			case .http(let http):
				try c.encode("http", forKey: .kind)
				try http.encode(to: encoder)
			}
		}
	}

	struct BindingRecord: Equatable, Sendable, Codable {
		var id: String
		var generation: UInt64
		var environment: String
		var key: String
		var label: String
		var hiddenForm: String
		var placeholderShape: String
		var credentialGroup: String?
		var state: BindingState
		var policy: BindingPolicy
		var spec: BindingKind

		var isExposedInMirror: Bool {
			state != .disabled
		}
	}

	var schemaVersion: UInt8
	var vaultId: String
	var generation: UInt64
	var projectLabel: String
	var bindings: [BindingRecord]

	init(
		schemaVersion: UInt8 = ProjectBindingsRecord.schemaVersion,
		vaultId: String,
		generation: UInt64 = 1,
		projectLabel: String,
		bindings: [BindingRecord] = []
	) {
		self.schemaVersion = schemaVersion
		self.vaultId = vaultId
		self.generation = generation
		self.projectLabel = projectLabel
		self.bindings = bindings
	}

	private enum CodingKeys: String, CodingKey {
		case schemaVersion, vaultId, generation, projectLabel, bindings
	}

	init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		schemaVersion = try container.decode(UInt8.self, forKey: .schemaVersion)
		vaultId = try container.decode(String.self, forKey: .vaultId)
		generation = try container.decode(UInt64.self, forKey: .generation)
		projectLabel = try container.decode(String.self, forKey: .projectLabel)
		bindings = try container.decodeIfPresent([BindingRecord].self, forKey: .bindings) ?? []
	}

	var hasExposedBindings: Bool {
		bindings.contains(where: \.isExposedInMirror)
	}

	/// Keys claimed by exposed (non-disabled) bindings, per environment.
	var exposedKeysByEnvironment: [String: [String]] {
		var byEnv: [String: Set<String>] = [:]
		for binding in bindings where binding.isExposedInMirror {
			byEnv[binding.environment, default: []].insert(binding.key)
			if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
				for companion in discrete.allKeys {
					byEnv[binding.environment, default: []].insert(companion)
				}
			}
		}
		return byEnv.mapValues { $0.sorted() }
	}

	func encoded() throws(BrokeredEngine.Failure) -> Data {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
		do { return try encoder.encode(self) } catch {
			throw .init(code: "brokered.invalid_bindings", message: "The broker bindings couldn’t be encoded.")
		}
	}

	static func decode(_ data: Data) throws(BrokeredEngine.Failure) -> ProjectBindingsRecord {
		do { return try JSONDecoder().decode(ProjectBindingsRecord.self, from: data) } catch {
			throw .init(code: "brokered.invalid_bindings", message: "The broker bindings record is malformed.")
		}
	}
}

/// Level-3 brokered credential engine helpers backed by `LPMEnv`'s C ABI.
/// Nothing here reads or writes a Keychain store.
enum BrokeredEngine {
	struct Failure: Error, Equatable, Sendable {
		let code: String
		let message: String
	}

	enum BrokerAccountRole: String, Codable, Equatable, Sendable {
		case bindings
		case credentials
		case protection
		case sessionLog
	}

	struct BrokerAccountSpec: Encodable, Equatable, Sendable {
		let role: BrokerAccountRole
		let vaultId: String?
	}

	struct ParsedBrokerAccount: Decodable, Equatable, Sendable {
		let role: BrokerAccountRole
		let vaultId: String?
	}

	struct InvariantsInput: Encodable, Sendable {
		let valuesItemExists: Bool
		let rawKeys: [String: [String]]
		let overrideKeys: [String: [String]]
		let protection: Data?
		let hasCloudSync: Bool
	}

	struct ValidatedBindings: Equatable, Sendable {
		let hasExposedBindings: Bool
		let invariantsChecked: Bool
		/// Canonical JSON bytes for the shared-group `brokered` companion mirror.
		let mirrorBytes: Data
	}

	struct PlannedTransaction: Equatable, Sendable {
		struct Write: Equatable, Sendable {
			let account: String
			let bytes: Data
		}

		let writes: [Write]
		let deletes: [String]
	}

	struct CredentialEntry: Sendable {
		let bindingId: String
		let secret: SecretBytes
	}

	private static let maximumOutputBytes = 8 * 1024 * 1024
	private static let inputLimit = 2 * 1024 * 1024
	private static let maximumFrameBlobs = 1 + 1_024
	private static let magic: [UInt8] = Array("LPMF".utf8)
	private static let frameVersion: UInt8 = 1
	private static let unreadable = Failure(code: "env.engine_internal", message: "The LPM engine returned an unreadable answer.")

	static func accounts(
		spell: [BrokerAccountSpec] = [],
		parse: [String] = []
	) throws(Failure) -> (spelled: [String], parsed: [ParsedBrokerAccount?]) {
		struct Request: Encodable {
			let spell: [BrokerAccountSpec]
			let parse: [String]
		}
		struct Response: Decodable {
			let spelled: [String]
			let parsed: [ParsedBrokerAccount?]
		}
		let response: Response = try callJSON(lpm_env_brokered_accounts, Request(spell: spell, parse: parse))
		guard response.spelled.count == spell.count, response.parsed.count == parse.count else { throw unreadable }
		return (response.spelled, response.parsed)
	}

	static func bindingsAccount(vaultId: String) throws(Failure) -> String {
		try accounts(spell: [.init(role: .bindings, vaultId: vaultId)]).spelled[0]
	}

	static func credentialsAccount(vaultId: String) throws(Failure) -> String {
		try accounts(spell: [.init(role: .credentials, vaultId: vaultId)]).spelled[0]
	}

	static func protectionAccount(vaultId: String) throws(Failure) -> String {
		try accounts(spell: [.init(role: .protection, vaultId: vaultId)]).spelled[0]
	}

	static func sessionLogAccount() throws(Failure) -> String {
		try accounts(spell: [.init(role: .sessionLog, vaultId: nil)]).spelled[0]
	}

	static func validateBindings(
		vaultId: String,
		bindings: Data,
		existingMirror: Data? = nil,
		invariants: InvariantsInput? = nil
	) throws(Failure) -> ValidatedBindings {
		struct Request: Encodable {
			let vaultId: String
			let bindings: Data
			let existingMirror: Data?
			let checkInvariants: InvariantsInput?
		}
		struct Response: Decodable {
			let hasExposedBindings: Bool
			let invariantsChecked: Bool
			let mirror: Data
		}
		let response: Response = try callJSON(
			lpm_env_brokered_validate_bindings,
			Request(vaultId: vaultId, bindings: bindings, existingMirror: existingMirror, checkInvariants: invariants)
		)
		return ValidatedBindings(
			hasExposedBindings: response.hasExposedBindings,
			invariantsChecked: response.invariantsChecked,
			mirrorBytes: response.mirror
		)
	}

	/// Validates a canonical `ProjectCredentialsRecord` (`SecretBytes`) against
	/// `bindings` over `LPMF` so secret bytes never enter JSON.
	@discardableResult
	static func validateCredentials(
		vaultId: String,
		bindings: Data,
		credentials: SecretBytes
	) throws(Failure) -> Int {
		struct Request: Encodable {
			let vaultId: String
			let bindings: Int
			let credentials: Int
		}
		struct Response: Decodable {
			let credentialCount: Int
		}
		let bindingsBlob = bindings.withUnsafeBytes { SecretBytes(copying: $0) }
		let (response, _): (Response, [SecretBytes]) = try callFrame(
			lpm_env_brokered_validate_credentials,
			Request(vaultId: vaultId, bindings: 1, credentials: 2),
			blobs: [bindingsBlob, credentials]
		)
		return response.credentialCount
	}

	/// Validates and canonically encodes a `ProjectCredentialsRecord` from raw
	/// secret blobs over `LPMF`. Returns the canonical unescaped JSON bytes in
	/// zeroed `SecretBytes`.
	static func encodeCredentials(
		vaultId: String,
		generation: UInt64,
		bindings: Data,
		entries: [CredentialEntry]
	) throws(Failure) -> SecretBytes {
		struct EntrySpec: Encodable {
			let bindingId: String
			let secret: Int
		}
		struct Request: Encodable {
			let vaultId: String
			let generation: UInt64
			let bindings: Int
			let entries: [EntrySpec]
		}
		struct Response: Decodable {
			let credentials: Int
			let credentialCount: Int
		}
		var blobs: [SecretBytes] = [bindings.withUnsafeBytes { SecretBytes(copying: $0) }]
		var specs: [EntrySpec] = []
		specs.reserveCapacity(entries.count)
		for entry in entries {
			blobs.append(entry.secret)
			specs.append(EntrySpec(bindingId: entry.bindingId, secret: blobs.count))
		}
		let (response, answerBlobs): (Response, [SecretBytes]) = try callFrame(
			lpm_env_brokered_encode_credentials,
			Request(vaultId: vaultId, generation: generation, bindings: 1, entries: specs),
			blobs: blobs
		)
		guard response.credentials >= 1, response.credentials <= answerBlobs.count else { throw unreadable }
		return answerBlobs[response.credentials - 1]
	}

	static func planEnable(
		vaultId: String,
		marker: Data,
		mirror: Data
	) throws(Failure) -> [PlannedTransaction] {
		struct Request: Encodable {
			let action = "enable"
			let vaultId: String
			let marker: Data
			let mirror: Data
		}
		return try decodePlan(callJSON(lpm_env_brokered_plan, Request(vaultId: vaultId, marker: marker, mirror: mirror)))
	}

	static func planDisable(
		vaultId: String,
		marker: Data,
		inventory: [String]
	) throws(Failure) -> [PlannedTransaction] {
		struct Request: Encodable {
			let action = "disable"
			let vaultId: String
			let marker: Data
			let inventory: [String]
		}
		return try decodePlan(callJSON(lpm_env_brokered_plan, Request(vaultId: vaultId, marker: marker, inventory: inventory)))
	}

	/// Extracts `{bindingId: canonicalBase64SecretBytes}` directly from a
	/// validated canonical `ProjectCredentialsRecord` byte buffer without
	/// constructing a `String` for any secret value.
	static func extractBase64Credentials(from canonicalRecord: SecretBytes) throws(Failure) -> [(bindingId: String, base64: SecretBytes)] {
		let parsed: Result<[(bindingId: String, base64: SecretBytes)], Failure> = canonicalRecord.withUnsafeBytes { raw in
			Result { () throws(Failure) -> [(bindingId: String, base64: SecretBytes)] in
				guard let base = raw.baseAddress else {
					throw .init(code: "brokered.invalid_credentials", message: "The broker credentials record is empty.")
				}
				let bytes = UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: raw.count)
				guard !bytes.contains(UInt8(ascii: "\\")) else {
					throw .init(code: "brokered.invalid_credentials", message: "The broker credentials record must be canonical unescaped JSON.")
				}
				let keyMarker = Array(#""credentials""#.utf8)
				func isSpace(_ byte: UInt8) -> Bool {
					switch byte {
					case 0x20, 0x09, 0x0A, 0x0D: true
					default: false
					}
				}
				var searchFrom = 0
				var mapOpenIndex: Int?
				while searchFrom + keyMarker.count <= bytes.count {
					guard let rel = findSubsequence(keyMarker, in: UnsafeBufferPointer(rebasing: bytes[searchFrom...])) else {
						break
					}
					let matchStart = searchFrom + rel
					var prev = matchStart - 1
					while prev >= 0, isSpace(bytes[prev]) { prev -= 1 }
					let precededByKeyDelimiter = prev < 0 || bytes[prev] == UInt8(ascii: "{") || bytes[prev] == UInt8(ascii: ",")
					var probe = matchStart + keyMarker.count
					while probe < bytes.count, isSpace(bytes[probe]) { probe += 1 }
					if precededByKeyDelimiter, probe < bytes.count, bytes[probe] == UInt8(ascii: ":") {
						probe += 1
						while probe < bytes.count, isSpace(bytes[probe]) { probe += 1 }
						if probe < bytes.count, bytes[probe] == UInt8(ascii: "{") {
							mapOpenIndex = probe + 1
							break
						}
					}
					searchFrom = matchStart + keyMarker.count
				}
				guard var index = mapOpenIndex else {
					throw .init(code: "brokered.invalid_credentials", message: "The broker credentials record is missing its credentials map.")
				}
				func skipSpaces() {
					while index < bytes.count, isSpace(bytes[index]) { index += 1 }
				}
				func readQuotedRange() throws(Failure) -> Range<Int> {
					skipSpaces()
					guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else {
						throw .init(code: "brokered.invalid_credentials", message: "Malformed credentials map entry.")
					}
					index += 1
					let start = index
					while index < bytes.count, bytes[index] != UInt8(ascii: "\"") { index += 1 }
					guard index < bytes.count else {
						throw .init(code: "brokered.invalid_credentials", message: "Unterminated credentials map string.")
					}
					let end = index
					index += 1
					return start..<end
				}
				var entries: [(bindingId: String, base64: SecretBytes)] = []
				var seen = Set<String>()
				skipSpaces()
				if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
					return entries
				}
				while index < bytes.count {
					let idRange = try readQuotedRange()
					let bindingId = String(decoding: bytes[idRange], as: UTF8.self)
					guard !bindingId.isEmpty, seen.insert(bindingId).inserted else {
						throw .init(code: "brokered.invalid_credentials", message: "Invalid or duplicate binding ID in credentials record.")
					}
					skipSpaces()
					guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else {
						throw .init(code: "brokered.invalid_credentials", message: "Malformed credentials map separator.")
					}
					index += 1
					let valueRange = try readQuotedRange()
					let slice = UnsafeRawBufferPointer(rebasing: raw[valueRange])
					entries.append((bindingId: bindingId, base64: SecretBytes(copying: slice)))
					skipSpaces()
					if index < bytes.count, bytes[index] == UInt8(ascii: ",") {
						index += 1
						continue
					}
					if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
						return entries
					}
					throw .init(code: "brokered.invalid_credentials", message: "Malformed credentials map terminator.")
				}
				throw .init(code: "brokered.invalid_credentials", message: "Unterminated credentials map.")
			}
		}
		return try parsed.get()
	}

	/// Decodes canonical standard padded base64 bytes stored in `SecretBytes`
	/// into raw secret bytes in `SecretBytes`, wiping all temporaries.
	static func decodeBase64Secret(_ base64: SecretBytes) throws(Failure) -> SecretBytes {
		guard var data: Data = base64.withUnsafeBytes({ raw in
			guard let base = raw.baseAddress, !raw.isEmpty else { return nil }
			let view = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: raw.count, deallocator: .none)
			return Data(base64Encoded: view)
		}), !data.isEmpty else {
			throw .init(code: "brokered.invalid_credentials", message: "Broker credential is not valid base64.")
		}
		defer { data.resetBytes(in: 0..<data.count) }
		return data.withUnsafeBytes { SecretBytes(copying: $0) }
	}

	private static func findSubsequence(_ needle: [UInt8], in haystack: UnsafeBufferPointer<UInt8>) -> Int? {
		guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
		let limit = haystack.count - needle.count
		for i in 0...limit {
			var matched = true
			for j in 0..<needle.count where haystack[i + j] != needle[j] {
				matched = false
				break
			}
			if matched { return i }
		}
		return nil
	}

	private struct PlanResponse: Decodable {
		struct WriteOp: Decodable {
			let account: String
			let bytes: Data
		}
		struct TransactionOutput: Decodable {
			let writes: [WriteOp]
			let deletes: [String]
		}
		let transactions: [TransactionOutput]
	}

	private static func decodePlan(_ response: PlanResponse) -> [PlannedTransaction] {
		response.transactions.map { tx in
			PlannedTransaction(
				writes: tx.writes.map { .init(account: $0.account, bytes: $0.bytes) },
				deletes: tx.deletes
			)
		}
	}

	private struct EngineRefusal: Decodable {
		let code: String
		let message: String?
	}

	private static func callJSON<Request: Encodable, Response: Decodable>(
		_ function: (UnsafePointer<UInt8>?, Int) -> LPMEnvResult,
		_ request: Request
	) throws(Failure) -> Response {
		guard EnvEngineABI.matches else {
			throw Failure(code: "env.abi_mismatch", message: "The bundled LPM engine is not the version this app expects.")
		}
		let input: Data
		do { input = try JSONEncoder().encode(request) } catch {
			throw Failure(code: "brokered.invalid_input", message: "The request couldn’t be encoded.")
		}
		let result = input.withUnsafeBytes { bytes in
			function(bytes.bindMemory(to: UInt8.self).baseAddress, input.count)
		}
		defer { lpm_env_release(result) }
		guard let data = result.data, result.length > 0, result.length <= maximumOutputBytes else { throw unreadable }
		let output = Data(bytes: data, count: result.length)
		if result.status == 0 {
			do { return try JSONDecoder().decode(Response.self, from: output) } catch { throw unreadable }
		}
		guard let refusal = try? JSONDecoder().decode(EngineRefusal.self, from: output) else { throw unreadable }
		throw Failure(code: refusal.code, message: refusal.message ?? "The LPM engine refused (\(refusal.code)).")
	}

	private static func callFrame<Request: Encodable, Response: Decodable>(
		_ function: (UnsafePointer<UInt8>?, Int) -> LPMEnvResult,
		_ request: Request,
		blobs: [SecretBytes]
	) throws(Failure) -> (Response, [SecretBytes]) {
		guard EnvEngineABI.matches else {
			throw Failure(code: "env.abi_mismatch", message: "The bundled LPM engine is not the version this app expects.")
		}
		let json: Data
		do { json = try JSONEncoder().encode(request) } catch {
			throw Failure(code: "brokered.invalid_input", message: "The request couldn’t be encoded.")
		}
		let frame = try encodeFrame(json: json, blobs: blobs)
		var result = frame.withUnsafeBytes { bytes in
			function(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
		}
		defer { lpm_env_release(result) }
		guard let data = result.data, result.length > 0, result.length <= maximumOutputBytes else { throw unreadable }
		let output = UnsafeRawBufferPointer(start: data, count: result.length)
		if result.status != 0 {
			guard let refusal = try? JSONDecoder().decode(EngineRefusal.self, from: Data(output)) else { throw unreadable }
			throw Failure(code: refusal.code, message: refusal.message ?? "The LPM engine refused (\(refusal.code)).")
		}
		let (answerJSON, answerBlobs) = try decodeFrame(output)
		lpm_env_clear_output(&result)
		do {
			return (try JSONDecoder().decode(Response.self, from: answerJSON), answerBlobs)
		} catch {
			throw unreadable
		}
	}

	private static func encodeFrame(json: Data, blobs: [SecretBytes]) throws(Failure) -> SecretBytes {
		guard blobs.count <= maximumFrameBlobs else {
			throw Failure(code: "brokered.invalid_input", message: "Too many blobs for a broker engine frame.")
		}
		let total = blobs.reduce(magic.count + 1 + 4 + 4 + json.count) { $0 + 4 + $1.count }
		guard total <= inputLimit else {
			throw Failure(code: "brokered.invalid_input", message: "The broker engine request exceeds the input limit.")
		}
		return SecretBytes(count: total) { storage in
			var offset = 0
			func put(_ bytes: UnsafeRawBufferPointer) {
				guard let source = bytes.baseAddress, !bytes.isEmpty else { return }
				storage.baseAddress!.advanced(by: offset).copyMemory(from: source, byteCount: bytes.count)
				offset += bytes.count
			}
			func putLength(_ length: Int) {
				withUnsafeBytes(of: UInt32(length).bigEndian) { put($0) }
			}
			magic.withUnsafeBytes { put($0) }
			withUnsafeBytes(of: frameVersion) { put($0) }
			putLength(1 + blobs.count)
			putLength(json.count)
			json.withUnsafeBytes { put($0) }
			for blob in blobs {
				putLength(blob.count)
				blob.withUnsafeBytes { put($0) }
			}
		}
	}

	private static func decodeFrame(_ bytes: UnsafeRawBufferPointer) throws(Failure) -> (Data, [SecretBytes]) {
		var offset = 0
		func take(_ count: Int) throws(Failure) -> UnsafeRawBufferPointer {
			guard count <= bytes.count - offset else { throw unreadable }
			defer { offset += count }
			return UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + count])
		}
		func length() throws(Failure) -> Int {
			let field = try take(4)
			return Int(field.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
		}
		guard try Array(take(magic.count)) == magic, try take(1)[0] == frameVersion else { throw unreadable }
		let count = try length()
		guard count >= 1, count <= (bytes.count - offset) / 4 else { throw unreadable }
		let json = Data(try take(try length()))
		var blobs: [SecretBytes] = []
		blobs.reserveCapacity(count - 1)
		for _ in 1..<count {
			blobs.append(SecretBytes(copying: try take(try length())))
		}
		guard offset == bytes.count else { throw unreadable }
		return (json, blobs)
	}
}

/// Crash-safe shared-group transaction planner for enabling, updating, or
/// disabling secret hiding (`protected` v1 + `protection` companion record),
/// enforcing the frozen v0.82/v0.84 feature marker shape and write order.
enum ProtectionMarkerPlanner {
	static let featureName = "protected"
	static let brokeredFeatureName = "brokered"
	static let featureVersion = 1
	static let protectionKind = "protection"
	static let brokeredKind = "brokered"

	struct PlannedStep: Equatable, Sendable {
		let writes: [(account: String, data: Data)]
		let deletes: [String]

		static func == (lhs: Self, rhs: Self) -> Bool {
			lhs.deletes == rhs.deletes
				&& lhs.writes.count == rhs.writes.count
				&& zip(lhs.writes, rhs.writes).allSatisfy { $0.account == $1.account && $0.data == $1.data }
		}
	}

	/// Builds the frozen v1 feature marker JSON with `protected` set to
	/// `state` ("active" or "removing"), preserving any other existing features.
	static func markerBytes(
		vaultId: String,
		existingMarker: Data?,
		protectedState: String
	) throws(BrokeredEngine.Failure) -> Data {
		guard EnvValidation.isSafeVaultId(vaultId) else {
			throw .init(code: "protection.invalid_vault_id", message: "The env project ID is invalid.")
		}
		guard protectedState == "active" || protectedState == "removing" else {
			throw .init(code: "protection.invalid_marker", message: "Invalid protected feature state.")
		}

		var features: [String: LPMConfigJSON] = [:]
		if let existingMarker {
			let parsed: LPMConfigJSON
			do { parsed = try LPMConfigJSON(parsing: existingMarker, rejectDuplicateKeys: true) } catch {
				throw .init(code: "protection.invalid_marker", message: "The existing feature marker is malformed.")
			}
			guard case .number("1")? = parsed["schemaVersion"],
				case .string(let existingVaultId)? = parsed["vaultId"], existingVaultId == vaultId,
				case .string("active")? = parsed["state"],
				parsed["restore"] == nil || parsed["restore"] == .null,
				case .object(let existingFeatures)? = parsed["features"]
			else {
				throw .init(code: "protection.needs_resume", message: "Finish the env project’s interrupted change first.")
			}
			for entry in existingFeatures {
				features[entry.key] = entry.value
			}
			if let existingProtected = features[featureName],
				case .number(let vRaw)? = existingProtected["version"],
				let v = Int(vRaw), v > featureVersion
			{
				throw .init(
					code: "protection.unsupported_version",
					message: "Refusing to downgrade newer protected feature v\(v)."
				)
			}
		}

		features[featureName] = .object([
			.init(key: "version", value: .number(String(featureVersion))),
			.init(key: "ifUnsupported", value: .string("refuse")),
			.init(key: "kinds", value: .array([.string(protectionKind), .string(brokeredKind)])),
			.init(key: "state", value: .string(protectedState)),
		])

		let featureMembers = features.keys.sorted().compactMap { key -> LPMConfigJSON.Member? in
			features[key].map { .init(key: key, value: $0) }
		}
		let marker = LPMConfigJSON.object([
			.init(key: "schemaVersion", value: .number("1")),
			.init(key: "vaultId", value: .string(vaultId)),
			.init(key: "state", value: .string("active")),
			.init(key: "features", value: .object(featureMembers)),
		])
		do { return try marker.compactData(maximumBytes: ProtectionRecord.maxRecordBytes) } catch {
			throw .init(code: "protection.invalid_marker", message: "The feature marker exceeds the size limit.")
		}
	}

	/// Plans turning hiding on or updating `protection`:
	/// - Writes active `protected` marker first (listing `["protection", "brokered"]`) when not already active.
	/// - Writes `protection` companion record second.
	static func planEnable(
		vaultId: String,
		currentMarker: Data?,
		currentRecord: ProtectionRecord?,
		record: ProtectionRecord
	) throws(BrokeredEngine.Failure) -> [PlannedStep] {
		try record.validate(expectedVaultId: vaultId)
		if let currentRecord, record.generation <= currentRecord.generation {
			throw .init(
				code: "protection.generation_not_monotonic",
				message: "Protection record generation \(record.generation) must exceed current generation \(currentRecord.generation)."
			)
		}
		let recordBytes = try record.encoded()
		let markerAccount: String
		let protectionAccount: String
		do {
			markerAccount = try CompanionEngine.markerAccount(vaultId: vaultId)
			protectionAccount = try CompanionEngine.recordAccount(kind: protectionKind, vaultId: vaultId)
		} catch {
			throw .init(code: error.code, message: error.message)
		}

		let desiredMarker = try markerBytes(vaultId: vaultId, existingMarker: currentMarker, protectedState: "active")
		let needsMarkerWrite = currentMarker != desiredMarker
		var steps: [PlannedStep] = []
		if needsMarkerWrite {
			steps.append(PlannedStep(writes: [(markerAccount, desiredMarker)], deletes: []))
		}
		steps.append(PlannedStep(writes: [(protectionAccount, recordBytes)], deletes: []))
		return steps
	}

	/// Plans turning hiding off:
	/// - Refuses while `brokered` feature is present in the marker.
	/// - Tx 1 writes `protected` with `state: "removing"`.
	/// - Remaining transactions come from `CompanionEngine.plan(.resume, ...)` (deletes `protection`, removes `protected` / marker).
	static func planDisable(
		vaultId: String,
		currentMarker: Data,
		inventory: [String]
	) throws(BrokeredEngine.Failure) -> (removingMarker: Data, resumePlan: CompanionEngine.Plan) {
		let parsed: LPMConfigJSON
		do { parsed = try LPMConfigJSON(parsing: currentMarker, rejectDuplicateKeys: true) } catch {
			throw .init(code: "protection.invalid_marker", message: "The feature marker is malformed.")
		}
		guard case .object(let features)? = parsed["features"] else {
			throw .init(code: "protection.invalid_marker", message: "The feature marker is missing features.")
		}
		if features.contains(where: { $0.key == brokeredFeatureName }) {
			throw .init(
				code: "protection.brokered_still_active",
				message: "Disable brokered credentials before turning secret protection off."
			)
		}
		guard features.contains(where: { $0.key == featureName }) else {
			throw .init(code: "protection.not_protected", message: "Secret protection isn’t enabled on this project.")
		}
		let removingMarker = try markerBytes(vaultId: vaultId, existingMarker: currentMarker, protectedState: "removing")
		let resumePlan: CompanionEngine.Plan
		do {
			resumePlan = try CompanionEngine.plan(.resume, vaultId: vaultId, marker: removingMarker, inventory: inventory)
		} catch {
			throw .init(code: error.code, message: error.message)
		}
		return (removingMarker, resumePlan)
	}
}
