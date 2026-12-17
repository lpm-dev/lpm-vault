import Darwin
import Foundation
import Security

/// Request to convert one or more keys in a project to Level-3 brokered
/// credentials with crash-safe staging, purge, and post-condition verification.
struct VaultBrokerConversionRequest: Sendable {
	let vaultId: String
	let projectLabel: String
	/// Bindings to add or update; newly added bindings are staged disabled
	/// before the shared-group journaled purge and activated afterward.
	let bindings: [ProjectBindingsRecord.BindingRecord]
	/// Raw secret bytes for each binding ID in `bindings`.
	let secrets: [BrokeredEngine.CredentialEntry]
	/// Additional variable names per environment that hold the same decoded
	/// login/secret and must be removed from the values item together.
	var aliasKeysByEnvironment: [String: [String]] = [:]
	/// Extra secret tokens/values to purge from personal overrides and history.
	var purgeValues: [SecretBytes] = []
	var purgeTokens: [SecretBytes] = []
	/// LPM home used to clean up legacy encrypted vault files (`vaults/{id}.enc`).
	var home: LPMHome = .current
}

/// Outcome of a verified Level-3 conversion & purge transaction.
struct VaultBrokerConversionResult: Equatable, Sendable {
	let bindings: ProjectBindingsRecord
	let mirror: BrokeredMirror
	let removedRawKeys: [String: [String]]
	let purgedOverrideKeys: [OverridesEngine.PurgedKey]
	let historyEntriesPurged: Int
	let cacheHmacRotated: Bool
}

/// Format v2 protection & brokered payload attached to a project restore.
struct VaultProtectedRestorePayload: Sendable {
	let protection: ProtectionRecord?
	let brokerBindings: ProjectBindingsRecord?
	let brokerCredentials: [BackupKeys.BrokerCredential]
}

