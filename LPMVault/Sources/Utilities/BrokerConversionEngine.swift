import CryptoKit
import Foundation

/// How a key is protected in a project that hides secrets from AI agents.
enum VaultKeyProtectionBadgeKind: String, Equatable, Sendable {
	case hidden
	case throughLPM
	case publicValue

	var symbol: String {
		switch self {
		case .hidden: "eye.slash"
		case .throughLPM: "shield.lefthalf.filled"
		case .publicValue: "globe"
		}
	}

	var label: String {
		switch self {
		case .hidden: "Hidden"
		case .throughLPM: "Through LPM"
		case .publicValue: "Public"
		}
	}

	var helpText: String {
		switch self {
		case .hidden:
			"Your app gets it; agents don’t see it."
		case .throughLPM:
			"Your app gets a stand-in; LPM adds the real one as it leaves your Mac."
		case .publicValue:
			"Visible to agents and CLI commands."
		}
	}
}

/// Suggested visibility when turning hiding on or reviewing newly added keys.
struct VaultKeyReviewSuggestion: Identifiable, Equatable, Sendable {
	let key: String
	let environment: String
	let reason: String
	let suggestedPublic: Bool
	let fromSchemaHint: Bool

	var id: String { "\(environment)::\(key)" }
}

/// Classifies keys by framework client prefixes, setting-shaped values,
/// and `lpm.json` suggestions (which can only suggest public; never auto-unhide).
enum VaultSecretClassifier {
	static let exactPublicPrefixes = [
		"NEXT_PUBLIC_", "VITE_", "PUBLIC_", "EXPO_PUBLIC_", "GATSBY_", "NUXT_PUBLIC_",
	]
	static let caseInsensitivePublicPrefixes = ["REACT_APP_"]

	static let settingWords: Set<String> = [
		"true", "false", "null", "development", "production", "staging", "test", "preview",
		"info", "debug", "warn", "error", "localhost", "127.0.0.1", "0.0.0.0", "::1",
	]

	static func hasPublicPrefix(_ key: String) -> Bool {
		for prefix in exactPublicPrefixes where key.hasPrefix(prefix) {
			return true
		}
		for prefix in caseInsensitivePublicPrefixes {
			if key.utf8.count >= prefix.utf8.count,
				key.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame
			{
				return true
			}
		}
		return false
	}

	static func isSettingShaped(_ value: String) -> Bool {
		let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
		let count = trimmed.utf8.count
		guard count > 0, count <= 11 else { return false }
		if settingWords.contains(trimmed.lowercased()) { return true }
		if count <= 6, trimmed.allSatisfy(\.isASCII), Int(trimmed) != nil {
			return true
		}
		return false
	}

	static func badgeKind(
		key: String,
		environment: String,
		protection: ProtectionRecord?,
		brokered: BrokeredMirror?
	) -> VaultKeyProtectionBadgeKind {
		if brokered?.environments[environment]?[key] != nil {
			return .throughLPM
		}
		if hasPublicPrefix(key) {
			return .publicValue
		}
		if let pub = protection?.`public`[environment], pub.contains(key) {
			return .publicValue
		}
		return .hidden
	}

	static func reviewSuggestions(
		environment: String,
		values: [String: String],
		existingPublic: Set<String>,
		brokeredKeys: Set<String>,
		schemaPublicHints: Set<String> = []
	) -> [VaultKeyReviewSuggestion] {
		var result: [VaultKeyReviewSuggestion] = []
		for key in values.keys.sorted() {
			guard !brokeredKeys.contains(key), !hasPublicPrefix(key), !existingPublic.contains(key) else {
				continue
			}
			let value = values[key] ?? ""
			if schemaPublicHints.contains(key) {
				result.append(
					.init(
						key: key,
						environment: environment,
						reason: "Marked public in lpm.json (review carefully)",
						suggestedPublic: false,
						fromSchemaHint: true
					)
				)
			} else if isSettingShaped(value) {
				result.append(
					.init(
						key: key,
						environment: environment,
						reason: "Setting-shaped value (\(value))",
						suggestedPublic: true,
						fromSchemaHint: false
					)
				)
			}
		}
		return result
	}
}

// MARK: - Metadata Display Sanitizer

enum BrokerDisplaySanitizer {
	/// Exact parity with Rust `is_disallowed_metadata_char` (`stored_env.rs`).
	static func isDisallowedMetadataScalar(_ scalar: Unicode.Scalar) -> Bool {
		let v = scalar.value
		if v <= 0x1F || (v >= 0x7F && v <= 0x9F) {
			return true
		}
		if v != 0x20 && CharacterSet.whitespacesAndNewlines.contains(scalar) {
			return true
		}
		return v == 0x00AD
			|| v == 0x034F
			|| (v >= 0x0600 && v <= 0x0605)
			|| v == 0x061C
			|| v == 0x06DD
			|| v == 0x070F
			|| v == 0x0890
			|| v == 0x0891
			|| v == 0x08E2
			|| v == 0x115F
			|| v == 0x1160
			|| v == 0x17B4
			|| v == 0x17B5
			|| (v >= 0x180B && v <= 0x180F)
			|| (v >= 0x200B && v <= 0x200F)
			|| (v >= 0x2028 && v <= 0x202E)
			|| (v >= 0x2060 && v <= 0x206F)
			|| v == 0x2800
			|| v == 0x3164
			|| (v >= 0xFE00 && v <= 0xFE0F)
			|| v == 0xFEFF
			|| v == 0xFFA0
			|| (v >= 0xFFF0 && v <= 0xFFFB)
			|| v == 0x110BD
			|| v == 0x110CD
			|| (v >= 0x13430 && v <= 0x1343F)
			|| (v >= 0x1BCA0 && v <= 0x1BCA3)
			|| (v >= 0x1D173 && v <= 0x1D17A)
			|| (v >= 0xE0000 && v <= 0xE0FFF)
	}

	static func sanitize(_ raw: String, replaceWith: Character? = nil) -> String {
		var out = ""
		out.reserveCapacity(raw.count)
		for scalar in raw.unicodeScalars {
			if isDisallowedMetadataScalar(scalar) {
				if let replacement = replaceWith {
					out.append(replacement)
				}
			} else {
				out.unicodeScalars.append(scalar)
			}
		}
		return out
	}

	static func truncateUTF8(_ raw: String, maxBytes: Int) -> String {
		guard raw.utf8.count > maxBytes else { return raw }
		let ellipsis = "…"
		let ellipsisBytes = ellipsis.utf8.count
		guard maxBytes > ellipsisBytes else {
			return String(raw.prefix(max(0, maxBytes)))
		}
		var out = ""
		var usedBytes = 0
		for scalar in raw.unicodeScalars {
			let bytes = scalar.utf8.count
			if usedBytes + bytes + ellipsisBytes > maxBytes { break }
			out.unicodeScalars.append(scalar)
			usedBytes += bytes
		}
		return out + ellipsis
	}
}

// MARK: - Database URL & Credential Group Parser

struct ParsedPostgresCredential: Equatable, Sendable {
	let rawForm: RawForm
	let host: String
	let port: UInt16
	let username: String
	let password: String
	let database: String
	let provider: ProjectBindingsRecord.PgProvider
	let connectionMode: ProjectBindingsRecord.PgConnectionMode
	let trustPreset: ProjectBindingsRecord.PgUpstreamTrust
	let sslmode: String?
	let sslRootCertPath: String?
	let plaintextLoopback: Bool
	let requireChannelBinding: Bool
	let requireAuth: String?
	let routingOptions: String?
	let keptParameters: [String: String]
	let droppedDriverParameters: [String]
	let isSuperuserRole: Bool
	let ambiguousCharacters: [String]
	let neonEndpointId: String?
	var recognitionPortSpec: String = ""
	var recognitionHostAddr: String = ""

	enum RawForm: String, Equatable, Sendable {
		case uri
		case keywordValue
		case jdbc
	}

	private static func sanitizeDisplayComponent(_ raw: String) -> String {
		BrokerDisplaySanitizer.sanitize(raw, replaceWith: "_")
	}

	var hiddenDisplayForm: String {
		let safeUser = Self.sanitizeDisplayComponent(username)
		let safeHost = Self.sanitizeDisplayComponent(host)
		let safeDb = Self.sanitizeDisplayComponent(database)
		let hostPart = safeHost.contains(":") ? "[\(safeHost)]" : safeHost
		var base = "postgresql://\(safeUser):[hidden]@\(hostPart):\(port)/\(safeDb)"
		let approved = ["sslmode", "pgbouncer", "schema", "connection_limit", "application_name", "connect_timeout"]
		var parts: [String] = []
		var hadOther = false
		if let sslmode { parts.append("sslmode=\(Self.sanitizeDisplayComponent(sslmode))") }
		for (k, v) in keptParameters.sorted(by: { $0.key < $1.key }) {
			if k.lowercased() == "sslmode" { continue }
			if approved.contains(k.lowercased()) {
				parts.append("\(k)=\(Self.sanitizeDisplayComponent(v))")
			} else {
				hadOther = true
			}
		}
		if hadOther || !droppedDriverParameters.isEmpty || routingOptions != nil {
			parts.append("…")
		}
		if !parts.isEmpty {
			base += "?" + parts.joined(separator: "&")
		}
		return BrokerDisplaySanitizer.truncateUTF8(base, maxBytes: 256)
	}

	var targetLabel: String {
		"\(host):\(port)"
	}

	var upstreamAuth: ProjectBindingsRecord.PgUpstreamAuth {
		requireChannelBinding ? .scramPlus : .scram
	}

	/// Bounded `[A-Za-z0-9._-]` identifier matching the vendored engine's validator,
	/// grouping Supabase and Neon direct/pooler URLs while using a full SHA-256 digest
	/// for generic targets so long hostnames never truncate port, hostaddr, or username.
	var credentialGroupKey: String {
		if !host.contains(","), recognitionHostAddr.isEmpty, recognitionPortSpec.isEmpty {
			if provider == .supabase, let projectRef = supabaseProjectRef {
				let baseRole = username.split(separator: ".").first.map(String.init) ?? username
				let raw = "supabase.\(projectRef).\(baseRole)"
				if raw.utf8.count <= 120 {
					return Self.sanitizeIdentifier(raw)
				}
				return "supabase.\(Self.shortDigest("\(projectRef)\0\(baseRole)"))"
			}
			if provider == .neon, let rootEndpoint = neonRootEndpointId {
				let raw = "neon.\(rootEndpoint).\(username)"
				if raw.utf8.count <= 120 {
					return Self.sanitizeIdentifier(raw)
				}
				return "neon.\(Self.shortDigest("\(rootEndpoint)\0\(username)"))"
			}
		}
		let effectivePort = recognitionPortSpec.isEmpty ? String(port) : recognitionPortSpec
		let canonical = "\(host.lowercased())\0\(effectivePort)\0\(recognitionHostAddr.lowercased())\0\(username)"
		return "pg.\(Self.shortDigest(canonical))"
	}

