import Foundation

/// A key's route through LPM in one environment: the approved binding, the
/// lpm.json request for it, and the state the two make together.
struct VaultBrokerRoute: Equatable, Sendable {
	enum State: Equatable, Sendable {
		/// Approved and in use.
		case open
		/// Approved, while lpm.json asks for a scope that isn't approved yet.
		case changePending
		/// The Agent holds the credential back after a security alert.
		case held(reason: String)
		/// Turned off: the app gets no stand-in for it.
		case off
		/// lpm.json asks for it, and no credential is stored for it yet.
		case needsKey
		/// lpm.json asks for it, while the key is still stored as an ordinary value.
		case requested
		/// lpm.json asks for it in a way Vault can't use.
		case invalid(diagnostic: String)
	}

	let state: State
	/// Where the credential goes, when the binding or the request names it.
	let destination: String?
	/// Whether the environment stores the key as an ordinary value.
	let storesValue: Bool
	let binding: ProjectBindingsRecord.BindingRecord?
	let request: ResolvedBrokerRequest?

	/// A key lpm.json asks for that the environment neither stores nor brokers, which the table still lists.
	var isUnstored: Bool { binding == nil && !storesValue }
}

enum BrokerRoutes {
	/// Every key in `environment` with a binding or an lpm.json request, by key.
	/// A PostgreSQL binding's discrete keys share its route.
	static func routes(
		in environment: String,
		project: VaultProject,
		folder: String,
		protection: ProtectionRecord?,
		bindings: [ProjectBindingsRecord.BindingRecord],
		schemaOverview: ProjectEnvSchemaOverview?
	) -> [String: VaultBrokerRoute] {
		let requests = BrokerRequests.requests(
			inEnvironment: environment,
			project: project,
			folder: folder,
			protection: protection,
			brokeredBindings: bindings,
			schemaOverview: schemaOverview
		)
		var requestsByKey: [String: ResolvedBrokerRequest] = [:]
		requestsByKey.reserveCapacity(requests.count)
		for request in requests { requestsByKey[request.key] = request }

		var routes: [String: VaultBrokerRoute] = [:]
		for binding in bindings where binding.environment == environment {
			var keys = [binding.key]
			if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
				keys.append(contentsOf: discrete.allKeys)
			}
			let request = requestsByKey[binding.key]
			let state: VaultBrokerRoute.State = switch binding.state {
			case .disabled: .off
			case .held(let reason): .held(reason: reason)
			case .active: request?.status == .pendingScopeChange ? .changePending : .open
			}
			let destination = BrokerScope(binding: binding).destinationText
			for key in keys {
				routes[key] = VaultBrokerRoute(
					state: state,
					destination: destination,
					storesValue: project.value(for: key, in: environment) != nil,
					binding: binding,
					request: key == binding.key ? request : nil
				)
			}
		}
		for (key, request) in requestsByKey where routes[key] == nil {
			let storesValue = project.value(for: key, in: environment) != nil
			let state: VaultBrokerRoute.State = switch request.status {
			case .invalid: .invalid(diagnostic: request.diagnostic ?? "lpm.json’s request for this key can’t be used.")
			case .prepared, .missingInput, .active, .pendingScopeChange: storesValue ? .requested : .needsKey
			}
			routes[key] = VaultBrokerRoute(
				state: state,
				destination: destination(of: request),
				storesValue: storesValue,
				binding: nil,
				request: request
			)
		}
		return routes
	}

	/// The environments where lpm.json asks for a scope one of the project's approved bindings doesn't have.
	static func environmentsWithPendingChanges(
		project: VaultProject,
		folder: String,
		protection: ProtectionRecord?,
		bindings: [ProjectBindingsRecord.BindingRecord],
		schemaOverview: ProjectEnvSchemaOverview?
	) -> Set<String> {
		guard !bindings.isEmpty else { return [] }
		let document = BrokerRequests.loadFromFolder(folder)
		guard case .parsed = document else { return [] }
		var environments: Set<String> = []
		for binding in bindings where binding.state == .active && !environments.contains(binding.environment) {
			let request = BrokerRequests.evaluate(
				document: document,
				key: binding.key,
				environment: binding.environment,
				project: project,
				protection: protection,
				brokeredBindings: bindings,
				schemaOverview: schemaOverview
			)
			if request?.status == .pendingScopeChange { environments.insert(binding.environment) }
		}
		return environments
	}

	/// Where a request sends its credential: what its proposal names or, before
	/// a missing input completes it, the preset's fixed host.
	private static func destination(of request: ResolvedBrokerRequest) -> String? {
		if let proposal = request.proposal {
			return BrokerScope(proposal: proposal, environment: request.canonicalEnvironment).destinationText
		}
		guard let presetId = request.presetId,
			let preset = ApiKeyProviderCatalog.presets.first(where: { $0.id == presetId || $0.rustPresetId == presetId }),
			!preset.requiresTenantHost
		else { return nil }
		return preset.defaultHosts.first
	}
}
