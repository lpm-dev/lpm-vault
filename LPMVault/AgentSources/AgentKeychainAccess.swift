import Foundation
import LocalAuthentication
import Security

enum AgentKeychainGroup {
	static let teamID = "823S8YKMRW"
	static let broker = "\(teamID).dev.lpm.vault.broker"
	static let shared = "\(teamID).dev.lpm.vault.shared"
	static let brokerBaseService = "dev.lpm.vault.broker"
	static let sharedBaseService = "dev.lpm.vault"

	static let persistentStateAccount = "persistent-state"
	static let sessionLogAccount = "session-log"
	static let transactionMarkerAccount = "__vault_transaction_v3__"
	static let transactionStagePrefix = "__vault_transaction_stage_v3__:"
	static let companionMarkerPrefix = "__vault_features_v1__:"
	static let companionRecordPrefix = "__vault_companion_v1__:"
	static let approvalMarker = Data("lpm-cli-access:require-approval:v1".utf8)

	static func brokerService(credentialScope: String?) -> String {
		if let scope = credentialScope, !scope.isEmpty {
			return "\(brokerBaseService):\(scope)"
		}
		return brokerBaseService
	}

	static func sharedService(credentialScope: String?) -> String {
		if let scope = credentialScope, !scope.isEmpty {
			return "\(sharedBaseService):\(scope)"
		}
		return sharedBaseService
	}

	static func base64UrlVaultId(_ vaultId: String) -> String {
		Data(vaultId.utf8)
			.base64EncodedString()
			.replacingOccurrences(of: "+", with: "-")
			.replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: "=", with: "")
	}

	static func bindingsAccount(vaultId: String) -> String {
		"bindings:\(base64UrlVaultId(vaultId))"
	}

	static func credentialsAccount(vaultId: String) -> String {
		"credentials:\(base64UrlVaultId(vaultId))"
	}

	static func protectionAccount(vaultId: String) -> String {
		"protection:\(base64UrlVaultId(vaultId))"
	}

	static func sharedMarkerAccount(vaultId: String) -> String {
		"\(companionMarkerPrefix)\(base64UrlVaultId(vaultId))"
	}

	static func sharedRecordAccount(kind: String, vaultId: String) -> String {
		"\(companionRecordPrefix)\(kind):\(base64UrlVaultId(vaultId))"
	}
}

enum AgentKeychainAccessClass: String, Codable, Equatable, Sendable {
	case automatic
	case requireApproval = "require_approval"
	case contradictory
}

enum AgentWriteAccessIntent: String, Codable, Equatable, Sendable {
	case keepExisting = "keep_existing"
	case automatic
	case requireApproval = "require_approval"
}

enum AgentKeychainError: Error, Equatable, Sendable {
	case itemNotFound
	case macLocked
	case authFailed
	case accessDenied
	case osStatus(OSStatus)
	case invalidPayload(String)
}

struct AgentKeychainAttributes: Equatable, Sendable {
	let access: AgentKeychainAccessClass
	let mdatFingerprint: String
}

protocol AgentKeychainAccessing: Sendable {
	func readItem(
		group: String,
		service: String,
		account: String,
		authContext: LAContext?,
		nonInteractive: Bool
	) throws(AgentKeychainError) -> (data: AgentSecretBytes, access: AgentKeychainAccessClass, mdat: String)?

	func readAttributes(
		group: String,
		service: String,
		account: String,
		authContext: LAContext?
	) throws(AgentKeychainError) -> AgentKeychainAttributes?

	func listAccounts(
		group: String,
		service: String,
		matchingAccounts: Set<String>?,
		authContext: LAContext?
	) throws(AgentKeychainError) -> [(String, AgentKeychainAccessClass)]

	func writeItem(
		group: String,
		service: String,
		account: String,
		secret: AgentSecretBytes,
		accessIntent: AgentWriteAccessIntent,
		authContext: LAContext?,
		addOnly: Bool,
		updateOnly: Bool,
		defaultRequireApproval: Bool
	) throws(AgentKeychainError) -> Bool

