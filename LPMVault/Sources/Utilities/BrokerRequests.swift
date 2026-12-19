import Darwin
import Foundation

enum BrokerRequestEvaluationStatus: String, Equatable, Sendable {
	case prepared
	case missingInput = "missing_input"
	case active
	case pendingScopeChange = "pending_scope_change"
	case invalid
}

struct BrokerRequestRestrictTo: Equatable, Sendable {
	let methods: [String]
	let path: String
	let exact: Bool

	var pathRule: ProjectBindingsRecord.HttpPathRule {
		ProjectBindingsRecord.HttpPathRule(methods: methods, pathPrefix: path, exact: exact)
	}
}

struct BrokerRequestHttpProposal: Equatable, Sendable {
	let presetId: String?
	let actionId: String?
	let displayName: String
	let bindingLabel: String
	let hosts: [String]
	let placements: [ProjectBindingsRecord.HttpPlacement]
	let pathPolicy: ProjectBindingsRecord.HttpPathPolicy
	let isAdminClass: Bool
	let isBroadGrant: Bool
	let restrictTo: BrokerRequestRestrictTo?
	let cloudflareZoneId: String?
	let secretInputPrompt: String

	/// Builds a `ProjectBindingsRecord.BindingRecord` for saving this proposal
	/// in `environment` for `key`.
	func makeBindingRecord(
		id: String = UUID().uuidString,
		key: String,
		environment: String,
		rawSecretForPlaceholder: String,
		useMacTrustedCertificates: Bool = false,
		customPlaceholderPrefix: String = "lpm_"
	) -> ProjectBindingsRecord.BindingRecord {
		let preset = presetId.flatMap { pid in
			ApiKeyProviderCatalog.presets.first { $0.id == pid || $0.rustPresetId == pid }
		}
		let resolved: (placeholder: ProjectBindingsRecord.HttpPlaceholderKind, previewPrefix: String)
		if let preset {
			resolved = preset.resolvedPlaceholder(for: rawSecretForPlaceholder)
		} else {
			resolved = ApiKeyProviderCatalog.resolveCustomPlaceholder(prefix: customPlaceholderPrefix)
		}
		let spec = ProjectBindingsRecord.HttpBinding(
			hosts: hosts,
			placements: placements,
			pathPolicy: pathPolicy,
			presetId: preset?.rustPresetId ?? presetId,
			placeholder: resolved.placeholder,
			upstreamTrust: useMacTrustedCertificates ? .systemTrustedCerts : .bundledRoots,
			isAdminClass: isAdminClass
		)
		let hostSummary = hosts.count <= 2
			? hosts.joined(separator: ", ")
			: "\(hosts[0]) +\(hosts.count - 1)"
		let hiddenForm = "\(resolved.previewPrefix)*** → \(hostSummary)"
		return ProjectBindingsRecord.BindingRecord(
			id: id,
			generation: 1,
			environment: environment,
			key: key,
			label: bindingLabel,
			hiddenForm: hiddenForm,
			placeholderShape: resolved.previewPrefix,
			credentialGroup: nil,
			state: .active,
			policy: .init(),
			spec: .http(spec)
		)
	}
}

struct BrokerRequestPostgresProposal: Equatable, Sendable {
	let actionId: String
	let readOnlyRoleExpected: Bool
	let secretInputPrompt: String
}

enum BrokerRequestProposal: Equatable, Sendable {
	case http(BrokerRequestHttpProposal)
	case postgresql(BrokerRequestPostgresProposal)

	var kind: String {
		switch self {
		case .http: "http"
		case .postgresql: "postgresql"
		}
	}

	var presetId: String? {
		switch self {
		case .http(let http): http.presetId
		case .postgresql: BrokerTaskCatalog.postgresqlProviderId
		}
	}

	var actionId: String? {
		switch self {
		case .http(let http): http.actionId
		case .postgresql(let pg): pg.actionId
		}
	}

	var secretInputPrompt: String {
		switch self {
		case .http(let http): http.secretInputPrompt
		case .postgresql(let pg): pg.secretInputPrompt
		}
	}

	var isBroadGrant: Bool {
		switch self {
		case .http(let http): http.isBroadGrant
		case .postgresql: false
		}
	}
}

struct ResolvedBrokerRequest: Equatable, Sendable, Identifiable {
	var id: String { "\(canonicalEnvironment):\(key)" }
	let canonicalEnvironment: String
	let key: String
	let status: BrokerRequestEvaluationStatus
	let proposal: BrokerRequestProposal?
	let presetId: String?
	let actionId: String?
	let missingInputs: [String]
	let reason: String?
	let diagnostic: String?
	let compactSummary: String
	let scopeFingerprint: String
	let approvedSummary: String?
	let proposedSummary: String?
}

enum BrokerRequests {
	static let supportedVersion = 1
	static let maxHosts = 16
	static let maxPathBytes = 512
	static let maxReasonBytes = BrokerSuggestions.maxReasonBytes
	private static let maxConfigFileBytes = 1024 * 1024
	private static let allowedHttpMethods: Set<String> = [
		"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS",
	]

	enum ParsedEntry: Equatable, Sendable {
		case preset(
			presetId: String,
			actionId: String,
			host: String?,
			restrictTo: BrokerRequestRestrictTo?,
			reason: String?
		)
		case customHttp(
			hosts: [String],
			placement: ProjectBindingsRecord.HttpPlacement,
			restrictTo: BrokerRequestRestrictTo?,
			reason: String?
		)
		case invalid(diagnostic: String, presetId: String?, actionId: String?)
	}

	enum ParsedDocument: Equatable, Sendable {
		case absent
		case envelopeInvalid(diagnostic: String)
		case parsed(
			envMap: [String: String],
			canonicalEnvironments: Set<String>,
			entriesByCanonicalEnv: [String: [String: ParsedEntry]]
		)
	}

	private struct CachedFolderRequests {
		let dev: dev_t
		let ino: ino_t
		let mtimeSec: Int
		let mtimeNsec: Int
		let size: off_t
		let document: ParsedDocument
	}

	private static let cacheLock = NSLock()
	private nonisolated(unsafe) static var folderCache: [String: CachedFolderRequests] = [:]

