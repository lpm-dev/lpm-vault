import Darwin
import Foundation

/// Safe, preset-ID-only Through LPM conversion suggestion resolved from
/// `lpm.json` (`brokerSuggestions`) or inferred from schema rules and key name.
///
/// Trust boundary: repo suggestions may supply ONLY a built-in `presetId` and
/// an optional short sanitized `reason`. Hosts, placements, path policies, and
/// trust roots ALWAYS come strictly from Vault's built-in catalog.
struct BrokerConversionSuggestion: Equatable, Sendable {
	enum Source: String, Equatable, Sendable {
		case lpmJson = "from lpm.json"
		case inferredFromSchema = "suggested from schema"
	}

	let key: String
	let presetId: String
	let actionId: String?
	let actionTitle: String?
	let displayName: String
	let catalogHosts: [String]
	let placementsSummary: String
	let reason: String?
	let source: Source
}

enum BrokerSuggestions {
	static let maxReasonBytes = 240
	private static let maxConfigFileBytes = 1024 * 1024

	private struct CachedFolderSuggestions {
		let dev: dev_t
		let ino: ino_t
		let mtimeSec: Int
		let mtimeNsec: Int
		let size: off_t
		let suggestions: [String: BrokerConversionSuggestion]
	}

	private static let cacheLock = NSLock()
	private nonisolated(unsafe) static var folderCache: [String: CachedFolderSuggestions] = [:]

	static func parseFromConfigData(_ data: Data) -> [String: BrokerConversionSuggestion] {
		guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			let rawMap = root["brokerSuggestions"] as? [String: Any]
		else {
			return [:]
		}
		var out: [String: BrokerConversionSuggestion] = [:]
		for (key, value) in rawMap {
			guard EnvValidation.isValidVariableName(key),
				let entry = value as? [String: Any]
			else { continue }
			// Strict trust boundary: reject any entry carrying hosts, placements, pathPolicy, CA, or unknown fields.
			let allowedFields: Set<String> = ["presetId", "action", "reason"]
			guard Set(entry.keys).isSubset(of: allowedFields),
				let presetId = entry["presetId"] as? String
			else { continue }
			let actionId: String?
			if let rawAction = entry["action"] {
				guard let text = rawAction as? String,
					BrokerTaskCatalog.isKnownAction(text, forPresetId: presetId)
				else { continue }
				actionId = text
			} else {
				actionId = nil
			}
			let reason: String?
			if let rawReason = entry["reason"] {
				guard let text = rawReason as? String,
					text.utf8.count <= maxReasonBytes,
					isSafeReasonText(text)
				else { continue }
				reason = text.isEmpty ? nil : text
			} else {
				reason = nil
			}
			guard let built = buildSuggestion(
				key: key,
				presetId: presetId,
				actionId: actionId,
				reason: reason,
				source: .lpmJson
			) else {
				continue
			}
			out[key] = built
		}
		return out
	}

	/// Reads `lpm.json` via `O_NOFOLLOW` with a regular-file + size-cap check and
	/// caches parsed suggestions by file `(dev, ino, mtime, size)` so repeated
	/// lookups in SwiftUI inspectors avoid disk I/O and re-parsing.
	static func loadFromFolder(_ folder: String) -> [String: BrokerConversionSuggestion] {
		guard !folder.isEmpty else { return [:] }
		let path = (folder as NSString).appendingPathComponent("lpm.json")
		let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
		guard fd >= 0 else { return [:] }
		defer { Darwin.close(fd) }

		var st = stat()
		guard fstat(fd, &st) == 0,
			(st.st_mode & S_IFMT) == S_IFREG,
			st.st_size >= 0,
			st.st_size <= off_t(maxConfigFileBytes)
		else {
			return [:]
		}

		if let cached = cacheLock.withLock({ folderCache[folder] }),
			cached.dev == st.st_dev,
			cached.ino == st.st_ino,
			cached.mtimeSec == st.st_mtimespec.tv_sec,
			cached.mtimeNsec == st.st_mtimespec.tv_nsec,
			cached.size == st.st_size
		{
			return cached.suggestions
		}

		let expectedSize = Int(st.st_size)
		var data = Data()
		data.reserveCapacity(expectedSize)
		var buffer = [UInt8](repeating: 0, count: 16384)
		while true {
			let n = Darwin.read(fd, &buffer, buffer.count)
			if n < 0 {
				if errno == EINTR { continue }
				return [:]
			}
			if n == 0 { break }
			if data.count + n > maxConfigFileBytes { return [:] }
			data.append(buffer, count: n)
		}
		let parsed = parseFromConfigData(data)
		cacheLock.withLock {
			if folderCache.count >= 64 { folderCache.removeAll() }
			folderCache[folder] = CachedFolderSuggestions(
				dev: st.st_dev,
				ino: st.st_ino,
				mtimeSec: st.st_mtimespec.tv_sec,
				mtimeNsec: st.st_mtimespec.tv_nsec,
				size: st.st_size,
				suggestions: parsed
			)
		}
		return parsed
	}