	func deleteItem(
		group: String,
		service: String,
		account: String,
		authContext: LAContext?
	) throws(AgentKeychainError) -> Bool
}

/// Explicit-group Data Protection Keychain accessor for `LPM Vault Agent.app`.
/// Every `SecItem*` call names its exact `kSecAttrAccessGroup` (`.broker` or `.shared`).
final class AgentKeychainAccess: AgentKeychainAccessing, @unchecked Sendable {
	func readItem(
		group: String,
		service: String,
		account: String,
		authContext: LAContext?,
		nonInteractive: Bool
	) throws(AgentKeychainError) -> (data: AgentSecretBytes, access: AgentKeychainAccessClass, mdat: String)? {
		var query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrAccessGroup as String: group,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
			kSecAttrSynchronizable as String: kCFBooleanFalse!,
			kSecUseDataProtectionKeychain as String: true,
			kSecReturnData as String: true,
			kSecReturnAttributes as String: true,
		]
		var ownedContext: LAContext?
		if let authContext {
			query[kSecUseAuthenticationContext as String] = authContext
		} else {
			let ctx = Self.nonInteractiveContext()
			ownedContext = ctx
			query[kSecUseAuthenticationContext as String] = ctx
		}
		defer { ownedContext?.invalidate() }
		_ = nonInteractive

		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound {
			return nil
		}
		if status != errSecSuccess {
			throw mapStatus(status)
		}
		guard let dict = result as? [String: Any],
			let data = dict[kSecValueData as String] as? Data
		else {
			throw .invalidPayload("missing_keychain_data")
		}
		let secret = AgentSecretBytes(copying: data)
		let access = classifyAccess(attributes: dict)
		let mdat = formatMdat(attributes: dict)
		return (secret, access, mdat)
	}

	func readAttributes(
		group: String,
		service: String,
		account: String,
		authContext: LAContext? = nil
	) throws(AgentKeychainError) -> AgentKeychainAttributes? {
		let ownedContext: LAContext? = authContext == nil ? Self.nonInteractiveContext() : nil
		defer { ownedContext?.invalidate() }
		let ctx = authContext ?? ownedContext!
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrAccessGroup as String: group,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
			kSecAttrSynchronizable as String: kCFBooleanFalse!,
			kSecUseDataProtectionKeychain as String: true,
			kSecUseAuthenticationContext as String: ctx,
			kSecReturnAttributes as String: true,
		]
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound {
			return nil
		}
		if status != errSecSuccess {
			throw mapStatus(status)
		}
		guard let dict = result as? [String: Any] else {
			throw .invalidPayload("missing_keychain_attributes")
		}
		return AgentKeychainAttributes(
			access: classifyAccess(attributes: dict),
			mdatFingerprint: formatMdat(attributes: dict)
		)
	}

	func listAccounts(
		group: String,
		service: String,
		matchingAccounts: Set<String>? = nil,
		authContext: LAContext? = nil
	) throws(AgentKeychainError) -> [(String, AgentKeychainAccessClass)] {
		let ownedContext: LAContext? = authContext == nil ? Self.nonInteractiveContext() : nil
		defer { ownedContext?.invalidate() }
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrAccessGroup as String: group,
			kSecAttrService as String: service,
			kSecAttrSynchronizable as String: kCFBooleanFalse!,
			kSecUseDataProtectionKeychain as String: true,
			kSecUseAuthenticationContext as String: authContext ?? ownedContext!,
			kSecReturnAttributes as String: true,
			kSecMatchLimit as String: kSecMatchLimitAll,
		]
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound {
			return []
		}
		if status != errSecSuccess {
			throw mapStatus(status)
		}
		guard let dicts = result as? [[String: Any]] else {
			return []
		}
		var out: [(String, AgentKeychainAccessClass)] = []
		for dict in dicts {
			guard let account = dict[kSecAttrAccount as String] as? String else { continue }
			if let matchingAccounts, !matchingAccounts.contains(account) {
				continue
			}
			out.append((account, classifyAccess(attributes: dict)))
		}
		return out.sorted { $0.0 < $1.0 }
	}

	func writeItem(
		group: String,
		service: String,
		account: String,
		secret: AgentSecretBytes,
		accessIntent: AgentWriteAccessIntent,
		authContext: LAContext?,
		addOnly: Bool,
		updateOnly: Bool = false,
		defaultRequireApproval: Bool = true
	) throws(AgentKeychainError) -> Bool {
		let existingAttrs = try readAttributes(
			group: group,
			service: service,
			account: account,
			authContext: authContext
		)
		if addOnly && existingAttrs != nil {
			return false
		}
		if updateOnly && existingAttrs == nil {
			throw .itemNotFound
		}
		if existingAttrs?.access == .contradictory {
			throw .accessDenied
		}

		let desiredRequireApproval: Bool
		switch accessIntent {
		case .keepExisting:
			if let existingAttrs {
				desiredRequireApproval = (existingAttrs.access == .requireApproval)
			} else {
				desiredRequireApproval = defaultRequireApproval
			}
		case .automatic:
			desiredRequireApproval = false
		case .requireApproval:
			desiredRequireApproval = true
		}

		// Never allow weakening an existing requireApproval item or touching its
		// ACL via a delete-then-add race; use atomic SecItemUpdate in place.
		if let existingAttrs {
			if existingAttrs.access == .requireApproval && accessIntent == .automatic {
				throw .accessDenied
			}
			var dataCopy = secret.copiedData()
			defer { dataCopy.resetBytes(in: 0..<dataCopy.count) }

			var query: [String: Any] = [
				kSecClass as String: kSecClassGenericPassword,
				kSecAttrAccessGroup as String: group,
				kSecAttrService as String: service,
				kSecAttrAccount as String: account,
				kSecAttrSynchronizable as String: kCFBooleanFalse!,
				kSecUseDataProtectionKeychain as String: true,
			]
			let ownedContext: LAContext? = authContext == nil ? Self.nonInteractiveContext() : nil
			defer { ownedContext?.invalidate() }
			query[kSecUseAuthenticationContext as String] = authContext ?? ownedContext!

			var update: [String: Any] = [kSecValueData as String: dataCopy]
			if accessIntent != .keepExisting && (existingAttrs.access == .requireApproval) != desiredRequireApproval {
				let approvalAttrs = try Self.approvalAttributes(requireApproval: desiredRequireApproval)
				update.merge(approvalAttrs) { _, replacement in replacement }
			}
			let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
			if status != errSecSuccess {
				throw mapStatus(status)
			}
			return true
		}

		var dataCopy = secret.copiedData()
		defer { dataCopy.resetBytes(in: 0..<dataCopy.count) }

		let ownedContext: LAContext? = authContext == nil ? Self.nonInteractiveContext() : nil
		defer { ownedContext?.invalidate() }
		var attrs: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrAccessGroup as String: group,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
			kSecAttrSynchronizable as String: kCFBooleanFalse!,
			kSecUseDataProtectionKeychain as String: true,
			kSecValueData as String: dataCopy,
			kSecUseAuthenticationContext as String: authContext ?? ownedContext!,
		]
		let approvalAttrs = try Self.approvalAttributes(requireApproval: desiredRequireApproval)
		attrs.merge(approvalAttrs) { _, replacement in replacement }
		let status = SecItemAdd(attrs as CFDictionary, nil)
		if status != errSecSuccess {
			throw mapStatus(status)
		}
		return true
	}

	@discardableResult
	func deleteItem(
		group: String,
		service: String,
		account: String,
		authContext: LAContext?
	) throws(AgentKeychainError) -> Bool {
		var query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrAccessGroup as String: group,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
			kSecAttrSynchronizable as String: kCFBooleanFalse!,
			kSecUseDataProtectionKeychain as String: true,
		]
		let ownedContext: LAContext? = authContext == nil ? Self.nonInteractiveContext() : nil
		defer { ownedContext?.invalidate() }
		query[kSecUseAuthenticationContext as String] = authContext ?? ownedContext!
		let status = SecItemDelete(query as CFDictionary)
		if status == errSecItemNotFound {
			return false
		}
		if status != errSecSuccess {
			throw mapStatus(status)
		}
		return true
	}

	private static func nonInteractiveContext() -> LAContext {
		let ctx = LAContext()
		ctx.interactionNotAllowed = true
		return ctx
	}

	private static func approvalAttributes(requireApproval: Bool) throws(AgentKeychainError) -> [String: Any] {
		var cfError: Unmanaged<CFError>?
		let flags: SecAccessControlCreateFlags = requireApproval ? .userPresence : []
		guard let accessControl = SecAccessControlCreateWithFlags(
			nil,
			kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
			flags,
			&cfError
		) else {
			_ = cfError?.takeRetainedValue()
			throw .accessDenied
		}
		return [
			kSecAttrAccessControl as String: accessControl,
			kSecAttrGeneric as String: requireApproval ? AgentKeychainGroup.approvalMarker : Data(),
		]
	}

	func classifyAccess(attributes: [String: Any]) -> AgentKeychainAccessClass {
		if let accessible = attributes[kSecAttrAccessible as String] {
			guard let accessibleStr = accessible as? String,
				accessibleStr == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
			else {
				return .contradictory
			}
		}
		guard let genericValue = attributes[kSecAttrGeneric as String] else {
			return .automatic
		}
		guard let marker = genericValue as? Data else {
			return .contradictory
		}
		if marker.isEmpty {
			return .automatic
		}
		guard marker == AgentKeychainGroup.approvalMarker,
			let control = attributes[kSecAttrAccessControl as String],
			CFGetTypeID(control as CFTypeRef) == SecAccessControlGetTypeID()
		else {
			return .contradictory
		}
		return .requireApproval
	}

	private func formatMdat(attributes: [String: Any]) -> String {
		if let date = attributes[kSecAttrModificationDate as String] as? Date {
			return String(format: "%.6f", date.timeIntervalSince1970)
		}
		return "none"
	}

	private func mapStatus(_ status: OSStatus) -> AgentKeychainError {
		switch status {
		case errSecItemNotFound:
			return .itemNotFound
		case errSecInteractionNotAllowed:
			return .macLocked
		case errSecAuthFailed, errSecUserCanceled:
			return .authFailed
		case errSecMissingEntitlement:
			return .accessDenied
		default:
			return .osStatus(status)
		}
	}
}