	private static func shortDigest(_ input: String) -> String {
		let digest = SHA256.hash(data: Data(input.utf8))
		return digest.prefix(20).map { String(format: "%02x", $0) }.joined()
	}

	var supabaseProjectRef: String? {
		let lower = host.lowercased()
		if lower.hasPrefix("db.") && lower.hasSuffix(".supabase.co") {
			return String(lower.dropFirst(3).dropLast(".supabase.co".count))
		}
		if lower.hasSuffix(".pooler.supabase.com"), let dot = username.firstIndex(of: ".") {
			return String(username[username.index(after: dot)...])
		}
		return nil
	}

	var neonRootEndpointId: String? {
		if let neonEndpointId, !neonEndpointId.isEmpty {
			return neonEndpointId.hasSuffix("-pooler")
				? String(neonEndpointId.dropLast("-pooler".count))
				: neonEndpointId
		}
		let lower = host.lowercased()
		guard lower.hasSuffix(".neon.tech"), let firstLabel = lower.split(separator: ".").first else {
			return nil
		}
		let label = String(firstLabel)
		return label.hasSuffix("-pooler") ? String(label.dropLast("-pooler".count)) : label
	}

	static func sanitizeIdentifier(_ raw: String) -> String {
		var out = ""
		out.reserveCapacity(min(120, raw.count))
		for scalar in raw.unicodeScalars {
			if out.utf8.count >= 120 { break }
			let v = scalar.value
			let isAllowed = (v >= 0x30 && v <= 0x39) // 0-9
				|| (v >= 0x41 && v <= 0x5A) // A-Z
				|| (v >= 0x61 && v <= 0x7A) // a-z
				|| v == 0x2E // .
				|| v == 0x5F // _
				|| v == 0x2D // -
			out.append(isAllowed ? Character(scalar) : "_")
		}
		return out.isEmpty ? "pg_group" : out
	}
}

struct PostgresCredentialAliasMatch: Equatable, Sendable {
	let environment: String
	let key: String
	let parsed: ParsedPostgresCredential?
	/// `true` when this alias should receive its own broker binding in the same
	/// credential group (either a PostgreSQL URL or a discrete variable group).
	let createsBinding: Bool
	/// Non-nil when this match is a discrete PostgreSQL variable group
	/// (`PGPASSWORD` + `PGHOST`/`PGPORT`/`PGUSER`/`PGDATABASE`, etc.).
	var discreteKeys: ProjectBindingsRecord.PgDiscreteKeys? = nil
}

enum PostgresCredentialParser {
	private static let superuserNames: Set<String> = ["postgres", "neondb_owner", "supabase_admin", "rdsadmin", "root"]
	private static let ambiguousSymbols: [Character] = ["@", "#", "/", "%"]
	private static let forbiddenKeptParams: Set<String> = [
		"channel_binding", "channelbinding", "require_auth", "requireauth",
		"requiressl", "options", "database", "service", "passfile",
		"password", "user", "host", "hostaddr", "port", "dbname",
		"replication", "krbsrvname", "gsslib", "gssencmode", "gssdelegation",
	]

	static func isLoopbackHost(_ host: String) -> Bool {
		let lower = host.lowercased()
		if lower == "localhost" || lower == "::1" { return true }
		let parts = lower.split(separator: ".", omittingEmptySubsequences: false)
		guard parts.count == 4, let first = UInt8(parts[0]), first == 127 else {
			return false
		}
		return parts.dropFirst().allSatisfy { UInt8($0) != nil }
	}

	static func isForbiddenKeptParam(_ name: String) -> Bool {
		let lower = name.lowercased()
		return lower.hasPrefix("ssl")
			|| lower.hasPrefix("gss")
			|| lower.hasPrefix("_pq_")
			|| forbiddenKeptParams.contains(lower)
	}

	static func isValidKeptParamName(_ name: String) -> Bool {
		let bytes = Array(name.utf8)
		guard !bytes.isEmpty, bytes.count <= 64 else { return false }
		let first = bytes[0]
		guard (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) || first == 0x5F else {
			return false
		}
		return bytes.dropFirst().allSatisfy { b in
			(b >= 0x30 && b <= 0x39)
				|| (b >= 0x41 && b <= 0x5A)
				|| (b >= 0x61 && b <= 0x7A)
				|| b == 0x5F || b == 0x2D || b == 0x2E
		}
	}

	static func isValidKeptParamValue(_ value: String) -> Bool {
		guard value.utf8.count <= 256 else { return false }
		return !value.utf8.contains { b in
			b < 0x20 || b == 0x7F || b == 0x20 || b == 0x09
				|| b == 0x27 || b == 0x22 || b == 0x5C || b == 0x26 || b == 0x23
		}
	}

	static func parse(_ raw: String, enforceBrokerPolicy: Bool = true) -> ParsedPostgresCredential? {
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return nil }

