import CryptoKit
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
	var backupRawEnvironments: [String: [String: String]]? = nil
}

extension SharedKeychainStore {
	static let pendingConversionAccountPrefix = "__lpm_pending_conversion_v1__:"
	static let pendingDisableProtectionAccountPrefix = "__lpm_pending_disable_protection_v1__:"
	private static let maxPairingAllowanceSeconds: UInt64 = 600
	private static let minPairingCodeLength = 6
	private static let maxPairingCodeLength = 32
	private static let maxPairingPrincipalBytes = 128
	private static let maxPairingOriginBytes = 2048
	private static let maxPairingAllowanceBytes = 4096

	private struct PendingConversionJournal: Codable {
		let vaultId: String
		let generation: UInt64
		let activeBindingsBase64: String
		let priorBindingsBase64: String?
		let priorCredentialsBase64: String?
		let priorCredentialsRequireApproval: Bool
		let keysToRemoveByEnv: [String: [String]]
		let secretKeysToRemoveByEnv: [String: [String]]?
		let expectedMirrorSha256Hex: String?
		let purgeValuesBase64: [String]
		let purgeTokensBase64: [String]
		let homePath: String
	}

	private struct SyncMetadataEnvelope: Decodable {
		let schemaVersion: Int
		let vaultId: String
		let metadata: SyncMetadata
	}

	/// Reads whether `vaultId` has an active cloud-sync binding using the
	/// production Base64URL sync-metadata account, failing closed if a stored
	/// metadata record cannot be decoded.
	func hasCloudSyncUnlocked(vaultId: String) throws -> Bool {
		let account = VaultKeychainRecordContract.syncMetadataAccount(vaultId: vaultId)
		guard let data = try readUnlocked(account: account) else { return false }
		guard let decoded = try? JSONDecoder().decode(SyncMetadataEnvelope.self, from: data),
			decoded.schemaVersion == VaultKeychainRecordContract.syncMetadataSchemaVersion,
			decoded.vaultId == vaultId
		else { return true }
		return decoded.metadata.binding != nil
	}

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

	/// Returns the authoritative protection record for `vaultId`, preferring the
	/// broker-group copy (or whichever copy is stricter/newer when both exist).
	func effectiveProtectionUnlocked(vaultId: String) throws -> ProtectionRecord? {
		let brokerProtection = try brokerStore?.readProtection(vaultId: vaultId)
		let sharedProtection = try readSharedProtectionUnlocked(vaultId: vaultId)
		switch (brokerProtection, sharedProtection) {
		case let (broker?, shared?):
			return broker.isStricterOrNewer(than: shared) ? broker : shared
		case let (broker?, nil):
			return broker
		case let (nil, shared?):
			return shared
		case (nil, nil):
			return nil
		}
	}

