import Foundation
import OSLog

private let persistenceLogger = Logger(subsystem: "dev.lpm.vault", category: "Persistence")

private struct PersistedOrgKeyTrust: Codable {
	let schemaVersion: Int
	let scope: OrgTrustScope
	let trust: OrgKeyTrust
}

private struct PersistedSyncMetadataRecord: Codable {
	let schemaVersion: Int
	let vaultId: String
	let metadata: SyncMetadata
}

private struct SyncMetadataRecordSnapshot {
	let account: String
	let data: Data?
	let metadata: SyncMetadata?
}

struct VaultPersistenceSnapshot: Sendable {
	let projects: [VaultProject]
	let syncMetadata: [String: SyncMetadata]
	let orgAssociations: [String: String]
	let cliAccess: [String: VaultCliAccess]
	/// What each project with companion data allows, for display only.
	var companion: [String: CompanionEngine.Assessment] = [:]
	/// Why each project whose interrupted change couldn't be finished is
	/// still interrupted.
	var companionUnfinished: [String: String] = [:]
	/// What resumes finished or undid, by project, for the person to hear.
	var companionNotices: [String: CompanionEngine.Plan.Notice] = [:]
	/// Why the selected project's values stayed hidden, when its newer data
	/// keeps them hidden.
	var selectedProjectRefusal: CompanionRefusal?
}

/// Every vault and what syncs it, read in one transaction for a backup.
struct VaultBackupSnapshot: Sendable {
	let inventory: VaultBackupInventory
	let syncMetadata: [String: SyncMetadata]
	let orgAssociations: [String: String]
	/// Format v2 Level-3 broker credentials kept in zeroed `SecretBytes`.
	var brokerCredentials: [BackupKeys.BrokerCredential] = []
}

/// What restoring one project from a backup writes.
enum VaultRestoreAction: Sendable {
	/// A project not on this Mac, requiring approval before the CLI reads it.
	case create(VaultProject, listed: Bool)
	/// A project on this Mac, whose values become `merged` when they're still `expected`.
	case merge(vaultId: String, expected: [String: [String: String]], merged: [String: [String: String]])
}

struct ProjectCreationRecord: Sendable {
	let cliAccess: VaultCliAccess?
	let project: VaultProject?
	let orgAssociations: [String: String]
}

enum DeleteProjectPersistenceResult: Sendable {
	case success(VaultPersistenceSnapshot)
	case failure(KeychainError)
}

struct ImportPersistenceCommit: Sendable {
	let cliAccess: VaultCliAccess?
	let project: VaultProject
	let syncMetadata: SyncMetadata?
	let orgAssociations: [String: String]
	let warning: String?
}

enum ImportPersistenceResult: Sendable {
	case success(ImportPersistenceCommit)
	case duplicate
	case conflict
	case staleVersion
	case cancelled
	case failure(KeychainError)
}

/// What a project created on this Mac starts with, as Settings gives it.
struct NewProjectDefaults: Equatable, Sendable {
	var asksBeforeCLIReads = VaultSettings.standard.newProjectsAskBeforeCLIReads
	var keepsHistory = VaultSettings.standard.newProjectsKeepHistory
	var hidesSecretsFromAgents = VaultSettings.standard.newProjectsHideSecretsFromAgents
	var home: LPMHome = .current
}

struct ProjectCreationPersistenceCommit: Sendable {
	let cliAccess: VaultCliAccess?
	let orgAssociations: [String: String]
	let warning: String?
}

enum ProjectCreationPersistenceResult: Sendable {
	case success(ProjectCreationPersistenceCommit)
	case failure(KeychainError)
}

struct LocalEnvImportPersistenceCommit: Sendable {
	let project: VaultProject
	let syncMetadata: SyncMetadata?
	let warning: String?
}

enum LocalEnvImportPersistenceResult: Sendable {
	case success(LocalEnvImportPersistenceCommit)
	case targetUnavailable
	case caseInsensitiveCollision
	case reviewChanged
	case schemaChanged
	case validationFailed(String)
	/// The new environment's name was taken first.
	case environmentExists
	case cancelled
	case failure(KeychainError)
}

struct SecretPersistenceCommit: Sendable {
	let project: VaultProject
	let syncMetadata: SyncMetadata?
	let warning: String?
}

enum SecretPersistenceResult: Sendable {
	case success(SecretPersistenceCommit)
	case targetUnavailable
	case schemaChanged
	case validationFailed(String)
	case failure(KeychainError)
}

enum VaultProjectMutation: Sendable {
	case renameProject(expectedName: String, replacement: String)
	case deleteEnvironment(name: String, expectedSecrets: [String: String])
	case duplicateEnvironment(
		source: String,
		expectedSecrets: [String: String],
		destination: String
	)
	case renameEnvironment(
		source: String,
		expectedSecrets: [String: String],
		destination: String
	)
	case clearEnvironment(name: String, expectedSecrets: [String: String])
	/// Sets an environment to `restored`, as a Raw text save or an undone
	/// import does; `source` says which.
	case restoreEnvironment(name: String, expectedSecrets: [String: String], restored: [String: String], source: VaultHistorySource)
	/// Atomically restores multiple environments in one Keychain transaction
	/// (used to undo a multi-environment bulk import).
	case restoreEnvironments(
		expectedByEnvironment: [String: [String: String]],
		restoredByEnvironment: [String: [String: String]],
		source: VaultHistorySource
	)
	case deleteSecret(environment: String, key: String, expectedValue: String)
	case editKey(VaultKeyEdit)
	/// A reviewed rollback or undo, applied as the engine works it out from
	/// the values stored now: a conflict once anything the review was bound
	/// to changed. `source` is the entry it records, a rollback or an undo.
	case historyRollback(
		target: HistoryEngine.RollbackTarget,
		plan: HistoryEngine.Plan,
		skipped: [HistoryRollbackSkip],
		keepEmpty: [Int],
		source: VaultHistorySource)
}

/// A rollback row switched off: its environment and row in the plan.
struct HistoryRollbackSkip: Sendable, Equatable, Hashable {
	let environment: Int
	let row: Int
}

enum ProjectMutationPersistenceResult: Sendable {
	case success(SecretPersistenceCommit)
	case conflict(latest: VaultProject, metadata: SyncMetadata?)
	case targetUnavailable
	case schemaChanged
	case validationFailed(String)
	case failure(KeychainError)
}

enum SchemaKeyRenameResult: Sendable {
	/// The rules and lpm.json's envSchema after the edit, when lpm.json was edited.
	case success(SecretPersistenceCommit, ProjectEnvSchemaFile.Rules?, rootSchema: LPMConfigJSON? = nil)
	case failure(VaultKeyEditError)
	case indeterminate
	case conflict(latest: VaultProject, metadata: SyncMetadata?, failure: VaultKeyEditError)
	case schemaChanged

	static func keychainFailure(_ error: KeychainError) -> Self {
		if case .transactionOutcomeIndeterminate = error { return .indeterminate }
		return .failure(.persistence(error.description))
	}
}

struct SyncPersistenceSnapshot: Sendable {
	let project: VaultProject
	let metadata: SyncMetadata?
	let bindingConflict: Bool
}

struct SyncPersistenceCommit: Sendable {
	let project: VaultProject
	let syncMetadata: SyncMetadata?
	let isDirty: Bool
	let keyCount: Int
	let warning: String?
}

enum PullPersistenceResult: Sendable {
	case success(SyncPersistenceCommit)
	case conflict(latest: VaultProject, metadata: SyncMetadata?)
	case staleVersion(latest: VaultProject, metadata: SyncMetadata?)
	case targetUnavailable
	case invalidPayload(String)
	case cancelled
	case failure(KeychainError)
}

