import Foundation

/// Built-in task-first catalog for "Send through LPM" setup.
///
/// Each provider exposes one or more concrete tasks ("what the agent should be
/// able to do") that supply Vault-owned technical settings (hosts, placements,
/// path rules, and HTTP method allow-lists) while asking the user only for
/// service-specific scope inputs such as a Cloudflare Zone ID or PostgreSQL
/// database and role.
struct BrokerTaskProvider: Identifiable, Equatable, Sendable {
	enum Kind: Equatable, Sendable {
		case http(presetId: String)
		case postgresql
		case customHttp
	}

	let id: String
	let displayName: String
	let kind: Kind
	let tasks: [BrokerTaskAction]
}

struct BrokerTaskAction: Identifiable, Equatable, Sendable {
	enum ScopeRequirement: Equatable, Sendable {
		case cloudflareZone
		case postgresqlTarget(readOnlyRoleExpected: Bool)
		case tenantHost(presetId: String, hint: String)
		case adminPathPrefix(example: String)
		case none
		case customHttp
	}

	let id: String
	let providerId: String
	let title: String
	let subtitle: String
	let scopeRequirement: ScopeRequirement
	let secretInputPrompt: String

	var isCloudflareDnsRead: Bool {
		providerId == "cloudflare" && id == BrokerTaskCatalog.cloudflareReadDnsActionId
	}

	var isPostgresReadOnly: Bool {
		providerId == "postgresql" && id == BrokerTaskCatalog.postgresqlReadOnlyActionId
	}
}

struct BrokerTaskReviewSummary: Equatable, Sendable {
	let headline: String
	let environmentLabel: String
	let destinationLabel: String
	let roleLabel: String?
	let permissionsLabel: String
	let isCustomizedFromPreset: Bool
}

enum CloudflareZonePrefill: Equatable, Sendable {
	case prefilled(zoneId: String, sourceEnvironment: String)
	case skippedHidden(sourceEnvironment: String)
	case skippedInvalid(sourceEnvironment: String)
	case absent
}

enum BrokerTaskCatalog {
	static let customProviderId = "custom"
	static let customActionId = "custom-http"
	static let cloudflareProviderId = "cloudflare"
	static let cloudflareReadDnsActionId = "read-dns-records"
	static let postgresqlProviderId = "postgresql"
	static let postgresqlReadOnlyActionId = "connect-read-only"
	static let postgresqlConnectActionId = "connect"
	static let defaultHttpActionId = "use-api"