/// Environment-class projection & cross-class taint computation for stored
/// values and personal-overrides blobs.
enum AgentBlobProjector {
	private static let settingWords: Set<String> = [
		"true", "false", "null", "development", "production", "staging", "test", "preview",
		"info", "debug", "warn", "error", "localhost", "127.0.0.1", "0.0.0.0", "::1",
	]

	static func classifyEnvironment(_ name: String, sensitiveEnvironments: Set<String>) -> String {
		if sensitiveEnvironments.contains(name) {
			return "production"
		}
		let lower = name.lowercased()
		if lower == "live" || lower == "prod" || lower == "production" {
			return "production"
		}
		return "development"
	}

	struct ProjectedResult: @unchecked Sendable {
		let data: AgentSecretBytes
		let projected: Bool
		let crossClassTaintedKeys: [[String]]
	}

	static func projectValuesBlob(
		raw: AgentSecretBytes,
		companionOverridesRaw: AgentSecretBytes? = nil,
		publicKeysByEnvironment: [String: Set<String>] = [:],
		sensitiveEnvironments: Set<String>,
		allowedClasses: Set<String>
	) -> ProjectedResult? {
		var rawData = raw.copiedData()
		defer { if !rawData.isEmpty { rawData.resetBytes(in: 0..<rawData.count) } }
		guard let root = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
			let environments = root["environments"] as? [String: Any]
		else {
			return nil
		}
		var kept: [String: Any] = [:]
		var excludedSecrets: [String] = []
		var omittedAny = false

		for (envName, envValue) in environments {
			let envClass = classifyEnvironment(envName, sensitiveEnvironments: sensitiveEnvironments)
			if allowedClasses.contains(envClass) {
				kept[envName] = envValue
			} else {
				omittedAny = true
				if let map = envValue as? [String: String] {
					let pubKeys = publicKeysByEnvironment[envName] ?? []
					for (k, val) in map where !pubKeys.contains(k) && isTaintingSecret(val) {
						excludedSecrets.append(val)
					}
				}
			}
		}

		if let companionOverridesRaw {
			let extra = extractExcludedOverrideSecrets(
				raw: companionOverridesRaw,
				publicKeysByEnvironment: publicKeysByEnvironment,
				sensitiveEnvironments: sensitiveEnvironments,
				allowedClasses: allowedClasses
			)
			excludedSecrets.append(contentsOf: extra)
		}

		if !omittedAny && excludedSecrets.isEmpty {
			return ProjectedResult(data: raw, projected: false, crossClassTaintedKeys: [])
		}

		var taintedSet = Set<String>()
		var tainted: [[String]] = []
		if !excludedSecrets.isEmpty {
			for (envName, envValue) in kept {
				guard let map = envValue as? [String: String] else { continue }
				for (key, val) in map where matchesAnyExcludedSecret(val, secrets: excludedSecrets) {
					let id = "\(envName)\0\(key)"
					if taintedSet.insert(id).inserted {
						tainted.append([envName, key])
					}
				}
			}
			tainted.sort { ($0[0], $0[1]) < ($1[0], $1[1]) }
		}

		if !omittedAny {
			return ProjectedResult(data: raw, projected: false, crossClassTaintedKeys: tainted)
		}

		let projectedRoot: [String: Any] = ["environments": kept]
		guard var encoded = try? JSONSerialization.data(withJSONObject: projectedRoot, options: [.sortedKeys]) else {
			return nil
		}
		defer { if !encoded.isEmpty { encoded.resetBytes(in: 0..<encoded.count) } }
		return ProjectedResult(
			data: AgentSecretBytes(copying: encoded),
			projected: true,
			crossClassTaintedKeys: tainted
		)
	}

