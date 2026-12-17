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
		let upper = key.uppercased()
		for prefix in caseInsensitivePublicPrefixes where upper.hasPrefix(prefix) {
			return true
		}
		return false
	}

	static func isSettingShaped(_ value: String) -> Bool {
		let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return false }
		if settingWords.contains(trimmed.lowercased()) { return true }
		if trimmed.count <= 6, trimmed.allSatisfy(\.isASCII), Int(trimmed) != nil {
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
				result.append(.init(key: key, environment: environment, reason: "Marked public in lpm.json", suggestedPublic: true))
			} else if isSettingShaped(value) {
				result.append(.init(key: key, environment: environment, reason: "Setting-shaped value (\(value))", suggestedPublic: true))
			}
		}
		return result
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
	let keptParameters: [String: String]
	let droppedDriverParameters: [String]
	let isSuperuserRole: Bool
	let ambiguousCharacters: [String]
	let neonEndpointId: String?

	enum RawForm: String, Equatable, Sendable {
		case uri
		case keywordValue
		case jdbc
	}

	var hiddenDisplayForm: String {
		let hostPart = host.contains(":") ? "[\(host)]" : host
		var base = "postgresql://\(username):[hidden]@\(hostPart):\(port)/\(database)"
		let approved = ["sslmode", "pgbouncer", "schema", "connection_limit", "application_name", "connect_timeout"]
		var parts: [String] = []
		var hadOther = false
		if let sslmode { parts.append("sslmode=\(sslmode)") }
		for (k, v) in keptParameters.sorted(by: { $0.key < $1.key }) {
			if k == "sslmode" { continue }
			if approved.contains(k) {
				parts.append("\(k)=\(v)")
			} else {
				hadOther = true
			}
		}
		if hadOther || !droppedDriverParameters.isEmpty {
			parts.append("…")
		}
		if !parts.isEmpty {
			base += "?" + parts.joined(separator: "&")
		}
		return base
	}

	var targetLabel: String {
		"\(host):\(port)"
	}

	var credentialGroupKey: String {
		if provider == .supabase, let projectRef = supabaseProjectRef {
			return "supabase:\(projectRef):\(username)"
		}
		return "\(host.lowercased()):\(username)"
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
}

enum PostgresCredentialParser {
	private static let superuserNames: Set<String> = ["postgres", "neondb_owner", "supabase_admin", "rdsadmin", "root"]
	private static let knownDriverOnlyParams: Set<String> = ["schema", "connection_limit", "pool_timeout", "pgbouncer", "statement_cache_size"]
	private static let ambiguousSymbols: [Character] = ["@", "#", "/", "%"]

	static func parse(_ raw: String) -> ParsedPostgresCredential? {
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return nil }