		if trimmed.hasPrefix("jdbc:postgresql://") || trimmed.hasPrefix("jdbc:postgres://") {
			let stripped = String(trimmed.dropFirst("jdbc:".count))
			return parseURI(stripped, form: .jdbc, enforceBrokerPolicy: enforceBrokerPolicy)
		}
		if trimmed.hasPrefix("postgresql://") || trimmed.hasPrefix("postgres://") {
			return parseURI(trimmed, form: .uri, enforceBrokerPolicy: enforceBrokerPolicy)
		}
		if trimmed.contains("password") && trimmed.contains("=")
			&& (!enforceBrokerPolicy || trimmed.contains("host"))
		{
			return parseKeywordValue(trimmed, enforceBrokerPolicy: enforceBrokerPolicy)
		}
		return nil
	}

	/// Finds all keys in the same environment matching `primary`'s credential group.
	static func findCredentialGroupAliases(
		primaryKey: String,
		primary: ParsedPostgresCredential,
		values: [String: String]
	) -> [String] {
		findCredentialGroupAliasesAcrossEnvironments(
			primaryEnvironment: "default",
			primaryKey: primaryKey,
			primary: primary,
			environments: ["default": values]
		).map(\.key)
	}

	/// Scans every environment in the project for keys sharing the same database
	/// login or decoded password. Never includes `SUPABASE_DB_PASSWORD`, because
	/// `supabase --linked` bypasses the relay and would burn failed logins on a stand-in.
	static func findCredentialGroupAliasesAcrossEnvironments(
		primaryEnvironment: String,
		primaryKey: String,
		primary: ParsedPostgresCredential,
		environments: [String: [String: String]]
	) -> [PostgresCredentialAliasMatch] {
		var matches: [PostgresCredentialAliasMatch] = [
			.init(environment: primaryEnvironment, key: primaryKey, parsed: primary, createsBinding: true)
		]
		var seen = Set<String>(["\(primaryEnvironment)::\(primaryKey)"])

		for envName in environments.keys.sorted() {
			guard let envValues = environments[envName] else { continue }
			for key in envValues.keys.sorted() {
				let id = "\(envName)::\(key)"
				guard !seen.contains(id) else { continue }
				// Never put a stand-in into SUPABASE_DB_PASSWORD (used by `supabase --linked` outside the relay).
				if key.uppercased() == "SUPABASE_DB_PASSWORD" { continue }
				let value = envValues[key] ?? ""
				if let other = parse(value),
					other.password == primary.password,
					other.credentialGroupKey == primary.credentialGroupKey
				{
					seen.insert(id)
					matches.append(.init(environment: envName, key: key, parsed: other, createsBinding: true))
				} else if value == primary.password {
					if let (discreteParsed, discrete) = detectDiscretePostgresGroup(
						passwordKey: key,
						primary: primary,
						environmentValues: envValues
					) {
						seen.insert(id)
						matches.append(.init(
							environment: envName,
							key: key,
							parsed: discreteParsed,
							createsBinding: true,
							discreteKeys: discrete
						))
					} else if isStandaloneBarePostgresPasswordKey(
						key,
						primary: primary,
						environmentValues: envValues
					) {
						seen.insert(id)
						matches.append(.init(
							environment: envName,
							key: key,
							parsed: nil,
							createsBinding: false
						))
					}
				}
			}
		}
		return matches
	}

	private static let barePostgresPasswordKeys: Set<String> = [
		"PGPASSWORD", "PG_PASSWORD", "POSTGRES_PASSWORD", "POSTGRESQL_PASSWORD", "DB_PASSWORD", "DATABASE_PASSWORD",
	]

	/// Matches standalone PostgreSQL password keys (e.g. docker-compose `POSTGRES_PASSWORD`)
	/// ONLY when no `<PREFIX>HOST` companion points at another database, no `<PREFIX>USER` /
	/// `<PREFIX>USERNAME` companion contradicts `primary.username`, and no PostgreSQL URL in
	/// the same environment reuses the password for a different credential group.
	private static func isStandaloneBarePostgresPasswordKey(
		_ key: String,
		primary: ParsedPostgresCredential,
		environmentValues: [String: String]
	) -> Bool {
		let upper = key.uppercased()
		guard barePostgresPasswordKeys.contains(upper) else { return false }
		let prefix: String
		if upper == "PGPASSWORD" {
			prefix = "PG"
		} else {
			prefix = String(upper.dropLast("PASSWORD".count))
		}
		let hostName = "\(prefix)HOST"
		let userName = "\(prefix)USER"
		let usernameName = "\(prefix)USERNAME"
		for (candidateKey, candidateValue) in environmentValues {
			let candidateUpper = candidateKey.uppercased()
			let trimmed = candidateValue.trimmingCharacters(in: .whitespacesAndNewlines)
			if candidateUpper == hostName, !trimmed.isEmpty {
				return false
			}
			if (candidateUpper == userName || candidateUpper == usernameName),
				!trimmed.isEmpty,
				trimmed != primary.username
			{
				return false
			}
			if let otherPG = PostgresCredentialParser.parse(candidateValue, enforceBrokerPolicy: false),
				otherPG.password == primary.password,
				otherPG.credentialGroupKey != primary.credentialGroupKey
			{
				return false
			}
		}
		return true
	}

	/// Matches genuine discrete PostgreSQL credential variable groups in `environmentValues`
	/// (e.g. `PGPASSWORD` + `PGHOST`, or `DB_PASSWORD` + `DB_HOST`) whose resolved
	/// credential group matches `primary`, without touching unrelated `*_PASSWORD` secrets
	/// like `SMTP_PASSWORD` that merely share a password.
	private static func detectDiscretePostgresGroup(
		passwordKey: String,
		primary: ParsedPostgresCredential,
		environmentValues: [String: String]
	) -> (ParsedPostgresCredential, ProjectBindingsRecord.PgDiscreteKeys)? {
		let upper = passwordKey.uppercased()
		let prefix: String
		if upper == "PGPASSWORD" {
			prefix = "PG"
		} else if upper.hasSuffix("_PASSWORD") {
			let base = String(upper.dropLast("_PASSWORD".count))
			guard base == "PG" || base == "POSTGRES" || base == "POSTGRESQL" || base == "DB" || base == "DATABASE" else {
				return nil
			}
			prefix = base + "_"
		} else {
			return nil
		}

		let hostMatches = environmentValues
			.filter { $0.key.uppercased() == "\(prefix)HOST" }
			.compactMap { (key, value) -> (String, String)? in
				let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
				return trimmed.isEmpty ? nil : (key, trimmed)
			}
			.sorted { $0.0 < $1.0 }
		guard let firstHost = hostMatches.first,
			Set(hostMatches.map(\.1)).count == 1
		else {
			return nil
		}
		let hostKey = firstHost.0
		let companionHost = firstHost.1

		let userMatches = environmentValues
			.filter {
				let u = $0.key.uppercased()
				return u == "\(prefix)USER" || u == "\(prefix)USERNAME"
			}
			.compactMap { (key, value) -> (String, String)? in
				let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
				return trimmed.isEmpty ? nil : (key, trimmed)
			}
			.sorted { $0.0 < $1.0 }
		if Set(userMatches.map(\.1)).count > 1 {
			return nil
		}
		let userKey = userMatches.first?.0
		let companionUser = userMatches.first?.1 ?? primary.username

		let lookup = Dictionary(
			environmentValues.keys.map { ($0.uppercased(), $0) },
			uniquingKeysWith: { min($0, $1) }
		)
		let existingPortKey = lookup["\(prefix)PORT"]
		let effectivePortKey = existingPortKey ?? "\(prefix)PORT"
		let dbKey = lookup["\(prefix)DATABASE"] ?? lookup["\(prefix)DB"] ?? lookup["\(prefix)NAME"]

		let companionPort: UInt16 = {
			guard let existingPortKey,
				let raw = environmentValues[existingPortKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
				let parsed = UInt16(raw), parsed > 0
			else { return primary.port }
			return parsed
		}()
		let companionDb: String = {
			guard let dbKey,
				let raw = environmentValues[dbKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
				!raw.isEmpty
			else { return primary.database }
			return raw
		}()
		guard let discreteParsed = buildCredential(
			form: .uri,
			host: companionHost,
			port: companionPort,
			username: companionUser,
			password: primary.password,
			database: companionDb,
			params: [:],
			ambiguous: []
		), discreteParsed.credentialGroupKey == primary.credentialGroupKey else {
			return nil
		}
		let keys = ProjectBindingsRecord.PgDiscreteKeys(
			hostKey: hostKey,
			portKey: effectivePortKey,
			userKey: userKey,
			databaseKey: dbKey
		)
		return (discreteParsed, keys)
	}

	private static func parseURI(
		_ raw: String,
		form: ParsedPostgresCredential.RawForm,
		enforceBrokerPolicy: Bool = true
	) -> ParsedPostgresCredential? {
		guard let schemeRange = raw.range(of: "://") else { return nil }
		let afterScheme = String(raw[schemeRange.upperBound...])

		let querySplit = afterScheme.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
		let authorityAndPath = String(querySplit[0])
		let queryString = querySplit.count > 1 ? String(querySplit[1]) : ""

		var params: [String: String] = [:]
		var queryHostParam: String?
		var queryHostAddrParam: String?
		var queryPortParam: String?
		var queryUserParam: String?
		var queryPasswordParam: String?
		if !queryString.isEmpty {
			for pair in queryString.split(separator: "&") {
				let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
				let k = percentDecode(String(kv[0]))
				let v = kv.count > 1 ? percentDecode(String(kv[1])) : ""
				guard !k.isEmpty else { continue }
				params[k] = v
				switch k.lowercased() {
				case "host": queryHostParam = v
				case "hostaddr": queryHostAddrParam = v
				case "port": queryPortParam = v
				case "user", "username": if queryUserParam == nil || k.lowercased() == "user" { queryUserParam = v }
				case "password": queryPasswordParam = v
				default: break
				}
			}
		}

		// Refuse query-level host/hostaddr overrides that could redirect traffic away from the reviewed host.
		if enforceBrokerPolicy && (queryHostParam != nil || queryHostAddrParam != nil) {
			return nil
		}

		let lastAt = authorityAndPath.lastIndex(of: "@")
		let pathSearchStart = lastAt.map { authorityAndPath.index(after: $0) } ?? authorityAndPath.startIndex
		let pathSlash = authorityAndPath[pathSearchStart...].firstIndex(of: "/")

		let authority = pathSlash.map { String(authorityAndPath[..<$0]) } ?? authorityAndPath
		let rawDb = pathSlash.map { String(authorityAndPath[authorityAndPath.index(after: $0)...]) } ?? "postgres"
		let database = percentDecode(rawDb).isEmpty ? "postgres" : percentDecode(rawDb)

		var authorityUser: String?
		var authorityPassword: String?
		let hostPort: String
		var ambiguous: [String] = []

		if let atIndex = authority.lastIndex(of: "@") {
			let userInfo = String(authority[..<atIndex])
			hostPort = String(authority[authority.index(after: atIndex)...])
			let userParts = userInfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
			if userParts.count == 2 {
				let rawUser = String(userParts[0])
				let rawPassword = String(userParts[1])
				authorityUser = percentDecode(rawUser)
				authorityPassword = percentDecode(rawPassword)
				for ch in ambiguousSymbols {
					if rawPassword.contains(ch) {
						if ch == "%" {
							if hasUnescapedPercent(rawPassword) { ambiguous.append("%") }
						} else {
							ambiguous.append(String(ch))
						}
					}
				}
			} else {
				authorityUser = percentDecode(userInfo)
			}
		} else {
			hostPort = authority
		}

		// Resolve credentials following libpq precedence (query params override authority).
		// Under enforceBrokerPolicy, reject conflicting authority vs query credentials.
		let username: String
		let password: String
		if enforceBrokerPolicy {
			if let authUser = authorityUser, let authPass = authorityPassword {
				if let qu = queryUserParam, Array(qu.utf8) != Array(authUser.utf8) { return nil }
				if let qp = queryPasswordParam, Array(qp.utf8) != Array(authPass.utf8) { return nil }
				username = authUser
				password = authPass
			} else if form == .jdbc, let qu = queryUserParam, let qp = queryPasswordParam {
				if let authUser = authorityUser, Array(authUser.utf8) != Array(qu.utf8) { return nil }
				username = qu
				password = qp
			} else {
				return nil
			}
			guard !username.isEmpty, !password.isEmpty else { return nil }
		} else {
			let effUser = queryUserParam ?? authorityUser ?? ""
			let effPass = queryPasswordParam ?? authorityPassword ?? ""
			username = effUser.isEmpty ? "<default-user>" : effUser
			password = effPass
		}
		if queryUserParam != nil || queryPasswordParam != nil {
			params.removeValue(forKey: "user")
			params.removeValue(forKey: "username")
			params.removeValue(forKey: "password")
		}

		let resolvedHost: String
		var resolvedPort: UInt16 = 5432
		var recognitionPortSpec = ""
		let recognitionHostAddr = enforceBrokerPolicy ? "" : (queryHostAddrParam ?? "")

		func resolveQueryPort(_ rawQPort: String) -> (port: UInt16?, spec: String?) {
			if rawQPort.isEmpty {
				return (5432, nil)
			}
			if let parsed = UInt16(rawQPort), parsed > 0 {
				return (parsed, nil)
			}
			return (nil, rawQPort)
		}

		let decodedHostPort = percentDecode(hostPort)
		if hostPort.isEmpty {
			guard !enforceBrokerPolicy else { return nil }
			if let qHost = queryHostParam {
				resolvedHost = qHost.isEmpty ? "<unix-socket>" : qHost
			} else if !recognitionHostAddr.isEmpty {
				resolvedHost = recognitionHostAddr
			} else {
				resolvedHost = "<unix-socket>"
			}
			if let rawQPort = queryPortParam {
				let (parsed, spec) = resolveQueryPort(rawQPort)
				if let parsed { resolvedPort = parsed }
				if let spec { recognitionPortSpec = spec }
			}
		} else if hostPort.contains(",") || decodedHostPort.contains(",") {
			guard !enforceBrokerPolicy else { return nil }
			if let qHost = queryHostParam {
				resolvedHost = qHost.isEmpty ? "<unix-socket>" : qHost
			} else {
				resolvedHost = decodedHostPort
			}
			if let rawQPort = queryPortParam {
				let (parsed, spec) = resolveQueryPort(rawQPort)
				if let parsed { resolvedPort = parsed }
				if let spec { recognitionPortSpec = spec }
			}
		} else {
			guard let (parsedHost, explicitPort) = parseHostPort(hostPort, allowEmptyPort: !enforceBrokerPolicy) else { return nil }
			let effectiveHost: String
			if let qHost = queryHostParam {
				effectiveHost = qHost.isEmpty ? "<unix-socket>" : qHost
			} else if parsedHost.isEmpty {
				guard !enforceBrokerPolicy else { return nil }
				effectiveHost = "<unix-socket>"
			} else {
				effectiveHost = parsedHost
			}
			resolvedHost = effectiveHost
			if let rawQPort = queryPortParam {
				let (parsedQPort, spec) = resolveQueryPort(rawQPort)
				if let explicitPort {
					if let parsedQPort {
						if enforceBrokerPolicy && parsedQPort != explicitPort {
							return nil
						}
						resolvedPort = parsedQPort
					} else if enforceBrokerPolicy {
						return nil
					} else {
						resolvedPort = explicitPort
						recognitionPortSpec = spec ?? rawQPort
					}
				} else if let parsedQPort {
					resolvedPort = parsedQPort
				} else if enforceBrokerPolicy {
					return nil
				} else {
					recognitionPortSpec = spec ?? rawQPort
				}
			} else if let explicitPort {
				resolvedPort = explicitPort
			}
		}

		return buildCredential(
			form: form,
			host: resolvedHost,
			port: resolvedPort,
			username: username,
			password: password,
			database: database,
			params: params,
			ambiguous: ambiguous,
			enforceBrokerPolicy: enforceBrokerPolicy,
			recognitionPortSpec: recognitionPortSpec,
			recognitionHostAddr: recognitionHostAddr
		)
	}

	private static func parseKeywordValue(
		_ raw: String,
		enforceBrokerPolicy: Bool = true
	) -> ParsedPostgresCredential? {
		var map: [String: String] = [:]
		var idx = raw.startIndex
		while idx < raw.endIndex {
			while idx < raw.endIndex, raw[idx].isWhitespace { idx = raw.index(after: idx) }
			guard idx < raw.endIndex else { break }
			guard let eq = raw[idx...].firstIndex(of: "=") else { break }
			let key = String(raw[idx..<eq]).trimmingCharacters(in: .whitespaces)
			idx = raw.index(after: eq)
			while idx < raw.endIndex, raw[idx].isWhitespace { idx = raw.index(after: idx) }
			var value = ""
			if idx < raw.endIndex, raw[idx] == "'" {
				idx = raw.index(after: idx)
				while idx < raw.endIndex {
					if raw[idx] == "\\" {
						let next = raw.index(after: idx)
						if next < raw.endIndex {
							value.append(raw[next])
							idx = raw.index(after: next)
							continue
						}
					}
					if raw[idx] == "'" {
						idx = raw.index(after: idx)
						break
					}
					value.append(raw[idx])
					idx = raw.index(after: idx)
				}
			} else {
				while idx < raw.endIndex, !raw[idx].isWhitespace {
					value.append(raw[idx])
					idx = raw.index(after: idx)
				}
			}
			if !key.isEmpty { map[key] = value }
		}
		let rawHost = map["host"]
		let rawHostAddr = map["hostaddr"]
		let host: String
		if let rawHost, !rawHost.isEmpty {
			host = rawHost
		} else if !enforceBrokerPolicy, let rawHostAddr, !rawHostAddr.isEmpty {
			host = rawHostAddr
		} else if !enforceBrokerPolicy {
			host = "<unix-socket>"
		} else {
			return nil
		}
		guard (!enforceBrokerPolicy || (!host.contains(",") && rawHostAddr == nil)),
			let password = map["password"], !password.isEmpty
		else {
			return nil
		}
		let user: String
		if let mapUser = map["user"], !mapUser.isEmpty {
			user = mapUser
		} else if !enforceBrokerPolicy {
			user = "<default-user>"
		} else {
			return nil
		}
		var port: UInt16 = 5432
		var recognitionPortSpec = ""
		if let rawPort = map["port"], !rawPort.isEmpty {
			if let parsedPort = UInt16(rawPort), parsedPort > 0 {
				port = parsedPort
			} else if enforceBrokerPolicy {
				return nil
			} else {
				recognitionPortSpec = rawPort
			}
		}
		let db = map["dbname"] ?? "postgres"
		var params = map
		for k in ["host", "hostaddr", "port", "user", "password", "dbname"] { params.removeValue(forKey: k) }
		return buildCredential(
			form: .keywordValue,
			host: host,
			port: port,
			username: user,
			password: password,
			database: db,
			params: params,
			ambiguous: [],
			enforceBrokerPolicy: enforceBrokerPolicy,
			recognitionPortSpec: recognitionPortSpec,
			recognitionHostAddr: enforceBrokerPolicy ? "" : (rawHostAddr ?? "")
		)
	}

	private static func buildCredential(
		form: ParsedPostgresCredential.RawForm,
		host: String,
		port: UInt16,
		username: String,
		password: String,
		database: String,
		params: [String: String],
		ambiguous: [String],
		enforceBrokerPolicy: Bool = true,
		recognitionPortSpec: String = "",
		recognitionHostAddr: String = ""
	) -> ParsedPostgresCredential? {
		let lowerHost = host.lowercased()
		// Reject Unix socket paths or invalid hosts before submit so the sheet
		// never builds a binding that the Rust validator immediately refuses.
		guard !lowerHost.isEmpty,
			(!enforceBrokerPolicy || (!lowerHost.hasPrefix("/") && !lowerHost.contains("/")))
		else {
			return nil
		}
		let sslmode = params.first(where: { $0.key.lowercased() == "sslmode" })?.value.lowercased()
		let sslRootCertRaw = params.first(where: { $0.key.lowercased() == "sslrootcert" })?.value
			.trimmingCharacters(in: .whitespacesAndNewlines)
		let sslRootCertPath = (sslRootCertRaw?.isEmpty == false && sslRootCertRaw?.lowercased() != "system") ? sslRootCertRaw : nil
		let isLoopback = isLoopbackHost(lowerHost)
		let plaintextLoopback = isLoopback && sslmode == "disable"

		// Refuse explicit sslmode=disable for non-loopback hosts so credentials never traverse cleartext networks.
		if enforceBrokerPolicy && sslmode == "disable" && !isLoopback {
			return nil
		}

		let provider: ProjectBindingsRecord.PgProvider
		let trust: ProjectBindingsRecord.PgUpstreamTrust
		let mode: ProjectBindingsRecord.PgConnectionMode

		if !lowerHost.contains(",") && (lowerHost.hasSuffix(".supabase.co") || lowerHost.hasSuffix(".pooler.supabase.com")) {
			provider = .supabase
			trust = .providerPreset(preset: .supabaseRoot2021)
			mode = (port == 6543 || params["pgbouncer"] == "true")
				? .transactionPooler
				: (lowerHost.contains("pooler") ? .sessionPooler : .direct)
		} else if !lowerHost.contains(",") && lowerHost.hasSuffix(".neon.tech") {
			provider = .neon
			trust = .bundledRoots
			mode = lowerHost.contains("-pooler.") ? .transactionPooler : .direct
		} else if !lowerHost.contains(",") && lowerHost.hasSuffix(".rds.amazonaws.com") {
			provider = .rds
			trust = .providerPreset(preset: .rdsGlobalBundle)
			mode = (params["pgbouncer"] == "true") ? .transactionPooler : .direct
		} else if !lowerHost.contains(",") && (lowerHost.hasSuffix(".railway.app") || lowerHost.hasSuffix(".rlwy.net")) {
			provider = .railway
			trust = .bundledRoots
			mode = (params["pgbouncer"] == "true") ? .transactionPooler : .direct
		} else if isLoopback {
			provider = .local
			trust = .bundledRoots
			mode = .direct
		} else {
			provider = .generic
			trust = .bundledRoots
			mode = (params["pgbouncer"] == "true") ? .transactionPooler : .direct
		}

		let channelBinding = params.first(where: { $0.key.lowercased() == "channel_binding" || $0.key.lowercased() == "channelbinding" })?.value.lowercased()
		let requireChannelBinding = channelBinding == "require"
		let rawRequireAuth = params.first(where: { $0.key.lowercased() == "require_auth" || $0.key.lowercased() == "requireauth" })?.value
		let requireAuth: String?
		if let rawRequireAuth, !rawRequireAuth.isEmpty {
			if enforceBrokerPolicy {
				guard Self.isSupportedRequireAuth(rawRequireAuth) else {
					return nil
				}
			}
			requireAuth = rawRequireAuth
		} else {
			requireAuth = nil
		}

		// Extract ONLY canonical `endpoint=<id>` / `reference=<id>` routing tokens
		// into `routingOptions` (matching Rust `validate_pg_routing_options`);
		// record any dropped non-routing startup options (e.g. `-c search_path=...`).
		var dropped: [String] = []
		let rawOptions = params.first(where: { $0.key.lowercased() == "options" })?.value
		let routingOptions: String?
		if let rawOptions, !rawOptions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
			let tokens = rawOptions.split(whereSeparator: { $0.isWhitespace }).map(String.init)
			var keptRouting: [String] = []
			var hadNonRouting = false
			for token in tokens {
				if Self.isValidRoutingOptionToken(token) {
					keptRouting.append(token)
				} else {
					hadNonRouting = true
				}
			}
			routingOptions = keptRouting.isEmpty ? nil : keptRouting.joined(separator: " ")
			if hadNonRouting {
				dropped.append("options")
			}
		} else {
			routingOptions = nil
		}

		let neonEndpoint: String? = routingOptions.flatMap { opt in
			guard let range = opt.range(of: "endpoint=") else { return nil }
			return String(opt[range.upperBound...]).split(separator: " ").first.map(String.init)
		}

		// Filter out forbidden security/connection parameters and deduplicate case-insensitively.
		var kept: [String: String] = [:]
		var seenLower = Set<String>()
		for key in params.keys.sorted() {
			let value = params[key] ?? ""
			let lower = key.lowercased()
			if isForbiddenKeptParam(key) { continue }
			guard isValidKeptParamName(key), isValidKeptParamValue(value) else {
				dropped.append(key)
				continue
			}
			guard seenLower.insert(lower).inserted else { continue }
			kept[key] = value
		}

		let baseUser = username.split(separator: ".").first.map(String.init) ?? username
		let isSuperuser = superuserNames.contains(baseUser.lowercased())

		return ParsedPostgresCredential(
			rawForm: form,
			host: host,
			port: port,
			username: username,
			password: password,
			database: database,
			provider: provider,
			connectionMode: mode,
			trustPreset: trust,
			sslmode: sslmode,
			sslRootCertPath: sslRootCertPath,
			plaintextLoopback: plaintextLoopback,
			requireChannelBinding: requireChannelBinding,
			requireAuth: requireAuth,
			routingOptions: routingOptions,
			keptParameters: kept,
			droppedDriverParameters: dropped.sorted(),
			isSuperuserRole: isSuperuser,
			ambiguousCharacters: ambiguous,
			neonEndpointId: neonEndpoint,
			recognitionPortSpec: recognitionPortSpec,
			recognitionHostAddr: recognitionHostAddr
		)
	}

	private static func isSupportedRequireAuth(_ raw: String) -> Bool {
		let items = raw.split(separator: ",", omittingEmptySubsequences: false).map {
			$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
		}
		guard !items.isEmpty else { return false }
		var hasPositive = false
		var hasNegated = false
		var seen = Set<String>()
		var allowsScram = false
		for item in items {
			let negated = item.hasPrefix("!")
			let method = negated ? String(item.dropFirst()) : item
			guard method == "scram-sha-256" || method == "password" else { return false }
			guard seen.insert(method).inserted else { return false }
			if negated {
				hasNegated = true
				if method == "scram-sha-256" { return false }
			} else {
				hasPositive = true
				if method == "scram-sha-256" { allowsScram = true }
			}
			if hasPositive && hasNegated { return false }
		}
		return !hasPositive || allowsScram
	}

	private static func isValidRoutingOptionToken(_ token: String) -> Bool {
		let value: Substring
		if token.hasPrefix("endpoint=") {
			value = token.dropFirst("endpoint=".count)
		} else if token.hasPrefix("reference=") {
			value = token.dropFirst("reference=".count)
		} else {
			return false
		}
		guard !value.isEmpty else { return false }
		return value.utf8.allSatisfy { b in
			(b >= 0x30 && b <= 0x39)
				|| (b >= 0x41 && b <= 0x5A)
				|| (b >= 0x61 && b <= 0x7A)
				|| b == 0x2D || b == 0x5F || b == 0x2E
		}
	}

	private static func parseHostPort(_ authority: String, allowEmptyPort: Bool = false) -> (String, UInt16?)? {
		if authority.hasPrefix("[") {
			guard let close = authority.firstIndex(of: "]") else { return nil }
			let rawHost = String(authority[authority.index(after: authority.startIndex)..<close])
			let host = percentDecode(rawHost)
			let rest = authority[authority.index(after: close)...]
			if rest.isEmpty {
				return (host, nil)
			}
			guard rest.hasPrefix(":") else { return nil }
			let rawPortPart = String(rest.dropFirst())
			if rawPortPart.isEmpty {
				return allowEmptyPort ? (host, nil) : nil
			}
			guard let port = UInt16(percentDecode(rawPortPart)), port > 0 else {
				return nil
			}
			return (host, port)
		}
		if let colon = authority.lastIndex(of: ":") {
			let rawHostPart = String(authority[..<colon])
			let rawPortPart = String(authority[authority.index(after: colon)...])
			guard !rawHostPart.contains(":") else { return nil }
			let host = percentDecode(rawHostPart)
			if rawPortPart.isEmpty {
				return allowEmptyPort ? (host, nil) : nil
			}
			guard let port = UInt16(percentDecode(rawPortPart)), port > 0 else {
				return nil
			}
			return (host, port)
		}
		return (percentDecode(authority), nil)
	}

	private static func percentDecode(_ value: String) -> String {
		value.removingPercentEncoding ?? value
	}

	private static func hasUnescapedPercent(_ raw: String) -> Bool {
		let chars = Array(raw)
		for idx in chars.indices where chars[idx] == "%" {
			guard idx + 2 < chars.count,
				chars[idx + 1].isHexDigit,
				chars[idx + 2].isHexDigit
			else {
				return true
			}
		}
		return false
	}
}