	static func projectOverridesRecord(
		expectedVaultId: String,
		raw: AgentSecretBytes,
		companionValuesRaw: AgentSecretBytes? = nil,
		publicKeysByEnvironment: [String: Set<String>] = [:],
		sensitiveEnvironments: Set<String>,
		allowedClasses: Set<String>
	) -> ProjectedResult? {
		var rawData = raw.copiedData()
		defer { if !rawData.isEmpty { rawData.resetBytes(in: 0..<rawData.count) } }
		guard let root = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
			let schemaVersion = root["schemaVersion"] as? Int,
			(schemaVersion == 1 || schemaVersion == 2),
			let vaultId = root["vaultId"] as? String,
			vaultId == expectedVaultId,
			let environments = root["environments"] as? [String: Any]
		else {
			return nil
		}
		var kept: [String: Any] = [:]
		var excludedSecrets: [String] = []
		var omittedAny = false
		for (envName, envValue) in environments {
			let envClass = classifyEnvironment(envName, sensitiveEnvironments: sensitiveEnvironments)
			if allowedClasses.contains(envClass) {
				kept[envName] = envValue
			} else {
				omittedAny = true
				if let envObj = envValue as? [String: Any],
					let setMap = envObj["set"] as? [String: String]
				{
					let pubKeys = publicKeysByEnvironment[envName] ?? []
					for (k, val) in setMap where !pubKeys.contains(k) && isTaintingSecret(val) {
						excludedSecrets.append(val)
					}
				}
			}
		}

		if let companionValuesRaw {
			let extra = extractExcludedValueSecrets(
				raw: companionValuesRaw,
				publicKeysByEnvironment: publicKeysByEnvironment,
				sensitiveEnvironments: sensitiveEnvironments,
				allowedClasses: allowedClasses
			)
			excludedSecrets.append(contentsOf: extra)
		}

		var taintedSet = Set<String>()
		var tainted: [[String]] = []
		if !excludedSecrets.isEmpty {
			for (envName, envValue) in kept {
				guard let envObj = envValue as? [String: Any],
					let setMap = envObj["set"] as? [String: String]
				else { continue }
				for (key, val) in setMap where matchesAnyExcludedSecret(val, secrets: excludedSecrets) {
					let id = "\(envName)\0\(key)"
					if taintedSet.insert(id).inserted {
						tainted.append([envName, key])
					}
				}
			}
			tainted.sort { ($0[0], $0[1]) < ($1[0], $1[1]) }
		}

		if !omittedAny {
			return ProjectedResult(data: raw, projected: false, crossClassTaintedKeys: tainted)
		}
		let projectedRoot: [String: Any] = [
			"schemaVersion": schemaVersion,
			"vaultId": vaultId,
			"environments": kept,
		]
		guard var encoded = try? JSONSerialization.data(withJSONObject: projectedRoot, options: [.sortedKeys]) else {
			return nil
		}
		defer { if !encoded.isEmpty { encoded.resetBytes(in: 0..<encoded.count) } }
		return ProjectedResult(
			data: AgentSecretBytes(copying: encoded),
			projected: true,
			crossClassTaintedKeys: tainted
		)
	}