	static let providers: [BrokerTaskProvider] = {
		var result: [BrokerTaskProvider] = []

		result.append(
			BrokerTaskProvider(
				id: cloudflareProviderId,
				displayName: "Cloudflare",
				kind: .http(presetId: "cloudflare"),
				tasks: [
					BrokerTaskAction(
						id: cloudflareReadDnsActionId,
						providerId: cloudflareProviderId,
						title: "Read DNS records",
						subtitle: "GET requests to one zone’s DNS records endpoint only.",
						scopeRequirement: .cloudflareZone,
						secretInputPrompt: "Paste zone-scoped Cloudflare DNS Read token"
					),
					BrokerTaskAction(
						id: defaultHttpActionId,
						providerId: cloudflareProviderId,
						title: "Use Cloudflare API",
						subtitle: "Send requests to api.cloudflare.com with Bearer auth.",
						scopeRequirement: .none,
						secretInputPrompt: "Paste Cloudflare API token"
					),
				]
			)
		)

		result.append(
			BrokerTaskProvider(
				id: postgresqlProviderId,
				displayName: "PostgreSQL",
				kind: .postgresql,
				tasks: [
					BrokerTaskAction(
						id: postgresqlReadOnlyActionId,
						providerId: postgresqlProviderId,
						title: "Connect with a read-only role",
						subtitle: "Confirm database and role. Permissions come from the server role.",
						scopeRequirement: .postgresqlTarget(readOnlyRoleExpected: true),
						secretInputPrompt: "Paste read-only PostgreSQL URL (postgresql://…)"
					),
					BrokerTaskAction(
						id: postgresqlConnectActionId,
						providerId: postgresqlProviderId,
						title: "Connect to database",
						subtitle: "Proxy PostgreSQL connections through LPM on this Mac.",
						scopeRequirement: .postgresqlTarget(readOnlyRoleExpected: false),
						secretInputPrompt: "Paste PostgreSQL connection URL (postgresql://…)"
					),
				]
			)
		)

		for preset in ApiKeyProviderCatalog.presets where preset.id != cloudflareProviderId {
			let requirement: BrokerTaskAction.ScopeRequirement
			let subtitle: String
			if preset.isAdminClass {
				let example: String
				if case .allowList(let rules) = preset.defaultPathPolicy, let first = rules.first {
					example = first.pathPrefix
				} else {
					example = "/v1/organization"
				}
				requirement = .adminPathPrefix(example: example)
				subtitle = "Scoped admin API access with an explicit path allow-list."
			} else if preset.requiresTenantHost {
				let hint = preset.tenantSuffixHint ?? "your-project.example.com"
				requirement = .tenantHost(presetId: preset.id, hint: hint)
				subtitle = "Send requests to your exact \(preset.displayName) hostname."
			} else {
				requirement = .none
				let hostText = preset.defaultHosts.joined(separator: ", ")
				subtitle = "Send requests to \(hostText)."
			}
			result.append(
				BrokerTaskProvider(
					id: preset.id,
					displayName: preset.displayName,
					kind: .http(presetId: preset.id),
					tasks: [
						BrokerTaskAction(
							id: defaultHttpActionId,
							providerId: preset.id,
							title: "Use \(preset.displayName) API",
							subtitle: subtitle,
							scopeRequirement: requirement,
							secretInputPrompt: "Paste \(preset.displayName) API key or token"
						)
					]
				)
			)
		}

		result.append(
			BrokerTaskProvider(
				id: customProviderId,
				displayName: "Custom HTTP service",
				kind: .customHttp,
				tasks: [
					BrokerTaskAction(
						id: customActionId,
						providerId: customProviderId,
						title: "Custom HTTP access",
						subtitle: "Configure allowed hosts, placement, path, and HTTP methods manually.",
						scopeRequirement: .customHttp,
						secretInputPrompt: "Paste API key or token"
					)
				]
			)
		)

		return result
	}()

	static func provider(for id: String) -> BrokerTaskProvider? {
		if let exact = providers.first(where: { $0.id == id }) {
			return exact
		}
		if let preset = ApiKeyProviderCatalog.presets.first(where: { $0.rustPresetId == id }) {
			return providers.first(where: { $0.id == preset.id })
		}
		return nil
	}

	static func isKnownAction(_ actionId: String, forPresetId presetId: String) -> Bool {
		guard let resolvedProvider = provider(for: presetId) else { return false }
		if case .http(let resolvedPresetId) = resolvedProvider.kind,
			ApiKeyProviderCatalog.presets.first(where: { $0.id == resolvedPresetId })?.rustPresetId == "prisma-accelerate"
		{
			return false
		}
		return resolvedProvider.tasks.contains(where: { $0.id == actionId })
	}

	static func action(id actionId: String?, forProviderId providerId: String) -> BrokerTaskAction {
		let resolvedProvider = provider(for: providerId) ?? providers.last!
		if let actionId, let match = resolvedProvider.tasks.first(where: { $0.id == actionId }) {
			return match
		}
		return resolvedProvider.tasks[0]
	}

	/// Validates and normalizes a 32-character hexadecimal Cloudflare Zone ID.
	/// Strict hex validation prevents path traversal, query injection, or route widening
	/// when interpolating into `/client/v4/zones/<zone>/dns_records`.
	static func normalizedCloudflareZoneId(_ raw: String) -> String? {
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		guard trimmed.utf8.count == 32 else { return nil }
		for byte in trimmed.utf8 {
			let isHex = (byte >= 0x30 && byte <= 0x39)
				|| (byte >= 0x41 && byte <= 0x46)
				|| (byte >= 0x61 && byte <= 0x66)
			if !isHex { return nil }
		}
		return trimmed.lowercased()
	}

	static func cloudflareDnsRecordsPath(zoneId: String) -> String? {
		guard let normalized = normalizedCloudflareZoneId(zoneId) else { return nil }
		return "/client/v4/zones/\(normalized)/dns_records"
	}

	/// Extracts the zone ID from a previously approved Cloudflare DNS records path.
	static func extractCloudflareZoneId(fromPath path: String) -> String? {
		let prefix = "/client/v4/zones/"
		let suffix = "/dns_records"
		guard path.hasPrefix(prefix), path.hasSuffix(suffix) else { return nil }
		let start = path.index(path.startIndex, offsetBy: prefix.count)
		let end = path.index(path.endIndex, offsetBy: -suffix.count)
		guard start < end else { return nil }
		return normalizedCloudflareZoneId(String(path[start..<end]))
	}

