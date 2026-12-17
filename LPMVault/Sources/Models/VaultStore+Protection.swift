import CryptoKit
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

	func brokerBindings(for projectId: String) -> [ProjectBindingsRecord.BindingRecord] {
		brokerBindingsByProject[projectId]?.bindings ?? []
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
			|| publicKeys(in: projectId).contains(key)
		{
			return .publicValue
		}
		return .hidden
	}

	func reviewCandidates(for project: VaultProject, environment: String) -> [VaultKeyReviewSuggestion] {
		guard let record = protectionRecords[project.id] else { return [] }
		let values = project.environments[environment] ?? [:]
		let alreadyPublic = Set(record.`public`[environment] ?? [])
		let brokeredKeys = Set(brokerBindings(for: project.id).filter { $0.environment == environment }.map(\.key))
		let schemaPublic = publicKeys(in: project.id)
		let dismissed = dismissedReviewKeysByProject[project.id] ?? []
		return VaultSecretClassifier.reviewSuggestions(
			environment: environment,
			values: values,
			existingPublic: alreadyPublic,
			brokeredKeys: brokeredKeys,
			schemaPublicHints: schemaPublic
		).filter { !dismissed.contains($0.key) }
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
		let protectionResult = await persistence.protectionRecord(vaultId: projectId)
		let bindingsResult = await persistence.brokerBindings(vaultId: projectId)
		guard isUnlocked else { return }
		if case .success(let record) = protectionResult {
			protectionRecords[projectId] = record
		}
		if case .success(let bindings) = bindingsResult {
			brokerBindingsByProject[projectId] = bindings
		}
	}

	/// Turns secret hiding on or off for `project`. Inside the unlocked Vault app
	/// this asks no extra Touch ID; turning off refuses while brokered bindings exist.
	@discardableResult
	func setProjectHidingEnabled(_ enabled: Bool, for project: VaultProject) async -> Result<Void, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		isUpdatingProtection = true
		protectionActionError = nil
		defer { isUpdatingProtection = false }

		if enabled {
			let existing = protectionRecords[project.id]
			let nextGen = (existing?.generation ?? 0) + 1
			var publicMap = existing?.`public` ?? [:]
			if existing == nil {
				let schemaPublic = publicKeys(in: project.id)
				for (envName, values) in project.environments {
					var pubKeys = Set<String>()
					for (key, value) in values {
						if VaultSecretClassifier.hasPublicPrefix(key)
							|| schemaPublic.contains(key)
							|| VaultSecretClassifier.isSettingShaped(value)
						{
							pubKeys.insert(key)
						}
					}
					if !pubKeys.isEmpty {
						publicMap[envName] = pubKeys.sorted()
					}
				}
			}
			let record = ProtectionRecord(
				vaultId: project.id,
				generation: nextGen,
				public: publicMap,
				destinations: existing?.destinations ?? []
			)
			let result = await persistence.enableProtection(vaultId: project.id, record: record, home: lpmHome)
			switch result {
			case .success(let saved):
				protectionRecords[project.id] = saved
				notifyAgentVaultInvalidated(vaultId: project.id, generation: saved.generation)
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
			let previousGen = protectionRecords[project.id]?.generation ?? 0
			let result = await persistence.disableProtection(vaultId: project.id)
			switch result {
			case .success:
				protectionRecords.removeValue(forKey: project.id)
				notifyAgentVaultInvalidated(vaultId: project.id, generation: previousGen + 1)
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
		var updated = existing
		updated.generation += 1
		var publicSet = Set(updated.`public`[environment] ?? [])
		publicSet.formUnion(keys)
		updated.`public`[environment] = publicSet.sorted()

		let result = await persistence.enableProtection(vaultId: project.id, record: updated, home: lpmHome)
		switch result {
		case .success(let saved):
			protectionRecords[project.id] = saved
			dismissedReviewKeysByProject[project.id, default: []].formUnion(keys)
			notifyAgentVaultInvalidated(vaultId: project.id, generation: saved.generation)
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
		switch result {
		case .success(let saved):
			protectionRecords[project.id] = saved
			notifyAgentVaultInvalidated(vaultId: project.id, generation: saved.generation)
			return .success(())
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	func dismissReviewBanner(for projectId: String, keys: [String]) {
		dismissedReviewKeysByProject[projectId, default: []].formUnion(keys)
	}

	/// Executes the Level-3 conversion & purge transaction and reloads the project.
	@discardableResult
	func convertToBrokered(_ request: VaultBrokerConversionRequest) async -> Result<VaultBrokerConversionResult, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		isUpdatingProtection = true
		protectionActionError = nil
		defer { isUpdatingProtection = false }

		let result = await persistence.convertToBrokered(request)
		switch result {
		case .success(let outcome):
			brokerBindingsByProject[request.vaultId] = outcome.bindings
			if case .success(let reloaded?) = await persistence.loadProject(vaultId: request.vaultId),
				let index = projects.firstIndex(where: { $0.id == request.vaultId })
			{
				projects[index] = reloaded
			}
			notifyAgentVaultInvalidated(vaultId: request.vaultId, generation: outcome.bindings.generation)
			return .success(outcome)
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	/// Widens or updates an existing brokered binding's rules without retyping
	/// the secret or prompting for extra Touch ID inside the unlocked app.
	@discardableResult
	func updateBrokeredBinding(
		_ binding: ProjectBindingsRecord.BindingRecord,
		for project: VaultProject
	) async -> Result<ProjectBindingsRecord, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		isUpdatingProtection = true
		protectionActionError = nil
		defer { isUpdatingProtection = false }

		let result = await persistence.updateBrokeredBinding(vaultId: project.id, binding: binding)
		switch result {
		case .success(let updated):
			brokerBindingsByProject[project.id] = updated
			notifyAgentVaultInvalidated(vaultId: project.id, generation: updated.generation)
			return .success(updated)
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	/// Removes a brokered binding without extra Touch ID inside the unlocked app.
	@discardableResult
	func removeBrokeredBinding(vaultId: String, bindingId: String) async -> Result<Void, Error> {
		guard isUnlocked else {
			return .failure(VaultSyncError("Unlock LPM Vault first."))
		}
		isUpdatingProtection = true
		protectionActionError = nil
		defer { isUpdatingProtection = false }

		let previousGen = brokerBindingsByProject[vaultId]?.generation ?? 0
		let result = await persistence.removeBrokeredBinding(vaultId: vaultId, bindingId: bindingId)
		switch result {
		case .success:
			await loadProtectionAndBrokerState(for: vaultId)
			let nextGen = brokerBindingsByProject[vaultId]?.generation ?? (previousGen + 1)
			notifyAgentVaultInvalidated(vaultId: vaultId, generation: nextGen)
			return .success(())
		case .failure(let err):
			protectionActionError = err.localizedDescription
			return .failure(err)
		}
	}

	// MARK: - Browser pairing allowance (always asks for Touch ID)

	/// Approves a 10-minute browser pairing allowance in the shared Keychain group.
	/// Always asks for Touch ID because pairing sends credentials/access off the Mac.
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
		let expiresAt = UInt64(Date().timeIntervalSince1970) + ttlSeconds
		let result = await persistence.writePairingAllowance(
			code: code,
			principal: principal,
			origin: origin,
			expiresAt: expiresAt
		)
		switch result {
		case .success:
			return .success(())
		case .failure(let err):
			return .failure(err)
		}
	}

	// MARK: - LPM Vault Agent management

	func refreshAgentState() async {
		guard isUnlocked else { return }
		isRefreshingAgentState = true
		defer { isRefreshingAgentState = false }
		let client = agentManageClient
		let task = Task.detached(priority: .userInitiated) { () -> Result<AgentManageSnapshot, AgentManageError> in
			do { return .success(try client.listState()) }
			catch let err as AgentManageError { return .failure(err) }
			catch { return .failure(.unavailable) }
		}
		let result = await task.value
		guard isUnlocked else { return }
		switch result {
		case .success(let snapshot):
			agentSnapshot = snapshot
			agentManageError = nil
		case .failure(let err):
			agentManageError = Self.describeAgentManageError(err)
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
		let client = agentManageClient
		let homeDigest = Self.lpmHomeDigest(lpmHome)
		let task = Task.detached(priority: .userInitiated) { () -> Result<[AgentSessionLogEntry], AgentManageError> in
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
		return await task.value
	}

	private func runAgentManageAction(
		_ action: @escaping @Sendable (any AgentManaging) throws -> AgentManageResponse
	) async {
		guard isUnlocked else { return }
		let client = agentManageClient
		let task = Task.detached(priority: .userInitiated) { () -> Result<AgentManageResponse, AgentManageError> in
			do { return .success(try action(client)) }
			catch let err as AgentManageError { return .failure(err) }
			catch { return .failure(.unavailable) }
		}
		let result = await task.value
		guard isUnlocked else { return }
		switch result {
		case .success(let response):
			if let state = response.state {
				agentSnapshot = state
			}
			agentManageError = nil
		case .failure(let err):
			agentManageError = Self.describeAgentManageError(err)
		}
	}

	private func notifyAgentVaultInvalidated(vaultId: String, generation: UInt64) {
		let client = agentManageClient
		Task.detached(priority: .utility) {
			_ = try? client.invalidateVault(vaultId: vaultId, newGeneration: generation)
		}
	}

	static func lpmHomeDigest(_ home: LPMHome) -> String {
		let digest = SHA256.hash(data: Data(home.url.path.utf8))
		return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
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
