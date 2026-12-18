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
	let displayName: String
	let catalogHosts: [String]
	let placementsSummary: String
	let reason: String?
	let source: Source
}

enum BrokerSuggestions {
	static let maxReasonBytes = 240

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
			let allowedFields: Set<String> = ["presetId", "reason"]
			guard Set(entry.keys).isSubset(of: allowedFields),
				let presetId = entry["presetId"] as? String
			else { continue }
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
			guard let built = buildSuggestion(key: key, presetId: presetId, reason: reason, source: .lpmJson) else {
				continue
			}
			out[key] = built
		}
		return out
	}

	static func loadFromFolder(_ folder: String) -> [String: BrokerConversionSuggestion] {
		guard !folder.isEmpty else { return [:] }
		let url = URL(fileURLWithPath: folder).appendingPathComponent("lpm.json")
		guard let data = try? Data(contentsOf: url) else { return [:] }
		return parseFromConfigData(data)
	}

	/// Resolves an explicit `lpm.json` suggestion first, or falls back to
	/// catalog inference from the key name and schema rule.
	static func resolve(
		key: String,
		inFolder folder: String,
		schemaRule: ProjectEnvSchemaOverview.Rule?
	) -> BrokerConversionSuggestion? {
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
		// Never suggest Through LPM for explicitly public/browser-visible keys.
		if schemaRule?.isPublic == true { return nil }
		let candidatePresetId: String? = if upper.contains("CLOUDFLARE") && (upper.contains("TOKEN") || upper.contains("KEY")) {
			"cloudflare"
		} else if upper.contains("STRIPE") && (upper.contains("SECRET") || upper.contains("KEY")) && !upper.contains("PUBLISHABLE") {
			"stripe"
		} else if upper.contains("OPENAI") && upper.contains("KEY") {
			"openai"
		} else if upper.contains("ANTHROPIC") && upper.contains("KEY") {
			"anthropic"
		} else if (upper.contains("GITHUB") || upper == "GH_TOKEN") && (upper.contains("TOKEN") || upper.contains("PAT")) {
			"github"
		} else if upper == "DATABASE_URL" || upper == "POSTGRES_URL" || upper == "POSTGRESQL_URL" {
			"postgresql"
		} else {
			nil
		}
		guard let candidatePresetId else { return nil }
		return buildSuggestion(key: key, presetId: candidatePresetId, reason: nil, source: .inferredFromSchema)
	}

	private static func buildSuggestion(
		key: String,
		presetId: String,
		reason: String?,
		source: BrokerConversionSuggestion.Source
	) -> BrokerConversionSuggestion? {
		if presetId == "postgresql" {
			return BrokerConversionSuggestion(
				key: key,
				presetId: "postgresql",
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