// MARK: - API Key Provider Catalog v1

struct ApiKeyProviderPreset: Identifiable, Equatable, Sendable {
	let id: String
	/// Canonical preset ID recognized by the vendored Rust engine (`preset_policy`).
	let rustPresetId: String?
	let displayName: String
	let defaultHosts: [String]
	let requiresTenantHost: Bool
	let tenantSuffixHint: String?
	let defaultPlacements: [ProjectBindingsRecord.HttpPlacement]
	let defaultPathPolicy: ProjectBindingsRecord.HttpPathPolicy
	let placeholder: ProjectBindingsRecord.HttpPlaceholderKind
	let placeholderPreviewPrefix: String
	let isAdminClass: Bool
	let warning: String?
	let recommendedInProcess: Bool

	func validatedPlaceholder(customPrefix: String? = nil) -> ProjectBindingsRecord.HttpPlaceholderKind {
		if let customPrefix, !customPrefix.isEmpty {
			let minLen = customPrefix.utf8.count + 20
			let length = UInt16(min(512, max(48, minLen)))
			return .prefixed(prefix: customPrefix, charset: .alphanumeric, length: length)
		}
		return placeholder
	}

	func resolvedPlaceholder(for rawValue: String) -> (
		placeholder: ProjectBindingsRecord.HttpPlaceholderKind,
		previewPrefix: String
	) {
		if let matched = ApiKeyProviderCatalog.valueMatchedPrefix(presetId: id, rawValue: rawValue) {
			return (ApiKeyProviderCatalog.prefixedPlaceholder(matched), "\(matched)lpm")
		}
		return (placeholder, placeholderPreviewPrefix)
	}