	private static func extractExcludedValueSecrets(
		raw: AgentSecretBytes,
		publicKeysByEnvironment: [String: Set<String>],
		sensitiveEnvironments: Set<String>,
		allowedClasses: Set<String>
	) -> [String] {
		var rawData = raw.copiedData()
		defer { if !rawData.isEmpty { rawData.resetBytes(in: 0..<rawData.count) } }
		guard let root = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
			let environments = root["environments"] as? [String: Any]
		else { return [] }
		var secrets: [String] = []
		for (envName, envValue) in environments {
			let envClass = classifyEnvironment(envName, sensitiveEnvironments: sensitiveEnvironments)
			guard !allowedClasses.contains(envClass), let map = envValue as? [String: String] else { continue }
			let pubKeys = publicKeysByEnvironment[envName] ?? []
			for (k, val) in map where !pubKeys.contains(k) && isTaintingSecret(val) {
				secrets.append(val)
			}
		}
		return secrets
	}

	private static func extractExcludedOverrideSecrets(
		raw: AgentSecretBytes,
		publicKeysByEnvironment: [String: Set<String>],
		sensitiveEnvironments: Set<String>,
		allowedClasses: Set<String>
	) -> [String] {
		var rawData = raw.copiedData()
		defer { if !rawData.isEmpty { rawData.resetBytes(in: 0..<rawData.count) } }
		guard let root = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
			let environments = root["environments"] as? [String: Any]
		else { return [] }
		var secrets: [String] = []
		for (envName, envValue) in environments {
			let envClass = classifyEnvironment(envName, sensitiveEnvironments: sensitiveEnvironments)
			guard !allowedClasses.contains(envClass),
				let envObj = envValue as? [String: Any],
				let setMap = envObj["set"] as? [String: String]
			else { continue }
			let pubKeys = publicKeysByEnvironment[envName] ?? []
			for (k, val) in setMap where !pubKeys.contains(k) && isTaintingSecret(val) {
				secrets.append(val)
			}
		}
		return secrets
	}

