import Foundation

/// Strictly parsed, navigation-only `lpm-vault://` deep link.
///
/// Accepts ONLY `lpm-vault://open?vault=<vaultId>&env=<env>&key=<key>` with
/// validated identifiers, zero filesystem paths, zero secrets, and zero extra
/// query parameters or actions.
enum VaultDeepLink {
	struct Target: Equatable, Hashable, Sendable {
		let vaultId: String
		let environment: String
		let key: String
	}

	static let defaultTTL: TimeInterval = 120

	static func parse(_ url: URL) -> Target? {
		guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
			return nil
		}
		guard components.scheme?.lowercased() == "lpm-vault",
			components.host?.lowercased() == "open",
			components.user == nil,
			components.password == nil,
			components.port == nil,
			components.fragment == nil,
			components.path.isEmpty || components.path == "/"
		else {
			return nil
		}
		guard let items = components.queryItems, items.count == 3 else {
			return nil
		}
		var seen: [String: String] = [:]
		for item in items {
			guard let value = item.value,
				["vault", "env", "key"].contains(item.name),
				seen[item.name] == nil
			else {
				return nil
			}
			seen[item.name] = value
		}
		guard let vaultId = seen["vault"],
			let environment = seen["env"],
			let key = seen["key"],
			isValidVaultID(vaultId),
			isValidEnvironmentName(environment),
			EnvValidation.isValidVariableName(key)
		else {
			return nil
		}
		return Target(vaultId: vaultId, environment: environment, key: key)
	}

	static func isValidVaultID(_ value: String) -> Bool {
		guard !value.isEmpty, value.utf8.count <= 128, value != ".", value != ".." else {
			return false
		}
		return value.utf8.allSatisfy { byte in
			(byte >= 0x30 && byte <= 0x39)
				|| (byte >= 0x41 && byte <= 0x5A)
				|| (byte >= 0x61 && byte <= 0x7A)
				|| byte == 0x2D || byte == 0x5F || byte == 0x2E
		}
	}

	static func isValidEnvironmentName(_ value: String) -> Bool {
		guard !value.isEmpty, value.utf8.count <= 64, value != ".", value != ".." else {
			return false
		}
		return value.utf8.allSatisfy { byte in
			(byte >= 0x30 && byte <= 0x39)
				|| (byte >= 0x41 && byte <= 0x5A)
				|| (byte >= 0x61 && byte <= 0x7A)
				|| byte == 0x2D || byte == 0x5F || byte == 0x2E
		}
	}
}

/// Latest-wins deferred deep-link buffer with TTL expiry so links arriving
/// while Vault is locked or while the user has unsaved edits/open sheets wait
/// safely instead of discarding edits or auto-revealing values.
struct VaultPendingDeepLinkBuffer: Equatable, Sendable {
	struct Entry: Equatable, Sendable {
		let target: VaultDeepLink.Target
		let receivedAt: Date
	}

	private(set) var pending: Entry?
	let ttl: TimeInterval

	init(ttl: TimeInterval = VaultDeepLink.defaultTTL) {
		self.ttl = ttl
	}

	@discardableResult
	mutating func enqueue(_ url: URL, now: Date = Date()) -> Bool {
		guard let target = VaultDeepLink.parse(url) else { return false }
		pending = Entry(target: target, receivedAt: now)
		return true
	}

	mutating func clear() {
		pending = nil
	}

	/// Consumes the pending target only when unlocked, no blocking UI is active,
	/// and the entry is still within `ttl`. Expired entries are cleared.
	mutating func consumeIfReady(
		isUnlocked: Bool,
		hasBlockingUI: Bool,
		now: Date = Date()
	) -> VaultDeepLink.Target? {
		guard let entry = pending else { return nil }
		if now.timeIntervalSince(entry.receivedAt) > ttl {
			pending = nil
			return nil
		}
		guard isUnlocked, !hasBlockingUI else {
			return nil
		}
		pending = nil
		return entry.target
	}
}

/// Key-level personal override presence on this Mac (names only; never values).
struct PersonalOverrideKeyPresence: Equatable, Sendable {
	var setKeys: Set<String> = []
	var unsetKeys: Set<String> = []
}

/// Effective "Stored on this Mac" breakdown for one key in one environment,
/// matching LPM's whole-environment `default` fallback and override rules.
enum PersonalOverridePresenceState: Equatable, Sendable {
	case loading
	case loaded([String: PersonalOverrideKeyPresence])
	case unavailable

	var presenceMap: [String: PersonalOverrideKeyPresence] {
		if case .loaded(let map) = self { return map }
		return [:]
	}

	var isUnavailable: Bool {
		if case .unavailable = self { return true }
		return false
	}
}

struct VaultStoredOnThisMacSummary: Equatable, Sendable {
	enum SetupStatus: String, Equatable, Sendable {
		case throughLPM = "Through LPM"
		case hidden = "Hidden"
		case `public` = "Public"
		case missing = "Missing value"
	}

	enum WinnerKind: Equatable, Sendable {
		case throughLPM(environment: String)
		case personalOverrideSet(environment: String)
		case personalOverrideUnset(environment: String)
		case vaultEnvironment(environment: String)
		case vaultDefaultFallback
		case schemaDefault
		case missing
	}