/// Serializes Keychain mutations so older snapshots cannot finish after newer ones.
actor VaultPersistenceCoordinator {
	private static let syncMetadataRecordPrefix = VaultKeychainRecordContract.syncMetadataRecordPrefix
	private static let syncMetadataSchemaVersion = VaultKeychainRecordContract.syncMetadataSchemaVersion

	private let service: KeychainServiceProtocol
	/// Transactions wait for the lock the LPM CLI shares for as long as the
	/// CLI holds it, and every Keychain call blocks until the security daemon
	/// answers, so the coordinator runs on a queue of its own rather than
	/// holding threads of the cooperative pool.
	private let queue = DispatchSerialQueue(label: "dev.lpm.vault.persistence", qos: .userInitiated)

	nonisolated var unownedExecutor: UnownedSerialExecutor {
		queue.asUnownedSerialExecutor()
	}

	init(service: KeychainServiceProtocol) {
		self.service = service
	}

	func loadSnapshot() -> Result<VaultPersistenceSnapshot, KeychainError> {
		service.withKeychainTransaction {
			loadSnapshotUnlocked(selectedProjectID: nil, strictPolicies: false)
		}.flatMap { $0 }
	}

	func refreshSnapshot(selectedProjectID: String?) -> Result<VaultPersistenceSnapshot, KeychainError> {
		service.withKeychainTransaction {
			guard !Task.isCancelled else { return .failure(.accessDenied) }
			return loadSnapshotUnlocked(selectedProjectID: selectedProjectID, strictPolicies: true)
		}.flatMap { $0 }
	}

	private func loadSnapshotUnlocked(
		selectedProjectID: String?,
		strictPolicies: Bool
	) -> Result<VaultPersistenceSnapshot, KeychainError> {
		let loadedMetadata: [VaultProjectMetadata]
		switch service.listProjectMetadataResult() {
		case .success(let metadata): loadedMetadata = metadata
		case .failure(let error): return .failure(error)
		}
		var projects = loadedMetadata.map(VaultProject.init(metadata:)).sorted {
			$0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
		}
		if strictPolicies && Task.isCancelled { return .failure(.accessDenied) }
		// Warm the service listing before per-project metadata reads so absent
		// sync-metadata and org-association items skip Keychain IPCs, while
		// deferring resume-notice consumption until the snapshot is guaranteed to publish.
		let projectIds = projects.map(\.id)
		let states: VaultProjectStates
		switch service.projectStatesResult(vaultIds: projectIds, consumeResumeNotices: false) {
		case .success(let loaded): states = loaded
		case .failure(let error) where strictPolicies: return .failure(error)
		case .failure:
			states = VaultProjectStates(
				cliAccess: (try? service.readableCliAccess(vaultIds: projectIds).get()) ?? [:],
				companion: [:])
		}
		if strictPolicies && Task.isCancelled { return .failure(.accessDenied) }
		let metadata: [String: SyncMetadata]
		switch loadSyncMetadataResult(projectIds: projectIds, useListingCache: true) {
		case .success(let value): metadata = value
		case .failure(let error): return .failure(error)
		}
		let associations: [String: String]
		switch loadOrgAssociationsResult(useListingCache: true) {
		case .success(let value): associations = value
		case .failure(let error): return .failure(error)
		}
		if strictPolicies && Task.isCancelled { return .failure(.accessDenied) }
		var selectedProjectRefusal: CompanionRefusal?
		if let selectedProjectID, let index = projects.firstIndex(where: { $0.id == selectedProjectID }) {
			switch service.getProjectResult(vaultId: selectedProjectID) {
			case .success(let project?): projects[index] = project
			case .success(nil): return .failure(.itemNotFound)
			// Newer data that keeps the project's values hidden is the project's
			// state, which the snapshot carries, not a failure to refresh.
			case .failure(.companion(let refusal)): selectedProjectRefusal = refusal
			case .failure(let error): return .failure(error)
			}
		}
		if strictPolicies && Task.isCancelled { return .failure(.accessDenied) }
		var snapshot = VaultPersistenceSnapshot(
			projects: projects,
			syncMetadata: metadata,
			orgAssociations: associations,
			cliAccess: states.cliAccess,
			companion: states.companion
		)
		snapshot.companionUnfinished = states.unfinished
		let notices = service.takeResumeNotices()
		snapshot.companionNotices = notices.isEmpty ? states.resumed : states.resumed.merging(notices) { _, fresh in fresh }
		snapshot.selectedProjectRefusal = selectedProjectRefusal
		return .success(snapshot)
	}

	/// Runs the repairs of `reviewed`, the state the person reviewed and
	/// authorized freshly, keeping the project's values, and returns what its
	/// data allows afterwards.
	func repairCompanionData(
		vaultId: String,
		reviewed: CompanionEngine.Assessment,
		authorization: CommitAuthorization
	) -> Result<CompanionRepairOutcome, KeychainError> {
		service.withKeychainTransaction {
			guard !Task.isCancelled, authorization.beginCommit() else { return .failure(.accessDenied) }
			return service.repairCompanionData(vaultId: vaultId, reviewed: reviewed)
		}.flatMap { $0 }
	}

	/// Collects companion records whose project is gone and matches each
	/// record's approval to its values item's, unless the session that asked
	/// ended first.
	func maintainCompanionStorage() -> Result<CompanionMaintenance, KeychainError> {
		guard !Task.isCancelled else { return .failure(.accessDenied) }
		return service.maintainCompanionStorage()
	}

	/// Whether `vaultId`'s values may leave the Mac now.
	func authorizeValuesLeaving(vaultId: String) -> Result<Void, KeychainError> {
		service.authorizeValuesLeaving(vaultId: vaultId)
	}

	/// What a backup would leave out, read without reading any values.
	func backupCompanionNotes() -> Result<VaultBackupCompanionNotes, KeychainError> {
		service.backupCompanionNotesResult()
	}

	/// Every vault, removed ones included, with its sync metadata and org
	/// associations, as of one moment the CLI can't change midway.
	func storedVaultIds() -> Result<Set<String>, KeychainError> {
		service.storedVaultIdsResult()
	}

	func backupSnapshot(includeBrokerCredentials: Bool = true) -> Result<VaultBackupSnapshot, KeychainError> {
		service.withKeychainTransaction {
			guard !Task.isCancelled else { return .failure(.accessDenied) }
			let inventory: VaultBackupInventory
			switch service.backupInventoryResult() {
			case .success(let value): inventory = value
			case .failure(let error): return .failure(error)
			}
			let metadata: [String: SyncMetadata]
			switch loadSyncMetadataResult(projectIds: inventory.projects.map(\.vaultId)) {
			case .success(let value): metadata = value
			case .failure(let error): return .failure(error)
			}
			let brokerCredentials: [BackupKeys.BrokerCredential]
			if includeBrokerCredentials {
				switch service.backupBrokerCredentialsResult(vaultIds: inventory.projects.map(\.vaultId)) {
				case .success(let value): brokerCredentials = value
				case .failure(let error): return .failure(error)
				}
			} else {
				brokerCredentials = []
			}
			switch loadOrgAssociationsResult() {
			case .success(let associations):
				return .success(VaultBackupSnapshot(
					inventory: inventory,
					syncMetadata: metadata,
					orgAssociations: associations,
					brokerCredentials: brokerCredentials
				))
			case .failure(let error):
				return .failure(error)
			}
		}.flatMap { $0 }
	}

	/// Restores one project from a backup, enforcing `lpm_env_backup_plan_restore`
	/// and the mandatory four-stage restore order when protection or brokered
	/// items are present (on the backup or locally).
	func restoreProject(
		_ action: VaultRestoreAction,
		protectedRestore: VaultProtectedRestorePayload? = nil
	) -> VaultRestoreWriteResult {
		switch service.withKeychainTransaction({ restoreProjectUnlocked(action, protectedRestore: protectedRestore) }) {
		case .success(let result): result
		case .failure(let error): .failure(error)
		}
	}

	private func restoreProjectUnlocked(
		_ action: VaultRestoreAction,
		protectedRestore: VaultProtectedRestorePayload?
	) -> VaultRestoreWriteResult {
		guard !Task.isCancelled else { return .failure(.accessDenied) }
		let vaultId: String
		let finalEnvironments: [String: [String: String]]
		let isNewProject: Bool
		let isListedCreate: Bool
		switch action {
		case .create(let project, let listed):
			vaultId = project.id
			finalEnvironments = project.environments
			isNewProject = true
			isListedCreate = listed
		case .merge(let id, _, let merged):
			vaultId = id
			finalEnvironments = merged
			isNewProject = false
			isListedCreate = false
		}
		let payload = protectedRestore ?? VaultProtectedRestorePayload(protection: nil, brokerBindings: nil, brokerCredentials: [])
		let backupRawEnvironments = payload.backupRawEnvironments ?? finalEnvironments
		return service.restoreProtectedProjectResult(
			vaultId: vaultId,
			backupRawEnvironments: backupRawEnvironments,
			finalRawEnvironments: finalEnvironments,
			payload: payload,
			isNewProject: isNewProject,
			isListedCreate: isListedCreate,
			preflightValues: {
				switch action {
				case .create(let project, _):
					return service.preflightCreateRestoredProjectResult(project)
				case .merge(let vaultId, let expected, let merged):
					return service.preflightMergeRestoredProjectResult(
						vaultId: vaultId,
						expected: expected,
						merged: merged
					)
				}
			}
		) {
			switch action {
			case .create(let project, let listed):
				switch service.createRestoredProjectResult(project, listed: listed, source: VaultHistorySource(.restore)) {
				case .success: return .written(warning: nil)
				case .successWithWarning(let warning): return .written(warning: warning)
				case .failure(let error): return .failure(error)
				}
			case .merge(let vaultId, let expected, let merged):
				var mutations: [VaultKeychainMutation] = []
				switch loadSyncMetadataRecordSnapshotResult(vaultId: vaultId) {
				case .success(let snapshot):
					if var metadata = snapshot.metadata {
						metadata.isDirty = true
						guard let mutation = syncMetadataMutation(metadata, vaultId: vaultId) else { return .failure(.encodingFailed) }
						mutations.append(mutation)
					}
				case .failure(let error):
					return .failure(error)
				}
				return service.mergeRestoredProjectResult(
					vaultId: vaultId, expected: expected, merged: merged, additionalMutations: mutations,
					source: VaultHistorySource(.restore))
			}
		}
	}

	func enableProtection(vaultId: String, record: ProtectionRecord, home: LPMHome = .current) -> Result<ProtectionRecord, KeychainError> {
		service.enableProtectionResult(vaultId: vaultId, record: record, home: home)
	}

	func disableProtection(vaultId: String) -> Result<Void, KeychainError> {
		service.disableProtectionResult(vaultId: vaultId)
	}

	func protectionRecord(vaultId: String) -> Result<ProtectionRecord?, KeychainError> {
		service.protectionRecordResult(vaultId: vaultId)
	}

	func brokerBindings(vaultId: String) -> Result<ProjectBindingsRecord?, KeychainError> {
		service.brokerBindingsResult(vaultId: vaultId)
	}

	func personalOverridePresence(vaultId: String) -> Result<[String: PersonalOverrideKeyPresence], KeychainError> {
		service.personalOverridePresenceResult(vaultId: vaultId)
	}

	func protectionAndBrokerState(
		vaultId: String
	) -> (protection: Result<ProtectionRecord?, KeychainError>, bindings: Result<ProjectBindingsRecord?, KeychainError>) {
		service.protectionAndBrokerStateResult(vaultId: vaultId)
	}

	func loadSelectedProjectBundle(vaultId: String) -> VaultSelectedProjectBundle {
		service.selectedProjectBundleResult(vaultId: vaultId)
	}

	func hasBrokeredBindings(vaultId: String) -> Result<Bool, KeychainError> {
		service.hasBrokeredBindingsResult(vaultId: vaultId)
	}

	func convertToBrokered(_ request: VaultBrokerConversionRequest) -> Result<VaultBrokerConversionResult, KeychainError> {
		service.convertToBrokeredResult(request)
	}

	func updateBrokeredBinding(vaultId: String, binding: ProjectBindingsRecord.BindingRecord) -> Result<ProjectBindingsRecord, KeychainError> {
		service.updateBrokeredBindingResult(vaultId: vaultId, binding: binding)
	}

	func replaceBrokeredCredential(
		vaultId: String,
		bindingId: String,
		newSecret: SecretBytes,
		updatedBinding: ProjectBindingsRecord.BindingRecord? = nil
	) -> Result<ProjectBindingsRecord, KeychainError> {
		service.replaceBrokeredCredentialResult(
			vaultId: vaultId,
			bindingId: bindingId,
			newSecret: newSecret,
			updatedBinding: updatedBinding
		)
	}

	func revealBrokeredCredential(vaultId: String, bindingId: String) -> Result<SecretBytes, KeychainError> {
		service.revealBrokeredCredentialResult(vaultId: vaultId, bindingId: bindingId)
	}

	func removeBrokeredBinding(vaultId: String, bindingId: String) -> Result<Void, KeychainError> {
		service.removeBrokeredBindingResult(vaultId: vaultId, bindingId: bindingId)
	}

	func writePairingAllowance(code: String, principal: String, origin: String, expiresAt: UInt64) -> Result<Void, KeychainError> {
		service.writePairingAllowanceResult(code: code, principal: principal, origin: origin, expiresAt: expiresAt)
	}

	func loadProject(vaultId: String) -> Result<VaultProject?, KeychainError> {
		service.getProjectResult(vaultId: vaultId)
	}

	/// Reads one project's values for a search of many, without letting
	/// macOS ask for approval, in a transaction of its own so the CLI waits
	/// for one project at most.
	func loadProjectWithoutPrompting(vaultId: String) -> Result<VaultProject?, KeychainError> {
		guard !Task.isCancelled else { return .failure(.accessDenied) }
		return service.getProjectResultWithoutPrompting(vaultId: vaultId)
	}

	/// Gives a project just created what Settings says a new one starts with,
	/// in the lock scope that created it, before the scope ends and records
	/// its history; says what couldn't be set, which the project keeps as it
	/// was created.
	private func applyNewProjectDefaults(_ defaults: NewProjectDefaults, to project: VaultProject) -> String? {
		var failed: [String] = []
		if !defaults.keepsHistory, case .failure = service.setHistoryEnabledResult(vaultId: project.id, enabled: false) {
			failed.append("keep no local history")
		}
		if defaults.asksBeforeCLIReads, case .failure = service.setCliAccess(vaultId: project.id, access: .requireApproval) {
			failed.append("ask before the LPM CLI reads its values")
		}
		if defaults.hidesSecretsFromAgents {
			let initialRecord = ProtectionRecord(vaultId: project.id, generation: 1)
			if case .failure = service.enableProtectionResult(vaultId: project.id, record: initialRecord, home: defaults.home) {
				failed.append("hide secrets from AI agents")
			}
		}
		guard !failed.isEmpty else { return nil }
		return "LPM Vault couldn’t set \(project.name.escapingDirectionControls) to \(failed.joined(separator: " or ")). You can change it in Project Settings."
	}

	func cliAccess(vaultId: String) -> Result<VaultCliAccess, KeychainError> {
		service.cliAccessResult(vaultId: vaultId)
	}

	func setCliAccess(vaultId: String, access: VaultCliAccess, authorization: CommitAuthorization) -> Result<VaultCliAccess, KeychainError> {
		service.withKeychainTransaction {
			guard !Task.isCancelled, authorization.beginCommit() else { return .failure(.accessDenied) }
			return service.setCliAccess(vaultId: vaultId, access: access)
		}.flatMap { $0 }
	}

	func loadProjectCreationRecord(
		vaultId: String
	) -> Result<ProjectCreationRecord, KeychainError> {
		service.withKeychainTransaction {
			let project: VaultProject?
			switch service.getProjectResult(vaultId: vaultId) {
			case .success(let loaded): project = loaded
			case .failure(let error): return .failure(error)
			}
			let associations: [String: String]
			switch loadOrgAssociationsResult() {
			case .success(let loaded): associations = loaded
			case .failure(let error): return .failure(error)
			}
			return .success(ProjectCreationRecord(
				cliAccess: project == nil ? nil : try? service.cliAccessResult(vaultId: vaultId).get(),
				project: project,
				orgAssociations: associations
			))
		}
		.flatMap { $0 }
	}

	func containsProject(vaultId: String) -> Result<Bool, KeychainError> {
		service.getProjectResult(vaultId: vaultId).map { $0 != nil }
	}

	/// Whether the LPM CLI lets `folder` use `vaultId`'s values on this Mac.
	/// The folder is resolved before the Keychain lock is taken.
	func isCLIFolderLinked(_ folder: String, vaultId: String) -> Result<Bool, KeychainError> {
		service.isCLIFolderLinkedResult(CLIFolderLinks.realPath(folder), vaultId: vaultId)
	}

	/// Stops the LPM CLI using `previousVaultId`'s values in `folder` on this
	/// Mac, then lets it use `vaultId`'s there.
	func linkCLIFolder(_ folder: String, vaultId: String, unlinkingFrom previousVaultId: String?) -> Result<Void, KeychainError> {
		service.linkCLIFolderResult(
			CLIFolderLinks.realPath(folder), vaultId: vaultId, unlinkingFrom: previousVaultId)
	}

	func loadOrgTrust(scope: OrgTrustScope) -> Result<OrgKeyTrust, KeychainError> {
		switch service.readDataResult(account: scope.storageAccount) {
		case .success(nil): return .success(OrgKeyTrust())
		case .success(let data?):
			guard let persisted = try? JSONDecoder().decode(PersistedOrgKeyTrust.self, from: data),
				persisted.schemaVersion == OrgTrustRecordContract.schemaVersion,
				persisted.scope == scope
			else {
				return .failure(.encodingFailed)
			}
			return .success(persisted.trust)
		case .failure(let error): return .failure(error)
		}
	}

	func saveOrgTrust(_ trust: OrgKeyTrust, scope: OrgTrustScope) -> Bool {
		let persisted = PersistedOrgKeyTrust(
			schemaVersion: OrgTrustRecordContract.schemaVersion,
			scope: scope,
			trust: trust
		)
		guard let data = try? JSONEncoder().encode(persisted) else { return false }
		return service.writeData(account: scope.storageAccount, data: data)
	}

	func createProject(
		_ project: VaultProject,
		orgSlug: String?,
		defaults: NewProjectDefaults
	) -> ProjectCreationPersistenceResult {
		switch service.withKeychainTransaction({
			createProjectUnlocked(project, orgSlug: orgSlug, defaults: defaults)
		}) {
		case .success(let result): result
		case .failure(let error): .failure(error)
		}
	}

	private func createProjectUnlocked(
		_ project: VaultProject,
		orgSlug: String?,
		defaults: NewProjectDefaults
	) -> ProjectCreationPersistenceResult {
		guard case .success(var associations) = loadOrgAssociationsResult()
		else { return .failure(.encodingFailed) }
		if let orgSlug { associations[project.id] = orgSlug }
		var mutations: [VaultKeychainMutation] = []
		if orgSlug != nil {
			guard let data = try? JSONEncoder().encode(associations) else {
				return .failure(.encodingFailed)
			}
			mutations.append(.write(account: "__org_associations__", data: data))
		}
		// A new project's environment holds no key, so this starts no history.
		let saveResult = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.createEnvironment)),
			data: mutations
		)
		var warnings: [String] = []
		switch saveResult {
		case .success: break
		case .successWithWarning(let message): warnings.append(message)
		case .failure(let error): return .failure(error)
		}
		if let message = applyNewProjectDefaults(defaults, to: project) { warnings.append(message) }
		let warning = warnings.isEmpty ? nil : warnings.joined(separator: " ")

		return .success(ProjectCreationPersistenceCommit(
			cliAccess: try? service.cliAccessResult(vaultId: project.id).get(),
			orgAssociations: associations,
			warning: warning
		))
	}

	/// Adds one secret to the latest durable snapshot. The in-memory store only
	/// publishes the returned project after both the vault and dirty metadata
	/// are durable. If metadata persistence fails, the prior vault is restored.
	/// Adds `key` with the same `value` to every environment in one transaction.
	/// Any missing environment or existing key leaves every environment unchanged.
	func addSecret(
		projectId: String,
		projectName: String,
		projectPath: String,
		schemaFolder: String? = nil,
		environments targetEnvironments: Set<String>,
		key: String,
		value: String
	) -> SecretPersistenceResult {
		switch service.withKeychainTransaction({
			addSecretUnlocked(
				projectId: projectId,
				projectName: projectName,
				projectPath: projectPath,
				schemaFolder: schemaFolder,
				environments: targetEnvironments,
				key: key,
				value: value
			)
		}) {
		case .success(let result): return result
		case .failure(let error): return .failure(error)
		}
	}

	private func validateSchemaWriteUnlocked(
		projectId: String,
		projectPath: String,
		beforeEnvironments: [String: [String: String]],
		editsByEnvironment: [String: [RustSchemaEngine.WriteEdit]],
		expectedSnapshot: VaultSchemaWriteGate.Snapshot? = nil
	) -> Result<VaultSchemaWriteGate.Verdict, KeychainError> {
		switch service.brokerBindingsResult(vaultId: projectId) {
		case .failure(let error):
			return .failure(error)
		case .success(let bindings):
			let brokeredKeys = VaultSchemaWriteGate.brokeredKeysByEnvironment(from: bindings)
			return .success(VaultSchemaWriteGate.validate(
				projectPath: projectPath,
				vaultId: projectId,
				beforeEnvironments: beforeEnvironments,
				editsByEnvironment: editsByEnvironment,
				brokeredKeys: brokeredKeys,
				expectedSnapshot: expectedSnapshot
			))
		}
	}

	private func addSecretUnlocked(
		projectId: String,
		projectName: String,
		projectPath: String,
		schemaFolder: String? = nil,
		environments targetEnvironments: Set<String>,
		key: String,
		value: String
	) -> SecretPersistenceResult {
		let storedProject: VaultProject
		switch service.getProjectResult(vaultId: projectId) {
		case .success(let project?): storedProject = project
		case .success(nil): return .targetUnavailable
		case .failure(let error): return .failure(error)
		}
		guard
			!targetEnvironments.isEmpty,
			storedProject.name == projectName,
			storedProject.path == projectPath
		else { return .targetUnavailable }
		var environments = storedProject.environments
		var editsByEnv: [String: [RustSchemaEngine.WriteEdit]] = [:]
		for environment in targetEnvironments {
			guard
				var secrets = environments[environment],
				secrets[key] == nil,
				EnvValidation.caseInsensitiveCollision(for: key, in: secrets.keys) == nil
			else { return .targetUnavailable }
			secrets[key] = value
			environments[environment] = secrets
			editsByEnv[environment] = [.set(key, value)]
		}
		switch validateSchemaWriteUnlocked(
			projectId: projectId,
			projectPath: schemaFolder ?? projectPath,
			beforeEnvironments: storedProject.environments,
			editsByEnvironment: editsByEnv
		) {
		case .failure(let error):
			return .failure(error)
		case .success(.allowed):
			break
		case .success(.schemaChanged):
			return .schemaChanged
		case .success(.invalidSchema(let reason)):
			return .validationFailed("Could not validate against lpm.json: \(reason)")
		case .success(.blocked(let problems, let shadowed)):
			return .validationFailed(VaultSchemaWriteGate.formatBlockingMessage(problems: problems, shadowedBrokered: shadowed))
		}

		let previousMetadata: SyncMetadataRecordSnapshot
		switch loadSyncMetadataRecordSnapshotResult(vaultId: projectId) {
		case .success(let snapshot):
			previousMetadata = snapshot
		case .failure(let error):
			return .failure(error)
		}
		let project = VaultProject(
			id: projectId,
			name: projectName,
			path: projectPath,
			environments: environments
		)
		var item = previousMetadata.metadata ?? SyncMetadata()
		item.isDirty = true

		guard let metadataMutation = syncMetadataMutation(item, vaultId: projectId) else {
			return .failure(.encodingFailed)
		}
		let saveResult = service.applyVaultTransaction(
			project: .update(vaultId: projectId, environments: environments, source: VaultHistorySource(.set)),
			data: [metadataMutation]
		)
		let warning: String?
		switch saveResult {
		case .success:
			warning = nil
		case .successWithWarning(let message):
			warning = message
		case .failure(let error):
			return .failure(error)
		}

		return .success(
			SecretPersistenceCommit(
				project: project,
				syncMetadata: item,
				warning: warning
			))
	}

	func renameKeyWithSchema(
		project: VaultProject, edit: VaultKeyEdit, change: ProjectEnvSchemaFile.Change, folder: String,
		folderIdentity: ProjectConfigFile.DirectoryIdentity? = nil
	) async -> SchemaKeyRenameResult {
		await withCheckedContinuation { continuation in
			ProjectConfigFile.editQueue.async {
				continuation.resume(returning: self.coordinatedKeyRename(project: project, edit: edit, change: change, folder: folder, folderIdentity: folderIdentity))
			}
		}
	}

	/// Renames a key in the Keychain and in lpm.json as one change. The
	/// Keychain decides which environments store the key, under its lock; when
	/// none do, only lpm.json changes and the project isn't written.
	nonisolated func coordinatedKeyRename(
		project expected: VaultProject, edit: VaultKeyEdit, change: ProjectEnvSchemaFile.Change, folder: String,
		folderIdentity: ProjectConfigFile.DirectoryIdentity? = nil, fileWriter: ProjectConfigFile.FileWriter = ProjectConfigFile.writeSecurely
	) -> SchemaKeyRenameResult {
		// Match the CLI's Keychain-before-config lock order; compensate before either lock is released.
		let source = edit.historySource
		let transaction = service.withKeychainTransaction { () -> SchemaKeyRenameResult in
			let previous: VaultProject
			switch service.getProjectResult(vaultId: expected.id) {
			case .success(let project?): previous = project
			case .success(nil): return .failure(.targetUnavailable)
			case .failure(let error): return .keychainFailure(error)
			}
			let metadata: SyncMetadataRecordSnapshot
			switch loadSyncMetadataRecordSnapshotResult(vaultId: previous.id) {
			case .success(let snapshot): metadata = snapshot
			case .failure(let error): return .keychainFailure(error)
			}
			guard previous.name == expected.name, previous.path == expected.path else { return .conflict(latest: previous, metadata: metadata.metadata, failure: .changed) }
			let environments: [String: [String: String]]
			switch edit.applied(to: previous.environments) {
			case .success(let result): environments = result
			case .failure(let failure): return .conflict(latest: previous, metadata: metadata.metadata, failure: VaultKeyEditError(failure, newKey: edit.newKey))
			}
			var next = previous
			next.environments = environments
			let brokeredKeys: [String: Set<String>]
			switch service.brokerBindingsResult(vaultId: previous.id) {
			case .success(let bindings):
				brokeredKeys = VaultSchemaWriteGate.brokeredKeysByEnvironment(from: bindings)
			case .failure(let error):
				return .keychainFailure(error)
			}
			let renameEditsByEnv = VaultSchemaWriteGate.editsDiff(
				before: previous.environments,
				after: next.environments,
				environments: Array(Set(previous.environments.keys).union(next.environments.keys)).sorted()
			)
			var persisted: SecretPersistenceCommit?
			var rollbackFailed = false
			var outcomeIndeterminate = false
			var updatedRules: ProjectEnvSchemaFile.Rules?
			var initialRootSchema: LPMConfigJSON?
			var sawInitialRootSchema = false
			var rootSchema: LPMConfigJSON?
			var selectedSource = "lpm.json"
			do {
				var isDirectory: ObjCBool = false
                if !FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory) || !isDirectory.boolValue {
                    if change.description != nil { throw ProjectEnvSchemaFile.FileError.noFolder }
					let verdict = VaultSchemaWriteGate.evaluate(
						effectiveSchema: nil,
						beforeEnvironments: previous.environments,
						editsByEnvironment: renameEditsByEnv,
						brokeredKeys: brokeredKeys
					)
					if case .blocked(let problems, let shadowed) = verdict {
						throw VaultKeyEditError.refused(VaultSchemaWriteGate.formatBlockingMessage(problems: problems, shadowedBrokered: shadowed))
					}
					switch self.persistMutation(next, previousProject: previous, previousMetadata: metadata, source: source) {
					case .success(let commit): return .success(commit, nil)
					case .failure(let error): return .keychainFailure(error)
					default: return .failure(.changed)
					}
				}
				let storesValues = !next.environments.isExactly(previous.environments)
				let rules = try ProjectEnvSchemaFile.edit(change, at: URL(fileURLWithPath: folder).appendingPathComponent("lpm.json"), vaultID: previous.id, fileWriter: fileWriter, beforeWrite: {
					guard storesValues else {
						persisted = SecretPersistenceCommit(project: previous, syncMetadata: metadata.metadata, warning: nil)
						return
					}
					let brokerCheck = VaultSchemaWriteGate.evaluate(
						effectiveSchema: nil,
						beforeEnvironments: previous.environments,
						editsByEnvironment: renameEditsByEnv,
						brokeredKeys: brokeredKeys
					)
					if case .blocked(let problems, let shadowed) = brokerCheck {
						throw VaultKeyEditError.refused(VaultSchemaWriteGate.formatBlockingMessage(problems: problems, shadowedBrokered: shadowed))
					}
					if updatedRules != nil, let rootSchema {
						// Only treat the source key's rule as moved when the source rule existed
						// before, was removed, and the destination rule was newly created.
						// Description-only edits on an already-declared destination must still validate values.
						let initialVars = initialRootSchema?["vars"]
						let updatedVars = rootSchema["vars"]
						let movedOwnSchemaRule = sawInitialRootSchema
							&& edit.newKey != edit.key
							&& initialVars?[edit.key] != nil
							&& initialVars?[edit.newKey] == nil
							&& updatedVars?[edit.key] == nil
							&& updatedVars?[edit.newKey] != nil
						let schemaEditsByEnv: [String: [RustSchemaEngine.WriteEdit]] = movedOwnSchemaRule
							? renameEditsByEnv.filter { edit.values[$0.key] != nil }
							: renameEditsByEnv
						if !schemaEditsByEnv.isEmpty {
							let resolved = try RustSchemaEngine.resolve(rootSchema, inFolder: folder)
							let postRenameEffective = try resolved.effective.compactData(maximumBytes: 2 * 1024 * 1024)
							let verdict = VaultSchemaWriteGate.evaluate(
								effectiveSchema: postRenameEffective,
								beforeEnvironments: previous.environments,
								editsByEnvironment: schemaEditsByEnv,
								brokeredKeys: brokeredKeys
							)
							switch verdict {
							case .allowed:
								break
							case .schemaChanged:
								throw ProjectEnvSchemaFile.FileError.changed
							case .invalidSchema(let reason):
								throw VaultKeyEditError.refused("Could not validate against lpm.json: \(reason)")
							case .blocked(let problems, let shadowed):
								throw VaultKeyEditError.refused(VaultSchemaWriteGate.formatBlockingMessage(problems: problems, shadowedBrokered: shadowed))
							}
						}
					}
					switch self.persistMutation(next, previousProject: previous, previousMetadata: metadata, source: source) {
					case .success(let commit): persisted = commit
					case .failure(let error):
						if case .transactionOutcomeIndeterminate = error { outcomeIndeterminate = true }
						throw VaultKeyEditError.persistence(error.description)
					default: throw VaultKeyEditError.changed
					}
				}, onWriteFailure: {
					guard storesValues else { return }
					let restore: VaultKeychainMutation = metadata.data.map { .write(account: metadata.account, data: $0) } ?? .delete(account: metadata.account)
					rollbackFailed = !self.service.applyVaultTransaction(project: .upsert(previous, source: source), data: [restore]).succeeded
				}, onPrepared: { rules, source in updatedRules = rules; selectedSource = source }, strictRename: true,
				onRootSchema: { schema in
					if !sawInitialRootSchema {
						initialRootSchema = schema
						sawInitialRootSchema = true
					}
					rootSchema = schema
				}, folderIdentity: folderIdentity)

				guard let persisted else { return .indeterminate }
				return .success(persisted, rules, rootSchema: rootSchema)
			} catch {
				if rollbackFailed || outcomeIndeterminate { return .indeterminate }
				if case SecureFileWriter.WriteError.directorySyncFailed = error, let persisted, let updatedRules {
					let warning = "The rename was saved, but crash durability of \(selectedSource) is unconfirmed. " + error.localizedDescription
					return .success(SecretPersistenceCommit(project: persisted.project, syncMetadata: persisted.syncMetadata, warning: [persisted.warning, warning].compactMap { $0 }.joined(separator: " ")), updatedRules, rootSchema: rootSchema)
				}
				if let failure = error as? VaultKeyEditError { return .failure(failure) }
				let failure = (error as? ProjectEnvSchemaFile.FileError) ?? (error as? ProjectConfigFile.FileError).map(ProjectEnvSchemaFile.FileError.init) ?? .writeFailed(error.localizedDescription)
				if failure == .changed { return .schemaChanged }
				return .failure(.description(failure.localizedDescription, keySaved: false))
			}
		}
		switch transaction {
		case .success(let result): return result
		case .failure(.transactionOutcomeIndeterminate): return .indeterminate
		case .failure(let error): return .keychainFailure(error)
		}
	}

	func mutateProject(
		projectId: String,
		expectedName: String,
		expectedPath: String,
		schemaFolder: String? = nil,
		mutation: VaultProjectMutation
	) -> ProjectMutationPersistenceResult {
		switch service.withKeychainTransaction({
			mutateProjectUnlocked(
				projectId: projectId,
				expectedName: expectedName,
				expectedPath: expectedPath,
				schemaFolder: schemaFolder,
				mutation: mutation
			)
		}) {
		case .success(let result): return result
		case .failure(let error): return .failure(error)
		}
	}

	private func mutateProjectUnlocked(
		projectId: String,
		expectedName: String,
		expectedPath: String,
		schemaFolder: String? = nil,
		mutation: VaultProjectMutation
	) -> ProjectMutationPersistenceResult {
		if case .renameProject(let renamedFrom, let replacement) = mutation {
			return renameProjectUnlocked(
				projectId: projectId, expectedName: expectedName, expectedPath: expectedPath,
				renamedFrom: renamedFrom, replacement: replacement)
		}
		var project: VaultProject
		switch service.getProjectResult(vaultId: projectId) {
		case .success(let stored?): project = stored
		case .success(nil): return .targetUnavailable
		case .failure(let error): return .failure(error)
		}
		let metadata: SyncMetadataRecordSnapshot
		switch loadSyncMetadataRecordSnapshotResult(vaultId: projectId) {
		case .success(let snapshot):
			metadata = snapshot
		case .failure(let error): return .failure(error)
		}
		guard project.name == expectedName, project.path == expectedPath else {
			return .conflict(latest: project, metadata: metadata.metadata)
		}
		let previousProject = project

		let mutationApplies: Bool
		let source: VaultHistorySource
		switch mutation {
		case .renameProject:
			return .conflict(latest: project, metadata: metadata.metadata)
		case .deleteEnvironment(let name, let expectedSecrets):
			source = VaultHistorySource(.deleteEnvironment)
			mutationApplies =
				project.environments.count > 1
				&& project.environments[name]?.isExactly(expectedSecrets) == true
			if mutationApplies { project.environments.removeValue(forKey: name) }
		case .duplicateEnvironment(let original, let expectedSecrets, let destination):
			source = VaultHistorySource(.duplicateEnvironment)
			mutationApplies =
				project.environments[original]?.isExactly(expectedSecrets) == true
				&& project.environments[destination] == nil
			if mutationApplies { project.environments[destination] = expectedSecrets }
		case .renameEnvironment(let original, let expectedSecrets, let destination):
			source = VaultHistorySource(.renameEnvironment, renames: [.environment(from: original, to: destination)])
			mutationApplies =
				project.environments[original]?.isExactly(expectedSecrets) == true
				&& project.environments[destination] == nil
			if mutationApplies {
				project.environments.removeValue(forKey: original)
				project.environments[destination] = expectedSecrets
			}
		case .clearEnvironment(let name, let expectedSecrets):
			source = VaultHistorySource(.clearEnvironment)
			mutationApplies = project.environments[name]?.isExactly(expectedSecrets) == true
			if mutationApplies { project.environments[name] = [:] }
		case .restoreEnvironment(let name, let expectedSecrets, let restored, let restoreSource):
			source = restoreSource
			mutationApplies = project.environments[name]?.isExactly(expectedSecrets) == true
			if mutationApplies { project.environments[name] = restored }
		case .restoreEnvironments(let expectedByEnv, let restoredByEnv, let restoreSource):
			source = restoreSource
			var allMatch = !expectedByEnv.isEmpty
			for (env, expected) in expectedByEnv {
				if project.environments[env]?.isExactly(expected) != true {
					allMatch = false
					break
				}
			}
			mutationApplies = allMatch
			if mutationApplies {
				for (env, restored) in restoredByEnv {
					project.environments[env] = restored
				}
			}
		case .deleteSecret(let environment, let key, let expectedValue):
			source = VaultHistorySource(.delete)
			mutationApplies = project.environments[environment]?[key].map(ExactText.init) == ExactText(expectedValue)
			if mutationApplies { project.environments[environment]?.removeValue(forKey: key) }
		case .historyRollback(let target, let plan, let skipped, let keepEmpty, let rollbackSource):
			switch service.historyRolledBackEnvironmentsResult(
				vaultId: projectId, target: target, fingerprint: plan.fingerprint,
				skipped: skipped.map { ($0.environment, $0.row) }, keepEmpty: keepEmpty)
			{
			case .success(let rolledBack):
				project.environments = rolledBack.environments
				// The entry records the renames back, so an environment's
				// history stays one line.
				var recorded = rollbackSource
				recorded.renames += rolledBack.renames
				source = recorded
				mutationApplies = true
			case .failure(.history(code: "history.changed_since_review", _)):
				source = rollbackSource
				mutationApplies = false
			case .failure(let error):
				return .failure(error)
			}
		case .editKey(let edit):
			source = edit.historySource
			if case .success(let environments) = edit.applied(to: project.environments) {
				mutationApplies = true
				project.environments = environments
			} else {
				mutationApplies = false
			}
		}
		guard mutationApplies else {
			return .conflict(latest: project, metadata: metadata.metadata)
		}

		let validatedEnvironments: [String]? = switch mutation {
		case .editKey:
			Array(Set(previousProject.environments.keys).union(project.environments.keys)).sorted()
		case .restoreEnvironment(let name, _, _, let restoreSource) where restoreSource.action == .rawEdit:
			[name]
		default:
			nil
		}
		if let validatedEnvironments {
			let editsByEnv = VaultSchemaWriteGate.editsDiff(
				before: previousProject.environments,
				after: project.environments,
				environments: validatedEnvironments
			)
			if !editsByEnv.isEmpty {
				switch validateSchemaWriteUnlocked(
					projectId: projectId,
					projectPath: schemaFolder ?? project.path,
					beforeEnvironments: previousProject.environments,
					editsByEnvironment: editsByEnv
				) {
				case .failure(let error):
					return .failure(error)
				case .success(.allowed):
					break
				case .success(.schemaChanged):
					return .schemaChanged
				case .success(.invalidSchema(let reason)):
					return .validationFailed("Could not validate against lpm.json: \(reason)")
				case .success(.blocked(let problems, let shadowed)):
					return .validationFailed(VaultSchemaWriteGate.formatBlockingMessage(problems: problems, shadowedBrokered: shadowed))
				}
			}
		}

		return persistMutation(
			project,
			previousProject: previousProject,
			previousMetadata: metadata,
			source: source
		)
	}

	/// Renames a project in its metadata alone, so it never reads or writes
	/// values, which newer data may keep hidden or read-only.
	private func renameProjectUnlocked(
		projectId: String,
		expectedName: String,
		expectedPath: String,
		renamedFrom: String,
		replacement: String
	) -> ProjectMutationPersistenceResult {
		let current: VaultProjectMetadata
		switch service.projectMetadataResult(vaultId: projectId) {
		case .success(let metadata?): current = metadata
		case .success(nil): return .targetUnavailable
		case .failure(let error): return .failure(error)
		}
		let metadata: SyncMetadataRecordSnapshot
		switch loadSyncMetadataRecordSnapshotResult(vaultId: projectId) {
		case .success(let snapshot): metadata = snapshot
		case .failure(let error): return .failure(error)
		}
		guard current.name == expectedName, current.path == expectedPath, current.name == renamedFrom else {
			return .conflict(latest: VaultProject(metadata: current), metadata: metadata.metadata)
		}
		var item = metadata.metadata ?? SyncMetadata()
		item.isDirty = true
		guard let metadataMutation = syncMetadataMutation(item, vaultId: projectId) else {
			return .failure(.encodingFailed)
		}
		switch service.applyVaultTransaction(project: .rename(vaultId: projectId, name: replacement), data: [metadataMutation]) {
		case .success, .successWithWarning: break
		case .failure(let error): return .failure(error)
		}
		var renamed = VaultProject(metadata: current)
		renamed.name = replacement
		return .success(SecretPersistenceCommit(project: renamed, syncMetadata: item, warning: nil))
	}

	nonisolated private func persistMutation(
		_ project: VaultProject,
		previousProject: VaultProject,
		previousMetadata: SyncMetadataRecordSnapshot,
		source: VaultHistorySource
	) -> ProjectMutationPersistenceResult {
		var item = previousMetadata.metadata ?? SyncMetadata()
		item.isDirty = true

		guard let metadataMutation = syncMetadataMutation(item, vaultId: project.id) else {
			return .failure(.encodingFailed)
		}
		let projectMutation: VaultProjectKeychainMutation =
			project.name == previousProject.name && project.path == previousProject.path
			? .update(vaultId: project.id, environments: project.environments, source: source)
			: .upsert(project, source: source)
		let saveResult = service.applyVaultTransaction(
			project: projectMutation,
			data: [metadataMutation]
		)
		let warning: String?
		switch saveResult {
		case .success:
			warning = nil
		case .successWithWarning(let message):
			warning = message
		case .failure(let error):
			return .failure(error)
		}

		return .success(
			SecretPersistenceCommit(
				project: project,
				syncMetadata: item,
				warning: warning
			))
	}

	func syncSnapshot(
		vaultId: String,
		binding: SyncPrincipalBinding
	) -> SyncPersistenceSnapshot? {
		guard
			case .success(let snapshot) = service.withKeychainTransaction({
				() -> SyncPersistenceSnapshot? in
				guard case .success(let loadedProject) = service.getProjectResult(vaultId: vaultId),
					let project = loadedProject,
					case .success(let metadata) = loadSyncMetadataRecordSnapshotResult(
						vaultId: vaultId
					)
				else { return nil }
				let storedMetadata = metadata.metadata
				let scopedMetadata = storedMetadata?.scoped(to: binding)
				return SyncPersistenceSnapshot(
					project: project,
					metadata: scopedMetadata,
					bindingConflict: storedMetadata?.conflicts(with: binding) ?? false
				)
			})
		else { return nil }
		return snapshot
	}

	func finishPush(
		pushedProject: VaultProject,
		action: String,
		version: Int?,
		binding: SyncPrincipalBinding
	) -> SyncPersistenceCommit? {
		guard
			case .success(let result) = service.withKeychainTransaction({
				finishPushUnlocked(
					pushedProject: pushedProject,
					action: action,
					version: version,
					binding: binding
				)
			})
		else { return nil }
		return result
	}

	private func finishPushUnlocked(
		pushedProject: VaultProject,
		action: String,
		version: Int?,
		binding: SyncPrincipalBinding
	) -> SyncPersistenceCommit? {
		guard
			case .success(false) = service.hasBrokeredBindingsResult(vaultId: pushedProject.id),
			case .success(let loadedProject) = service.getProjectResult(vaultId: pushedProject.id),
			let durableProject = loadedProject,
			case .success(let metadata) = loadSyncMetadataRecordSnapshotResult(
				vaultId: pushedProject.id
			)
		else { return nil }
		let changedDuringPush = durableProject != pushedProject
		var item = metadata.metadata ?? SyncMetadata()
		guard let version else { return nil }
		do {
			try item.record(
				binding: binding,
				version: version,
				action: action,
				date: Date(),
				isDirty: changedDuringPush
			)
		} catch {
			return nil
		}
		guard writeSyncMetadata(item, vaultId: pushedProject.id) else { return nil }
		return SyncPersistenceCommit(
			project: durableProject,
			syncMetadata: item,
			isDirty: changedDuringPush,
			keyCount: durableProject.environments.values.reduce(0) { $0 + $1.count },
			warning: nil
		)
	}

	func commitPull(
		baseline: VaultProject,
		remotePayload: Data,
		action: String,
		version: Int,
		binding: SyncPrincipalBinding,
		source: VaultHistorySource
	) -> PullPersistenceResult {
		switch service.withKeychainTransaction({
			commitPullUnlocked(
				baseline: baseline,
				remotePayload: remotePayload,
				action: action,
				version: version,
				binding: binding,
				source: source
			)
		}) {
		case .success(let result): return result
		case .failure(let error): return .failure(error)
		}
	}

	private func commitPullUnlocked(
		baseline: VaultProject,
		remotePayload: Data,
		action: String,
		version: Int,
		binding: SyncPrincipalBinding,
		source: VaultHistorySource
	) -> PullPersistenceResult {
		switch service.hasBrokeredBindingsResult(vaultId: baseline.id) {
		case .success(false):
			break
		case .success(true):
			return .failure(.brokered(
				code: "brokered.cloud_sync_incompatible_with_brokered",
				message: "Cloud sync isn’t supported while this project uses brokered credentials."
			))
		case .failure(let error):
			return .failure(error)
		}
		let durableProject: VaultProject
		switch service.getProjectResult(vaultId: baseline.id) {
		case .success(let stored?): durableProject = stored
		case .success(nil): return .targetUnavailable
		case .failure(let error): return .failure(error)
		}
		let previousMetadata: SyncMetadataRecordSnapshot
		switch loadSyncMetadataRecordSnapshotResult(vaultId: baseline.id) {
		case .success(let snapshot): previousMetadata = snapshot
		case .failure(let error): return .failure(error)
		}
		if let currentVersion = previousMetadata.metadata?.version(boundTo: binding),
			version < currentVersion
		{
			return .staleVersion(latest: durableProject, metadata: previousMetadata.metadata)
		}

		let remote: EnvValidation.ValidatedRemoteEnvironments
		let merge: EnvValidation.MergeResult
		do {
			remote = try EnvValidation.decodeRemoteEnvironments(remotePayload)
			merge = try EnvValidation.mergeRemoteEnvironments(
				remote,
				into: durableProject.environments
			)
		} catch {
			return .invalidPayload(error.localizedDescription)
		}

		for (environment, remoteSecrets) in remote.environments {
			if baseline.environments[environment] != nil,
				durableProject.environments[environment] == nil
			{
				return .conflict(latest: durableProject, metadata: previousMetadata.metadata)
			}
			for (key, remoteValue) in remoteSecrets {
				let baselineValue = baseline.environments[environment]?[key]
				let durableValue = durableProject.environments[environment]?[key]
				let durable = durableValue.map(ExactText.init)
				if durable != baselineValue.map(ExactText.init), durable != ExactText(remoteValue) {
					return .conflict(latest: durableProject, metadata: previousMetadata.metadata)
				}
			}
		}

		var mergedProject = durableProject
		mergedProject.environments = merge.environments
		let isDirty = !merge.environments.isExactly(remote.environments)
		var item = previousMetadata.metadata ?? SyncMetadata()
		do {
			try item.record(
				binding: binding,
				version: version,
				action: action,
				date: Date(),
				isDirty: isDirty
			)
		} catch SyncCheckpointError.rollback {
			return .staleVersion(latest: durableProject, metadata: previousMetadata.metadata)
		} catch {
			return .failure(.syncCheckpointCapacity)
		}

		guard let metadataMutation = syncMetadataMutation(item, vaultId: baseline.id) else {
			return .failure(.encodingFailed)
		}
		let saveResult = service.applyVaultTransaction(
			project: .update(
				vaultId: mergedProject.id,
				environments: mergedProject.environments,
				source: source
			),
			data: [metadataMutation]
		)
		let warning: String?
		switch saveResult {
		case .success:
			warning = nil
		case .successWithWarning(let message):
			warning = message
		case .failure(let error):
			return .failure(error)
		}
		return .success(
			SyncPersistenceCommit(
				project: mergedProject,
				syncMetadata: item,
				isDirty: isDirty,
				keyCount: merge.keyCount,
				warning: warning
			))
	}

	func associate(vaultId: String, orgSlug: String) -> [String: String]? {
		guard
			case .success(let result) = service.withKeychainTransaction({
				associateUnlocked(vaultId: vaultId, orgSlug: orgSlug)
			})
		else { return nil }
		return result
	}

	private func associateUnlocked(vaultId: String, orgSlug: String) -> [String: String]? {
		guard case .success(var associations) = loadOrgAssociationsResult() else { return nil }
		associations[vaultId] = orgSlug
		guard let data = try? JSONEncoder().encode(associations),
			service.writeData(account: "__org_associations__", data: data)
		else { return nil }
		return associations
	}

	/// Associates each vault in `slugs` with its organization where it has
	/// none, in one write. Returns the vaults it associated, or nil when the
	/// associations couldn't be saved.
	func addOrgAssociations(_ slugs: [String: String], authorization: FileWriteAuthorization? = nil) -> Set<String>? {
		switch service.withKeychainTransaction({ () -> Set<String>? in
			guard authorization?.isValid != false else { return [] }
			guard case .success(var associations) = loadOrgAssociationsResult() else { return nil }
			let added = Set(slugs.keys.filter { associations[$0] == nil })
			guard !added.isEmpty else { return [] }
			for vaultId in added { associations[vaultId] = slugs[vaultId] }
			guard authorization?.isValid != false else { return [] }
			guard let data = try? JSONEncoder().encode(associations),
				service.writeData(account: "__org_associations__", data: data)
			else { return nil }
			return added
		}) {
		case .success(let added): added
		case .failure: nil
		}
	}

	/// Removes the organization associations of `vaultIds`, in one write.
	/// Returns the associations left, or nil when they couldn't be saved.
	@discardableResult
	func removeOrgAssociations(_ vaultIds: Set<String>) -> [String: String]? {
		switch service.withKeychainTransaction({ () -> [String: String]? in
			guard case .success(var associations) = loadOrgAssociationsResult() else { return nil }
			let before = associations.count
			for vaultId in vaultIds { associations.removeValue(forKey: vaultId) }
			guard associations.count != before else { return associations }
			guard let data = try? JSONEncoder().encode(associations),
				service.writeData(account: "__org_associations__", data: data)
			else { return nil }
			return associations
		}) {
		case .success(let associations): associations
		case .failure: nil
		}
	}

	func deleteProjectAndMetadata(vaultId: String) -> DeleteProjectPersistenceResult {
		switch service.withKeychainTransaction({
			deleteProjectAndMetadataUnlocked(vaultId: vaultId)
		}) {
		case .success(let result): return result
		case .failure(let error): return .failure(error)
		}
	}

	private func deleteProjectAndMetadataUnlocked(vaultId: String) -> DeleteProjectPersistenceResult {
		let projectMetadata: [VaultProjectMetadata]
		switch service.listProjectMetadataResult() {
		case .success(let stored): projectMetadata = stored
		case .failure(let error): return .failure(error)
		}
		guard projectMetadata.contains(where: { $0.id == vaultId }) else {
			return .failure(.itemNotFound)
		}
		// Deleting never reads values, so a project whose newer data this app
		// can't read, or that's damaged, can still be deleted.
		switch service.existingVaultPayloads(vaultIds: [vaultId]) {
		case .success(let existing) where existing.contains(vaultId): break
		case .success: return .failure(.itemNotFound)
		case .failure(let error): return .failure(error)
		}
		let metadata: [String: SyncMetadata]
		switch loadSyncMetadataResult(projectIds: projectMetadata.map(\.id)) {
		case .success(let value): metadata = value
		case .failure(let error): return .failure(error)
		}
		let previousMetadata: SyncMetadataRecordSnapshot
		switch loadSyncMetadataRecordSnapshotResult(vaultId: vaultId) {
		case .success(let snapshot): previousMetadata = snapshot
		case .failure(let error): return .failure(error)
		}
		guard case .success(var associations) = loadOrgAssociationsResult()
		else { return .failure(.encodingFailed) }
		var remainingMetadata = metadata
		remainingMetadata.removeValue(forKey: vaultId)
		associations.removeValue(forKey: vaultId)
		guard let associationData = try? JSONEncoder().encode(associations)
		else { return .failure(.encodingFailed) }
		var mutations = [
			VaultKeychainMutation.write(
				account: "__org_associations__",
				data: associationData
			)
		]
		if previousMetadata.data != nil {
			mutations.append(.delete(account: previousMetadata.account))
		}
		switch service.applyVaultTransaction(
		project: .delete(vaultId: vaultId, deletePayload: true),
		data: mutations
	) {
		case .success, .successWithWarning:
			break
		case .failure(let error):
			return .failure(error)
		}
		if case .failure(let error) = service.maintainCompanionStorage() {
			persistenceLogger.error("Companion maintenance after a deletion failed: \(error.description, privacy: .public)")
		}
		let remainingProjects = projectMetadata
			.filter { $0.id != vaultId }
			.map(VaultProject.init(metadata:))
		return .success(
			VaultPersistenceSnapshot(
				projects: remainingProjects.sorted {
					$0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
				},
				syncMetadata: remainingMetadata,
				orgAssociations: associations,
				cliAccess: (try? service.readableCliAccess(vaultIds: remainingProjects.map(\.id)).get()) ?? [:]
			)
		)
	}

	/// Commits a fully resolved import as one logical transaction. The project
	/// is never indexed until its final decrypted contents are available.
	func importProject(
		_ project: VaultProject,
		orgSlug: String?,
		version: Int,
		binding: SyncPrincipalBinding,
		existing: ProjectCreationRecord? = nil,
		defaults: NewProjectDefaults
	) -> ImportPersistenceResult {
		switch service.withKeychainTransaction({
			importProjectUnlocked(
				project,
				orgSlug: orgSlug,
				version: version,
				binding: binding,
				existing: existing,
				defaults: defaults
			)
		}) {
		case .success(let result): return result
		case .failure(let error): return .failure(error)
		}
	}

	private func importProjectUnlocked(
		_ project: VaultProject,
		orgSlug: String?,
		version: Int,
		binding: SyncPrincipalBinding,
		existing: ProjectCreationRecord?,
		defaults: NewProjectDefaults
	) -> ImportPersistenceResult {
		guard case .success(var associations) = loadOrgAssociationsResult()
		else { return .failure(.encodingFailed) }
		var importedProject = project
		var metadata = SyncMetadata()
		if let existing {
			guard let baseline = existing.project, orgSlug != nil, baseline.id == project.id,
				associations[project.id] == existing.orgAssociations[project.id]
			else { return .conflict }
			switch service.getProjectResult(vaultId: project.id) {
			case .success(let durable) where durable == baseline: break
			case .success: return .conflict
			case .failure(let error): return .failure(error)
			}
			switch loadSyncMetadataRecordSnapshotResult(vaultId: project.id) {
			case .success(let snapshot): metadata = snapshot.metadata ?? SyncMetadata()
			case .failure(let error): return .failure(error)
			}
			let remote = EnvValidation.ValidatedRemoteEnvironments(
				environments: project.environments,
				keyCount: project.environments.values.reduce(0) { $0 + $1.count }
			)
			guard let merged = try? EnvValidation.mergeRemoteEnvironments(remote, into: baseline.environments)
			else { return .failure(.encodingFailed) }
			importedProject = baseline
			importedProject.environments = merged.environments
		} else {
			switch containsProject(vaultId: project.id) {
			case .success(true): return .duplicate
			case .success(false): break
			case .failure(let error): return .failure(error)
			}
		}
		do {
			try metadata.record(
				binding: binding, version: version, action: "pull", date: Date(),
				isDirty: !importedProject.environments.isExactly(project.environments)
			)
		} catch SyncCheckpointError.rollback {
			return .staleVersion
		} catch {
			return .failure(.syncCheckpointCapacity)
		}
		if let orgSlug { associations[project.id] = orgSlug }

		guard let associationData = try? JSONEncoder().encode(associations)
		else { return .failure(.encodingFailed) }
		guard let metadataMutation = syncMetadataMutation(metadata, vaultId: project.id)
		else { return .failure(.encodingFailed) }
		var mutations = [metadataMutation]
		if orgSlug != nil {
			mutations.append(.write(account: "__org_associations__", data: associationData))
		}
		let source = VaultHistorySource(
			.projectImport,
			detail: .init(remote: orgSlug.map(HistoryEngine.Remote.org) ?? .personal, remoteVersion: UInt64(max(version, 0))))
		let saveResult = service.applyVaultTransaction(
			project: existing == nil ? .create(importedProject, source: source) : .update(
				vaultId: importedProject.id, environments: importedProject.environments, source: source
			),
			data: mutations
		)

		var warnings: [String] = []
		switch saveResult {
		case .success:
			break
		case .successWithWarning(let message):
			warnings.append(message)
		case .failure(.duplicateItem):
			return .duplicate
		case .failure(let error):
			return .failure(error)
		}
		// Only a project new to this Mac starts with Settings' defaults; one
		// merged into an existing project keeps its own.
		if existing == nil, let message = applyNewProjectDefaults(defaults, to: importedProject) { warnings.append(message) }
		let warning = warnings.isEmpty ? nil : warnings.joined(separator: " ")

		return .success(
			ImportPersistenceCommit(
				cliAccess: try? service.cliAccessResult(vaultId: importedProject.id).get(),
				project: importedProject,
				syncMetadata: metadata,
				orgAssociations: associations,
				warning: warning
			))
	}

	/// Merges a local dotenv result into the latest stored environment and
	/// publishes nothing until both the vault and dirty metadata are durable.
	/// If metadata persistence fails, the prior vault snapshot is restored.
	func importSecrets(
		projectId: String,
		projectName: String,
		projectPath: String,
		schemaFolder: String? = nil,
		environment: String,
		secrets: [String: String],
		expectedSecrets: [String: String]?,
		replacingKeys: Set<String>,
		requestId: UUID,
		authority: LocalEnvImportAuthority,
		source: VaultHistorySource,
		expectedSchemaSnapshot: VaultSchemaWriteGate.Snapshot? = nil
	) -> LocalEnvImportPersistenceResult {
		switch service.withKeychainTransaction({
			importSecretsUnlocked(
				projectId: projectId,
				projectName: projectName,
				projectPath: projectPath,
				schemaFolder: schemaFolder,
				environment: environment,
				secrets: secrets,
				expectedSecrets: expectedSecrets,
				replacingKeys: replacingKeys,
				requestId: requestId,
				authority: authority,
				source: source,
				expectedSchemaSnapshot: expectedSchemaSnapshot
			)
		}) {
		case .success(let result): return result
		case .failure(let error): return .failure(error)
		}
	}

	private func importSecretsUnlocked(
		projectId: String,
		projectName: String,
		projectPath: String,
		schemaFolder: String? = nil,
		environment: String,
		secrets: [String: String],
		expectedSecrets: [String: String]?,
		replacingKeys: Set<String>,
		requestId: UUID,
		authority: LocalEnvImportAuthority,
		source: VaultHistorySource,
		expectedSchemaSnapshot: VaultSchemaWriteGate.Snapshot? = nil
	) -> LocalEnvImportPersistenceResult {
		let storedProject: VaultProject
		switch service.getProjectResult(vaultId: projectId) {
		case .success(let project?): storedProject = project
		case .success(nil): return .targetUnavailable
		case .failure(let error): return .failure(error)
		}
		guard
			storedProject.name == projectName,
			storedProject.path == projectPath,
			var environments = Optional(storedProject.environments),
			environments[environment] != nil
		else { return .targetUnavailable }

		var importedEnvironment = environments[environment] ?? [:]
		if let expectedSecrets, !importedEnvironment.isExactly(expectedSecrets) {
			return .reviewChanged
		}
		var exactKeys = Set(importedEnvironment.keys)
		var foldedKeys = Set(importedEnvironment.keys.map { $0.lowercased() })
		for key in secrets.keys {
			if exactKeys.contains(key) { continue }
			let foldedKey = key.lowercased()
			guard foldedKeys.insert(foldedKey).inserted else {
				return .caseInsensitiveCollision
			}
			exactKeys.insert(key)
		}
		var writeEdits: [RustSchemaEngine.WriteEdit] = []
		for key in secrets.keys.sorted() {
			guard let value = secrets[key], importedEnvironment[key] == nil || replacingKeys.contains(key) else { continue }
			importedEnvironment[key] = value
			writeEdits.append(.set(key, value))
		}
		if !writeEdits.isEmpty {
			switch validateSchemaWriteUnlocked(
				projectId: projectId,
				projectPath: schemaFolder ?? projectPath,
				beforeEnvironments: storedProject.environments,
				editsByEnvironment: [environment: writeEdits],
				expectedSnapshot: expectedSchemaSnapshot
			) {
			case .failure(let error):
				return .failure(error)
			case .success(.allowed):
				break
			case .success(.schemaChanged):
				return .schemaChanged
			case .success(.invalidSchema(let reason)):
				return .validationFailed("Could not validate against lpm.json: \(reason)")
			case .success(.blocked(let problems, let shadowed)):
				return .validationFailed(VaultSchemaWriteGate.formatBlockingMessage(problems: problems, shadowedBrokered: shadowed))
			}
		}
		if environments[environment]?.isExactly(importedEnvironment) == true {
			switch readSyncMetadataRecordSnapshotResult(vaultId: projectId) {
			case .success(let record):
				guard authority.beginCommit(LocalEnvImportTarget(projectId: projectId, environment: environment), requestId: requestId) else { return .cancelled }
				return .success(LocalEnvImportPersistenceCommit(project: storedProject, syncMetadata: record.metadata, warning: nil))
			case .failure(let error): return .failure(error)
			}
		}
		environments[environment] = importedEnvironment

		let project = VaultProject(
			id: projectId,
			name: projectName,
			path: projectPath,
			environments: environments
		)
		return persistLocalImport(
			project,
			target: LocalEnvImportTarget(projectId: projectId, environment: environment),
			requestId: requestId,
			authority: authority,
			source: source
		)
	}

	func importSecretsMultiEnvironment(
		projectId: String,
		projectName: String,
		projectPath: String,
		schemaFolder: String? = nil,
		baselinesByEnvironment: [String: [String: String]],
		secretsByEnvironment: [String: [String: String]],
		replacingByEnvironment: [String: Set<String>],
		requestId: UUID? = nil,
		authority: LocalEnvImportAuthority? = nil,
		source: VaultHistorySource,
		expectedSchemaSnapshot: VaultSchemaWriteGate.Snapshot? = nil
	) -> LocalEnvImportPersistenceResult {
		switch service.withKeychainTransaction({
			importSecretsMultiEnvironmentUnlocked(
				projectId: projectId,
				projectName: projectName,
				projectPath: projectPath,
				schemaFolder: schemaFolder,
				baselinesByEnvironment: baselinesByEnvironment,
				secretsByEnvironment: secretsByEnvironment,
				replacingByEnvironment: replacingByEnvironment,
				requestId: requestId,
				authority: authority,
				source: source,
				expectedSchemaSnapshot: expectedSchemaSnapshot
			)
		}) {
		case .success(let result): return result
		case .failure(let error): return .failure(error)
		}
	}

	private func importSecretsMultiEnvironmentUnlocked(
		projectId: String,
		projectName: String,
		projectPath: String,
		schemaFolder: String? = nil,
		baselinesByEnvironment: [String: [String: String]],
		secretsByEnvironment: [String: [String: String]],
		replacingByEnvironment: [String: Set<String>],
		requestId: UUID? = nil,
		authority: LocalEnvImportAuthority? = nil,
		source: VaultHistorySource,
		expectedSchemaSnapshot: VaultSchemaWriteGate.Snapshot? = nil
	) -> LocalEnvImportPersistenceResult {
		let storedProject: VaultProject
		switch service.getProjectResult(vaultId: projectId) {
		case .success(let project?): storedProject = project
		case .success(nil): return .targetUnavailable
		case .failure(let error): return .failure(error)
		}
		guard storedProject.name == projectName, storedProject.path == projectPath else {
			return .targetUnavailable
		}
		let targetEnvs = baselinesByEnvironment.keys.sorted()
		guard !targetEnvs.isEmpty else { return .targetUnavailable }

		var updatedEnvironments = storedProject.environments
		var editsByEnv: [String: [RustSchemaEngine.WriteEdit]] = [:]

		for env in targetEnvs {
			guard let baseline = baselinesByEnvironment[env],
				let storedEnv = storedProject.environments[env]
			else { return .targetUnavailable }
			guard storedEnv.isExactly(baseline) else { return .reviewChanged }

			let secrets = secretsByEnvironment[env] ?? [:]
			let replacing = replacingByEnvironment[env] ?? []
			var importedEnv = storedEnv
			var exactKeys = Set(importedEnv.keys)
			for key in secrets.keys where !exactKeys.contains(key) {
				guard EnvValidation.caseInsensitiveCollision(for: key, in: exactKeys) == nil else {
					return .caseInsensitiveCollision
				}
				exactKeys.insert(key)
			}
			var envEdits: [RustSchemaEngine.WriteEdit] = []
			for key in secrets.keys.sorted() {
				guard let value = secrets[key], importedEnv[key] == nil || replacing.contains(key) else { continue }
				importedEnv[key] = value
				envEdits.append(.set(key, value))
			}
			if !envEdits.isEmpty {
				editsByEnv[env] = envEdits
			}
			updatedEnvironments[env] = importedEnv
		}

		if let preflightError = MultiEnvImportReview.preflightLimits(
			mergedEnvironments: updatedEnvironments,
			targetEnvironmentCount: targetEnvs.count
		) {
			return .validationFailed(preflightError)
		}

		let resolvedSchemaFolder = schemaFolder ?? projectPath
		if !editsByEnv.isEmpty {
			switch validateSchemaWriteUnlocked(
				projectId: projectId,
				projectPath: resolvedSchemaFolder,
				beforeEnvironments: storedProject.environments,
				editsByEnvironment: editsByEnv,
				expectedSnapshot: expectedSchemaSnapshot
			) {
			case .failure(let error):
				return .failure(error)
			case .success(.allowed):
				break
			case .success(.schemaChanged):
				return .schemaChanged
			case .success(.invalidSchema(let reason)):
				return .validationFailed("Could not validate against lpm.json: \(reason)")
			case .success(.blocked(let problems, let shadowed)):
				return .validationFailed(
					VaultSchemaWriteGate.formatBlockingMessage(problems: problems, shadowedBrokered: shadowed)
				)
			}
		}

		let allUnchanged = targetEnvs.allSatisfy { env in
			storedProject.environments[env]?.isExactly(updatedEnvironments[env] ?? [:]) == true
		}
		if allUnchanged {
			switch readSyncMetadataRecordSnapshotResult(vaultId: projectId) {
			case .success(let snapshot):
				if let authority, let requestId {
					for env in targetEnvs {
						guard authority.beginCommit(LocalEnvImportTarget(projectId: projectId, environment: env), requestId: requestId) else {
							return .cancelled
						}
					}
				}
				return .success(LocalEnvImportPersistenceCommit(project: storedProject, syncMetadata: snapshot.metadata, warning: nil))
			case .failure(let error):
				return .failure(error)
			}
		}

		let previousMetadata: SyncMetadataRecordSnapshot
		switch loadSyncMetadataRecordSnapshotResult(vaultId: projectId) {
		case .success(let snapshot): previousMetadata = snapshot
		case .failure(let error): return .failure(error)
		}
		var item = previousMetadata.metadata ?? SyncMetadata()
		item.isDirty = true
		guard let metadataMutation = syncMetadataMutation(item, vaultId: projectId) else {
			return .failure(.encodingFailed)
		}
		if let authority, let requestId {
			for env in targetEnvs {
				guard authority.beginCommit(LocalEnvImportTarget(projectId: projectId, environment: env), requestId: requestId) else {
					return .cancelled
				}
			}
		}
		let saveResult = service.applyVaultTransaction(
			project: .update(vaultId: projectId, environments: updatedEnvironments, source: source),
			data: [metadataMutation]
		)
		let warning: String?
		switch saveResult {
		case .success: warning = nil
		case .successWithWarning(let message): warning = message
		case .failure(let error): return .failure(error)
		}
		let committed = VaultProject(
			id: projectId,
			name: projectName,
			path: projectPath,
			environments: updatedEnvironments
		)
		return .success(LocalEnvImportPersistenceCommit(project: committed, syncMetadata: item, warning: warning))
	}

	func addEnvironment(
		projectId: String,
		projectName: String,
		projectPath: String,
		schemaFolder: String? = nil,
		environment: String,
		secrets: [String: String],
		requestId: UUID,
		authority: LocalEnvImportAuthority,
		source: VaultHistorySource,
		expectedSchemaSnapshot: VaultSchemaWriteGate.Snapshot? = nil
	) -> LocalEnvImportPersistenceResult {
		switch service.withKeychainTransaction({
			addEnvironmentUnlocked(
				projectId: projectId,
				projectName: projectName,
				projectPath: projectPath,
				schemaFolder: schemaFolder,
				environment: environment,
				secrets: secrets,
				requestId: requestId,
				authority: authority,
				source: source,
				expectedSchemaSnapshot: expectedSchemaSnapshot
			)
		}) {
		case .success(let result): return result
		case .failure(let error): return .failure(error)
		}
	}

	private func addEnvironmentUnlocked(
		projectId: String,
		projectName: String,
		projectPath: String,
		schemaFolder: String? = nil,
		environment: String,
		secrets: [String: String],
		requestId: UUID,
		authority: LocalEnvImportAuthority,
		source: VaultHistorySource,
		expectedSchemaSnapshot: VaultSchemaWriteGate.Snapshot? = nil
	) -> LocalEnvImportPersistenceResult {
		let storedProject: VaultProject
		switch service.getProjectResult(vaultId: projectId) {
		case .success(let project?): storedProject = project
		case .success(nil): return .targetUnavailable
		case .failure(let error): return .failure(error)
		}
		guard storedProject.name == projectName, storedProject.path == projectPath else { return .targetUnavailable }
		var environments = storedProject.environments
		guard environments[environment] == nil else { return .environmentExists }
		if !secrets.isEmpty {
			let writeEdits = secrets.keys.sorted().map { RustSchemaEngine.WriteEdit.set($0, secrets[$0] ?? "") }
			switch validateSchemaWriteUnlocked(
				projectId: projectId,
				projectPath: schemaFolder ?? projectPath,
				beforeEnvironments: storedProject.environments,
				editsByEnvironment: [environment: writeEdits],
				expectedSnapshot: expectedSchemaSnapshot
			) {
			case .failure(let error):
				return .failure(error)
			case .success(.allowed):
				break
			case .success(.schemaChanged):
				return .schemaChanged
			case .success(.invalidSchema(let reason)):
				return .validationFailed("Could not validate against lpm.json: \(reason)")
			case .success(.blocked(let problems, let shadowed)):
				return .validationFailed(VaultSchemaWriteGate.formatBlockingMessage(problems: problems, shadowedBrokered: shadowed))
			}
		}
		environments[environment] = secrets
		let project = VaultProject(
			id: projectId,
			name: projectName,
			path: projectPath,
			environments: environments
		)
		return persistLocalImport(
			project,
			target: LocalEnvImportTarget(projectId: projectId, environment: environment),
			requestId: requestId,
			authority: authority,
			source: source
		)
	}

	private func persistLocalImport(
		_ project: VaultProject,
		target: LocalEnvImportTarget,
		requestId: UUID,
		authority: LocalEnvImportAuthority,
		source: VaultHistorySource
	) -> LocalEnvImportPersistenceResult {
		let projectId = project.id
		let currentMetadata: SyncMetadataRecordSnapshot
		switch loadSyncMetadataRecordSnapshotResult(vaultId: projectId) {
		case .success(let snapshot): currentMetadata = snapshot
		case .failure(let error): return .failure(error)
		}
		var item = currentMetadata.metadata ?? SyncMetadata()
		item.isDirty = true
		guard authority.beginCommit(target, requestId: requestId) else {
			return .cancelled
		}
		guard let metadataMutation = syncMetadataMutation(item, vaultId: projectId)
		else { return .failure(.encodingFailed) }
		let saveResult = service.applyVaultTransaction(
			project: .update(vaultId: projectId, environments: project.environments, source: source),
			data: [metadataMutation]
		)
		let warning: String?
		switch saveResult {
		case .success:
			warning = nil
		case .successWithWarning(let message):
			warning = message
		case .failure(let error):
			return .failure(error)
		}
		return .success(
			LocalEnvImportPersistenceCommit(
				project: project,
				syncMetadata: item,
				warning: warning
			))
	}

	// MARK: - Local history

	func historyState(vaultId: String) -> Result<VaultHistoryState, KeychainError> {
		service.historyStateResult(vaultId: vaultId)
	}

	// A history read asked for by a view that has moved on is cancelled, and
	// does no storage work once its turn on this actor comes.

	func historyKeyChanges(
		vaultId: String, key: String, environments: [String], limit: Int
	) -> Result<[String: [HistoryEngine.Entry]], KeychainError> {
		guard !Task.isCancelled else { return .failure(.accessDenied) }
		return service.historyKeyChangesResult(vaultId: vaultId, key: key, environments: environments, limit: limit)
	}

	func historyOverview(vaultId: String, filter: HistoryEngine.Filter?) -> Result<VaultHistoryOverview, KeychainError> {
		guard !Task.isCancelled else { return .failure(.accessDenied) }
		return service.historyOverviewResult(vaultId: vaultId, filter: filter)
	}

	func historyReveal(vaultId: String, ids: [String]) -> Result<HistoryEngine.Answer<[HistoryEngine.Entry]>, KeychainError> {
		guard !Task.isCancelled else { return .failure(.accessDenied) }
		return service.historyRevealResult(vaultId: vaultId, ids: ids)
	}

	func historyRollbackPlan(vaultId: String, target: HistoryEngine.RollbackTarget) -> Result<HistoryEngine.Answer<HistoryEngine.Plan>, KeychainError> {
		service.historyRollbackPlanResult(vaultId: vaultId, target: target)
	}

	func historyRemovalReview(
		vaultId: String, entry: String, environment: String, key: String, side: String
	) -> Result<HistoryEngine.Review, KeychainError> {
		service.historyRemovalReviewResult(vaultId: vaultId, entry: entry, environment: environment, key: key, side: side)
	}

	func removeFromHistory(vaultId: String, review: HistoryEngine.Review, selection: [Int]) -> Result<Void, KeychainError> {
		service.removeFromHistoryResult(vaultId: vaultId, review: review, selection: selection)
	}

	func historyUsage() -> Result<VaultHistoryUsage?, KeychainError> {
		service.historyUsageResult()
	}

	func setHistoryEnabled(vaultId: String, enabled: Bool) -> Result<Void, KeychainError> {
		service.setHistoryEnabledResult(vaultId: vaultId, enabled: enabled)
	}

	/// The work after unlock: companion maintenance, then local history's
	/// upkeep, in one lock scope, each reported on its own.
	func maintainAfterUnlock(
		raisingHistoryRings raising: Bool
	) -> (companion: Result<CompanionMaintenance, KeychainError>, history: Result<HistoryOperations.Upkeep, KeychainError>) {
		guard !Task.isCancelled else { return (.failure(.accessDenied), .failure(.accessDenied)) }
		return service.maintainAfterUnlockResult(raisingHistoryRings: raising)
	}

	func takeHistoryOutcomes() -> [String: VaultHistoryOutcome] {
		service.takeHistoryOutcomes()
	}

	func removeFromSidebar(vaultId: String) -> Bool {
		service.removeFromSidebar(vaultId: vaultId)
	}

	nonisolated private func syncMetadataAccount(vaultId: String) -> String {
		VaultKeychainRecordContract.syncMetadataAccount(vaultId: vaultId)
	}

	private func loadSyncMetadataResult(
		projectIds: [String],
		useListingCache: Bool = false
	) -> Result<[String: SyncMetadata], KeychainError> {
		var metadata: [String: SyncMetadata] = [:]
		metadata.reserveCapacity(projectIds.count)
		for vaultId in Set(projectIds).sorted() {
			switch readSyncMetadataRecordSnapshotResult(vaultId: vaultId, useListingCache: useListingCache) {
			case .success(let record):
				if let item = record.metadata { metadata[vaultId] = item }
			case .failure(let error): return .failure(error)
			}
		}
		return .success(metadata)
	}

	nonisolated private func loadSyncMetadataRecordSnapshotResult(
		vaultId: String
	) -> Result<SyncMetadataRecordSnapshot, KeychainError> {
		readSyncMetadataRecordSnapshotResult(vaultId: vaultId)
	}

	nonisolated private func readSyncMetadataRecordSnapshotResult(
		vaultId: String,
		useListingCache: Bool = false
	) -> Result<SyncMetadataRecordSnapshot, KeychainError> {
		let account = syncMetadataAccount(vaultId: vaultId)
		let dataResult = useListingCache
			? service.readSnapshotDataResult(account: account)
			: service.readDataResult(account: account)
		switch dataResult {
		case .failure(let error):
			return .failure(error)
		case .success(nil):
			return .success(SyncMetadataRecordSnapshot(
				account: account,
				data: nil,
				metadata: nil
			))
		case .success(let data?):
			guard let record = try? JSONDecoder().decode(
				PersistedSyncMetadataRecord.self,
				from: data
			), record.schemaVersion == Self.syncMetadataSchemaVersion,
				record.vaultId == vaultId
			else { return .failure(.encodingFailed) }
			return .success(SyncMetadataRecordSnapshot(
				account: account,
				data: data,
				metadata: record.metadata
			))
		}
	}

	private func writeSyncMetadata(_ metadata: SyncMetadata, vaultId: String) -> Bool {
		writeSyncMetadata(
			metadata,
			account: syncMetadataAccount(vaultId: vaultId),
			vaultId: vaultId
		)
	}

	nonisolated private func syncMetadataMutation(
		_ metadata: SyncMetadata,
		vaultId: String
	) -> VaultKeychainMutation? {
		guard let data = try? JSONEncoder().encode(PersistedSyncMetadataRecord(
			schemaVersion: Self.syncMetadataSchemaVersion,
			vaultId: vaultId,
			metadata: metadata
		)) else { return nil }
		return .write(account: syncMetadataAccount(vaultId: vaultId), data: data)
	}

	private func writeSyncMetadata(
		_ metadata: SyncMetadata,
		account: String,
		vaultId: String
	) -> Bool {
		guard let data = try? JSONEncoder().encode(PersistedSyncMetadataRecord(
			schemaVersion: Self.syncMetadataSchemaVersion,
			vaultId: vaultId,
			metadata: metadata
		)) else { return false }
		return service.writeData(account: account, data: data)
	}


	private func loadOrgAssociationsResult(useListingCache: Bool = false) -> Result<[String: String], KeychainError> {
		let dataResult = useListingCache
			? service.readSnapshotDataResult(account: "__org_associations__")
			: service.readDataResult(account: "__org_associations__")
		return decodeDataResult(
			dataResult,
			as: [String: String].self
		)
	}

	private func decodeDataResult<Value: Decodable>(
		_ result: Result<Data?, KeychainError>,
		as type: Value.Type
	) -> Result<Value, KeychainError> where Value: ExpressibleByDictionaryLiteral {
		switch result {
		case .failure(let error):
			return .failure(error)
		case .success(nil):
			return .success([:])
		case .success(let data?):
			do {
				return .success(try JSONDecoder().decode(type, from: data))
			} catch {
				return .failure(.encodingFailed)
			}
		}
	}
}

extension KeychainResult {
	fileprivate var succeeded: Bool {
		switch self {
		case .success, .successWithWarning: true
		case .failure: false
		}
	}
}