	func resolved(for rawValue: String) -> ApiKeyProviderPreset {
		let resolved = resolvedPlaceholder(for: rawValue)
		guard resolved.placeholder != placeholder || resolved.previewPrefix != placeholderPreviewPrefix else {
			return self
		}
		return ApiKeyProviderPreset(
			id: id,
			rustPresetId: rustPresetId,
			displayName: displayName,
			defaultHosts: defaultHosts,
			requiresTenantHost: requiresTenantHost,
			tenantSuffixHint: tenantSuffixHint,
			defaultPlacements: defaultPlacements,
			defaultPathPolicy: defaultPathPolicy,
			placeholder: resolved.placeholder,
			placeholderPreviewPrefix: resolved.previewPrefix,
			isAdminClass: isAdminClass,
			warning: warning,
			recommendedInProcess: recommendedInProcess
		)
	}
}

enum ApiKeyProviderCatalog {
	static func prefixedPlaceholder(_ prefix: String) -> ProjectBindingsRecord.HttpPlaceholderKind {
		let length = UInt16(min(512, max(48, prefix.utf8.count + 24)))
		return .prefixed(prefix: prefix, charset: .alphanumeric, length: length)
	}

	static func resolveCustomPlaceholder(prefix: String) -> (
		placeholder: ProjectBindingsRecord.HttpPlaceholderKind,
		previewPrefix: String
	) {
		let effectivePrefix = prefix.isEmpty ? "lpm_" : prefix
		return (prefixedPlaceholder(effectivePrefix), "\(effectivePrefix)lpm")
	}

	static func valueMatchedPrefix(presetId: String, rawValue: String) -> String? {
		let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
		let candidates: [String]
		switch presetId {
		case "stripe":
			candidates = ["sk_test_", "sk_live_", "rk_test_", "rk_live_"]
		case "clerk":
			candidates = ["sk_test_", "sk_live_"]
		case "github":
			candidates = ["github_pat_", "gho_", "ghp_"]
		case "sentry":
			candidates = ["sntryu_", "sntrys_"]
		default:
			return nil
		}
		return candidates.first { trimmed.hasPrefix($0) }
	}

	/// The preset an id names, whether its own or its Rust preset id, as the first preset naming it.
	static func preset(for id: String?) -> ApiKeyProviderPreset? {
		id.flatMap { presetsByID[$0] }
	}

	private static let presetsByID: [String: ApiKeyProviderPreset] = {
		var byID: [String: ApiKeyProviderPreset] = [:]
		for preset in presets {
			if byID[preset.id] == nil { byID[preset.id] = preset }
			if let rustID = preset.rustPresetId, byID[rustID] == nil { byID[rustID] = preset }
		}
		return byID
	}()