	/// Resolves an environment name or alias to its canonical storage name,
	/// matching `lpm_env::resolver::resolve_canonical_name`.
	static func resolveCanonicalEnvironment(
		_ rawEnv: String,
		envMap: [String: String],
		canonicalEnvironments: Set<String>
	) -> String {
		if rawEnv == "default" { return "default" }
		if canonicalEnvironments.contains(rawEnv) { return rawEnv }
		if let filePath = envMap[rawEnv], filePath.hasPrefix(".env.") {
			return String(filePath.dropFirst(".env.".count))
		}
		return rawEnv
	}

	static func parseFromConfigData(_ data: Data) -> ParsedDocument {
		guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			return .absent
		}
		guard let rawRequests = root["brokerRequests"] else {
			return .absent
		}

		var envMap: [String: String] = [:]
		if let rawEnvMap = root["env"] as? [String: Any] {
			for (alias, pathAny) in rawEnvMap {
				if let path = pathAny as? String {
					envMap[alias] = path
				}
			}
		}
		var canonicalEnvs = Set<String>()
		if let rawEnvironments = root["environments"] as? [String: Any] {
			for key in rawEnvironments.keys where key != "default" {
				canonicalEnvs.insert(key)
			}
		}

		guard let reqObj = rawRequests as? [String: Any] else {
			return .envelopeInvalid(diagnostic: "brokerRequests must be a JSON object")
		}
		for field in reqObj.keys {
			if field != "version" && field != "environments" {
				return .envelopeInvalid(diagnostic: "brokerRequests contains unknown field \"\(field)\"")
			}
		}
		guard let version = strictJSONInt(reqObj["version"]) else {
			return .envelopeInvalid(diagnostic: "brokerRequests.version must be integer 1")
		}
		guard version == supportedVersion else {
			return .envelopeInvalid(
				diagnostic: "unsupported brokerRequests version \(version) (supported: \(supportedVersion))"
			)
		}
		guard let envsObj = reqObj["environments"] as? [String: Any] else {
			return .envelopeInvalid(diagnostic: "brokerRequests.environments must be a JSON object")
		}

		var entriesByCanonicalEnv: [String: [String: ParsedEntry]] = [:]
		for (rawEnv, envVal) in envsObj {
			let canonicalEnv = resolveCanonicalEnvironment(
				rawEnv,
				envMap: envMap,
				canonicalEnvironments: canonicalEnvs
			)
			guard let envMapObj = envVal as? [String: Any] else {
				entriesByCanonicalEnv[canonicalEnv, default: [:]]["*"] = .invalid(
					diagnostic: "brokerRequests.environments.\(rawEnv) must be a JSON object",
					presetId: nil,
					actionId: nil
				)
				continue
			}
			for (key, entryVal) in envMapObj {
				guard EnvValidation.isValidVariableName(key) else { continue }
				if entriesByCanonicalEnv[canonicalEnv]?[key] != nil {
					entriesByCanonicalEnv[canonicalEnv, default: [:]][key] = .invalid(
						diagnostic: "duplicate brokerRequests entries resolve to canonical environment \"\(canonicalEnv)\" for \(key)",
						presetId: nil,
						actionId: nil
					)
					continue
				}
				entriesByCanonicalEnv[canonicalEnv, default: [:]][key] = parseSingleEntry(
					canonicalEnv: canonicalEnv,
					key: key,
					rawEntry: entryVal
				)
			}
		}