		if trimmed.hasPrefix("jdbc:postgresql://") || trimmed.hasPrefix("jdbc:postgres://") {
			let stripped = String(trimmed.dropFirst("jdbc:".count))
			return parseURI(stripped, form: .jdbc)
		}
		if trimmed.hasPrefix("postgresql://") || trimmed.hasPrefix("postgres://") {
			return parseURI(trimmed, form: .uri)
		}
		if trimmed.contains("host=") && trimmed.contains("password=") {
			return parseKeywordValue(trimmed)
		}
		return nil
	}

	/// Finds all keys in `values` that belong to the same credential group
	/// (for example `DATABASE_URL` + `DIRECT_URL`, or separate `DB_HOST`/`DB_PASSWORD`).
	static func findCredentialGroupAliases(
		primaryKey: String,
		primary: ParsedPostgresCredential,
		values: [String: String]
	) -> [String] {
		var aliases: [String] = [primaryKey]
		for (key, value) in values.sorted(by: { $0.key < $1.key }) where key != primaryKey {
			if let other = parse(value),
				other.password == primary.password,
				other.credentialGroupKey == primary.credentialGroupKey
			{
				aliases.append(key)
			}
		}
		// Detect companion separate host/user/password env vars matching the same password.
		if let pwKey = values.first(where: { $0.key != primaryKey && $0.key.uppercased().hasSuffix("_PASSWORD") && $0.value == primary.password })?.key {
			if !aliases.contains(pwKey) { aliases.append(pwKey) }
		}
		return aliases
	}

	private static func parseURI(_ raw: String, form: ParsedPostgresCredential.RawForm) -> ParsedPostgresCredential? {
		guard let schemeRange = raw.range(of: "://") else { return nil }
		let afterScheme = String(raw[schemeRange.upperBound...])

		let querySplit = afterScheme.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
		let authorityAndPath = String(querySplit[0])
		let queryString = querySplit.count > 1 ? String(querySplit[1]) : ""

		// Split authority and path at first `/` after the last `@` (so raw `/` inside password is flagged).
		let lastAt = authorityAndPath.lastIndex(of: "@")
		let pathSearchStart = lastAt.map { authorityAndPath.index(after: $0) } ?? authorityAndPath.startIndex
		let pathSlash = authorityAndPath[pathSearchStart...].firstIndex(of: "/")

		let authority = pathSlash.map { String(authorityAndPath[..<$0]) } ?? authorityAndPath
		let rawDb = pathSlash.map { String(authorityAndPath[authorityAndPath.index(after: $0)...]) } ?? "postgres"
		let database = percentDecode(rawDb).isEmpty ? "postgres" : percentDecode(rawDb)

		guard let atIndex = authority.lastIndex(of: "@") else { return nil }
		let userInfo = String(authority[..<atIndex])
		let hostPort = String(authority[authority.index(after: atIndex)...])
		guard !hostPort.isEmpty else { return nil }

		let userParts = userInfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
		guard userParts.count == 2 else { return nil }
		let rawUser = String(userParts[0])
		let rawPassword = String(userParts[1])
		let username = percentDecode(rawUser)
		let password = percentDecode(rawPassword)
		guard !username.isEmpty, !password.isEmpty else { return nil }

		var ambiguous: [String] = []
		for ch in ambiguousSymbols {
			if rawPassword.contains(ch) {
				if ch == "%" {
					// Percent is only ambiguous if not a valid %XX hex sequence.
					if hasUnescapedPercent(rawPassword) { ambiguous.append("%") }
				} else {
					ambiguous.append(String(ch))
				}
			}
		}

		let (host, port) = parseHostPort(hostPort)
		guard !host.isEmpty else { return nil }

		var params: [String: String] = [:]
		if !queryString.isEmpty {
			for pair in queryString.split(separator: "&") {
				let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
				let k = percentDecode(String(kv[0]))
				let v = kv.count > 1 ? percentDecode(String(kv[1])) : ""
				if !k.isEmpty { params[k] = v }
			}
		}

		return buildCredential(
			form: form,
			host: host,
			port: port,
			username: username,
			password: password,
			database: database,
			params: params,
			ambiguous: ambiguous
		)
	}

	private static func parseKeywordValue(_ raw: String) -> ParsedPostgresCredential? {
		var map: [String: String] = [:]
		var idx = raw.startIndex
		while idx < raw.endIndex {
			while idx < raw.endIndex, raw[idx].isWhitespace { idx = raw.index(after: idx) }
			guard idx < raw.endIndex else { break }
			guard let eq = raw[idx...].firstIndex(of: "=") else { break }
			let key = String(raw[idx..<eq]).trimmingCharacters(in: .whitespaces)
			idx = raw.index(after: eq)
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
		guard let host = map["host"], !host.isEmpty,
			let user = map["user"], !user.isEmpty,
			let password = map["password"], !password.isEmpty
		else {
			return nil
		}
		let port = map["port"].flatMap(UInt16.init) ?? 5432
		let db = map["dbname"] ?? "postgres"
		var params = map
		for k in ["host", "port", "user", "password", "dbname"] { params.removeValue(forKey: k) }
		return buildCredential(
			form: .keywordValue,
			host: host,
			port: port,
			username: user,
			password: password,
			database: db,
			params: params,
			ambiguous: []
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
		ambiguous: [String]
	) -> ParsedPostgresCredential {
		let lowerHost = host.lowercased()
		let provider: ProjectBindingsRecord.PgProvider
		let trust: ProjectBindingsRecord.PgUpstreamTrust
		let mode: ProjectBindingsRecord.PgConnectionMode

		if lowerHost.hasSuffix(".supabase.co") || lowerHost.hasSuffix(".pooler.supabase.com") {
			provider = .supabase
			trust = .providerPreset(preset: .supabaseRoot2021)
			mode = (port == 6543 || params["pgbouncer"] == "true") ? .transactionPooler : (lowerHost.contains("pooler") ? .sessionPooler : .direct)
		} else if lowerHost.hasSuffix(".neon.tech") {
			provider = .neon
			trust = .bundledRoots
			mode = lowerHost.contains("-pooler.") ? .transactionPooler : .direct
		} else if lowerHost == "localhost" || lowerHost == "127.0.0.1" || lowerHost == "::1" {
			provider = .local
			trust = .bundledRoots
			mode = .direct
		} else {
			provider = .generic
			trust = .bundledRoots
			mode = (params["pgbouncer"] == "true") ? .transactionPooler : .direct
		}

		let neonEndpoint: String? = params["options"].flatMap { opt in
			guard let range = opt.range(of: "endpoint=") else { return nil }
			return String(opt[range.upperBound...]).split(separator: " ").first.map(String.init)
		}

		let dropped = params.keys.filter { knownDriverOnlyParams.contains($0) }.sorted()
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
			sslmode: params["sslmode"],
			keptParameters: params,
			droppedDriverParameters: dropped,
			isSuperuserRole: isSuperuser,
			ambiguousCharacters: ambiguous,
			neonEndpointId: neonEndpoint
		)
	}

	private static func parseHostPort(_ authority: String) -> (String, UInt16) {
		if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
			let host = String(authority[authority.index(after: authority.startIndex)..<close])
			let rest = authority[authority.index(after: close)...]
			if rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()) {
				return (host, port)
			}
			return (host, 5432)
		}
		if let colon = authority.lastIndex(of: ":"), let port = UInt16(authority[authority.index(after: colon)...]) {
			return (String(authority[..<colon]), port)
		}
		return (authority, 5432)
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
	let displayName: String
	let defaultHosts: [String]
	let placeholderPrefix: String
	let isAdminClass: Bool
	let warning: String?
	let recommendedInProcess: Bool
}