	let environment: String
	let setupStatus: SetupStatus
	let winner: WinnerKind
	let winnerLabel: String
	let fallbackNote: String?
	let overrideNote: String?
	let hasSchemaDefault: Bool

	static func build(
		key: String,
		environment: String,
		environments: [String: [String: String]],
		overrides: [String: PersonalOverrideKeyPresence],
		brokerBindings: [ProjectBindingsRecord.BindingRecord],
		isProtected: Bool,
		isExplicitlyPublic: Bool,
		isExplicitlyPublicInDefault: Bool? = nil,
		isSchemaSecret: Bool,
		hasSchemaDefault: Bool,
		overridesUnavailable: Bool = false,
		protectionUnavailable: Bool = false
	) -> VaultStoredOnThisMacSummary {
		let envSecrets = environments[environment] ?? [:]
		let defaultSecrets = environments["default"] ?? [:]
		let activeBindings = brokerBindings.filter {
			if case .disabled = $0.state { return false }
			return true
		}
		let hasOwnBindings = activeBindings.contains { $0.environment == environment }
		let hasOwnValues = !envSecrets.isEmpty || hasOwnBindings
		let usesDefaultFallback = environment != "default" && !hasOwnValues
		let envOverrides = overrides[environment] ?? PersonalOverrideKeyPresence()

		let directBroker = activeBindings.first { binding in
			binding.environment == environment && bindingMatchesKey(binding, key: key)
		}
		let fallbackBroker: ProjectBindingsRecord.BindingRecord? = (directBroker == nil && usesDefaultFallback)
			? activeBindings.first { binding in
				binding.environment == "default" && bindingMatchesKey(binding, key: key)
			}
			: nil
		let activeBroker = directBroker ?? fallbackBroker

		let winner: WinnerKind
		let winnerLabel: String
		var fallbackNote: String? = nil
		var overrideNote: String? = nil

		if let activeBroker {
			winner = .throughLPM(environment: activeBroker.environment)
			winnerLabel = "Through LPM (\(activeBroker.environment))"
			if activeBroker.environment != environment {
				fallbackNote = "Environment “\(environment)” has no stored values or bindings, so LPM falls back to “\(activeBroker.environment)” for the whole environment."
			}
		} else if envOverrides.setKeys.contains(key) {
			winner = .personalOverrideSet(environment: environment)
			winnerLabel = "Personal override on this Mac (\(environment))"
			overrideNote = "Your machine-local override replaces the project’s stored value for this key."
		} else if envOverrides.unsetKeys.contains(key) {
			winner = .personalOverrideUnset(environment: environment)
			winnerLabel = hasSchemaDefault ? "Personal override unset (falls back to schema default)" : "Unset by personal override on this Mac"
			overrideNote = "Personal override unset drops project and Vault values for this key; an inherited shell variable may still reach commands."
		} else if envSecrets[key] != nil {
			winner = .vaultEnvironment(environment: environment)
			winnerLabel = "Stored in \(environment)"
		} else if usesDefaultFallback, defaultSecrets[key] != nil {
			winner = .vaultDefaultFallback
			winnerLabel = "Inherited from default"
			fallbackNote = "Environment “\(environment)” has no stored values or bindings, so LPM falls back to “default” for the whole environment."
		} else if hasSchemaDefault {
			winner = .schemaDefault
			winnerLabel = "Schema default (lpm.json)"
		} else {
			winner = .missing
			winnerLabel = "Not set in \(environment)"
			if environment != "default" && hasOwnValues && defaultSecrets[key] != nil {
				fallbackNote = "“default” has a value, but “\(environment)” has its own stored values or bindings so LPM does not fall back to “default”."
			}
		}

		if overridesUnavailable && activeBroker == nil && overrideNote == nil {
			overrideNote = "Personal override status on this Mac could not be verified."
		}

		let effectiveIsExplicitlyPublic: Bool = if case .vaultDefaultFallback = winner {
			isExplicitlyPublicInDefault ?? isExplicitlyPublic
		} else {
			isExplicitlyPublic
		}
		let setupStatus: SetupStatus
		if activeBroker != nil {
			setupStatus = .throughLPM
		} else if case .missing = winner {
			setupStatus = .missing
		} else if case .personalOverrideUnset = winner, !hasSchemaDefault {
			setupStatus = .missing
		} else if protectionUnavailable {
			setupStatus = .hidden
		} else if isSchemaSecret || (isProtected && !effectiveIsExplicitlyPublic) {
			setupStatus = .hidden
		} else {
			setupStatus = .public
		}

		return VaultStoredOnThisMacSummary(
			environment: environment,
			setupStatus: setupStatus,
			winner: winner,
			winnerLabel: winnerLabel,
			fallbackNote: fallbackNote,
			overrideNote: overrideNote,
			hasSchemaDefault: hasSchemaDefault
		)
	}

	private static func bindingMatchesKey(_ binding: ProjectBindingsRecord.BindingRecord, key: String) -> Bool {
		if binding.key == key { return true }
		if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
			return discrete.allKeys.contains(key)
		}
		return false
	}
}