	static let presets: [ApiKeyProviderPreset] = [
		.init(
			id: "stripe",
			rustPresetId: "stripe",
			displayName: "Stripe",
			defaultHosts: ["api.stripe.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.authorizationBearer, .basicUsername],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("sk_live_"),
			placeholderPreviewPrefix: "sk_live_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "openai",
			rustPresetId: "openai",
			displayName: "OpenAI",
			defaultHosts: ["api.openai.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.authorizationBearer],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("sk-proj-"),
			placeholderPreviewPrefix: "sk-proj-lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "openai-admin",
			rustPresetId: "openai",
			displayName: "OpenAI Admin",
			defaultHosts: ["api.openai.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.authorizationBearer],
			defaultPathPolicy: .allowList(allowed: [.init(pathPrefix: "/v1/organization")]),
			placeholder: prefixedPlaceholder("sk-admin-"),
			placeholderPreviewPrefix: "sk-admin-lpm",
			isAdminClass: true,
			warning: "Admin-class keys require an explicit path allow-list (never catch-all '/').",
			recommendedInProcess: false
		),
		.init(
			id: "anthropic",
			rustPresetId: "anthropic",
			displayName: "Anthropic",
			defaultHosts: ["api.anthropic.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.header(name: "x-api-key"), .authorizationBearer],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("sk-ant-api03-"),
			placeholderPreviewPrefix: "sk-ant-api03-lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "anthropic-admin",
			rustPresetId: "anthropic",
			displayName: "Anthropic Admin",
			defaultHosts: ["api.anthropic.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.header(name: "x-api-key"), .authorizationBearer],
			defaultPathPolicy: .allowList(allowed: [.init(pathPrefix: "/v1/organizations")]),
			placeholder: prefixedPlaceholder("sk-ant-admin01-"),
			placeholderPreviewPrefix: "sk-ant-admin01-lpm",
			isAdminClass: true,
			warning: "Admin-class keys require an explicit path allow-list (never catch-all '/').",
			recommendedInProcess: false
		),
		.init(
			id: "supabase-secret",
			rustPresetId: "supabase",
			displayName: "Supabase Secret Key",
			defaultHosts: [],
			requiresTenantHost: true,
			tenantSuffixHint: "<project-ref>.supabase.co",
			defaultPlacements: [
				.authorizationBearer,
				.header(name: "apikey"),
				.queryParam(name: "apikey", pathPrefix: "/realtime/v1/"),
				.websocketJsonField(pathPrefix: "/realtime/v1/", events: ["phx_join", "access_token"], fieldPath: ["payload", "access_token"]),
			],
			defaultPathPolicy: .denyList(denied: [.init(pathPrefix: "/functions/v1")]),
			placeholder: prefixedPlaceholder("sb_secret_"),
			placeholderPreviewPrefix: "sb_secret_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "supabase-legacy",
			rustPresetId: "supabase",
			displayName: "Supabase Legacy service_role",
			defaultHosts: [],
			requiresTenantHost: true,
			tenantSuffixHint: "<project-ref>.supabase.co",
			defaultPlacements: [
				.authorizationBearer,
				.header(name: "apikey"),
				.queryParam(name: "apikey", pathPrefix: "/realtime/v1/"),
				.websocketJsonField(pathPrefix: "/realtime/v1/", events: ["phx_join", "access_token"], fieldPath: ["payload", "access_token"]),
			],
			defaultPathPolicy: .denyList(denied: [.init(pathPrefix: "/functions/v1")]),
			placeholder: .jwtStandIn(issuerHint: "supabase", preservedClaims: ["role", "iss"]),
			placeholderPreviewPrefix: "eyJ...lpm",
			isAdminClass: false,
			warning: "Legacy service_role keys can be read back from SQL via request.headers. Switch to sb_secret_ keys for stronger isolation.",
			recommendedInProcess: false
		),
		.init(
			id: "github",
			rustPresetId: "github",
			displayName: "GitHub",
			defaultHosts: ["api.github.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.authorizationBearer, .authorizationScheme(scheme: "token")],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("ghp_"),
			placeholderPreviewPrefix: "ghp_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "vercel",
			rustPresetId: "vercel",
			displayName: "Vercel",
			defaultHosts: ["api.vercel.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.authorizationBearer],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("vcp_"),
			placeholderPreviewPrefix: "vcp_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "cloudflare",
			rustPresetId: "cloudflare",
			displayName: "Cloudflare",
			defaultHosts: ["api.cloudflare.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.authorizationBearer],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("cf_"),
			placeholderPreviewPrefix: "cf_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "twilio",
			rustPresetId: "twilio",
			displayName: "Twilio API Key",
			defaultHosts: ["api.twilio.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.basicPassword(username: nil)],
			defaultPathPolicy: .allowList(allowed: [.init(pathPrefix: "/2010-04-01/Accounts")]),
			placeholder: prefixedPlaceholder("SK"),
			placeholderPreviewPrefix: "SKlpm",
			isAdminClass: true,
			warning: "Pin Basic username to an SK… API Key SID for scoped access, or keep an explicit path allow-list for Account Auth Tokens.",
			recommendedInProcess: false
		),
		.init(
			id: "sendgrid",
			rustPresetId: "sendgrid",
			displayName: "SendGrid",
			defaultHosts: ["api.sendgrid.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.authorizationBearer],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("SG."),
			placeholderPreviewPrefix: "SG.lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "resend",
			rustPresetId: "resend",
			displayName: "Resend",
			defaultHosts: ["api.resend.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.authorizationBearer],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("re_"),
			placeholderPreviewPrefix: "re_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "postmark",
			rustPresetId: "postmark",
			displayName: "Postmark",
			defaultHosts: ["api.postmarkapp.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.header(name: "x-postmark-server-token")],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("pm_"),
			placeholderPreviewPrefix: "pm_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "mailgun",
			rustPresetId: "mailgun",
			displayName: "Mailgun",
			defaultHosts: ["api.mailgun.net", "api.eu.mailgun.net"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.basicPassword(username: "api")],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("key-"),
			placeholderPreviewPrefix: "key-lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "upstash",
			rustPresetId: "upstash",
			displayName: "Upstash REST",
			defaultHosts: [],
			requiresTenantHost: true,
			tenantSuffixHint: "<database>.upstash.io",
			defaultPlacements: [.authorizationBearer],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("AX"),
			placeholderPreviewPrefix: "AXlpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "turso",
			rustPresetId: "turso",
			displayName: "Turso HTTP",
			defaultHosts: [],
			requiresTenantHost: true,
			tenantSuffixHint: "<db>-<org>.turso.io",
			defaultPlacements: [.authorizationBearer],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("turso_"),
			placeholderPreviewPrefix: "turso_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "algolia",
			rustPresetId: "algolia",
			displayName: "Algolia",
			defaultHosts: [],
			requiresTenantHost: true,
			tenantSuffixHint: "<app-id>-dsn.algolia.net",
			defaultPlacements: [.header(name: "x-algolia-api-key")],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("alg_"),
			placeholderPreviewPrefix: "alg_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "sentry",
			rustPresetId: "sentry",
			displayName: "Sentry",
			defaultHosts: ["sentry.io", "us.sentry.io", "de.sentry.io"],
			requiresTenantHost: false,
			tenantSuffixHint: "o<org>.ingest.sentry.io",
			defaultPlacements: [.authorizationBearer],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("sntrys_"),
			placeholderPreviewPrefix: "sntrys_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "clerk",
			rustPresetId: "clerk",
			displayName: "Clerk",
			defaultHosts: ["api.clerk.com"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.authorizationBearer],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("sk_live_"),
			placeholderPreviewPrefix: "sk_live_lpm",
			isAdminClass: false,
			warning: nil,
			recommendedInProcess: false
		),
		.init(
			id: "prisma-accelerate",
			rustPresetId: "prisma-accelerate",
			displayName: "Prisma Accelerate",
			defaultHosts: ["accelerate.prisma-data.net"],
			requiresTenantHost: false,
			tenantSuffixHint: nil,
			defaultPlacements: [.authorizationBearer, .header(name: "x-api-key")],
			defaultPathPolicy: .denyList(denied: []),
			placeholder: prefixedPlaceholder("prisma_"),
			placeholderPreviewPrefix: "prisma_lpm",
			isAdminClass: false,
			warning: "Prisma Client requires a full prisma:// URL envelope; stand-in URL-template injection is not yet supported. Keep this key in-process (Hidden).",
			recommendedInProcess: true
		),
	]

	private static let nonSecretKeySuffixes = [
		"_URL", "_URI", "_HOST", "_HOSTNAME", "_ENDPOINT", "_DOMAIN",
		"_ID", "_SID", "_APP_ID", "_ACCOUNT_ID", "_ORG_ID", "_PROJECT_ID", "_ZONE_ID",
		"_REGION", "_ENV", "_DSN", "_EMAIL", "_FROM", "_PHONE", "_NUMBER",
	]

	/// Extracts the `api_key` secret from a `prisma://accelerate.prisma-data.net/?api_key=...`
	/// URL so the broker holds only the raw key instead of the entire URL.
	static func extractPrismaAccelerateSecret(from raw: String) -> String? {
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		guard trimmed.hasPrefix("prisma://") || trimmed.hasPrefix("prisma+postgres://"),
			let components = URLComponents(string: trimmed),
			let apiKey = components.queryItems?.first(where: { $0.name == "api_key" })?.value,
			!apiKey.isEmpty
		else {
			return nil
		}
		return apiKey
	}

	/// Infers a single-label tenant hostname from sibling HTTPS URL variables
	/// (preferring `_URL` keys without `DB`/`DATABASE` so `SUPABASE_DB_URL` never
	/// shadows `SUPABASE_URL`, and rejecting multi-label hosts that Rust's
	/// single-label tenant policy would refuse).
	static func inferTenantHost(presetId: String, environmentValues: [String: String]) -> String? {
		func hostFromURLKey(containing token: String, suffix: String, excludeDB: Bool) -> String? {
			let candidates = environmentValues.keys.sorted { lhs, rhs in
				let lPreferred = lhs.uppercased().hasSuffix("_URL") && !lhs.uppercased().contains("DB")
				let rPreferred = rhs.uppercased().hasSuffix("_URL") && !rhs.uppercased().contains("DB")
				if lPreferred != rPreferred { return lPreferred }
				return lhs < rhs
			}
			for key in candidates {
				let upper = key.uppercased()
				guard upper.contains(token) else { continue }
				if excludeDB && (upper.contains("DB") || upper.contains("DATABASE")) { continue }
				guard let raw = environmentValues[key],
					let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
					let scheme = url.scheme?.lowercased(),
					scheme == "https" || (!excludeDB && scheme == "libsql"),
					let host = url.host?.lowercased(),
					host.hasSuffix(suffix)
				else { continue }
				let label = host.dropLast(suffix.count)
				// Rust tenant suffixes permit only a single DNS label before the suffix.
				guard !label.isEmpty, !label.contains(".") else { continue }
				return host
			}
			return nil
		}

		switch presetId {
		case "supabase-secret", "supabase-legacy", "supabase":
			return hostFromURLKey(containing: "SUPABASE", suffix: ".supabase.co", excludeDB: true)
		case "upstash":
			return hostFromURLKey(containing: "UPSTASH", suffix: ".upstash.io", excludeDB: false)
		case "turso":
			return hostFromURLKey(containing: "TURSO", suffix: ".turso.io", excludeDB: false)
		case "algolia":
			for key in environmentValues.keys.sorted() {
				let upper = key.uppercased()
				if upper.contains("ALGOLIA") && (upper.contains("APP_ID") || upper.contains("APPLICATION_ID")),
					let appId = environmentValues[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
					!appId.isEmpty,
					appId.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
				{
					return "\(appId)-dsn.algolia.net"
				}
			}
			return nil
		default:
			return nil
		}
	}

	/// Warns when a user-entered host contains punycode, non-ASCII characters,
	/// a spoofed subdomain embedding a known API host, or a lookalike typo.
	static func lookalikeWarning(forHosts hosts: [String]) -> String? {
		let knownCanonical = [
			"api.stripe.com", "api.openai.com", "api.anthropic.com",
			"api.github.com", "api.vercel.com", "api.cloudflare.com",
			"api.twilio.com", "api.sendgrid.com", "api.resend.com",
			"api.postmarkapp.com", "api.mailgun.net", "api.clerk.com", "sentry.io",
		]
		let knownBrands = ["stripe.com", "openai.com", "anthropic.com", "github.com", "vercel.com", "cloudflare.com", "twilio.com", "clerk.com"]
		for host in hosts {
			let lower = host.lowercased()
			if lower.contains("xn--") || !lower.allSatisfy(\.isASCII) {
				return "Host “\(host)” uses internationalized characters (punycode). Double-check the spelling before allowing credentials there."
			}
			for canonical in knownCanonical where lower != canonical {
				if lower.hasPrefix("\(canonical).") || lower.contains(".\(canonical).") {
					return "Host “\(host)” embeds “\(canonical)” as a subdomain of another domain. Double-check before sending credentials there."
				}
				guard abs(lower.utf8.count - canonical.utf8.count) <= 2 else { continue }
				if levenshteinDistance(lower, canonical) <= 2 {
					return "Host “\(host)” looks very similar to “\(canonical)”. Double-check for a typo before sending credentials there."
				}
			}
			for brand in knownBrands where !lower.hasSuffix(".\(brand)") && lower != brand {
				if lower.hasPrefix("\(brand).") || lower.contains(".\(brand).") {
					return "Host “\(host)” embeds “\(brand)” under an unrelated domain. Double-check before sending credentials there."
				}
			}
		}
		return nil
	}

	private static func levenshteinDistance(_ a: String, _ b: String) -> Int {
		let lhs = Array(a.utf8)
		let rhs = Array(b.utf8)
		if lhs.isEmpty { return rhs.count }
		if rhs.isEmpty { return lhs.count }
		var prev = Array(0...rhs.count)
		var curr = Array(repeating: 0, count: rhs.count + 1)
		for (i, ca) in lhs.enumerated() {
			curr[0] = i + 1
			for (j, cb) in rhs.enumerated() {
				let cost = ca == cb ? 0 : 1
				curr[j + 1] = min(prev[j + 1] + 1, curr[j] + 1, prev[j] + cost)
			}
			swap(&prev, &curr)
		}
		return prev[rhs.count]
	}

	private static func looksLikeNonSecretValue(_ trimmed: String, upperKey: String) -> Bool {
		if trimmed.isEmpty || VaultSecretClassifier.isSettingShaped(trimmed) { return true }
		if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.hasPrefix("libsql://") {
			return true
		}
		return nonSecretKeySuffixes.contains { upperKey.hasSuffix($0) }
	}

	static func detect(keyName: String, value: String) -> ApiKeyProviderPreset? {
		let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
		let upperKey = keyName.uppercased()

		// Kept-in-process secrets: webhook signing secrets, Supabase sbp_, private PEM keys.
		if trimmed.hasPrefix("whsec_") || upperKey.contains("WEBHOOK_SECRET") {
			return ApiKeyProviderPreset(
				id: "webhook-signing",
				rustPresetId: nil,
				displayName: "Webhook Signing Secret",
				defaultHosts: [],
				requiresTenantHost: false,
				tenantSuffixHint: nil,
				defaultPlacements: [.authorizationBearer],
				defaultPathPolicy: .denyList(denied: []),
				placeholder: prefixedPlaceholder("whsec_"),
				placeholderPreviewPrefix: "whsec_lpm",
				isAdminClass: false,
				warning: "Webhook signing secrets must verify signatures inside your app. Keep this key in-process (Hidden).",
				recommendedInProcess: true
			)
		}
		if trimmed.hasPrefix("sbp_") {
			return ApiKeyProviderPreset(
				id: "supabase-access-token",
				rustPresetId: nil,
				displayName: "Supabase Access Token",
				defaultHosts: ["api.supabase.com"],
				requiresTenantHost: false,
				tenantSuffixHint: nil,
				defaultPlacements: [.authorizationBearer],
				defaultPathPolicy: .allowList(allowed: [.init(pathPrefix: "/v1/projects")]),
				placeholder: prefixedPlaceholder("sbp_"),
				placeholderPreviewPrefix: "sbp_lpm",
				isAdminClass: true,
				warning: "Supabase CLI is Go-based and uses sbp_ tokens directly. Keep this key in-process (Hidden).",
				recommendedInProcess: true
			)
		}
		if trimmed.contains("-----BEGIN ") && trimmed.contains("PRIVATE KEY-----") {
			return ApiKeyProviderPreset(
				id: "private-key",
				rustPresetId: nil,
				displayName: "Private Key (PEM)",
				defaultHosts: [],
				requiresTenantHost: false,
				tenantSuffixHint: nil,
				defaultPlacements: [.authorizationBearer],
				defaultPathPolicy: .denyList(denied: []),
				placeholder: prefixedPlaceholder("key_"),
				placeholderPreviewPrefix: "key_lpm",
				isAdminClass: true,
				warning: "Private keys sign locally inside your app. Keep this key in-process (Hidden).",
				recommendedInProcess: true
			)
		}

		// Explicit token-prefix detections (unambiguous regardless of key name).
		if upperKey.contains("CLERK"), trimmed.hasPrefix("sk_live_") || trimmed.hasPrefix("sk_test_") {
			return presets.first { $0.id == "clerk" }?.resolved(for: trimmed)
		}
		if trimmed.hasPrefix("sk_live_") || trimmed.hasPrefix("sk_test_") || trimmed.hasPrefix("rk_live_") || trimmed.hasPrefix("rk_test_") {
			return presets.first { $0.id == "stripe" }?.resolved(for: trimmed)
		}
		if trimmed.hasPrefix("sk-admin-") {
			return presets.first { $0.id == "openai-admin" }
		}
		if trimmed.hasPrefix("sk-ant-admin01-") {
			return presets.first { $0.id == "anthropic-admin" }
		}
		if trimmed.hasPrefix("sk-ant-") {
			return presets.first { $0.id == "anthropic" }
		}
		if trimmed.hasPrefix("sk-proj-") || (trimmed.hasPrefix("sk-") && upperKey.contains("OPENAI")) {
			return presets.first { $0.id == "openai" }
		}
		if trimmed.hasPrefix("sb_secret_") {
			return presets.first { $0.id == "supabase-secret" }
		}
		if upperKey.contains("SUPABASE") && upperKey.contains("SERVICE_ROLE") && trimmed.hasPrefix("eyJ") {
			return presets.first { $0.id == "supabase-legacy" }
		}
		if trimmed.hasPrefix("ghp_") || trimmed.hasPrefix("github_pat_") || trimmed.hasPrefix("gho_") {
			return presets.first { $0.id == "github" }?.resolved(for: trimmed)
		}
		if trimmed.hasPrefix("SG.") {
			return presets.first { $0.id == "sendgrid" }
		}
		if trimmed.hasPrefix("re_") && upperKey.contains("RESEND") {
			return presets.first { $0.id == "resend" }
		}
		if trimmed.hasPrefix("sntrys_") || trimmed.hasPrefix("sntryu_") {
			return presets.first { $0.id == "sentry" }?.resolved(for: trimmed)
		}
		if extractPrismaAccelerateSecret(from: trimmed) != nil {
			return presets.first { $0.id == "prisma-accelerate" }
		}

		// Name-assisted detection requires a secret-shaped value (never URLs, IDs, publishable keys, or short words).
		guard !looksLikeNonSecretValue(trimmed, upperKey: upperKey),
			!upperKey.contains("PUBLISHABLE"),
			!upperKey.contains("PUBLIC"),
			!trimmed.hasPrefix("pk_live_"),
			!trimmed.hasPrefix("pk_test_"),
			trimmed.utf8.count >= 16
		else {
			return nil
		}
		let hasSecretKeyHint = upperKey.contains("KEY") || upperKey.contains("TOKEN") || upperKey.contains("SECRET")
		guard hasSecretKeyHint else { return nil }

		if upperKey.contains("VERCEL") { return presets.first { $0.id == "vercel" } }
		if upperKey.contains("CLOUDFLARE") { return presets.first { $0.id == "cloudflare" } }
		if upperKey.contains("TWILIO") {
			// Skip Twilio API Key SIDs (`SK` + 32 hex chars), which are non-secret identifiers.
			if trimmed.hasPrefix("SK") && trimmed.count == 34 { return nil }
			return presets.first { $0.id == "twilio" }
		}
		if upperKey.contains("CLERK") { return presets.first { $0.id == "clerk" } }
		if upperKey.contains("POSTMARK") { return presets.first { $0.id == "postmark" } }
		if upperKey.contains("MAILGUN") { return presets.first { $0.id == "mailgun" } }
		if upperKey.contains("UPSTASH") { return presets.first { $0.id == "upstash" } }
		if upperKey.contains("TURSO") { return presets.first { $0.id == "turso" } }
		if upperKey.contains("ALGOLIA") { return presets.first { $0.id == "algolia" } }
		return nil
	}
}

// MARK: - `.env*` Raw-Copy Comment Cleanup

struct EnvFileCleanupMatch: Identifiable, Equatable, Sendable {
	let fileURL: URL
	/// 1-based start line of the assignment.
	let lineNumber: Int
	/// 1-based inclusive end line (equals `lineNumber` for single-line assignments).
	let endLineNumber: Int
	let key: String
	let originalLines: [String]
	let replacementComment: String

	var originalLine: String { originalLines.first ?? "" }
	var id: String { "\(fileURL.path):\(lineNumber):\(key)" }
}

struct EnvFileCleanupSnapshot: Equatable, Sendable {
	let originalContentsByPath: [String: Data]
	let writtenContentsByPath: [String: Data]
}

enum EnvFileCleanupError: LocalizedError, Equatable {
	case modifiedSinceCleanup(String)

	var errorDescription: String? {
		switch self {
		case .modifiedSinceCleanup(let fileName):
			return "\(fileName) was edited after conversion, so Undo was skipped to avoid overwriting your changes."
		}
	}
}

enum EnvFileCommentCleaner {
	private static let maxEnvFileBytes = 256 * 1024
	private static let templateSuffixes = [".example", ".sample", ".template", ".dist"]

	/// Scans regular, non-symlink `.env*` files in `projectFolder` (skipping
	/// `.env.example`/template files) for live assignments whose decoded value
	/// matches `secretValues` (or matches a key in `keysAndHiddenForms` when
	/// `secretValues` is empty). Returns reviewed comment replacements that NEVER
	/// write a live `[hidden]` assignment.
	static func scan(
		projectFolder: URL,
		keysAndHiddenForms: [String: String],
		secretValues: Set<String> = [],
		pgCredentialGroupKey: String? = nil
	) -> [EnvFileCleanupMatch] {
		guard !keysAndHiddenForms.isEmpty || !secretValues.isEmpty,
			let entries = try? FileManager.default.contentsOfDirectory(
				at: projectFolder,
				includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
				options: []
			)
		else {
			return []
		}
		let envFiles = entries
			.filter { url in
				let name = url.lastPathComponent
				guard name == ".env" || name.hasPrefix(".env.") else { return false }
				let lower = name.lowercased()
				if templateSuffixes.contains(where: { lower.hasSuffix($0) }) { return false }
				guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
					values.isRegularFile == true,
					values.isSymbolicLink != true,
					(values.fileSize ?? 0) <= maxEnvFileBytes
				else {
					return false
				}
				return true
			}
			.sorted { $0.lastPathComponent < $1.lastPathComponent }

		let defaultHiddenForm = keysAndHiddenForms.sorted(by: { $0.key < $1.key }).first?.value ?? "[hidden]"
		var matches: [EnvFileCleanupMatch] = []
		for fileURL in envFiles {
			guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
			let lines = content.components(separatedBy: "\n")
			var idx = 0
			while idx < lines.count {
				let rawLine = lines[idx]
				let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
				let trimmed = line.trimmingCharacters(in: .whitespaces)
				guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else {
					idx += 1
					continue
				}
				let withoutExport = trimmed.hasPrefix("export ")
					? String(trimmed.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
					: trimmed
				guard let eq = withoutExport.firstIndex(of: "=") else {
					idx += 1
					continue
				}
				let key = String(withoutExport[..<eq]).trimmingCharacters(in: .whitespaces)
				let rawValueFirst = String(withoutExport[withoutExport.index(after: eq)...])
				let (decodedValue, endIdx) = parseEnvAssignmentValue(
					firstLineValue: rawValueFirst,
					lines: lines,
					startLineIndex: idx
				)
				let originalSlice = Array(lines[idx...endIdx])

				let valueMatched: Bool
				if secretValues.isEmpty {
					valueMatched = keysAndHiddenForms[key] != nil
				} else {
					valueMatched = matchesSecretForEnvCleanup(
						key: key,
						decodedValue: decodedValue,
						keysAndHiddenForms: keysAndHiddenForms,
						secretValues: secretValues,
						pgCredentialGroupKey: pgCredentialGroupKey
					)
				}
				if valueMatched {
					let hiddenForm = keysAndHiddenForms[key] ?? defaultHiddenForm
					matches.append(
						EnvFileCleanupMatch(
							fileURL: fileURL,
							lineNumber: idx + 1,
							endLineNumber: endIdx + 1,
							key: key,
							originalLines: originalSlice,
							replacementComment: "# \(key) is hidden by LPM Vault: \(hiddenForm)"
						)
					)
				}
				idx = endIdx + 1
			}
		}
		return matches
	}

	private static func matchesSecretForEnvCleanup(
		key: String,
		decodedValue: String,
		keysAndHiddenForms: [String: String],
		secretValues: Set<String>,
		pgCredentialGroupKey: String?
	) -> Bool {
		guard !decodedValue.isEmpty else { return false }
		// 1. In PostgreSQL conversion mode, enforce credential-group isolation strictly
		//    on recognized PostgreSQL connection strings (even broker-ineligible ones like
		//    `sslmode=disable`) so an unrelated database sharing a password is never commented out.
		if let parsedPG = PostgresCredentialParser.parse(decodedValue, enforceBrokerPolicy: false) {
			if let pgCredentialGroupKey {
				guard parsedPG.credentialGroupKey == pgCredentialGroupKey else {
					return false
				}
				return !parsedPG.password.isEmpty && secretValues.contains(parsedPG.password)
			}
			if !parsedPG.password.isEmpty && secretValues.contains(parsedPG.password) {
				return true
			}
		}
		// 2. Exact whole-value match for a converted key or long secret (>= 12 bytes)
		//    prevents short passwords like "postgres" from matching POSTGRES_USER=postgres.
		if secretValues.contains(decodedValue) {
			if keysAndHiddenForms[key] != nil || decodedValue.utf8.count >= 12 {
				return true
			}
		}
		// 3. Substring match ONLY for long high-entropy secrets (>= 16 bytes).
		return secretValues.contains(where: { $0.utf8.count >= 16 && decodedValue.contains($0) })
	}

	private static func parseEnvAssignmentValue(
		firstLineValue: String,
		lines: [String],
		startLineIndex: Int
	) -> (value: String, endLineIndex: Int) {
		let trimmedStart = firstLineValue.drop(while: { $0 == " " || $0 == "\t" })
		guard let quote = trimmedStart.first, quote == "\"" || quote == "'" else {
			let raw = String(trimmedStart)
			if let hashIdx = raw.range(of: " #")?.lowerBound {
				return (String(raw[..<hashIdx]).trimmingCharacters(in: .whitespaces), startLineIndex)
			}
			return (raw.trimmingCharacters(in: .whitespaces), startLineIndex)
		}

		// Quoted assignment: spans multiple lines ONLY if a matching unescaped
		// closing quote exists before EOF; an unterminated quote stays single-line
		// (matching dotenv behavior and preventing swallowing later assignments).
		var collected = ""
		var lineIdx = startLineIndex
		var remainder = trimmedStart.dropFirst()
		var sawInterveningAssignment = false
		while true {
			let rawCurrentLine = lines[lineIdx]
			let currentLine = rawCurrentLine.hasSuffix("\r") ? String(rawCurrentLine.dropLast()) : rawCurrentLine
			let lineIsComment = lineIdx > startLineIndex
				&& currentLine.trimmingCharacters(in: .whitespaces).hasPrefix("#")
			let lineIsAssignment = lineIdx > startLineIndex
				&& isLikelyEnvAssignmentLine(currentLine)
			var escaped = false
			var prevWasWhitespace = false
			var inAssignmentInlineComment = false
			var idxInRemainder = remainder.startIndex
			while idxInRemainder < remainder.endIndex {
				let ch = remainder[idxInRemainder]
				let nextIdx = remainder.index(after: idxInRemainder)
				if escaped {
					if quote == "\"" {
						switch ch {
						case "n": collected.append("\n")
						case "r": collected.append("\r")
						case "t": collected.append("\t")
						default: collected.append(ch)
						}
					} else {
						collected.append("\\")
						collected.append(ch)
					}
					escaped = false
					prevWasWhitespace = false
					idxInRemainder = nextIdx
					continue
				}
				if ch == "\\" && quote == "\"" {
					escaped = true
					prevWasWhitespace = false
					idxInRemainder = nextIdx
					continue
				}
				if lineIsAssignment && !inAssignmentInlineComment && ch == "#" && prevWasWhitespace {
					inAssignmentInlineComment = true
				}
				if ch == quote {
					let trailing = remainder[nextIdx...].trimmingCharacters(in: .whitespacesAndNewlines)
					let validClosingTail = trailing.isEmpty || (trailing.hasPrefix("#") && !trailing.contains(quote))
					if (sawInterveningAssignment && lineIsComment)
						|| (inAssignmentInlineComment && !validClosingTail)
					{
						return (String(trimmedStart.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines), startLineIndex)
					}
					return (collected, lineIdx)
				}
				collected.append(ch)
				prevWasWhitespace = (ch == " " || ch == "\t")
				idxInRemainder = nextIdx
			}
			let nextCleanLine: String? = (lineIdx + 1 < lines.count)
				? (lines[lineIdx + 1].hasSuffix("\r") ? String(lines[lineIdx + 1].dropLast()) : lines[lineIdx + 1])
				: nil
			if nextCleanLine == nil || isSelfContainedQuotedEnvAssignmentLine(nextCleanLine!, quote: quote) {
				return (String(trimmedStart.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines), startLineIndex)
			}
			if isLikelyEnvAssignmentLine(nextCleanLine!) {
				sawInterveningAssignment = true
			}
			collected.append("\n")
			lineIdx += 1
			remainder = nextCleanLine![...]
		}
	}

	private static func isLikelyEnvAssignmentLine(_ line: String) -> Bool {
		let trimmed = line.trimmingCharacters(in: .whitespaces)
		guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return false }
		let body = trimmed.hasPrefix("export ")
			? String(trimmed.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
			: trimmed
		guard let eq = body.firstIndex(of: "=") else { return false }
		let key = body[..<eq].trimmingCharacters(in: .whitespaces)
		let afterEq = body[body.index(after: eq)...]
		guard !key.isEmpty, afterEq != "=" else { return false }
		guard let first = key.unicodeScalars.first,
			(first.value >= 0x41 && first.value <= 0x5A)
				|| (first.value >= 0x61 && first.value <= 0x7A)
				|| first.value == 0x5F
		else { return false }
		return key.unicodeScalars.allSatisfy { s in
			(s.value >= 0x41 && s.value <= 0x5A)
				|| (s.value >= 0x61 && s.value <= 0x7A)
				|| (s.value >= 0x30 && s.value <= 0x39)
				|| s.value == 0x5F
		}
	}

	private static func isSelfContainedQuotedEnvAssignmentLine(_ line: String, quote: Character) -> Bool {
		let trimmed = line.trimmingCharacters(in: .whitespaces)
		guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return false }
		let body = trimmed.hasPrefix("export ")
			? String(trimmed.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
			: trimmed
		guard let eq = body.firstIndex(of: "=") else { return false }
		let key = body[..<eq].trimmingCharacters(in: .whitespaces)
		let afterEq = body[body.index(after: eq)...].drop(while: { $0 == " " || $0 == "\t" })
		guard !key.isEmpty, afterEq.first == quote else { return false }
		guard let first = key.unicodeScalars.first,
			(first.value >= 0x41 && first.value <= 0x5A)
				|| (first.value >= 0x61 && first.value <= 0x7A)
				|| first.value == 0x5F
		else { return false }
		guard key.unicodeScalars.allSatisfy({ s in
			(s.value >= 0x41 && s.value <= 0x5A)
				|| (s.value >= 0x61 && s.value <= 0x7A)
				|| (s.value >= 0x30 && s.value <= 0x39)
				|| s.value == 0x5F
		}) else { return false }
		var escaped = false
		for ch in afterEq.dropFirst() {
			if escaped {
				escaped = false
				continue
			}
			if ch == "\\" && quote == "\"" {
				escaped = true
				continue
			}
			if ch == quote {
				return true
			}
		}
		return false
	}

	/// Applies the selected comment replacements atomically and returns a
	/// snapshot so Undo can verify no conflicting edits occurred.
	static func apply(_ matches: [EnvFileCleanupMatch]) throws -> EnvFileCleanupSnapshot {
		let grouped = Dictionary(grouping: matches, by: \.fileURL)
		var originals: [String: Data] = [:]
		var written: [String: Data] = [:]
		for (url, fileMatches) in grouped {
			let originalData = try Data(contentsOf: url)
			originals[url.path] = originalData
			guard let text = String(data: originalData, encoding: .utf8) else { continue }
			var lines = text.components(separatedBy: "\n")
			// Apply bottom-up so multi-line replacements do not shift earlier line numbers.
			for match in fileMatches.sorted(by: { $0.lineNumber > $1.lineNumber }) {
				let startIdx = match.lineNumber - 1
				let endIdx = match.endLineNumber - 1
				guard startIdx >= 0, endIdx >= startIdx, endIdx < lines.count,
					Array(lines[startIdx...endIdx]) == match.originalLines
				else {
					continue
				}
				let replacement = lines[endIdx].hasSuffix("\r")
					? match.replacementComment + "\r"
					: match.replacementComment
				lines.replaceSubrange(startIdx...endIdx, with: [replacement])
			}
			let updatedData = Data(lines.joined(separator: "\n").utf8)
			try updatedData.write(to: url, options: .atomic)
			written[url.path] = updatedData
		}
		return EnvFileCleanupSnapshot(originalContentsByPath: originals, writtenContentsByPath: written)
	}

	/// Restores original `.env*` contents only if each file still matches what
	/// `apply` wrote, preventing Undo from clobbering subsequent manual edits.
	static func undo(_ snapshot: EnvFileCleanupSnapshot) throws {
		for (path, expectedWritten) in snapshot.writtenContentsByPath {
			let url = URL(fileURLWithPath: path)
			let current = try Data(contentsOf: url)
			guard current == expectedWritten else {
				throw EnvFileCleanupError.modifiedSinceCleanup(url.lastPathComponent)
			}
		}
		for (path, data) in snapshot.originalContentsByPath {
			try data.write(to: URL(fileURLWithPath: path), options: .atomic)
		}
	}
}