enum ApiKeyProviderCatalog {
	static let presets: [ApiKeyProviderPreset] = [
		.init(id: "stripe", displayName: "Stripe", defaultHosts: ["api.stripe.com"], placeholderPrefix: "sk_live_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "openai", displayName: "OpenAI", defaultHosts: ["api.openai.com"], placeholderPrefix: "sk-proj-lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "openai-admin", displayName: "OpenAI Admin", defaultHosts: ["api.openai.com"], placeholderPrefix: "sk-admin-lpm", isAdminClass: true, warning: "Admin-class keys run in strict allowlist mode.", recommendedInProcess: false),
		.init(id: "anthropic", displayName: "Anthropic", defaultHosts: ["api.anthropic.com"], placeholderPrefix: "sk-ant-api03-lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "anthropic-admin", displayName: "Anthropic Admin", defaultHosts: ["api.anthropic.com"], placeholderPrefix: "sk-ant-admin01-lpm", isAdminClass: true, warning: "Admin-class keys run in strict allowlist mode.", recommendedInProcess: false),
		.init(id: "supabase-secret", displayName: "Supabase Secret Key", defaultHosts: ["*.supabase.co"], placeholderPrefix: "sb_secret_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "supabase-legacy", displayName: "Supabase Legacy service_role", defaultHosts: ["*.supabase.co"], placeholderPrefix: "eyJhbGciOiJIUzI1NiJ9.lpm", isAdminClass: false, warning: "Legacy service_role keys can be read back from SQL via request.headers. Switch to sb_secret_ keys for stronger isolation.", recommendedInProcess: false),
		.init(id: "github", displayName: "GitHub", defaultHosts: ["api.github.com"], placeholderPrefix: "ghp_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "vercel", displayName: "Vercel", defaultHosts: ["api.vercel.com"], placeholderPrefix: "vcp_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "cloudflare", displayName: "Cloudflare", defaultHosts: ["api.cloudflare.com"], placeholderPrefix: "cf_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "twilio", displayName: "Twilio API Key", defaultHosts: ["api.twilio.com"], placeholderPrefix: "SKlpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "sendgrid", displayName: "SendGrid", defaultHosts: ["api.sendgrid.com"], placeholderPrefix: "SG.lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "resend", displayName: "Resend", defaultHosts: ["api.resend.com"], placeholderPrefix: "re_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "postmark", displayName: "Postmark", defaultHosts: ["api.postmarkapp.com"], placeholderPrefix: "pm_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "mailgun", displayName: "Mailgun", defaultHosts: ["api.mailgun.net", "api.eu.mailgun.net"], placeholderPrefix: "key-lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "upstash", displayName: "Upstash REST", defaultHosts: ["*.upstash.io"], placeholderPrefix: "AXlpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "turso", displayName: "Turso HTTP", defaultHosts: ["*.turso.io"], placeholderPrefix: "turso_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "algolia", displayName: "Algolia", defaultHosts: ["*.algolia.net", "*.algolianet.com"], placeholderPrefix: "alg_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "sentry", displayName: "Sentry", defaultHosts: ["sentry.io", "*.ingest.sentry.io"], placeholderPrefix: "sntrys_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
		.init(id: "prisma-accelerate", displayName: "Prisma Accelerate", defaultHosts: ["accelerate.prisma-data.net"], placeholderPrefix: "prisma_lpm", isAdminClass: false, warning: nil, recommendedInProcess: false),
	]

	static func detect(keyName: String, value: String) -> ApiKeyProviderPreset? {
		let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
		let upperKey = keyName.uppercased()

		// Kept-in-process secrets: webhook signing secrets, Supabase sbp_, private PEM keys.
		if trimmed.hasPrefix("whsec_") || upperKey.contains("WEBHOOK_SECRET") {
			return ApiKeyProviderPreset(
				id: "webhook-signing",
				displayName: "Webhook Signing Secret",
				defaultHosts: [],
				placeholderPrefix: "",
				isAdminClass: false,
				warning: "Webhook signing secrets must verify signatures inside your app. Keep this key in-process (Hidden).",
				recommendedInProcess: true
			)
		}
		if trimmed.hasPrefix("sbp_") {
			return ApiKeyProviderPreset(
				id: "supabase-access-token",
				displayName: "Supabase Access Token",
				defaultHosts: ["api.supabase.com"],
				placeholderPrefix: "",
				isAdminClass: true,
				warning: "Supabase CLI is Go-based and uses sbp_ tokens directly. Keep this key in-process (Hidden).",
				recommendedInProcess: true
			)
		}

		if trimmed.hasPrefix("sk_live_") || trimmed.hasPrefix("sk_test_") || trimmed.hasPrefix("rk_live_") || trimmed.hasPrefix("rk_test_") {
			return presets.first { $0.id == "stripe" }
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
		if trimmed.hasPrefix("sk-proj-") || trimmed.hasPrefix("sk-") && upperKey.contains("OPENAI") {
			return presets.first { $0.id == "openai" }
		}
		if trimmed.hasPrefix("sb_secret_") {
			return presets.first { $0.id == "supabase-secret" }
		}
		if upperKey.contains("SUPABASE") && upperKey.contains("SERVICE_ROLE") {
			return presets.first { $0.id == "supabase-legacy" }
		}
		if trimmed.hasPrefix("ghp_") || trimmed.hasPrefix("github_pat_") || trimmed.hasPrefix("gho_") {
			return presets.first { $0.id == "github" }
		}
		if trimmed.hasPrefix("SG.") {
			return presets.first { $0.id == "sendgrid" }
		}
		if trimmed.hasPrefix("re_") && upperKey.contains("RESEND") {
			return presets.first { $0.id == "resend" }
		}
		if trimmed.hasPrefix("sntrys_") || trimmed.hasPrefix("sntryu_") {
			return presets.first { $0.id == "sentry" }
		}
		if upperKey.contains("VERCEL") { return presets.first { $0.id == "vercel" } }
		if upperKey.contains("CLOUDFLARE") { return presets.first { $0.id == "cloudflare" } }
		if upperKey.contains("TWILIO") { return presets.first { $0.id == "twilio" } }
		if upperKey.contains("POSTMARK") { return presets.first { $0.id == "postmark" } }
		if upperKey.contains("MAILGUN") { return presets.first { $0.id == "mailgun" } }
		if upperKey.contains("UPSTASH") { return presets.first { $0.id == "upstash" } }
		if upperKey.contains("TURSO") { return presets.first { $0.id == "turso" } }
		if upperKey.contains("ALGOLIA") { return presets.first { $0.id == "algolia" } }
		if upperKey.contains("PRISMA") && trimmed.hasPrefix("prisma://") { return presets.first { $0.id == "prisma-accelerate" } }
		return nil
	}
}

// MARK: - `.env*` Raw-Copy Comment Cleanup

struct EnvFileCleanupMatch: Identifiable, Equatable, Sendable {
	let fileURL: URL
	let lineNumber: Int
	let key: String
	let originalLine: String
	let replacementComment: String

	var id: String { "\(fileURL.path):\(lineNumber):\(key)" }
}

struct EnvFileCleanupSnapshot: Equatable, Sendable {
	let originalContentsByPath: [String: Data]
}

enum EnvFileCommentCleaner {
	/// Scans `.env*` files in `projectFolder` for live assignments holding any
	/// of `keysAndHiddenForms`, returning reviewed comment replacements that
	/// NEVER write a live `[hidden]` assignment.
	static func scan(
		projectFolder: URL,
		keysAndHiddenForms: [String: String]
	) -> [EnvFileCleanupMatch] {
		guard !keysAndHiddenForms.isEmpty,
			let entries = try? FileManager.default.contentsOfDirectory(
				at: projectFolder,
				includingPropertiesForKeys: [.isRegularFileKey],
				options: []
			)
		else {
			return []
		}
		let envFiles = entries
			.filter { url in
				let name = url.lastPathComponent
				return name == ".env" || name.hasPrefix(".env.")
			}
			.sorted { $0.lastPathComponent < $1.lastPathComponent }

		var matches: [EnvFileCleanupMatch] = []
		for fileURL in envFiles {
			guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
			let lines = content.components(separatedBy: "\n")
			for (idx, line) in lines.enumerated() {
				let trimmed = line.trimmingCharacters(in: .whitespaces)
				guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
				let withoutExport = trimmed.hasPrefix("export ") ? String(trimmed.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces) : trimmed
				guard let eq = withoutExport.firstIndex(of: "=") else { continue }
				let key = String(withoutExport[..<eq]).trimmingCharacters(in: .whitespaces)
				if let hiddenForm = keysAndHiddenForms[key] {
					matches.append(
						EnvFileCleanupMatch(
							fileURL: fileURL,
							lineNumber: idx + 1,
							key: key,
							originalLine: line,
							replacementComment: "# \(key) is hidden by LPM Vault: \(hiddenForm)"
						)
					)
				}
			}
		}
		return matches
	}

	/// Applies the selected comment replacements atomically and returns a
	/// snapshot so the edit can be undone cleanly.
	static func apply(_ matches: [EnvFileCleanupMatch]) throws -> EnvFileCleanupSnapshot {
		let grouped = Dictionary(grouping: matches, by: \.fileURL)
		var originals: [String: Data] = [:]
		for (url, fileMatches) in grouped {
			let originalData = try Data(contentsOf: url)
			originals[url.path] = originalData
			guard let text = String(data: originalData, encoding: .utf8) else { continue }
			var lines = text.components(separatedBy: "\n")
			for match in fileMatches {
				let lineIdx = match.lineNumber - 1
				if lineIdx >= 0, lineIdx < lines.count, lines[lineIdx] == match.originalLine {
					lines[lineIdx] = match.replacementComment
				}
			}
			let updated = lines.joined(separator: "\n")
			try Data(updated.utf8).write(to: url, options: .atomic)
		}
		return EnvFileCleanupSnapshot(originalContentsByPath: originals)
	}

	static func undo(_ snapshot: EnvFileCleanupSnapshot) throws {
		for (path, data) in snapshot.originalContentsByPath {
			try data.write(to: URL(fileURLWithPath: path), options: .atomic)
		}
	}
}