	/// Prefills `CLOUDFLARE_ZONE_ID` only when stored as a public value in the selected
	/// environment (or in `default` when the selected environment uses whole-environment fallback).
	/// Hidden or secret values are never copied into plaintext scope inputs.
	static func prefillPublicCloudflareZoneId(
		in project: VaultProject,
		environment: String,
		protection: ProtectionRecord?,
		brokeredBindings: [ProjectBindingsRecord.BindingRecord],
		schemaOverview: ProjectEnvSchemaOverview?
	) -> CloudflareZonePrefill {
		let zoneKey = "CLOUDFLARE_ZONE_ID"
		let activeBindings = brokeredBindings.filter {
			if case .disabled = $0.state { return false }
			return true
		}
		let ownValues = project.environments[environment] ?? [:]
		let hasOwnBindings = activeBindings.contains { $0.environment == environment }
		let usesDefaultFallback = environment != "default" && ownValues.isEmpty && !hasOwnBindings
		let sourceEnv = usesDefaultFallback ? "default" : environment

		guard let rawValue = project.environments[sourceEnv]?[zoneKey] else {
			return .absent
		}
		if activeBindings.contains(where: { $0.environment == sourceEnv && $0.key == zoneKey }) {
			return .skippedHidden(sourceEnvironment: sourceEnv)
		}

		let isPublic: Bool
		if let protection {
			isPublic = VaultSecretClassifier.hasPublicPrefix(zoneKey)
				|| (protection.`public`[sourceEnv]?.contains(zoneKey) == true)
		} else {
			isPublic = VaultSecretClassifier.hasPublicPrefix(zoneKey)
				|| (schemaOverview?.rule(for: zoneKey)?.isPublic == true)
		}
		guard isPublic else {
			return .skippedHidden(sourceEnvironment: sourceEnv)
		}
		guard let normalized = normalizedCloudflareZoneId(rawValue) else {
			return .skippedInvalid(sourceEnvironment: sourceEnv)
		}
		return .prefilled(zoneId: normalized, sourceEnvironment: sourceEnv)
	}

	static func httpPolicyForAction(
		_ action: BrokerTaskAction,
		preset: ApiKeyProviderPreset?,
		cloudflareZoneId: String
	) -> (hosts: [String], placements: [ProjectBindingsRecord.HttpPlacement], pathPolicy: ProjectBindingsRecord.HttpPathPolicy)? {
		if action.isCloudflareDnsRead {
			guard let path = cloudflareDnsRecordsPath(zoneId: cloudflareZoneId) else { return nil }
			return (
				hosts: ["api.cloudflare.com"],
				placements: [.authorizationBearer],
				pathPolicy: .allowList(allowed: [
					.init(methods: ["GET"], pathPrefix: path, exact: true)
				])
			)
		}
		guard let preset else { return nil }
		return (
			hosts: preset.defaultHosts,
			placements: preset.defaultPlacements,
			pathPolicy: preset.defaultPathPolicy
		)
	}

	static func bindingLabel(
		provider: BrokerTaskProvider,
		action: BrokerTaskAction,
		preset: ApiKeyProviderPreset?,
		hosts: [String],
		key: String
	) -> String {
		if action.isCloudflareDnsRead {
			return "Cloudflare · Read DNS records"
		}
		return preset?.displayName ?? hosts.first ?? key
	}

	static func reviewEnvironmentLabel(for environment: String) -> String {
		if environment == "default" { return "Default" }
		guard let first = environment.first else { return "Default" }
		return String(first).uppercased() + environment.dropFirst()
	}