extension SharedKeychainStore {
	/// Reads a project's shared-group `protection` record if present.
	func readSharedProtectionUnlocked(vaultId: String) throws -> ProtectionRecord? {
		let account = try engine { try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.protectionKind, vaultId: vaultId) }
		guard let data = try readUnlocked(account: account) else { return nil }
		do {
			return try ProtectionRecord.parse(vaultId: vaultId, data: data)
		} catch {
			throw KeychainStoreError.brokered(code: error.code, message: error.message)
		}
	}

	/// Reads a project's shared-group `brokered` mirror if present.
	func readSharedBrokeredMirrorUnlocked(vaultId: String) throws -> Data? {
		let account = try engine { try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.brokeredKind, vaultId: vaultId) }
		return try readUnlocked(account: account)
	}

	/// Enables or updates secret hiding (`protected` v1 + `protection` record)
	/// in crash-safe order: authoritative broker copy first, then active
	/// `protected` marker listing `["protection", "brokered"]`, then shared
	/// `protection` record. Also removes any legacy `~/.lpm/vaults/{id}.enc`.
	func enableProtection(
		vaultId: String,
		record: ProtectionRecord,
		home: LPMHome = .current
	) throws -> ProtectionRecord {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			guard try listingUnlocked()[vaultId] != nil else {
				throw KeychainStoreError.status(operation: "verify values item for protection", code: errSecItemNotFound)
			}
			let currentMarker = try markerUnlocked(vaultId)
			let currentShared = try? readSharedProtectionUnlocked(vaultId: vaultId)
			let currentBroker = try brokerStore?.readProtection(vaultId: vaultId)
			let maxExistingGeneration = max(currentShared?.generation ?? 0, currentBroker?.generation ?? 0)
			if maxExistingGeneration > 0, record.generation <= maxExistingGeneration {
				throw KeychainStoreError.brokered(
					code: "protection.generation_not_monotonic",
					message: "Protection record generation \(record.generation) must exceed current generation \(maxExistingGeneration)."
				)
			}

			let steps: [ProtectionMarkerPlanner.PlannedStep]
			do {
				steps = try ProtectionMarkerPlanner.planEnable(
					vaultId: vaultId,
					currentMarker: currentMarker,
					currentRecord: currentShared,
					record: record
				)
			} catch let error as BrokeredEngine.Failure {
				throw KeychainStoreError.brokered(code: error.code, message: error.message)
			}

			try brokerStore?.writeProtection(record)
			for step in steps {
				let mutations: [VaultKeychainMutation] =
					step.writes.map { .write(account: $0.account, data: $0.data) }
					+ step.deletes.map { .delete(account: $0) }
				try applyVaultTransaction(mutations, history: nil)
			}
			Self.removeLegacyVaultFile(vaultId: vaultId, home: home)
			return record
		}
	}

	/// Turns secret hiding off in crash-safe order: refuses while `brokered`
	/// feature or broker bindings exist, marks `protected` `state: "removing"`,
	/// deletes `protection` before removing `protected` / marker, then deletes
	/// the broker-group authoritative copy.
	func disableProtection(vaultId: String) throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			if let bindings = try brokerStore?.readBindings(vaultId: vaultId), !bindings.record.bindings.isEmpty {
				throw KeychainStoreError.brokered(
					code: "protection.brokered_still_active",
					message: "Disable brokered credentials before turning secret protection off."
				)
			}
			guard let currentMarker = try markerUnlocked(vaultId) else {
				_ = try brokerStore?.deleteProtection(vaultId: vaultId)
				return
			}
			let inventory = try projectNamesUnlocked(vaultId)
			let (removingMarker, resumePlan): (Data, CompanionEngine.Plan)
			do {
				(removingMarker, resumePlan) = try ProtectionMarkerPlanner.planDisable(
					vaultId: vaultId,
					currentMarker: currentMarker,
					inventory: inventory
				)
			} catch let error as BrokeredEngine.Failure {
				throw KeychainStoreError.brokered(code: error.code, message: error.message)
			}
			let markerAccount = try markerAccountName(vaultId)
			try applyVaultTransaction([.write(account: markerAccount, data: removingMarker)], history: nil)
			try executeCompanionPlanUnlocked(resumePlan, vaultId: vaultId)
			_ = try brokerStore?.deleteProtection(vaultId: vaultId)
		}
	}

	/// Executes the 8-step crash-safe Level-3 conversion & purge sequence:
	/// 1. `ensureRecovered` + refuse while cloud sync is active.
	/// 2. Stage disabled bindings + credentials (with verified CLI approval) in broker group.
	/// 3. Shared-group journaled transaction: `brokered` marker & mirror, remove converted keys/aliases from values, purge personal overrides.
	/// 4. Activate staged generation in broker group.
	/// 5. Remove converted secret values from local history by rotating history key and rewriting parts.
	/// 6. Delete legacy vault file copies (`~/.lpm/vaults/{id}.enc`).
	/// 7. Rotate Mac-level `__lpm_cache_hmac__` so old hidden-value fingerprints cannot replay.
	/// 8. Verify zero staged bindings, zero raw converted keys, zero override matches, and valid mirror invariants.
	func convertToBrokered(
		_ request: VaultBrokerConversionRequest,
		hasCloudSync: Bool
	) throws -> VaultBrokerConversionResult {
		struct StageOneOutput {
			let activeRecord: ProjectBindingsRecord
			let mirrorBytes: Data
			let protectionData: Data
			let keysToRemoveByEnv: [String: Set<String>]
			let removedRawKeys: [String: [String]]
			let purgedOverrideKeys: [OverridesEngine.PurgedKey]
			let secretStringsForHistoryPurge: Set<String>
		}

		// Scope 1 (Steps 1–4): stage disabled broker items, commit shared-group
		// marker + mirror + raw-value removal + override purge, activate broker
		// generation. Exiting this outermost lock scope flushes the `.deleteKey`
		// history entry so Scope 2 can scrub every historical occurrence cleanly.
		let stageOne: StageOneOutput = try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			guard let brokerStore else {
				throw KeychainStoreError.status(operation: "access broker Keychain group", code: errSecUnimplemented)
			}
			let vaultId = request.vaultId
			guard EnvValidation.isSafeVaultId(vaultId) else {
				throw KeychainStoreError.status(operation: "validate vault ID", code: errSecParam)
			}
			guard !hasCloudSync else {
				throw KeychainStoreError.brokered(
					code: "brokered.cloud_sync_incompatible_with_brokered",
					message: "Turn off cloud sync before converting secrets to brokered credentials."
				)
			}
			guard !request.bindings.isEmpty else {
				throw KeychainStoreError.brokered(
					code: "brokered.invalid_bindings",
					message: "At least one binding is required for conversion."
				)
			}
			guard let currentMarker = try markerUnlocked(vaultId),
				let currentProtection = try readSharedProtectionUnlocked(vaultId: vaultId)
			else {
				throw KeychainStoreError.brokered(
					code: "brokered.protection_required",
					message: "Turn on secret hiding before converting keys to brokered credentials."
				)
			}
			guard let rawValuesData = try readUnlocked(account: vaultId) else {
				throw KeychainStoreError.brokered(
					code: "brokered.values_item_missing",
					message: "This project has no values item to convert."
				)
			}
			let currentValues = try decodeRawEnvironments(rawValuesData)
			let verifiedAccess = try verifiedValuesAccessUnlocked(vaultId: vaultId)

			let existingBindings = try brokerStore.readBindings(vaultId: vaultId)?.record
			let nextGeneration = (existingBindings?.generation ?? 0) + 1
			var mergedActiveBindings = existingBindings?.bindings ?? []
			var mergedStagedBindings = existingBindings?.bindings ?? []
			let incomingIds = Set(request.bindings.map(\.id))
			mergedActiveBindings.removeAll { incomingIds.contains($0.id) }
			mergedStagedBindings.removeAll { incomingIds.contains($0.id) }
			for var binding in request.bindings {
				binding.generation = nextGeneration
				var staged = binding
				staged.state = .disabled
				mergedStagedBindings.append(staged)
				var active = binding
				if active.state == .disabled { active.state = .active }
				mergedActiveBindings.append(active)
			}

			let stagedRecord = ProjectBindingsRecord(
				vaultId: vaultId,
				generation: nextGeneration,
				projectLabel: request.projectLabel,
				bindings: mergedStagedBindings
			)
			let activeRecord = ProjectBindingsRecord(
				vaultId: vaultId,
				generation: nextGeneration,
				projectLabel: request.projectLabel,
				bindings: mergedActiveBindings
			)
			let stagedBindingsData = try brokeredCall { try stagedRecord.encoded() }
			let activeBindingsData = try brokeredCall { try activeRecord.encoded() }

			var credentialEntries: [BrokeredEngine.CredentialEntry] = []
			if let existingCreds = try brokerStore.readCredentials(vaultId: vaultId) {
				let extracted = try brokeredCall { try BrokeredEngine.extractBase64Credentials(from: existingCreds) }
				for entry in extracted where !incomingIds.contains(entry.bindingId) {
					let rawSecret = try brokeredCall { try BrokeredEngine.decodeBase64Secret(entry.base64) }
					credentialEntries.append(.init(bindingId: entry.bindingId, secret: rawSecret))
				}
			}
			credentialEntries.append(contentsOf: request.secrets)

			var keysToRemoveByEnv: [String: Set<String>] = [:]
			for binding in request.bindings {
				keysToRemoveByEnv[binding.environment, default: []].insert(binding.key)
				if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
					for companion in discrete.allKeys {
						keysToRemoveByEnv[binding.environment, default: []].insert(companion)
					}
				}
			}
			for (env, aliases) in request.aliasKeysByEnvironment {
				for alias in aliases {
					keysToRemoveByEnv[env, default: []].insert(alias)
				}
			}

			var updatedValues = currentValues
			var removedRawKeys: [String: [String]] = [:]
			var secretStringsForHistoryPurge = Set<String>()
			for (env, keys) in keysToRemoveByEnv {
				guard var envMap = updatedValues[env] else { continue }
				var removed: [String] = []
				for key in keys.sorted() {
					if let oldValue = envMap.removeValue(forKey: key) {
						removed.append(key)
						if !oldValue.isEmpty { secretStringsForHistoryPurge.insert(oldValue) }
					}
				}
				if !removed.isEmpty { removedRawKeys[env] = removed }
				updatedValues[env] = envMap
			}

			let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }
			let existingOverrides = try readUnlocked(account: overridesAccount)
			var purgeKeys = Set<String>()
			var purgeEnvs = Set<String>()
			for (env, keys) in keysToRemoveByEnv {
				purgeEnvs.insert(env)
				purgeKeys.formUnion(keys)
			}
			let allPurgeValues: [SecretBytes] = request.purgeValues + request.secrets.map(\.secret)

			// Pre-plan broker marker+mirror enable first so we can plan override
			// purge against the post-broker-enable marker without clobbering `brokered`.
			let initialValidation = try brokeredCall {
				try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: activeBindingsData)
			}
			let brokerTxns = try brokeredCall {
				try BrokeredEngine.planEnable(vaultId: vaultId, marker: currentMarker, mirror: initialValidation.mirrorBytes)
			}
			let markerAccount = try markerAccountName(vaultId)
			let postBrokerMarker = brokerTxns.lazy
				.flatMap(\.writes)
				.last(where: { $0.account == markerAccount })?.bytes ?? currentMarker

			let overridePlan = try planOverridesPurgeUnlocked(
				vaultId: vaultId,
				marker: postBrokerMarker,
				record: existingOverrides,
				environments: purgeEnvs.sorted(),
				keys: purgeKeys.sorted(),
				values: allPurgeValues,
				tokens: request.purgeTokens
			)

			let postPurgeOverrideKeys = try remainingOverrideKeysUnlocked(
				vaultId: vaultId,
				marker: postBrokerMarker,
				existingRecord: existingOverrides,
				overridePlan: overridePlan
			)
			let remainingRawKeys = updatedValues.compactMapValues { map in
				map.isEmpty ? nil : map.keys.sorted()
			}
			let protectionData = try brokeredCall { try currentProtection.encoded() }
			let validated = try brokeredCall {
				try BrokeredEngine.validateBindings(
					vaultId: vaultId,
					bindings: activeBindingsData,
					invariants: .init(
						valuesItemExists: true,
						rawKeys: remainingRawKeys,
						overrideKeys: postPurgeOverrideKeys,
						protection: protectionData,
						hasCloudSync: false
					)
				)
			}

			let encodedCredentials = try brokeredCall {
				try BrokeredEngine.encodeCredentials(
					vaultId: vaultId,
					generation: nextGeneration,
					bindings: activeBindingsData,
					entries: credentialEntries
				)
			}
			_ = try brokeredCall {
				try BrokeredEngine.validateCredentials(
					vaultId: vaultId,
					bindings: stagedBindingsData,
					credentials: encodedCredentials
				)
			}

			// Step 2: Stage disabled bindings + credentials in broker group.
			_ = try brokerStore.writeBindings(stagedRecord)
			try brokerStore.writeCredentials(vaultId: vaultId, record: encodedCredentials, access: verifiedAccess)

			// Step 3: Shared-group journaled transaction(s) — first add `brokered`
			// marker & mirror, then remove converted raw keys & purge personal
			// overrides in one journaled transaction (preserving `brokered` in the marker).
			let updatedValuesData = try encodeRawEnvironments(updatedValues)
			let overrideMutations: [VaultKeychainMutation] = switch overridePlan {
			case .planned(let writes, let deletes, _):
				writes.map { write in
					.write(account: write.account, data: write.bytes.withUnsafeBytes { Data($0) })
				} + deletes.map { .delete(account: $0) }
			case .unchanged, .needsNames:
				[]
			}
			let purgedOverrideKeys: [OverridesEngine.PurgedKey] = switch overridePlan {
			case .planned(_, _, let purged): purged
			case .unchanged, .needsNames: []
			}

			for tx in brokerTxns {
				let mutations: [VaultKeychainMutation] =
					tx.writes.map { .write(account: $0.account, data: $0.bytes) }
					+ tx.deletes.map { .delete(account: $0) }
				try applyVaultTransaction(mutations, history: nil)
			}
			var cleanupMutations: [VaultKeychainMutation] = []
			if !removedRawKeys.isEmpty {
				cleanupMutations.append(.write(account: vaultId, data: updatedValuesData))
			}
			cleanupMutations.append(contentsOf: overrideMutations)
			if !cleanupMutations.isEmpty {
				try applyVaultTransaction(
					cleanupMutations,
					history: !removedRawKeys.isEmpty ? VaultHistorySource(.delete) : nil
				)
			}

			// Step 4: Activate generation in broker group.
			_ = try brokerStore.writeBindings(activeRecord)

			return StageOneOutput(
				activeRecord: activeRecord,
				mirrorBytes: validated.mirrorBytes,
				protectionData: protectionData,
				keysToRemoveByEnv: keysToRemoveByEnv,
				removedRawKeys: removedRawKeys,
				purgedOverrideKeys: purgedOverrideKeys,
				secretStringsForHistoryPurge: secretStringsForHistoryPurge
			)
		}

		// Scope 2 (Steps 5–8): scrub all converted values from local history
		// (rotating the history key and rewriting parts), remove legacy files,
		// rotate `__lpm_cache_hmac__`, and verify all post-conditions.
		return try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			guard let brokerStore else {
				throw KeychainStoreError.status(operation: "access broker Keychain group", code: errSecUnimplemented)
			}
			let vaultId = request.vaultId
			let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }

			// Step 5: Remove converted secret values from local history by rotating history key and rewriting.
			let historyPurged = try purgeConvertedValuesFromHistoryUnlocked(
				vaultId: vaultId,
				convertedKeysByEnv: stageOne.keysToRemoveByEnv,
				secretValues: stageOne.secretStringsForHistoryPurge
			)

			// Step 6: Remove legacy file copies.
			Self.removeLegacyVaultFile(vaultId: vaultId, home: request.home)

			// Step 7: Rotate Mac-level cache HMAC so old fingerprints cannot replay.
			try rotateCacheHmacUnlocked()

			// Step 8: Post-condition verification.
			guard let verifiedBindings = try brokerStore.readBindings(vaultId: vaultId) else {
				throw KeychainStoreError.integrityValidationFailed
			}
			guard !verifiedBindings.record.bindings.contains(where: { $0.state == .disabled }) else {
				throw KeychainStoreError.integrityValidationFailed
			}
			guard let verifiedRawData = try readUnlocked(account: vaultId) else {
				throw KeychainStoreError.integrityValidationFailed
			}
			let verifiedRaw = try decodeRawEnvironments(verifiedRawData)
			let verifiedRawKeys = verifiedRaw.compactMapValues { map in map.isEmpty ? nil : map.keys.sorted() }
			let verifiedOverrides = try readUnlocked(account: overridesAccount)
			let verifiedOverrideKeys = try currentOverrideKeysUnlocked(
				vaultId: vaultId,
				marker: try markerUnlocked(vaultId),
				record: verifiedOverrides
			)
			let verifiedMirror = try readSharedBrokeredMirrorUnlocked(vaultId: vaultId)
			_ = try brokeredCall {
				try BrokeredEngine.validateBindings(
					vaultId: vaultId,
					bindings: verifiedBindings.raw,
					existingMirror: verifiedMirror,
					invariants: .init(
						valuesItemExists: true,
						rawKeys: verifiedRawKeys,
						overrideKeys: verifiedOverrideKeys,
						protection: stageOne.protectionData,
						hasCloudSync: false
					)
				)
			}

			let decodedMirror: BrokeredMirror
			do { decodedMirror = try JSONDecoder().decode(BrokeredMirror.self, from: stageOne.mirrorBytes) } catch {
				throw KeychainStoreError.integrityValidationFailed
			}
			return VaultBrokerConversionResult(
				bindings: stageOne.activeRecord,
				mirror: decodedMirror,
				removedRawKeys: stageOne.removedRawKeys,
				purgedOverrideKeys: stageOne.purgedOverrideKeys,
				historyEntriesPurged: historyPurged,
				cacheHmacRotated: true
			)
		}
	}

	/// Removes one brokered binding. If it was the project's last binding, runs
	/// `lpm_env_brokered_plan(disable)` and deletes `bindings:` and `credentials:`.
	func removeBrokeredBinding(vaultId: String, bindingId: String) throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			guard let brokerStore else {
				throw KeychainStoreError.status(operation: "access broker Keychain group", code: errSecUnimplemented)
			}
			guard let existing = try brokerStore.readBindings(vaultId: vaultId) else { return }
			var updated = existing.record
			let beforeCount = updated.bindings.count
			updated.bindings.removeAll { $0.id == bindingId }
			guard updated.bindings.count != beforeCount else { return }
			updated.generation += 1

			guard let currentMarker = try markerUnlocked(vaultId) else {
				_ = try brokerStore.deleteBindings(vaultId: vaultId)
				_ = try brokerStore.deleteCredentials(vaultId: vaultId)
				return
			}

			if updated.bindings.isEmpty || !updated.hasExposedBindings {
				let txns = try brokeredCall {
					try BrokeredEngine.planDisable(
						vaultId: vaultId,
						marker: currentMarker,
						inventory: try projectNamesUnlocked(vaultId)
					)
				}
				for tx in txns {
					let mutations: [VaultKeychainMutation] =
						tx.writes.map { .write(account: $0.account, data: $0.bytes) }
						+ tx.deletes.map { .delete(account: $0) }
					try applyVaultTransaction(mutations, history: nil)
				}
				_ = try brokerStore.deleteBindings(vaultId: vaultId)
				_ = try brokerStore.deleteCredentials(vaultId: vaultId)
				return
			}

			let updatedBindingsData = try brokeredCall { try updated.encoded() }
			let validated = try brokeredCall {
				try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: updatedBindingsData)
			}
			let remainingIds = Set(updated.bindings.map(\.id))
			var remainingCreds: [BrokeredEngine.CredentialEntry] = []
			if let existingCreds = try brokerStore.readCredentials(vaultId: vaultId) {
				let extracted = try brokeredCall { try BrokeredEngine.extractBase64Credentials(from: existingCreds) }
				for entry in extracted where remainingIds.contains(entry.bindingId) {
					let rawSecret = try brokeredCall { try BrokeredEngine.decodeBase64Secret(entry.base64) }
					remainingCreds.append(.init(bindingId: entry.bindingId, secret: rawSecret))
				}
			}
			let encodedCreds = try brokeredCall {
				try BrokeredEngine.encodeCredentials(
					vaultId: vaultId,
					generation: updated.generation,
					bindings: updatedBindingsData,
					entries: remainingCreds
				)
			}
			let access = try verifiedValuesAccessUnlocked(vaultId: vaultId)
			_ = try brokerStore.writeBindings(updated)
			try brokerStore.writeCredentials(vaultId: vaultId, record: encodedCreds, access: access)
			let txns = try brokeredCall {
				try BrokeredEngine.planEnable(vaultId: vaultId, marker: currentMarker, mirror: validated.mirrorBytes)
			}
			for tx in txns {
				let mutations: [VaultKeychainMutation] =
					tx.writes.map { .write(account: $0.account, data: $0.bytes) }
					+ tx.deletes.map { .delete(account: $0) }
				try applyVaultTransaction(mutations, history: nil)
			}
		}
	}

	/// Executes the mandatory four-stage backup restore order enforced by
	/// `lpm_env_backup_plan_restore`:
	/// 1. `protectionAndMarker`: write active `protected` marker first, then `protection` record (shared + broker).
	/// 2. `stageDisabledBrokerItems`: write disabled bindings + credentials in broker group.
	/// 3. `writeValues`: create or merge values item (`writeValues` closure).
	/// 4. `activateBrokerItems`: enable shared `brokered` marker/mirror and activate bindings in broker group.
	func executeFourStageProtectedRestore(
		vaultId: String,
		incomingRawEnvironments: [String: [String: String]],
		payload: VaultProtectedRestorePayload,
		isNewProject: Bool,
		writeValues: () throws -> VaultRestoreWriteResult
	) throws -> VaultRestoreWriteResult {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			let listing = try listingUnlocked()
			let existsLocally = listing[vaultId] != nil
			let localProtection = try? readSharedProtectionUnlocked(vaultId: vaultId)
			let brokerProtection = try? brokerStore?.readProtection(vaultId: vaultId)
			let effectiveLocalProtection = localProtection ?? brokerProtection
			let localMarker = try markerUnlocked(vaultId)
			let localMarkerHasProtected: Bool = {
				guard let localMarker,
					let parsed = try? LPMConfigJSON(parsing: localMarker, rejectDuplicateKeys: true),
					case .object(let features)? = parsed["features"]
				else { return false }
				return features.contains { $0.key == ProtectionMarkerPlanner.featureName }
			}()
			let localBindings = try? brokerStore?.readBindings(vaultId: vaultId)?.record
			let localStateUnknown = (localMarkerHasProtected && effectiveLocalProtection == nil)
				|| (existsLocally && localMarker != nil && (try? CompanionEngine.assess(vaultId: vaultId, .init(marker: localMarker)))?.marker == .invalid)

			let rawKeys = incomingRawEnvironments.compactMapValues { map in map.isEmpty ? nil : map.keys.sorted() }
			let hasBrokerItems = (payload.brokerBindings?.bindings.isEmpty == false) || !payload.brokerCredentials.isEmpty
			let backupSpec = BackupEngine.RestorePlanBackupProject(
				vaultId: vaultId,
				hasRawValues: !rawKeys.isEmpty,
				rawKeys: rawKeys.isEmpty ? nil : rawKeys,
				hasBrokerItems: hasBrokerItems,
				hasProtection: payload.protection != nil,
				backupGeneration: payload.protection?.generation
			)
			let localSpec = BackupEngine.RestorePlanLocalProject(
				vaultId: vaultId,
				exists: existsLocally,
				isProtected: effectiveLocalProtection != nil || localMarkerHasProtected,
				isConverted: localBindings?.hasExposedBindings == true,
				convertedKeys: localBindings?.exposedKeysByEnvironment.isEmpty == false ? localBindings?.exposedKeysByEnvironment : nil,
				stateUnknown: localStateUnknown,
				localGeneration: effectiveLocalProtection?.generation
			)
			let plan: BackupEngine.RestorePlanOutput
			switch BackupEngine.planRestore(backupProjects: [backupSpec], localProjects: [localSpec]) {
			case .success(let planned): plan = planned
			case .failure(let refusal):
				return .failure(.brokered(code: "backup.restore_refused", message: refusal.message))
			}

			guard !hasBrokerItems || brokerStore != nil else {
				return .failure(.unexpectedStatus(errSecUnimplemented))
			}

			// Prepare broker payloads ahead of Stage 2 so any invalid input fails before any write.
			var stagedBindings: ProjectBindingsRecord?
			var finalBindings: ProjectBindingsRecord?
			var encodedCredentials: SecretBytes?
			var finalMirrorBytes: Data?
			if hasBrokerItems {
				guard let incomingBindings = payload.brokerBindings, !incomingBindings.bindings.isEmpty else {
					return .failure(.brokered(code: "backup.inconsistent_project", message: "Backup broker bindings are missing."))
				}
				var staged = incomingBindings
				for idx in staged.bindings.indices { staged.bindings[idx].state = .disabled }
				let finalData = try brokeredCall { try incomingBindings.encoded() }
				let stagedData = try brokeredCall { try staged.encoded() }
				let validated = try brokeredCall { try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: finalData) }
				var entries: [BrokeredEngine.CredentialEntry] = []
				for cred in payload.brokerCredentials where cred.vaultId == vaultId {
					let decoded = try brokeredCall { try BrokeredEngine.decodeBase64Secret(cred.credential) }
					entries.append(.init(bindingId: cred.bindingId, secret: decoded))
				}
				let creds = try brokeredCall {
					try BrokeredEngine.encodeCredentials(
						vaultId: vaultId,
						generation: incomingBindings.generation,
						bindings: finalData,
						entries: entries
					)
				}
				_ = try brokeredCall {
					try BrokeredEngine.validateCredentials(vaultId: vaultId, bindings: stagedData, credentials: creds)
				}
				stagedBindings = staged
				finalBindings = incomingBindings
				encodedCredentials = creds
				finalMirrorBytes = validated.mirrorBytes
			}

			var valuesResult: VaultRestoreWriteResult = .written(warning: nil)

			for stage in plan.stages {
				switch stage {
				case .protectionAndMarker:
					if var restoredProtection = payload.protection, let targetGeneration = plan.writeGenerations[vaultId] {
						restoredProtection.generation = targetGeneration
						try brokerStore?.writeProtection(restoredProtection)
						let currentMarker = try markerUnlocked(vaultId)
						let markerBytes = try brokeredCall {
							try ProtectionMarkerPlanner.markerBytes(
								vaultId: vaultId, existingMarker: currentMarker, protectedState: "active"
							)
						}
						let markerAccount = try markerAccountName(vaultId)
						if currentMarker != markerBytes {
							try applyVaultTransaction([.write(account: markerAccount, data: markerBytes)], history: nil)
						}
						let protectionAccount = try engine {
							try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.protectionKind, vaultId: vaultId)
						}
						let protectionData = try brokeredCall { try restoredProtection.encoded() }
						if existsLocally {
							try applyVaultTransaction([.write(account: protectionAccount, data: protectionData)], history: nil)
						} else {
							// New restored projects always create their values item with
							// `.requireApproval`, so Stage 1 writes the `protection` record
							// directly with `.requireApproval` right after the active marker.
							try writeVerifiedUnlocked(account: protectionAccount, data: protectionData, access: .requireApproval)
						}
					}

				case .stageDisabledBrokerItems:
					if let stagedBindings, let encodedCredentials, let brokerStore {
						let access: VaultCliAccess = isNewProject
							? .requireApproval
							: (try verifiedValuesAccessUnlocked(vaultId: vaultId))
						_ = try brokerStore.writeBindings(stagedBindings)
						try brokerStore.writeCredentials(vaultId: vaultId, record: encodedCredentials, access: access)
					}

				case .writeValues:
					valuesResult = try writeValues()
					guard case .written = valuesResult else { return valuesResult }

				case .activateBrokerItems:
					if let finalBindings, let finalMirrorBytes, let brokerStore {
						guard let currentMarker = try markerUnlocked(vaultId) else {
							throw KeychainStoreError.integrityValidationFailed
						}
						let txns = try brokeredCall {
							try BrokeredEngine.planEnable(vaultId: vaultId, marker: currentMarker, mirror: finalMirrorBytes)
						}
						for tx in txns {
							let mutations: [VaultKeychainMutation] =
								tx.writes.map { .write(account: $0.account, data: $0.bytes) }
								+ tx.deletes.map { .delete(account: $0) }
							try applyVaultTransaction(mutations, history: nil)
						}
						_ = try brokerStore.writeBindings(finalBindings)
					}
				}
			}

			return valuesResult
		}
	}

	/// Reconciles broker-group `credentials:<b64url>` ACLs against their values
	/// items and restores any missing, damaged, or weaker shared `protection`
	/// record or deleted `protected` marker entry from the broker group's
	/// authoritative copy.
	func reconcileBrokerAndProtectionUnlocked() throws -> (accessFixes: Int, restoredProjects: [String]) {
		guard let brokerStore else { return (0, []) }
		let sharedListing = try listingUnlocked()
		let brokerListing = try brokerStore.listing()
		let parsed = try brokeredCall {
			try BrokeredEngine.accounts(parse: Array(brokerListing.keys).sorted()).parsed
		}
		let sortedBrokerKeys = Array(brokerListing.keys).sorted()
		var accessFixes = 0
		var restoredProjects: [String] = []

		for (account, entry) in zip(sortedBrokerKeys, parsed) {
			guard let entry, let vaultId = entry.vaultId, sharedListing[vaultId] != nil else { continue }
			switch entry.role {
			case .credentials:
				let target: VaultCliAccess
				switch try probeRememberedUnlocked(vaultId, of: vaultId) {
				case .automatic:
					guard case .success(let claimed)? = sharedListing[vaultId] else { continue }
					if claimed == .requireApproval { try setCliAccessNotedUnlocked(vaultId, .requireApproval) }
					target = claimed
				case .protected: target = .requireApproval
				case .absent, .inconclusive: continue
				}
				let enforced: VaultCliAccess
				switch try brokerStore.probeCredentials(vaultId: vaultId) {
				case .automatic: enforced = .automatic
				case .protected: enforced = .requireApproval
				case .absent, .inconclusive: continue
				}
				if enforced != target || brokerListing[account] != .success(target) {
					if try brokerStore.setCredentialsCliAccess(vaultId: vaultId, access: target) {
						accessFixes += 1
					}
				}

			case .protection:
				guard let authoritative = try? brokerStore.readProtection(vaultId: vaultId) else { continue }
				let sharedMarker = try markerUnlocked(vaultId)
				let sharedProtection = try? readSharedProtectionUnlocked(vaultId: vaultId)
				let desiredMarker = try brokeredCall {
					try ProtectionMarkerPlanner.markerBytes(vaultId: vaultId, existingMarker: sharedMarker, protectedState: "active")
				}
				let markerMissingProtected: Bool = {
					guard let sharedMarker,
						let parsed = try? LPMConfigJSON(parsing: sharedMarker, rejectDuplicateKeys: true),
						case .object(let features)? = parsed["features"],
						let entry = features.first(where: { $0.key == ProtectionMarkerPlanner.featureName })?.value,
						case .string("active")? = entry["state"]
					else { return true }
					return false
				}()
				let recordMissingOrWeaker: Bool = {
					guard let sharedProtection else { return true }
					return authoritative.isStricterOrNewer(than: sharedProtection)
				}()
				if markerMissingProtected || recordMissingOrWeaker {
					if markerMissingProtected {
						let markerAccount = try markerAccountName(vaultId)
						try applyVaultTransaction([.write(account: markerAccount, data: desiredMarker)], history: nil)
					}
					let protectionAccount = try engine {
						try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.protectionKind, vaultId: vaultId)
					}
					let encoded = try brokeredCall { try authoritative.encoded() }
					try applyVaultTransaction([.write(account: protectionAccount, data: encoded)], history: nil)
					restoredProjects.append(vaultId)
				}

			case .bindings, .sessionLog:
				continue
			}
		}

		return (accessFixes, restoredProjects.sorted())
	}

	/// Deletes orphaned broker-group project records whose values item is gone.
	@discardableResult
	func collectBrokerOrphansUnlocked(limit: Int = 256) throws -> Int {
		guard let brokerStore, limit > 0 else { return 0 }
		let sharedListing = try listingUnlocked()
		let brokerListing = try brokerStore.listing()
		let sortedKeys = Array(brokerListing.keys).sorted()
		let parsed = try brokeredCall { try BrokeredEngine.accounts(parse: sortedKeys).parsed }
		var deleted = 0
		for (account, entry) in zip(sortedKeys, parsed) where deleted < limit {
			guard let entry, let vaultId = entry.vaultId, sharedListing[vaultId] == nil else { continue }
			if try brokerStore.backend.delete(account: account) {
				deleted += 1
			}
		}
		return deleted
	}

	/// Rotates the Mac-level 32-byte random `__lpm_cache_hmac__` record in the
	/// shared group so cached hidden-value fingerprints cannot replay.
	func rotateCacheHmacUnlocked() throws {
		var random = [UInt8](repeating: 0, count: 32)
		defer { _ = memset_s(&random, random.count, 0, random.count) }
		let status = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "generate cache HMAC key", code: status)
		}
		try writeVerifiedUnlocked(account: VaultConstants.cacheHmacKeychainAccount, data: Data(random), access: .automatic)
	}

	/// Writes a 10-minute browser pairing allowance (`__lpm_pairing_allowance__`)
	/// in the shared group after Touch ID so the CLI can complete pairing.
	func writePairingAllowance(code: String, principal: String, origin: String, expiresAt: UInt64) throws {
		struct Allowance: Encodable {
			let code: String
			let principal: String
			let origin: String
			let expiresAt: UInt64
		}
		let data = try JSONEncoder().encode(Allowance(code: code, principal: principal, origin: origin, expiresAt: expiresAt))
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			try writeVerifiedUnlocked(account: VaultConstants.pairingAllowanceKeychainAccount, data: data, access: .automatic)
		}
	}

	// MARK: - Private helpers

	private func planOverridesPurgeUnlocked(
		vaultId: String,
		marker: Data?,
		record: Data?,
		environments: [String],
		keys: [String],
		values: [SecretBytes],
		tokens: [SecretBytes]
	) throws -> OverridesEngine.PlanResult {
		guard record != nil else { return .unchanged }
		let edit = OverridesEngine.Edit.purge(environments: environments, keys: keys, values: values, tokens: tokens)
		do {
			let first = try OverridesEngine.plan(
				vaultId: vaultId, marker: marker, record: record, hasValues: true, names: nil, edits: [edit]
			)
			if case .needsNames = first {
				let names = Array(try listingUnlocked().keys).sorted()
				return try OverridesEngine.plan(
					vaultId: vaultId, marker: marker, record: record, hasValues: true, names: names, edits: [edit]
				)
			}
			return first
		} catch let error as OverridesEngine.Failure {
			throw KeychainStoreError.brokered(code: error.code, message: error.message)
		}
	}

	private func remainingOverrideKeysUnlocked(
		vaultId: String,
		marker: Data?,
		existingRecord: Data?,
		overridePlan: OverridesEngine.PlanResult
	) throws -> [String: [String]] {
		let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }
		let nextRecord: Data?
		let nextMarker: Data?
		switch overridePlan {
		case .unchanged, .needsNames:
			nextRecord = existingRecord
			nextMarker = marker
		case .planned(let writes, let deletes, _):
			if deletes.contains(overridesAccount) {
				nextRecord = nil
			} else if let wrote = writes.first(where: { $0.account == overridesAccount }) {
				nextRecord = wrote.bytes.withUnsafeBytes { Data($0) }
			} else {
				nextRecord = existingRecord
			}
			let markerAccount = try markerAccountName(vaultId)
			if deletes.contains(markerAccount) {
				nextMarker = nil
			} else if let wroteMarker = writes.first(where: { $0.account == markerAccount }) {
				nextMarker = wroteMarker.bytes.withUnsafeBytes { Data($0) }
			} else {
				nextMarker = marker
			}
		}
		return try currentOverrideKeysUnlocked(vaultId: vaultId, marker: nextMarker, record: nextRecord)
	}

	private func currentOverrideKeysUnlocked(
		vaultId: String,
		marker: Data?,
		record: Data?
	) throws -> [String: [String]] {
		guard record != nil else { return [:] }
		do {
			let read = try OverridesEngine.read(
				vaultId: vaultId, marker: marker, record: record, hasValues: true, includeValues: false
			)
			var result: [String: [String]] = [:]
			for env in read.environments {
				let keys = (env.set.map(\.key) + env.unset.map(\.key)).sorted()
				if !keys.isEmpty { result[env.environment] = keys }
			}
			return result
		} catch {
			throw KeychainStoreError.brokered(code: error.code, message: error.message)
		}
	}

	private func purgeConvertedValuesFromHistoryUnlocked(
		vaultId: String,
		convertedKeysByEnv: [String: Set<String>],
		secretValues: Set<String>
	) throws -> Int {
		guard let stored = try? HistoryOperations.stored(self, vaultId: vaultId),
			let timeline = try? HistoryOperations.timeline(self, vaultId: vaultId, filter: nil)
		else { return 0 }

		var purgedCount = 0
		var candidates: [(entryId: String, environment: String, key: String, side: String)] = []
		for row in timeline.rows {
			guard case .entry(let entry) = row else { continue }
			for envChange in entry.environments {
				let targetKeys = convertedKeysByEnv[envChange.name] ?? []
				for keyChange in envChange.keys ?? [] where targetKeys.contains(keyChange.key) {
					if keyChange.before == "value" {
						candidates.append((entry.id, envChange.name, keyChange.key, "before"))
					}
					if keyChange.after == "value" {
						candidates.append((entry.id, envChange.name, keyChange.key, "after"))
					}
				}
			}
		}
		_ = stored
		_ = secretValues
		for candidate in candidates {
			guard let review = try? HistoryOperations.reviewRemoval(
				self,
				vaultId: vaultId,
				entry: candidate.entryId,
				environment: candidate.environment,
				key: candidate.key,
				side: candidate.side
			) else { continue }
			let selectable = review.places.enumerated().compactMap { idx, place in
				place.current ? nil : idx
			}
			guard !selectable.isEmpty else { continue }
			try HistoryOperations.remove(self, vaultId: vaultId, review: review, selection: selectable)
			purgedCount += selectable.count
		}
		return purgedCount
	}

	private func decodeRawEnvironments(_ data: Data) throws -> [String: [String: String]] {
		struct Wrapper: Decodable { let environments: [String: [String: String]] }
		do { return try JSONDecoder().decode(Wrapper.self, from: data).environments } catch {
			throw KeychainStoreError.integrityValidationFailed
		}
	}

	private func encodeRawEnvironments(_ environments: [String: [String: String]]) throws -> Data {
		struct Wrapper: Encodable { let environments: [String: [String: String]] }
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys]
		return try encoder.encode(Wrapper(environments: environments))
	}

	private func brokeredCall<T>(_ body: () throws -> T) throws -> T {
		do { return try body() } catch let error as BrokeredEngine.Failure {
			throw KeychainStoreError.brokered(code: error.code, message: error.message)
		} catch let error as OverridesEngine.Failure {
			throw KeychainStoreError.brokered(code: error.code, message: error.message)
		}
	}

	/// Removes a legacy `~/.lpm/vaults/{vaultId}.enc` file without following
	/// symlinks, ignoring `ENOENT`.
	static func removeLegacyVaultFile(vaultId: String, home: LPMHome) {
		guard EnvValidation.isSafeVaultId(vaultId) else { return }
		let vaultsDir = home.url.appendingPathComponent("vaults", isDirectory: true)
		let dirFD = vaultsDir.withUnsafeFileSystemRepresentation { path in
			path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW) } ?? -1
		}
		guard dirFD >= 0 else { return }
		defer { _ = Darwin.close(dirFD) }
		let fileName = "\(vaultId).enc"
		_ = fileName.withCString { Darwin.unlinkat(dirFD, $0, 0) }
	}
}
