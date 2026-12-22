import CryptoKit
import Darwin
import Foundation

extension VaultStore {
	private static let agentOnboardingKey = "lpm-vault-agent-onboarding-completed"

	/// Minimum LPM CLI version that understands `protected` v1 and `brokered` v1 markers.
	static let minimumProtectionCLIVersion = "0.91.0"

	var hasCompletedAgentOnboarding: Bool {
		preferences.bool(forKey: Self.agentOnboardingKey)
	}

	func markAgentOnboardingCompleted() {
		preferences.set(true, forKey: Self.agentOnboardingKey)
	}

	func isProjectProtected(_ projectId: String) -> Bool {
		protectionRecords[projectId] != nil
	}

	func hasLoadedProtectionState(for projectId: String) -> Bool {
		protectionLoadStates[projectId] == .loaded
	}

	func effectiveVaultGeneration(for projectId: String) -> UInt64 {
		let protGen = protectionRecords[projectId]?.generation ?? 0
		let bindingsGen = brokerBindingsByProject[projectId]?.generation ?? 0
		return Self.combineGenerations(protection: protGen, bindings: bindingsGen)
	}

	/// Matches `AgentService.combineGenerations(protection:bindings:)` so
	/// `invalidate_vault` and cached approval windows share one generation space.
	static func combineGenerations(protection: UInt64, bindings: UInt64) -> UInt64 {
		if protection == 0 && bindings == 0 {
			return 0
		}
		var raw = Data(capacity: 16)
		var p = protection.littleEndian
		var b = bindings.littleEndian
		withUnsafeBytes(of: &p) { raw.append(contentsOf: $0) }
		withUnsafeBytes(of: &b) { raw.append(contentsOf: $0) }
		let digest = SHA256.hash(data: raw)
		var value: UInt64 = 0
		for byte in digest.prefix(8) {
			value = (value << 8) | UInt64(byte)
		}
		return max(1, value)
	}

	func brokerBindings(for projectId: String) -> [ProjectBindingsRecord.BindingRecord] {
		brokerBindingsByProject[projectId]?.bindings ?? []
	}