	/// Reads a project's shared-group `brokered` mirror if present.
	func readSharedBrokeredMirrorUnlocked(vaultId: String) throws -> Data? {
		let account = try engine { try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.brokeredKind, vaultId: vaultId) }
		return try readUnlocked(account: account)
	}

	/// Validates that an ordinary raw values write does not shadow any active
	/// brokered credential key or violate broker invariants.
	func validateRawWriteAgainstBrokerUnlocked(
		vaultId: String,
		environments: [String: [String: String]]
	) throws {
		let marker = try markerUnlocked(vaultId)
		let markerHasBrokered = Self.markerContainsFeature(marker, named: ProtectionMarkerPlanner.brokeredFeatureName)
		let bindings = try brokerStore?.readBindings(vaultId: vaultId)
		guard markerHasBrokered || (bindings?.record.bindings.isEmpty == false) else { return }

		let rawKeys = environments.compactMapValues { map in map.isEmpty ? nil : map.keys.sorted() }
		guard let bindings else {
			if let mirrorBytes = try readSharedBrokeredMirrorUnlocked(vaultId: vaultId),
				let mirror = try? JSONDecoder().decode(BrokeredMirror.self, from: mirrorBytes)
			{
				for (env, entries) in mirror.environments {
					for key in entries.keys where rawKeys[env]?.contains(key) == true {
						throw KeychainStoreError.brokered(
							code: "brokered.raw_value_shadows_brokered_key",
							message: "Key \(key) in \(env) is managed as a brokered credential and cannot store a raw value."
						)
					}
				}
			}
			throw KeychainStoreError.brokered(
				code: "brokered.invalid_bindings",
				message: "Brokered credentials are active for this project, but its bindings could not be verified."
			)
		}

		let mirror = try readSharedBrokeredMirrorUnlocked(vaultId: vaultId)
		let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }
		let overrideKeys = try currentOverrideKeysUnlocked(
			vaultId: vaultId,
			marker: marker,
			record: try readUnlocked(account: overridesAccount)
		)
		let protectionData = try effectiveProtectionUnlocked(vaultId: vaultId).map { record in
			try brokeredCall { try record.encoded() }
		}
		_ = try brokeredCall {
			try BrokeredEngine.validateBindings(
				vaultId: vaultId,
				bindings: bindings.raw,
				existingMirror: mirror,
				invariants: .init(
					valuesItemExists: true,
					rawKeys: rawKeys,
					overrideKeys: overrideKeys,
					protection: protectionData,
					hasCloudSync: false
				)
			)
		}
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
			let currentShared: ProtectionRecord?
			do {
				currentShared = try readSharedProtectionUnlocked(vaultId: vaultId)
			} catch KeychainStoreError.brokered {
				// Allow replacing a malformed shared protection copy with a valid newer record.
				currentShared = nil
			}
			let currentBroker: ProtectionRecord?
			do {
				currentBroker = try brokerStore?.readProtection(vaultId: vaultId)
			} catch is BrokeredEngine.Failure {
				// Allow repairing a malformed broker protection copy with a valid replacement.
				currentBroker = nil
			}

			let resumingBrokerWrite = currentBroker == record
				&& (currentShared == nil || currentShared != record)
			let retryingIdentical = currentBroker == record && currentShared == record
			let maxExistingGeneration = max(currentShared?.generation ?? 0, currentBroker?.generation ?? 0)
			if !resumingBrokerWrite && !retryingIdentical, maxExistingGeneration > 0, record.generation <= maxExistingGeneration {
				throw KeychainStoreError.brokered(
					code: "protection.generation_not_monotonic",
					message: "Protection record generation \(record.generation) must exceed current generation \(maxExistingGeneration)."
				)
			}

			// Validate proposed protection record against any existing broker bindings
			// before writing either copy so an active brokered key can never become public.
			if let existingBindings = try brokerStore?.readBindings(vaultId: vaultId),
				!existingBindings.record.bindings.isEmpty
			{
				let rawValuesData = try readUnlocked(account: vaultId)
				let rawValues = try rawValuesData.map { try decodeRawEnvironments($0) } ?? [:]
				let rawKeys = rawValues.compactMapValues { map in map.isEmpty ? nil : map.keys.sorted() }
				let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }
				let overrideKeys = try currentOverrideKeysUnlocked(
					vaultId: vaultId,
					marker: currentMarker,
					record: try readUnlocked(account: overridesAccount)
				)
				let mirror = try readSharedBrokeredMirrorUnlocked(vaultId: vaultId)
				let proposedData = try brokeredCall { try record.encoded() }
				let hasCloudSync = try hasCloudSyncUnlocked(vaultId: vaultId)
				_ = try brokeredCall {
					try BrokeredEngine.validateBindings(
						vaultId: vaultId,
						bindings: existingBindings.raw,
						existingMirror: mirror,
						invariants: .init(
							valuesItemExists: rawValuesData != nil,
							rawKeys: rawKeys,
							overrideKeys: overrideKeys,
							protection: proposedData,
							hasCloudSync: hasCloudSync
						)
					)
				}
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

			let disableIntentAccount = Self.pendingDisableProtectionAccount(vaultId: vaultId)
			_ = try brokerStore?.backend.delete(account: disableIntentAccount)
			if !resumingBrokerWrite && !retryingIdentical {
				try brokerStore?.writeProtection(record)
			}
			for step in steps {
				let mutations: [VaultKeychainMutation] =
					step.writes.map { .write(account: $0.account, data: $0.data) }
					+ step.deletes.map { .delete(account: $0) }
				try applyVaultTransaction(mutations, history: nil)
			}
			try Self.removeLegacyVaultFileStrict(vaultId: vaultId, home: home)
			return record
		}
	}

	/// Turns secret hiding off in crash-safe order: refuses while `brokered`
	/// feature or broker bindings exist, records Vault-originated disable intent
	/// in the broker group, marks `protected` `state: "removing"`, deletes
	/// `protection` before removing `protected` / marker, then deletes the
	/// broker-group authoritative copy and disable intent.
	func disableProtection(vaultId: String) throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			try resumePendingConversionIfNeededUnlocked(vaultId: vaultId)
			if let bindings = try brokerStore?.readBindings(vaultId: vaultId), !bindings.record.bindings.isEmpty {
				throw KeychainStoreError.brokered(
					code: "protection.brokered_still_active",
					message: "Disable brokered credentials before turning secret protection off."
				)
			}
			let disableIntentAccount = Self.pendingDisableProtectionAccount(vaultId: vaultId)
			let currentGeneration = (try brokerStore?.readProtection(vaultId: vaultId))?.generation
			guard let currentMarker = try markerUnlocked(vaultId) else {
				_ = try brokerStore?.deleteProtection(vaultId: vaultId)
				_ = try brokerStore?.backend.delete(account: disableIntentAccount)
				return
			}
			if Self.markerContainsFeature(currentMarker, named: ProtectionMarkerPlanner.brokeredFeatureName) {
				throw KeychainStoreError.brokered(
					code: "protection.brokered_still_active",
					message: "Disable brokered credentials before turning secret protection off."
				)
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
			// Only Vault can write the broker group; binding this intent to the
			// active generation distinguishes a real interrupted disable from a
			// tampered shared marker or stale leftover intent.
			let intentPayload = Self.encodeDisableIntent(vaultId: vaultId, generation: currentGeneration ?? 0)
			try brokerStore?.backend.write(
				account: disableIntentAccount,
				data: intentPayload,
				access: .automatic
			)
			let markerAccount = try markerAccountName(vaultId)
			do {
				try applyVaultTransaction([.write(account: markerAccount, data: removingMarker)], history: nil)
			} catch {
				if !Self.isIndeterminateTransaction(error as? KeychainStoreError ?? .integrityValidationFailed) {
					_ = try? brokerStore?.backend.delete(account: disableIntentAccount)
				}
				throw error
			}
			try executeCompanionPlanUnlocked(resumePlan, vaultId: vaultId)
			_ = try brokerStore?.deleteProtection(vaultId: vaultId)
			_ = try brokerStore?.backend.delete(account: disableIntentAccount)
		}
	}

	/// Executes the crash-safe Level-3 conversion & purge sequence inside a
	/// single unbroken lock scope with a durable broker-group recovery journal.
	func convertToBrokered(
		_ request: VaultBrokerConversionRequest
	) throws -> VaultBrokerConversionResult {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			guard let brokerStore else {
				throw KeychainStoreError.status(operation: "access broker Keychain group", code: errSecUnimplemented)
			}
			let vaultId = request.vaultId
			guard EnvValidation.isSafeVaultId(vaultId) else {
				throw KeychainStoreError.status(operation: "validate vault ID", code: errSecParam)
			}
			try resumePendingConversionIfNeededUnlocked(vaultId: vaultId)
			guard try !hasCloudSyncUnlocked(vaultId: vaultId) else {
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
				let currentProtection = try effectiveProtectionUnlocked(vaultId: vaultId)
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

			let bindingsAccount = try brokeredCall { try BrokeredEngine.bindingsAccount(vaultId: vaultId) }
			let credsAccount = try brokeredCall { try BrokeredEngine.credentialsAccount(vaultId: vaultId) }
			let priorBindingsRaw = try brokerStore.backend.read(account: bindingsAccount)
			let priorCredentials = try brokerStore.backend.readSecret(account: credsAccount)
			let priorCredentialsAccess: VaultCliAccess = priorCredentials != nil
				? ((try? brokerStore.backend.cliAccess(account: credsAccount)) ?? verifiedAccess)
				: verifiedAccess

			let existingBindings: ProjectBindingsRecord? = try priorBindingsRaw.map { raw in
				try brokeredCall { try ProjectBindingsRecord.decode(raw) }
			}
			let nextGeneration = (existingBindings?.generation ?? 0) + 1
			let incomingIds = Set(request.bindings.map(\.id))
			// Drop any leftover `.disabled` bindings from an earlier interrupted stage.
			var mergedActiveBindings = (existingBindings?.bindings ?? []).filter {
				$0.state != .disabled && !incomingIds.contains($0.id)
			}
			var mergedStagedBindings = mergedActiveBindings
			let retainedExistingIds = Set(mergedActiveBindings.map(\.id))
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
			if let priorCredentials {
				let extracted = try brokeredCall { try BrokeredEngine.extractBase64Credentials(from: priorCredentials) }
				for entry in extracted where retainedExistingIds.contains(entry.bindingId) {
					let rawSecret = try brokeredCall { try BrokeredEngine.decodeBase64Secret(entry.base64) }
					credentialEntries.append(.init(bindingId: entry.bindingId, secret: rawSecret))
				}
			}
			credentialEntries.append(contentsOf: request.secrets)

			// Separate secret-carrying keys (binding keys + aliases) from non-secret
			// PostgreSQL discrete companions (PGHOST, PGPORT, PGUSER, PGDATABASE) so
			// companion values like "localhost" or "5432" are never purged by value.
			var secretKeysToRemoveByEnv: [String: Set<String>] = [:]
			var keysToRemoveByEnv: [String: Set<String>] = [:]
			for binding in request.bindings {
				secretKeysToRemoveByEnv[binding.environment, default: []].insert(binding.key)
				keysToRemoveByEnv[binding.environment, default: []].insert(binding.key)
				if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
					for companion in discrete.allKeys {
						keysToRemoveByEnv[binding.environment, default: []].insert(companion)
					}
				}
			}
			for (env, aliases) in request.aliasKeysByEnvironment {
				for alias in aliases {
					secretKeysToRemoveByEnv[env, default: []].insert(alias)
					keysToRemoveByEnv[env, default: []].insert(alias)
				}
			}

			var updatedValues = currentValues
			var removedRawKeys: [String: [String]] = [:]
			var removedOldValues: [SecretBytes] = []
			for (env, keys) in keysToRemoveByEnv {
				guard var envMap = updatedValues[env] else { continue }
				let secretKeysInEnv = secretKeysToRemoveByEnv[env] ?? []
				var removed: [String] = []
				for key in keys.sorted() {
					if let oldValue = envMap.removeValue(forKey: key) {
						removed.append(key)
						if secretKeysInEnv.contains(key), !oldValue.isEmpty {
							removedOldValues.append(SecretBytes(utf8: oldValue))
						}
					}
				}
				if !removed.isEmpty { removedRawKeys[env] = removed }
				updatedValues[env] = envMap
			}

			let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }
			let existingOverrides = try readUnlocked(account: overridesAccount)
			let allPurgeValues: [SecretBytes] = request.purgeValues + removedOldValues + request.secrets.map(\.secret)
			let allPurgeTokens: [SecretBytes] = request.purgeTokens

			// Pre-flight #1: refuse before staging if any unlisted raw key in any
			// environment still holds a converted secret value or token.
			try Self.verifyNoSecretMatchesInEnvironments(
				updatedValues,
				purgeValues: allPurgeValues,
				purgeTokens: allPurgeTokens
			)

			// Pre-flight #2: verify local history is readable (or off/unavailable)
			// before staging any broker writes so conversion cannot commit and wedge.
			let preflightHistory = try loadHistoryStoredForPurgeUnlocked(vaultId: vaultId)
			if let preflightHistory {
				let rawSecret = rawValuesData.withUnsafeBytes { SecretBytes(copying: $0) }
				try verifyHistoryTimelineReadableUnlocked(stored: preflightHistory, valuesSecret: rawSecret)
			}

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
				keysByEnvironment: keysToRemoveByEnv,
				values: allPurgeValues,
				tokens: allPurgeTokens
			)

			// Pre-flight #3: verify the planned post-purge overrides contain no
			// remaining converted secrets before staging any broker writes.
			let plannedOverridesRecord: Data? = switch overridePlan {
			case .planned(let writes, let deletes, _):
				if let write = writes.last(where: { $0.account == overridesAccount }) {
					write.bytes.withUnsafeBytes { Data($0) }
				} else if deletes.contains(overridesAccount) {
					nil
				} else {
					existingOverrides
				}
			case .unchanged, .needsNames:
				existingOverrides
			}
			let plannedOverridesMarker: Data? = switch overridePlan {
			case .planned(let writes, let deletes, _):
				if let write = writes.last(where: { $0.account == markerAccount }) {
					write.bytes.withUnsafeBytes { Data($0) }
				} else if deletes.contains(markerAccount) {
					nil
				} else {
					postBrokerMarker
				}
			case .unchanged, .needsNames:
				postBrokerMarker
			}
			try verifyNoSecretMatchesInOverridesUnlocked(
				vaultId: vaultId,
				marker: plannedOverridesMarker,
				record: plannedOverridesRecord,
				purgeValues: allPurgeValues,
				purgeTokens: allPurgeTokens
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

			let pendingAccount = Self.pendingConversionAccount(vaultId: vaultId)
			let expectedMirrorSha256Hex = Self.sha256Hex(validated.mirrorBytes)
			let journal = PendingConversionJournal(
				vaultId: vaultId,
				generation: nextGeneration,
				activeBindingsBase64: activeBindingsData.base64EncodedString(),
				priorBindingsBase64: priorBindingsRaw?.base64EncodedString(),
				priorCredentialsBase64: priorCredentials?.withUnsafeBytes { Data($0).base64EncodedString() },
				priorCredentialsRequireApproval: priorCredentialsAccess == .requireApproval,
				keysToRemoveByEnv: keysToRemoveByEnv.mapValues { $0.sorted() },
				secretKeysToRemoveByEnv: secretKeysToRemoveByEnv.mapValues { $0.sorted() },
				expectedMirrorSha256Hex: expectedMirrorSha256Hex,
				purgeValuesBase64: allPurgeValues.map { $0.withUnsafeBytes { Data($0).base64EncodedString() } },
				purgeTokensBase64: allPurgeTokens.map { $0.withUnsafeBytes { Data($0).base64EncodedString() } },
				homePath: request.home.url.path
			)
			var journalData = try JSONEncoder().encode(journal)
			defer { journalData.resetBytes(in: 0..<journalData.count) }

			// Persist the recovery journal BEFORE the first destructive broker write
			// so an interruption at any boundary recovers deterministically.
			try brokerStore.backend.write(account: pendingAccount, data: journalData, access: verifiedAccess)
			do {
				try brokerStore.writeValidatedBindings(raw: stagedBindingsData, vaultId: vaultId)
				try brokerStore.writeCredentials(vaultId: vaultId, record: encodedCredentials, access: verifiedAccess)
				try commitBrokerEnableAndCleanupUnlocked(
					vaultId: vaultId,
					brokerTxns: brokerTxns,
					updatedValuesData: removedRawKeys.isEmpty ? nil : updatedValuesData,
					overrideMutations: overrideMutations
				)
			} catch let error as KeychainStoreError where Self.isIndeterminateTransaction(error) {
				// The shared-group journal may already be committed; keep the staged
				// broker state and pending journal intact so recovery decides.
				throw error
			} catch {
				rollbackBrokerStageUnlocked(
					brokerStore: brokerStore,
					vaultId: vaultId,
					priorBindingsRaw: priorBindingsRaw,
					priorCredentials: priorCredentials,
					priorCredentialsAccess: priorCredentialsAccess,
					pendingAccount: pendingAccount
				)
				throw error
			}

			try brokerStore.writeValidatedBindings(raw: activeBindingsData, vaultId: vaultId)

			let postValuesSecret = (removedRawKeys.isEmpty ? rawValuesData : updatedValuesData)
				.withUnsafeBytes { SecretBytes(copying: $0) }
			let historyOutcome = try purgeConvertedValuesFromHistoryUnlocked(
				vaultId: vaultId,
				convertedKeysByEnv: keysToRemoveByEnv,
				secretKeysByEnv: secretKeysToRemoveByEnv,
				purgeValues: allPurgeValues,
				purgeTokens: allPurgeTokens,
				valuesSecret: postValuesSecret
			)
			try Self.removeLegacyVaultFileStrict(vaultId: vaultId, home: request.home)
			try rotateCacheHmacUnlocked()

			try verifyConversionPostConditionsUnlocked(
				vaultId: vaultId,
				brokerStore: brokerStore,
				convertedKeysByEnv: keysToRemoveByEnv,
				secretKeysByEnv: secretKeysToRemoveByEnv,
				purgeValues: allPurgeValues,
				purgeTokens: allPurgeTokens,
				home: request.home,
				skipHistoryRescan: !historyOutcome.hadInitialMatches
			)

			_ = try brokerStore.backend.delete(account: pendingAccount)

			let decodedMirror: BrokeredMirror
			do { decodedMirror = try JSONDecoder().decode(BrokeredMirror.self, from: validated.mirrorBytes) } catch {
				throw KeychainStoreError.integrityValidationFailed
			}
			return VaultBrokerConversionResult(
				bindings: activeRecord,
				mirror: decodedMirror,
				removedRawKeys: removedRawKeys,
				purgedOverrideKeys: purgedOverrideKeys,
				historyEntriesPurged: historyOutcome.purgedCount,
				cacheHmacRotated: true
			)
		}
	}

	/// Removes one brokered binding. If it was the project's last binding, runs
	/// `lpm_env_brokered_plan(disable)` and deletes `bindings:` and `credentials:`.
	func removeBrokeredBinding(vaultId: String, bindingId: String) throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			try resumePendingConversionIfNeededUnlocked(vaultId: vaultId)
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
				guard updated.bindings.isEmpty else {
					throw KeychainStoreError.integrityValidationFailed
				}
				_ = try brokerStore.deleteBindings(vaultId: vaultId)
				_ = try brokerStore.deleteCredentials(vaultId: vaultId)
				return
			}

			if updated.bindings.isEmpty {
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
			try brokerStore.writeValidatedBindings(raw: updatedBindingsData, vaultId: vaultId)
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

	/// Updates an existing brokered binding's allow-listed mutable metadata
	/// (for example allowed hosts, placements, path policy, or TLS trust) while
	/// preserving immutable identity/target fields, re-validating full invariants,
	/// and rolling back broker records if updating the shared mirror fails.
	func updateBrokeredBinding(
		vaultId: String,
		binding: ProjectBindingsRecord.BindingRecord
	) throws -> ProjectBindingsRecord {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			guard let brokerStore else {
				throw KeychainStoreError.brokered(
					code: "brokered.store_unavailable",
					message: "Broker Keychain group is unavailable."
				)
			}
			guard let existing = try brokerStore.readBindings(vaultId: vaultId),
				let index = existing.record.bindings.firstIndex(where: { $0.id == binding.id })
			else {
				throw KeychainStoreError.brokered(
					code: "brokered.binding_not_found",
					message: "The brokered binding no longer exists."
				)
			}
			guard let currentMarker = try markerUnlocked(vaultId),
				let currentProtection = try effectiveProtectionUnlocked(vaultId: vaultId)
			else {
				throw KeychainStoreError.brokered(
					code: "brokered.protection_required",
					message: "Turn on secret hiding before editing brokered credentials."
				)
			}

			let original = existing.record.bindings[index]
			// The caller edited the binding as it stood then; a newer one, changed since by the CLI or
			// another window, would otherwise take back fields from the older copy.
			guard original.generation == binding.generation else {
				throw KeychainStoreError.brokered(
					code: "brokered.binding_changed",
					message: "This binding changed since it was opened. Look at it again before saving."
				)
			}
			var replacement = original
			replacement.label = binding.label
			replacement.hiddenForm = binding.hiddenForm
			replacement.policy = binding.policy

			switch (original.spec, binding.spec) {
			case (.postgresql(var origPg), .postgresql(let nextPg)):
				origPg.trust = nextPg.trust
				origPg.keptParams = nextPg.keptParams
				origPg.routingOptions = nextPg.routingOptions
				origPg.requireChannelBinding = nextPg.requireChannelBinding
				origPg.requireAuth = nextPg.requireAuth
				replacement.spec = .postgresql(origPg)
			case (.http(var origHttp), .http(let nextHttp)):
				origHttp.hosts = nextHttp.hosts
				origHttp.placements = nextHttp.placements
				origHttp.pathPolicy = nextHttp.pathPolicy
				origHttp.upstreamTrust = nextHttp.upstreamTrust
				origHttp.redactResponseFields = nextHttp.redactResponseFields
				origHttp.isAdminClass = origHttp.isAdminClass || nextHttp.isAdminClass
				replacement.spec = .http(origHttp)
			default:
				throw KeychainStoreError.brokered(
					code: "brokered.kind_mismatch",
					message: "Cannot change a brokered binding’s protocol kind."
				)
			}

			var updated = existing.record
			let nextGeneration = updated.generation + 1
			replacement.generation = nextGeneration
			updated.generation = nextGeneration
			updated.bindings[index] = replacement

			let rawValues = try readUnlocked(account: vaultId).map { try decodeRawEnvironments($0) } ?? [:]
			let rawKeys = rawValues.compactMapValues { map in map.isEmpty ? nil : map.keys.sorted() }
			let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }
			let existingOverrides = try readUnlocked(account: overridesAccount)
			let overrideKeys = try currentOverrideKeysUnlocked(vaultId: vaultId, marker: currentMarker, record: existingOverrides)
			let protectionData = try brokeredCall { try currentProtection.encoded() }
			let hasCloudSync = try hasCloudSyncUnlocked(vaultId: vaultId)

			let updatedBindingsData = try brokeredCall { try updated.encoded() }
			let validated = try brokeredCall {
				try BrokeredEngine.validateBindings(
					vaultId: vaultId,
					bindings: updatedBindingsData,
					invariants: .init(
						valuesItemExists: true,
						rawKeys: rawKeys,
						overrideKeys: overrideKeys,
						protection: protectionData,
						hasCloudSync: hasCloudSync
					)
				)
			}

			let previousCreds = try brokerStore.readCredentials(vaultId: vaultId)
			var entries: [BrokeredEngine.CredentialEntry] = []
			if let previousCreds {
				let extracted = try brokeredCall { try BrokeredEngine.extractBase64Credentials(from: previousCreds) }
				for entry in extracted {
					let rawSecret = try brokeredCall { try BrokeredEngine.decodeBase64Secret(entry.base64) }
					entries.append(.init(bindingId: entry.bindingId, secret: rawSecret))
				}
			}
			let encodedCreds = try brokeredCall {
				try BrokeredEngine.encodeCredentials(
					vaultId: vaultId,
					generation: nextGeneration,
					bindings: updatedBindingsData,
					entries: entries
				)
			}
			let access = try verifiedValuesAccessUnlocked(vaultId: vaultId)
			let txns = try brokeredCall {
				try BrokeredEngine.planEnable(vaultId: vaultId, marker: currentMarker, mirror: validated.mirrorBytes)
			}

			try brokerStore.writeValidatedBindings(raw: updatedBindingsData, vaultId: vaultId)
			do {
				try brokerStore.writeCredentials(vaultId: vaultId, record: encodedCreds, access: access)
				for tx in txns {
					let mutations: [VaultKeychainMutation] =
						tx.writes.map { .write(account: $0.account, data: $0.bytes) }
						+ tx.deletes.map { .delete(account: $0) }
					try applyVaultTransaction(mutations, history: nil)
				}
			} catch {
				_ = try? brokerStore.writeValidatedBindings(raw: existing.raw, vaultId: vaultId)
				if let previousCreds {
					_ = try? brokerStore.writeCredentials(vaultId: vaultId, record: previousCreds, access: access)
				}
				throw error
			}
			return updated
		}
	}

	/// Atomically replaces the stored secret for an active brokered binding,
	/// optionally updating its binding metadata/destination (e.g. after explicit
	/// scope review for a PostgreSQL destination change). Preserves all other
	/// bindings and rolls back cleanly if any write fails.
	func replaceBrokeredCredential(
		vaultId: String,
		bindingId: String,
		newSecret: SecretBytes,
		updatedBinding: ProjectBindingsRecord.BindingRecord? = nil
	) throws -> ProjectBindingsRecord {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			guard let brokerStore else {
				throw KeychainStoreError.brokered(
					code: "brokered.store_unavailable",
					message: "Broker Keychain group is unavailable."
				)
			}
			guard EnvValidation.isSafeVaultId(vaultId) else {
				throw KeychainStoreError.status(operation: "validate vault ID", code: errSecParam)
			}
			guard newSecret.count > 0 else {
				throw KeychainStoreError.brokered(
					code: "brokered.empty_secret",
					message: "Enter a replacement credential before saving."
				)
			}
			guard let existing = try brokerStore.readBindings(vaultId: vaultId),
				let index = existing.record.bindings.firstIndex(where: { $0.id == bindingId })
			else {
				throw KeychainStoreError.brokered(
					code: "brokered.binding_not_found",
					message: "The brokered binding no longer exists."
				)
			}
			let original = existing.record.bindings[index]
			if case .disabled = original.state {
				throw KeychainStoreError.brokered(
					code: "brokered.binding_disabled",
					message: "Cannot replace the credential for a disabled binding."
				)
			}
			guard let currentMarker = try markerUnlocked(vaultId),
				let currentProtection = try effectiveProtectionUnlocked(vaultId: vaultId)
			else {
				throw KeychainStoreError.brokered(
					code: "brokered.protection_required",
					message: "Turn on secret hiding before replacing brokered credentials."
				)
			}

			var replacement = original
			if let next = updatedBinding {
				guard next.id == original.id,
					next.environment == original.environment,
					next.key == original.key
				else {
					throw KeychainStoreError.brokered(
						code: "brokered.binding_mismatch",
						message: "Replacement binding identity does not match the active binding."
					)
				}
				replacement.label = next.label
				replacement.hiddenForm = next.hiddenForm
				replacement.placeholderShape = next.placeholderShape
				replacement.policy = next.policy
				switch (original.spec, next.spec) {
				case (.postgresql, .postgresql(let nextPg)):
					replacement.spec = .postgresql(nextPg)
				case (.http(let origHttp), .http(var nextHttp)):
					nextHttp.isAdminClass = origHttp.isAdminClass || nextHttp.isAdminClass
					replacement.spec = .http(nextHttp)
				default:
					throw KeychainStoreError.brokered(
						code: "brokered.kind_mismatch",
						message: "Cannot change a brokered binding’s protocol kind."
					)
				}
			}
			// Replacing a held credential reactivates the binding under the new secret.
			replacement.state = .active

			var updated = existing.record
			let nextGeneration = updated.generation + 1
			replacement.generation = nextGeneration
			updated.generation = nextGeneration
			updated.bindings[index] = replacement

			let rawValues = try readUnlocked(account: vaultId).map { try decodeRawEnvironments($0) } ?? [:]
			let rawKeys = rawValues.compactMapValues { map in map.isEmpty ? nil : map.keys.sorted() }
			let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }
			let existingOverrides = try readUnlocked(account: overridesAccount)
			let overrideKeys = try currentOverrideKeysUnlocked(vaultId: vaultId, marker: currentMarker, record: existingOverrides)
			let protectionData = try brokeredCall { try currentProtection.encoded() }
			let hasCloudSync = try hasCloudSyncUnlocked(vaultId: vaultId)

			let updatedBindingsData = try brokeredCall { try updated.encoded() }
			let validated = try brokeredCall {
				try BrokeredEngine.validateBindings(
					vaultId: vaultId,
					bindings: updatedBindingsData,
					invariants: .init(
						valuesItemExists: true,
						rawKeys: rawKeys,
						overrideKeys: overrideKeys,
						protection: protectionData,
						hasCloudSync: hasCloudSync
					)
				)
			}

			let previousCreds = try brokerStore.readCredentials(vaultId: vaultId)
			var entries: [BrokeredEngine.CredentialEntry] = []
			if let previousCreds {
				let extracted = try brokeredCall { try BrokeredEngine.extractBase64Credentials(from: previousCreds) }
				for entry in extracted where entry.bindingId != bindingId {
					let rawSecret = try brokeredCall { try BrokeredEngine.decodeBase64Secret(entry.base64) }
					entries.append(.init(bindingId: entry.bindingId, secret: rawSecret))
				}
			}
			entries.append(.init(bindingId: bindingId, secret: newSecret))

			let encodedCreds = try brokeredCall {
				try BrokeredEngine.encodeCredentials(
					vaultId: vaultId,
					generation: nextGeneration,
					bindings: updatedBindingsData,
					entries: entries
				)
			}
			let access = try verifiedValuesAccessUnlocked(vaultId: vaultId)
			let txns = try brokeredCall {
				try BrokeredEngine.planEnable(vaultId: vaultId, marker: currentMarker, mirror: validated.mirrorBytes)
			}

			try brokerStore.writeValidatedBindings(raw: updatedBindingsData, vaultId: vaultId)
			do {
				try brokerStore.writeCredentials(vaultId: vaultId, record: encodedCreds, access: access)
				for tx in txns {
					let mutations: [VaultKeychainMutation] =
						tx.writes.map { .write(account: $0.account, data: $0.bytes) }
						+ tx.deletes.map { .delete(account: $0) }
					try applyVaultTransaction(mutations, history: nil)
				}
			} catch {
				_ = try? brokerStore.writeValidatedBindings(raw: existing.raw, vaultId: vaultId)
				if let previousCreds {
					_ = try? brokerStore.writeCredentials(vaultId: vaultId, record: previousCreds, access: access)
				}
				throw error
			}
			return updated
		}
	}

	/// Reads a single active brokered binding's raw secret bytes for explicit
	/// local-only reveal inside the unlocked Vault UI. Never persisted, logged,
	/// or exposed to CLI/Agent/export paths.
	func revealBrokeredCredential(
		vaultId: String,
		bindingId: String
	) throws -> SecretBytes {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			guard let brokerStore else {
				throw KeychainStoreError.brokered(
					code: "brokered.store_unavailable",
					message: "Broker Keychain group is unavailable."
				)
			}
			guard EnvValidation.isSafeVaultId(vaultId) else {
				throw KeychainStoreError.status(operation: "validate vault ID", code: errSecParam)
			}
			guard let existing = try brokerStore.readBindings(vaultId: vaultId),
				let match = existing.record.bindings.first(where: { $0.id == bindingId }),
				match.state != .disabled
			else {
				throw KeychainStoreError.brokered(
					code: "brokered.binding_not_found",
					message: "The brokered binding no longer exists."
				)
			}
			guard let creds = try brokerStore.readCredentials(vaultId: vaultId) else {
				throw KeychainStoreError.brokered(
					code: "brokered.credentials_missing",
					message: "Stored credential payload is missing for this binding."
				)
			}
			let extracted = try brokeredCall { try BrokeredEngine.extractBase64Credentials(from: creds) }
			guard let entry = extracted.first(where: { $0.bindingId == bindingId }) else {
				throw KeychainStoreError.brokered(
					code: "brokered.credentials_missing",
					message: "Stored credential entry is missing for this binding."
				)
			}
			return try brokeredCall { try BrokeredEngine.decodeBase64Secret(entry.base64) }
		}
	}

	/// Executes the mandatory four-stage backup restore order enforced by
	/// `lpm_env_backup_plan_restore` with full preflight, invariant validation,
	/// local-binding preservation, stricter-policy merging, and rollback.
	func executeFourStageProtectedRestore(
		vaultId: String,
		backupRawEnvironments: [String: [String: String]],
		finalRawEnvironments: [String: [String: String]],
		payload: VaultProtectedRestorePayload,
		isNewProject: Bool,
		home: LPMHome = .current,
		preflightValues: () throws -> VaultRestoreWriteResult?,
		writeValues: () throws -> VaultRestoreWriteResult,
		snapshotPriorMetadata: (() throws -> VaultKeychainMutation?)? = nil,
		snapshotPriorIndexTargets: (() throws -> [String])? = nil,
		rollbackListedCreateIndexAndPayload: (() throws -> Void)? = nil
	) throws -> VaultRestoreWriteResult {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			try resumePendingConversionIfNeededUnlocked(vaultId: vaultId)
			let listing = try listingUnlocked()
			let existsLocally = listing[vaultId] != nil

			let markerAccount = try markerAccountName(vaultId)
			let protectionAccount = try engine {
				try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.protectionKind, vaultId: vaultId)
			}
			let brokeredMirrorAccount = try engine {
				try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.brokeredKind, vaultId: vaultId)
			}
			let hasBrokerItems = (payload.brokerBindings?.bindings.isEmpty == false) || !payload.brokerCredentials.isEmpty

			var localStateUnknown = false
			let localMarker: Data?
			if listing[markerAccount] != nil {
				do { localMarker = try markerUnlocked(vaultId) } catch { localMarker = nil; localStateUnknown = true }
			} else {
				localMarker = nil
			}

			var priorSharedProtectionRaw: Data?
			var localSharedProtection: ProtectionRecord?
			if listing[protectionAccount] != nil {
				do {
					let raw = try readUnlocked(account: protectionAccount)
					priorSharedProtectionRaw = raw
					if let raw {
						localSharedProtection = try brokeredCall { try ProtectionRecord.parse(vaultId: vaultId, data: raw) }
					}
				} catch {
					localStateUnknown = true
				}
			}

			var priorBrokerProtectionRaw: Data?
			var localBrokerProtection: ProtectionRecord?
			if let brokerStore {
				do {
					let account = try brokeredCall { try BrokeredEngine.protectionAccount(vaultId: vaultId) }
					let raw = try brokerStore.backend.read(account: account)
					priorBrokerProtectionRaw = raw
					if let raw {
						localBrokerProtection = try brokeredCall { try ProtectionRecord.parse(vaultId: vaultId, data: raw) }
					}
				} catch {
					localStateUnknown = true
				}
			}

			let effectiveLocalProtection: ProtectionRecord? = {
				switch (localBrokerProtection, localSharedProtection) {
				case let (broker?, shared?):
					return broker.isStricterOrNewer(than: shared) ? broker : shared
				case let (broker?, nil):
					return broker
				case let (nil, shared?):
					return shared
				case (nil, nil):
					return nil
				}
			}()

			let localMarkerHasProtected: Bool
			let localMarkerHasBrokered: Bool
			if let localMarker {
				do {
					let parsed = try LPMConfigJSON(parsing: localMarker, rejectDuplicateKeys: true)
					if case .object(let features)? = parsed["features"] {
						localMarkerHasProtected = features.contains { $0.key == ProtectionMarkerPlanner.featureName }
						localMarkerHasBrokered = features.contains { $0.key == ProtectionMarkerPlanner.brokeredFeatureName }
					} else {
						localMarkerHasProtected = false
						localMarkerHasBrokered = false
						localStateUnknown = true
					}
				} catch {
					localMarkerHasProtected = false
					localMarkerHasBrokered = false
					localStateUnknown = true
				}
			} else {
				localMarkerHasProtected = false
				localMarkerHasBrokered = false
			}

			var localBindingsRead: (record: ProjectBindingsRecord, raw: Data)?
			do { localBindingsRead = try brokerStore?.readBindings(vaultId: vaultId) } catch { localStateUnknown = true }
			let localBindings = localBindingsRead?.record

			var localConvertedKeys = localBindings?.exposedKeysByEnvironment ?? [:]
			var sharedMirrorRaw: Data?
			if listing[brokeredMirrorAccount] != nil {
				do { sharedMirrorRaw = try readUnlocked(account: brokeredMirrorAccount) } catch { localStateUnknown = true }
			}
			if let sharedMirrorRaw {
				if let mirror = try? JSONDecoder().decode(BrokeredMirror.self, from: sharedMirrorRaw) {
					for (env, entries) in mirror.environments {
						var keys = Set(localConvertedKeys[env] ?? [])
						keys.formUnion(entries.keys)
						if !keys.isEmpty { localConvertedKeys[env] = keys.sorted() }
					}
				} else {
					localStateUnknown = true
				}
			}

			if localMarkerHasProtected && effectiveLocalProtection == nil { localStateUnknown = true }
			if localMarkerHasBrokered && (localBindings?.bindings.isEmpty ?? true) { localStateUnknown = true }
			if existsLocally, localMarker != nil {
				let assessment = try? CompanionEngine.assess(vaultId: vaultId, .init(marker: localMarker))
				if assessment == nil || assessment?.marker == .invalid { localStateUnknown = true }
			}

			// When merging into a locally converted project, detect incoming raw
			// values that carry an already-brokered credential (including equivalent
			// PostgreSQL URLs or percent-encoded passwords under alias names) so
			// restore refuses reintroducing converted secrets.
			var cachedLocalCredentials: SecretBytes?
			var localCredentialsLoaded = false
			func loadLocalCredentialsOnce() throws -> SecretBytes? {
				if !localCredentialsLoaded {
					cachedLocalCredentials = try brokerStore?.readCredentials(vaultId: vaultId)
					localCredentialsLoaded = true
				}
				return cachedLocalCredentials
			}

			if existsLocally,
				let localBindingsRead,
				localBindingsRead.record.hasExposedBindings,
				!backupRawEnvironments.isEmpty
			{
				if let localCreds = try loadLocalCredentialsOnce() {
					do {
						_ = try brokeredCall {
							try BrokeredEngine.validateCredentials(
								vaultId: vaultId,
								bindings: localBindingsRead.raw,
								credentials: localCreds
							)
						}
						let aliasMatches = try Self.detectBrokeredAliasKeys(
							incomingEnvironments: backupRawEnvironments,
							localBindings: localBindingsRead.record,
							localCredentials: localCreds
						)
						for (env, keys) in aliasMatches {
							var merged = Set(localConvertedKeys[env] ?? [])
							merged.formUnion(keys)
							if !merged.isEmpty { localConvertedKeys[env] = merged.sorted() }
						}
					} catch {
						localStateUnknown = true
					}
				} else {
					localStateUnknown = true
				}
			}

			let backupRawKeys = backupRawEnvironments.compactMapValues { map in map.isEmpty ? nil : map.keys.sorted() }
			let finalRawKeys = finalRawEnvironments.compactMapValues { map in map.isEmpty ? nil : map.keys.sorted() }

			let backupSpec = BackupEngine.RestorePlanBackupProject(
				vaultId: vaultId,
				hasRawValues: !backupRawKeys.isEmpty,
				rawKeys: backupRawKeys.isEmpty ? nil : backupRawKeys,
				hasBrokerItems: hasBrokerItems,
				hasProtection: payload.protection != nil,
				backupGeneration: payload.protection?.generation
			)
			let localSpec = BackupEngine.RestorePlanLocalProject(
				vaultId: vaultId,
				exists: existsLocally,
				isProtected: effectiveLocalProtection != nil || localMarkerHasProtected,
				isConverted: !localConvertedKeys.isEmpty || localMarkerHasBrokered,
				convertedKeys: localConvertedKeys.isEmpty ? nil : localConvertedKeys,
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
			if hasBrokerItems, try hasCloudSyncUnlocked(vaultId: vaultId) {
				return .failure(.brokered(
					code: "brokered.cloud_sync_incompatible_with_brokered",
					message: "Turn off cloud sync before restoring brokered credentials into this project."
				))
			}

			if let preflightFailure = try preflightValues() {
				return preflightFailure
			}

			let writesProtectionOrBroker = (payload.protection != nil) || hasBrokerItems
			// Plain unprotected restores with no broker items don't touch protection or broker records.
			if !writesProtectionOrBroker && localBindingsRead == nil {
				let valuesResult = try writeValues()
				if case .written = valuesResult, effectiveLocalProtection != nil {
					try Self.removeLegacyVaultFileStrict(vaultId: vaultId, home: home)
				}
				return valuesResult
			}

			// Compute effective restored protection (never widening a stricter existing local policy).
			var finalProtection: ProtectionRecord?
			if let incomingProtection = payload.protection, let targetGeneration = plan.writeGenerations[vaultId] {
				if let existingProtection = effectiveLocalProtection {
					finalProtection = Self.mergeStricterProtection(
						local: existingProtection,
						incoming: incomingProtection,
						generation: targetGeneration
					)
				} else {
					var copy = incomingProtection
					copy.generation = targetGeneration
					finalProtection = copy
				}
			} else {
				finalProtection = effectiveLocalProtection
			}

			let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }
			let currentOverrides = (existsLocally && listing[overridesAccount] != nil)
				? try readUnlocked(account: overridesAccount)
				: nil
			let currentOverrideKeys = (existsLocally && currentOverrides != nil)
				? try currentOverrideKeysUnlocked(vaultId: vaultId, marker: localMarker, record: currentOverrides)
				: [:]
			let finalProtectionData = try finalProtection.map { record in
				try brokeredCall { try record.encoded() }
			}

			var stagedBindingsData: Data?
			var finalBindingsData: Data?
			var finalBindingsHaveExposed = false
			var encodedCredentials: SecretBytes?
			var finalMirrorBytes: Data?

			if hasBrokerItems, brokerStore != nil {
				guard let incomingBindings = payload.brokerBindings, !incomingBindings.bindings.isEmpty else {
					return .failure(.brokered(code: "backup.inconsistent_project", message: "Backup broker bindings are missing."))
				}
				let nextBindingsGen = max(localBindings?.generation ?? 0, incomingBindings.generation) + 1
				let incomingIds = Set(incomingBindings.bindings.map(\.id))

				// Preserve local-only bindings and credentials when merging into an existing converted project.
				var mergedFinalBindings = (localBindings?.bindings ?? []).filter {
					$0.state != .disabled && !incomingIds.contains($0.id)
				}
				var mergedStagedBindings = mergedFinalBindings
				let preservedLocalIds = Set(mergedFinalBindings.map(\.id))
				for var binding in incomingBindings.bindings {
					binding.generation = nextBindingsGen
					var staged = binding
					staged.state = .disabled
					mergedStagedBindings.append(staged)
					// Preserve the incoming binding's recorded state (active, held, or disabled).
					mergedFinalBindings.append(binding)
				}

				let stagedRecord = ProjectBindingsRecord(
					vaultId: vaultId,
					generation: nextBindingsGen,
					projectLabel: incomingBindings.projectLabel,
					bindings: mergedStagedBindings
				)
				let finalRecord = ProjectBindingsRecord(
					vaultId: vaultId,
					generation: nextBindingsGen,
					projectLabel: incomingBindings.projectLabel,
					bindings: mergedFinalBindings
				)
				let finalData = try brokeredCall { try finalRecord.encoded() }
				let stagedData = try brokeredCall { try stagedRecord.encoded() }

				// Validate complete merged state against Rust broker invariants before writing anything.
				let validated = try brokeredCall {
					try BrokeredEngine.validateBindings(
						vaultId: vaultId,
						bindings: finalData,
						invariants: .init(
							valuesItemExists: true,
							rawKeys: finalRawKeys,
							overrideKeys: currentOverrideKeys,
							protection: finalProtectionData,
							hasCloudSync: false
						)
					)
				}

				var entries: [BrokeredEngine.CredentialEntry] = []
				if !preservedLocalIds.isEmpty {
					guard let localBindingsRead, let priorCreds = try loadLocalCredentialsOnce() else {
						return .failure(.brokered(
							code: "brokered.credentials_missing",
							message: "Local broker credentials are missing for preserved bindings."
						))
					}
					_ = try brokeredCall {
						try BrokeredEngine.validateCredentials(
							vaultId: vaultId,
							bindings: localBindingsRead.raw,
							credentials: priorCreds
						)
					}
					let extracted = try brokeredCall { try BrokeredEngine.extractBase64Credentials(from: priorCreds) }
					for entry in extracted where preservedLocalIds.contains(entry.bindingId) {
						let decoded = try brokeredCall { try BrokeredEngine.decodeBase64Secret(entry.base64) }
						entries.append(.init(bindingId: entry.bindingId, secret: decoded))
					}
				}
				for cred in payload.brokerCredentials where cred.vaultId == vaultId {
					let decoded = try brokeredCall { try BrokeredEngine.decodeBase64Secret(cred.credential) }
					entries.append(.init(bindingId: cred.bindingId, secret: decoded))
				}
				let creds = try brokeredCall {
					try BrokeredEngine.encodeCredentials(
						vaultId: vaultId,
						generation: nextBindingsGen,
						bindings: finalData,
						entries: entries
					)
				}
				_ = try brokeredCall {
					try BrokeredEngine.validateCredentials(vaultId: vaultId, bindings: stagedData, credentials: creds)
				}
				stagedBindingsData = stagedData
				finalBindingsData = finalData
				finalBindingsHaveExposed = finalRecord.hasExposedBindings
				encodedCredentials = creds
				finalMirrorBytes = validated.mirrorBytes
			} else if let localBindingsRead {
				// Even when the backup carries no broker items, verify merged raw keys don't shadow existing bindings.
				_ = try brokeredCall {
					try BrokeredEngine.validateBindings(
						vaultId: vaultId,
						bindings: localBindingsRead.raw,
						existingMirror: sharedMirrorRaw,
						invariants: .init(
							valuesItemExists: true,
							rawKeys: finalRawKeys,
							overrideKeys: currentOverrideKeys,
							protection: finalProtectionData,
							hasCloudSync: false
						)
					)
				}
				if !writesProtectionOrBroker {
					let valuesResult = try writeValues()
					if case .written = valuesResult, finalProtection != nil {
						try Self.removeLegacyVaultFileStrict(vaultId: vaultId, home: home)
					}
					return valuesResult
				}
			}

			// Snapshot prior state inside this single lock before staging any mutation.
			let priorMetadataMutation: VaultKeychainMutation? = try snapshotPriorMetadata?()
			let priorBrokerBindingsRaw = localBindingsRead?.raw
			let priorBrokerCredentials: SecretBytes? = hasBrokerItems ? (try loadLocalCredentialsOnce()) : nil
			let priorBrokerCredentialsAccess: VaultCliAccess = {
				guard hasBrokerItems, priorBrokerCredentials != nil, let brokerStore,
					let credsAccount = try? BrokeredEngine.credentialsAccount(vaultId: vaultId),
					let access = try? brokerStore.backend.cliAccess(account: credsAccount)
				else { return .requireApproval }
				return access
			}()
			let syncAccount = VaultKeychainRecordContract.syncMetadataAccount(vaultId: vaultId)
			let priorValuesData: Data? = existsLocally ? try readUnlocked(account: vaultId) : nil
			let priorSyncMetadataData: Data? = (existsLocally && listing[syncAccount] != nil)
				? try readUnlocked(account: syncAccount)
				: nil
			let preExistingAccounts = Set(listing.keys)
			var preExistingCreateSnapshots: [(account: String, data: Data, access: VaultCliAccess)] = []
			if !existsLocally {
				let encodedVaultId = Data(vaultId.utf8).base64EncodedString()
					.replacingOccurrences(of: "+", with: "-")
					.replacingOccurrences(of: "/", with: "_")
					.replacingOccurrences(of: "=", with: "")
				var targetAccounts = Set<String>([
					markerAccount,
					protectionAccount,
					brokeredMirrorAccount,
					syncAccount,
				])
				for account in listing.keys where account.hasPrefix("__vault_companion_v1__:") && account.hasSuffix(":\(encodedVaultId)") {
					targetAccounts.insert(account)
				}
				if let indexTargets = try snapshotPriorIndexTargets?() {
					for account in indexTargets {
						// Fail closed before staging if the index marker, this project's metadata,
						// or the target discovery shard has contradictory approval metadata.
						if let accessResult = listing[account] {
							_ = try accessResult.get()
						}
					}
				}
				for account in targetAccounts.sorted() {
					guard let accessResult = listing[account] else { continue }
					// Fail closed BEFORE staging if any target record's access policy cannot be snapshotted cleanly.
					let access = try accessResult.get()
					if let data = try readUnlocked(account: account) {
						preExistingCreateSnapshots.append((account: account, data: data, access: access))
					}
				}
			}
			activeRestorePreExistingAccounts = existsLocally ? nil : preExistingAccounts
			accountsCreatedDuringRestore.removeAll()
			accountsModifiedDuringRestore.removeAll()
			defer {
				activeRestorePreExistingAccounts = nil
				accountsCreatedDuringRestore.removeAll()
				accountsModifiedDuringRestore.removeAll()
			}
			var valuesCommitted = false
			var valuesWriteAttempted = false

			enum RollbackOpOutcome {
				case succeeded
				case failedPreCommit
				case indeterminate
			}

			func runRollbackOp(_ op: () throws -> Void) -> RollbackOpOutcome {
				for attempt in 0..<2 {
					do {
						try op()
						return .succeeded
					} catch KeychainStoreError.transactionOutcomeIndeterminate {
						return .indeterminate
					} catch {
						if attempt == 1 { return .failedPreCommit }
					}
				}
				return .failedPreCommit
			}

			func rollbackRestoreStages() -> Bool {
				// Discard any pending history queued by Stage 3 before touching Keychain so
				// an indeterminate rollback can never let the outer lock flush history over
				// a committed rollback journal or record failed merge values.
				clearHistoryScopeUnlocked(vaultId: vaultId)

				// If Stage 3 committed (or attempted creating a new project's values),
				// roll values back FIRST before touching broker items, protection, or
				// marker so surviving values keep verifiable protection and broker state.
				var valuesRolledBack = !valuesCommitted && !(valuesWriteAttempted && !existsLocally)
				var existingSharedRolledBackWithValues = false
				var existingValuesRollbackOutcome: RollbackOpOutcome = .succeeded
				var existingValuesRollbackCommitted = false
				if valuesCommitted || (valuesWriteAttempted && !existsLocally) {
					if existsLocally, let priorValuesData {
						// Restore values AND prior shared marker/protection/mirror in ONE atomic
						// transaction so even if journal deletion fails (indeterminate outcome),
						// recovery restores values, mirror, and marker together in lockstep with
						// the restored broker bindings and credentials.
						var restoreValues: [VaultKeychainMutation] = [.write(account: vaultId, data: priorValuesData)]
						if let priorMetadataMutation {
							restoreValues.append(priorMetadataMutation)
						}
						if let priorSyncMetadataData {
							restoreValues.append(.write(account: syncAccount, data: priorSyncMetadataData))
						} else if listing[syncAccount] == nil {
							restoreValues.append(.delete(account: syncAccount))
						}
						if Self.markerFeatureState(localMarker, named: "history") == nil,
							let currentNames = try? projectNamesUnlocked(vaultId)
						{
							for name in currentNames.sorted()
							where !preExistingAccounts.contains(name)
								&& name != markerAccount
								&& name != protectionAccount
								&& name != brokeredMirrorAccount
							{
								restoreValues.append(.delete(account: name))
							}
						}
						if let localMarker {
							restoreValues.append(.write(account: markerAccount, data: localMarker))
						} else {
							restoreValues.append(.delete(account: markerAccount))
						}
						if let priorSharedProtectionRaw {
							restoreValues.append(.write(account: protectionAccount, data: priorSharedProtectionRaw))
						} else {
							restoreValues.append(.delete(account: protectionAccount))
						}
						if let sharedMirrorRaw {
							restoreValues.append(.write(account: brokeredMirrorAccount, data: sharedMirrorRaw))
						} else {
							restoreValues.append(.delete(account: brokeredMirrorAccount))
						}
						existingValuesRollbackOutcome = runRollbackOp {
							try applyVaultTransaction(restoreValues, history: nil, allowOmittedHistoryForBrokerPurge: true)
						}
						if existingValuesRollbackOutcome == .succeeded {
							valuesRolledBack = true
							existingSharedRolledBackWithValues = true
							existingValuesRollbackCommitted = true
						} else if existingValuesRollbackOutcome == .indeterminate {
							existingValuesRollbackCommitted = lastTransactionCommitWasVerified
						}
					} else if !existsLocally {
						let outcome: RollbackOpOutcome
						if valuesCommitted, let rollbackListedCreateIndexAndPayload {
							outcome = runRollbackOp {
								try rollbackListedCreateIndexAndPayload()
							}
						} else {
							outcome = runRollbackOp {
								try applyVaultTransaction(
									[.delete(account: vaultId)],
									history: nil,
									allowOmittedHistoryForBrokerPurge: true
								)
							}
						}
						let deletedOk: Bool
						if outcome == .succeeded {
							do { deletedOk = (try readUnlocked(account: vaultId)) == nil } catch { deletedOk = false }
						} else {
							deletedOk = false
						}
						if deletedOk {
							accountsCreatedDuringRestore.remove(vaultId)
						}
						valuesRolledBack = deletedOk
					}
				}

				// For an existing-project merge, if THIS rollback transaction's commit was
				// verified in memory, recovery is guaranteed to finish it — reconcile broker
				// bindings, credentials, AND broker protection now without any fallible read.
				let existingRollbackConfirmed = existsLocally && (valuesRolledBack || existingValuesRollbackCommitted)
				let canDeleteStagedBrokerItems = valuesRolledBack || existingRollbackConfirmed

				var brokerItemsRolledBack = true
				if let brokerStore, hasBrokerItems {
					if let priorBrokerBindingsRaw {
						if runRollbackOp({ try brokerStore.writeValidatedBindings(raw: priorBrokerBindingsRaw, vaultId: vaultId) }) != .succeeded {
							brokerItemsRolledBack = false
						}
					} else if canDeleteStagedBrokerItems {
						if runRollbackOp({ _ = try brokerStore.deleteBindings(vaultId: vaultId) }) != .succeeded {
							brokerItemsRolledBack = false
						}
					}
					if let priorBrokerCredentials {
						if runRollbackOp({
							try brokerStore.writeCredentials(
								vaultId: vaultId,
								record: priorBrokerCredentials,
								access: priorBrokerCredentialsAccess
							)
						}) != .succeeded {
							brokerItemsRolledBack = false
						}
					} else if canDeleteStagedBrokerItems {
						if runRollbackOp({ _ = try brokerStore.deleteCredentials(vaultId: vaultId) }) != .succeeded {
							brokerItemsRolledBack = false
						}
					}
				}

				if !valuesRolledBack {
					if existingRollbackConfirmed, let brokerStore, payload.protection != nil {
						if let priorBrokerProtectionRaw {
							_ = runRollbackOp {
								let account = try brokeredCall { try BrokeredEngine.protectionAccount(vaultId: vaultId) }
								try brokerStore.backend.write(account: account, data: priorBrokerProtectionRaw, access: .automatic)
							}
						} else {
							_ = runRollbackOp {
								_ = try brokerStore.deleteProtection(vaultId: vaultId)
							}
						}
					}
					return false
				}

				var sharedRolledBack = true
				if existsLocally {
					if !existingSharedRolledBackWithValues {
						var sharedRestore: [VaultKeychainMutation] = []
						if let localMarker {
							sharedRestore.append(.write(account: markerAccount, data: localMarker))
						} else {
							sharedRestore.append(.delete(account: markerAccount))
						}
						if let priorSharedProtectionRaw {
							sharedRestore.append(.write(account: protectionAccount, data: priorSharedProtectionRaw))
						} else {
							sharedRestore.append(.delete(account: protectionAccount))
						}
						if let sharedMirrorRaw {
							sharedRestore.append(.write(account: brokeredMirrorAccount, data: sharedMirrorRaw))
						} else {
							sharedRestore.append(.delete(account: brokeredMirrorAccount))
						}
						sharedRolledBack = runRollbackOp({
							try applyVaultTransaction(sharedRestore, history: nil, allowOmittedHistoryForBrokerPurge: true)
						}) == .succeeded
					}
				} else {
					let createdSnapshot = accountsCreatedDuringRestore
					let modifiedSnapshot = accountsModifiedDuringRestore

					var createdToDelete = createdSnapshot
					if !(valuesCommitted || valuesWriteAttempted) {
						createdToDelete.remove(vaultId)
					}
					if !createdToDelete.isEmpty {
						let deletes = createdToDelete.sorted().map { VaultKeychainMutation.delete(account: $0) }
						switch runRollbackOp({
							try applyVaultTransaction(deletes, history: nil, allowOmittedHistoryForBrokerPurge: true)
						}) {
						case .succeeded:
							break
						case .indeterminate:
							// Never mask an indeterminate journal outcome with direct deletes; keep
							// broker protection intact and report indeterminate to the caller.
							sharedRolledBack = false
						case .failedPreCommit:
							// Journaled cleanup failed before committing (e.g. blocked journal write).
							// Fall back to ordered verified deletes of newly created records, stopping
							// before deleting the feature marker if any companion delete fails.
							let orderedDeletes = createdToDelete.sorted { lhs, rhs in
								let lhsMarker = lhs == markerAccount
								let rhsMarker = rhs == markerAccount
								if lhsMarker != rhsMarker { return !lhsMarker }
								return lhs < rhs
							}
							for account in orderedDeletes {
								if runRollbackOp({ try deleteVerifiedUnlocked(account: account) }) != .succeeded {
									sharedRolledBack = false
									break
								}
							}
						}
					}

					if sharedRolledBack {
						// Restore ONLY pre-existing vaultId-owned records that THIS restore actually modified.
						for snap in preExistingCreateSnapshots where modifiedSnapshot.contains(snap.account) {
							let outcome = runRollbackOp {
								let currentListing = try listingUnlocked()
								let currentData = try readUnlocked(account: snap.account)
								let currentAccess: VaultCliAccess? = {
									if case .success(let acc) = currentListing[snap.account] { return acc }
									return nil
								}()
								if currentAccess != snap.access || currentData != snap.data {
									try writeVerifiedUnlocked(account: snap.account, data: snap.data, access: snap.access)
								}
							}
							if outcome != .succeeded { sharedRolledBack = false }
						}
					}
				}

				// Keep broker protection intact if shared cleanup failed so local protection remains verifiable on retry.
				guard sharedRolledBack else { return false }

				var brokerProtectionRolledBack = true
				if let brokerStore, payload.protection != nil {
					if let priorBrokerProtectionRaw {
						brokerProtectionRolledBack = runRollbackOp({
							let account = try brokeredCall { try BrokeredEngine.protectionAccount(vaultId: vaultId) }
							try brokerStore.backend.write(account: account, data: priorBrokerProtectionRaw, access: .automatic)
						}) == .succeeded
					} else {
						brokerProtectionRolledBack = runRollbackOp({
							_ = try brokerStore.deleteProtection(vaultId: vaultId)
						}) == .succeeded
					}
				}
				return brokerItemsRolledBack && brokerProtectionRolledBack
			}

			var valuesResult: VaultRestoreWriteResult = .written(warning: nil)
			do {
				for stage in plan.stages {
					switch stage {
					case .protectionAndMarker:
						if let restoredProtection = finalProtection, payload.protection != nil {
							try brokerStore?.writeProtection(restoredProtection)
							let currentMarker = try markerUnlocked(vaultId)
							let markerBytes = try brokeredCall {
								try ProtectionMarkerPlanner.markerBytes(
									vaultId: vaultId, existingMarker: currentMarker, protectedState: "active"
								)
							}
							if currentMarker != markerBytes {
								try applyVaultTransaction([.write(account: markerAccount, data: markerBytes)], history: nil)
							}
							let protectionData = try brokeredCall { try restoredProtection.encoded() }
							if existsLocally {
								try applyVaultTransaction([.write(account: protectionAccount, data: protectionData)], history: nil)
							} else {
								try writeVerifiedUnlocked(account: protectionAccount, data: protectionData, access: .requireApproval)
							}
						}

					case .stageDisabledBrokerItems:
						if let stagedBindingsData, let encodedCredentials, let brokerStore {
							let access: VaultCliAccess = isNewProject
								? .requireApproval
								: (try verifiedValuesAccessUnlocked(vaultId: vaultId))
							try brokerStore.writeValidatedBindings(raw: stagedBindingsData, vaultId: vaultId)
							try brokerStore.writeCredentials(vaultId: vaultId, record: encodedCredentials, access: access)
						}

					case .writeValues:
						accountsWrittenDuringAdd.remove(vaultId)
						do {
							valuesResult = try writeValues()
						} catch {
							valuesWriteAttempted = accountsWrittenDuringAdd.remove(vaultId) != nil
							throw error
						}
						let payloadWrittenByAdd = accountsWrittenDuringAdd.remove(vaultId) != nil
						switch valuesResult {
						case .written:
							valuesWriteAttempted = true
							valuesCommitted = true
						case .failure(.transactionOutcomeIndeterminate):
							// Discard pending history so the outer lock never flushes over an
							// unresolved values transaction journal, and keep protection, marker,
							// and staged broker items intact.
							clearHistoryScopeUnlocked(vaultId: vaultId)
							return valuesResult
						case .changedSinceReview:
							valuesWriteAttempted = payloadWrittenByAdd
							guard rollbackRestoreStages() else {
								return .failure(.transactionOutcomeIndeterminate)
							}
							return valuesResult
						case .failure:
							valuesWriteAttempted = payloadWrittenByAdd
							guard rollbackRestoreStages() else {
								return .failure(.transactionOutcomeIndeterminate)
							}
							return valuesResult
						}

					case .activateBrokerItems:
						if let finalBindingsData, let finalMirrorBytes, let brokerStore {
							if finalBindingsHaveExposed {
								guard let currentMarker = try markerUnlocked(vaultId) else {
									throw KeychainStoreError.integrityValidationFailed
								}
								let txns = try brokeredCall {
									try BrokeredEngine.planEnable(vaultId: vaultId, marker: currentMarker, mirror: finalMirrorBytes)
								}
								var combined: [VaultKeychainMutation] = []
								for tx in txns {
									for write in tx.writes {
										combined.removeAll { $0.account == write.account }
										combined.append(.write(account: write.account, data: write.bytes))
									}
									for del in tx.deletes {
										combined.removeAll { $0.account == del }
										combined.append(.delete(account: del))
									}
								}
								if !combined.isEmpty {
									try applyVaultTransaction(combined, history: nil)
								}
							} else if localMarkerHasBrokered || sharedMirrorRaw != nil {
								guard let currentMarker = try markerUnlocked(vaultId) else {
									throw KeychainStoreError.integrityValidationFailed
								}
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
							}
							try brokerStore.writeValidatedBindings(raw: finalBindingsData, vaultId: vaultId)
						}
					}
				}
				if finalProtection != nil {
					try Self.removeLegacyVaultFileStrict(vaultId: vaultId, home: home)
				}
			} catch {
				if !rollbackRestoreStages() {
					throw KeychainStoreError.transactionOutcomeIndeterminate
				}
				throw error
			}

			return valuesResult
		}
	}

	/// Reconciles broker-group `credentials:<b64url>` ACLs against their values
	/// items, resumes any interrupted conversions, and restores any missing,
	/// damaged, or weaker shared `protection` record or deleted `protected`
	/// marker entry from the broker group's authoritative copy.
	func reconcileBrokerAndProtectionUnlocked(
		brokerListing providedBrokerListing: [String: Result<VaultCliAccess, KeychainStoreError>]? = nil
	) throws -> (accessFixes: Int, restoredProjects: [String]) {
		guard let brokerStore else { return (0, []) }
		let initialBrokerListing = try providedBrokerListing ?? brokerStore.listing()
		let resumedAny = resumeAllPendingConversionsBestEffortUnlocked(brokerListing: initialBrokerListing)
		let brokerListing = resumedAny ? (try brokerStore.listing()) : initialBrokerListing
		guard !brokerListing.isEmpty else { return (0, []) }

		let sharedListing = try listingUnlocked()
		let sortedBrokerKeys = Array(brokerListing.keys).sorted()
		let parsed = try brokeredCall {
			try BrokeredEngine.accounts(parse: sortedBrokerKeys).parsed
		}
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
				let disableIntentAccount = Self.pendingDisableProtectionAccount(vaultId: vaultId)
				let markerProtectedState = Self.markerFeatureState(sharedMarker, named: ProtectionMarkerPlanner.featureName)
				let disableIntentMatchesGeneration: Bool = {
					guard brokerListing[disableIntentAccount] != nil,
						let intentData = try? brokerStore.backend.read(account: disableIntentAccount),
						let intent = Self.decodeDisableIntent(intentData)
					else { return false }
					return intent.vaultId == vaultId && intent.generation == authoritative.generation
				}()
				if disableIntentMatchesGeneration,
					markerProtectedState == "removing" || markerProtectedState == nil
				{
					// Finish a Vault-originated interrupted disable only when the
					// generation-bound broker-group disable intent confirms Vault started it.
					do {
						if markerProtectedState == "removing", let currentMarker = sharedMarker {
							let inventory = try projectNamesUnlocked(vaultId)
							let (_, resumePlan) = try ProtectionMarkerPlanner.planDisable(
								vaultId: vaultId,
								currentMarker: currentMarker,
								inventory: inventory
							)
							try executeCompanionPlanUnlocked(resumePlan, vaultId: vaultId)
						}
						_ = try brokerStore.deleteProtection(vaultId: vaultId)
						_ = try brokerStore.backend.delete(account: disableIntentAccount)
					} catch {
						continue
					}
					continue
				}
				// Clear any stale or mismatched disable-intent record.
				if brokerListing[disableIntentAccount] != nil {
					_ = try? brokerStore.backend.delete(account: disableIntentAccount)
				}

				let sharedProtection = try? readSharedProtectionUnlocked(vaultId: vaultId)
				let markerMissingProtected = Self.markerFeatureState(sharedMarker, named: ProtectionMarkerPlanner.featureName) != "active"
				let recordMissingOrWeaker: Bool = {
					guard let sharedProtection else { return true }
					return authoritative.isStricterOrNewer(than: sharedProtection)
				}()
				if markerMissingProtected || recordMissingOrWeaker {
					do {
						if markerMissingProtected {
							let desiredMarker = try brokeredCall {
								try ProtectionMarkerPlanner.markerBytes(vaultId: vaultId, existingMarker: sharedMarker, protectedState: "active")
							}
							let markerAccount = try markerAccountName(vaultId)
							try applyVaultTransaction([.write(account: markerAccount, data: desiredMarker)], history: nil)
						}
						let protectionAccount = try engine {
							try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.protectionKind, vaultId: vaultId)
						}
						let encoded = try brokeredCall { try authoritative.encoded() }
						try applyVaultTransaction([.write(account: protectionAccount, data: encoded)], history: nil)
						restoredProjects.append(vaultId)
					} catch {
						// One project's unreadable/newer marker must not abort maintenance for other projects.
						continue
					}
				}

			case .bindings, .sessionLog:
				continue
			}
		}

		return (accessFixes, restoredProjects.sorted())
	}

	/// Deletes orphaned broker-group project records whose values item is gone.
	@discardableResult
	func collectBrokerOrphansUnlocked(
		limit: Int = 256,
		brokerListing providedBrokerListing: [String: Result<VaultCliAccess, KeychainStoreError>]? = nil
	) throws -> Int {
		guard let brokerStore, limit > 0 else { return 0 }
		let brokerListing = try providedBrokerListing ?? brokerStore.listing()
		guard !brokerListing.isEmpty else { return 0 }
		let sharedListing = try listingUnlocked()
		let sortedKeys = Array(brokerListing.keys).sorted()
		let parsed = try brokeredCall { try BrokeredEngine.accounts(parse: sortedKeys).parsed }
		var deleted = 0
		for (account, entry) in zip(sortedKeys, parsed) where deleted < limit {
			if let entry, let vaultId = entry.vaultId {
				guard sharedListing[vaultId] == nil else { continue }
				if try brokerStore.backend.delete(account: account) {
					deleted += 1
				}
			} else if let vaultId = Self.vaultIdFromInternalBrokerAccount(account) {
				guard sharedListing[vaultId] == nil else { continue }
				if try brokerStore.backend.delete(account: account) {
					deleted += 1
				}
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
		var data = Data(random)
		defer { data.resetBytes(in: 0..<data.count) }
		try writeVerifiedUnlocked(account: VaultConstants.cacheHmacKeychainAccount, data: data, access: .automatic)
	}

	/// Writes a bounded (<= 10 minute) browser pairing allowance
	/// (`__lpm_pairing_allowance__`) in the shared group after Touch ID,
	/// enforcing the exact Rust `PairingAllowance::validate_for_write` contract.
	func writePairingAllowance(code: String, principal: String, origin: String, expiresAt: UInt64) throws {
		let codeBytes = Array(code.utf8)
		guard (Self.minPairingCodeLength...Self.maxPairingCodeLength).contains(codeBytes.count),
			codeBytes.allSatisfy({ ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) })
		else {
			throw KeychainStoreError.status(operation: "validate pairing allowance code", code: errSecParam)
		}
		guard !principal.isEmpty,
			principal.utf8.count <= Self.maxPairingPrincipalBytes,
			principal.trimmingCharacters(in: .whitespacesAndNewlines) == principal,
			principal.unicodeScalars.allSatisfy({ !Self.isDisallowedMetadataScalar($0) })
		else {
			throw KeychainStoreError.status(operation: "validate pairing allowance principal", code: errSecParam)
		}
		guard let canonicalOrigin = Self.canonicalPairingOrigin(origin),
			canonicalOrigin == origin,
			canonicalOrigin.utf8.count <= Self.maxPairingOriginBytes
		else {
			throw KeychainStoreError.status(operation: "validate pairing allowance origin", code: errSecParam)
		}
		let now = UInt64(max(0, Date().timeIntervalSince1970))
		guard expiresAt > now, expiresAt - now <= Self.maxPairingAllowanceSeconds else {
			throw KeychainStoreError.status(operation: "validate pairing allowance expiry", code: errSecParam)
		}
		struct Allowance: Encodable {
			let code: String
			let principal: String
			let origin: String
			let expiresAt: UInt64
		}
		var data = try JSONEncoder().encode(Allowance(code: code, principal: principal, origin: canonicalOrigin, expiresAt: expiresAt))
		defer { data.resetBytes(in: 0..<data.count) }
		guard data.count <= Self.maxPairingAllowanceBytes else {
			throw KeychainStoreError.status(operation: "validate pairing allowance size", code: errSecParam)
		}
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			try writeVerifiedUnlocked(account: VaultConstants.pairingAllowanceKeychainAccount, data: data, access: .automatic)
		}
	}

	// MARK: - Private helpers

	static func pendingConversionAccount(vaultId: String) -> String {
		pendingConversionAccountPrefix + base64URL(vaultId)
	}

	static func pendingDisableProtectionAccount(vaultId: String) -> String {
		pendingDisableProtectionAccountPrefix + base64URL(vaultId)
	}

	private static func base64URL(_ value: String) -> String {
		Data(value.utf8).base64EncodedString()
			.replacingOccurrences(of: "+", with: "-")
			.replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: "=", with: "")
	}

	private static func vaultIdFromInternalBrokerAccount(_ account: String) -> String? {
		let encoded: Substring
		if account.hasPrefix(pendingConversionAccountPrefix) {
			encoded = account.dropFirst(pendingConversionAccountPrefix.count)
		} else if account.hasPrefix(pendingDisableProtectionAccountPrefix) {
			encoded = account.dropFirst(pendingDisableProtectionAccountPrefix.count)
		} else {
			return nil
		}
		var base64 = String(encoded)
			.replacingOccurrences(of: "-", with: "+")
			.replacingOccurrences(of: "_", with: "/")
		let rem = base64.count % 4
		if rem != 0 { base64.append(String(repeating: "=", count: 4 - rem)) }
		guard let data = Data(base64Encoded: base64),
			let decoded = String(data: data, encoding: .utf8),
			EnvValidation.isSafeVaultId(decoded)
		else { return nil }
		return decoded
	}

	private static func sha256Hex(_ data: Data) -> String {
		SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
	}

	private static func isIndeterminateTransaction(_ error: KeychainStoreError) -> Bool {
		if case .transactionOutcomeIndeterminate = error { return true }
		return false
	}

	private static func encodeDisableIntent(vaultId: String, generation: UInt64) -> Data {
		Data("\(vaultId):\(generation)".utf8)
	}

	private static func decodeDisableIntent(_ data: Data) -> (vaultId: String, generation: UInt64)? {
		guard let text = String(data: data, encoding: .utf8),
			let sep = text.lastIndex(of: ":"),
			let gen = UInt64(text[text.index(after: sep)...])
		else { return nil }
		let id = String(text[..<sep])
		guard EnvValidation.isSafeVaultId(id) else { return nil }
		return (vaultId: id, generation: gen)
	}

	private static func isDisallowedMetadataScalar(_ scalar: UnicodeScalar) -> Bool {
		let v = scalar.value
		if v < 0x20 || (v >= 0x7F && v <= 0x9F) { return true }
		if scalar != " " && CharacterSet.whitespacesAndNewlines.contains(scalar) { return true }
		switch v {
		case 0x00AD, 0x034F, 0x0600...0x0605, 0x061C, 0x06DD, 0x070F, 0x0890...0x0891,
			0x08E2, 0x115F...0x1160, 0x17B4...0x17B5, 0x180B...0x180F,
			0x200B...0x200F, 0x2028...0x202E, 0x2060...0x206F, 0x2800, 0x3164,
			0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFFB,
			0x110BD, 0x110CD, 0x13430...0x1343F, 0x1BCA0...0x1BCA3,
			0x1D173...0x1D17A, 0xE0000...0xE0FFF:
			return true
		default:
			return false
		}
	}

	private static func canonicalPairingOrigin(_ raw: String) -> String? {
		guard !raw.isEmpty,
			let components = URLComponents(string: raw),
			let scheme = components.scheme?.lowercased(),
			scheme == "http" || scheme == "https",
			let host = components.host?.lowercased(),
			!host.isEmpty,
			components.user == nil,
			components.password == nil,
			components.query == nil,
			components.fragment == nil,
			components.path.isEmpty
		else { return nil }
		let defaultPort = (scheme == "https") ? 443 : 80
		let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
		if let port = components.port, port != defaultPort {
			return "\(scheme)://\(formattedHost):\(port)"
		}
		return "\(scheme)://\(formattedHost)"
	}

	private static func markerContainsFeature(_ marker: Data?, named name: String) -> Bool {
		markerFeatureState(marker, named: name) != nil
	}

	private static func markerFeatureState(_ marker: Data?, named name: String) -> String? {
		guard let marker,
			let parsed = try? LPMConfigJSON(parsing: marker, rejectDuplicateKeys: true),
			case .object(let features)? = parsed["features"],
			let entry = features.first(where: { $0.key == name })?.value,
			case .string(let state)? = entry["state"]
		else { return nil }
		return state
	}

	private static func mergeStricterProtection(
		local: ProtectionRecord,
		incoming: ProtectionRecord,
		generation: UInt64
	) -> ProtectionRecord {
		var mergedPublic: [String: [String]] = [:]
		for (env, localKeys) in local.public {
			guard let incomingKeys = incoming.public[env] else { continue }
			let shared = Set(localKeys).intersection(incomingKeys).sorted()
			if !shared.isEmpty { mergedPublic[env] = shared }
		}
		let incomingDests = Set(incoming.destinations)
		let mergedDests = local.destinations.filter { incomingDests.contains($0) }
		return ProtectionRecord(
			vaultId: local.vaultId,
			generation: generation,
			public: mergedPublic,
			destinations: mergedDests
		)
	}

	private func commitBrokerEnableAndCleanupUnlocked(
		vaultId: String,
		brokerTxns: [BrokeredEngine.PlannedTransaction],
		updatedValuesData: Data?,
		overrideMutations: [VaultKeychainMutation]
	) throws {
		// Combine all broker enable writes (marker + mirror), updated values,
		// and override purge mutations into ONE atomic shared-group transaction
		// so a failure cannot leave an orphaned `brokered` marker feature.
		var combined: [VaultKeychainMutation] = []
		for tx in brokerTxns {
			for write in tx.writes {
				combined.removeAll { $0.account == write.account }
				combined.append(.write(account: write.account, data: write.bytes))
			}
			for del in tx.deletes {
				combined.removeAll { $0.account == del }
				combined.append(.delete(account: del))
			}
		}
		if let updatedValuesData {
			combined.removeAll { $0.account == vaultId }
			combined.append(.write(account: vaultId, data: updatedValuesData))
		}
		for mutation in overrideMutations {
			combined.removeAll { $0.account == mutation.account }
			combined.append(mutation)
		}
		guard !combined.isEmpty else { return }
		try applyVaultTransaction(combined, history: nil, allowOmittedHistoryForBrokerPurge: true)
	}

	@discardableResult
	private func rollbackBrokerStageUnlocked(
		brokerStore: BrokerKeychainStore,
		vaultId: String,
		priorBindingsRaw: Data?,
		priorCredentials: SecretBytes?,
		priorCredentialsAccess: VaultCliAccess,
		pendingAccount: String
	) -> Bool {
		var restored = true
		do {
			if let priorBindingsRaw {
				try brokerStore.writeValidatedBindings(raw: priorBindingsRaw, vaultId: vaultId)
			} else {
				_ = try brokerStore.deleteBindings(vaultId: vaultId)
			}
		} catch {
			restored = false
		}
		do {
			if let priorCredentials {
				try brokerStore.writeCredentials(vaultId: vaultId, record: priorCredentials, access: priorCredentialsAccess)
			} else {
				_ = try brokerStore.deleteCredentials(vaultId: vaultId)
			}
		} catch {
			restored = false
		}
		if restored {
			_ = try? brokerStore.backend.delete(account: pendingAccount)
		}
		return restored
	}

	@discardableResult
	private func resumeAllPendingConversionsBestEffortUnlocked(
		brokerListing: [String: Result<VaultCliAccess, KeychainStoreError>]
	) -> Bool {
		guard let brokerStore else { return false }
		let accounts = brokerListing.keys.filter { $0.hasPrefix(Self.pendingConversionAccountPrefix) }.sorted()
		guard !accounts.isEmpty else { return false }
		var resumedAny = false
		for account in accounts {
			do {
				try resumePendingConversionAccountUnlocked(account: account, brokerStore: brokerStore)
				resumedAny = true
			} catch {
				// Isolate per-project resume errors so one stuck project never blocks
				// protection reconciliation or credential ACL fixes for other projects.
				continue
			}
		}
		return resumedAny
	}

	private func resumePendingConversionIfNeededUnlocked(vaultId: String) throws {
		guard let brokerStore else { return }
		let account = Self.pendingConversionAccount(vaultId: vaultId)
		guard let secret = try brokerStore.backend.readSecret(account: account) else { return }
		try resumePendingConversionDataUnlocked(secret: secret, account: account, brokerStore: brokerStore)
	}

	private func resumePendingConversionAccountUnlocked(
		account: String,
		brokerStore: BrokerKeychainStore
	) throws {
		guard let secret = try brokerStore.backend.readSecret(account: account) else { return }
		try resumePendingConversionDataUnlocked(secret: secret, account: account, brokerStore: brokerStore)
	}

	private func resumePendingConversionDataUnlocked(
		secret: SecretBytes,
		account: String,
		brokerStore: BrokerKeychainStore
	) throws {
		let decodedJournal: PendingConversionJournal? = secret.withUnsafeBytes { raw in
			guard let base = raw.baseAddress else { return nil }
			let view = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: raw.count, deallocator: .none)
			return try? JSONDecoder().decode(PendingConversionJournal.self, from: view)
		}
		guard let journal = decodedJournal else {
			throw KeychainStoreError.brokered(
				code: "brokered.journal_corrupted",
				message: "A pending credential conversion record is damaged and could not be resumed."
			)
		}
		let vaultId = journal.vaultId
		let keysToRemoveByEnv = journal.keysToRemoveByEnv.mapValues { Set($0) }
		let secretKeysByEnv = (journal.secretKeysToRemoveByEnv ?? journal.keysToRemoveByEnv).mapValues { Set($0) }
		let purgeValues: [SecretBytes] = journal.purgeValuesBase64.compactMap { b64 in
			guard var raw = Data(base64Encoded: b64) else { return nil }
			defer { raw.resetBytes(in: 0..<raw.count) }
			return raw.withUnsafeBytes { SecretBytes(copying: $0) }
		}
		let purgeTokens: [SecretBytes] = journal.purgeTokensBase64.compactMap { b64 in
			guard var raw = Data(base64Encoded: b64) else { return nil }
			defer { raw.resetBytes(in: 0..<raw.count) }
			return raw.withUnsafeBytes { SecretBytes(copying: $0) }
		}

		// Determine deterministically whether Step 3 committed by checking the
		// expected mirror digest (when present) and that converted raw keys were removed.
		// Propagate transient values read/decode failures instead of rolling back committed credentials.
		let sharedMirrorRaw = try readSharedBrokeredMirrorUnlocked(vaultId: vaultId)
		let mirrorMatches: Bool = {
			guard let sharedMirrorRaw else { return false }
			if let expected = journal.expectedMirrorSha256Hex {
				return Self.sha256Hex(sharedMirrorRaw) == expected
			}
			return true
		}()
		let rawValuesData = try readUnlocked(account: vaultId)
		guard let rawValuesData else {
			throw KeychainStoreError.integrityValidationFailed
		}
		let decodedRaw = try decodeRawEnvironments(rawValuesData)
		let rawKeysRemoved: Bool = {
			for (env, keys) in keysToRemoveByEnv {
				if let envMap = decodedRaw[env], keys.contains(where: { envMap[$0] != nil }) {
					return false
				}
			}
			return true
		}()

		if mirrorMatches && rawKeysRemoved, let activeData = Data(base64Encoded: journal.activeBindingsBase64) {
			try brokerStore.writeValidatedBindings(raw: activeData, vaultId: vaultId)
			let valuesSecret = rawValuesData.withUnsafeBytes { SecretBytes(copying: $0) }
			let historyOutcome = try purgeConvertedValuesFromHistoryUnlocked(
				vaultId: vaultId,
				convertedKeysByEnv: keysToRemoveByEnv,
				secretKeysByEnv: secretKeysByEnv,
				purgeValues: purgeValues,
				purgeTokens: purgeTokens,
				valuesSecret: valuesSecret
			)
			let home = LPMHome.at(URL(fileURLWithPath: journal.homePath, isDirectory: true), userHome: FileManager.default.homeDirectoryForCurrentUser) ?? .current
			try Self.removeLegacyVaultFileStrict(vaultId: vaultId, home: home)
			try rotateCacheHmacUnlocked()
			try verifyConversionPostConditionsUnlocked(
				vaultId: vaultId,
				brokerStore: brokerStore,
				convertedKeysByEnv: keysToRemoveByEnv,
				secretKeysByEnv: secretKeysByEnv,
				purgeValues: purgeValues,
				purgeTokens: purgeTokens,
				home: home,
				skipHistoryRescan: !historyOutcome.hadInitialMatches
			)
			_ = try brokerStore.backend.delete(account: account)
		} else {
			let priorBindings = journal.priorBindingsBase64.flatMap { Data(base64Encoded: $0) }
			let priorCreds: SecretBytes? = journal.priorCredentialsBase64.flatMap { b64 in
				guard var raw = Data(base64Encoded: b64) else { return nil }
				defer { raw.resetBytes(in: 0..<raw.count) }
				return raw.withUnsafeBytes { SecretBytes(copying: $0) }
			}
			let rolledBack = rollbackBrokerStageUnlocked(
				brokerStore: brokerStore,
				vaultId: vaultId,
				priorBindingsRaw: priorBindings,
				priorCredentials: priorCreds,
				priorCredentialsAccess: journal.priorCredentialsRequireApproval ? .requireApproval : .automatic,
				pendingAccount: account
			)
			if !rolledBack {
				throw KeychainStoreError.status(operation: "roll back interrupted conversion", code: errSecIO)
			}
		}
	}

	private func verifyConversionPostConditionsUnlocked(
		vaultId: String,
		brokerStore: BrokerKeychainStore,
		convertedKeysByEnv: [String: Set<String>],
		secretKeysByEnv: [String: Set<String>],
		purgeValues: [SecretBytes],
		purgeTokens: [SecretBytes],
		home: LPMHome,
		skipHistoryRescan: Bool
	) throws {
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
		// Verify no converted secret value or token remains in ANY environment of raw values.
		try Self.verifyNoSecretMatchesInEnvironments(
			verifiedRaw,
			purgeValues: purgeValues,
			purgeTokens: purgeTokens
		)
		let verifiedRawKeys = verifiedRaw.compactMapValues { map in map.isEmpty ? nil : map.keys.sorted() }
		let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }
		let verifiedOverrides = try readUnlocked(account: overridesAccount)
		let verifiedMarker = try markerUnlocked(vaultId)
		let verifiedOverrideKeys = try currentOverrideKeysUnlocked(
			vaultId: vaultId,
			marker: verifiedMarker,
			record: verifiedOverrides
		)
		// Verify no converted secret value or token remains in any personal override.
		try verifyNoSecretMatchesInOverridesUnlocked(
			vaultId: vaultId,
			marker: verifiedMarker,
			record: verifiedOverrides,
			purgeValues: purgeValues,
			purgeTokens: purgeTokens
		)

		let verifiedMirror = try readSharedBrokeredMirrorUnlocked(vaultId: vaultId)
		guard let freshProtection = try effectiveProtectionUnlocked(vaultId: vaultId) else {
			throw KeychainStoreError.integrityValidationFailed
		}
		let freshProtectionData = try brokeredCall { try freshProtection.encoded() }
		_ = try brokeredCall {
			try BrokeredEngine.validateBindings(
				vaultId: vaultId,
				bindings: verifiedBindings.raw,
				existingMirror: verifiedMirror,
				invariants: .init(
					valuesItemExists: true,
					rawKeys: verifiedRawKeys,
					overrideKeys: verifiedOverrideKeys,
					protection: freshProtectionData,
					hasCloudSync: false
				)
			)
		}
		if !skipHistoryRescan {
			let verifiedValuesSecret = verifiedRawData.withUnsafeBytes { SecretBytes(copying: $0) }
			try verifyNoConvertedSecretsInHistoryUnlocked(
				vaultId: vaultId,
				convertedKeysByEnv: convertedKeysByEnv,
				secretKeysByEnv: secretKeysByEnv,
				purgeValues: purgeValues,
				purgeTokens: purgeTokens,
				valuesSecret: verifiedValuesSecret
			)
		}
		guard !Self.legacyVaultFileExists(vaultId: vaultId, home: home) else {
			throw KeychainStoreError.integrityValidationFailed
		}
	}

	private func planOverridesPurgeUnlocked(
		vaultId: String,
		marker: Data?,
		record: Data?,
		keysByEnvironment: [String: Set<String>],
		values: [SecretBytes],
		tokens: [SecretBytes]
	) throws -> OverridesEngine.PlanResult {
		guard record != nil else { return .unchanged }
		var edits: [OverridesEngine.Edit] = []
		for env in keysByEnvironment.keys.sorted() {
			let keys = (keysByEnvironment[env] ?? []).sorted()
			if !keys.isEmpty {
				edits.append(.purge(environments: [env], keys: keys, values: [], tokens: []))
			}
		}
		if !values.isEmpty || !tokens.isEmpty {
			// Empty environments means project-wide across every environment.
			edits.append(.purge(environments: [], keys: [], values: values, tokens: tokens))
		}
		guard !edits.isEmpty else { return .unchanged }
		do {
			let first = try OverridesEngine.plan(
				vaultId: vaultId, marker: marker, record: record, hasValues: true, names: nil, edits: edits
			)
			if case .needsNames = first {
				let names = Array(try listingUnlocked().keys).sorted()
				return try OverridesEngine.plan(
					vaultId: vaultId, marker: marker, record: record, hasValues: true, names: names, edits: edits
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

	func personalOverridePresenceUnlocked(
		vaultId: String
	) throws -> [String: PersonalOverrideKeyPresence] {
		_ = try gateUnlocked(vaultId)
		let overridesAccount = try engine { try CompanionEngine.recordAccount(kind: "overrides", vaultId: vaultId) }
		let marker = try markerUnlocked(vaultId)
		var record = try readUnlocked(account: overridesAccount)
		defer {
			if record != nil, !record!.isEmpty {
				record!.resetBytes(in: 0..<record!.count)
			}
		}
		// Pass `record: nil` with `marker` so OverridesEngine detects a missing
		// override record when the marker still declares overrides.
		let read = try OverridesEngine.read(
			vaultId: vaultId,
			marker: marker,
			record: record,
			hasValues: true,
			includeValues: false
		)
		var result: [String: PersonalOverrideKeyPresence] = [:]
		for env in read.environments {
			result[env.environment] = PersonalOverrideKeyPresence(
				setKeys: Set(env.set.map(\.key)),
				unsetKeys: Set(env.unset.map(\.key))
			)
		}
		return result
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

	private struct HistoryPurgeCandidate: Hashable {
		let entryId: String
		let environment: String
		let key: String
		let side: String
		let isCompanionOnly: Bool
	}

	private func loadHistoryStoredForPurgeUnlocked(vaultId: String) throws -> HistoryEngine.Stored? {
		do {
			return try HistoryOperations.stored(self, vaultId: vaultId)
		} catch let failure as HistoryEngine.Failure
			where failure.code == "history.unavailable" || failure.code == "history.off"
		{
			// History is off or has never been recorded.
			return nil
		} catch let failure as HistoryEngine.Failure {
			throw KeychainStoreError.brokered(code: failure.code, message: failure.message)
		}
	}

	private func verifyHistoryTimelineReadableUnlocked(
		stored: HistoryEngine.Stored,
		valuesSecret: SecretBytes?
	) throws {
		let timeline: HistoryEngine.Timeline
		do {
			timeline = try HistoryEngine.timeline(stored, values: valuesSecret, filter: nil)
		} catch where error.code == "history.off" || error.code == "history.unavailable" {
			return
		} catch {
			throw KeychainStoreError.brokered(code: error.code, message: error.message)
		}
		for row in timeline.rows {
			if case .unreadable = row {
				throw KeychainStoreError.brokered(
					code: "brokered.history_unreadable",
					message: "Local history contains unreadable parts and could not be verified clean."
				)
			}
		}
	}

	private func findHistoryMatchesUnlocked(
		stored: HistoryEngine.Stored,
		vaultId: String,
		convertedKeysByEnv: [String: Set<String>],
		secretKeysByEnv: [String: Set<String>],
		purgeValues: [SecretBytes],
		purgeTokens: [SecretBytes],
		valuesSecret: SecretBytes?
	) throws -> [(candidate: HistoryPurgeCandidate, valueDigest: Data?)] {
		let timeline: HistoryEngine.Timeline
		do {
			timeline = try HistoryEngine.timeline(stored, values: valuesSecret, filter: nil)
		} catch where error.code == "history.off" || error.code == "history.unavailable" {
			return []
		} catch {
			throw KeychainStoreError.brokered(code: error.code, message: error.message)
		}

		var entryIds: [String] = []
		for row in timeline.rows {
			switch row {
			case .entry(let entry):
				entryIds.append(entry.id)
			case .unreadable:
				throw KeychainStoreError.brokered(
					code: "brokered.history_unreadable",
					message: "Local history contains unreadable parts and could not be verified clean."
				)
			}
		}
		guard !entryIds.isEmpty else { return [] }

		let revealed: HistoryEngine.Answer<[HistoryEngine.Entry]>
		do {
			revealed = try HistoryEngine.reveal(stored, ids: entryIds)
		} catch {
			throw KeychainStoreError.brokered(code: error.code, message: error.message)
		}

		let tokenNeedles: [SecretBytes] = Self.buildHistoryTokenNeedles(purgeTokens: purgeTokens)

		var matches: [(candidate: HistoryPurgeCandidate, valueDigest: Data?)] = []
		for entry in revealed.response {
			let valueRows = entry.values
			for (envIdx, envChange) in entry.environments.enumerated() {
				let keys = envChange.keys ?? []
				let targetKeys = convertedKeysByEnv[envChange.name] ?? []
				let secretKeys = secretKeysByEnv[envChange.name] ?? []
				let envValueRow = (valueRows != nil && envIdx < valueRows!.count) ? valueRows![envIdx] : nil
				for (keyIdx, keyChange) in keys.enumerated() {
					let entryValues = (envValueRow != nil && keyIdx < envValueRow!.count) ? envValueRow![keyIdx] : nil
					let sides: [(side: String, status: String, blobIndex: Int?)] = [
						("before", keyChange.before, entryValues?.before),
						("after", keyChange.after, entryValues?.after),
					]
					for item in sides where item.status == "kept" || item.blobIndex != nil {
						let keyMatches = targetKeys.contains(keyChange.key)
						let isSecretKey = secretKeys.contains(keyChange.key)
						var valueMatches = false
						var digest: Data?
						if let blobIdx = item.blobIndex, let blob = revealed.blobs[blobIdx] {
							blob.withUnsafeBytes { raw in
								let buf = raw.bindMemory(to: UInt8.self)
								guard !buf.isEmpty else { return }
								if keyMatches || Self.bufferMatchesSecret(buf, exact: purgeValues, tokens: tokenNeedles) {
									valueMatches = !keyMatches || isSecretKey
									// Hash matched blobs with SHA-256 so plaintext secrets
									// are never copied into unwiped deduplication buffers.
									digest = Data(SHA256.hash(data: raw))
								}
							}
						}
						if keyMatches || valueMatches {
							matches.append((
								candidate: HistoryPurgeCandidate(
									entryId: entry.id,
									environment: envChange.name,
									key: keyChange.key,
									side: item.side,
									isCompanionOnly: keyMatches && !isSecretKey && !valueMatches
								),
								valueDigest: digest
							))
						}
					}
				}
			}
		}
		return matches
	}

	private func verifyNoSecretMatchesInOverridesUnlocked(
		vaultId: String,
		marker: Data?,
		record: Data?,
		purgeValues: [SecretBytes],
		purgeTokens: [SecretBytes]
	) throws {
		guard let record else { return }
		let overrideRead = try brokeredCall {
			try OverridesEngine.read(
				vaultId: vaultId,
				marker: marker,
				record: record,
				hasValues: true,
				includeValues: true
			)
		}
		let tokenNeedles = Self.buildHistoryTokenNeedles(purgeTokens: purgeTokens)
		for env in overrideRead.environments {
			for entry in env.set {
				guard let blobIdx = entry.value, let value = overrideRead.blobs[blobIdx] else { continue }
				let matched = value.withUnsafeBytes { raw -> Bool in
					let buf = raw.bindMemory(to: UInt8.self)
					guard !buf.isEmpty else { return false }
					return Self.bufferMatchesSecret(buf, exact: purgeValues, tokens: tokenNeedles)
				}
				if matched {
					throw KeychainStoreError.brokered(
						code: "brokered.secret_still_in_overrides",
						message: "Converted secret is still present in personal override \(env.environment).\(entry.key)."
					)
				}
			}
		}
	}

	private func purgeConvertedValuesFromHistoryUnlocked(
		vaultId: String,
		convertedKeysByEnv: [String: Set<String>],
		secretKeysByEnv: [String: Set<String>],
		purgeValues: [SecretBytes],
		purgeTokens: [SecretBytes],
		valuesSecret providedValuesSecret: SecretBytes? = nil
	) throws -> (purgedCount: Int, hadInitialMatches: Bool) {
		guard var stored = try loadHistoryStoredForPurgeUnlocked(vaultId: vaultId) else { return (0, false) }
		let valuesSecret: SecretBytes?
		if let providedValuesSecret {
			valuesSecret = providedValuesSecret
		} else {
			valuesSecret = (try readUnlocked(account: vaultId)).map { d in d.withUnsafeBytes { SecretBytes(copying: $0) } }
		}
		let initialMatches = try findHistoryMatchesUnlocked(
			stored: stored,
			vaultId: vaultId,
			convertedKeysByEnv: convertedKeysByEnv,
			secretKeysByEnv: secretKeysByEnv,
			purgeValues: purgeValues,
			purgeTokens: purgeTokens,
			valuesSecret: valuesSecret
		)
		guard !initialMatches.isEmpty else { return (0, false) }

		// Deduplicate secret-value matches by SHA-256 digest so each distinct secret
		// runs one reviewRemoval + history key rotation instead of O(occurrences).
		var representativeCandidates: [HistoryPurgeCandidate] = []
		var seenSecretDigests = Set<Data>()
		var seenCompanionKeys = Set<String>()
		for match in initialMatches {
			if match.candidate.isCompanionOnly {
				let keyId = "\(match.candidate.environment)\0\(match.candidate.key)\0\(match.valueDigest?.base64EncodedString() ?? "")"
				if seenCompanionKeys.insert(keyId).inserted {
					representativeCandidates.append(match.candidate)
				}
			} else if let digest = match.valueDigest {
				if seenSecretDigests.insert(digest).inserted {
					representativeCandidates.append(match.candidate)
				}
			} else {
				representativeCandidates.append(match.candidate)
			}
		}

		guard let valuesSecret else {
			throw KeychainStoreError.integrityValidationFailed
		}
		var purgedCount = 0
		var needsReload = false

		for candidate in representativeCandidates {
			if needsReload {
				guard let reloaded = try loadHistoryStoredForPurgeUnlocked(vaultId: vaultId) else { break }
				stored = reloaded
				needsReload = false
			}
			let review: HistoryEngine.Review
			do {
				review = try HistoryEngine.reviewRemoval(
					stored,
					values: valuesSecret,
					entry: candidate.entryId,
					environment: candidate.environment,
					key: candidate.key,
					side: candidate.side
				)
			} catch where error.code == "history.already_removed" {
				continue
			} catch {
				throw KeychainStoreError.brokered(code: error.code, message: error.message)
			}

			let selectable: [Int]
			if candidate.isCompanionOnly {
				// Companion keys (e.g. PGHOST=localhost) are removed only at their own
				// environment+key; never fail or scrub unrelated keys holding "localhost".
				selectable = review.places.enumerated().compactMap { idx, place in
					guard place.environment == candidate.environment, place.key == candidate.key, !place.current else {
						return nil
					}
					return idx
				}
			} else {
				if let livePlace = review.places.first(where: \.current) {
					throw KeychainStoreError.brokered(
						code: "brokered.secret_still_in_values",
						message: "Converted secret is still present in \(livePlace.environment).\(livePlace.key)."
					)
				}
				selectable = Array(review.places.indices)
			}
			guard !selectable.isEmpty else { continue }
			guard let approval = try historyApproval(vaultId: vaultId) else {
				throw KeychainStoreError.brokered(code: "history.unavailable", message: "The values’ approval couldn’t be confirmed.")
			}
			let writes: [HistoryEngine.RecordWrite]
			do {
				writes = try HistoryEngine.startRemoval(
					stored,
					values: valuesSecret,
					review: review,
					selection: selectable,
					approval: approval
				)
			} catch {
				throw KeychainStoreError.brokered(code: error.code, message: error.message)
			}
			try historyCommit(writes)
			let known = Dictionary(stored.parts.compactMap { part in part.bytes.map { (part.part, $0) } }, uniquingKeysWith: { first, _ in first })
			try HistoryRecorder.finishRunning(self, vaultId: vaultId, known: known)
			purgedCount += selectable.count
			needsReload = true
		}
		return (purgedCount, true)
	}

	private func verifyNoConvertedSecretsInHistoryUnlocked(
		vaultId: String,
		convertedKeysByEnv: [String: Set<String>],
		secretKeysByEnv: [String: Set<String>],
		purgeValues: [SecretBytes],
		purgeTokens: [SecretBytes],
		valuesSecret: SecretBytes?
	) throws {
		guard let stored = try loadHistoryStoredForPurgeUnlocked(vaultId: vaultId) else { return }
		let remaining = try findHistoryMatchesUnlocked(
			stored: stored,
			vaultId: vaultId,
			convertedKeysByEnv: convertedKeysByEnv,
			secretKeysByEnv: secretKeysByEnv,
			purgeValues: purgeValues,
			purgeTokens: purgeTokens,
			valuesSecret: valuesSecret
		)
		guard remaining.isEmpty else {
			throw KeychainStoreError.brokered(
				code: "brokered.history_purge_incomplete",
				message: "Converted secret values remain in local history after purge."
			)
		}
	}

	private static func verifyNoSecretMatchesInEnvironments(
		_ environments: [String: [String: String]],
		purgeValues: [SecretBytes],
		purgeTokens: [SecretBytes]
	) throws {
		guard !purgeValues.isEmpty || !purgeTokens.isEmpty else { return }
		let tokenNeedles = buildHistoryTokenNeedles(purgeTokens: purgeTokens)
		for env in environments.keys.sorted() {
			guard let map = environments[env] else { continue }
			for key in map.keys.sorted() {
				guard let value = map[key], !value.isEmpty else { continue }
				var matched = value.utf8.withContiguousStorageIfAvailable { buf -> Bool in
					bufferMatchesSecret(buf, exact: purgeValues, tokens: tokenNeedles)
				} ?? Array(value.utf8).withUnsafeBufferPointer { buf in
					bufferMatchesSecret(buf, exact: purgeValues, tokens: tokenNeedles)
				}
				if !matched, let decodedPw = extractURLPasswordComponent(from: value), !decodedPw.isEmpty {
					matched = decodedPw.utf8.withContiguousStorageIfAvailable { buf -> Bool in
						bufferMatchesSecret(buf, exact: purgeValues, tokens: tokenNeedles)
					} ?? Array(decodedPw.utf8).withUnsafeBufferPointer { buf in
						bufferMatchesSecret(buf, exact: purgeValues, tokens: tokenNeedles)
					}
				}
				if matched {
					throw KeychainStoreError.brokered(
						code: "brokered.secret_still_in_values",
						message: "Converted secret is still present in \(env).\(key)."
					)
				}
			}
		}
	}

	/// Detects incoming raw values during restore that carry a local active
	/// brokered credential (exact secret value or matching PostgreSQL URL
	/// login/password, including percent-encoded forms). Throws if active
	/// local credentials cannot be extracted or decoded so restore fails closed.
	private static func detectBrokeredAliasKeys(
		incomingEnvironments: [String: [String: String]],
		localBindings: ProjectBindingsRecord,
		localCredentials: SecretBytes
	) throws -> [String: Set<String>] {
		let extracted: [(bindingId: String, base64: SecretBytes)]
		do {
			extracted = try BrokeredEngine.extractBase64Credentials(from: localCredentials)
		} catch {
			throw KeychainStoreError.brokered(code: error.code, message: error.message)
		}
		let exposedById = Dictionary(
			uniqueKeysWithValues: localBindings.bindings
				.filter(\.isExposedInMirror)
				.map { ($0.id, $0) }
		)
		let extractedById = Dictionary(uniqueKeysWithValues: extracted.map { ($0.bindingId, $0.base64) })
		var exactSecrets: [SecretBytes] = []
		var pgPasswordSecrets: [SecretBytes] = []
		for (bindingId, binding) in exposedById {
			guard let b64 = extractedById[bindingId] else {
				throw KeychainStoreError.brokered(
					code: "brokered.invalid_credentials",
					message: "Active local broker credential for \(bindingId) is missing."
				)
			}
			let decoded: SecretBytes
			do {
				decoded = try BrokeredEngine.decodeBase64Secret(b64)
			} catch {
				throw KeychainStoreError.brokered(code: error.code, message: error.message)
			}
			exactSecrets.append(decoded)
			if case .postgresql = binding.spec {
				pgPasswordSecrets.append(decoded)
			}
		}
		guard !exactSecrets.isEmpty else { return [:] }
		let tokenNeedles = buildHistoryTokenNeedles(purgeTokens: pgPasswordSecrets)
		var matchedByEnv: [String: Set<String>] = [:]
		for (env, map) in incomingEnvironments {
			for (key, value) in map where !value.isEmpty {
				let exactHit = value.utf8.withContiguousStorageIfAvailable { buf -> Bool in
					bufferMatchesSecret(buf, exact: exactSecrets, tokens: [])
				} ?? Array(value.utf8).withUnsafeBufferPointer { buf in
					bufferMatchesSecret(buf, exact: exactSecrets, tokens: [])
				}
				var pgHit = false
				if !exactHit, !pgPasswordSecrets.isEmpty,
					let extractedPw = extractURLPasswordComponent(from: value),
					!extractedPw.isEmpty
				{
					pgHit = extractedPw.utf8.withContiguousStorageIfAvailable { buf -> Bool in
						bufferMatchesSecret(buf, exact: pgPasswordSecrets, tokens: tokenNeedles)
					} ?? Array(extractedPw.utf8).withUnsafeBufferPointer { buf in
						bufferMatchesSecret(buf, exact: pgPasswordSecrets, tokens: tokenNeedles)
					}
				}
				if exactHit || pgHit {
					matchedByEnv[env, default: []].insert(key)
				}
			}
		}
		return matchedByEnv
	}

	private static func extractURLPasswordComponent(from raw: String) -> String? {
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		let lower = trimmed.lowercased()
		let normalized: String
		if lower.hasPrefix("jdbc:postgresql://") || lower.hasPrefix("jdbc:postgres://") {
			normalized = String(trimmed.dropFirst(5))
		} else if lower.hasPrefix("postgres://") || lower.hasPrefix("postgresql://") {
			normalized = trimmed
		} else {
			return nil
		}
		if let components = URLComponents(string: normalized) {
			if let password = components.password, !password.isEmpty {
				return password
			}
			if let queryPw = components.queryItems?.first(where: { $0.name.lowercased() == "password" })?.value,
				!queryPw.isEmpty
			{
				return queryPw
			}
		}
		return nil
	}

	private static func buildHistoryTokenNeedles(purgeTokens: [SecretBytes]) -> [SecretBytes] {
		var result: [SecretBytes] = []
		var seenDigests = Set<Data>()
		for token in purgeTokens {
			token.withUnsafeBytes { raw in
				guard raw.count >= 4 else { return }
				let digest = Data(SHA256.hash(data: raw))
				if seenDigests.insert(digest).inserted {
					result.append(SecretBytes(copying: raw))
				}
				if let rawStr = String(bytes: raw, encoding: .utf8),
					let encoded = rawStr.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed),
					encoded != rawStr
				{
					var encBytes = Array(encoded.utf8)
					defer { _ = memset_s(&encBytes, encBytes.count, 0, encBytes.count) }
					if encBytes.count >= 4 {
						encBytes.withUnsafeBytes { encRaw in
							let encDigest = Data(SHA256.hash(data: encRaw))
							if seenDigests.insert(encDigest).inserted {
								result.append(SecretBytes(copying: encRaw))
							}
						}
					}
				}
			}
		}
		return result
	}

	private static func bufferMatchesSecret(
		_ haystack: UnsafeBufferPointer<UInt8>,
		exact: [SecretBytes],
		tokens: [SecretBytes]
	) -> Bool {
		for needle in exact {
			let equal = needle.withUnsafeBytes { raw -> Bool in
				guard raw.count > 0, raw.count == haystack.count, let base = raw.baseAddress, let hBase = haystack.baseAddress else {
					return false
				}
				return memcmp(base, hBase, raw.count) == 0
			}
			if equal { return true }
		}
		for token in tokens {
			let found = token.withUnsafeBytes { raw -> Bool in
				let nBuf = raw.bindMemory(to: UInt8.self)
				guard nBuf.count >= 4 else { return false }
				// Match Rust `PurgeTokenMatcher`: tokens with <= 8 Unicode scalar values
				// require word boundaries; longer tokens match anywhere.
				let needsBoundary = utf8ScalarCount(nBuf) <= 8
				return containsSubsequence(nBuf, in: haystack, requireWordBoundary: needsBoundary)
			}
			if found { return true }
		}
		return false
	}

	private static func utf8ScalarCount(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
		var count = 0
		for byte in bytes where (byte & 0xC0) != 0x80 {
			count += 1
		}
		return count
	}

	/// Matches Rust `char::is_alphanumeric() || ch == '_'`: Unicode `Alphabetic`
	/// or `Numeric_Type != None` (excluding combining marks like U+0301 and
	/// Private Use Area code points while including `Other_Alphabetic` like Ⓐ).
	private static func isWordScalar(_ scalar: UnicodeScalar) -> Bool {
		let v = scalar.value
		if v < 0x80 {
			return v == 0x5F
				|| (v >= 0x30 && v <= 0x39)
				|| (v >= 0x41 && v <= 0x5A)
				|| (v >= 0x61 && v <= 0x7A)
		}
		if (v >= 0xE000 && v <= 0xF8FF) || (v >= 0xF0000 && v <= 0x10FFFF) {
			return false
		}
		return scalar.properties.isAlphabetic || scalar.properties.numericType != nil
	}

	private static func firstScalar(in bytes: UnsafeBufferPointer<UInt8>, from index: Int) -> UnicodeScalar? {
		guard index < bytes.count else { return nil }
		let len = min(4, bytes.count - index)
		var iter = bytes[index..<(index + len)].makeIterator()
		var decoder = UTF8()
		if case .scalarValue(let scalar) = decoder.decode(&iter) {
			return scalar
		}
		return nil
	}

	private static func prevScalar(in bytes: UnsafeBufferPointer<UInt8>, before index: Int) -> UnicodeScalar? {
		guard index > 0 else { return nil }
		var start = index - 1
		let floor = max(0, index - 4)
		while start > floor && (bytes[start] & 0xC0) == 0x80 {
			start -= 1
		}
		var iter = bytes[start..<index].makeIterator()
		var decoder = UTF8()
		var last: UnicodeScalar?
		while true {
			switch decoder.decode(&iter) {
			case .scalarValue(let scalar): last = scalar
			case .emptyInput, .error: return last
			}
		}
	}

	private static func containsSubsequence(
		_ needle: UnsafeBufferPointer<UInt8>,
		in haystack: UnsafeBufferPointer<UInt8>,
		requireWordBoundary: Bool
	) -> Bool {
		guard !needle.isEmpty, haystack.count >= needle.count else { return false }
		var cachedFirstWord: Bool?
		var cachedLastWord: Bool?
		let limit = haystack.count - needle.count
		let first = needle[0]
		for i in 0...limit where haystack[i] == first {
			var matched = true
			for j in 1..<needle.count where haystack[i + j] != needle[j] {
				matched = false
				break
			}
			guard matched else { continue }
			if !requireWordBoundary { return true }
			let firstWord = cachedFirstWord ?? {
				let v = firstScalar(in: needle, from: 0).map(isWordScalar) ?? true
				cachedFirstWord = v
				return v
			}()
			let lastWord = cachedLastWord ?? {
				let v = prevScalar(in: needle, before: needle.count).map(isWordScalar) ?? true
				cachedLastWord = v
				return v
			}()
			let leftOk = !firstWord || (prevScalar(in: haystack, before: i).map { !isWordScalar($0) } ?? true)
			let rightOk = !lastWord || (firstScalar(in: haystack, from: i + needle.count).map { !isWordScalar($0) } ?? true)
			if leftOk && rightOk { return true }
		}
		return false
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
	/// symlinks, ignoring `ENOENT` and throwing on any other error.
	static func removeLegacyVaultFileStrict(vaultId: String, home: LPMHome) throws {
		guard EnvValidation.isSafeVaultId(vaultId) else { return }
		let vaultsDir = home.url.appendingPathComponent("vaults", isDirectory: true)
		let dirFD = vaultsDir.withUnsafeFileSystemRepresentation { path in
			path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW) } ?? -1
		}
		if dirFD < 0 {
			if errno == ENOENT { return }
			throw KeychainStoreError.status(operation: "open legacy vaults folder", code: OSStatus(errno))
		}
		defer { _ = Darwin.close(dirFD) }
		let fileName = "\(vaultId).enc"
		let status = fileName.withCString { Darwin.unlinkat(dirFD, $0, 0) }
		if status != 0 && errno != ENOENT {
			throw KeychainStoreError.status(operation: "delete legacy vault file", code: OSStatus(errno))
		}
	}

	private static func legacyVaultFileExists(vaultId: String, home: LPMHome) -> Bool {
		guard EnvValidation.isSafeVaultId(vaultId) else { return false }
		let vaultsDir = home.url.appendingPathComponent("vaults", isDirectory: true)
		let dirFD = vaultsDir.withUnsafeFileSystemRepresentation { path in
			path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW) } ?? -1
		}
		guard dirFD >= 0 else { return false }
		defer { _ = Darwin.close(dirFD) }
		var info = stat()
		let fileName = "\(vaultId).enc"
		return fileName.withCString { Darwin.fstatat(dirFD, $0, &info, AT_SYMLINK_NOFOLLOW) } == 0
	}
}