		return .parsed(
			envMap: envMap,
			canonicalEnvironments: canonicalEnvs,
			entriesByCanonicalEnv: entriesByCanonicalEnv
		)
	}

	static func loadFromFolder(_ folder: String) -> ParsedDocument {
		readFolder(folder, bypassCache: false)
	}

	/// Bypasses the file-stat cache and reads `lpm.json` fresh from disk.
	/// Used at Save time so a repo edit while the sidebar was open cannot
	/// silently change the scope being approved.
	static func loadFresh(fromFolder folder: String) -> ParsedDocument {
		readFolder(folder, bypassCache: true)
	}

	private static func readFolder(_ folder: String, bypassCache: Bool) -> ParsedDocument {
		guard !folder.isEmpty else { return .absent }
		let path = (folder as NSString).appendingPathComponent("lpm.json")
		let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
		guard fd >= 0 else { return .absent }
		defer { Darwin.close(fd) }

		var st = stat()
		guard fstat(fd, &st) == 0,
			(st.st_mode & S_IFMT) == S_IFREG,
			st.st_size >= 0,
			st.st_size <= off_t(maxConfigFileBytes)
		else {
			return .absent
		}

		if !bypassCache,
			let cached = cacheLock.withLock({ folderCache[folder] }),
			cached.dev == st.st_dev,
			cached.ino == st.st_ino,
			cached.mtimeSec == st.st_mtimespec.tv_sec,
			cached.mtimeNsec == st.st_mtimespec.tv_nsec,
			cached.size == st.st_size
		{
			return cached.document
		}

		var data = Data()
		data.reserveCapacity(Int(st.st_size))
		var buffer = [UInt8](repeating: 0, count: 16384)
		while true {
			let n = Darwin.read(fd, &buffer, buffer.count)
			if n < 0 {
				if errno == EINTR { continue }
				return .absent
			}
			if n == 0 { break }
			if data.count + n > maxConfigFileBytes { return .absent }
			data.append(buffer, count: n)
		}

		let parsed = parseFromConfigData(data)
		cacheLock.withLock {
			if folderCache.count >= 64 { folderCache.removeAll() }
			folderCache[folder] = CachedFolderRequests(
				dev: st.st_dev,
				ino: st.st_ino,
				mtimeSec: st.st_mtimespec.tv_sec,
				mtimeNsec: st.st_mtimespec.tv_nsec,
				size: st.st_size,
				document: parsed
			)
		}
		return parsed
	}

	static func resolve(
		key: String,
		inEnvironment environment: String,
		project: VaultProject,
		folder: String,
		protection: ProtectionRecord?,
		brokeredBindings: [ProjectBindingsRecord.BindingRecord],
		schemaOverview: ProjectEnvSchemaOverview?,
		overrideCloudflareZoneId: String? = nil,
		fresh: Bool = false
	) -> ResolvedBrokerRequest? {
		let doc = fresh ? loadFresh(fromFolder: folder) : loadFromFolder(folder)
		return evaluate(
			document: doc,
			key: key,
			environment: environment,
			project: project,
			protection: protection,
			brokeredBindings: brokeredBindings,
			schemaOverview: schemaOverview,
			overrideCloudflareZoneId: overrideCloudflareZoneId
		)
	}

	static func requests(
		inEnvironment environment: String,
		project: VaultProject,
		folder: String,
		protection: ProtectionRecord?,
		brokeredBindings: [ProjectBindingsRecord.BindingRecord],
		schemaOverview: ProjectEnvSchemaOverview?,
		fresh: Bool = false
	) -> [ResolvedBrokerRequest] {
		let doc = fresh ? loadFresh(fromFolder: folder) : loadFromFolder(folder)
		guard case .parsed(let envMap, let canonicalEnvs, let byEnv) = doc else {
			return []
		}
		let canonical = resolveCanonicalEnvironment(
			environment,
			envMap: envMap,
			canonicalEnvironments: canonicalEnvs
		)
		guard let map = byEnv[canonical] else { return [] }
		return map.keys.filter { $0 != "*" }.sorted().compactMap { key in
			evaluate(
				document: doc,
				key: key,
				environment: canonical,
				project: project,
				protection: protection,
				brokeredBindings: brokeredBindings,
				schemaOverview: schemaOverview,
				overrideCloudflareZoneId: nil
			)
		}
	}

	static func evaluate(
		document: ParsedDocument,
		key: String,
		environment: String,
		project: VaultProject,
		protection: ProtectionRecord?,
		brokeredBindings: [ProjectBindingsRecord.BindingRecord],
		schemaOverview: ProjectEnvSchemaOverview?,
		overrideCloudflareZoneId: String? = nil
	) -> ResolvedBrokerRequest? {
		switch document {
		case .absent:
			return nil
		case .envelopeInvalid(let diagnostic):
			return ResolvedBrokerRequest(
				canonicalEnvironment: environment,
				key: key,
				status: .invalid,
				proposal: nil,
				presetId: nil,
				actionId: nil,
				missingInputs: [],
				reason: nil,
				diagnostic: diagnostic,
				compactSummary: "Invalid broker request in lpm.json.",
				scopeFingerprint: "invalid:\(diagnostic)",
				approvedSummary: nil,
				proposedSummary: nil
			)
		case .parsed(let envMap, let canonicalEnvs, let byEnv):
			let canonicalEnv = resolveCanonicalEnvironment(
				environment,
				envMap: envMap,
				canonicalEnvironments: canonicalEnvs
			)
			guard let envEntries = byEnv[canonicalEnv] else { return nil }
			if let envError = envEntries["*"], case .invalid(let diagnostic, _, _) = envError {
				return ResolvedBrokerRequest(
					canonicalEnvironment: canonicalEnv,
					key: key,
					status: .invalid,
					proposal: nil,
					presetId: nil,
					actionId: nil,
					missingInputs: [],
					reason: nil,
					diagnostic: diagnostic,
					compactSummary: "Invalid broker request in lpm.json.",
					scopeFingerprint: "invalid:\(diagnostic)",
					approvedSummary: nil,
					proposedSummary: nil
				)
			}
			guard let entry = envEntries[key] else { return nil }
			let activeBinding = activeBindingFor(
				key: key,
				environment: canonicalEnv,
				bindings: brokeredBindings
			)
			return evaluateEntry(
				entry: entry,
				canonicalEnv: canonicalEnv,
				key: key,
				project: project,
				protection: protection,
				brokeredBindings: brokeredBindings,
				schemaOverview: schemaOverview,
				overrideCloudflareZoneId: overrideCloudflareZoneId,
				activeBinding: activeBinding
			)
		}
	}

	static func matchesApprovedBinding(
		_ binding: ProjectBindingsRecord.BindingRecord,
		proposal: BrokerRequestProposal
	) -> Bool {
		switch (binding.spec, proposal) {
		case (.postgresql, .postgresql):
			return true
		case (.http(let active), .http(let proposed)):
			let activePreset = canonicalPresetId(active.presetId)
			let proposedPreset = canonicalPresetId(proposed.presetId)
			guard activePreset == proposedPreset else { return false }
			guard active.hosts.map({ $0.lowercased() }).sorted()
				== proposed.hosts.map({ $0.lowercased() }).sorted()
			else { return false }
			guard normalizedPlacementStrings(active.placements)
				== normalizedPlacementStrings(proposed.placements)
			else { return false }
			return normalizedPathPolicyKey(active.pathPolicy) == normalizedPathPolicyKey(proposed.pathPolicy)
		default:
			return false
		}
	}

	static func compactApprovedSummary(for binding: ProjectBindingsRecord.BindingRecord) -> String {
		let envLabel = BrokerTaskCatalog.reviewEnvironmentLabel(for: binding.environment)
		switch binding.spec {
		case .postgresql(let pg):
			return "Through LPM · \(envLabel) · PostgreSQL · \(pg.database) on \(pg.host):\(pg.port) (role: \(pg.user))."
		case .http(let http):
			if canonicalPresetId(http.presetId) == "cloudflare",
				case .allowList(let rules) = http.pathPolicy,
				rules.count == 1,
				rules[0].exact,
				rules[0].methods.map({ $0.uppercased() }) == ["GET"],
				let zoneId = BrokerTaskCatalog.extractCloudflareZoneId(fromPath: rules[0].pathPrefix)
			{
				return "Through LPM · \(envLabel) · Read DNS records for zone \(zoneId)."
			}
			let hostText = http.hosts.joined(separator: ", ")
			switch http.pathPolicy {
			case .allowList(let rules) where rules.count == 1:
				let r = rules[0]
				let methodText = r.methods.isEmpty ? "Any method" : r.methods.sorted().joined(separator: ", ")
				let exactSuffix = r.exact ? "" : "/*"
				return "Through LPM · \(envLabel) · \(methodText) \(r.pathPrefix)\(exactSuffix) on \(hostText)."
			case .allowList(let rules) where rules.count > 1:
				return "Through LPM · \(envLabel) · \(rules.count) allowed path rules on \(hostText)."
			case .allowList:
				return "Through LPM · \(envLabel) · Scoped access on \(hostText)."
			case .denyList(let denied) where !denied.isEmpty:
				return "Through LPM · \(envLabel) · All API calls allowed by this key · \(hostText) (denying \(denied.map(\.pathPrefix).joined(separator: ", ")))."
			case .denyList:
				return "Through LPM · \(envLabel) · All API calls allowed by this key · \(hostText)."
			}
		}
	}

	static func compactProposalSummary(
		_ proposal: BrokerRequestProposal,
		environment: String
	) -> String {
		let envLabel = BrokerTaskCatalog.reviewEnvironmentLabel(for: environment)
		switch proposal {
		case .postgresql(let pg):
			if pg.readOnlyRoleExpected {
				return "Through LPM · \(envLabel) · Connect with a read-only role."
			}
			return "Through LPM · \(envLabel) · Connect to PostgreSQL."
		case .http(let http):
			if http.presetId == "cloudflare" && http.actionId == BrokerTaskCatalog.cloudflareReadDnsActionId {
				if let zoneId = http.cloudflareZoneId {
					return "Through LPM · \(envLabel) · Read DNS records for zone \(zoneId)."
				}
				return "Through LPM · \(envLabel) · Read DNS records for this zone."
			}
			let hostText = http.hosts.joined(separator: ", ")
			if let restrict = http.restrictTo {
				let methodText = restrict.methods.isEmpty ? "Any method" : restrict.methods.sorted().joined(separator: ", ")
				let exactSuffix = restrict.exact ? "" : "/*"
				return "Through LPM · \(envLabel) · \(methodText) \(restrict.path)\(exactSuffix) on \(hostText)."
			}
			switch http.pathPolicy {
			case .allowList(let rules) where rules.count == 1:
				let r = rules[0]
				let methodText = r.methods.isEmpty ? "Any method" : r.methods.sorted().joined(separator: ", ")
				let exactSuffix = r.exact ? "" : "/*"
				return "Through LPM · \(envLabel) · \(methodText) \(r.pathPrefix)\(exactSuffix) on \(hostText)."
			case .denyList(let denied) where !denied.isEmpty:
				return "Through LPM · \(envLabel) · All API calls allowed by this key · \(hostText)."
			default:
				return "Through LPM · \(envLabel) · All API calls allowed by this key · \(hostText)."
			}
		}
	}

	// MARK: - Internal parsing and evaluation

	private static func evaluateEntry(
		entry: ParsedEntry,
		canonicalEnv: String,
		key: String,
		project: VaultProject,
		protection: ProtectionRecord?,
		brokeredBindings: [ProjectBindingsRecord.BindingRecord],
		schemaOverview: ProjectEnvSchemaOverview?,
		overrideCloudflareZoneId: String?,
		activeBinding: ProjectBindingsRecord.BindingRecord?
	) -> ResolvedBrokerRequest {
		switch entry {
		case .invalid(let diagnostic, let presetId, let actionId):
			return ResolvedBrokerRequest(
				canonicalEnvironment: canonicalEnv,
				key: key,
				status: .invalid,
				proposal: nil,
				presetId: presetId,
				actionId: actionId,
				missingInputs: [],
				reason: nil,
				diagnostic: diagnostic,
				compactSummary: "Invalid broker request in lpm.json.",
				scopeFingerprint: "invalid:\(diagnostic)",
				approvedSummary: activeBinding.map(compactApprovedSummary(for:)),
				proposedSummary: nil
			)

		case .customHttp(let hosts, let placement, let restrictTo, let reason):
			let pathPolicy: ProjectBindingsRecord.HttpPathPolicy = if let restrictTo {
				.allowList(allowed: [restrictTo.pathRule])
			} else {
				.denyList(denied: [])
			}
			let proposal = BrokerRequestProposal.http(
				BrokerRequestHttpProposal(
					presetId: nil,
					actionId: BrokerTaskCatalog.customActionId,
					displayName: "Custom HTTP service",
					bindingLabel: hosts.first ?? key,
					hosts: hosts,
					placements: [placement],
					pathPolicy: pathPolicy,
					isAdminClass: false,
					isBroadGrant: restrictTo == nil,
					restrictTo: restrictTo,
					cloudflareZoneId: nil,
					secretInputPrompt: "Paste API key or token"
				)
			)
			return finalizeProposal(
				proposal,
				canonicalEnv: canonicalEnv,
				key: key,
				reason: reason,
				activeBinding: activeBinding
			)

		case .preset(let presetId, let actionId, let tenantHost, let restrictTo, let reason):
			if presetId == BrokerTaskCatalog.postgresqlProviderId {
				let readOnly = actionId == BrokerTaskCatalog.postgresqlReadOnlyActionId
				let action = BrokerTaskCatalog.action(id: actionId, forProviderId: BrokerTaskCatalog.postgresqlProviderId)
				let proposal = BrokerRequestProposal.postgresql(
					BrokerRequestPostgresProposal(
						actionId: actionId,
						readOnlyRoleExpected: readOnly,
						secretInputPrompt: action.secretInputPrompt
					)
				)
				return finalizeProposal(
					proposal,
					canonicalEnv: canonicalEnv,
					key: key,
					reason: reason,
					activeBinding: activeBinding
				)
			}

			guard let preset = ApiKeyProviderCatalog.presets.first(where: { $0.id == presetId || $0.rustPresetId == presetId }) else {
				let diag = "brokerRequests.\(canonicalEnv).\(key): unsupported preset \"\(presetId)\""
				return ResolvedBrokerRequest(
					canonicalEnvironment: canonicalEnv,
					key: key,
					status: .invalid,
					proposal: nil,
					presetId: presetId,
					actionId: actionId,
					missingInputs: [],
					reason: reason,
					diagnostic: diag,
					compactSummary: "Invalid broker request in lpm.json.",
					scopeFingerprint: "invalid:\(diag)",
					approvedSummary: activeBinding.map(compactApprovedSummary(for:)),
					proposedSummary: nil
				)
			}

			let envLabel = BrokerTaskCatalog.reviewEnvironmentLabel(for: canonicalEnv)
			if preset.requiresTenantHost && tenantHost == nil {
				let diag = "Provide the exact project hostname for \(preset.displayName) before saving."
				return ResolvedBrokerRequest(
					canonicalEnvironment: canonicalEnv,
					key: key,
					status: .missingInput,
					proposal: nil,
					presetId: preset.id,
					actionId: actionId,
					missingInputs: ["host"],
					reason: reason,
					diagnostic: diag,
					compactSummary: "Through LPM · \(envLabel) · \(preset.displayName) needs your project hostname.",
					scopeFingerprint: "missing:host:\(preset.id):\(actionId)",
					approvedSummary: activeBinding.map(compactApprovedSummary(for:)),
					proposedSummary: nil
				)
			}
			let hosts = tenantHost.map { [$0] } ?? preset.defaultHosts
			let action = BrokerTaskCatalog.action(id: actionId, forProviderId: preset.id)

			if preset.id == BrokerTaskCatalog.cloudflareProviderId && actionId == BrokerTaskCatalog.cloudflareReadDnsActionId {
				let resolvedZone: String?
				if let override = overrideCloudflareZoneId {
					resolvedZone = BrokerTaskCatalog.normalizedCloudflareZoneId(override)
				} else if case .prefilled(let zoneId, _) = BrokerTaskCatalog.prefillPublicCloudflareZoneId(
					in: project,
					environment: canonicalEnv,
					protection: protection,
					brokeredBindings: brokeredBindings,
					schemaOverview: schemaOverview
				) {
					resolvedZone = zoneId
				} else {
					resolvedZone = nil
				}
				guard let zoneId = resolvedZone,
					let path = BrokerTaskCatalog.cloudflareDnsRecordsPath(zoneId: zoneId)
				else {
					return ResolvedBrokerRequest(
						canonicalEnvironment: canonicalEnv,
						key: key,
						status: .missingInput,
						proposal: nil,
						presetId: preset.id,
						actionId: actionId,
						missingInputs: ["CLOUDFLARE_ZONE_ID"],
						reason: reason,
						diagnostic: "Enter a public 32-character Cloudflare Zone ID to review scope.",
						compactSummary: "Through LPM · \(envLabel) · Read DNS records (Zone ID required).",
						scopeFingerprint: "missing:CLOUDFLARE_ZONE_ID:\(preset.id):\(actionId)",
						approvedSummary: activeBinding.map(compactApprovedSummary(for:)),
						proposedSummary: nil
					)
				}
				let pathPolicy = ProjectBindingsRecord.HttpPathPolicy.allowList(allowed: [
					.init(methods: ["GET"], pathPrefix: path, exact: true)
				])
				let proposal = BrokerRequestProposal.http(
					BrokerRequestHttpProposal(
						presetId: preset.id,
						actionId: actionId,
						displayName: preset.displayName,
						bindingLabel: "Cloudflare · Read DNS records",
						hosts: hosts,
						placements: [.authorizationBearer],
						pathPolicy: pathPolicy,
						isAdminClass: false,
						isBroadGrant: false,
						restrictTo: BrokerRequestRestrictTo(methods: ["GET"], path: path, exact: true),
						cloudflareZoneId: zoneId,
						secretInputPrompt: action.secretInputPrompt
					)
				)
				return finalizeProposal(
					proposal,
					canonicalEnv: canonicalEnv,
					key: key,
					reason: reason,
					activeBinding: activeBinding
				)
			}

			let pathPolicy: ProjectBindingsRecord.HttpPathPolicy
			let isBroadGrant: Bool
			if let restrictTo {
				pathPolicy = .allowList(allowed: [restrictTo.pathRule])
				isBroadGrant = false
			} else {
				pathPolicy = preset.defaultPathPolicy
				if case .allowList = preset.defaultPathPolicy {
					isBroadGrant = false
				} else {
					isBroadGrant = true
				}
			}

			let proposal = BrokerRequestProposal.http(
				BrokerRequestHttpProposal(
					presetId: preset.id,
					actionId: actionId,
					displayName: preset.displayName,
					bindingLabel: preset.displayName,
					hosts: hosts,
					placements: preset.defaultPlacements,
					pathPolicy: pathPolicy,
					isAdminClass: preset.isAdminClass,
					isBroadGrant: isBroadGrant,
					restrictTo: restrictTo,
					cloudflareZoneId: nil,
					secretInputPrompt: action.secretInputPrompt
				)
			)
			return finalizeProposal(
				proposal,
				canonicalEnv: canonicalEnv,
				key: key,
				reason: reason,
				activeBinding: activeBinding
			)
		}
	}

	private static func finalizeProposal(
		_ proposal: BrokerRequestProposal,
		canonicalEnv: String,
		key: String,
		reason: String?,
		activeBinding: ProjectBindingsRecord.BindingRecord?
	) -> ResolvedBrokerRequest {
		let proposedSummary = compactProposalSummary(proposal, environment: canonicalEnv)
		let approvedSummary = activeBinding.map(compactApprovedSummary(for:))
		let status: BrokerRequestEvaluationStatus
		if let activeBinding {
			status = matchesApprovedBinding(activeBinding, proposal: proposal) ? .active : .pendingScopeChange
		} else {
			status = .prepared
		}
		return ResolvedBrokerRequest(
			canonicalEnvironment: canonicalEnv,
			key: key,
			status: status,
			proposal: proposal,
			presetId: proposal.presetId,
			actionId: proposal.actionId,
			missingInputs: [],
			reason: reason,
			diagnostic: nil,
			compactSummary: proposedSummary,
			scopeFingerprint: fingerprint(for: proposal, environment: canonicalEnv),
			approvedSummary: approvedSummary,
			proposedSummary: proposedSummary
		)
	}

	private static func parseSingleEntry(
		canonicalEnv: String,
		key: String,
		rawEntry: Any
	) -> ParsedEntry {
		guard let entryObj = rawEntry as? [String: Any] else {
			return .invalid(
				diagnostic: "brokerRequests.\(canonicalEnv).\(key) must be a JSON object",
				presetId: nil,
				actionId: nil
			)
		}

		let reason: String?
		if let rawReason = entryObj["reason"] {
			guard let text = rawReason as? String,
				text.utf8.count <= maxReasonBytes,
				isSafeReasonText(text)
			else {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key): reason must be at most \(maxReasonBytes) bytes without control or bidi characters",
					presetId: nil,
					actionId: nil
				)
			}
			reason = text.isEmpty ? nil : text
		} else {
			reason = nil
		}

		if let customVal = entryObj["custom"] {
			for field in entryObj.keys where field != "custom" && field != "reason" {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key): custom request cannot include field \"\(field)\"",
					presetId: nil,
					actionId: nil
				)
			}
			return parseCustomHttpEntry(
				canonicalEnv: canonicalEnv,
				key: key,
				customVal: customVal,
				reason: reason
			)
		}

		let allowedPresetFields: Set<String> = ["presetId", "action", "host", "restrictTo", "reason"]
		for field in entryObj.keys where !allowedPresetFields.contains(field) {
			return .invalid(
				diagnostic: "brokerRequests.\(canonicalEnv).\(key) contains disallowed field \"\(field)\"",
				presetId: nil,
				actionId: nil
			)
		}
		guard let presetId = entryObj["presetId"] as? String else {
			return .invalid(
				diagnostic: "brokerRequests.\(canonicalEnv).\(key) requires either presetId or custom",
				presetId: nil,
				actionId: nil
			)
		}

		let isPostgres = presetId == BrokerTaskCatalog.postgresqlProviderId
		let matchedPreset = ApiKeyProviderCatalog.presets.first {
			($0.id == presetId || $0.rustPresetId == presetId) && $0.rustPresetId != "prisma-accelerate"
		}
		guard isPostgres || matchedPreset != nil else {
			return .invalid(
				diagnostic: "brokerRequests.\(canonicalEnv).\(key).presetId \"\(presetId)\" is not a supported built-in broker preset",
				presetId: presetId,
				actionId: nil
			)
		}
		let canonicalPreset = isPostgres ? BrokerTaskCatalog.postgresqlProviderId : matchedPreset!.id

		let actionId: String
		if let rawAction = entryObj["action"] {
			guard let text = rawAction as? String else {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).action must be a string",
					presetId: canonicalPreset,
					actionId: nil
				)
			}
			guard BrokerTaskCatalog.isKnownAction(text, forPresetId: canonicalPreset) else {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).action \"\(text)\" is not a built-in action for preset \"\(canonicalPreset)\"",
					presetId: canonicalPreset,
					actionId: text
				)
			}
			actionId = text
		} else {
			actionId = defaultActionId(forPresetId: canonicalPreset)
		}

		if isPostgres {
			if entryObj["host"] != nil || entryObj["restrictTo"] != nil {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key): postgresql requests do not accept host or restrictTo",
					presetId: canonicalPreset,
					actionId: actionId
				)
			}
			return .preset(
				presetId: canonicalPreset,
				actionId: actionId,
				host: nil,
				restrictTo: nil,
				reason: reason
			)
		}

		let preset = matchedPreset!
		let normalizedHost: String?
		if preset.requiresTenantHost {
			if let rawHost = entryObj["host"] {
				guard let hostStr = rawHost as? String else {
					return .invalid(
						diagnostic: "brokerRequests.\(canonicalEnv).\(key).host must be a string",
						presetId: canonicalPreset,
						actionId: actionId
					)
				}
				let lower = hostStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
				guard let suffix = tenantHostSuffix(for: preset.id),
					isValidSingleLabelTenantHost(lower, suffix: suffix)
				else {
					return .invalid(
						diagnostic: "brokerRequests.\(canonicalEnv).\(key).host \"\(hostStr)\" is invalid for preset \"\(canonicalPreset)\"",
						presetId: canonicalPreset,
						actionId: actionId
					)
				}
				normalizedHost = lower
			} else {
				normalizedHost = nil
			}
		} else {
			if entryObj["host"] != nil {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key): fixed-host preset \"\(canonicalPreset)\" does not accept a custom host override",
					presetId: canonicalPreset,
					actionId: actionId
				)
			}
			normalizedHost = nil
		}

		if canonicalPreset == BrokerTaskCatalog.cloudflareProviderId
			&& actionId == BrokerTaskCatalog.cloudflareReadDnsActionId
			&& entryObj["restrictTo"] != nil
		{
			return .invalid(
				diagnostic: "brokerRequests.\(canonicalEnv).\(key): cloudflare read-dns-records already locks to exact GET on the zone DNS records endpoint",
				presetId: canonicalPreset,
				actionId: actionId
			)
		}

		let restrictTo: BrokerRequestRestrictTo?
		if let rawRestrict = entryObj["restrictTo"] {
			switch parseRestrictTo(rawRestrict) {
			case .failure(let err):
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key): \(err.message)",
					presetId: canonicalPreset,
					actionId: actionId
				)
			case .success(let parsed):
				if preset.isAdminClass && parsed.path == "/" {
					return .invalid(
						diagnostic: "brokerRequests.\(canonicalEnv).\(key): admin-class preset \"\(canonicalPreset)\" cannot allow catch-all '/'",
						presetId: canonicalPreset,
						actionId: actionId
					)
				}
				if case .denyList(let deniedRules) = preset.defaultPathPolicy {
					for denied in deniedRules {
						if parsed.path == denied.pathPrefix || parsed.path.hasPrefix(denied.pathPrefix + "/") {
							return .invalid(
								diagnostic: "brokerRequests.\(canonicalEnv).\(key): path \"\(parsed.path)\" is blocked by \"\(canonicalPreset)\" preset policy",
								presetId: canonicalPreset,
								actionId: actionId
							)
						}
					}
				}
				restrictTo = parsed
			}
		} else {
			restrictTo = nil
		}

		return .preset(
			presetId: canonicalPreset,
			actionId: actionId,
			host: normalizedHost,
			restrictTo: restrictTo,
			reason: reason
		)
	}

	private static func parseCustomHttpEntry(
		canonicalEnv: String,
		key: String,
		customVal: Any,
		reason: String?
	) -> ParsedEntry {
		guard let customObj = customVal as? [String: Any] else {
			return .invalid(
				diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom must be a JSON object",
				presetId: nil,
				actionId: nil
			)
		}
		for field in customObj.keys where field != "hosts" && field != "placement" && field != "restrictTo" {
			return .invalid(
				diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom contains disallowed field \"\(field)\"",
				presetId: nil,
				actionId: nil
			)
		}
		guard let hostsArr = customObj["hosts"] as? [Any],
			!hostsArr.isEmpty,
			hostsArr.count <= maxHosts
		else {
			return .invalid(
				diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.hosts must have between 1 and \(maxHosts) hosts",
				presetId: nil,
				actionId: nil
			)
		}
		var hostSet = Set<String>()
		for item in hostsArr {
			guard let rawHost = item as? String else {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.hosts entries must be strings",
					presetId: nil,
					actionId: nil
				)
			}
			let normalized = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
			guard isValidHostname(normalized) else {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.hosts contains invalid hostname \"\(rawHost)\"",
					presetId: nil,
					actionId: nil
				)
			}
			hostSet.insert(normalized)
		}
		let hosts = hostSet.sorted()

		guard let placementObj = customObj["placement"] as? [String: Any],
			let kind = placementObj["kind"] as? String
		else {
			return .invalid(
				diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement must be a JSON object with a string kind",
				presetId: nil,
				actionId: nil
			)
		}

		let placement: ProjectBindingsRecord.HttpPlacement
		switch kind {
		case "bearer":
			guard placementObj.count == 1 else {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement has unexpected fields",
					presetId: nil,
					actionId: nil
				)
			}
			placement = .authorizationBearer
		case "header":
			for f in placementObj.keys where f != "kind" && f != "name" {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement has unexpected field \"\(f)\"",
					presetId: nil,
					actionId: nil
				)
			}
			guard let name = placementObj["name"] as? String else {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement.name is required",
					presetId: nil,
					actionId: nil
				)
			}
			let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
			guard isValidHeaderOrParamName(lower) else {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement.name \"\(name)\" is invalid",
					presetId: nil,
					actionId: nil
				)
			}
			placement = .header(name: lower)
		case "basic-username":
			guard placementObj.count == 1 else {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement has unexpected fields",
					presetId: nil,
					actionId: nil
				)
			}
			placement = .basicUsername
		case "basic-password":
			for f in placementObj.keys where f != "kind" && f != "username" {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement has unexpected field \"\(f)\"",
					presetId: nil,
					actionId: nil
				)
			}
			let username: String?
			if let rawUser = placementObj["username"] {
				guard let s = rawUser as? String,
					s.utf8.count <= 128,
					isSafeReasonText(s),
					!s.contains(":")
				else {
					return .invalid(
						diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement.username is invalid",
						presetId: nil,
						actionId: nil
					)
				}
				username = s.isEmpty ? nil : s
			} else {
				username = nil
			}
			placement = .basicPassword(username: username)
		case "query":
			for f in placementObj.keys where f != "kind" && f != "name" && f != "pathPrefix" {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement has unexpected field \"\(f)\"",
					presetId: nil,
					actionId: nil
				)
			}
			guard let name = placementObj["name"] as? String,
				isValidHeaderOrParamName(name)
			else {
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement.name is invalid",
					presetId: nil,
					actionId: nil
				)
			}
			let pathPrefix: String?
			if let rawPrefix = placementObj["pathPrefix"] {
				guard let s = rawPrefix as? String else {
					return .invalid(
						diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement.pathPrefix must be a string",
						presetId: nil,
						actionId: nil
					)
				}
				if case .failure(let err) = validatePath(s) {
					return .invalid(
						diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement.pathPrefix: \(err.message)",
						presetId: nil,
						actionId: nil
					)
				}
				pathPrefix = s
			} else {
				pathPrefix = nil
			}
			placement = .queryParam(name: name, pathPrefix: pathPrefix)
		default:
			return .invalid(
				diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom.placement.kind \"\(kind)\" is unsupported",
				presetId: nil,
				actionId: nil
			)
		}

		let restrictTo: BrokerRequestRestrictTo?
		if let rawRestrict = customObj["restrictTo"] {
			switch parseRestrictTo(rawRestrict) {
			case .failure(let err):
				return .invalid(
					diagnostic: "brokerRequests.\(canonicalEnv).\(key).custom: \(err.message)",
					presetId: nil,
					actionId: nil
				)
			case .success(let parsed):
				restrictTo = parsed
			}
		} else {
			restrictTo = nil
		}

		return .customHttp(
			hosts: hosts,
			placement: placement,
			restrictTo: restrictTo,
			reason: reason
		)
	}

	private struct ValidationFailure: Error {
		let message: String
	}

	private static func parseRestrictTo(_ raw: Any) -> Result<BrokerRequestRestrictTo, ValidationFailure> {
		guard let obj = raw as? [String: Any] else {
			return .failure(.init(message: "restrictTo must be a JSON object"))
		}
		for f in obj.keys where f != "methods" && f != "path" && f != "match" {
			return .failure(.init(message: "restrictTo contains unknown field \"\(f)\""))
		}
		guard let path = obj["path"] as? String else {
			return .failure(.init(message: "restrictTo.path must be a string"))
		}
		if case .failure(let err) = validatePath(path) {
			return .failure(err)
		}
		let exact: Bool
		if let rawMatch = obj["match"] {
			guard let matchStr = rawMatch as? String, matchStr == "prefix" || matchStr == "exact" else {
				return .failure(.init(message: "restrictTo.match must be \"prefix\" or \"exact\""))
			}
			exact = matchStr == "exact"
		} else {
			exact = false
		}
		let methods: [String]
		if let rawMethods = obj["methods"] {
			guard let arr = rawMethods as? [Any], !arr.isEmpty else {
				return .failure(.init(message: "restrictTo.methods must be a non-empty array of HTTP methods"))
			}
			var set = Set<String>()
			for item in arr {
				guard let method = item as? String, allowedHttpMethods.contains(method) else {
					return .failure(.init(message: "restrictTo.methods contains an unsupported HTTP method"))
				}
				set.insert(method)
			}
			methods = set.sorted()
		} else {
			methods = []
		}
		return .success(BrokerRequestRestrictTo(methods: methods, path: path, exact: exact))
	}

	private static func validatePath(_ path: String) -> Result<Void, ValidationFailure> {
		guard path.hasPrefix("/"), path.utf8.count <= maxPathBytes else {
			return .failure(.init(message: "restrictTo.path must start with '/' and be at most \(maxPathBytes) bytes"))
		}
		for b in path.utf8 {
			if b <= 0x20 || b == 0x7F || b == 0x3F || b == 0x23 || b == 0x25 || b == 0x5C {
				return .failure(.init(message: "restrictTo.path contains disallowed characters"))
			}
		}
		for seg in path.split(separator: "/", omittingEmptySubsequences: false) {
			if seg == "." || seg == ".." {
				return .failure(.init(message: "restrictTo.path must not contain dot segments"))
			}
		}
		return .success(())
	}

	private static func activeBindingFor(
		key: String,
		environment: String,
		bindings: [ProjectBindingsRecord.BindingRecord]
	) -> ProjectBindingsRecord.BindingRecord? {
		bindings.first { binding in
			guard binding.environment == environment else { return false }
			if case .disabled = binding.state { return false }
			if binding.key == key { return true }
			if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
				return discrete.allKeys.contains(key)
			}
			return false
		}
	}

	private static func canonicalPresetId(_ raw: String?) -> String? {
		guard let raw else { return nil }
		if raw == BrokerTaskCatalog.postgresqlProviderId { return raw }
		if let preset = ApiKeyProviderCatalog.presets.first(where: { $0.id == raw || $0.rustPresetId == raw }) {
			return preset.id
		}
		return raw
	}

	private static func defaultActionId(forPresetId presetId: String) -> String {
		switch presetId {
		case BrokerTaskCatalog.cloudflareProviderId: BrokerTaskCatalog.cloudflareReadDnsActionId
		case BrokerTaskCatalog.postgresqlProviderId: BrokerTaskCatalog.postgresqlReadOnlyActionId
		default: BrokerTaskCatalog.defaultHttpActionId
		}
	}

	private static func tenantHostSuffix(for presetId: String) -> String? {
		switch presetId {
		case "supabase": ".supabase.co"
		case "upstash": ".upstash.io"
		case "turso": ".turso.io"
		case "algolia": ".algolia.net"
		default: nil
		}
	}

	private static func isValidHostname(_ raw: String) -> Bool {
		guard !raw.isEmpty, raw.utf8.count <= 253 else { return false }
		guard raw.utf8.allSatisfy({ $0 < 0x80 }) else { return false }
		if raw.contains("*") || raw.contains("://") || raw.contains("/") { return false }
		if raw.lowercased() != raw { return false }
		if raw.hasPrefix(".") || raw.hasSuffix(".") || raw.contains("..") { return false }
		let labels = raw.split(separator: ".", omittingEmptySubsequences: false)
		guard labels.count >= 2 else { return false }
		return labels.allSatisfy { label in
			guard !label.isEmpty, label.utf8.count <= 63 else { return false }
			guard !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
			return label.utf8.allSatisfy { b in
				(b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D
			}
		}
	}

	private static func isValidSingleLabelTenantHost(_ host: String, suffix: String) -> Bool {
		guard isValidHostname(host), host.hasSuffix(suffix) else { return false }
		let prefix = host.dropLast(suffix.count)
		return !prefix.isEmpty && !prefix.contains(".")
	}

	private static func isValidHeaderOrParamName(_ name: String) -> Bool {
		guard !name.isEmpty, name.utf8.count <= 128 else { return false }
		return name.utf8.allSatisfy { b in
			(b >= 0x41 && b <= 0x5A)
				|| (b >= 0x61 && b <= 0x7A)
				|| (b >= 0x30 && b <= 0x39)
				|| b == 0x2D || b == 0x5F || b == 0x2E
		}
	}

	private static func strictJSONInt(_ raw: Any?) -> Int? {
		guard let number = raw as? NSNumber else { return nil }
		if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
		let d = number.doubleValue
		guard d.isFinite, floor(d) == d, d >= 0, d <= Double(Int.max) else { return nil }
		return Int(d)
	}

	private static func normalizedPlacementStrings(_ placements: [ProjectBindingsRecord.HttpPlacement]) -> [String] {
		placements.map { p in
			switch p {
			case .authorizationBearer: "Authorization: Bearer"
			case .rawAuthorization: "Authorization"
			case .authorizationScheme(let scheme): "Authorization: \(scheme)"
			case .header(let name): "Header: \(name.lowercased())"
			case .basicUsername: "HTTP Basic (username)"
			case .basicPassword: "HTTP Basic (password)"
			case .queryParam(let name, _): "Query: \(name)"
			case .websocketJsonField(let prefix, _, _): "WebSocket JSON (\(prefix))"
			}
		}.sorted()
	}

	private static func normalizedPathPolicyKey(_ policy: ProjectBindingsRecord.HttpPathPolicy) -> String {
		switch policy {
		case .denyList(let denied):
			if denied.isEmpty { return "deny:" }
			let items = denied.map { formatRule($0) }.sorted().joined(separator: ";")
			return "deny:\(items)"
		case .allowList(let allowed):
			let items = allowed.map { formatRule($0) }.sorted().joined(separator: ";")
			return "allow:\(items)"
		}
	}

	private static func formatRule(_ rule: ProjectBindingsRecord.HttpPathRule) -> String {
		let methods = rule.methods.map { $0.uppercased() }.sorted().joined(separator: ",")
		return "\(methods)|\(rule.pathPrefix)|\(rule.exact ? "exact" : "prefix")"
	}

	private static func fingerprint(for proposal: BrokerRequestProposal, environment: String) -> String {
		switch proposal {
		case .postgresql(let pg):
			return "pg:\(environment):\(pg.actionId)"
		case .http(let http):
			let preset = canonicalPresetId(http.presetId) ?? "custom"
			let hosts = http.hosts.map { $0.lowercased() }.sorted().joined(separator: ",")
			let placements = normalizedPlacementStrings(http.placements).joined(separator: ",")
			let policy = normalizedPathPolicyKey(http.pathPolicy)
			return "http:\(environment):\(preset):\(hosts):\(placements):\(policy)"
		}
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