	func brokeredKeys(in environment: String, projectId: String) -> Set<String> {
		var keys = Set<String>()
		for binding in brokerBindings(for: projectId) where binding.environment == environment {
			if case .disabled = binding.state { continue }
			keys.insert(binding.key)
			if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
				keys.formUnion(discrete.allKeys)
			}
		}
		return keys
	}

	func publicKeysInProtection(in environment: String, projectId: String) -> Set<String> {
		Set(protectionRecords[projectId]?.`public`[environment] ?? [])
	}

	func binding(for key: String, in environment: String, projectId: String) -> ProjectBindingsRecord.BindingRecord? {
		brokerBindings(for: projectId).first { binding in
			binding.environment == environment && (
				binding.key == key || {
					if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
						return discrete.allKeys.contains(key)
					}
					return false
				}()
			)
		}
	}

	struct PendingScopeChangesCacheEntry {
		let projectId: String
		let snapshotIdentity: UUID
		let protection: ProtectionRecord?
		let bindings: ProjectBindingsRecord?
		let schemaOverview: ProjectEnvSchemaOverview?
		let document: BrokerRequests.ParsedDocument
		let environments: Set<String>
	}

	struct WorkspaceContentPresentation {
		let publicKeys: Set<String>
		let valueChecks: VaultValueCheckPresentation
		let brokerRoutes: [String: VaultBrokerRoute]
		let preparedBrokerKeysByEnvironment: [String: Set<String>]
		let preparedEnvironmentsByKey: [String: Set<String>]
		let brokeredHiddenFormsByEnvironment: [String: [String: String]]
		let brokeredHiddenFormsByKey: [String: [String: String]]
		let protectionBadge: (_ key: String, _ environment: String) -> VaultKeyProtectionBadgeKind?
	}

	struct WorkspaceContentPresentationCacheEntry {
		let projectId: String
		let projectSnapshotIdentity: UUID
		let snapshotIdentity: UUID
		let environmentsOrder: [String]
		let selectedEnvironment: String
		let isMatrix: Bool
		let protectionLoadState: ProtectionLoadState?
		let protection: ProtectionRecord?
		let bindings: ProjectBindingsRecord?
		let valueCheck: ProjectEnvValueCheck?
		let schemaOverview: ProjectEnvSchemaOverview?
		let fallbackPublicKeys: Set<String>
		let document: BrokerRequests.ParsedDocument
		let presentation: WorkspaceContentPresentation
	}

	func invalidateBrokerRequestsCache(for projectId: String) {
		brokerRequestsGenerations[projectId, default: 0] &+= 1
		brokerRequestsDocuments.removeValue(forKey: projectId)
		brokerRequestsFallbackCache.removeValue(forKey: projectId)
		pendingScopeChangesCache = nil
		workspaceContentPresentationCache = nil
	}

	/// Cached `brokerRequests` document for `project`, avoiding synchronous main-thread
	/// disk syscalls during SwiftUI renders once loaded off-main-thread.
	func brokerRequestsDocument(for project: VaultProject) -> BrokerRequests.ParsedDocument {
		let folder = projectFolder(for: project)
		guard !folder.isEmpty else { return .absent }
		if let cached = brokerRequestsDocuments[project.id], cached.folder == folder {
			return cached.document
		}
		if let fallback = brokerRequestsFallbackCache[project.id], fallback.folder == folder {
			return fallback.document
		}
		let document = BrokerRequests.loadFromFolder(folder)
		if brokerRequestsFallbackCache.count >= 64 {
			brokerRequestsFallbackCache.removeAll(keepingCapacity: true)
		}
		brokerRequestsFallbackCache[project.id] = BrokerRequestsFolderCache(folder: folder, document: document)
		return document
	}

	/// Each key's route through LPM in `environment`, by key: its binding, the
	/// lpm.json request for it, and the state they make together.
	func brokerRoutes(in environment: String, of project: VaultProject) -> [String: VaultBrokerRoute] {
		BrokerRoutes.routes(
			in: environment,
			project: project,
			document: brokerRequestsDocument(for: project),
			protection: protectionRecords[project.id],
			bindings: brokerBindings(for: project.id),
			schemaOverview: keyDescriptions[project.id]?.schema?.overview
		)
	}

	/// For each of `environments`, the keys lpm.json asks for that it neither stores nor brokers, from one read of lpm.json.
	func unstoredBrokerKeys(in environments: [String], of project: VaultProject) -> [String: Set<String>] {
		let document = brokerRequestsDocument(for: project)
		guard case .parsed = document else { return [:] }
		let bindings = brokerBindings(for: project.id)
		var keys: [String: Set<String>] = [:]
		for environment in environments {
			let unstored = BrokerRoutes.unstoredKeys(in: environment, project: project, document: document, bindings: bindings)
			if !unstored.isEmpty { keys[environment] = unstored }
		}
		return keys
	}

	/// The project's environments where lpm.json asks for a scope an approved binding doesn't have yet.
	func environmentsWithPendingScopeChanges(of project: VaultProject) -> Set<String> {
		let bindingsRecord = brokerBindingsByProject[project.id]
		let bindings = bindingsRecord?.bindings ?? []
		guard !bindings.isEmpty else { return [] }
		let protection = protectionRecords[project.id]
		let schemaOverview = keyDescriptions[project.id]?.schema?.overview
		let document = brokerRequestsDocument(for: project)
		if let cached = pendingScopeChangesCache,
			cached.projectId == project.id,
			cached.snapshotIdentity == project.workspaceSnapshotIdentity,
			cached.protection == protection,
			cached.bindings == bindingsRecord,
			cached.schemaOverview == schemaOverview,
			cached.document == document
		{
			return cached.environments
		}
		let environments = BrokerRoutes.environmentsWithPendingChanges(
			project: project,
			document: document,
			protection: protection,
			bindings: bindings,
			schemaOverview: schemaOverview
		)
		pendingScopeChangesCache = PendingScopeChangesCacheEntry(
			projectId: project.id,
			snapshotIdentity: project.workspaceSnapshotIdentity,
			protection: protection,
			bindings: bindingsRecord,
			schemaOverview: schemaOverview,
			document: document,
			environments: environments
		)
		return environments
	}

	/// Memoized derived presentation for `VaultWorkspaceView.contentView`, so search typing,
	/// row selection, hover, and menu changes skip rebuilding O(K*E) maps and broker routes.
	func workspaceContentPresentation(
		for project: VaultProject,
		snapshot: VaultWorkspaceSnapshot,
		environments: [String],
		selectedEnvironment: String,
		isMatrix: Bool
	) -> WorkspaceContentPresentation {
		let loadState = protectionLoadStates[project.id]
		let protection = protectionRecords[project.id]
		let bindingsRecord = brokerBindingsByProject[project.id]
		let valueCheck = valueChecks[project.id]
		let schemaOverview = keyDescriptions[project.id]?.schema?.overview
		let fallbackPublic = (loadState == .loaded && protection == nil) ? publicKeys(in: project.id) : []
		let document = brokerRequestsDocument(for: project)

		if let cached = workspaceContentPresentationCache,
			cached.projectId == project.id,
			cached.projectSnapshotIdentity == project.workspaceSnapshotIdentity,
			cached.snapshotIdentity == snapshot.sourceIdentity,
			cached.environmentsOrder == environments,
			cached.selectedEnvironment == selectedEnvironment,
			cached.isMatrix == isMatrix,
			cached.protectionLoadState == loadState,
			cached.protection == protection,
			cached.bindings == bindingsRecord,
			cached.valueCheck == valueCheck,
			cached.schemaOverview == schemaOverview,
			cached.fallbackPublicKeys == fallbackPublic,
			cached.document == document
		{
			return cached.presentation
		}

		let bindings = bindingsRecord?.bindings ?? []
		let displayedEnvironmentSet = Set(environments)
		let routes: [String: VaultBrokerRoute] = if !isMatrix {
			BrokerRoutes.routes(
				in: selectedEnvironment,
				project: project,
				document: document,
				protection: protection,
				bindings: bindings,
				schemaOverview: schemaOverview
			)
		} else {
			[:]
		}
		let unstored: [String: Set<String>] = if isMatrix {
			if case .parsed = document {
				environments.reduce(into: [:]) { acc, env in
					let keys = BrokerRoutes.unstoredKeys(in: env, project: project, document: document, bindings: bindings)
					if !keys.isEmpty { acc[env] = keys }
				}
			} else {
				[:]
			}
		} else {
			[selectedEnvironment: Set(routes.filter { $0.value.isUnstored }.keys)]
		}

		var preparedByKey: [String: Set<String>] = [:]
		for (env, keys) in unstored where displayedEnvironmentSet.contains(env) {
			for key in keys {
				preparedByKey[key, default: []].insert(env)
			}
		}

		var brokeredHiddenFormsByEnv: [String: [String: String]] = [:]
		var brokeredHiddenFormsByKey: [String: [String: String]] = [:]
		var brokeredByEnv: [String: Set<String>] = [:]
		for binding in bindings {
			let inDisplayed = displayedEnvironmentSet.contains(binding.environment)
			brokeredHiddenFormsByEnv[binding.environment, default: [:]][binding.key] = binding.hiddenForm
			if inDisplayed {
				brokeredHiddenFormsByKey[binding.key, default: [:]][binding.environment] = binding.hiddenForm
			}
			brokeredByEnv[binding.environment, default: []].insert(binding.key)
			if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
				for discreteKey in discrete.allKeys {
					brokeredHiddenFormsByEnv[binding.environment, default: [:]][discreteKey] = binding.hiddenForm
					if inDisplayed {
						brokeredHiddenFormsByKey[discreteKey, default: [:]][binding.environment] = binding.hiddenForm
					}
					brokeredByEnv[binding.environment, default: []].insert(discreteKey)
				}
			}
		}

		let publicByEnv = protection?.`public`.mapValues(Set.init) ?? [:]
		let computedPublicKeys: Set<String>
		if loadState != .loaded {
			computedPublicKeys = []
		} else if protection != nil {
			if !isMatrix {
				var keys = publicByEnv[selectedEnvironment] ?? []
				for key in project.environments[selectedEnvironment]?.keys ?? Dictionary<String, String>().keys
					where VaultSecretClassifier.hasPublicPrefix(key)
				{
					keys.insert(key)
				}
				computedPublicKeys = keys
			} else {
				// Use live project keys if an async snapshot rebuild is still catching up.
				let allKeys: [String] = if project.workspaceSnapshotIdentity == snapshot.sourceIdentity {
					snapshot.allSecretKeys
				} else {
					Array(project.environments.values.reduce(into: Set<String>()) { $0.formUnion($1.keys) })
				}
				var keys = Set<String>()
				for key in allKeys {
					if VaultSecretClassifier.hasPublicPrefix(key) {
						keys.insert(key)
						continue
					}
					var hasAny = false
					var allPublic = true
					for (env, values) in project.environments where values[key] != nil {
						hasAny = true
						if publicByEnv[env]?.contains(key) != true {
							allPublic = false
							break
						}
					}
					if hasAny && allPublic {
						keys.insert(key)
					}
				}
				computedPublicKeys = keys
			}
		} else {
			computedPublicKeys = fallbackPublic
		}

		let hasProtection = protection != nil
		let badge: (String, String) -> VaultKeyProtectionBadgeKind? = { key, env in
			guard hasProtection else { return nil }
			if brokeredByEnv[env]?.contains(key) == true { return .throughLPM }
			if VaultSecretClassifier.hasPublicPrefix(key) || publicByEnv[env]?.contains(key) == true {
				return .publicValue
			}
			return .hidden
		}

		let presentation = WorkspaceContentPresentation(
			publicKeys: computedPublicKeys,
			valueChecks: VaultValueCheckPresentation(check: valueCheck, rules: schemaOverview, project: project),
			brokerRoutes: routes,
			preparedBrokerKeysByEnvironment: unstored,
			preparedEnvironmentsByKey: preparedByKey,
			brokeredHiddenFormsByEnvironment: brokeredHiddenFormsByEnv,
			brokeredHiddenFormsByKey: brokeredHiddenFormsByKey,
			protectionBadge: badge
		)
		workspaceContentPresentationCache = WorkspaceContentPresentationCacheEntry(
			projectId: project.id,
			projectSnapshotIdentity: project.workspaceSnapshotIdentity,
			snapshotIdentity: snapshot.sourceIdentity,
			environmentsOrder: environments,
			selectedEnvironment: selectedEnvironment,
			isMatrix: isMatrix,
			protectionLoadState: loadState,
			protection: protection,
			bindings: bindingsRecord,
			valueCheck: valueCheck,
			schemaOverview: schemaOverview,
			fallbackPublicKeys: fallbackPublic,
			document: document,
			presentation: presentation
		)
		return presentation
	}

	/// How many sessions of the project's environment the Agent has open, nil
	/// while Vault hasn't heard from the Agent.
	func activeSessionCount(projectId: String, environment: String) -> Int? {
		agentSnapshot.map { snapshot in
			snapshot.sessions.count { $0.vaultId == projectId && $0.environment == environment }
		}
	}

	/// Resolves a key's protection badge solely from Vault's authoritative
	/// `ProtectionRecord` and `ProjectBindingsRecord` (never from `lpm.json`).
	func protectionBadge(
		for key: String,
		in environment: String,
		projectId: String
	) -> VaultKeyProtectionBadgeKind? {
		guard let record = protectionRecords[projectId] else { return nil }
		if binding(for: key, in: environment, projectId: projectId) != nil {
			return .throughLPM
		}
		if VaultSecretClassifier.hasPublicPrefix(key)
			|| record.`public`[environment]?.contains(key) == true
		{
			return .publicValue
		}
		return .hidden
	}

	func unacknowledgedAlerts(for projectId: String) -> [AgentSecurityAlert] {
		(agentSnapshot?.alerts ?? []).filter { $0.vaultId == projectId && !$0.acknowledged }
	}

	var hasActiveAgentActivity: Bool {
		guard let snapshot = agentSnapshot else { return false }
		return snapshot.hasOpenApprovalsOrSessions || snapshot.unacknowledgedAlertCount > 0
	}

	var observedHostsBySelectedProject: [String] {
		guard let id = selectedProjectId else { return [] }
		return agentSnapshot?.observedHostsByVault[id] ?? []
	}

	func loadProtectionAndBrokerState(for projectId: String) async {
		guard isUnlocked else { return }
		let session = currentVaultSessionGeneration
		let nextGen = (protectionLoadGenerations[projectId] ?? 0) &+ 1
		protectionLoadGenerations[projectId] = nextGen

		let loaded = await persistence.protectionAndBrokerState(vaultId: projectId)
		guard !Task.isCancelled,
			isUnlocked,
			session == currentVaultSessionGeneration,
			protectionLoadGenerations[projectId] == nextGen
		else {
			return
		}
		switch (loaded.protection, loaded.bindings) {
		case (.success(let record), .success(let bindings)):
			protectionRecords[projectId] = record
			brokerBindingsByProject[projectId] = bindings
			protectionLoadStates[projectId] = .loaded
		default:
			protectionRecords.removeValue(forKey: projectId)
			brokerBindingsByProject.removeValue(forKey: projectId)
			protectionLoadStates[projectId] = .failed
		}
	}

	/// Turns secret hiding on or off for `project`. Turning hiding on starts
	/// with an empty `public` map so every non-prefix key starts hidden until
	/// explicitly reviewed by the user in the review banner.
	@discardableResult
	func setProjectHidingEnabled(_ enabled: Bool, for project: VaultProject) async -> Result<Void, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		let session = currentVaultSessionGeneration
		protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
		let write = writes.begin()
		protectionMutationCount += 1
		protectionActionError = nil
		defer {
			if session == currentVaultSessionGeneration {
				protectionMutationCount = max(0, protectionMutationCount - 1)
			}
			writes.end(write)
		}

		if enabled {
			let existing = protectionRecords[project.id]
			let nextGen = (existing?.generation ?? 0) + 1
			let record = ProtectionRecord(
				vaultId: project.id,
				generation: nextGen,
				public: existing?.`public` ?? [:],
				destinations: existing?.destinations ?? []
			)
			let result = await persistence.enableProtection(vaultId: project.id, record: record, home: lpmHome)
			guard isUnlocked, session == currentVaultSessionGeneration else {
				return .failure(CancellationError())
			}
			switch result {
			case .success(let saved):
				protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
				protectionRecords[project.id] = saved
				protectionLoadStates[project.id] = .loaded
				notifyAgentVaultInvalidated(vaultId: project.id, generation: effectiveVaultGeneration(for: project.id))
				return .success(())
			case .failure(let err):
				protectionActionError = err.localizedDescription
				return .failure(err)
			}
		} else {
			if !brokerBindings(for: project.id).isEmpty {
				let message = "Remove brokered credentials before turning secret hiding off."
				protectionActionError = message
				return .failure(VaultSyncError(message))
			}
			let previousGen = effectiveVaultGeneration(for: project.id)
			let result = await persistence.disableProtection(vaultId: project.id)
			guard isUnlocked, session == currentVaultSessionGeneration else {
				return .failure(CancellationError())
			}
			switch result {
			case .success:
				protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
				protectionRecords.removeValue(forKey: project.id)
				protectionLoadStates[project.id] = .loaded
				let updatedGen = effectiveVaultGeneration(for: project.id)
				notifyAgentVaultInvalidated(
					vaultId: project.id,
					generation: updatedGen == previousGen ? (previousGen ^ 1) : updatedGen
				)
				return .success(())
			case .failure(let err):
				protectionActionError = err.localizedDescription
				return .failure(err)
			}
		}
	}

	/// Marks a reviewed batch of keys as public in `environment` without extra Touch ID.
	@discardableResult
	func setKeysPublic(_ keys: Set<String>, in environment: String, for project: VaultProject) async -> Result<Void, Error> {
		guard isUnlocked, let existing = protectionRecords[project.id] else {
			return .failure(VaultSyncError("Turn on secret hiding for this project first."))
		}
		let session = currentVaultSessionGeneration
		protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
		let write = writes.begin()
		protectionMutationCount += 1
		protectionActionError = nil
		defer {
			if session == currentVaultSessionGeneration {
				protectionMutationCount = max(0, protectionMutationCount - 1)
			}
			writes.end(write)
		}

		var updated = existing
		updated.generation += 1
		var publicSet = Set(updated.`public`[environment] ?? [])
		publicSet.formUnion(keys)
		updated.`public`[environment] = publicSet.sorted()

		let result = await persistence.enableProtection(vaultId: project.id, record: updated, home: lpmHome)
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(CancellationError())
		}
		switch result {
		case .success(let saved):
			protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
			protectionRecords[project.id] = saved
			protectionLoadStates[project.id] = .loaded
			notifyAgentVaultInvalidated(vaultId: project.id, generation: effectiveVaultGeneration(for: project.id))
			return .success(())
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	/// Returns a key in `environment` to hidden status (removes it from `public`).
	@discardableResult
	func setKeyHidden(_ key: String, in environment: String, for project: VaultProject) async -> Result<Void, Error> {
		guard isUnlocked, let existing = protectionRecords[project.id] else {
			return .failure(VaultSyncError("Turn on secret hiding for this project first."))
		}
		let session = currentVaultSessionGeneration
		protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
		let write = writes.begin()
		protectionMutationCount += 1
		protectionActionError = nil
		defer {
			if session == currentVaultSessionGeneration {
				protectionMutationCount = max(0, protectionMutationCount - 1)
			}
			writes.end(write)
		}

		var updated = existing
		updated.generation += 1
		var list = updated.`public`[environment] ?? []
		list.removeAll { $0 == key }
		if list.isEmpty {
			updated.`public`.removeValue(forKey: environment)
		} else {
			updated.`public`[environment] = list
		}

		let result = await persistence.enableProtection(vaultId: project.id, record: updated, home: lpmHome)
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(CancellationError())
		}
		switch result {
		case .success(let saved):
			protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
			protectionRecords[project.id] = saved
			protectionLoadStates[project.id] = .loaded
			notifyAgentVaultInvalidated(vaultId: project.id, generation: effectiveVaultGeneration(for: project.id))
			return .success(())
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	/// Updates approved push destinations for a protected project after requiring
	/// fresh Touch ID confirmation because approving a destination allows secrets
	/// to leave this Mac.
	@discardableResult
	func updateProtectionDestinations(
		_ destinations: [ProtectionRecord.ApprovedDestination],
		for project: VaultProject
	) async -> Result<ProtectionRecord, Error> {
		guard isUnlocked, protectionRecords[project.id] != nil else {
			return .failure(VaultSyncError("Turn on secret hiding for this project first."))
		}
		let session = currentVaultSessionGeneration
		let approved = await confirmSensitiveAction(reason: "update approved destinations for \(project.name)")
		guard approved else {
			return .failure(VaultSyncError("Touch ID approval was cancelled."))
		}
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(CancellationError())
		}
		guard let currentRecord = protectionRecords[project.id] else {
			return .failure(VaultSyncError("Turn on secret hiding for this project first."))
		}
		protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
		let write = writes.begin()
		protectionMutationCount += 1
		protectionActionError = nil
		defer {
			if session == currentVaultSessionGeneration {
				protectionMutationCount = max(0, protectionMutationCount - 1)
			}
			writes.end(write)
		}

		var updated = currentRecord
		updated.generation += 1
		updated.destinations = destinations
		let result = await persistence.enableProtection(vaultId: project.id, record: updated, home: lpmHome)
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(CancellationError())
		}
		switch result {
		case .success(let saved):
			protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
			protectionRecords[project.id] = saved
			protectionLoadStates[project.id] = .loaded
			notifyAgentVaultInvalidated(vaultId: project.id, generation: effectiveVaultGeneration(for: project.id))
			return .success(saved)
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	/// Executes the Level-3 conversion & purge transaction and reloads the project.
	@discardableResult
	func convertToBrokered(_ request: VaultBrokerConversionRequest) async -> Result<VaultBrokerConversionResult, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		let session = currentVaultSessionGeneration
		protectionLoadGenerations[request.vaultId] = (protectionLoadGenerations[request.vaultId] ?? 0) &+ 1
		let write = writes.begin()
		protectionMutationCount += 1
		protectionActionError = nil
		defer {
			if session == currentVaultSessionGeneration {
				protectionMutationCount = max(0, protectionMutationCount - 1)
			}
			writes.end(write)
		}

		let result = await persistence.convertToBrokered(request)
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(CancellationError())
		}
		switch result {
		case .success(let outcome):
			protectionLoadGenerations[request.vaultId] = (protectionLoadGenerations[request.vaultId] ?? 0) &+ 1
			brokerBindingsByProject[request.vaultId] = outcome.bindings
			if case .success(let reloaded?) = await persistence.loadProject(vaultId: request.vaultId),
				isUnlocked,
				session == currentVaultSessionGeneration,
				let index = projects.firstIndex(where: { $0.id == request.vaultId })
			{
				projects[index] = reloaded
			}
			notifyAgentVaultInvalidated(vaultId: request.vaultId, generation: effectiveVaultGeneration(for: request.vaultId))
			return .success(outcome)
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	/// Widens or updates an existing brokered binding's allow-listed metadata
	/// without retyping the secret or prompting for extra Touch ID inside the unlocked app.
	@discardableResult
	func updateBrokeredBinding(
		_ binding: ProjectBindingsRecord.BindingRecord,
		for project: VaultProject
	) async -> Result<ProjectBindingsRecord, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		let session = currentVaultSessionGeneration
		protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
		let write = writes.begin()
		protectionMutationCount += 1
		protectionActionError = nil
		defer {
			if session == currentVaultSessionGeneration {
				protectionMutationCount = max(0, protectionMutationCount - 1)
			}
			writes.end(write)
		}

		let result = await persistence.updateBrokeredBinding(vaultId: project.id, binding: binding)
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(CancellationError())
		}
		switch result {
		case .success(let updated):
			protectionLoadGenerations[project.id] = (protectionLoadGenerations[project.id] ?? 0) &+ 1
			brokerBindingsByProject[project.id] = updated
			notifyAgentVaultInvalidated(vaultId: project.id, generation: effectiveVaultGeneration(for: project.id))
			return .success(updated)
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	/// Atomically replaces the stored secret for an active brokered binding and
	/// invalidates active Agent sessions so no session keeps using the old secret.
	@discardableResult
	func replaceBrokeredCredential(
		vaultId: String,
		bindingId: String,
		newSecret: SecretBytes,
		updatedBinding: ProjectBindingsRecord.BindingRecord? = nil
	) async -> Result<ProjectBindingsRecord, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		let session = currentVaultSessionGeneration
		protectionLoadGenerations[vaultId] = (protectionLoadGenerations[vaultId] ?? 0) &+ 1
		let write = writes.begin()
		protectionMutationCount += 1
		protectionActionError = nil
		defer {
			if session == currentVaultSessionGeneration {
				protectionMutationCount = max(0, protectionMutationCount - 1)
			}
			writes.end(write)
		}

		let result = await persistence.replaceBrokeredCredential(
			vaultId: vaultId,
			bindingId: bindingId,
			newSecret: newSecret,
			updatedBinding: updatedBinding
		)
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(CancellationError())
		}
		switch result {
		case .success(let updated):
			protectionLoadGenerations[vaultId] = (protectionLoadGenerations[vaultId] ?? 0) &+ 1
			brokerBindingsByProject[vaultId] = updated
			notifyAgentVaultInvalidated(vaultId: vaultId, generation: effectiveVaultGeneration(for: vaultId))
			return .success(updated)
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	/// Reads a single active brokered binding's secret bytes strictly for
	/// temporary local display inside the unlocked Vault sidebar.
	func revealBrokeredCredential(
		vaultId: String,
		bindingId: String
	) async -> Result<SecretBytes, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		let session = currentVaultSessionGeneration
		let result = await persistence.revealBrokeredCredential(vaultId: vaultId, bindingId: bindingId)
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(CancellationError())
		}
		switch result {
		case .success(let secret):
			return .success(secret)
		case .failure(let err):
			return .failure(err)
		}
	}

	/// Removes a brokered binding without extra Touch ID inside the unlocked app.
	@discardableResult
	func removeBrokeredBinding(vaultId: String, bindingId: String) async -> Result<Void, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		let session = currentVaultSessionGeneration
		protectionLoadGenerations[vaultId] = (protectionLoadGenerations[vaultId] ?? 0) &+ 1
		let write = writes.begin()
		protectionMutationCount += 1
		protectionActionError = nil
		defer {
			if session == currentVaultSessionGeneration {
				protectionMutationCount = max(0, protectionMutationCount - 1)
			}
			writes.end(write)
		}

		let previousGen = effectiveVaultGeneration(for: vaultId)
		let result = await persistence.removeBrokeredBinding(vaultId: vaultId, bindingId: bindingId)
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(CancellationError())
		}
		switch result {
		case .success:
			await loadProtectionAndBrokerState(for: vaultId)
			let updatedGen = effectiveVaultGeneration(for: vaultId)
			let nextGen = updatedGen == previousGen ? (previousGen ^ 1) : updatedGen
			notifyAgentVaultInvalidated(vaultId: vaultId, generation: nextGen)
			return .success(())
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	// MARK: - Browser pairing allowance (always asks for Touch ID)

	/// Approves a browser pairing allowance (capped to 10 minutes) in the shared
	/// Keychain group. Always asks for Touch ID because pairing authorizes off-Mac access.
	@discardableResult
	func authorizeAndWriteBrowserPairingAllowance(
		code: String,
		principal: String,
		origin: String,
		ttlSeconds: UInt64 = 600
	) async -> Result<Void, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		let approved = await confirmSensitiveAction(reason: "approve browser pairing for \(origin)")
		guard approved else {
			return .failure(VaultSyncError("Touch ID approval was cancelled."))
		}
		let session = currentVaultSessionGeneration
		let write = writes.begin()
		defer { writes.end(write) }
		let clampedTtl = min(ttlSeconds, 600)
		let expiresAt = UInt64(Date().timeIntervalSince1970) + clampedTtl
		let result = await persistence.writePairingAllowance(
			code: code,
			principal: principal,
			origin: origin,
			expiresAt: expiresAt
		)
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(CancellationError())
		}
		switch result {
		case .success:
			return .success(())
		case .failure(let err):
			return .failure(err)
		}
	}

	// MARK: - LPM Vault Agent management

	/// Silently refreshes Agent state and retries deferred update re-registration
	/// after unlock when the background helper is enabled.
	func refreshAgentStateOnUnlock() async {
		guard isUnlocked else { return }
		let session = currentVaultSessionGeneration
		let status = await BlockingWork.run { AgentRegistrationService.shared.status }
		guard !Task.isCancelled, isUnlocked, session == currentVaultSessionGeneration, status == .enabled else {
			return
		}
		let client = agentManageClient
		await BlockingWork.run {
			_ = try? AgentRegistrationService.shared.reregisterAfterUpdateIfIdle(manageClient: client)
		}
		guard !Task.isCancelled, isUnlocked, session == currentVaultSessionGeneration else { return }
		await refreshAgentState(suppressUnavailableError: true)
	}

	/// Reads the Agent's state for a view that just appeared, unless a read is already under
	/// way, whose answer it then shares, so several routes appearing at once ask once.
	func refreshAgentStateUnlessRefreshing() async {
		guard activeAgentRefreshCount == 0 else { return }
		await refreshAgentState(suppressUnavailableError: true)
	}

	func refreshAgentState(suppressUnavailableError: Bool = false) async {
		guard isUnlocked else { return }
		let session = currentVaultSessionGeneration
		agentSnapshotGeneration &+= 1
		let gen = agentSnapshotGeneration
		activeAgentRefreshCount += 1
		isRefreshingAgentState = true
		defer {
			if session == currentVaultSessionGeneration {
				activeAgentRefreshCount = max(0, activeAgentRefreshCount - 1)
				isRefreshingAgentState = activeAgentRefreshCount > 0
			}
		}
		let client = agentManageClient
		let result: Result<AgentManageSnapshot, AgentManageError> = await BlockingWork.run {
			do { return .success(try client.listState()) }
			catch let err as AgentManageError { return .failure(err) }
			catch { return .failure(.unavailable) }
		}
		guard !Task.isCancelled,
			isUnlocked,
			session == currentVaultSessionGeneration,
			agentSnapshotGeneration == gen
		else {
			return
		}
		switch result {
		case .success(let snapshot):
			// An unchanged answer leaves every view that reads it as it is.
			if agentSnapshot != snapshot { agentSnapshot = snapshot }
			agentManageError = nil
		case .failure(let err):
			if suppressUnavailableError && err == .unavailable {
				agentSnapshot = nil
			} else {
				agentManageError = Self.describeAgentManageError(err)
			}
		}
	}

	func revokeAgentWindow(_ windowId: String) async {
		await runAgentManageAction { try $0.revokeWindow(windowId) }
	}

	func revokeAllAgentWindows(vaultId: String? = nil) async {
		await runAgentManageAction { try $0.revokeAllWindows(vaultId: vaultId) }
	}

	func revokeAgentSession(_ sessionId: String) async {
		await runAgentManageAction { try $0.revokeSession(sessionId) }
	}

	func revokeAllAgentSessions(vaultId: String? = nil) async {
		await runAgentManageAction { try $0.revokeAllSessions(vaultId: vaultId) }
	}

	func releaseHeldBinding(vaultId: String, bindingId: String) async {
		await runAgentManageAction { try $0.releaseHeldBinding(vaultId: vaultId, bindingId: bindingId) }
	}

	func acknowledgeAgentAlert(_ alertId: String) async {
		await runAgentManageAction { try $0.acknowledgeAlert(alertId) }
	}

	func fetchSessionLog(
		vaultId: String? = nil,
		sessionId: String? = nil,
		limit: UInt32 = 200
	) async -> Result<[AgentSessionLogEntry], AgentManageError> {
		guard isUnlocked else {
			return .failure(.unavailable)
		}
		let session = currentVaultSessionGeneration
		let client = agentManageClient
		let homeDigest = Self.lpmHomeDigest(lpmHome)
		let result: Result<[AgentSessionLogEntry], AgentManageError> = await BlockingWork.run {
			do {
				return .success(try client.querySessionLog(
					homeDigest: homeDigest,
					vaultId: vaultId,
					sessionId: sessionId,
					limit: limit
				))
			} catch let err as AgentManageError {
				return .failure(err)
			} catch {
				return .failure(.unavailable)
			}
		}
		guard isUnlocked, session == currentVaultSessionGeneration else {
			return .failure(.unavailable)
		}
		return result
	}

	private func runAgentManageAction(
		_ action: @escaping @Sendable (any AgentManaging) throws -> AgentManageResponse
	) async {
		guard isUnlocked else { return }
		let session = currentVaultSessionGeneration
		let client = agentManageClient
		let result: Result<AgentManageResponse, AgentManageError> = await BlockingWork.run {
			do { return .success(try action(client)) }
			catch let err as AgentManageError { return .failure(err) }
			catch { return .failure(.unavailable) }
		}
		guard !Task.isCancelled, isUnlocked, session == currentVaultSessionGeneration else { return }
		switch result {
		case .success(let response):
			if let state = response.state {
				agentSnapshotGeneration &+= 1
				agentSnapshot = state
				agentManageError = nil
			} else {
				await refreshAgentState()
			}
		case .failure(let err):
			agentManageError = Self.describeAgentManageError(err)
		}
	}

	func notifyAgentVaultInvalidated(vaultId: String, generation: UInt64) {
		let session = currentVaultSessionGeneration
		let nextSeq = (agentVaultInvalidationGenerations[vaultId] ?? 0) &+ 1
		agentVaultInvalidationGenerations[vaultId] = nextSeq
		let client = agentManageClient
		Task { [weak self] in
			let outcome: Result<Void, AgentManageError> = await BlockingWork.run {
				do {
					_ = try client.invalidateVault(vaultId: vaultId, newGeneration: generation)
					return .success(())
				} catch let err as AgentManageError {
					return .failure(err)
				} catch {
					return .failure(.unavailable)
				}
			}
			guard let self,
				self.isUnlocked,
				session == self.currentVaultSessionGeneration,
				self.agentVaultInvalidationGenerations[vaultId] == nextSeq
			else {
				return
			}
			if case .failure(let err) = outcome, err != .unavailable {
				self.agentManageError = "Couldn’t notify LPM Vault Agent of policy change: \(Self.describeAgentManageError(err))"
			}
		}
	}

	/// Full 64-character lowercase SHA-256 hex digest matching Rust `HomeScope.home_digest`.
	/// Resolves `/tmp`, `/var`, and `/etc` symlinks via `realpath(3)` (matching Rust
	/// `std::fs::canonicalize`) even when the leaf directory has not yet been created.
	static func lpmHomeDigest(_ home: LPMHome) -> String {
		let canonicalPath = canonicalizePath(home.url.path)
		let digest = SHA256.hash(data: Data(canonicalPath.utf8))
		return digest.map { String(format: "%02x", $0) }.joined()
	}

	private static func canonicalizePath(_ rawPath: String) -> String {
		var current = URL(fileURLWithPath: rawPath).standardizedFileURL
		var trailing: [String] = []
		while true {
			if let resolved = resolveRealpath(current.path) {
				var url = URL(fileURLWithPath: resolved)
				for component in trailing.reversed() {
					url.appendPathComponent(component)
				}
				return url.path
			}
			let parent = current.deletingLastPathComponent()
			if parent.path == current.path {
				return URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
			}
			trailing.append(current.lastPathComponent)
			current = parent
		}
	}

	private static func resolveRealpath(_ path: String) -> String? {
		guard let cResolved = Darwin.realpath(path, nil) else { return nil }
		defer { Darwin.free(cResolved) }
		return String(cString: cResolved)
	}

	static func describeAgentManageError(_ error: AgentManageError) -> String {
		switch error {
		case .unavailable:
			return "LPM Vault Agent isn’t running. Turn it on in Settings → CLI or System Settings → Login Items & Extensions."
		case .impostor:
			return "Another program is answering for LPM Vault’s helper. Re-register LPM Vault Agent in Settings → CLI."
		case .incompatible(let detail):
			return "LPM Vault Agent is incompatible: \(detail)"
		case .timedOut:
			return "LPM Vault Agent did not respond in time."
		case .refused(_, let message):
			return message
		}
	}
}