	private static func isTaintingSecret(_ value: String) -> Bool {
		let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
		guard trimmed.utf8.count >= 4 else { return false }
		if settingWords.contains(trimmed.lowercased()) { return false }
		if trimmed.count <= 6, trimmed.allSatisfy(\.isASCII), Int(trimmed) != nil {
			return false
		}
		return true
	}

	private static let urlUnreservedCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

	/// Decodes valid `%XX` hex triplets leniently (case-insensitive) while leaving
	/// stray `%` literals intact, so mixed strings like `100% pass%2fword` still match.
	private static func lenientPercentDecode(_ raw: String) -> String {
		guard raw.contains("%") else { return raw }
		let bytes = Array(raw.utf8)
		var out: [UInt8] = []
		out.reserveCapacity(bytes.count)
		var i = 0
		while i < bytes.count {
			if bytes[i] == 0x25, i + 2 < bytes.count,
				let hi = hexNibble(bytes[i + 1]),
				let lo = hexNibble(bytes[i + 2])
			{
				out.append((hi << 4) | lo)
				i += 3
			} else {
				out.append(bytes[i])
				i += 1
			}
		}
		return String(decoding: out, as: UTF8.self)
	}

	private static func hexNibble(_ byte: UInt8) -> UInt8? {
		switch byte {
		case 0x30...0x39: return byte - 0x30
		case 0x41...0x46: return byte - 0x41 + 10
		case 0x61...0x66: return byte - 0x61 + 10
		default: return nil
		}
	}