	static func buildHttpReviewSummary(
		environment: String,
		provider: BrokerTaskProvider,
		action: BrokerTaskAction,
		cloudflareZoneId: String,
		hosts: [String],
		placementLabel: String,
		pathPrefix: String,
		methods: [String],
		exactPath: Bool,
		multiRuleCount: Int = 0
	) -> BrokerTaskReviewSummary {
		let envTitle = reviewEnvironmentLabel(for: environment)
		let envDetail = "\(envTitle) (\(VaultProject.displayName(for: environment)))"
		let trimmedPath = pathPrefix.trimmingCharacters(in: .whitespaces)
		let normalizedZone = normalizedCloudflareZoneId(cloudflareZoneId)

		if action.isCloudflareDnsRead {
			guard let zone = normalizedZone else {
				if trimmedPath.isEmpty {
					return BrokerTaskReviewSummary(
						headline: "\(envTitle) · Read DNS records · Zone required",
						environmentLabel: envDetail,
						destinationLabel: "api.cloudflare.com · Enter Zone ID",
						roleLabel: nil,
						permissionsLabel: "Enter a valid 32-character Cloudflare Zone ID to review scope.",
						isCustomizedFromPreset: false
					)
				}
				return BrokerTaskReviewSummary(
					headline: "\(envTitle) · \(provider.displayName) · Custom scope",
					environmentLabel: envDetail,
					destinationLabel: hosts.isEmpty ? "No host set yet" : hosts.joined(separator: ", "),
					roleLabel: nil,
					permissionsLabel: {
						let methodText = methods.isEmpty ? "All methods" : "\(methods.joined(separator: ", ")) only"
						let matchText = exactPath ? "Exact path" : "Path prefix"
						return "\(methodText) · \(matchText) \(trimmedPath) · \(placementLabel)"
					}(),
					isCustomizedFromPreset: true
				)
			}
			let expectedPath = "/client/v4/zones/\(zone)/dns_records"
			let matchesTemplate = hosts == ["api.cloudflare.com"]
				&& placementLabel == "Authorization: Bearer"
				&& trimmedPath == expectedPath
				&& methods == ["GET"]
				&& exactPath
				&& multiRuleCount <= 1

			if matchesTemplate {
				return BrokerTaskReviewSummary(
					headline: "\(envTitle) · Read DNS records · This zone only",
					environmentLabel: envDetail,
					destinationLabel: "api.cloudflare.com · Zone \(zone)",
					roleLabel: nil,
					permissionsLabel: "GET only · Exact path \(expectedPath) · \(placementLabel)",
					isCustomizedFromPreset: false
				)
			}
		}

		let destination = hosts.isEmpty ? "No host set yet" : hosts.joined(separator: ", ")
		let permissions: String
		if multiRuleCount > 1 {
			permissions = "\(multiRuleCount) existing path rules preserved · \(placementLabel)"
		} else if trimmedPath.isEmpty {
			permissions = "All API calls allowed by this key · \(placementLabel)"
		} else {
			let methodText = methods.isEmpty ? "All methods" : "\(methods.joined(separator: ", ")) only"
			let matchText = exactPath ? "Exact path" : "Path prefix"
			permissions = "\(methodText) · \(matchText) \(trimmedPath) · \(placementLabel)"
		}

		let isCustomized = action.isCloudflareDnsRead

		let headline: String
		if provider.id == customProviderId {
			headline = "\(envTitle) · Custom HTTP service"
		} else if isCustomized {
			headline = "\(envTitle) · \(provider.displayName) · Custom scope"
		} else {
			headline = "\(envTitle) · \(action.title)"
		}

		return BrokerTaskReviewSummary(
			headline: headline,
			environmentLabel: envDetail,
			destinationLabel: destination,
			roleLabel: nil,
			permissionsLabel: permissions,
			isCustomizedFromPreset: isCustomized
		)
	}

	static func buildPostgresReviewSummary(
		environment: String,
		action: BrokerTaskAction,
		host: String,
		port: UInt16,
		database: String,
		role: String,
		isSuperuserOverride: Bool = false
	) -> BrokerTaskReviewSummary {
		let envTitle = reviewEnvironmentLabel(for: environment)
		let envDetail = "\(envTitle) (\(VaultProject.displayName(for: environment)))"
		let title: String
		let permissions: String
		if action.isPostgresReadOnly && isSuperuserOverride {
			title = "Connect with superuser role (override)"
			permissions = "Superuser/admin role override active (\(role)). Database permissions come from the role configured on the server."
		} else {
			title = action.isPostgresReadOnly ? "Connect with a read-only role" : "Connect to database"
			permissions = "Database permissions come from the role configured on the server."
		}
		return BrokerTaskReviewSummary(
			headline: "\(envTitle) · \(title)",
			environmentLabel: envDetail,
			destinationLabel: "\(database) on \(host):\(port)",
			roleLabel: role,
			permissionsLabel: permissions,
			isCustomizedFromPreset: false
		)
	}
}