	/// Resolves an explicit `lpm.json` suggestion first, or falls back to
	/// catalog inference from the key name and schema rule. Never suggests
	/// Through LPM for keys marked public/browser-visible.
	static func resolve(
		key: String,
		inFolder folder: String,
		schemaRule: ProjectEnvSchemaOverview.Rule?
	) -> BrokerConversionSuggestion? {
		if schemaRule?.isPublic == true { return nil }
		if let explicit = loadFromFolder(folder)[key] {
			return explicit
		}
		return inferFromCatalog(key: key, schemaRule: schemaRule)
	}

	static func inferFromCatalog(
		key: String,
		schemaRule: ProjectEnvSchemaOverview.Rule?
	) -> BrokerConversionSuggestion? {
		let upper = key.uppercased()
		let segments = Set(upper.split(separator: "_").map(String.init))
		// Never suggest Through LPM for explicitly public/browser-visible keys.
		if schemaRule?.isPublic == true { return nil }
		let candidatePresetId: String? = if upper.contains("CLOUDFLARE") && (segments.contains("TOKEN") || segments.contains("KEY")) {
			"cloudflare"
		} else if upper.contains("STRIPE")
			&& (segments.contains("SECRET") || segments.contains("KEY"))
			&& !upper.contains("PUBLISHABLE")
			&& !upper.contains("WEBHOOK")
		{
			"stripe"
		} else if upper.contains("OPENAI") && segments.contains("KEY") {
			"openai"
		} else if upper.contains("ANTHROPIC") && segments.contains("KEY") {
			"anthropic"
		} else if (upper.contains("GITHUB") || upper == "GH_TOKEN") && (segments.contains("TOKEN") || segments.contains("PAT")) {
			"github"
		} else if upper == "DATABASE_URL" || upper == "POSTGRES_URL" || upper == "POSTGRESQL_URL" {
			"postgresql"
		} else {
			nil
		}
		guard let candidatePresetId else { return nil }
		return buildSuggestion(key: key, presetId: candidatePresetId, actionId: nil, reason: nil, source: .inferredFromSchema)
	}

	private static func buildSuggestion(
		key: String,
		presetId: String,
		actionId: String?,
		reason: String?,
		source: BrokerConversionSuggestion.Source
	) -> BrokerConversionSuggestion? {
		if presetId == "postgresql" {
			let resolvedAction = actionId.map { BrokerTaskCatalog.action(id: $0, forProviderId: "postgresql") }
			return BrokerConversionSuggestion(
				key: key,
				presetId: "postgresql",
				actionId: resolvedAction?.id,
				actionTitle: resolvedAction?.title,
				displayName: "PostgreSQL",
				catalogHosts: ["Configured PostgreSQL host"],
				placementsSummary: "Local PostgreSQL broker proxy",
				reason: reason,
				source: source
			)
		}
		guard let preset = ApiKeyProviderCatalog.presets.first(where: { $0.id == presetId || $0.rustPresetId == presetId }) else {
			return nil
		}
		let resolvedAction = actionId.map { BrokerTaskCatalog.action(id: $0, forProviderId: preset.id) }
		let placements = preset.defaultPlacements.map { placement -> String in
			switch placement {
			case .authorizationBearer: "Authorization: Bearer"
			case .rawAuthorization: "Authorization"
			case .authorizationScheme(let scheme): "Authorization: \(scheme)"
			case .basicUsername: "HTTP Basic (username)"
			case .basicPassword: "HTTP Basic (password)"
			case .header(let name): "Header: \(name)"
			case .queryParam(let name, _): "Query: \(name)"
			case .websocketJsonField: "WebSocket JSON field"
			}
		}.joined(separator: ", ")
		return BrokerConversionSuggestion(
			key: key,
			presetId: preset.id,
			actionId: resolvedAction?.id,
			actionTitle: resolvedAction?.title,
			displayName: preset.displayName,
			catalogHosts: preset.defaultHosts,
			placementsSummary: placements,
			reason: reason,
			source: source
		)
	}

	private static func isSafeReasonText(_ text: String) -> Bool {
		text.unicodeScalars.allSatisfy { scalar in
			let v = scalar.value
			if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) { return false }
			if v == 0x00AD || v == 0x061C || (v >= 0x200B && v <= 0x200F)
				|| (v >= 0x2028 && v <= 0x202E) || (v >= 0x2060 && v <= 0x2069)
				|| v == 0xFEFF || (v >= 0xE0000 && v <= 0xE007F)
			{
				return false
			}
			return true
		}
	}
}