	/// Uppercases only the two hex digits of valid `%XX` escapes while preserving
	/// the exact case of all literal characters.
	private static func normalizePercentEscapesUppercase(_ raw: String) -> String {
		guard raw.contains("%") else { return raw }
		let bytes = Array(raw.utf8)
		var out: [UInt8] = []
		out.reserveCapacity(bytes.count)
		var i = 0
		while i < bytes.count {
			if bytes[i] == 0x25, i + 2 < bytes.count,
				hexNibble(bytes[i + 1]) != nil,
				hexNibble(bytes[i + 2]) != nil
			{
				out.append(0x25)
				out.append(asciiUppercaseHex(bytes[i + 1]))
				out.append(asciiUppercaseHex(bytes[i + 2]))
				i += 3
			} else {
				out.append(bytes[i])
				i += 1
			}
		}
		return String(decoding: out, as: UTF8.self)
	}

	private static func asciiUppercaseHex(_ byte: UInt8) -> UInt8 {
		(byte >= 0x61 && byte <= 0x66) ? (byte - 0x20) : byte
	}

	private static func matchesAnyExcludedSecret(_ candidate: String, secrets: [String]) -> Bool {
		let candidateDecoded = lenientPercentDecode(candidate)
		let candidateNormalizedEscapes = candidate.contains("%") ? normalizePercentEscapesUppercase(candidate) : nil
		for secret in secrets {
			if matchesSingleSecret(candidate, secret: secret) {
				return true
			}
			if candidateDecoded != candidate, matchesSingleSecret(candidateDecoded, secret: secret) {
				return true
			}
			if let candidateNormalizedEscapes,
				let encoded = secret.addingPercentEncoding(withAllowedCharacters: urlUnreservedCharacters),
				encoded != secret,
				matchesSingleSecret(candidateNormalizedEscapes, secret: encoded)
			{
				return true
			}
		}
		return false
	}

	private static func matchesSingleSecret(_ candidate: String, secret: String) -> Bool {
		if secret.utf8.count <= 8 {
			return containsAtWordBoundary(haystack: candidate, needle: secret)
		}
		return candidate.contains(secret)
	}

	private static func containsAtWordBoundary(haystack: String, needle: String) -> Bool {
		var searchStart = haystack.startIndex
		while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
			let leftOk: Bool = {
				guard range.lowerBound > haystack.startIndex else { return true }
				let prev = haystack[haystack.index(before: range.lowerBound)]
				return !(prev.isLetter || prev.isNumber || prev == "_")
			}()
			let rightOk: Bool = {
				guard range.upperBound < haystack.endIndex else { return true }
				let next = haystack[range.upperBound]
				return !(next.isLetter || next.isNumber || next == "_")
			}()
			if leftOk && rightOk {
				return true
			}
			searchStart = haystack.index(after: range.lowerBound)
		}
		return false
	}
}
