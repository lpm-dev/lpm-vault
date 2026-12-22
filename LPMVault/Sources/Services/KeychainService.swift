import Darwin
import CryptoKit
import Foundation
import OSLog
import Security
import LocalAuthentication

private let keychainLogger = Logger(subsystem: "dev.lpm.vault", category: "Keychain")

enum VaultKeychainRecordContract {
	static let projectIndexMarkerAccount = "__vault_project_index_marker__"
	static let projectMetadataPrefix = "__vault_project_metadata__:"
	static let projectDiscoveryPrefix = "__vault_project_discovery__:"
	static let projectIndexSchemaVersion = 3
	static let syncMetadataRecordPrefix = "__sync_metadata__:"
	static let syncMetadataSchemaVersion = 3

	static func syncMetadataAccount(vaultId: String) -> String {
		let encoded = Data(vaultId.utf8).base64EncodedString()
			.replacingOccurrences(of: "+", with: "-")
			.replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: "=", with: "")
		return syncMetadataRecordPrefix + encoded
	}
}

enum VaultKeychainTransactionLock {
	private final class State: @unchecked Sendable {
		let processLock = NSRecursiveLock()
		var depth = 0
		var descriptor: Int32 = -1
		var recoveredStores = Set<ObjectIdentifier>()
		var companionScopes: [ObjectIdentifier: CompanionScope] = [:]
		var historyScopes: [ObjectIdentifier: HistoryScope] = [:]
		var flushingHistory = false
	}

	private static let state = State()
	private static let lockName = ".vault-keychain.lock"
	private static let retirement = NSLock()
	nonisolated(unsafe) private static var retiredHomes = Set<String>()

	/// Makes every transaction lock taken in `home` from now on refuse, as one
	/// that waited out a move must not write into the home the app left. Called
	/// while the move still holds the home's lock.
	static func retire(_ home: LPMHome) {
		retirement.withLock { _ = retiredHomes.insert(home.url.path) }
	}

	private static func isRetired(_ home: LPMHome) -> Bool {
		retirement.withLock { retiredHomes.contains(home.url.path) }
	}

	private static func validateDirectory(
		_ descriptor: Int32,
		named directoryName: String,
		in homeDescriptor: Int32
	) throws {
		var descriptorMetadata = stat()
		guard Darwin.fstat(descriptor, &descriptorMetadata) == 0 else {
			throw KeychainStoreError.status(
				operation: "inspect transaction directory", code: OSStatus(errno))
		}
		var pathMetadata = stat()
		let pathStatus = directoryName.withCString {
			Darwin.fstatat(homeDescriptor, $0, &pathMetadata, AT_SYMLINK_NOFOLLOW)
		}
		guard pathStatus == 0,
			(descriptorMetadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
			(pathMetadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
			descriptorMetadata.st_uid == Darwin.geteuid(),
			pathMetadata.st_uid == Darwin.geteuid(),
			descriptorMetadata.st_dev == pathMetadata.st_dev,
			descriptorMetadata.st_ino == pathMetadata.st_ino,
			descriptorMetadata.st_mode & 0o777 == 0o700,
			pathMetadata.st_mode & 0o777 == 0o700
		else {
			throw KeychainStoreError.status(
				operation: "validate transaction directory", code: OSStatus(EPERM))
		}
	}

	private static func validateLockFile(
		_ descriptor: Int32,
		in directoryDescriptor: Int32,
		requireSecurePermissions: Bool
	) throws {
		var descriptorMetadata = stat()
		guard Darwin.fstat(descriptor, &descriptorMetadata) == 0 else {
			throw KeychainStoreError.status(
				operation: "inspect transaction lock", code: OSStatus(errno))
		}
		var pathMetadata = stat()
		let pathStatus = lockName.withCString {
			Darwin.fstatat(directoryDescriptor, $0, &pathMetadata, AT_SYMLINK_NOFOLLOW)
		}
		guard pathStatus == 0 else {
			throw KeychainStoreError.status(
				operation: "inspect transaction lock path", code: OSStatus(errno))
		}
		guard (descriptorMetadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
			(pathMetadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
			descriptorMetadata.st_uid == Darwin.geteuid(),
			pathMetadata.st_uid == Darwin.geteuid(),
			descriptorMetadata.st_nlink == 1,
			pathMetadata.st_nlink == 1,
			descriptorMetadata.st_dev == pathMetadata.st_dev,
			descriptorMetadata.st_ino == pathMetadata.st_ino,
			!requireSecurePermissions || descriptorMetadata.st_mode & 0o777 == 0o600
		else {
			throw KeychainStoreError.status(
				operation: "validate transaction lock", code: OSStatus(EPERM))
		}
	}

	/// Removes the access entries the LPM home has, such as those it took from
	/// its folder, which would pass on to everything written there, as the CLI
	/// does in every transaction. A volume without access lists has none.
	private static func dropExtendedACL(_ descriptor: Int32) -> Bool {
		guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
			return [ENOENT, ENOTSUP, EOPNOTSUPP].contains(errno)
		}
		acl_free(UnsafeMutableRawPointer(acl))
		return SecureFileWriter.removeExtendedACL(from: descriptor) == nil
	}

	static func withLock<T>(_ operation: () throws -> T) throws -> T {
		state.processLock.lock()
		if state.depth == 0 {
			state.recoveredStores.removeAll(keepingCapacity: true)
			state.companionScopes.removeAll(keepingCapacity: true)
			do {
				state.descriptor = try openLockFile()
			} catch {
				state.processLock.unlock()
				throw error
			}
		}
		state.depth += 1
		defer {
			state.depth -= 1
			if state.depth == 0 {
				state.recoveredStores.removeAll(keepingCapacity: true)
				state.companionScopes.removeAll(keepingCapacity: true)
				state.historyScopes.removeAll(keepingCapacity: true)
				_ = flock(state.descriptor, LOCK_UN)
				_ = Darwin.close(state.descriptor)
				state.descriptor = -1
			}
			state.processLock.unlock()
		}
		let result = Result { try operation() }
		// The outermost scope records its net change, still in the lock, after
		// its last durable step, whether the operation succeeded or not: a
		// failed one may have changed values all the same.
		if state.depth == 1, !state.flushingHistory, !state.historyScopes.isEmpty {
			state.flushingHistory = true
			defer { state.flushingHistory = false }
			for scope in state.historyScopes.values {
				scope.flush(scope)
			}
			state.historyScopes.removeAll(keepingCapacity: true)
		}
		return try result.get()
	}

	static func hasRecovered(_ store: AnyObject) -> Bool {
		precondition(state.depth > 0)
		return state.recoveredStores.contains(ObjectIdentifier(store))
	}

	static func markRecovered(_ store: AnyObject) {
		precondition(state.depth > 0)
		state.recoveredStores.insert(ObjectIdentifier(store))
	}

	static func clearRecovered(_ store: AnyObject) {
		precondition(state.depth > 0)
		state.recoveredStores.remove(ObjectIdentifier(store))
	}

	/// `store`'s history in the outermost lock scope this thread holds, made
	/// with `flush`, which records it when the scope ends.
	static func historyScope(_ store: AnyObject, flush: @escaping (HistoryScope) -> Void) -> HistoryScope {
		precondition(state.depth > 0)
		let key = ObjectIdentifier(store)
		if let scope = state.historyScopes[key] { return scope }
		let scope = HistoryScope(flush: flush)
		state.historyScopes[key] = scope
		return scope
	}

	/// Whether the history of a scope is being recorded, when values writes
	/// are history's own and record nothing more.
	static var isFlushingHistory: Bool { state.flushingHistory }

	/// Whether this thread holds the lock: only its holder may ask.
	static var isHeld: Bool { state.depth > 0 }

	/// What `store` learned about companion storage in the outermost lock
	/// scope this thread holds.
	static func companionScope(_ store: AnyObject) -> CompanionScope {
		precondition(state.depth > 0)
		let key = ObjectIdentifier(store)
		if let scope = state.companionScopes[key] { return scope }
		let scope = CompanionScope()
		state.companionScopes[key] = scope
		return scope
	}

	/// Opens and locks the transaction lock the CLI shares, in `home`, which is
	/// first kept out of git as the CLI keeps it. The lock holds nothing, so it
	/// is taken where git could commit the home too.
	static func openLockFile(
		home: LPMHome = .current,
		beforeLock: () throws -> Void = {}
	) throws -> Int32 {
		do {
			_ = try CLIFiles.prepareHome(home)
		} catch {
			throw KeychainStoreError.status(operation: "prepare the LPM home: \(error.message)", code: OSStatus(EPERM))
		}
		let directoryName = home.url.lastPathComponent
		let homeDescriptor = home.url.deletingLastPathComponent().withUnsafeFileSystemRepresentation { path in
			guard let path else { return Int32(-1) }
			return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
		}
		guard homeDescriptor >= 0 else {
			throw KeychainStoreError.status(operation: "open the LPM home’s folder", code: OSStatus(errno))
		}
		defer { _ = Darwin.close(homeDescriptor) }

		if directoryName.withCString({ Darwin.mkdirat(homeDescriptor, $0, 0o700) }) != 0,
			errno != EEXIST
		{
			throw KeychainStoreError.status(
				operation: "create transaction directory", code: OSStatus(errno))
		}
		let directoryDescriptor = directoryName.withCString {
			Darwin.openat(homeDescriptor, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
		}
		guard directoryDescriptor >= 0 else {
			throw KeychainStoreError.status(
				operation: "open transaction directory", code: OSStatus(errno))
		}
		defer { _ = Darwin.close(directoryDescriptor) }

		var directoryMetadata = stat()
		guard Darwin.fstat(directoryDescriptor, &directoryMetadata) == 0,
			(directoryMetadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
			directoryMetadata.st_uid == Darwin.geteuid(),
			Darwin.fchmod(directoryDescriptor, 0o700) == 0,
			dropExtendedACL(directoryDescriptor)
		else {
			let code = errno == 0 ? EPERM : errno
			throw KeychainStoreError.status(
				operation: "validate transaction directory", code: OSStatus(code))
		}

		let descriptor = lockName.withCString {
			Darwin.openat(
				directoryDescriptor,
				$0,
				O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
				0o600
			)
		}
		try validateDirectory(directoryDescriptor, named: directoryName, in: homeDescriptor)
		guard descriptor >= 0 else {
			throw KeychainStoreError.status(
				operation: "open transaction lock", code: OSStatus(errno))
		}

		var isLocked = false
		do {
			try validateLockFile(
				descriptor,
				in: directoryDescriptor,
				requireSecurePermissions: false
			)
			guard Darwin.fchmod(descriptor, 0o600) == 0 else {
				throw KeychainStoreError.status(
					operation: "secure transaction lock", code: OSStatus(errno))
			}
			try validateLockFile(
				descriptor,
				in: directoryDescriptor,
				requireSecurePermissions: true
			)
			try validateDirectory(directoryDescriptor, named: directoryName, in: homeDescriptor)
			try beforeLock()
			try validateDirectory(directoryDescriptor, named: directoryName, in: homeDescriptor)
			try validateLockFile(
				descriptor,
				in: directoryDescriptor,
				requireSecurePermissions: true
			)
			while flock(descriptor, LOCK_EX) != 0 {
				if errno == EINTR { continue }
				throw KeychainStoreError.status(
					operation: "acquire transaction lock", code: OSStatus(errno))
			}
			isLocked = true
			try validateDirectory(directoryDescriptor, named: directoryName, in: homeDescriptor)
			try validateLockFile(
				descriptor,
				in: directoryDescriptor,
				requireSecurePermissions: true
			)
			if isRetired(home) { throw KeychainStoreError.homeRetired }
			return descriptor
		} catch {
			if isLocked { _ = flock(descriptor, LOCK_UN) }
			_ = Darwin.close(descriptor)
			throw error
		}
	}
}

/// What one store learned about companion storage in one outermost lock
/// scope, kept current through the scope's own changes, so an operation reads
/// each marker and lists the service at most once a scope. Only the thread
/// holding the lock touches it.
final class CompanionScope {
	/// Each project's state from its marker alone, which authorizes reads.
	var gates: [String: CompanionEngine.Assessment] = [:]
	/// Each project's state with the damage the listing shows, which
	/// authorizes writes and is what the app shows.
	var listed: [String: CompanionEngine.Assessment] = [:]
	/// Each marker's bytes as read, listed absent, or changed, nil when absent.
	var markers: [String: Data?] = [:]
	var markerAccounts: [String: String] = [:]
	/// A names-only listing with each item's claimed approval, or why it
	/// can't be read.
	var listing: [String: Result<VaultCliAccess, KeychainStoreError>]?
	/// Accounts whose mutation failed after touching the backend in this scope;
	/// negative listing shortcuts must not assume these accounts are absent.
	var uncertainListingAccounts: Set<String> = []
	/// Each listed item's version, for those that haven't changed since the
	/// listing as far as this scope knows.
	var versions: [String: KeychainItemVersion] = [:]
	/// Whether `listing`, once taken, carries versions. Only companion
	/// maintenance reads them, so other scopes don't pay for them.
	var listsVersions = false
	/// The companion accounts in `listing`, by project.
	var companionNames: [String: Set<String>]?
	/// How the engine read each name asked about; naming never changes.
	var described: [String: CompanionEngine.Described] = [:]
	/// Why each project's interrupted step can never be finished, for those a
	/// resume in this scope found can't be.
	var unfinishable: [String: String] = [:]
	/// Each values item's access as a probe verified it in this scope.
	var verifiedAccess: [String: VaultCliAccess] = [:]
	/// Each values item's access as its attributes claim it, read in this
	/// scope without a listing.
	var claimedAccess: [String: VaultCliAccess] = [:]

	/// Forgets everything a failed change may have made stale.
	func reset() {
		verifiedAccess = [:]
		claimedAccess = [:]
		gates = [:]
		listed = [:]
		markers = [:]
		listing = nil
		uncertainListingAccounts = []
		versions = [:]
		companionNames = nil
		unfinishable = [:]
	}
}

/// What resumes finished or undid, until the app shows it.
final class CompanionResumeNotices: @unchecked Sendable {
	private let lock = NSLock()
	private var notices: [String: CompanionEngine.Plan.Notice] = [:]

	func record(_ notice: CompanionEngine.Plan.Notice, for vaultId: String) {
		lock.withLock { notices[vaultId] = notice }
	}

	func take() -> [String: CompanionEngine.Plan.Notice] {
		lock.withLock {
			defer { notices = [:] }
			return notices
		}
	}
}

/// One store's history in one outermost lock scope: each project's values as
/// the scope first saw them and as its last write left them, and what changed
/// them. Only the thread holding the lock touches it.
final class HistoryScope {
	struct Project {
		var before: Data?
		/// Why the values the scope replaced couldn't be read.
		var unreadableBefore: String?
		var after: Data?
		let source: VaultHistorySource
	}

	var projects: [String: Project] = [:]
	/// Projects in the order the scope first wrote them.
	var order: [String] = []
	let flush: (HistoryScope) -> Void

	init(flush: @escaping (HistoryScope) -> Void) {
		self.flush = flush
	}
}

/// What history made of each project's last change, until the app shows it.
final class HistoryOutcomes: @unchecked Sendable {
	private let lock = NSLock()
	private var outcomes: [String: VaultHistoryOutcome] = [:]

	func record(_ outcome: VaultHistoryOutcome, for vaultId: String) {
		lock.withLock { outcomes[vaultId] = outcome }
	}

	func take() -> [String: VaultHistoryOutcome] {
		lock.withLock {
			defer { outcomes = [:] }
			return outcomes
		}
	}
}

// MARK: - Protocol

protocol KeychainServiceProtocol: Sendable {
	func cliAccessResult(vaultId: String) -> Result<VaultCliAccess, KeychainError>
	func cliAccessResults(vaultIds: [String]) -> Result<[String: VaultCliAccess], KeychainError>
	/// The policies among `vaultIds` that can be read. One project's unreadable
	/// metadata leaves it out instead of failing the others; the read fails only
	/// when the Keychain can't be read at all.
	func readableCliAccess(vaultIds: [String]) -> Result<[String: VaultCliAccess], KeychainError>
	func setCliAccess(vaultId: String, access: VaultCliAccess) -> Result<VaultCliAccess, KeychainError>
	func setAuthenticationContext(_ context: LAContext?)
	func withKeychainTransaction<T>(_ operation: () -> T) -> Result<T, KeychainError>
	func listProjectMetadataResult() -> Result<[VaultProjectMetadata], KeychainError>
	/// One listed project's name, folder and environment summaries, read
	/// without its values; nil when the sidebar doesn't list it.
	func projectMetadataResult(vaultId: String) -> Result<VaultProjectMetadata?, KeychainError>
	func getProjectResult(vaultId: String) -> Result<VaultProject?, KeychainError>
	/// `getProjectResult(vaultId:)` with reads macOS can't ask approval for,
	/// for reads of many projects in a row, which must never ask once per
	/// project: values whose approval the unlock didn't give fail instead.
	func getProjectResultWithoutPrompting(vaultId: String) -> Result<VaultProject?, KeychainError>
	/// The CLI approval of each project among `vaultIds` and the state of
	/// those with companion data, from one names-only listing, for display.
	/// A project whose approval attributes contradict each other has no
	/// approval here; its state says its access is damaged.
	func projectStatesResult(vaultIds: [String]) -> Result<VaultProjectStates, KeychainError>
	/// Runs every repair `reviewed`, the state the person reviewed, lists,
	/// keeping the project's values, once the project still shows exactly
	/// that state; otherwise it refuses with `changedSinceReview`.
	func repairCompanionData(vaultId: String, reviewed: CompanionEngine.Assessment) -> Result<CompanionRepairOutcome, KeychainError>
	/// Deletes companion records whose project is gone, at most 256 a pass,
	/// and fixes each record that follows values toward its values item's
	/// verified approval.
	func maintainCompanionStorage() -> Result<CompanionMaintenance, KeychainError>
	/// Whether `vaultId`'s values may leave the Mac now, as an export,
	/// publish or push checks right before the values go.
	func authorizeValuesLeaving(vaultId: String) -> Result<Void, KeychainError>
	/// Which projects a backup would leave out, and which it would back up
	/// without their newer data, read without reading any values.
	func backupCompanionNotesResult() -> Result<VaultBackupCompanionNotes, KeychainError>
	/// Creates a project that doesn't exist yet, recorded as `source`.
	func createEnvironments(
		vaultId: String,
		projectName: String,
		projectPath: String,
		environments: [String: [String: String]],
		source: VaultHistorySource
	) -> KeychainResult
	func removeFromSidebar(vaultId: String) -> Bool
	/// Every vault the shared store holds, read for a backup: the ones the
	/// sidebar lists, with their names and folders, and the ones removed from
	/// it, whose payloads stay. A vault that can't be read fails it all, so a
	/// backup never leaves one out unnoticed; one whose newer data keeps its
	/// values on the Mac is left out with the reason.
	func backupInventoryResult() -> Result<VaultBackupInventory, KeychainError>
	/// The ID of every vault whose data the shared store holds, listed in the
	/// sidebar or not, read without reading any payload.
	func storedVaultIdsResult() -> Result<Set<String>, KeychainError>
	/// Adds a project a backup holds, requiring approval before the CLI reads
	/// it, and lists it in the sidebar when `listed`. The payload is added with
	/// that access before the transaction that indexes it, so a project never
	/// exists without it; a crash between leaves the payload unlisted, still
	/// requiring approval.
	func createRestoredProjectResult(_ project: VaultProject, listed: Bool, source: VaultHistorySource) -> KeychainResult
	/// Writes `merged` over a project's values when they're still `expected`,
	/// listed or not, with `additionalMutations` in the same transaction.
	func mergeRestoredProjectResult(
		vaultId: String,
		expected: [String: [String: String]],
		merged: [String: [String: String]],
		additionalMutations: [VaultKeychainMutation],
		source: VaultHistorySource
	) -> VaultRestoreWriteResult
	/// The vaults among `vaultIds` whose payload is still in the Keychain,
	/// found from item attributes alone, so no value is read and no
	/// approval is asked for. A project removed from the sidebar still counts.
	func existingVaultPayloads(vaultIds: [String]) -> Result<Set<String>, KeychainError>
	/// Whether the LPM CLI lets `folder`, a real path, use `vaultId`'s values
	/// on this Mac, by the CLI's rule. Reads no values.
	func isCLIFolderLinkedResult(_ folder: String, vaultId: String) -> Result<Bool, KeychainError>
	/// Stops `folder`, a real path, using `previousVaultId`'s values through
	/// the LPM CLI on this Mac, then lets it use `vaultId`'s.
	func linkCLIFolderResult(
		_ folder: String, vaultId: String, unlinkingFrom previousVaultId: String?
	) -> Result<Void, KeychainError>
	/// What local history made of each project's last values change since
	/// the last call, for projects whose change it recorded or didn't.
	func takeHistoryOutcomes() -> [String: VaultHistoryOutcome]
	/// What local history says about the project: on, off, paused, damaged.
	func historyStateResult(vaultId: String) -> Result<VaultHistoryState, KeychainError>
	/// How much local history this Mac keeps, from a names-only listing.
	func historyUsageResult() -> Result<VaultHistoryUsage?, KeychainError>
	/// The project's history, newest first, or nil when it has none yet.
	func historyTimelineResult(vaultId: String, filter: HistoryEngine.Filter?) -> Result<HistoryEngine.Timeline?, KeychainError>
	/// The history's state and timeline from one read of its records.
	func historyOverviewResult(vaultId: String, filter: HistoryEngine.Filter?) -> Result<VaultHistoryOverview, KeychainError>
	/// The newest changes to `key` in each of `environments`, named as they are now.
	func historyKeyChangesResult(
		vaultId: String, key: String, environments: [String], limit: Int
	) -> Result<[String: [HistoryEngine.Entry]], KeychainError>
	/// Entries with their values, each a blob of the answer.
	func historyRevealResult(vaultId: String, ids: [String]) -> Result<HistoryEngine.Answer<[HistoryEngine.Entry]>, KeychainError>
	/// A rollback's review, from the values stored now.
	func historyRollbackPlanResult(vaultId: String, target: HistoryEngine.RollbackTarget) -> Result<HistoryEngine.Answer<HistoryEngine.Plan>, KeychainError>
	/// What a reviewed rollback leaves, refused with
	/// `history.changed_since_review` once the values or history changed.
	/// Call it in the lock scope that writes them.
	func historyRolledBackEnvironmentsResult(
		vaultId: String,
		target: HistoryEngine.RollbackTarget,
		fingerprint: String,
		skipped: [(environment: Int, row: Int)],
		keepEmpty: [Int]
	) -> Result<HistoryOperations.RolledBack, KeychainError>
	/// Reviews removing one value from the project's history.
	func historyRemovalReviewResult(
		vaultId: String, entry: String, environment: String, key: String, side: String
	) -> Result<HistoryEngine.Review, KeychainError>
	/// Removes the reviewed value from the selected places, rotating the key.
	func removeFromHistoryResult(vaultId: String, review: HistoryEngine.Review, selection: [Int]) -> Result<Void, KeychainError>
	/// Turns the project's history off, deleting it, or back on.
	func setHistoryEnabledResult(vaultId: String, enabled: Bool) -> Result<Void, KeychainError>
	/// Local history's pass after unlock: trims rings while the Mac holds
	/// too many records, and raises shrunk ones once it's well below, when
	/// `raising`.
	func historyUpkeepResult(raising: Bool) -> Result<HistoryOperations.Upkeep, KeychainError>
	/// The work after unlock in one lock scope, so it takes one listing:
	/// companion maintenance, then local history's upkeep, each with its own result.
	func maintainAfterUnlockResult(
		raisingHistoryRings: Bool
	) -> (companion: Result<CompanionMaintenance, KeychainError>, history: Result<HistoryOperations.Upkeep, KeychainError>)
	func applyVaultTransaction(
		project: VaultProjectKeychainMutation?,
		data: [VaultKeychainMutation]
	) -> KeychainResult

	// Generic data storage (for metadata, associations, etc.)
	func readDataResult(account: String) -> Result<Data?, KeychainError>
	func readSnapshotDataResult(account: String) -> Result<Data?, KeychainError>
	@discardableResult func writeData(account: String, data: Data) -> Bool
	@discardableResult func deleteData(account: String) -> Bool
	func projectStatesResult(vaultIds: [String], consumeResumeNotices: Bool) -> Result<VaultProjectStates, KeychainError>
	func takeResumeNotices() -> [String: CompanionEngine.Plan.Notice]

	// Items in the app's own access group, never shared with the CLI and never synced.
	func readAppItem(_ store: AppKeychainStore, account: String) -> Result<Data?, KeychainError>
	func writeAppItem(_ store: AppKeychainStore, account: String, data: Data) -> Result<Void, KeychainError>
	/// Adds the item; false when one already exists, which is left as it is.
	func insertAppItem(_ store: AppKeychainStore, account: String, data: Data) -> Result<Bool, KeychainError>
	func deleteAppItem(_ store: AppKeychainStore, account: String) -> Result<Void, KeychainError>
	func appItemAccounts(_ store: AppKeychainStore) -> Result<[String], KeychainError>

	// Secret hiding (`protected` v1) and Level-3 brokered credentials.
	func enableProtectionResult(vaultId: String, record: ProtectionRecord, home: LPMHome) -> Result<ProtectionRecord, KeychainError>
	func disableProtectionResult(vaultId: String) -> Result<Void, KeychainError>
	func protectionRecordResult(vaultId: String) -> Result<ProtectionRecord?, KeychainError>
	func brokerBindingsResult(vaultId: String) -> Result<ProjectBindingsRecord?, KeychainError>
	func personalOverridePresenceResult(vaultId: String) -> Result<[String: PersonalOverrideKeyPresence], KeychainError>
	func protectionAndBrokerStateResult(
		vaultId: String
	) -> (protection: Result<ProtectionRecord?, KeychainError>, bindings: Result<ProjectBindingsRecord?, KeychainError>)
	func selectedProjectBundleResult(vaultId: String) -> VaultSelectedProjectBundle
	func hasBrokeredBindingsResult(vaultId: String) -> Result<Bool, KeychainError>
	func convertToBrokeredResult(_ request: VaultBrokerConversionRequest) -> Result<VaultBrokerConversionResult, KeychainError>
	func updateBrokeredBindingResult(vaultId: String, binding: ProjectBindingsRecord.BindingRecord) -> Result<ProjectBindingsRecord, KeychainError>
	func replaceBrokeredCredentialResult(
		vaultId: String,
		bindingId: String,
		newSecret: SecretBytes,
		updatedBinding: ProjectBindingsRecord.BindingRecord?
	) -> Result<ProjectBindingsRecord, KeychainError>
	func revealBrokeredCredentialResult(vaultId: String, bindingId: String) -> Result<SecretBytes, KeychainError>
	func removeBrokeredBindingResult(vaultId: String, bindingId: String) -> Result<Void, KeychainError>
	func backupBrokerCredentialsResult(vaultIds: [String]) -> Result<[BackupKeys.BrokerCredential], KeychainError>
	func preflightCreateRestoredProjectResult(_ project: VaultProject) -> VaultRestoreWriteResult?
	func preflightMergeRestoredProjectResult(
		vaultId: String,
		expected: [String: [String: String]],
		merged: [String: [String: String]]
	) -> VaultRestoreWriteResult?
	func restoreProtectedProjectResult(
		vaultId: String,
		backupRawEnvironments: [String: [String: String]],
		finalRawEnvironments: [String: [String: String]],
		payload: VaultProtectedRestorePayload,
		isNewProject: Bool,
		isListedCreate: Bool,
		preflightValues: () -> VaultRestoreWriteResult?,
		writeValues: () -> VaultRestoreWriteResult
	) -> VaultRestoreWriteResult
	func writePairingAllowanceResult(code: String, principal: String, origin: String, expiresAt: UInt64) -> Result<Void, KeychainError>
}

/// Everything needed to open an unloaded project in a single Keychain transaction scope.
struct VaultSelectedProjectBundle: Sendable {
	let project: Result<VaultProject?, KeychainError>
	let cliAccess: Result<VaultCliAccess, KeychainError>
	let protection: Result<ProtectionRecord?, KeychainError>
	let bindings: Result<ProjectBindingsRecord?, KeychainError>
}

/// What one listing says about a set of projects.
struct VaultProjectStates: Equatable, Sendable {
	/// Each project's CLI approval as its item claims it.
	let cliAccess: [String: VaultCliAccess]
	/// What each project with companion data allows, for display only.
	let companion: [String: CompanionEngine.Assessment]
	/// Why each project whose interrupted change couldn't be finished is
	/// still interrupted.
	var unfinished: [String: String] = [:]
	/// What resumes finished or undid since the last read, by project.
	var resumed: [String: CompanionEngine.Plan.Notice] = [:]
}

/// What a repair left.
enum CompanionRepairOutcome: Equatable, Sendable {
	/// The project's state after the repair, nil when no newer data is left.
	case repaired(CompanionEngine.Assessment?)
	/// The repair committed, but the state after it couldn't be read.
	case repairedStateUnknown
}

/// What a backup does with projects' newer data, before it reads any values.
struct VaultBackupCompanionNotes: Equatable, Sendable {
	/// Projects whose newer data keeps their values from leaving the Mac.
	/// Sorted by vault ID.
	var excluded: [VaultBackupExclusion] = []
	/// Projects backed up without their newer data, which backups don't
	/// carry yet.
	var withNewerData: Set<String> = []
}

/// What one pass of companion maintenance changed.
struct CompanionMaintenance: Equatable, Sendable {
	/// Companion records deleted because their project is gone.
	let orphanDeletions: Int
	/// Records whose approval was changed to match their values item's.
	let accessFixes: Int
	/// Projects whose shared `protected` marker or `protection` record was
	/// restored from the broker group's authoritative copy after unlock.
	var restoredProtectionProjects: [String] = []
}

extension KeychainServiceProtocol {
	func setAuthenticationContext(_ context: LAContext?) {}
	func readSnapshotDataResult(account: String) -> Result<Data?, KeychainError> {
		readDataResult(account: account)
	}
	func projectStatesResult(vaultIds: [String], consumeResumeNotices: Bool) -> Result<VaultProjectStates, KeychainError> {
		projectStatesResult(vaultIds: vaultIds)
	}
	func takeResumeNotices() -> [String: CompanionEngine.Plan.Notice] { [:] }
	func enableProtectionResult(vaultId: String, record: ProtectionRecord, home: LPMHome) -> Result<ProtectionRecord, KeychainError> {
		.failure(.unexpectedStatus(errSecUnimplemented))
	}
	func disableProtectionResult(vaultId: String) -> Result<Void, KeychainError> {
		.failure(.unexpectedStatus(errSecUnimplemented))
	}
	func protectionRecordResult(vaultId: String) -> Result<ProtectionRecord?, KeychainError> { .success(nil) }
	func brokerBindingsResult(vaultId: String) -> Result<ProjectBindingsRecord?, KeychainError> { .success(nil) }
	func personalOverridePresenceResult(vaultId: String) -> Result<[String: PersonalOverrideKeyPresence], KeychainError> { .success([:]) }
	func protectionAndBrokerStateResult(
		vaultId: String
	) -> (protection: Result<ProtectionRecord?, KeychainError>, bindings: Result<ProjectBindingsRecord?, KeychainError>) {
		(protection: protectionRecordResult(vaultId: vaultId), bindings: brokerBindingsResult(vaultId: vaultId))
	}
	func selectedProjectBundleResult(vaultId: String) -> VaultSelectedProjectBundle {
		let state = protectionAndBrokerStateResult(vaultId: vaultId)
		return VaultSelectedProjectBundle(
			project: getProjectResult(vaultId: vaultId),
			cliAccess: cliAccessResult(vaultId: vaultId),
			protection: state.protection,
			bindings: state.bindings
		)
	}
	func hasBrokeredBindingsResult(vaultId: String) -> Result<Bool, KeychainError> { .success(false) }
	func convertToBrokeredResult(_ request: VaultBrokerConversionRequest) -> Result<VaultBrokerConversionResult, KeychainError> {
		.failure(.unexpectedStatus(errSecUnimplemented))
	}
	func updateBrokeredBindingResult(vaultId: String, binding: ProjectBindingsRecord.BindingRecord) -> Result<ProjectBindingsRecord, KeychainError> {
		.failure(.unexpectedStatus(errSecUnimplemented))
	}
	func replaceBrokeredCredentialResult(
		vaultId: String,
		bindingId: String,
		newSecret: SecretBytes,
		updatedBinding: ProjectBindingsRecord.BindingRecord?
	) -> Result<ProjectBindingsRecord, KeychainError> {
		.failure(.unexpectedStatus(errSecUnimplemented))
	}
	func revealBrokeredCredentialResult(vaultId: String, bindingId: String) -> Result<SecretBytes, KeychainError> {
		.failure(.unexpectedStatus(errSecUnimplemented))
	}
	func removeBrokeredBindingResult(vaultId: String, bindingId: String) -> Result<Void, KeychainError> {
		.failure(.unexpectedStatus(errSecUnimplemented))
	}
	func backupBrokerCredentialsResult(vaultIds: [String]) -> Result<[BackupKeys.BrokerCredential], KeychainError> { .success([]) }
	func preflightCreateRestoredProjectResult(_ project: VaultProject) -> VaultRestoreWriteResult? { nil }
	func preflightMergeRestoredProjectResult(
		vaultId: String,
		expected: [String: [String: String]],
		merged: [String: [String: String]]
	) -> VaultRestoreWriteResult? { nil }
	func restoreProtectedProjectResult(
		vaultId: String,
		backupRawEnvironments: [String: [String: String]],
		finalRawEnvironments: [String: [String: String]],
		payload: VaultProtectedRestorePayload,
		isNewProject: Bool,
		isListedCreate: Bool,
		preflightValues: () -> VaultRestoreWriteResult?,
		writeValues: () -> VaultRestoreWriteResult
	) -> VaultRestoreWriteResult {
		if let preflightFailure = preflightValues() { return preflightFailure }
		return writeValues()
	}
	func writePairingAllowanceResult(code: String, principal: String, origin: String, expiresAt: UInt64) -> Result<Void, KeychainError> {
		.failure(.unexpectedStatus(errSecUnimplemented))
	}
	func cliAccessResults(vaultIds: [String]) -> Result<[String: VaultCliAccess], KeychainError> {
		var values = [String: VaultCliAccess](minimumCapacity: vaultIds.count)
		for id in vaultIds {
			switch cliAccessResult(vaultId: id) {
			case .success(let access): values[id] = access
			case .failure(let error): return .failure(error)
			}
		}
		return .success(values)
	}

	func readableCliAccess(vaultIds: [String]) -> Result<[String: VaultCliAccess], KeychainError> {
		var values = [String: VaultCliAccess](minimumCapacity: vaultIds.count)
		for id in vaultIds {
			if case .success(let access) = cliAccessResult(vaultId: id) { values[id] = access }
		}
		return .success(values)
	}
}

/// How much local history this Mac keeps.
struct VaultHistoryUsage: Equatable, Sendable {
	/// The kinds of record a project's history is made of: its head, its key and its parts.
	static let kinds: Set<String> = ["history-head", "key", "history"]

	let projects: Int
	let records: Int
}

enum VaultCliAccess: Sendable, Equatable {
	case automatic
	case requireApproval

	static let approvalMarker = Data("lpm-cli-access:require-approval:v1".utf8)

	var keychainFlags: SecAccessControlCreateFlags {
		self == .requireApproval ? .userPresence : []
	}
}

/// A vault as a backup reads it.
struct VaultBackupProject: Equatable, Sendable {
	/// A project's name and folder while the sidebar lists it.
	struct Listing: Equatable, Sendable {
		let name: String
		let folder: String
	}

	let vaultId: String
	/// Nil for a project removed from the sidebar, whose name and folder went with it.
	let listing: Listing?
	let environments: [String: [String: String]]
	let cliAccess: VaultCliAccess
	/// Project protection record carried by format v2 backups, if hiding is on.
	var protection: ProtectionRecord? = nil
	/// Project Level-3 bindings carried by format v2 backups, if any.
	var brokerBindings: ProjectBindingsRecord? = nil
	/// True when the project's marker claims `protected` but its policy couldn't be verified.
	var protectionStateUnknown: Bool = false
}

enum VaultRestoreWriteResult: Equatable, Sendable {
	case written(warning: String?)
	/// The project's values changed since the review read them.
	case changedSinceReview
	case failure(KeychainError)
}

struct VaultBackupInventory: Equatable, Sendable {
	/// Sorted by vault ID.
	let projects: [VaultBackupProject]
	/// Items that hold no record of the store's own but whose names LPM
	/// Vault can't use as vault IDs, so no backup can carry them.
	let unusableItems: Int
	/// What the backup does with projects' newer data.
	var companion = VaultBackupCompanionNotes()
}

/// A project a backup leaves out, and why.
struct VaultBackupExclusion: Equatable, Sendable {
	let vaultId: String
	let listing: VaultBackupProject.Listing?
	let reason: String
}

enum VaultProjectKeychainMutation: Sendable {
	case create(VaultProject, source: VaultHistorySource)
	case upsert(VaultProject, source: VaultHistorySource)
	case update(vaultId: String, environments: [String: [String: String]], source: VaultHistorySource)
	/// Renames a listed project, writing only its metadata.
	case rename(vaultId: String, name: String)
	case delete(vaultId: String, deletePayload: Bool)
}

enum KeychainResult: Sendable {
	case success
	case successWithWarning(String)
	case failure(KeychainError)
}

enum KeychainError: LocalizedError, CustomStringConvertible, Equatable, Sendable {
	case encodingFailed
	case itemNotFound
	case accessDenied
	case keychainLocked
	case missingEntitlement
	case duplicateItem
	case unexpectedStatus(OSStatus)
	case dataTooLarge(Int)
	case syncCheckpointCapacity
	case projectDiscoveryCapacity
	case transactionOutcomeIndeterminate
	case companion(CompanionRefusal)
	/// A probe couldn't tell how an item is protected, as while the Mac is locked.
	case keychainUnavailable
	/// An item's approval attributes contradict each other, as an approval
	/// marker without an access control does.
	case contradictoryApproval
	/// Local history refused, with the engine's code, such as
	/// `history.changed_since_review`, and what it said.
	case history(code: String, message: String)
	/// Secret protection or brokered credential engine refused, with its code and message.
	case brokered(code: String, message: String)

	var description: String {
		switch self {
		case .encodingFailed:
			return "Failed to encode secrets as JSON"
		case .itemNotFound:
			return "Keychain item not found"
		case .accessDenied:
			return "Keychain access denied. Open Keychain Access and allow LPM Vault."
		case .keychainLocked:
			return "The Data Protection Keychain is locked. Unlock your login Keychain and retry."
		case .missingEntitlement:
			return
				"This LPM Vault build is not signed for the shared Keychain access group. Install an official build."
		case .duplicateItem:
			return "Keychain item already exists"
		case .unexpectedStatus(let status):
			return "Keychain error: \(status)"
		case .dataTooLarge(let size):
			return "Env project data too large: \(size) bytes (Keychain limit ~100KB)"
		case .syncCheckpointCapacity:
			return "This env project has reached the secure sync-authority history limit."
		case .projectDiscoveryCapacity:
			return "The local env-project discovery store has reached its capacity."
		case .transactionOutcomeIndeterminate:
			return "The Keychain transaction may have committed. Local state must be reloaded before another write."
		case .companion(let refusal):
			return refusal.message
		case .keychainUnavailable:
			return "The Keychain is unavailable, so env approval couldn’t be confirmed. Retry once your Mac is unlocked."
		case .contradictoryApproval:
			return "This env project’s CLI approval settings contradict each other. Choose its CLI approval again to set them."
		case .history(_, let message):
			return message
		case .brokered(_, let message):
			return message
		}
	}

	var errorDescription: String? { description }
}

enum KeychainStoreError: Error, LocalizedError, Equatable, Sendable {
	case status(operation: String, code: OSStatus)
	case concurrentModification
	case integrityValidationFailed
	case projectDiscoveryCapacity
	case dataTooLarge(Int)
	case transactionOutcomeIndeterminate
	/// The app moved to another LPM home, whose relaunch hasn't happened yet.
	case homeRetired
	case companion(CompanionRefusal)
	/// A probe couldn't tell how an item is protected, as while the Mac is locked.
	case keychainUnavailable
	/// An item's approval attributes contradict each other.
	case contradictoryApproval
	/// Secret protection or brokered credential engine refused.
	case brokered(code: String, message: String)

	var errorDescription: String? {
		switch self {
		case .status(_, let code) where code == errSecMissingEntitlement:
			"This LPM build is not signed for the shared Keychain access group. Install an official build."
		case .status(let operation, let code):
			"Keychain \(operation) failed (OSStatus \(code))."
		case .concurrentModification:
			"Keychain values changed during a secure update. Finish other LPM operations and retry."
		case .integrityValidationFailed:
			"Keychain transaction integrity validation failed. Reload local state before another write."
		case .projectDiscoveryCapacity:
			"The local env-project discovery store has reached its capacity."
		case .dataTooLarge(let byteCount):
			"Env project data too large: \(byteCount) bytes (Keychain limit ~100KB)."
		case .transactionOutcomeIndeterminate:
			"The Keychain transaction may have committed and must be recovered before another write."
		case .homeRetired:
			"LPM Vault moved to another LPM home and is relaunching to use it, so nothing was saved here."
		case .companion(let refusal):
			refusal.message
		case .keychainUnavailable:
			"The Keychain is unavailable, so env approval couldn’t be confirmed. Retry once your Mac is unlocked."
		case .contradictoryApproval:
			"An env project’s CLI approval settings contradict each other."
		case .brokered(_, let message):
			message
		}
	}

	var statusCode: OSStatus? {
		if case .status(_, let code) = self { return code }
		return nil
	}
}

protocol KeychainStoreBackend {
	func cliAccess(service: String, account: String) throws -> VaultCliAccess
	func cliAccess(service: String, accounts: [String]) throws -> [String: VaultCliAccess]
	/// Each requested account's policy, or why its metadata can't be read.
	func cliAccessReadings(service: String, accounts: [String]) throws -> [String: Result<VaultCliAccess, KeychainStoreError>]
	func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess
	func write(service: String, account: String, data: Data, access: VaultCliAccess) throws
	func setAuthenticationContext(_ context: LAContext?)
	func read(service: String, account: String) throws -> Data?
	/// `account`'s data with the approval its attributes claim, from one
	/// read; nil when it's absent. Throws `contradictoryApproval` for
	/// attributes that contradict each other.
	func readClaimingAccess(service: String, account: String) throws -> (data: Data, access: VaultCliAccess)?
	/// `account`'s data with its claimed approval reading, from one read;
	/// contradictory approval attributes do not discard the data.
	func readWithAccessReading(
		service: String,
		account: String
	) throws -> (data: Data, access: Result<VaultCliAccess, KeychainStoreError>)?
	func write(service: String, account: String, data: Data) throws
	func add(service: String, account: String, data: Data) throws
	func add(service: String, account: String, data: Data, access: VaultCliAccess) throws
	@discardableResult
	func delete(service: String, account: String) throws -> Bool
	/// Every account of `service` with its CLI access, read from item
	/// attributes alone, so no value is read and no approval asked.
	func accounts(service: String) throws -> [String: VaultCliAccess]
	/// How `account` is protected, found by reading it without letting macOS
	/// ask for approval: an item's attributes can claim a protection its
	/// access control doesn't enforce. `openAccounts` are items any process
	/// in the group reads, which tell a protected item from a Keychain that
	/// isn't available.
	func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome
	/// Every account of `service` with its CLI access, or why its attributes
	/// can't be read, from one attribute listing, so one malformed item
	/// doesn't hide the others; with each item's version when `versions`.
	func listing(service: String, versions: Bool) throws -> KeychainListing
	/// Runs `body` with reads macOS can't ask approval for: an item whose
	/// approval the app's unlock didn't give fails to read instead.
	func withoutApprovalPrompts<T>(_ body: () throws -> T) rethrows -> T
}

enum KeychainProbeOutcome: Equatable, Sendable {
	/// Read without approval.
	case automatic
	/// Readable only with approval.
	case protected
	case absent
	/// The Keychain didn't let the probe tell, as while the Mac is locked.
	case inconclusive
}

/// What changes whenever a Keychain item does. macOS moves an item's
/// modification date, to the microsecond, on every update, its access
/// control included, and gives an item deleted and added again a new
/// persistent reference. A caller can set neither, and only a process the
/// item's approval lets in can update a protected item.
struct KeychainItemVersion: Equatable, Sendable {
	let reference: Data
	let modified: Date
}

/// A service's items from one attribute listing.
struct KeychainListing {
	/// Each account's claimed approval, or why its attributes can't be read.
	var readings: [String: Result<VaultCliAccess, KeychainStoreError>]
	/// Each account's version, for those the listing gave one.
	var versions: [String: KeychainItemVersion] = [:]
}

/// Each item's protection as a probe found it, and the item's version
/// then. A probe of an item whose version hasn't moved would find the same,
/// so the reconcile pass after unlock probes only items that changed. The
/// memory lasts while the app runs and holds no values.
final class KeychainProbeMemory: @unchecked Sendable {
	private struct Found {
		let version: KeychainItemVersion
		let outcome: KeychainProbeOutcome
	}

	private let lock = NSLock()
	private var found: [String: Found] = [:]

	var count: Int { lock.withLock { found.count } }

	/// What a probe found when `account` had `version`, if one did.
	func outcome(of account: String, at version: KeychainItemVersion) -> KeychainProbeOutcome? {
		lock.withLock {
			guard let entry = found[account], entry.version == version else { return nil }
			return entry.outcome
		}
	}

	/// Keeps what a probe found for `account` at `version`, when it could tell.
	func remember(_ outcome: KeychainProbeOutcome, of account: String, at version: KeychainItemVersion) {
		lock.withLock {
			switch outcome {
			case .automatic, .protected: found[account] = Found(version: version, outcome: outcome)
			case .absent, .inconclusive: found[account] = nil
			}
		}
	}

	/// Forgets every account `listed` doesn't have.
	func forget<Value>(allBut listed: [String: Value]) {
		lock.withLock {
			guard found.keys.contains(where: { listed[$0] == nil }) else { return }
			found = found.filter { listed[$0.key] != nil }
		}
	}
}

extension KeychainStoreBackend {
	func readClaimingAccess(service: String, account: String) throws -> (data: Data, access: VaultCliAccess)? {
		guard let data = try read(service: service, account: account) else { return nil }
		return (data, try cliAccess(service: service, account: account))
	}

	func readWithAccessReading(
		service: String,
		account: String
	) throws -> (data: Data, access: Result<VaultCliAccess, KeychainStoreError>)? {
		guard let data = try read(service: service, account: account) else { return nil }
		let access: Result<VaultCliAccess, KeychainStoreError>
		do { access = .success(try cliAccess(service: service, account: account)) }
		catch let error as KeychainStoreError { access = .failure(error) }
		return (data, access)
	}

	func accounts(service: String) throws -> [String: VaultCliAccess] {
		throw KeychainStoreError.status(operation: "list \(service)", code: errSecUnimplemented)
	}
	func cliAccess(service: String, account: String) throws -> VaultCliAccess { .automatic }
	func cliAccess(service: String, accounts: [String]) throws -> [String: VaultCliAccess] {
		var values = [String: VaultCliAccess](minimumCapacity: accounts.count)
		for account in accounts { values[account] = try cliAccess(service: service, account: account) }
		return values
	}
	func cliAccessReadings(service: String, accounts: [String]) throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
		var readings = [String: Result<VaultCliAccess, KeychainStoreError>](minimumCapacity: accounts.count)
		for account in accounts {
			do { readings[account] = .success(try cliAccess(service: service, account: account)) }
			catch let error as KeychainStoreError { readings[account] = .failure(error) }
		}
		return readings
	}
	func setAuthenticationContext(_ context: LAContext?) {}
	func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess {
		throw KeychainStoreError.status(operation: "change CLI approval", code: errSecUnimplemented)
	}
	func listing(service: String, versions: Bool) throws -> KeychainListing {
		KeychainListing(readings: try accounts(service: service).mapValues { .success($0) })
	}
	func withoutApprovalPrompts<T>(_ body: () throws -> T) rethrows -> T { try body() }

	/// A store without access controls enforces what its items claim.
	func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome {
		do {
			guard try read(service: service, account: account) != nil else { return .absent }
			return try cliAccess(service: service, account: account) == .requireApproval ? .protected : .automatic
		} catch {
			return .inconclusive
		}
	}
	func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		guard access == .automatic else {
			throw KeychainStoreError.status(operation: "preserve CLI approval", code: errSecUnimplemented)
		}
		try write(service: service, account: account, data: data)
	}
	func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		guard access == .automatic else {
			throw KeychainStoreError.status(operation: "add approved env", code: errSecUnimplemented)
		}
		try add(service: service, account: account, data: data)
	}
}

final class KeychainAuthenticationContext: @unchecked Sendable {
	private let lock = NSLock()
	private var stored: LAContext?
	/// Whether `stored` is the context an unlock evaluated, which answers
	/// for approval without asking; one made here hasn't been.
	private var storedIsAuthenticated = false
	private var promptRefusals = 0
	/// The unlock's context that refused prompts only for a search, which
	/// can ask again when the search's reads are over.
	private var refusingForSearch: LAContext?

	/// The context reads use. While prompts are refused, a context no unlock
	/// evaluated is replaced by one that can't ask, which isn't kept; the
	/// unlock's still answers for the approval it holds, without asking for more.
	func current() -> LAContext {
		lock.withLock {
			if promptRefusals > 0 {
				guard storedIsAuthenticated, let stored else {
					let context = LAContext()
					context.interactionNotAllowed = true
					return context
				}
				if !stored.interactionNotAllowed {
					stored.interactionNotAllowed = true
					refusingForSearch = stored
				}
				return stored
			}
			if let stored { return stored }
			let context = LAContext()
			context.localizedFallbackTitle = "Use Password"
			stored = context
			return context
		}
	}

	func replace(with context: LAContext?) {
		let previous = lock.withLock {
			let previous = stored
			stored = context
			storedIsAuthenticated = context != nil
			return previous
		}
		if previous !== context { previous?.invalidate() }
	}

	/// Runs `body` with reads that fail rather than ask for approval the
	/// unlock didn't give. Callers hold the transaction lock, which every
	/// read of the store takes, so no other read sees the refusal.
	func withoutPrompts<T>(_ body: () throws -> T) rethrows -> T {
		lock.withLock { promptRefusals += 1 }
		defer {
			lock.withLock {
				promptRefusals -= 1
				if promptRefusals == 0, let context = refusingForSearch {
					context.interactionNotAllowed = false
					refusingForSearch = nil
				}
			}
		}
		return try body()
	}
}

struct SecurityKeychainStoreBackend: KeychainStoreBackend, LPMHomeKeychain {
	private let authentication: KeychainAuthenticationContext

	init(authentication: KeychainAuthenticationContext = KeychainAuthenticationContext()) {
		self.authentication = authentication
	}

	func setAuthenticationContext(_ context: LAContext?) {
		authentication.replace(with: context)
	}

	func withoutApprovalPrompts<T>(_ body: () throws -> T) rethrows -> T {
		try authentication.withoutPrompts(body)
	}

	static func approvalAttributes(_ access: VaultCliAccess) throws -> [String: Any] {
		var error: Unmanaged<CFError>?
		guard let control = SecAccessControlCreateWithFlags(
			nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, access.keychainFlags, &error
		) else {
			_ = error?.takeRetainedValue()
			throw KeychainStoreError.status(operation: "create CLI approval", code: errSecParam)
		}
		return [
			kSecAttrAccessControl as String: control,
			kSecAttrGeneric as String: access == .requireApproval ? VaultCliAccess.approvalMarker : Data(),
		]
	}

	/// An item's CLI approval as its attributes claim it: the approval marker
	/// with an access control, or no marker, or the empty one approval-off
	/// items carry, in the one accessibility class LPM writes. Anything else
	/// contradicts itself, as the CLI judges it.
	static func cliAccess(attributes: [String: Any]) throws -> VaultCliAccess {
		if let accessible = attributes[kSecAttrAccessible as String] {
			guard let accessible = accessible as? String,
				accessible == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
			else { throw KeychainStoreError.contradictoryApproval }
		}
		guard let value = attributes[kSecAttrGeneric as String] else { return .automatic }
		guard let marker = value as? Data else { throw KeychainStoreError.contradictoryApproval }
		if marker.isEmpty { return .automatic }
		guard marker == VaultCliAccess.approvalMarker,
			let control = attributes[kSecAttrAccessControl as String],
			CFGetTypeID(control as CFTypeRef) == SecAccessControlGetTypeID()
		else { throw KeychainStoreError.contradictoryApproval }
		return .requireApproval
	}

	func cliAccess(service: String, account: String) throws -> VaultCliAccess {
		var query = Self.identityQuery(service: service, account: account)
		query[kSecReturnAttributes as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne
		query[kSecUseAuthenticationContext as String] = authentication.current()
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return .automatic }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "read CLI approval", code: status)
		}
		guard let attributes = result as? [String: Any] else {
			throw KeychainStoreError.integrityValidationFailed
		}
		return try Self.cliAccess(attributes: attributes)
	}

	func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess {
		var query = Self.identityQuery(service: service, account: account)
		let attributes = try Self.approvalAttributes(access)
		let saved = try authentication.withoutPrompts {
			query[kSecUseAuthenticationContext as String] = authentication.current()
			let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
			guard status == errSecSuccess else {
				throw KeychainStoreError.status(operation: "change CLI approval", code: status)
			}
			return try cliAccess(service: service, account: account)
		}
		guard saved == access else {
			throw KeychainStoreError.integrityValidationFailed
		}
		return saved
	}

	func cliAccess(service: String, accounts: [String]) throws -> [String: VaultCliAccess] {
		guard !accounts.isEmpty else { return [:] }
		var query = Self.scopedQuery(service: service)
		query[kSecReturnAttributes as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitAll
		query[kSecUseAuthenticationContext as String] = authentication.current()
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return [:] }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "read project CLI approval", code: status)
		}
		guard let records = result as? [[String: Any]] else {
			throw KeychainStoreError.integrityValidationFailed
		}
		return try Self.cliAccess(accounts: accounts, records: records)
	}

	func cliAccessReadings(service: String, accounts: [String]) throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
		guard !accounts.isEmpty else { return [:] }
		var query = Self.scopedQuery(service: service)
		query[kSecReturnAttributes as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitAll
		query[kSecUseAuthenticationContext as String] = authentication.current()
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return [:] }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "read project CLI approval", code: status)
		}
		guard let records = result as? [[String: Any]] else {
			throw KeychainStoreError.integrityValidationFailed
		}
		return Self.cliAccessReadings(accounts: accounts, records: records)
	}

	static func cliAccess(accounts: [String], records: [[String: Any]]) throws -> [String: VaultCliAccess] {
		try cliAccessReadings(accounts: accounts, records: records).mapValues { try $0.get() }
	}

	/// Each requested account's policy among `records`. An account whose
	/// metadata is malformed, or that two records claim, can't be read; the
	/// others still can.
	static func cliAccessReadings(accounts: [String], records: [[String: Any]]) -> [String: Result<VaultCliAccess, KeychainStoreError>] {
		let requested = Set(accounts)
		var readings = [String: Result<VaultCliAccess, KeychainStoreError>](minimumCapacity: requested.count)
		for attributes in records {
			guard let account = attributes[kSecAttrAccount as String] as? String,
				requested.contains(account)
			else { continue }
			guard readings[account] == nil else {
				readings[account] = .failure(.integrityValidationFailed)
				continue
			}
			do { readings[account] = .success(try cliAccess(attributes: attributes)) }
			catch { readings[account] = .failure(.contradictoryApproval) }
		}
		return readings
	}

	func listing(service: String, versions: Bool) throws -> KeychainListing {
		var query = Self.scopedQuery(service: service)
		query[kSecReturnAttributes as String] = true
		if versions { query[kSecReturnPersistentRef as String] = true }
		query[kSecMatchLimit as String] = kSecMatchLimitAll
		query[kSecUseAuthenticationContext as String] = authentication.current()
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return KeychainListing(readings: [:]) }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "list \(service)", code: status)
		}
		guard let records = result as? [[String: Any]] else {
			throw KeychainStoreError.integrityValidationFailed
		}
		return try Self.listing(records: records)
	}

	/// Each listed item's claimed approval and version. Two items that claim
	/// one account can't be read, and neither has a version.
	static func listing(records: [[String: Any]]) throws -> KeychainListing {
		var listing = KeychainListing(readings: .init(minimumCapacity: records.count), versions: .init(minimumCapacity: records.count))
		for attributes in records {
			guard let account = attributes[kSecAttrAccount as String] as? String else {
				throw KeychainStoreError.integrityValidationFailed
			}
			guard listing.readings[account] == nil else {
				listing.readings[account] = .failure(.integrityValidationFailed)
				listing.versions[account] = nil
				continue
			}
			do { listing.readings[account] = .success(try cliAccess(attributes: attributes)) }
			catch { listing.readings[account] = .failure(.contradictoryApproval) }
			if let reference = attributes[kSecValuePersistentRef as String] as? Data,
				let modified = attributes[kSecAttrModificationDate as String] as? Date
			{
				listing.versions[account] = KeychainItemVersion(reference: reference, modified: modified)
			}
		}
		return listing
	}

	/// Every account of `service` in the shared group with its CLI access, read
	/// from item attributes alone, so no value is read and no approval asked.
	func accounts(service: String) throws -> [String: VaultCliAccess] {
		var query = Self.scopedQuery(service: service)
		query[kSecReturnAttributes as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitAll
		query[kSecUseAuthenticationContext as String] = authentication.current()
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return [:] }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "list \(service)", code: status)
		}
		guard let records = result as? [[String: Any]] else {
			throw KeychainStoreError.integrityValidationFailed
		}
		var accounts = [String: VaultCliAccess](minimumCapacity: records.count)
		for attributes in records {
			guard let account = attributes[kSecAttrAccount as String] as? String, accounts[account] == nil else {
				throw KeychainStoreError.integrityValidationFailed
			}
			accounts[account] = try Self.cliAccess(attributes: attributes)
		}
		return accounts
	}

	/// Reads with a context of its own that may never ask for approval or
	/// reuse one, so neither the app's unlock nor the CLI's approval can
	/// answer for the item. macOS also refuses interaction while the Data
	/// Protection Keychain is unavailable, so a refusal counts as protection
	/// only when an open item reads with the same context.
	func probe(service: String, account: String, openAccounts: [String]) -> KeychainProbeOutcome {
		let context = LAContext()
		context.interactionNotAllowed = true
		context.touchIDAuthenticationAllowableReuseDuration = 0
		defer { context.invalidate() }
		func status(of account: String) -> OSStatus {
			var query = Self.identityQuery(service: service, account: account)
			query[kSecUseAuthenticationContext as String] = context
			query[kSecReturnData as String] = true
			query[kSecMatchLimit as String] = kSecMatchLimitOne
			var result: AnyObject?
			return SecItemCopyMatching(query as CFDictionary, &result)
		}
		switch status(of: account) {
		case errSecSuccess: return .automatic
		case errSecItemNotFound: return .absent
		case errSecInteractionNotAllowed:
			for open in openAccounts {
				switch status(of: open) {
				case errSecSuccess: return .protected
				case errSecItemNotFound: continue
				default: return .inconclusive
				}
			}
			return .inconclusive
		default: return .inconclusive
		}
	}

	private static func scopedQuery(service: String) -> [String: Any] {
		[
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccessGroup as String: VaultConstants.keychainAccessGroup,
			kSecUseDataProtectionKeychain as String: true,
		]
	}

	static func identityQuery(
		service: String,
		account: String
	) -> [String: Any] {
		var query = scopedQuery(service: service)
		query[kSecAttrAccount as String] = account
		return query
	}

	func read(service: String, account: String) throws -> Data? {
		var query = Self.identityQuery(service: service, account: account)
		query[kSecUseAuthenticationContext as String] = authentication.current()
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne

		var result: AnyObject?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "read", code: status)
		}
		guard let data = result as? Data else {
			throw KeychainStoreError.status(operation: "read", code: errSecInternalComponent)
		}
		return data
	}

	func readClaimingAccess(service: String, account: String) throws -> (data: Data, access: VaultCliAccess)? {
		guard let read = try readWithAccessReading(service: service, account: account) else { return nil }
		return (read.data, try read.access.get())
	}

	func readWithAccessReading(
		service: String,
		account: String
	) throws -> (data: Data, access: Result<VaultCliAccess, KeychainStoreError>)? {
		var query = Self.identityQuery(service: service, account: account)
		query[kSecUseAuthenticationContext as String] = authentication.current()
		query[kSecReturnData as String] = true
		query[kSecReturnAttributes as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne

		var result: AnyObject?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "read", code: status)
		}
		guard let attributes = result as? [String: Any], let data = attributes[kSecValueData as String] as? Data else {
			throw KeychainStoreError.status(operation: "read", code: errSecInternalComponent)
		}
		let access: Result<VaultCliAccess, KeychainStoreError>
		do { access = .success(try Self.cliAccess(attributes: attributes)) }
		catch let error as KeychainStoreError { access = .failure(error) }
		return (data, access)
	}

	func write(
		service: String,
		account: String,
		data: Data
	) throws {
		var query = Self.identityQuery(service: service, account: account)
		query[kSecUseAuthenticationContext as String] = authentication.current()
		let attributes: [String: Any] = [kSecValueData as String: data]
		let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
		if updateStatus == errSecSuccess { return }
		guard updateStatus == errSecItemNotFound else {
			throw KeychainStoreError.status(operation: "write", code: updateStatus)
	}
		do {
			try add(service: service, account: account, data: data)
		} catch KeychainStoreError.status(_, errSecDuplicateItem) {
			let retryStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
			guard retryStatus == errSecSuccess else {
				throw KeychainStoreError.status(operation: "write", code: retryStatus)
			}
		}
	}

	func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		guard access == .requireApproval else {
			try write(service: service, account: account, data: data)
			return
		}
		var query = Self.identityQuery(service: service, account: account)
		query[kSecUseAuthenticationContext as String] = authentication.current()
		var attributes = try Self.approvalAttributes(access)
		attributes[kSecValueData as String] = data
		let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
		if status == errSecSuccess { return }
		guard status == errSecItemNotFound else {
			throw KeychainStoreError.status(operation: "write approved env", code: status)
		}
		var add = Self.identityQuery(service: service, account: account)
		add.merge(attributes) { _, replacement in replacement }
		let addStatus = SecItemAdd(add as CFDictionary, nil)
		guard addStatus == errSecSuccess else {
			throw KeychainStoreError.status(operation: "add approved env", code: addStatus)
		}
	}
	func add(
		service: String,
		account: String,
		data: Data
	) throws {
		var query = Self.identityQuery(service: service, account: account)
		query[kSecValueData as String] = data
		query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
		let status = SecItemAdd(query as CFDictionary, nil)
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "add", code: status)
		}
	}

	func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		guard access == .requireApproval else {
			try add(service: service, account: account, data: data)
			return
		}
		var query = Self.identityQuery(service: service, account: account)
		query[kSecValueData as String] = data
		let attributes = try Self.approvalAttributes(access)
		query.merge(attributes) { _, replacement in replacement }
		let status = SecItemAdd(query as CFDictionary, nil)
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "add approved env", code: status)
		}
	}

	func delete(
		service: String,
		account: String
	) throws -> Bool {
		let query = Self.identityQuery(service: service, account: account)
		let status = SecItemDelete(query as CFDictionary)
		if status == errSecItemNotFound { return false }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "delete", code: status)
		}
		return true
	}
}

struct VaultKeychainMutation: Sendable {
	let account: String
	let data: Data?
	fileprivate let liveValidation: VaultKeychainLiveValidation?

	static func write(account: String, data: Data) -> Self {
		Self(account: account, data: data, liveValidation: nil)
	}

	fileprivate static func write(
		account: String,
		preparedProjectPayload: PreparedProjectPayload
	) -> Self {
		Self(
			account: account,
			data: preparedProjectPayload.data,
			liveValidation: .projectPayload
		)
	}

	static func delete(account: String) -> Self {
		Self(account: account, data: nil, liveValidation: nil)
	}
}

private enum VaultKeychainLiveValidation: Equatable, Sendable {
	case projectPayload
}

struct VaultKeychainPerformanceSnapshot: Sendable {
	let projectPayloadParseCount: Int
	let projectPayloadHashCount: Int
	let livePayloadReuseCount: Int
	/// Account names asked of the engine to tell companion accounts apart.
	let companionDescriptionCount: Int
	let markerReadCount: Int
	/// Marker account names asked of the engine.
	let markerAccountNameCount: Int
}

final class VaultKeychainPerformanceCounters: @unchecked Sendable {
	private let lock = NSLock()
	private var projectPayloadParses = 0
	private var projectPayloadHashes = 0
	private var livePayloadReuses = 0
	private var companionDescriptions = 0
	private var markerReads = 0
	private var markerAccountNames = 0

	var snapshot: VaultKeychainPerformanceSnapshot {
		lock.withLock {
			VaultKeychainPerformanceSnapshot(
				projectPayloadParseCount: projectPayloadParses,
				projectPayloadHashCount: projectPayloadHashes,
				livePayloadReuseCount: livePayloadReuses,
				companionDescriptionCount: companionDescriptions,
				markerReadCount: markerReads,
				markerAccountNameCount: markerAccountNames
			)
		}
	}

	fileprivate func recordProjectPayloadParse() {
		lock.withLock { projectPayloadParses += 1 }
	}

	fileprivate func recordProjectPayloadHash() {
		lock.withLock { projectPayloadHashes += 1 }
	}

	fileprivate func recordLivePayloadReuse() {
		lock.withLock { livePayloadReuses += 1 }
	}

	fileprivate func recordCompanionDescriptions(_ count: Int) {
		lock.withLock { companionDescriptions += count }
	}

	fileprivate func recordMarkerRead() {
		lock.withLock { markerReads += 1 }
	}

	fileprivate func recordMarkerAccountName() {
		lock.withLock { markerAccountNames += 1 }
	}
}

private enum VaultTransactionState: String, Codable {
	case preparing
	case committed
}

private enum VaultTransactionRecovery {
	case none
	case discardedPreparing
	case rolledForwardCommitted
}

private struct VaultTransactionJournal: Codable, Equatable {
	let schemaVersion: Int
	let transactionId: String
	var state: VaultTransactionState
	let operations: [VaultTransactionJournalOperation]
}

private struct VaultTransactionJournalOperation: Codable, Equatable {
	let action: String
	let targetAccount: String
	let stagedAccount: String?
	let operationSha256: String
}

struct StrictJSONKeyValidator {
	struct ValidationProfile {
		let materializedStringCount: Int
		let copiedInputByteCount: Int
	}

	private static let maximumNestingDepth = 128
	private static let trueLiteral: [UInt8] = [0x74, 0x72, 0x75, 0x65]
	private static let falseLiteral: [UInt8] = [0x66, 0x61, 0x6C, 0x73, 0x65]
	private static let nullLiteral: [UInt8] = [0x6E, 0x75, 0x6C, 0x6C]
	private let bytes: UnsafeBufferPointer<UInt8>
	private var index = 0
	private var materializedStringCount = 0

	static func validate(_ data: Data) throws {
		_ = try validationProfile(data)
	}

	static func validationProfile(_ data: Data) throws -> ValidationProfile {
		try data.withUnsafeBytes { rawBytes in
			var parser = Self(bytes: rawBytes.bindMemory(to: UInt8.self))
			try parser.parseValue(depth: 0)
			parser.skipWhitespace()
			guard parser.index == parser.bytes.count else {
				throw KeychainStoreError.integrityValidationFailed
			}
			return ValidationProfile(
				materializedStringCount: parser.materializedStringCount,
				copiedInputByteCount: 0
			)
		}
	}

	private mutating func parseValue(depth: Int) throws {
		skipWhitespace()
		guard let byte = current else {
			throw KeychainStoreError.integrityValidationFailed
		}
		switch byte {
		case 0x7B:
			guard depth < Self.maximumNestingDepth else {
				throw KeychainStoreError.integrityValidationFailed
			}
			try parseObject(depth: depth)
		case 0x5B:
			guard depth < Self.maximumNestingDepth else {
				throw KeychainStoreError.integrityValidationFailed
			}
			try parseArray(depth: depth)
		case 0x22:
			_ = try parseString(materialize: false)
		case 0x74:
			try consumeLiteral(Self.trueLiteral)
		case 0x66:
			try consumeLiteral(Self.falseLiteral)
		case 0x6E:
			try consumeLiteral(Self.nullLiteral)
		case 0x2D, 0x30...0x39:
			try parseNumber()
		default:
			throw KeychainStoreError.integrityValidationFailed
		}
	}

	private mutating func parseObject(depth: Int) throws {
		try consume(0x7B)
		skipWhitespace()
		if consumeIfPresent(0x7D) { return }
		var keys: Set<String> = []
		while true {
			skipWhitespace()
			guard let key = try parseString(materialize: true) else {
				throw KeychainStoreError.integrityValidationFailed
			}
			guard keys.insert(key).inserted else {
				throw KeychainStoreError.integrityValidationFailed
			}
			skipWhitespace()
			try consume(0x3A)
			try parseValue(depth: depth + 1)
			skipWhitespace()
			if consumeIfPresent(0x7D) { return }
			try consume(0x2C)
		}
	}

	private mutating func parseArray(depth: Int) throws {
		try consume(0x5B)
		skipWhitespace()
		if consumeIfPresent(0x5D) { return }
		while true {
			try parseValue(depth: depth + 1)
			skipWhitespace()
			if consumeIfPresent(0x5D) { return }
			try consume(0x2C)
		}
	}

	private mutating func parseString(materialize: Bool) throws -> String? {
		try consume(0x22)
		var decoded = ""
		while let byte = current {
			switch byte {
			case 0x22:
				index += 1
				if materialize {
					materializedStringCount += 1
					return decoded
				}
				return nil
			case 0x5C:
				index += 1
				guard let escape = current else {
					throw KeychainStoreError.integrityValidationFailed
				}
				index += 1
				let scalar: UnicodeScalar
				if escape == 0x75 {
					scalar = try parseEscapedUnicodeScalar()
				} else {
					guard let escapedScalar = Self.escapedScalar(for: escape) else {
						throw KeychainStoreError.integrityValidationFailed
					}
					scalar = escapedScalar
				}
				if materialize { decoded.unicodeScalars.append(scalar) }
			case 0x00...0x1F:
				throw KeychainStoreError.integrityValidationFailed
			case 0x20...0x7F:
				index += 1
				if materialize, let scalar = UnicodeScalar(Int(byte)) {
					decoded.unicodeScalars.append(scalar)
				}
			default:
				let scalar = try consumeUTF8Scalar()
				if materialize { decoded.unicodeScalars.append(scalar) }
			}
		}
		throw KeychainStoreError.integrityValidationFailed
	}

	private mutating func parseEscapedUnicodeScalar() throws -> UnicodeScalar {
		let first = try consumeHexQuad()
		let value: UInt32
		if (0xD800...0xDBFF).contains(first) {
			guard consumeIfPresent(0x5C), consumeIfPresent(0x75) else {
				throw KeychainStoreError.integrityValidationFailed
			}
			let second = try consumeHexQuad()
			guard (0xDC00...0xDFFF).contains(second) else {
				throw KeychainStoreError.integrityValidationFailed
			}
			value = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
		} else {
			guard !(0xDC00...0xDFFF).contains(first) else {
				throw KeychainStoreError.integrityValidationFailed
			}
			value = first
		}
		guard let scalar = UnicodeScalar(value) else {
			throw KeychainStoreError.integrityValidationFailed
		}
		return scalar
	}

	private mutating func consumeHexQuad() throws -> UInt32 {
		guard index + 4 <= bytes.count else {
			throw KeychainStoreError.integrityValidationFailed
		}
		var value: UInt32 = 0
		for _ in 0..<4 {
			guard let nibble = Self.hexValue(bytes[index]) else {
				throw KeychainStoreError.integrityValidationFailed
			}
			value = value << 4 | UInt32(nibble)
			index += 1
		}
		return value
	}

	private mutating func consumeUTF8Scalar() throws -> UnicodeScalar {
		let first = bytes[index]
		let length: Int
		let minimum: UInt32
		var value: UInt32
		switch first {
		case 0xC2...0xDF:
			length = 2
			minimum = 0x80
			value = UInt32(first & 0x1F)
		case 0xE0...0xEF:
			length = 3
			minimum = 0x800
			value = UInt32(first & 0x0F)
		case 0xF0...0xF4:
			length = 4
			minimum = 0x10000
			value = UInt32(first & 0x07)
		default:
			throw KeychainStoreError.integrityValidationFailed
		}
		guard index + length <= bytes.count else {
			throw KeychainStoreError.integrityValidationFailed
		}
		for offset in 1..<length {
			let continuation = bytes[index + offset]
			guard (0x80...0xBF).contains(continuation) else {
				throw KeychainStoreError.integrityValidationFailed
			}
			value = value << 6 | UInt32(continuation & 0x3F)
		}
		guard value >= minimum,
			value <= 0x10FFFF,
			!(0xD800...0xDFFF).contains(value),
			let scalar = UnicodeScalar(value)
		else {
			throw KeychainStoreError.integrityValidationFailed
		}
		index += length
		return scalar
	}

	private static func escapedScalar(for byte: UInt8) -> UnicodeScalar? {
		let value: UInt32? = switch byte {
		case 0x22: 0x22
		case 0x5C: 0x5C
		case 0x2F: 0x2F
		case 0x62: 0x08
		case 0x66: 0x0C
		case 0x6E: 0x0A
		case 0x72: 0x0D
		case 0x74: 0x09
		default: nil
		}
		return value.flatMap(UnicodeScalar.init)
	}

	private mutating func parseNumber() throws {
		_ = consumeIfPresent(0x2D)
		guard let first = current else {
			throw KeychainStoreError.integrityValidationFailed
		}
		if first == 0x30 {
			index += 1
			if current.map(Self.isDigit) == true {
				throw KeychainStoreError.integrityValidationFailed
			}
		} else {
			guard (0x31...0x39).contains(first) else {
				throw KeychainStoreError.integrityValidationFailed
			}
			consumeDigits()
		}
		if consumeIfPresent(0x2E) {
			guard current.map(Self.isDigit) == true else {
				throw KeychainStoreError.integrityValidationFailed
			}
			consumeDigits()
		}
		if current == 0x65 || current == 0x45 {
			index += 1
			if current == 0x2B || current == 0x2D { index += 1 }
			guard current.map(Self.isDigit) == true else {
				throw KeychainStoreError.integrityValidationFailed
			}
			consumeDigits()
		}
	}

	private mutating func consumeDigits() {
		while current.map(Self.isDigit) == true { index += 1 }
	}

	private mutating func consumeLiteral(_ literal: [UInt8]) throws {
		guard index + literal.count <= bytes.count,
			bytes[index..<(index + literal.count)].elementsEqual(literal)
		else { throw KeychainStoreError.integrityValidationFailed }
		index += literal.count
	}

	private mutating func consume(_ expected: UInt8) throws {
		guard consumeIfPresent(expected) else {
			throw KeychainStoreError.integrityValidationFailed
		}
	}

	private mutating func consumeIfPresent(_ expected: UInt8) -> Bool {
		guard current == expected else { return false }
		index += 1
		return true
	}

	private mutating func skipWhitespace() {
		while let byte = current {
			switch byte {
			case 0x20, 0x09, 0x0A, 0x0D: index += 1
			default: return
			}
		}
	}

	private var current: UInt8? {
		index < bytes.count ? bytes[index] : nil
	}

	private static func isDigit(_ byte: UInt8) -> Bool {
		(0x30...0x39).contains(byte)
	}

	private static func hexValue(_ byte: UInt8) -> UInt8? {
		switch byte {
		case 0x30...0x39: byte - 0x30
		case 0x41...0x46: byte - 0x41 + 10
		case 0x61...0x66: byte - 0x61 + 10
		default: nil
		}
	}
}

final class SharedKeychainStore: @unchecked Sendable {
	private static let transactionMarkerAccount = "__vault_transaction_v3__"
	private static let transactionStagePrefix = "__vault_transaction_stage_v3__:"
	private static let transactionSchemaVersion = 3
	private static let maximumTransactionOperations = 32
	private static let maximumTransactionMarkerBytes = 64 * 1024
	private static let maximumTransactionValueBytes = 100 * 1024
	private static let operationDigestDomain = Data("lpm-vault-transaction-operation\0".utf8)
	private static let lowercaseHex = Array("0123456789abcdef".utf8)

	private let service: String
	private let backend: any KeychainStoreBackend
	let brokerStore: BrokerKeychainStore?
	private let performanceCounters: VaultKeychainPerformanceCounters?
	private let resumeNotices = CompanionResumeNotices()
	private let probeMemory = KeychainProbeMemory()
	private let historyOutcomes = HistoryOutcomes()
	private let historySwitch = NSLock()
	nonisolated(unsafe) private var historyEnabled = true
	var accountsWrittenDuringAdd: Set<String> = []
	var activeRestorePreExistingAccounts: Set<String>?
	var accountsCreatedDuringRestore: Set<String> = []
	var accountsModifiedDuringRestore: Set<String> = []
	private(set) var lastTransactionCommitWasVerified = false

	private static func isExcludedFromRestoreCreationTracking(_ account: String) -> Bool {
		account == transactionMarkerAccount
			|| account.hasPrefix(transactionStagePrefix)
			|| account == VaultKeychainRecordContract.projectIndexMarkerAccount
			|| account.hasPrefix(VaultKeychainRecordContract.projectDiscoveryPrefix)
			|| account.hasPrefix(VaultKeychainRecordContract.projectMetadataPrefix)
	}

	func recordRestoreBackendWriteUnlocked(account: String, existedBeforeWrite: Bool) {
		guard activeRestorePreExistingAccounts != nil,
			!Self.isExcludedFromRestoreCreationTracking(account)
		else { return }
		if !existedBeforeWrite {
			accountsCreatedDuringRestore.insert(account)
		} else {
			accountsModifiedDuringRestore.insert(account)
		}
	}

	func recordRestoreBackendDeleteUnlocked(account: String) {
		accountsCreatedDuringRestore.remove(account)
	}

	/// Whether values writes are recorded in local history. Tests turn it off
	/// to seed values as a client without history would.
	var recordsHistory: Bool {
		get { historySwitch.withLock { historyEnabled } }
		set { historySwitch.withLock { historyEnabled = newValue } }
	}

	init(
		service: String,
		backend: any KeychainStoreBackend = SecurityKeychainStoreBackend(),
		brokerStore: BrokerKeychainStore? = nil,
		performanceCounters: VaultKeychainPerformanceCounters? = nil
	) {
		self.service = service
		self.backend = backend
		self.brokerStore = brokerStore
		self.performanceCounters = performanceCounters
	}

	/// Commits `mutations` as one journal transaction. A transaction that
	/// writes a project's values names what changed them, `history`, which
	/// the lock scope records when it ends; one that doesn't passes nil.
	func applyVaultTransaction(
		_ mutations: [VaultKeychainMutation],
		history source: VaultHistorySource?,
		allowOmittedHistoryForBrokerPurge: Bool = false
	) throws {
		try VaultKeychainTransactionLock.withLock {
			let valuesWrites = mutations.filter { EnvValidation.isSafeVaultId($0.account) && $0.data != nil }
			precondition(
				valuesWrites.isEmpty || source != nil || VaultKeychainTransactionLock.isFlushingHistory || allowOmittedHistoryForBrokerPurge,
				"A values write must name its history source"
			)
			if let source {
				for mutation in valuesWrites {
					trackHistoryBeforeUnlocked(vaultId: mutation.account, source: source)
				}
			}
			try applyVaultTransactionUnlocked(mutations)
			if source != nil {
				for mutation in valuesWrites {
					historyScope.projects[mutation.account]?.after = mutation.data
				}
			}
			for mutation in mutations where mutation.data == nil && EnvValidation.isSafeVaultId(mutation.account) {
				historyScope.projects[mutation.account] = nil
			}
		}
	}

	/// Notes `data`, the values `vaultId` holds now as its caller just read
	/// them, as what this scope replaces, unless it saw them first.
	func noteHistoryBefore(vaultId: String, data: Data?, source: VaultHistorySource) {
		precondition(VaultKeychainTransactionLock.isHeld)
		guard historyScope.projects[vaultId] == nil else { return }
		historyScope.projects[vaultId] = .init(before: data ?? Self.emptyPayload, after: nil, source: source)
		historyScope.order.append(vaultId)
	}

	/// Notes `data` as what `vaultId` holds after a write outside a
	/// transaction, which the scope records like any other.
	func noteHistoryAfter(vaultId: String, data: Data) {
		precondition(VaultKeychainTransactionLock.isHeld)
		historyScope.projects[vaultId]?.after = data
	}

	func clearHistoryScopeUnlocked(vaultId: String) {
		precondition(VaultKeychainTransactionLock.isHeld)
		historyScope.projects[vaultId] = nil
	}

	/// What history made of each project's last change since the last call.
	func takeHistoryOutcomes() -> [String: VaultHistoryOutcome] {
		historyOutcomes.take()
	}

	/// A project without a values item, as history compares it.
	private static let emptyPayload = Data(#"{"environments":{}}"#.utf8)

	private var historyScope: HistoryScope {
		VaultKeychainTransactionLock.historyScope(self) { [weak self] scope in
			self?.recordHistoryUnlocked(scope)
		}
	}

	private func trackHistoryBeforeUnlocked(vaultId: String, source: VaultHistorySource) {
		guard historyScope.projects[vaultId] == nil else { return }
		var project = HistoryScope.Project(before: nil, after: nil, source: source)
		do {
			project.before = try backend.read(service: service, account: vaultId) ?? Self.emptyPayload
		} catch {
			project.unreadableBefore = error.localizedDescription
		}
		historyScope.projects[vaultId] = project
		historyScope.order.append(vaultId)
	}

	private func recordHistoryUnlocked(_ scope: HistoryScope) {
		guard recordsHistory else { return }
		for vaultId in scope.order {
			guard let project = scope.projects[vaultId], project.after != nil else { continue }
			let outcome = HistoryRecorder.record(
				self, vaultId: vaultId, before: project.before, after: project.after,
				unreadableBefore: project.unreadableBefore, source: project.source)
			if outcome != .nothing {
				historyOutcomes.record(outcome, for: vaultId)
			}
		}
	}

	private func applyVaultTransactionUnlocked(_ mutations: [VaultKeychainMutation]) throws {
		try VaultKeychainTransactionLock.withLock {
			lastTransactionCommitWasVerified = false
			try ensureRecoveredUnlocked()
			guard !mutations.isEmpty,
				mutations.count <= Self.maximumTransactionOperations,
				Set(mutations.map(\.account)).count == mutations.count
			else { throw KeychainStoreError.concurrentModification }

			let companion = try companionTargetsUnlocked(mutations.map(\.account))
			if !companion.isEmpty {
				try checkCompanionTransactionUnlocked(
					mutations.map { (account: $0.account, data: $0.data) }, companion: companion)
			}
			let stageAccess = try followsValuesStageAccessUnlocked(mutations, companion: companion)

			let transactionId = UUID().uuidString.lowercased()
			let operations = try mutations.enumerated().map { index, mutation in
				try validateTransactionTarget(
					account: mutation.account,
					data: mutation.data,
					liveValidation: mutation.liveValidation
				)
				if let data = mutation.data {
					return VaultTransactionJournalOperation(
						action: "write",
						targetAccount: mutation.account,
						stagedAccount: transactionStageAccount(
							transactionId: transactionId, index: index),
						operationSha256: operationSha256(
							action: "write", targetAccount: mutation.account, data: data)
					)
				}
				return VaultTransactionJournalOperation(
					action: "delete",
					targetAccount: mutation.account,
					stagedAccount: nil,
					operationSha256: operationSha256(
						action: "delete", targetAccount: mutation.account, data: nil)
				)
			}
			var journal = VaultTransactionJournal(
				schemaVersion: Self.transactionSchemaVersion,
				transactionId: transactionId,
				state: .preparing,
				operations: operations
			)
			var commitWasVerified = false
			do {
				try writeJournalUnlocked(journal)
				for (index, (mutation, operation)) in zip(mutations, operations).enumerated() {
					if let data = mutation.data, let stage = operation.stagedAccount {
						try writeVerifiedUnlocked(
							account: stage, data: data, accessSource: operation.targetAccount, access: stageAccess[index])
					}
				}
				journal.state = .committed
				try writeJournalUnlocked(journal)
				commitWasVerified = true
				lastTransactionCommitWasVerified = true
				try rollForwardVaultTransactionUnlocked(journal, liveMutations: mutations)
			} catch {
				let operationError = error
				scope.reset()
				do {
					let recovered = try recoverVaultTransactionUnlocked(
						expectedCommittedJournal: journal.state == .committed ? journal : nil
					)
					let recoveredOwnCommitted = recovered.recovery == .rolledForwardCommitted
						&& recovered.transactionId == transactionId
					let completedAfterMarkerRemoval: Bool
					if (commitWasVerified || lastTransactionCommitWasVerified), recovered.recovery == .none {
						completedAfterMarkerRemoval = try transactionIsFullyAppliedUnlocked(journal)
					} else {
						completedAfterMarkerRemoval = false
					}
					if recoveredOwnCommitted || completedAfterMarkerRemoval {
						lastTransactionCommitWasVerified = true
						return
					}
				} catch {
					VaultKeychainTransactionLock.clearRecovered(self)
					throw KeychainStoreError.transactionOutcomeIndeterminate
				}
				throw operationError
			}
		}
	}

	func recoverVaultTransaction() throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
		}
	}

	func ensureRecoveredUnlocked() throws {
		guard !VaultKeychainTransactionLock.hasRecovered(self) else { return }
		_ = try recoverVaultTransactionUnlocked()
		VaultKeychainTransactionLock.markRecovered(self)
	}

	private func recoverVaultTransactionUnlocked(
		expectedCommittedJournal: VaultTransactionJournal? = nil
	) throws -> (recovery: VaultTransactionRecovery, transactionId: String?) {
		guard let markerData = try backend.read(
			service: service,
			account: Self.transactionMarkerAccount
		) else { return (.none, nil) }
		guard markerData.count <= Self.maximumTransactionMarkerBytes,
			let journal = try? decodeTransactionJournal(markerData)
		else { throw KeychainStoreError.integrityValidationFailed }
		try validateTransactionJournal(journal)
		switch journal.state {
		case .preparing:
			for operation in journal.operations {
				if let stage = operation.stagedAccount {
					try deleteVerifiedUnlocked(account: stage)
				}
			}
			try deleteVerifiedUnlocked(account: Self.transactionMarkerAccount)
			return (.discardedPreparing, journal.transactionId)
		case .committed:
			if let expectedCommittedJournal, journal == expectedCommittedJournal {
				lastTransactionCommitWasVerified = true
			}
			try checkCommittedCompanionInvariantsUnlocked(journal)
			try rollForwardVaultTransactionUnlocked(journal)
			return (.rolledForwardCommitted, journal.transactionId)
		}
	}

	private func rollForwardVaultTransactionUnlocked(
		_ journal: VaultTransactionJournal,
		liveMutations: [VaultKeychainMutation]? = nil
	) throws {
		let followsValues = try companionTargetsUnlocked(journal.operations.map(\.targetAccount))
			.filter { $0.value.role != .marker && $0.value.access == .followsValues }
		for (index, operation) in journal.operations.enumerated() {
			switch operation.action {
			case "write":
				guard let stage = operation.stagedAccount
				else { throw KeychainStoreError.integrityValidationFailed }
				let access = try followsValues[index].map { _ in try backend.cliAccess(service: service, account: stage) }
				if let liveMutation = liveMutations?[index],
					liveMutation.account == operation.targetAccount,
					let data = liveMutation.data
				{
					performanceCounters?.recordLivePayloadReuse()
					try writeVerifiedUnlocked(account: operation.targetAccount, data: data, accessSource: stage, access: access)
				} else if let data = try backend.read(
					service: service, account: stage)
				{
					guard data.count <= Self.maximumTransactionValueBytes,
						operationSha256(
							action: "write",
							targetAccount: operation.targetAccount,
							data: data
						) == operation.operationSha256
					else { throw KeychainStoreError.integrityValidationFailed }
					try validateTransactionTarget(account: operation.targetAccount, data: data)
					try writeVerifiedUnlocked(account: operation.targetAccount, data: data, accessSource: stage, access: access)
				} else {
					guard let target = try backend.read(
						service: service,
						account: operation.targetAccount
					), operationSha256(
						action: "write",
						targetAccount: operation.targetAccount,
						data: target
					) == operation.operationSha256
					else { throw KeychainStoreError.integrityValidationFailed }
					try validateTransactionTarget(account: operation.targetAccount, data: target)
				}
			case "delete":
				guard operationSha256(
					action: "delete",
					targetAccount: operation.targetAccount,
					data: nil
				) == operation.operationSha256 else {
					throw KeychainStoreError.integrityValidationFailed
				}
				try deleteVerifiedUnlocked(account: operation.targetAccount)
			default:
				throw KeychainStoreError.integrityValidationFailed
			}
		}
		for operation in journal.operations {
			if let stage = operation.stagedAccount {
				try deleteVerifiedUnlocked(account: stage)
			}
		}
		try deleteVerifiedUnlocked(account: Self.transactionMarkerAccount)
	}

	private func transactionIsFullyAppliedUnlocked(
		_ journal: VaultTransactionJournal
	) throws -> Bool {
		guard try backend.read(service: service, account: Self.transactionMarkerAccount) == nil
		else { return false }
		for operation in journal.operations {
			if let stage = operation.stagedAccount,
				try backend.read(service: service, account: stage) != nil
			{
				return false
			}
			switch operation.action {
			case "write":
				guard let target = try backend.read(
						service: service, account: operation.targetAccount),
					operationSha256(
						action: "write",
						targetAccount: operation.targetAccount,
						data: target
					) == operation.operationSha256
				else { return false }
			case "delete":
				guard try backend.read(
					service: service, account: operation.targetAccount) == nil
				else { return false }
			default:
				return false
			}
		}
		return true
	}

	private func writeJournalUnlocked(_ journal: VaultTransactionJournal) throws {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys]
		let data = try encoder.encode(journal)
		guard data.count <= Self.maximumTransactionMarkerBytes else {
			throw KeychainStoreError.integrityValidationFailed
		}
		try writeVerifiedUnlocked(account: Self.transactionMarkerAccount, data: data)
	}

	private func decodeTransactionJournal(_ data: Data) throws -> VaultTransactionJournal {
		let object = try jsonObject(data)
		guard Set(object.keys) == ["schemaVersion", "transactionId", "state", "operations"],
			let operations = object["operations"] as? [[String: Any]]
		else { throw KeychainStoreError.integrityValidationFailed }
		for operation in operations {
			guard let action = operation["action"] as? String else {
				throw KeychainStoreError.integrityValidationFailed
			}
			let expectedKeys: Set<String> = switch action {
			case "write": ["action", "targetAccount", "stagedAccount", "operationSha256"]
			case "delete": ["action", "targetAccount", "operationSha256"]
			default: []
			}
			guard !expectedKeys.isEmpty, Set(operation.keys) == expectedKeys else {
				throw KeychainStoreError.integrityValidationFailed
			}
		}
		return try JSONDecoder().decode(VaultTransactionJournal.self, from: data)
	}

	private func jsonObject(_ data: Data) throws -> [String: Any] {
		try StrictJSONKeyValidator.validate(data)
		guard let object = try JSONSerialization.jsonObject(
			with: data,
			options: [.fragmentsAllowed]
		) as? [String: Any] else {
			throw KeychainStoreError.integrityValidationFailed
		}
		return object
	}

	private func requireExactObjectKeys(_ data: Data, _ expected: Set<String>) throws {
		guard Set(try jsonObject(data).keys) == expected else {
			throw KeychainStoreError.integrityValidationFailed
		}
	}

	private func validateTransactionJournal(_ journal: VaultTransactionJournal) throws {
		_ = try describedUnlocked(journal.operations.map(\.targetAccount))
		guard journal.schemaVersion == Self.transactionSchemaVersion,
			journal.transactionId == UUID(uuidString: journal.transactionId)?.uuidString.lowercased(),
			!journal.operations.isEmpty,
			journal.operations.count <= Self.maximumTransactionOperations,
			Set(journal.operations.map(\.targetAccount)).count == journal.operations.count
		else { throw KeychainStoreError.integrityValidationFailed }
		for (index, operation) in journal.operations.enumerated() {
			try validateTransactionTarget(account: operation.targetAccount, data: nil)
			switch operation.action {
			case "write":
				guard operation.stagedAccount == transactionStageAccount(
					transactionId: journal.transactionId, index: index),
					operation.operationSha256.count == 64,
					operation.operationSha256.utf8.allSatisfy({
						(48...57).contains($0) || (97...102).contains($0)
					})
				else { throw KeychainStoreError.integrityValidationFailed }
			case "delete":
				guard operation.stagedAccount == nil,
					operation.operationSha256 == operationSha256(
						action: "delete",
						targetAccount: operation.targetAccount,
						data: nil
					)
				else {
					throw KeychainStoreError.integrityValidationFailed
				}
			default:
				throw KeychainStoreError.integrityValidationFailed
			}
		}
	}

	/// Writes `account` and reads it back. `access`, when given, is the
	/// approval it takes; otherwise a values item and its stage copy each
	/// other's, from `accessSource`.
	func writeVerifiedUnlocked(
		account: String,
		data: Data,
		accessSource: String? = nil,
		access: VaultCliAccess? = nil
	) throws {
		forgetVersionUnlocked(account)
		let trackRestoreWrite = activeRestorePreExistingAccounts != nil
			&& !Self.isExcludedFromRestoreCreationTracking(account)
		let existedBeforeWrite = trackRestoreWrite
			? (try backend.read(service: service, account: account) != nil)
			: false
		var written = access
		do {
			if let access {
				try backend.write(service: service, account: account, data: data, access: access)
				recordRestoreBackendWriteUnlocked(account: account, existedBeforeWrite: existedBeforeWrite)
			} else if let accessSource, EnvValidation.isSafeVaultId(account) || EnvValidation.isSafeVaultId(accessSource) {
				let access = try backend.cliAccess(service: service, account: accessSource)
				try backend.write(service: service, account: account, data: data, access: access)
				recordRestoreBackendWriteUnlocked(account: account, existedBeforeWrite: existedBeforeWrite)
				written = access
			} else {
				try backend.write(service: service, account: account, data: data)
				recordRestoreBackendWriteUnlocked(account: account, existedBeforeWrite: existedBeforeWrite)
			}
			guard try backend.read(service: service, account: account) == data
			else { throw KeychainStoreError.integrityValidationFailed }
		} catch {
			scope.uncertainListingAccounts.insert(account)
			throw error
		}
		noteUnlocked(account, .wrote(data, access: written))
	}

	func deleteVerifiedUnlocked(account: String) throws {
		forgetVersionUnlocked(account)
		do {
			_ = try backend.delete(service: service, account: account)
			guard try backend.read(service: service, account: account) == nil
			else { throw KeychainStoreError.integrityValidationFailed }
		} catch {
			scope.uncertainListingAccounts.insert(account)
			throw error
		}
		recordRestoreBackendDeleteUnlocked(account: account)
		noteUnlocked(account, .deleted)
	}

	private func transactionStageAccount(transactionId: String, index: Int) -> String {
		Self.transactionStagePrefix + transactionId + ":\(index)"
	}

	private func operationSha256(
		action: String,
		targetAccount: String,
		data: Data?
	) -> String {
		if data != nil, EnvValidation.isSafeVaultId(targetAccount) {
			performanceCounters?.recordProjectPayloadHash()
		}
		var hasher = SHA256()
		hasher.update(data: Self.operationDigestDomain)
		hasher.update(data: Data(action.utf8))
		hasher.update(data: Data([0]))
		hasher.update(data: Data(targetAccount.utf8))
		hasher.update(data: Data([0]))
		if let data { hasher.update(data: data) }
		let digest = hasher.finalize()
		var encoded = [UInt8](repeating: 0, count: SHA256.byteCount * 2)
		for (index, byte) in digest.enumerated() {
			encoded[index * 2] = Self.lowercaseHex[Int(byte >> 4)]
			encoded[index * 2 + 1] = Self.lowercaseHex[Int(byte & 0x0F)]
		}
		return String(decoding: encoded, as: UTF8.self)
	}

	private func validateTransactionTarget(
		account: String,
		data: Data?,
		liveValidation: VaultKeychainLiveValidation? = nil
	) throws {
		guard account.utf8.count <= 512,
			account != Self.transactionMarkerAccount,
			!account.hasPrefix(Self.transactionStagePrefix),
			data?.count ?? 0 <= Self.maximumTransactionValueBytes
		else { throw KeychainStoreError.integrityValidationFailed }
		if EnvValidation.isSafeVaultId(account) {
			if let data {
				if liveValidation == .projectPayload { return }
				performanceCounters?.recordProjectPayloadParse()
				try requireExactObjectKeys(data, ["environments"])
				let payload = try JSONDecoder().decode(EnvironmentsWrapper.self, from: data)
				let environments = payload.environments.isEmpty
					? ["default": [:]]
					: payload.environments
				guard EnvValidation.areValidEnvironments(environments)
				else { throw KeychainStoreError.integrityValidationFailed }
			}
			return
		}
		if account == VaultKeychainRecordContract.projectIndexMarkerAccount {
			if let data {
				try requireExactObjectKeys(
					data, ["schemaVersion", "storageId", "activeShards", "writableShard"])
				let marker = try JSONDecoder().decode(VaultProjectIndexMarker.self, from: data)
				guard marker.schemaVersion == VaultKeychainRecordContract.projectIndexSchemaVersion,
					isValidStorageID(marker.storageId),
					marker.activeShards.count <= 1_024,
					marker.activeShards == marker.activeShards.sorted(),
					Set(marker.activeShards).count == marker.activeShards.count,
					marker.activeShards.allSatisfy({ 0..<1_024 ~= $0 }),
					marker.writableShard.map(marker.activeShards.contains) ?? true
				else { throw KeychainStoreError.integrityValidationFailed }
			}
			return
		}
		if account.hasPrefix(VaultKeychainRecordContract.projectMetadataPrefix) {
			try validateProjectMetadataTarget(account: account, data: data)
			return
		}
		if account.hasPrefix(VaultKeychainRecordContract.projectDiscoveryPrefix) {
			try validateProjectDiscoveryTarget(account: account, data: data)
			return
		}
		if account == "__org_associations__" {
			if let data {
				try StrictJSONKeyValidator.validate(data)
				let associations = try JSONDecoder().decode([String: String].self, from: data)
				guard associations.allSatisfy({
					EnvValidation.isSafeVaultId($0.key) && EnvValidation.isSafeOrgSlug($0.value)
				}) else { throw KeychainStoreError.integrityValidationFailed }
			}
			return
		}
		if account.hasPrefix(VaultKeychainRecordContract.syncMetadataRecordPrefix) {
			try validateSyncMetadataTarget(account: account, data: data)
			return
		}
		if try companionTargetsUnlocked([account])[0] != nil { return }
		throw KeychainStoreError.integrityValidationFailed
	}

	private func validateProjectMetadataTarget(account: String, data: Data?) throws {
		let prefix = VaultKeychainRecordContract.projectMetadataPrefix
		let suffix = account.dropFirst(prefix.count)
		guard let separator = suffix.firstIndex(of: ":") else {
			throw KeychainStoreError.integrityValidationFailed
		}
		let storageID = String(suffix[..<separator])
		let encodedID = String(suffix[suffix.index(after: separator)...])
		guard isValidStorageID(storageID), let vaultID = decodeVaultID(encodedID) else {
			throw KeychainStoreError.integrityValidationFailed
		}
		if let data {
			try requireExactObjectKeys(data, [
				"schemaVersion", "storageId", "id", "name", "path", "discoveryShard",
				"environmentSummaries",
			])
			let record = try JSONDecoder().decode(VaultProjectMetadataRecord.self, from: data)
			guard record.schemaVersion == VaultKeychainRecordContract.projectIndexSchemaVersion,
				record.storageId == storageID,
				record.id == vaultID,
				0..<1_024 ~= record.discoveryShard,
				isValidEnvironmentSummaries(record.environmentSummaries),
				account == projectMetadataAccount(storageID: storageID, vaultID: record.id)
			else { throw KeychainStoreError.integrityValidationFailed }
		}
	}

	private func validateProjectDiscoveryTarget(account: String, data: Data?) throws {
		let prefix = VaultKeychainRecordContract.projectDiscoveryPrefix
		let suffix = account.dropFirst(prefix.count)
		guard let separator = suffix.firstIndex(of: ":") else {
			throw KeychainStoreError.integrityValidationFailed
		}
		let storageID = String(suffix[..<separator])
		let encodedShard = String(suffix[suffix.index(after: separator)...])
		guard isValidStorageID(storageID), encodedShard.count == 3,
			let shard = Int(encodedShard, radix: 16), 0..<1_024 ~= shard
		else { throw KeychainStoreError.integrityValidationFailed }
		if let data {
			try requireExactObjectKeys(
				data, ["schemaVersion", "storageId", "shard", "ids"])
			let record = try JSONDecoder().decode(VaultProjectDiscoveryShard.self, from: data)
			guard record.schemaVersion == VaultKeychainRecordContract.projectIndexSchemaVersion,
				record.storageId == storageID,
				record.shard == shard,
				record.ids.count <= 128,
				record.ids == record.ids.sorted(),
				Set(record.ids).count == record.ids.count,
				record.ids.allSatisfy(EnvValidation.isSafeVaultId),
				account == projectDiscoveryAccount(storageID: storageID, shard: shard)
			else { throw KeychainStoreError.integrityValidationFailed }
		}
	}

	private func validateSyncMetadataTarget(account: String, data: Data?) throws {
		let prefix = VaultKeychainRecordContract.syncMetadataRecordPrefix
		guard let vaultID = decodeVaultID(String(account.dropFirst(prefix.count))),
			account == prefix + encodeVaultID(vaultID)
		else {
			throw KeychainStoreError.integrityValidationFailed
		}
		if let data {
			try requireExactObjectKeys(data, ["schemaVersion", "vaultId", "metadata"])
			let object = try jsonObject(data)
			guard let metadataObject = object["metadata"] as? [String: Any] else {
				throw KeychainStoreError.integrityValidationFailed
			}
			try validateSyncMetadataObject(metadataObject)
			struct Record: Decodable {
				let schemaVersion: Int
				let vaultId: String
				let metadata: SyncMetadata
			}
			let record = try JSONDecoder().decode(Record.self, from: data)
			guard record.schemaVersion == VaultKeychainRecordContract.syncMetadataSchemaVersion,
				record.vaultId == vaultID,
				record.metadata.isValidCurrentWireState
			else {
				throw KeychainStoreError.integrityValidationFailed
			}
		}
	}

	private func validateSyncMetadataObject(_ object: [String: Any]) throws {
		let allowed: Set<String> = [
			"lastSyncedAt", "lastAction", "lastVersion", "isDirty", "binding", "checkpoints",
		]
		guard Set(object.keys).isSubset(of: allowed),
			object["isDirty"] is Bool,
			let checkpoints = object["checkpoints"] as? [[String: Any]]
		else { throw KeychainStoreError.integrityValidationFailed }
		if let binding = object["binding"] as? [String: Any] {
			try validateSyncBindingObject(binding)
		} else if object.keys.contains("binding") {
			throw KeychainStoreError.integrityValidationFailed
		}
		for checkpoint in checkpoints {
			let keys = Set(checkpoint.keys)
			guard keys == ["binding", "lastSyncedAt", "lastAction", "lastVersion"],
				let binding = checkpoint["binding"] as? [String: Any]
			else { throw KeychainStoreError.integrityValidationFailed }
			try validateSyncBindingObject(binding)
		}
	}

	private func validateSyncBindingObject(_ object: [String: Any]) throws {
		guard Set(object.keys) == ["registryURL", "principalID", "scope"] else {
			throw KeychainStoreError.integrityValidationFailed
		}
	}

	private func decodeVaultID(_ encoded: String) -> String? {
		var base64 = encoded.replacingOccurrences(of: "-", with: "+")
			.replacingOccurrences(of: "_", with: "/")
		let padding = (4 - base64.count % 4) % 4
		base64 += String(repeating: "=", count: padding)
		guard let data = Data(base64Encoded: base64),
			let value = String(data: data, encoding: .utf8),
			EnvValidation.isSafeVaultId(value)
		else { return nil }
		return value
	}

	private func isValidStorageID(_ value: String) -> Bool {
		guard value.utf8.count == 36 else { return false }
		return value.utf8.enumerated().allSatisfy { index, byte in
			if [8, 13, 18, 23].contains(index) { return byte == 45 }
			return (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
		}
	}

	private func projectMetadataAccount(storageID: String, vaultID: String) -> String {
		"\(VaultKeychainRecordContract.projectMetadataPrefix)\(storageID):\(encodeVaultID(vaultID))"
	}

	private func projectDiscoveryAccount(storageID: String, shard: Int) -> String {
		"\(VaultKeychainRecordContract.projectDiscoveryPrefix)\(storageID):\(String(format: "%03x", shard))"
	}

	private func encodeVaultID(_ vaultID: String) -> String {
		Data(vaultID.utf8).base64EncodedString()
			.replacingOccurrences(of: "+", with: "-")
			.replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: "=", with: "")
	}

	private func isValidEnvironmentSummaries(
		_ summaries: [VaultProjectEnvironmentSummary]
	) -> Bool {
		!summaries.isEmpty
			&& summaries.map(\.name) == summaries.map(\.name).sorted()
			&& Set(summaries.map(\.name)).count == summaries.count
			&& summaries.allSatisfy {
				EnvValidation.isValidEnvironmentName($0.name) && $0.keyCount >= 0
			}
	}

	func read(account: String, useListingCache: Bool = false) throws -> Data? {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			if useListingCache,
				let listing = scope.listing,
				listing[account] == nil,
				!scope.uncertainListingAccounts.contains(account)
			{
				return nil
			}
			return try backend.read(service: service, account: account)
		}
	}

	func readWithAccessReadingUnlocked(
		account: String
	) throws -> (data: Data, access: Result<VaultCliAccess, KeychainStoreError>)? {
		let result = try backend.readWithAccessReading(service: service, account: account)
		if let result, case .success(let access) = result.access, EnvValidation.isSafeVaultId(account) {
			scope.claimedAccess[account] = access
		}
		return result
	}

	func cliAccess(account: String) throws -> VaultCliAccess {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			return try backend.cliAccess(service: service, account: account)
		}
	}

	func cliAccess(accounts: [String]) throws -> [String: VaultCliAccess] {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			return try backend.cliAccess(service: service, accounts: accounts)
		}
	}

	/// Adds an item that requires `access`, verified once written.
	func add(account: String, data: Data, access: VaultCliAccess) throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			guard try backend.read(service: service, account: account) == nil else {
				throw KeychainStoreError.status(operation: "add", code: errSecDuplicateItem)
			}
			forgetVersionUnlocked(account)
			do {
				try backend.add(service: service, account: account, data: data, access: access)
				recordRestoreBackendWriteUnlocked(account: account, existedBeforeWrite: false)
				accountsWrittenDuringAdd.insert(account)
				guard try backend.read(service: service, account: account) == data,
					try backend.cliAccess(service: service, account: account) == access
				else { throw KeychainStoreError.integrityValidationFailed }
			} catch {
				scope.listing = nil
				throw error
			}
			noteUnlocked(account, .wrote(data, access: access))
		}
	}

	func cliAccessReadings(accounts: [String]) throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			return try backend.cliAccessReadings(service: service, accounts: accounts)
		}
	}

	func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			return try setCliAccessNotedUnlocked(account, access)
		}
	}

	func setAuthenticationContext(_ context: LAContext?) {
		backend.setAuthenticationContext(context)
		brokerStore?.setAuthenticationContext(context)
	}

	func readUnlocked(account: String) throws -> Data? {
		try backend.read(service: service, account: account)
	}

	/// Runs `body` holding the transaction lock, with reads macOS can't ask
	/// approval for.
	func withoutApprovalPrompts<T>(_ body: () throws -> T) throws -> T {
		try VaultKeychainTransactionLock.withLock {
			try backend.withoutApprovalPrompts(body)
		}
	}

	func read(accounts: [String]) throws -> [String: Data?] {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			var values: [String: Data?] = [:]
			values.reserveCapacity(accounts.count)
			for account in accounts {
				values.updateValue(
					try backend.read(service: service, account: account),
					forKey: account
				)
			}
			return values
		}
	}

	func map<T>(
		accounts: [String],
		_ transform: (String, Data?) throws -> T
	) throws -> [T] {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			var results: [T] = []
			results.reserveCapacity(accounts.count)
			for account in accounts {
				let data = try backend.read(service: service, account: account)
				results.append(try transform(account, data))
			}
			return results
		}
	}

	func write(account: String, data: Data) throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			forgetVersionUnlocked(account)
			do {
				try writeWithRetry(account: account, data: data)
				guard try backend.read(service: service, account: account) == data else {
					throw KeychainStoreError.concurrentModification
				}
			} catch {
				scope.listing = nil
				throw error
			}
			noteUnlocked(account, .wrote(data, access: nil))
		}
	}

	func add(account: String, data: Data) throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			let existing = try backend.read(service: service, account: account)
			if let existing {
				if existing == data { return }
				throw KeychainStoreError.status(operation: "add", code: errSecDuplicateItem)
			}
			forgetVersionUnlocked(account)
			do {
				try addWithRetry(account: account, data: data)
				guard try backend.read(service: service, account: account) == data else {
					throw KeychainStoreError.concurrentModification
				}
			} catch {
				scope.listing = nil
				throw error
			}
			noteUnlocked(account, .wrote(data, access: nil))
		}
	}

	private func writeWithRetry(account: String, data: Data) throws {
		let trackRestoreWrite = activeRestorePreExistingAccounts != nil
			&& !Self.isExcludedFromRestoreCreationTracking(account)
		let existedBeforeWrite = trackRestoreWrite
			? (try backend.read(service: service, account: account) != nil)
			: false
		do {
			try backend.write(service: service, account: account, data: data)
			recordRestoreBackendWriteUnlocked(account: account, existedBeforeWrite: existedBeforeWrite)
		} catch {
			if try backend.read(service: service, account: account) == data {
				recordRestoreBackendWriteUnlocked(account: account, existedBeforeWrite: existedBeforeWrite)
				return
			}
			try backend.write(service: service, account: account, data: data)
			recordRestoreBackendWriteUnlocked(account: account, existedBeforeWrite: existedBeforeWrite)
		}
	}

	private func addWithRetry(account: String, data: Data) throws {
		do {
			try backend.add(service: service, account: account, data: data)
			recordRestoreBackendWriteUnlocked(account: account, existedBeforeWrite: false)
		} catch {
			if try backend.read(service: service, account: account) == data {
				recordRestoreBackendWriteUnlocked(account: account, existedBeforeWrite: false)
				return
			}
			try backend.add(service: service, account: account, data: data)
			recordRestoreBackendWriteUnlocked(account: account, existedBeforeWrite: false)
		}
	}

	@discardableResult
	func delete(account: String) throws -> Bool {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			forgetVersionUnlocked(account)
			let deleted = try backend.delete(service: service, account: account)
			recordRestoreBackendDeleteUnlocked(account: account)
			noteUnlocked(account, .deleted)
			return deleted
		}
	}

	// MARK: - Companion storage

	enum CompanionOperation: Sendable {
		/// Reads values without personal overrides: display, export, pushes, backups.
		case readExcludingOverrides
		/// Writes values or companion records.
		case write
		/// Metadata, approval, recovery, resume and deletion, which never depend on content.
		case maintenance
	}

	/// The store's own records under the `__vault_` prefix, which the engine
	/// is never asked about.
	private static func isOwnRecord(_ account: String) -> Bool {
		account == VaultKeychainRecordContract.projectIndexMarkerAccount
			|| account == transactionMarkerAccount
			|| account.hasPrefix(VaultKeychainRecordContract.projectMetadataPrefix)
			|| account.hasPrefix(VaultKeychainRecordContract.projectDiscoveryPrefix)
			|| account.hasPrefix(transactionStagePrefix)
	}

	private var scope: CompanionScope { VaultKeychainTransactionLock.companionScope(self) }

	/// Every account with its claimed CLI approval, or why it can't be read,
	/// from this lock scope's one listing.
	func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			return try listingUnlocked()
		}
	}

	/// The companion accounts in this lock scope's listing, by project; a
	/// project with none has no companion data.
	func companionNames() throws -> [String: Set<String>] {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			return try companionNamesUnlocked().filter { !$0.value.isEmpty }
		}
	}

	/// Applies the operation matrix to `vaultId` inside the lock, once any
	/// interrupted lifecycle step is finished. Reads authorize against the
	/// marker alone, as the CLI's do, so one is never allowed in one scope and
	/// refused in the next; writes to a project with a marker also count the
	/// damage the listing shows.
	/// Maintenance is always allowed, even when an interrupted step can't be
	/// finished.
	func authorizeCompanion(vaultId: String, _ operation: CompanionOperation) throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			switch operation {
			case .maintenance:
				do { _ = try gateUnlocked(vaultId) } catch KeychainStoreError.companion(.unfinished) {}
			case .readExcludingOverrides:
				let gate = try gateUnlocked(vaultId)
				guard gate.allows.readExcludingOverrides else { throw KeychainStoreError.companion(CompanionRefusal(gate)) }
			case .write:
				let gate = try gateUnlocked(vaultId)
				guard gate.allows.write else { throw KeychainStoreError.companion(CompanionRefusal(gate)) }
				// Without a marker only a writer outside LPM leaves records, which
				// the CLI can't see either, so only a marked project is listed.
				guard gate.marker != .absent else { return }
				// History's damage never blocks values, so a project whose only
				// newer data is local history isn't listed either.
				guard gate.features.contains(where: { !CompanionEngine.localHistoryFeatures.contains($0.name) }) else { return }
				let listed = try listedAssessmentUnlocked(vaultId)
				guard listed.allows.write else { throw KeychainStoreError.companion(CompanionRefusal(listed)) }
			}
		}
	}

	/// What `vaultId`'s newer data shows, with the damage the listing finds,
	/// once any interrupted step is finished; nil when it has none. Throws
	/// `unfinished` when the step can't be finished.
	func displayAssessment(vaultId: String) throws -> CompanionEngine.Assessment? {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			return try displayAssessmentUnlocked(vaultId)
		}
	}

	/// What `vaultId`'s newer data shows as it is, its interrupted step left
	/// unfinished.
	func unresumedAssessment(vaultId: String) throws -> CompanionEngine.Assessment {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			return try assessUnlocked(vaultId, listed: true)
		}
	}

	/// What resumes finished or undid since the last call, by project.
	func takeResumeNotices() -> [String: CompanionEngine.Plan.Notice] {
		resumeNotices.take()
	}

	/// Deletes `vaultId`'s companion records through the deletion protocol,
	/// committing `mutations`, the caller's deletions of the project itself,
	/// with the first transaction: the shared key goes first, and a
	/// `deleting` marker keeps what's left for later transactions resumable.
	/// An interrupted step that can't be finished doesn't stop it.
	func deleteProject(vaultId: String, with mutations: [VaultKeychainMutation]) throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			try authorizeCompanion(vaultId: vaultId, .maintenance)
			let plan = try engine {
				try CompanionEngine.plan(
					.delete, vaultId: vaultId, marker: try markerUnlocked(vaultId),
					inventory: try projectNamesUnlocked(vaultId), ownOperations: mutations.count)
			}
			try executeCompanionPlanUnlocked(plan, vaultId: vaultId, first: mutations)
			try brokerStore?.deleteAllProjectRecords(vaultId: vaultId)
		}
	}

	/// Runs every repair `reviewed` lists, keeping the project's values, once
	/// the project still shows exactly that state.
	func repairCompanionData(vaultId: String, reviewed: CompanionEngine.Assessment) throws {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			guard try displayAssessmentUnlocked(vaultId) == reviewed else {
				throw KeychainStoreError.companion(.changedSinceReview)
			}
			for repair in reviewed.repairs {
				let marker = try markerUnlocked(vaultId)
				let names = try projectNamesUnlocked(vaultId)
				let plan = try engine {
					switch repair.action {
					case .discardProject:
						try CompanionEngine.plan(.discard, vaultId: vaultId, marker: marker, inventory: names)
					case .removeFeature:
						try CompanionEngine.plan(.removeFeature, vaultId: vaultId, marker: marker, inventory: names, feature: repair.feature)
					case .removeUnlisted:
						try CompanionEngine.plan(.removeUnlisted, vaultId: vaultId, marker: marker, inventory: names)
					}
				}
				try executeCompanionPlanUnlocked(plan, vaultId: vaultId)
			}
		}
	}

	/// Deletes the companion records of projects whose values item is gone,
	/// as a deletion by an app that predates companion storage leaves them,
	/// at most `limit` deletions a pass. A project left `deleting` is
	/// finished by the next pass, or by any client that touches it.
	@discardableResult
	func collectCompanionOrphans(
		limit: Int = 256,
		brokerListing: [String: Result<VaultCliAccess, KeychainStoreError>]? = nil
	) throws -> Int {
		try VaultKeychainTransactionLock.withLock {
			scope.listsVersions = true
			try ensureRecoveredUnlocked()
			let listing = try listingUnlocked()
			var budget = limit
			for (vaultId, names) in try companionNamesUnlocked().sorted(by: { $0.key < $1.key })
			where budget > 0 && listing[vaultId] == nil && !names.isEmpty {
				let plan = try engine {
					try CompanionEngine.plan(.delete, vaultId: vaultId, marker: try markerUnlocked(vaultId), inventory: names.sorted())
				}
				budget -= try executeCompanionPlanUnlocked(plan, vaultId: vaultId, limit: budget)
			}
			if budget > 0 {
				budget -= try collectBrokerOrphansUnlocked(limit: budget, brokerListing: brokerListing)
			}
			return limit - budget
		}
	}

	/// Changes `vaultId`'s CLI approval with its companion records' and its
	/// broker-group `credentials:<b64url>` item's in the crash-safe order that
	/// leaves, after a crash, at most the values item automatic with a record
	/// still protected: turning approval on protects the broker credentials and
	/// companion records first, and turning it off unprotects the values first.
	func setProjectCliAccess(vaultId: String, access: VaultCliAccess) throws -> VaultCliAccess {
		try VaultKeychainTransactionLock.withLock {
			try ensureRecoveredUnlocked()
			try authorizeCompanion(vaultId: vaultId, .maintenance)
			let records = try projectNamesUnlocked(vaultId).filter(followsValuesUnlocked)
			if access == .requireApproval {
				_ = try brokerStore?.setCredentialsCliAccess(vaultId: vaultId, access: access)
				for record in records { try setCliAccessNotedUnlocked(record, access) }
			}
			let saved = try setCliAccessNotedUnlocked(vaultId, access)
			if access == .automatic {
				for record in records { try setCliAccessNotedUnlocked(record, access) }
				_ = try brokerStore?.setCredentialsCliAccess(vaultId: vaultId, access: access)
			}
			// History's key follows at once: one made while approval was off is
			// rotated, and a lowered approval is recorded. Every history
			// operation tries again first, so a failure here isn't the switch's.
			do {
				_ = try HistoryRecorder.maintained(self, vaultId: vaultId)
			} catch {
				keychainLogger.error("Local history key upkeep after an approval change failed: \(String(describing: error), privacy: .public)")
			}
			return saved
		}
	}

	/// Fixes each companion record that follows values toward its values
	/// item's approval as a probe verifies it, probing each owning values
	/// item and each record once, unless a probe already found how the item
	/// is protected and it hasn't changed since. Values that claim approval
	/// the Keychain doesn't enforce get it first, as the CLI gives it them.
	/// Nothing changes when everything matches, and nothing is decided for an
	/// item whose probe is inconclusive, or for values whose own approval
	/// attributes contradict each other, which the person sets by choosing
	/// the project's approval again. Returns how many records it changed.
	@discardableResult
	func reconcileCompanionAccess() throws -> Int {
		try reconcileCompanionAndBrokerAccess().accessFixes
	}

	func reconcileCompanionAndBrokerAccess(
		brokerListing: [String: Result<VaultCliAccess, KeychainStoreError>]? = nil
	) throws -> (accessFixes: Int, restoredProtectionProjects: [String]) {
		try VaultKeychainTransactionLock.withLock {
			scope.listsVersions = true
			try ensureRecoveredUnlocked()
			let listing = try listingUnlocked()
			var changed = 0
			for (vaultId, names) in try companionNamesUnlocked().sorted(by: { $0.key < $1.key }) where listing[vaultId] != nil {
				let records = names.filter(followsValuesUnlocked).sorted()
				guard !records.isEmpty else { continue }
				let target: VaultCliAccess
				switch try probeRememberedUnlocked(vaultId, of: vaultId) {
				case .automatic:
					guard case .success(let claimed)? = listing[vaultId] else { continue }
					if claimed == .requireApproval { try setCliAccessNotedUnlocked(vaultId, .requireApproval) }
					target = claimed
				case .protected: target = .requireApproval
				case .absent, .inconclusive: continue
				}
				for record in records {
					let enforced: VaultCliAccess
					switch try probeRememberedUnlocked(record, of: vaultId) {
					case .automatic: enforced = .automatic
					case .protected: enforced = .requireApproval
					case .absent, .inconclusive: continue
					}
					guard enforced != target || listing[record] != .success(target) else { continue }
					try setCliAccessNotedUnlocked(record, target)
					changed += 1
				}
			}
			let brokerResult = try reconcileBrokerAndProtectionUnlocked(brokerListing: brokerListing)
			changed += brokerResult.accessFixes
			probeMemory.forget(allBut: listing)
			return (changed, brokerResult.restoredProjects)
		}
	}

	/// What a probe of `account`, one of `vaultId`'s items, finds, or found
	/// when the item had the version this scope's listing gives it. Without
	/// a version, as after the scope changed the item, it probes and
	/// remembers nothing. The version is read before the probe, so an item
	/// another process changes in between is probed again once a later lock
	/// scope lists it.
	func probeRememberedUnlocked(_ account: String, of vaultId: String) throws -> KeychainProbeOutcome {
		let version = scope.versions[account]
		if let version, let outcome = probeMemory.outcome(of: account, at: version) { return outcome }
		let openAccounts = [VaultKeychainRecordContract.projectIndexMarkerAccount, try markerAccountName(vaultId)]
		let outcome = backend.probe(service: service, account: account, openAccounts: openAccounts)
		if let version { probeMemory.remember(outcome, of: account, at: version) }
		return outcome
	}

	/// How many probe outcomes this store remembers.
	var rememberedProbeCount: Int { probeMemory.count }

	// MARK: Companion storage inside the lock

	/// This scope's names-only listing, taken once and kept current by the
	/// scope's own changes.
	func listingUnlocked() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
		let scope = self.scope
		if let listing = scope.listing { return listing }
		let listing = try backend.listing(service: service, versions: scope.listsVersions)
		scope.listing = listing.readings
		scope.versions = listing.versions
		return listing.readings
	}

	private func companionNamesUnlocked() throws -> [String: Set<String>] {
		let scope = self.scope
		if let names = scope.companionNames { return names }
		let names = Array(try listingUnlocked().keys)
		var byVault: [String: Set<String>] = [:]
		for (name, description) in zip(names, try describedUnlocked(names)) {
			if case .account(let account) = description { byVault[account.vaultId, default: []].insert(name) }
		}
		scope.companionNames = byVault
		return byVault
	}

	/// `vaultId`'s companion and staged records and its marker, by name, as
	/// the engine's inventories take them.
	func projectNamesUnlocked(_ vaultId: String) throws -> [String] {
		try companionNamesUnlocked()[vaultId]?.sorted() ?? []
	}

	/// How the engine reads each of `names`, asking only about names it
	/// hasn't read in this scope that aren't the store's own records.
	private func describedUnlocked(_ names: [String]) throws -> [CompanionEngine.Described] {
		let scope = self.scope
		var unknown: [String] = []
		var asked = Set<String>()
		for name in names
		where name.hasPrefix("__vault_") && !Self.isOwnRecord(name) && scope.described[name] == nil && asked.insert(name).inserted {
			unknown.append(name)
		}
		if !unknown.isEmpty {
			performanceCounters?.recordCompanionDescriptions(unknown.count)
			for (name, description) in zip(unknown, try engine { try CompanionEngine.describe(unknown) }) {
				scope.described[name] = description
			}
		}
		return names.map { scope.described[$0] ?? .outside }
	}

	private func followsValuesUnlocked(_ name: String) -> Bool {
		guard case .account(let account)? = scope.described[name] else { return false }
		return account.role != .marker && account.access == .followsValues
	}

	func markerAccountName(_ vaultId: String) throws -> String {
		let scope = self.scope
		if let account = scope.markerAccounts[vaultId] { return account }
		performanceCounters?.recordMarkerAccountName()
		let account = try engine { try CompanionEngine.markerAccount(vaultId: vaultId) }
		scope.markerAccounts[vaultId] = account
		return account
	}

	/// `vaultId`'s marker bytes as this scope knows them, read at most once;
	/// a listing in this scope settles its absence without a read.
	func markerUnlocked(_ vaultId: String) throws -> Data? {
		let scope = self.scope
		if let known = scope.markers[vaultId] { return known }
		let account = try markerAccountName(vaultId)
		let marker: Data?
		if let listing = scope.listing, listing[account] == nil {
			marker = nil
		} else {
			performanceCounters?.recordMarkerRead()
			marker = try backend.read(service: service, account: account)
		}
		scope.markers.updateValue(marker, forKey: vaultId)
		return marker
	}

	/// What `vaultId`'s marker allows, once any interrupted lifecycle step it
	/// describes is finished.
	func gateUnlocked(_ vaultId: String) throws -> CompanionEngine.Assessment {
		let scope = self.scope
		if let gate = scope.gates[vaultId] { return gate }
		var gate = try assessUnlocked(vaultId, listed: false)
		if gate.needsResume {
			if let reason = try resumeUnlocked(vaultId) { scope.unfinishable[vaultId] = reason }
			gate = try assessUnlocked(vaultId, listed: false)
		}
		scope.gates[vaultId] = gate
		return gate
	}

	private func listedAssessmentUnlocked(_ vaultId: String) throws -> CompanionEngine.Assessment {
		let scope = self.scope
		if let listed = scope.listed[vaultId] { return listed }
		// The listing it needs anyway settles an absent marker without a read.
		_ = try listingUnlocked()
		_ = try gateUnlocked(vaultId)
		let listed = try assessUnlocked(vaultId, listed: true)
		scope.listed[vaultId] = listed
		return listed
	}

	private func displayAssessmentUnlocked(_ vaultId: String) throws -> CompanionEngine.Assessment? {
		let listed = try listedAssessmentUnlocked(vaultId)
		return listed.marker == .absent && listed.damage.isEmpty ? nil : listed
	}

	/// The engine's assessment of `vaultId` from its marker, and with
	/// `listed`, from the listing too: its records and contradictory approval.
	/// An interrupted step this scope found can never be finished is damage.
	private func assessUnlocked(_ vaultId: String, listed: Bool) throws -> CompanionEngine.Assessment {
		let marker = try markerUnlocked(vaultId)
		let unfinished = scope.unfinishable[vaultId]
		let observed: CompanionEngine.Observed
		if listed {
			let inventory = try projectNamesUnlocked(vaultId)
			let protectionRecord: CompanionEngine.ObservedRecord?
			let brokeredRecord: CompanionEngine.ObservedRecord?
			if inventory.isEmpty {
				protectionRecord = nil
				brokeredRecord = nil
			} else {
				let accounts = try engine {
					try CompanionEngine.accountNames([
						.init(role: .record, vaultId: vaultId, kind: ProtectionMarkerPlanner.protectionKind, part: nil),
						.init(role: .record, vaultId: vaultId, kind: ProtectionMarkerPlanner.brokeredKind, part: nil),
					])
				}
				let protectionAccount = accounts[0]
				let brokeredAccount = accounts[1]
				protectionRecord = inventory.contains(protectionAccount)
					? .init(bytes: try readUnlocked(account: protectionAccount))
					: nil
				brokeredRecord = inventory.contains(brokeredAccount)
					? .init(bytes: try readUnlocked(account: brokeredAccount))
					: nil
			}
			observed = .init(
				marker: marker,
				inventory: inventory,
				protection: protectionRecord,
				brokered: brokeredRecord,
				accessDamage: try accessDamageUnlocked(vaultId),
				unfinished: unfinished
			)
		} else {
			observed = .init(marker: marker, unfinished: unfinished)
		}
		return try engine { try CompanionEngine.assess(vaultId: vaultId, observed) }
	}

	/// Why the listing shows `vaultId`'s access damaged: an item of the
	/// project whose approval attributes contradict each other.
	private func accessDamageUnlocked(_ vaultId: String) throws -> String? {
		let listing = try listingUnlocked()
		let contradicts = { (name: String) -> Bool in if case .failure? = listing[name] { true } else { false } }
		switch (contradicts(vaultId), try projectNamesUnlocked(vaultId).contains(where: contradicts)) {
		case (true, true): return "its values’ and its newer data’s approval settings contradict each other"
		case (true, false): return "its values’ approval settings contradict each other"
		case (false, true): return "its newer data’s approval settings contradict each other"
		case (false, false): return nil
		}
	}

	/// Finishes the interrupted lifecycle step `vaultId`'s marker describes,
	/// returning why it can never be finished when the engine refuses its plan
	/// or a move it needs, as the CLI decides. Any other failure refuses as
	/// unfinished, with why, since trying again may finish it.
	private func resumeUnlocked(_ vaultId: String) throws -> String? {
		do {
			let marker = try markerUnlocked(vaultId)
			let names = try projectNamesUnlocked(vaultId)
			let plan: CompanionEngine.Plan
			do {
				plan = try CompanionEngine.plan(.resume, vaultId: vaultId, marker: marker, inventory: names)
			} catch where error.code == "companion.refused" {
				return error.message
			} catch {
				throw KeychainStoreError.companion(.engine(error.message))
			}
			try executeCompanionPlanUnlocked(plan, vaultId: vaultId)
			if let notice = plan.notice { resumeNotices.record(notice, for: vaultId) }
			return nil
		} catch let unmovable as UnmovableStagedRecord {
			return unmovable.reason
		} catch KeychainStoreError.homeRetired {
			throw KeychainStoreError.homeRetired
		} catch let error as KeychainStoreError {
			let reason = switch error {
			case .companion(.engine(let reason)): reason
			default: error.errorDescription ?? "the Keychain refused it"
			}
			keychainLogger.error("Couldn’t finish an env project’s interrupted change: \(reason, privacy: .public)")
			throw KeychainStoreError.companion(.unfinished(reason))
		}
	}

	/// Commits each transaction of `plan` in order, `first`, the caller's own
	/// changes, with its first, and stops before a transaction would take
	/// the deletions made past `limit`. Returns how many records it deleted,
	/// the marker included.
	@discardableResult
	func executeCompanionPlanUnlocked(
		_ plan: CompanionEngine.Plan,
		vaultId: String,
		first: [VaultKeychainMutation] = [],
		limit: Int = .max
	) throws -> Int {
		let markerAccount = try markerAccountName(vaultId)
		var pending = first
		var deleted = 0
		for transaction in plan.transactions {
			let deletions = transaction.deletes.count + transaction.moves.count + (transaction.deletesMarker ? 1 : 0)
			guard deleted + deletions <= limit else { break }
			for move in transaction.moves {
				let read = try backend.read(service: service, account: move.staged)
				if let reason = try engine({ try CompanionEngine.checkMove(staged: move.staged, length: read?.count) }) {
					throw UnmovableStagedRecord(reason: reason)
				}
				guard let bytes = read else { throw KeychainStoreError.integrityValidationFailed }
				pending.append(.write(account: move.live, data: bytes))
				pending.append(.delete(account: move.staged))
			}
			pending += transaction.deletes.map { .delete(account: $0) }
			if let marker = transaction.writesMarker { pending.append(.write(account: markerAccount, data: marker)) }
			if transaction.deletesMarker { pending.append(.delete(account: markerAccount)) }
			try applyVaultTransaction(pending, history: nil)
			pending = []
			deleted += deletions
		}
		if !pending.isEmpty { try applyVaultTransaction(pending, history: nil) }
		return deleted
	}

	/// The companion accounts among `accounts`, by index, as the engine reads
	/// them. A name in the companion namespace spelled any other way is
	/// refused, or with `.skip` left out, as a listing leaves it.
	private func companionTargetsUnlocked(
		_ accounts: [String],
		invalid: InvalidCompanionName = .refuse
	) throws -> [Int: CompanionEngine.Account] {
		var found: [Int: CompanionEngine.Account] = [:]
		for (index, description) in try describedUnlocked(accounts).enumerated() {
			switch description {
			case .outside: continue
			case .invalid where invalid == .skip: continue
			case .invalid: throw KeychainStoreError.integrityValidationFailed
			case .account(let account): found[index] = account
			}
		}
		return found
	}

	private enum InvalidCompanionName { case refuse, skip }

	/// A staged record a resume's move can never activate, and why.
	private struct UnmovableStagedRecord: Error {
		let reason: String
	}

	/// The check a commit and recovery both pass, by the CLI's own code: each
	/// record written belongs to a feature of the marker left behind, and a
	/// marker change orphans no record the old marker listed. Only a marker's
	/// bytes are passed, and only the projects whose markers change are listed.
	private func checkCompanionTransactionUnlocked(
		_ changes: [(account: String, data: Data?)],
		companion: [Int: CompanionEngine.Account]
	) throws {
		var engineChanges: [CompanionEngine.Change] = []
		var needsMarker = Set<String>()
		var markerChanges = Set<String>()
		for (index, account) in companion.sorted(by: { $0.key < $1.key }) {
			let change = changes[index]
			if account.role == .marker {
				markerChanges.insert(account.vaultId)
				needsMarker.insert(account.vaultId)
			} else if change.data != nil {
				needsMarker.insert(account.vaultId)
			}
			engineChanges.append(CompanionEngine.Change(
				account: change.account,
				bytes: change.data.map { account.role == .marker ? $0 : Data() }
			))
		}
		var markers: [String: Data?] = [:]
		for vaultId in needsMarker.sorted() {
			markers.updateValue(try markerUnlocked(vaultId), forKey: vaultId)
		}
		let names = markerChanges.isEmpty ? nil : try markerChanges.sorted().flatMap(projectNamesUnlocked)
		do {
			try CompanionEngine.checkTransaction(engineChanges, markers: markers, names: names)
		} catch where error.code == "companion.refused" {
			keychainLogger.error("Refused a Keychain transaction: \(error.message, privacy: .public)")
			throw KeychainStoreError.integrityValidationFailed
		} catch {
			throw KeychainStoreError.companion(.engine(error.message))
		}
	}

	/// Recovery's check of a committed journal that touches companion records:
	/// the marker each project is left with is the marker's stage, or the
	/// live marker once that write was replayed.
	private func checkCommittedCompanionInvariantsUnlocked(_ journal: VaultTransactionJournal) throws {
		let companion = try companionTargetsUnlocked(journal.operations.map(\.targetAccount))
		guard !companion.isEmpty else { return }
		var changes: [(account: String, data: Data?)] = []
		changes.reserveCapacity(journal.operations.count)
		for (index, operation) in journal.operations.enumerated() {
			guard operation.action == "write" else {
				changes.append((operation.targetAccount, nil))
				continue
			}
			guard companion[index]?.role == .marker else {
				changes.append((operation.targetAccount, Data()))
				continue
			}
			guard let stage = operation.stagedAccount,
				let bytes = try backend.read(service: service, account: stage)
					?? backend.read(service: service, account: operation.targetAccount),
				operationSha256(action: "write", targetAccount: operation.targetAccount, data: bytes)
					== operation.operationSha256
			else { throw KeychainStoreError.integrityValidationFailed }
			changes.append((operation.targetAccount, bytes))
		}
		try checkCompanionTransactionUnlocked(changes, companion: companion)
	}

	/// The approval each stage of a companion record that follows values
	/// takes: its values item's, as a probe verifies it, not as its
	/// attributes claim; values that claim approval the Keychain doesn't
	/// enforce get it first. A project without values can't have such records.
	private func followsValuesStageAccessUnlocked(
		_ mutations: [VaultKeychainMutation],
		companion: [Int: CompanionEngine.Account]
	) throws -> [Int: VaultCliAccess] {
		var verified: [String: VaultCliAccess] = [:]
		var access: [Int: VaultCliAccess] = [:]
		for (index, account) in companion
		where account.role != .marker && account.access == .followsValues && mutations[index].data != nil {
			if verified[account.vaultId] == nil {
				verified[account.vaultId] = try verifiedValuesAccessUnlocked(vaultId: account.vaultId)
			}
			access[index] = verified[account.vaultId]
		}
		return access
	}

	func verifiedValuesAccessUnlocked(vaultId: String) throws -> VaultCliAccess {
		let openAccounts = [VaultKeychainRecordContract.projectIndexMarkerAccount, try markerAccountName(vaultId)]
		switch backend.probe(service: service, account: vaultId, openAccounts: openAccounts) {
		case .automatic:
			let claimed = try backend.cliAccess(service: service, account: vaultId)
			if claimed == .requireApproval { try setCliAccessNotedUnlocked(vaultId, .requireApproval) }
			return claimed
		case .protected: return .requireApproval
		case .absent:
			keychainLogger.error("Refused newer data for an env project without values")
			throw KeychainStoreError.integrityValidationFailed
		case .inconclusive: throw KeychainStoreError.keychainUnavailable
		}
	}

	/// Called before this store changes `account`, so a change that fails
	/// partway leaves no listed version a remembered probe would answer for.
	private func forgetVersionUnlocked(_ account: String) {
		scope.versions[account] = nil
	}

	private enum NotedChange {
		case wrote(Data, access: VaultCliAccess?)
		case deleted
		case access(VaultCliAccess)
	}

	/// Keeps what this scope knows current after `account` changed: the
	/// listing, the project's companion accounts, its marker and what it allows.
	private func noteUnlocked(_ account: String, _ change: NotedChange) {
		let scope = self.scope
		scope.uncertainListingAccounts.remove(account)
		if scope.listing != nil {
			switch change {
			case .deleted: scope.listing?.removeValue(forKey: account)
			case .wrote(_, let access?), .access(let access): scope.listing?[account] = .success(access)
			case .wrote(_, nil): if scope.listing?[account] == nil { scope.listing?[account] = .success(.automatic) }
			}
		}
		if EnvValidation.isSafeVaultId(account) {
			scope.listed[account] = nil
			switch change {
			case .wrote(_, let access?), .access(let access): scope.claimedAccess[account] = access
			case .wrote(_, nil), .deleted: scope.claimedAccess[account] = nil
			}
			return
		}
		guard account.hasPrefix("__vault_"), !Self.isOwnRecord(account) else { return }
		guard let description = scope.described[account] else {
			scope.reset()
			return
		}
		guard case .account(let companion) = description else { return }
		scope.listed[companion.vaultId] = nil
		if scope.unfinishable.removeValue(forKey: companion.vaultId) != nil { scope.gates[companion.vaultId] = nil }
		if scope.companionNames != nil {
			switch change {
			case .deleted: scope.companionNames?[companion.vaultId]?.remove(account)
			case .wrote: scope.companionNames?[companion.vaultId, default: []].insert(account)
			case .access: break
			}
		}
		guard companion.role == .marker else { return }
		scope.gates[companion.vaultId] = nil
		switch change {
		case .deleted: scope.markers.updateValue(nil, forKey: companion.vaultId)
		case .wrote(let data, _): scope.markers.updateValue(data, forKey: companion.vaultId)
		case .access: break
		}
	}

	@discardableResult
	func setCliAccessNotedUnlocked(_ account: String, _ access: VaultCliAccess) throws -> VaultCliAccess {
		forgetVersionUnlocked(account)
		let saved = try backend.setCliAccess(service: service, account: account, access: access)
		noteUnlocked(account, .access(saved))
		return saved
	}

	/// Runs `body`, an engine call, reporting a failure as the engine's.
	func engine<T>(_ body: () throws -> T) throws -> T {
		do { return try body() } catch let failure as CompanionEngine.Failure {
			throw KeychainStoreError.companion(.engine(failure.message))
		}
	}
}

extension SharedKeychainStore: HistoryStorage {
	func historyMarker(vaultId: String) throws -> Data? {
		try markerUnlocked(vaultId)
	}

	/// A record read with the approval its attributes claim. One that follows
	/// its values item and claims none while the values claim approval is
	/// probed, and protected when it isn't, before its bytes are used, as the
	/// LPM CLI does. Claims decide it: probing every record on every read
	/// would undo history's agreed cost, and the pass after unlock probes
	/// each record that changed since it last probed it.
	func historyRecord(_ account: String) throws -> Data? {
		let read: (data: Data, access: VaultCliAccess)?
		do {
			read = try backend.readClaimingAccess(service: service, account: account)
		} catch KeychainStoreError.contradictoryApproval {
			throw HistoryEngine.Failure(
				code: "history.damaged", message: "A local history record has approval attributes that contradict each other.")
		}
		guard let read else { return nil }
		if read.access == .automatic, case .account(let companion)? = try describedUnlocked([account]).first,
			companion.access == .followsValues,
			try claimedValuesAccessUnlocked(companion.vaultId) == .requireApproval
		{
			try requireValuesApprovalUnlocked(account, vaultId: companion.vaultId)
		}
		return read.data
	}

	/// `vaultId`'s values item's approval as its attributes claim it, from
	/// this scope's listing when it has one, else read once a scope.
	private func claimedValuesAccessUnlocked(_ vaultId: String) throws -> VaultCliAccess {
		let scope = self.scope
		if case .success(let access)? = scope.listing?[vaultId] { return access }
		if let access = scope.claimedAccess[vaultId] { return access }
		let access = try backend.cliAccess(service: service, account: vaultId)
		scope.claimedAccess[vaultId] = access
		return access
	}

	/// Protects `account` when a probe finds it readable without approval,
	/// and confirms it then is.
	private func requireValuesApprovalUnlocked(_ account: String, vaultId: String) throws {
		let openAccounts = [VaultKeychainRecordContract.projectIndexMarkerAccount, try markerAccountName(vaultId)]
		switch backend.probe(service: service, account: account, openAccounts: openAccounts) {
		case .protected: return
		case .automatic: try setCliAccessNotedUnlocked(account, .requireApproval)
		case .absent: throw KeychainStoreError.integrityValidationFailed
		case .inconclusive: throw KeychainStoreError.keychainUnavailable
		}
		guard backend.probe(service: service, account: account, openAccounts: openAccounts) == .protected else {
			throw KeychainStoreError.integrityValidationFailed
		}
	}

	func historyNames() throws -> [String] {
		Array(try listingUnlocked().keys)
	}

	func historyApproval(vaultId: String) throws -> HistoryEngine.Approval? {
		do {
			return try historyAccessUnlocked(vaultId: vaultId) == .requireApproval ? .protected : .automatic
		} catch KeychainStoreError.keychainUnavailable {
			return nil
		}
	}

	/// Writes a record the way its access class says: the head and the key
	/// with their values item's verified approval, parts open, as the LPM CLI
	/// reads them without approval.
	func historyReplace(_ account: String, with data: Data) throws {
		guard case .account(let companion)? = try describedUnlocked([account]).first else {
			throw KeychainStoreError.integrityValidationFailed
		}
		let access = companion.access == .followsValues ? try historyAccessUnlocked(vaultId: companion.vaultId) : .automatic
		try writeVerifiedUnlocked(account: account, data: data, access: access)
	}

	func historyDelete(_ account: String) throws {
		try deleteVerifiedUnlocked(account: account)
	}

	func historyCommit(_ writes: [HistoryEngine.RecordWrite]) throws {
		try applyVaultTransaction(
			writes.map { write in
				guard let bytes = write.bytes else { return .delete(account: write.account) }
				return .write(account: write.account, data: bytes.withUnsafeBytes { Data($0) })
			},
			history: nil)
	}

	func historyValues(vaultId: String) throws -> Data? {
		try backend.read(service: service, account: vaultId)
	}

	func historyProjectNames(vaultId: String) throws -> [String] {
		try projectNamesUnlocked(vaultId)
	}

	func historyRun(_ plan: CompanionEngine.Plan, vaultId: String) throws {
		try executeCompanionPlanUnlocked(plan, vaultId: vaultId)
	}

	func historyTrimmable(own vaultId: String) throws -> [String] {
		let listing = try listingUnlocked()
		return [vaultId] + listing.compactMap { account, access in
			guard account != vaultId, case .success(.automatic) = access, !account.hasPrefix("__"), EnvValidation.isSafeVaultId(account)
			else { return nil }
			return account
		}.sorted()
	}

	func historyClaimedApproval(vaultId: String) throws -> HistoryEngine.Approval {
		try claimedValuesAccessUnlocked(vaultId) == .requireApproval ? .protected : .automatic
	}

	func historyWithoutApprovalPrompts<T>(_ body: () throws -> T) rethrows -> T {
		try backend.withoutApprovalPrompts(body)
	}

	/// The projects with local history and the records it takes, read from
	/// names alone, so no record is read and nothing asks for approval. Nil
	/// while an interrupted change waits: finishing it reads values, so the
	/// count leaves it to the next change, which finishes it first.
	func historyUsage() throws -> VaultHistoryUsage? {
		try VaultKeychainTransactionLock.withLock {
			try backend.withoutApprovalPrompts {
				guard try listingUnlocked()[Self.transactionMarkerAccount] == nil else { return nil }
				var projects = Set<String>()
				var records = 0
				for (vaultId, names) in try companionNamesUnlocked() {
					let described = try describedUnlocked(Array(names))
					for case .account(let account) in described
					where account.role == .record && account.kind.map(VaultHistoryUsage.kinds.contains) == true {
						records += 1
						if account.kind == "history-head" { projects.insert(vaultId) }
					}
				}
				return VaultHistoryUsage(projects: projects.count, records: records)
			}
		}
	}

	func historyRings() throws -> [String] {
		try companionNamesUnlocked().compactMap { vaultId, names in
			try names.contains(HistoryRecorder.account("history-head", vaultId)) ? vaultId : nil
		}.sorted()
	}

	/// The values item's access as a probe verifies it, once a scope for each
	/// project, which history's records take.
	private func historyAccessUnlocked(vaultId: String) throws -> VaultCliAccess {
		if let verified = scope.verifiedAccess[vaultId] { return verified }
		let verified = try verifiedValuesAccessUnlocked(vaultId: vaultId)
		scope.verifiedAccess[vaultId] = verified
		return verified
	}
}

struct VaultProjectEnvironmentSummary: Codable, Equatable, Sendable {
	let name: String
	let keyCount: Int
}

struct VaultProjectMetadata: Equatable, Sendable {
	let id: String
	let name: String
	let path: String
	let environmentSummaries: [VaultProjectEnvironmentSummary]
}

private struct VaultProjectIndexMarker: Codable, Equatable {
	let schemaVersion: Int
	let storageId: String
	var activeShards: [Int]
	var writableShard: Int?

	private enum CodingKeys: String, CodingKey {
		case schemaVersion
		case storageId
		case activeShards
		case writableShard
	}

	init(schemaVersion: Int, storageId: String, activeShards: [Int], writableShard: Int?) {
		self.schemaVersion = schemaVersion
		self.storageId = storageId
		self.activeShards = activeShards
		self.writableShard = writableShard
	}

	init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
		storageId = try container.decode(String.self, forKey: .storageId)
		activeShards = try container.decode([Int].self, forKey: .activeShards)
		writableShard = try container.decodeIfPresent(Int.self, forKey: .writableShard)
	}

	func encode(to encoder: Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(schemaVersion, forKey: .schemaVersion)
		try container.encode(storageId, forKey: .storageId)
		try container.encode(activeShards, forKey: .activeShards)
		try container.encode(writableShard, forKey: .writableShard)
	}
}

private struct VaultProjectMetadataRecord: Codable, Equatable {
	let schemaVersion: Int
	let storageId: String
	let id: String
	var name: String
	var path: String
	let discoveryShard: Int
	var environmentSummaries: [VaultProjectEnvironmentSummary]

	var metadata: VaultProjectMetadata {
		VaultProjectMetadata(
			id: id,
			name: name,
			path: path,
			environmentSummaries: environmentSummaries
		)
	}
}

private struct VaultProjectDiscoveryShard: Codable, Equatable {
	let schemaVersion: Int
	let storageId: String
	let shard: Int
	var ids: [String]
}

private struct VaultProjectIndexState {
	var marker: VaultProjectIndexMarker
	var markerData: Data
}

private struct VaultProjectMetadataSnapshot {
	let record: VaultProjectMetadataRecord
	let data: Data
}

private struct VaultProjectDiscoverySnapshot {
	let envelope: VaultProjectDiscoveryShard
	let data: Data
}

// MARK: - Environments Wrapper

private struct EnvironmentsWrapper: Codable {
	let environments: [String: [String: String]]
}

fileprivate struct PreparedProjectPayload {
	let data: Data
	let environmentSummaries: [VaultProjectEnvironmentSummary]
}

// MARK: - Implementation

/// Keychain-backed vault storage.
///
/// The versioned index uses one marker, one metadata item per vault, and bounded discovery shards.
/// Each vault payload remains in the `{vault-id}` account.
///
/// This design avoids `kSecMatchLimitAll` which is unreliable in some macOS contexts.
final class KeychainService: KeychainServiceProtocol, @unchecked Sendable {
	private static let projectIndexMarkerAccount = VaultKeychainRecordContract.projectIndexMarkerAccount
	private static let projectMetadataPrefix = VaultKeychainRecordContract.projectMetadataPrefix
	private static let projectDiscoveryPrefix = VaultKeychainRecordContract.projectDiscoveryPrefix
	private static let projectIndexSchemaVersion = VaultKeychainRecordContract.projectIndexSchemaVersion
	private static let projectDiscoveryShardCount = 1_024
	private static let maximumProjectDiscoveryShardSize = 128

	private let store: SharedKeychainStore
	private let folderLinks: any CLIFolderLinkStoring

	func takeHistoryOutcomes() -> [String: VaultHistoryOutcome] {
		store.takeHistoryOutcomes()
	}

	func historyStateResult(vaultId: String) -> Result<VaultHistoryState, KeychainError> {
		withHistory(vaultId, .maintenance) { try HistoryOperations.state(store, vaultId: vaultId) }
	}

	func historyUsageResult() -> Result<VaultHistoryUsage?, KeychainError> {
		historyResult { try store.historyUsage() }
	}

	func historyTimelineResult(vaultId: String, filter: HistoryEngine.Filter?) -> Result<HistoryEngine.Timeline?, KeychainError> {
		withHistory(vaultId, .readExcludingOverrides) { try HistoryOperations.timeline(store, vaultId: vaultId, filter: filter) }
	}

	func historyKeyChangesResult(
		vaultId: String, key: String, environments: [String], limit: Int
	) -> Result<[String: [HistoryEngine.Entry]], KeychainError> {
		withHistory(vaultId, .readExcludingOverrides) {
			try HistoryOperations.keyChanges(store, vaultId: vaultId, key: key, environments: environments, limit: limit)
		}
	}

	func historyOverviewResult(vaultId: String, filter: HistoryEngine.Filter?) -> Result<VaultHistoryOverview, KeychainError> {
		withHistory(vaultId, .maintenance) {
			try store.authorizeCompanion(vaultId: vaultId, .readExcludingOverrides)
			let overview = try HistoryOperations.overview(store, vaultId: vaultId, filter: filter)
			return VaultHistoryOverview(state: overview.state, timeline: overview.timeline)
		}
	}

	func historyRevealResult(vaultId: String, ids: [String]) -> Result<HistoryEngine.Answer<[HistoryEngine.Entry]>, KeychainError> {
		withHistory(vaultId, .readExcludingOverrides) { try HistoryOperations.reveal(store, vaultId: vaultId, ids: ids) }
	}

	func historyRollbackPlanResult(vaultId: String, target: HistoryEngine.RollbackTarget) -> Result<HistoryEngine.Answer<HistoryEngine.Plan>, KeychainError> {
		withHistory(vaultId, .readExcludingOverrides) { try HistoryOperations.planRollback(store, vaultId: vaultId, target: target) }
	}

	func historyRolledBackEnvironmentsResult(
		vaultId: String,
		target: HistoryEngine.RollbackTarget,
		fingerprint: String,
		skipped: [(environment: Int, row: Int)],
		keepEmpty: [Int]
	) -> Result<HistoryOperations.RolledBack, KeychainError> {
		withHistory(vaultId, .write) {
			try HistoryOperations.rolledBackEnvironments(
				store, vaultId: vaultId, target: target, fingerprint: fingerprint, skipped: skipped, keepEmpty: keepEmpty)
		}
	}

	func historyRemovalReviewResult(
		vaultId: String, entry: String, environment: String, key: String, side: String
	) -> Result<HistoryEngine.Review, KeychainError> {
		withHistory(vaultId, .readExcludingOverrides) {
			try HistoryOperations.reviewRemoval(store, vaultId: vaultId, entry: entry, environment: environment, key: key, side: side)
		}
	}

	func removeFromHistoryResult(vaultId: String, review: HistoryEngine.Review, selection: [Int]) -> Result<Void, KeychainError> {
		withHistory(vaultId, .write) { try HistoryOperations.remove(store, vaultId: vaultId, review: review, selection: selection) }
	}

	func setHistoryEnabledResult(vaultId: String, enabled: Bool) -> Result<Void, KeychainError> {
		withHistory(vaultId, .maintenance) { try HistoryOperations.setEnabled(store, vaultId: vaultId, enabled: enabled) }
	}

	func maintainAfterUnlockResult(
		raisingHistoryRings raising: Bool
	) -> (companion: Result<CompanionMaintenance, KeychainError>, history: Result<HistoryOperations.Upkeep, KeychainError>) {
		var companion: Result<CompanionMaintenance, KeychainError> = .failure(.accessDenied)
		var history: Result<HistoryOperations.Upkeep, KeychainError> = .failure(.accessDenied)
		do {
			try VaultKeychainTransactionLock.withLock {
				companion = maintainCompanionStorage()
				history = historyUpkeepResult(raising: raising)
			}
		} catch let error as KeychainStoreError {
			let failure = keychainError(from: error)
			return (.failure(failure), .failure(failure))
		} catch {
			return (.failure(.unexpectedStatus(errSecInternalComponent)), .failure(.unexpectedStatus(errSecInternalComponent)))
		}
		return (companion, history)
	}

	func historyUpkeepResult(raising: Bool) -> Result<HistoryOperations.Upkeep, KeychainError> {
		historyResult {
			try VaultKeychainTransactionLock.withLock {
				try store.recoverVaultTransaction()
				return try HistoryOperations.upkeep(store, raising: raising)
			}
		}
	}

	/// Runs a history operation in the transaction lock, authorized against
	/// the project's marker as values operations are.
	private func withHistory<T>(
		_ vaultId: String,
		_ operation: SharedKeychainStore.CompanionOperation,
		_ body: () throws -> T
	) -> Result<T, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		return historyResult {
			try VaultKeychainTransactionLock.withLock {
				try store.authorizeCompanion(vaultId: vaultId, operation)
				return try body()
			}
		}
	}

	/// A history operation's result, its errors as the app reports them.
	private func historyResult<T>(_ body: () throws -> T) -> Result<T, KeychainError> {
		do {
			return .success(try body())
		} catch let failure as HistoryEngine.Failure {
			return .failure(.history(code: failure.code, message: failure.message))
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	/// Whether values writes are recorded in local history; see
	/// `SharedKeychainStore.recordsHistory`.
	var recordsHistory: Bool {
		get { store.recordsHistory }
		set { store.recordsHistory = newValue }
	}
	private let appItemBackends: [AppKeychainStore: any AppKeychainItemBackend]

	init() {
		let sharedAuth = KeychainAuthenticationContext()
		let sharedBackend = SecurityKeychainStoreBackend(authentication: sharedAuth)
		let brokerBackend = BrokerKeychainBackend(
			service: LPMHome.current.service(VaultConstants.brokerKeychainService),
			authentication: sharedAuth
		)
		self.store = SharedKeychainStore(
			service: LPMHome.current.service(VaultConstants.keychainService),
			backend: sharedBackend,
			brokerStore: BrokerKeychainStore(backend: brokerBackend)
		)
		self.folderLinks = KeychainCLIFolderLinks(home: .current)
		self.appItemBackends = Dictionary(uniqueKeysWithValues: AppKeychainStore.allCases.map {
			($0, AppKeychainBackend(service: $0.service(in: .current)))
		})
	}

	/// An app store without a backend in `appItemBackends` is unavailable,
	/// so tests never reach the real Keychain through it.
	/// Folder links default to memory, so tests never reach the Keychain
	/// through them.
	init(
		testingService: String,
		backend: any KeychainStoreBackend = SecurityKeychainStoreBackend(),
		brokerBackend: (any BrokerKeychainItemBackend)? = nil,
		appItemBackends: [AppKeychainStore: any AppKeychainItemBackend] = [:],
		folderLinks: any CLIFolderLinkStoring = MemoryCLIFolderLinks(),
		performanceCounters: VaultKeychainPerformanceCounters? = nil
	) {
		self.store = SharedKeychainStore(
			service: testingService,
			backend: backend,
			brokerStore: brokerBackend.map(BrokerKeychainStore.init(backend:)),
			performanceCounters: performanceCounters
		)
		self.folderLinks = folderLinks
		self.appItemBackends = appItemBackends
	}

	// MARK: - Public API

	func setAuthenticationContext(_ context: LAContext?) {
		store.setAuthenticationContext(context)
	}

	func cliAccessResult(vaultId: String) -> Result<VaultCliAccess, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		do { return .success(try store.cliAccess(account: vaultId)) }
		catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func cliAccessResults(vaultIds: [String]) -> Result<[String: VaultCliAccess], KeychainError> {
		guard vaultIds.allSatisfy(EnvValidation.isSafeVaultId) else { return .failure(.accessDenied) }
		do { return .success(try store.cliAccess(accounts: vaultIds)) }
		catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func readableCliAccess(vaultIds: [String]) -> Result<[String: VaultCliAccess], KeychainError> {
		let safe = vaultIds.filter(EnvValidation.isSafeVaultId)
		do { return .success(try store.cliAccessReadings(accounts: safe).compactMapValues { try? $0.get() }) }
		catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func existingVaultPayloads(vaultIds: [String]) -> Result<Set<String>, KeychainError> {
		guard vaultIds.allSatisfy(EnvValidation.isSafeVaultId) else { return .failure(.accessDenied) }
		do {
			let listing = try store.listing()
			return .success(Set(vaultIds.lazy.filter { listing[$0] != nil }))
		} catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	/// A project's recorded folder is resolved outside the lock, which a
	/// stalled volume could otherwise hold for every vault operation.
	func isCLIFolderLinkedResult(_ folder: String, vaultId: String) -> Result<Bool, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		return folderLinkResult {
			let (decided, recordedPath) = try VaultKeychainTransactionLock.withLock { () -> (Bool?, String?) in
				let decided = try CLIFolderLinks.decidedWithoutRecordedFolder(
					folder, vaultId: vaultId, holdsValues: { try store.listing()[vaultId] != nil }, in: folderLinks)
				return (decided, decided == nil ? recordedPathUnlocked(vaultId: vaultId) : nil)
			}
			if let decided { return decided }
			return CLIFolderLinks.isRecordedFolder(folder, recordedPath.map(CLIFolderLinks.realPath))
		}
	}

	/// Runs in the transaction lock the CLI takes, so neither loses the
	/// other's change to a record.
	func linkCLIFolderResult(
		_ folder: String, vaultId: String, unlinkingFrom previousVaultId: String?
	) -> Result<Void, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		// An ID the CLI can't use has no record to unlink the folder from.
		let previous = previousVaultId.flatMap { EnvValidation.isSafeVaultId($0) ? $0 : nil }
		return folderLinkResult {
			// The folders the projects record are read under the lock, resolved
			// outside it, and used under it again only for a project that still
			// has no record.
			let (recorded, previousRecorded) = try VaultKeychainTransactionLock.withLock {
				(try unrecordedFolderUnlocked(vaultId), try previous.map(unrecordedFolderUnlocked))
			}
			let resolved = recorded.resolved()
			let previousResolved = previousRecorded?.resolved()
			try VaultKeychainTransactionLock.withLock {
				try CLIFolderLinks.link(
					folder, to: cliProject(vaultId, recordedFolder: resolved),
					unlinkingFrom: previous.map { cliProject($0, recordedFolder: previousResolved ?? .hadRecord) },
					in: folderLinks)
			}
		}
	}

	/// What a first pass under the lock found of a project's recorded folder.
	private enum RecordedFolder {
		/// The project had a link record, so its recorded folder wasn't read.
		case hadRecord
		/// The project had none; the folder it records, as written.
		case unrecorded(String?)

		/// Resolves the folder, outside the lock.
		func resolved() -> RecordedFolder {
			guard case .unrecorded(let path) = self else { return self }
			return .unrecorded(path.map(CLIFolderLinks.realPath))
		}
	}

	/// What the CLI's rule reads of a project without a link record, with its
	/// recorded folder resolved by a first pass. Call it in the transaction
	/// lock. A project whose record was deleted since that pass has its
	/// folder read and resolved here, in the lock, which only that race asks.
	///
	/// Values count here only in the Keychain. The CLI also counts a vault
	/// file it hasn't moved into the Keychain, which the app never reads or
	/// lists, so a project held only that way isn't one the app links.
	private func cliProject(_ vaultId: String, recordedFolder: RecordedFolder) -> CLIFolderLinkProject {
		CLIFolderLinkProject(
			vaultId: vaultId,
			holdsValues: { [store] in try store.listing()[vaultId] != nil },
			recordedFolder: { [self] in
				switch recordedFolder {
				case .unrecorded(let folder): folder
				case .hadRecord: recordedPathUnlocked(vaultId: vaultId).map(CLIFolderLinks.realPath)
				}
			}
		)
	}

	/// The folder a project without a link record records, as written, read
	/// in the lock.
	private func unrecordedFolderUnlocked(_ vaultId: String) throws -> RecordedFolder {
		guard try folderLinks.data(vaultId: vaultId) == nil else { return .hadRecord }
		return .unrecorded(recordedPathUnlocked(vaultId: vaultId))
	}

	/// The folder `vaultId`'s metadata records, as written, read without
	/// creating the project index. A record that can't be read, or a folder
	/// that isn't absolute, names none, as the CLI takes it.
	private func recordedPathUnlocked(vaultId: String) -> String? {
		guard let marker = try? readItemThrowing(account: Self.projectIndexMarkerAccount),
			let state = try? decodeProjectIndexMarker(marker),
			let snapshot = try? readProjectMetadataRecordThrowing(vaultId: vaultId, state: state)
		else { return nil }
		let path = snapshot.record.metadata.path
		return path.hasPrefix("/") ? path : nil
	}

	private func folderLinkResult<T>(_ body: () throws -> T) -> Result<T, KeychainError> {
		do {
			return .success(try body())
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch is CLIFolderLinkRecordError {
			return .failure(.encodingFailed)
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func setCliAccess(vaultId: String, access: VaultCliAccess) -> Result<VaultCliAccess, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		do {
			let saved = try store.setProjectCliAccess(vaultId: vaultId, access: access)
			guard saved == access else { throw KeychainStoreError.integrityValidationFailed }
			return .success(saved)
		} catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func withKeychainTransaction<T>(_ operation: () -> T) -> Result<T, KeychainError> {
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				try store.recoverVaultTransaction()
				return operation()
			})
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func listProjectMetadataResult() -> Result<[VaultProjectMetadata], KeychainError> {
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				try readProjectMetadataThrowing()
			})
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func projectMetadataResult(vaultId: String) -> Result<VaultProjectMetadata?, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				try readProjectMetadataRecordThrowing(vaultId: vaultId, state: try ensureProjectIndexThrowing())?.record.metadata
			})
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func projectStatesResult(vaultIds: [String]) -> Result<VaultProjectStates, KeychainError> {
		projectStatesResult(vaultIds: vaultIds, consumeResumeNotices: true)
	}

	func projectStatesResult(vaultIds: [String], consumeResumeNotices: Bool) -> Result<VaultProjectStates, KeychainError> {
		guard vaultIds.allSatisfy(EnvValidation.isSafeVaultId) else { return .failure(.accessDenied) }
		guard !vaultIds.isEmpty else { return .success(VaultProjectStates(cliAccess: [:], companion: [:])) }
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				let listing = try store.listing()
				let names = try store.companionNames()
				var states = VaultProjectStates(cliAccess: [:], companion: [:])
				var cliAccess = [String: VaultCliAccess](minimumCapacity: vaultIds.count)
				var companion: [String: CompanionEngine.Assessment] = [:]
				for vaultId in vaultIds {
					let reading = listing[vaultId]
					if case .success(let access)? = reading { cliAccess[vaultId] = access }
					let contradicts = if case .failure? = reading { true } else { false }
					guard names[vaultId] != nil || contradicts else { continue }
					do {
						companion[vaultId] = try store.displayAssessment(vaultId: vaultId)
					} catch KeychainStoreError.companion(.unfinished(let reason)) {
						companion[vaultId] = try store.unresumedAssessment(vaultId: vaultId)
						states.unfinished[vaultId] = reason
					}
				}
				states = VaultProjectStates(
					cliAccess: cliAccess, companion: companion, unfinished: states.unfinished,
					resumed: consumeResumeNotices ? store.takeResumeNotices() : [:])
				return states
			})
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func takeResumeNotices() -> [String: CompanionEngine.Plan.Notice] {
		store.takeResumeNotices()
	}

	func repairCompanionData(vaultId: String, reviewed: CompanionEngine.Assessment) -> Result<CompanionRepairOutcome, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				try store.repairCompanionData(vaultId: vaultId, reviewed: reviewed)
				do {
					return .repaired(try store.displayAssessment(vaultId: vaultId))
				} catch {
					keychainLogger.error("Couldn’t read an env project’s newer data after repairing it: \(error.localizedDescription, privacy: .public)")
					return .repairedStateUnknown
				}
			})
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func maintainCompanionStorage() -> Result<CompanionMaintenance, KeychainError> {
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				let brokerListing = try store.brokerStore?.listing()
				let orphans = try store.collectCompanionOrphans(brokerListing: brokerListing)
				let postOrphanBrokerListing = orphans > 0 ? nil : brokerListing
				let reconciled = try store.reconcileCompanionAndBrokerAccess(brokerListing: postOrphanBrokerListing)
				return CompanionMaintenance(
					orphanDeletions: orphans,
					accessFixes: reconciled.accessFixes,
					restoredProtectionProjects: reconciled.restoredProtectionProjects
				)
			})
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func authorizeValuesLeaving(vaultId: String) -> Result<Void, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		do {
			return .success(try store.authorizeCompanion(vaultId: vaultId, .readExcludingOverrides))
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func getProjectResult(vaultId: String) -> Result<VaultProject?, KeychainError> {
		do {
			return try VaultKeychainTransactionLock.withLock { try readProjectUnlocked(vaultId: vaultId) }
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func getProjectResultWithoutPrompting(vaultId: String) -> Result<VaultProject?, KeychainError> {
		do {
			return try store.withoutApprovalPrompts { try readProjectUnlocked(vaultId: vaultId) }
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	private func readProjectUnlocked(vaultId: String) throws -> Result<VaultProject?, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else {
			return .failure(.accessDenied)
		}
		let state = try ensureProjectIndexThrowing()
		guard let entry = try readProjectMetadataRecordThrowing(
			vaultId: vaultId,
			state: state
		)?.record else {
			return .success(nil)
		}
		try store.authorizeCompanion(vaultId: vaultId, .readExcludingOverrides)
		guard let data = try store.read(account: vaultId) else {
			return .failure(.itemNotFound)
		}
		return .success(VaultProject(
			id: entry.id,
			name: entry.name,
			path: entry.path,
			environments: try Self.decodeEnvironments(data)
		))
	}

	/// Creates a new env project without ever updating an existing Keychain
	/// account. This is the import boundary shared with the Rust CLI.
	func createEnvironments(
		vaultId: String,
		projectName: String,
		projectPath: String,
		environments: [String: [String: String]],
		source: VaultHistorySource
	) -> KeychainResult {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		let environments = Self.normalizedEnvironments(environments)
		guard EnvValidation.areValidEnvironments(environments) else {
			return .failure(.encodingFailed)
		}
		guard let payload = try? prepareProjectPayload(environments: environments) else {
			return .failure(.encodingFailed)
		}
		guard payload.data.count <= VaultConstants.maxVaultSizeWarning else {
			return .failure(.dataTooLarge(payload.data.count))
		}

		do {
			return try VaultKeychainTransactionLock.withLock {
				try store.authorizeCompanion(vaultId: vaultId, .write)
				try createProjectRecordsThrowing(
					vaultId: vaultId,
					projectName: projectName,
					projectPath: projectPath,
					payload: payload,
					requirePayloadAbsent: true,
					source: source
				)
				if payload.data.count > VaultConstants.maxVaultSizeWarning * 9 / 10 {
					return .successWithWarning(
						"Env project is approaching size limit (\(payload.data.count) bytes)")
				}
				return .success
			}
		} catch let error as KeychainStoreError where error.statusCode == errSecDuplicateItem {
			return .failure(.duplicateItem)
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func applyVaultTransaction(
		project: VaultProjectKeychainMutation?,
		data mutations: [VaultKeychainMutation]
	) -> KeychainResult {
		do {
			// The caller's own records only: a project's values and newer data
			// go through the calls that gate them.
			guard try mutations.allSatisfy({ try !isGatedAccount($0.account) }) else {
				return .failure(.accessDenied)
			}
			return try VaultKeychainTransactionLock.withLock {
				let warning: String?
				switch project {
				case .create(let project, let source):
					let normalized = Self.normalizedEnvironments(project.environments)
					let payload = try prepareProjectPayload(project, normalizedEnvironments: normalized)
					try store.authorizeCompanion(vaultId: project.id, .write)
					try store.validateRawWriteAgainstBrokerUnlocked(
						vaultId: project.id,
						environments: normalized
					)
					try createProjectRecordsThrowing(
						vaultId: project.id,
						projectName: project.name,
						projectPath: project.path,
						payload: payload,
						requirePayloadAbsent: true,
						source: source,
						additionalMutations: mutations
					)
					warning = projectSizeWarning(payload.data.count)
				case .upsert(let project, let source):
					let normalized = Self.normalizedEnvironments(project.environments)
					let payload = try prepareProjectPayload(project, normalizedEnvironments: normalized)
					try store.authorizeCompanion(vaultId: project.id, .write)
					try store.validateRawWriteAgainstBrokerUnlocked(
						vaultId: project.id,
						environments: normalized
					)
					try upsertProjectRecordsThrowing(
						vaultId: project.id,
						projectName: project.name,
						projectPath: project.path,
						payload: payload,
						source: source,
						additionalMutations: mutations
					)
					warning = projectSizeWarning(payload.data.count)
				case .update(let vaultId, let environments, let source):
					guard EnvValidation.isSafeVaultId(vaultId) else {
						return .failure(.accessDenied)
					}
					let normalized = Self.normalizedEnvironments(environments)
					guard EnvValidation.areValidEnvironments(normalized) else {
						return .failure(.encodingFailed)
					}
					let payload = try prepareProjectPayload(environments: normalized)
					guard payload.data.count <= VaultConstants.maxVaultSizeWarning else {
						return .failure(.dataTooLarge(payload.data.count))
					}
					try store.authorizeCompanion(vaultId: vaultId, .write)
					try store.validateRawWriteAgainstBrokerUnlocked(vaultId: vaultId, environments: normalized)
					try updateProjectPayloadThrowing(
						vaultId: vaultId,
						payload: payload,
						source: source,
						additionalMutations: mutations
					)
					warning = projectSizeWarning(payload.data.count)
				case .rename(let vaultId, let name):
					guard EnvValidation.isSafeVaultId(vaultId) else {
						return .failure(.accessDenied)
					}
					try store.authorizeCompanion(vaultId: vaultId, .maintenance)
					try renameProjectRecordThrowing(vaultId: vaultId, name: name, additionalMutations: mutations)
					warning = nil
				case .delete(let vaultId, let deletePayload):
					guard EnvValidation.isSafeVaultId(vaultId) else {
						return .failure(.accessDenied)
					}
					// Links go first: a project that comes back under this ID,
					// as a pull brings it back, starts without its old folders.
					if deletePayload {
						try folderLinks.delete(vaultId: vaultId)
					}
					try removeProjectRecordsThrowing(
						vaultId: vaultId,
						deletePayload: deletePayload,
						additionalMutations: mutations
					)
					warning = nil
				case nil:
					try store.applyVaultTransaction(mutations, history: nil)
					warning = nil
				}
				return warning.map(KeychainResult.successWithWarning) ?? .success
			}
		} catch let error as KeychainStoreError where error.statusCode == errSecDuplicateItem {
			return .failure(.duplicateItem)
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.encodingFailed)
		}
	}

	// Generic data storage, for the store's own records: values and companion
	// records go through the calls that apply the companion gate.
	func readDataResult(account: String) -> Result<Data?, KeychainError> {
		readDataResult(account: account, useListingCache: false)
	}

	func readSnapshotDataResult(account: String) -> Result<Data?, KeychainError> {
		readDataResult(account: account, useListingCache: true)
	}

	private func readDataResult(account: String, useListingCache: Bool) -> Result<Data?, KeychainError> {
		do {
			guard try !isGatedAccount(account) else { return .failure(.accessDenied) }
			return .success(try store.read(account: account, useListingCache: useListingCache))
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	@discardableResult
	func writeData(account: String, data: Data) -> Bool {
		guard (try? isGatedAccount(account)) == false else { return false }
		return writeItem(account: account, data: data)
	}

	@discardableResult
	func deleteData(account: String) -> Bool {
		do {
			guard try !isGatedAccount(account) else { return false }
			_ = try store.delete(account: account)
			return true
		} catch {
			return false
		}
	}

	func readAppItem(_ store: AppKeychainStore, account: String) -> Result<Data?, KeychainError> {
		appItems(store) { try $0.read(account: account) }
	}

	func writeAppItem(_ store: AppKeychainStore, account: String, data: Data) -> Result<Void, KeychainError> {
		appItems(store) { try $0.write(account: account, data: data) }
	}

	func insertAppItem(_ store: AppKeychainStore, account: String, data: Data) -> Result<Bool, KeychainError> {
		appItems(store) { try $0.insert(account: account, data: data) }
	}

	func deleteAppItem(_ store: AppKeychainStore, account: String) -> Result<Void, KeychainError> {
		appItems(store) { try $0.delete(account: account) }
	}

	func appItemAccounts(_ store: AppKeychainStore) -> Result<[String], KeychainError> {
		appItems(store) { try $0.accounts() }
	}

	func enableProtectionResult(vaultId: String, record: ProtectionRecord, home: LPMHome) -> Result<ProtectionRecord, KeychainError> {
		do { return .success(try store.enableProtection(vaultId: vaultId, record: record, home: home)) }
		catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func disableProtectionResult(vaultId: String) -> Result<Void, KeychainError> {
		do { return .success(try store.disableProtection(vaultId: vaultId)) }
		catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func protectionRecordResult(vaultId: String) -> Result<ProtectionRecord?, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				try store.ensureRecoveredUnlocked()
				return try store.effectiveProtectionUnlocked(vaultId: vaultId)
			})
		} catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch let error as BrokeredEngine.Failure { return .failure(.brokered(code: error.code, message: error.message)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func brokerBindingsResult(vaultId: String) -> Result<ProjectBindingsRecord?, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				try store.ensureRecoveredUnlocked()
				return try store.brokerStore?.readBindings(vaultId: vaultId)?.record
			})
		} catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch let error as BrokeredEngine.Failure { return .failure(.brokered(code: error.code, message: error.message)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func personalOverridePresenceResult(vaultId: String) -> Result<[String: PersonalOverrideKeyPresence], KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				try store.ensureRecoveredUnlocked()
				return try store.personalOverridePresenceUnlocked(vaultId: vaultId)
			})
		} catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch let error as OverridesEngine.Failure { return .failure(.brokered(code: error.code, message: error.message)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func selectedProjectBundleResult(vaultId: String) -> VaultSelectedProjectBundle {
		guard EnvValidation.isSafeVaultId(vaultId) else {
			return VaultSelectedProjectBundle(
				project: .failure(.accessDenied),
				cliAccess: .failure(.accessDenied),
				protection: .failure(.accessDenied),
				bindings: .failure(.accessDenied)
			)
		}
		do {
			return try VaultKeychainTransactionLock.withLock {
				try store.ensureRecoveredUnlocked()
				let projectResult: Result<VaultProject?, KeychainError>
				var cliAccessResult: Result<VaultCliAccess, KeychainError>?
				do {
					let state = try ensureProjectIndexThrowing()
					if let entry = try readProjectMetadataRecordThrowing(vaultId: vaultId, state: state)?.record {
						try store.authorizeCompanion(vaultId: vaultId, .readExcludingOverrides)
						if let read = try store.readWithAccessReadingUnlocked(account: vaultId) {
							cliAccessResult = read.access.mapError(keychainError(from:))
							projectResult = .success(VaultProject(
								id: entry.id,
								name: entry.name,
								path: entry.path,
								environments: try Self.decodeEnvironments(read.data)
							))
						} else {
							projectResult = .failure(.itemNotFound)
						}
					} else {
						projectResult = .success(nil)
					}
				} catch let error as KeychainStoreError {
					projectResult = .failure(keychainError(from: error))
				} catch let error as KeychainError {
					projectResult = .failure(error)
				} catch {
					projectResult = .failure(.unexpectedStatus(errSecInternalComponent))
				}

				let resolvedCliAccess: Result<VaultCliAccess, KeychainError>
				if let cliAccessResult {
					resolvedCliAccess = cliAccessResult
				} else {
					do {
						resolvedCliAccess = .success(try store.cliAccess(account: vaultId))
					} catch let error as KeychainStoreError {
						resolvedCliAccess = .failure(keychainError(from: error))
					} catch {
						resolvedCliAccess = .failure(.unexpectedStatus(errSecInternalComponent))
					}
				}

				let protection: Result<ProtectionRecord?, KeychainError>
				do {
					protection = .success(try store.effectiveProtectionUnlocked(vaultId: vaultId))
				} catch let error as KeychainStoreError {
					protection = .failure(keychainError(from: error))
				} catch let error as BrokeredEngine.Failure {
					protection = .failure(.brokered(code: error.code, message: error.message))
				} catch {
					protection = .failure(.unexpectedStatus(errSecInternalComponent))
				}

				let bindings: Result<ProjectBindingsRecord?, KeychainError>
				do {
					bindings = .success(try store.brokerStore?.readBindings(vaultId: vaultId)?.record)
				} catch let error as KeychainStoreError {
					bindings = .failure(keychainError(from: error))
				} catch let error as BrokeredEngine.Failure {
					bindings = .failure(.brokered(code: error.code, message: error.message))
				} catch {
					bindings = .failure(.unexpectedStatus(errSecInternalComponent))
				}

				return VaultSelectedProjectBundle(
					project: projectResult,
					cliAccess: resolvedCliAccess,
					protection: protection,
					bindings: bindings
				)
			}
		} catch let error as KeychainStoreError {
			let mapped = keychainError(from: error)
			return VaultSelectedProjectBundle(
				project: .failure(mapped),
				cliAccess: .failure(mapped),
				protection: .failure(mapped),
				bindings: .failure(mapped)
			)
		} catch {
			let mapped = KeychainError.unexpectedStatus(errSecInternalComponent)
			return VaultSelectedProjectBundle(
				project: .failure(mapped),
				cliAccess: .failure(mapped),
				protection: .failure(mapped),
				bindings: .failure(mapped)
			)
		}
	}

	func protectionAndBrokerStateResult(
		vaultId: String
	) -> (protection: Result<ProtectionRecord?, KeychainError>, bindings: Result<ProjectBindingsRecord?, KeychainError>) {
		guard EnvValidation.isSafeVaultId(vaultId) else {
			return (protection: .failure(.accessDenied), bindings: .failure(.accessDenied))
		}
		do {
			return try VaultKeychainTransactionLock.withLock {
				let protection: Result<ProtectionRecord?, KeychainError>
				do {
					try store.ensureRecoveredUnlocked()
					protection = .success(try store.effectiveProtectionUnlocked(vaultId: vaultId))
				} catch let error as KeychainStoreError {
					protection = .failure(keychainError(from: error))
				} catch let error as BrokeredEngine.Failure {
					protection = .failure(.brokered(code: error.code, message: error.message))
				} catch {
					protection = .failure(.unexpectedStatus(errSecInternalComponent))
				}

				let bindings: Result<ProjectBindingsRecord?, KeychainError>
				do {
					try store.ensureRecoveredUnlocked()
					bindings = .success(try store.brokerStore?.readBindings(vaultId: vaultId)?.record)
				} catch let error as KeychainStoreError {
					bindings = .failure(keychainError(from: error))
				} catch let error as BrokeredEngine.Failure {
					bindings = .failure(.brokered(code: error.code, message: error.message))
				} catch {
					bindings = .failure(.unexpectedStatus(errSecInternalComponent))
				}

				return (protection: protection, bindings: bindings)
			}
		} catch let error as KeychainStoreError {
			let mapped = keychainError(from: error)
			return (protection: .failure(mapped), bindings: .failure(mapped))
		} catch {
			let mapped = KeychainError.unexpectedStatus(errSecInternalComponent)
			return (protection: .failure(mapped), bindings: .failure(mapped))
		}
	}

	func hasBrokeredBindingsResult(vaultId: String) -> Result<Bool, KeychainError> {
		guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				try store.ensureRecoveredUnlocked()
				if let brokerStore = store.brokerStore {
					let pendingAccount = SharedKeychainStore.pendingConversionAccount(vaultId: vaultId)
					if try brokerStore.backend.read(account: pendingAccount) != nil {
						return true
					}
					if let bindings = try brokerStore.readBindings(vaultId: vaultId), !bindings.record.bindings.isEmpty {
						return true
					}
				}
				if let marker = try store.markerUnlocked(vaultId) {
					// Fail closed if a stored marker cannot be parsed.
					guard let parsed = try? LPMConfigJSON(parsing: marker, rejectDuplicateKeys: true),
						case .object(let features)? = parsed["features"]
					else {
						return true
					}
					if features.contains(where: { $0.key == ProtectionMarkerPlanner.brokeredFeatureName }) {
						return true
					}
				}
				return false
			})
		} catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch let error as BrokeredEngine.Failure { return .failure(.brokered(code: error.code, message: error.message)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func convertToBrokeredResult(_ request: VaultBrokerConversionRequest) -> Result<VaultBrokerConversionResult, KeychainError> {
		do {
			return .success(try store.convertToBrokered(request))
		} catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch let error as BrokeredEngine.Failure { return .failure(.brokered(code: error.code, message: error.message)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func updateBrokeredBindingResult(vaultId: String, binding: ProjectBindingsRecord.BindingRecord) -> Result<ProjectBindingsRecord, KeychainError> {
		do { return .success(try store.updateBrokeredBinding(vaultId: vaultId, binding: binding)) }
		catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func replaceBrokeredCredentialResult(
		vaultId: String,
		bindingId: String,
		newSecret: SecretBytes,
		updatedBinding: ProjectBindingsRecord.BindingRecord? = nil
	) -> Result<ProjectBindingsRecord, KeychainError> {
		do {
			return .success(
				try store.replaceBrokeredCredential(
					vaultId: vaultId,
					bindingId: bindingId,
					newSecret: newSecret,
					updatedBinding: updatedBinding
				)
			)
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func revealBrokeredCredentialResult(vaultId: String, bindingId: String) -> Result<SecretBytes, KeychainError> {
		do { return .success(try store.revealBrokeredCredential(vaultId: vaultId, bindingId: bindingId)) }
		catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func removeBrokeredBindingResult(vaultId: String, bindingId: String) -> Result<Void, KeychainError> {
		do { return .success(try store.removeBrokeredBinding(vaultId: vaultId, bindingId: bindingId)) }
		catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func backupBrokerCredentialsResult(vaultIds: [String]) -> Result<[BackupKeys.BrokerCredential], KeychainError> {
		guard let brokerStore = store.brokerStore else { return .success([]) }
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				try store.ensureRecoveredUnlocked()
				let brokerListing = try brokerStore.listing()
				guard !brokerListing.isEmpty else { return [] }
				let sortedBrokerKeys = Array(brokerListing.keys).sorted()
				let parsedBrokerAccounts = try BrokeredEngine.accounts(parse: sortedBrokerKeys).parsed
				var bindingsVaultIds = Set<String>()
				for entry in parsedBrokerAccounts {
					if let entry, entry.role == .bindings, let id = entry.vaultId {
						bindingsVaultIds.insert(id)
					}
				}
				guard !bindingsVaultIds.isEmpty else { return [] }
				var collected: [BackupKeys.BrokerCredential] = []
				for vaultId in vaultIds.sorted() where EnvValidation.isSafeVaultId(vaultId) && bindingsVaultIds.contains(vaultId) {
					guard let bindings = try brokerStore.readBindings(vaultId: vaultId),
						!bindings.record.bindings.isEmpty
					else { continue }
					let hasActiveBinding = bindings.record.bindings.contains(where: \.isExposedInMirror)
					guard let creds = try brokerStore.readCredentials(vaultId: vaultId) else {
						if hasActiveBinding {
							throw KeychainStoreError.brokered(
								code: "brokered.invalid_credentials",
								message: "Broker credentials for \(vaultId) are missing."
							)
						}
						continue
					}
					_ = try BrokeredEngine.validateCredentials(vaultId: vaultId, bindings: bindings.raw, credentials: creds)
					let entries = try BrokeredEngine.extractBase64Credentials(from: creds)
					for entry in entries {
						collected.append(.init(vaultId: vaultId, bindingId: entry.bindingId, credential: entry.base64))
					}
				}
				return collected
			})
		} catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch let error as BrokeredEngine.Failure { return .failure(.brokered(code: error.code, message: error.message)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	func restoreProtectedProjectResult(
		vaultId: String,
		backupRawEnvironments: [String: [String: String]],
		finalRawEnvironments: [String: [String: String]],
		payload: VaultProtectedRestorePayload,
		isNewProject: Bool,
		isListedCreate: Bool,
		preflightValues: () -> VaultRestoreWriteResult?,
		writeValues: () -> VaultRestoreWriteResult
	) -> VaultRestoreWriteResult {
		do {
			return try store.executeFourStageProtectedRestore(
				vaultId: vaultId,
				backupRawEnvironments: backupRawEnvironments,
				finalRawEnvironments: finalRawEnvironments,
				payload: payload,
				isNewProject: isNewProject,
				preflightValues: preflightValues,
				writeValues: writeValues,
				snapshotPriorMetadata: {
					guard !isNewProject else { return nil }
					guard let markerData = try self.readItemThrowing(account: Self.projectIndexMarkerAccount) else {
						return nil
					}
					let state = try self.decodeProjectIndexMarker(markerData)
					let account = self.projectMetadataAccount(storageID: state.marker.storageId, vaultId: vaultId)
					guard let data = try self.readItemThrowing(account: account) else { return nil }
					return .write(account: account, data: data)
				},
				snapshotPriorIndexTargets: {
					guard isListedCreate else { return [] }
					guard let markerData = try self.readItemThrowing(account: Self.projectIndexMarkerAccount) else {
						return []
					}
					let state = try self.decodeProjectIndexMarker(markerData)
					var accounts = [
						Self.projectIndexMarkerAccount,
						self.projectMetadataAccount(storageID: state.marker.storageId, vaultId: vaultId),
					]
					if let selected = try? self.selectProjectDiscoveryShard(vaultId: vaultId, state: state) {
						accounts.append(self.projectDiscoveryAccount(storageID: state.marker.storageId, shard: selected.shard))
					} else if let writable = state.marker.writableShard {
						accounts.append(self.projectDiscoveryAccount(storageID: state.marker.storageId, shard: writable))
					}
					return accounts
				},
				rollbackListedCreateIndexAndPayload: isListedCreate ? {
					try self.rollbackListedCreateIndexAndPayloadThrowing(vaultId: vaultId)
				} : nil
			)
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch let error as BrokeredEngine.Failure {
			return .failure(.brokered(code: error.code, message: error.message))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func writePairingAllowanceResult(code: String, principal: String, origin: String, expiresAt: UInt64) -> Result<Void, KeychainError> {
		do {
			try store.writePairingAllowance(code: code, principal: principal, origin: origin, expiresAt: expiresAt)
			return .success(())
		} catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}

	private func appItems<T>(
		_ store: AppKeychainStore,
		_ operation: (any AppKeychainItemBackend) throws -> T
	) -> Result<T, KeychainError> {
		guard let backend = appItemBackends[store] else { return .failure(.unexpectedStatus(errSecUnimplemented)) }
		do { return .success(try operation(backend)) }
		catch let error as KeychainStoreError { return .failure(keychainError(from: error)) }
		catch { return .failure(.unexpectedStatus(errSecInternalComponent)) }
	}
	// MARK: - Data Save (shared)
	private func prepareProjectPayload(
		_ project: VaultProject,
		normalizedEnvironments: [String: [String: String]]? = nil
	) throws -> PreparedProjectPayload {
		guard EnvValidation.isSafeVaultId(project.id) else {
			throw KeychainStoreError.status(operation: "validate vault ID", code: errSecParam)
		}
		let environments = normalizedEnvironments ?? Self.normalizedEnvironments(project.environments)
		guard EnvValidation.areValidEnvironments(environments) else {
			throw KeychainStoreError.status(operation: "validate environments", code: errSecDecode)
		}
		let payload = try prepareProjectPayload(environments: environments)
		guard payload.data.count <= VaultConstants.maxVaultSizeWarning else {
			throw KeychainStoreError.dataTooLarge(payload.data.count)
		}
		return payload
	}

	private func prepareProjectPayload(
		environments: [String: [String: String]]
	) throws -> PreparedProjectPayload {
		PreparedProjectPayload(
			data: try JSONEncoder().encode(EnvironmentsWrapper(environments: environments)),
			environmentSummaries: environmentSummaries(environments)
		)
	}

	private func projectSizeWarning(_ size: Int) -> String? {
		size > VaultConstants.maxVaultSizeWarning * 9 / 10
			? "Env project is approaching size limit (\(size) bytes)"
			: nil
	}

	func backupInventoryResult() -> Result<VaultBackupInventory, KeychainError> {
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				let listed = Dictionary(uniqueKeysWithValues: try readProjectMetadataThrowing().map { ($0.id, $0) })
				let listing = try store.listing()
				let vaultIds = listing.keys.filter { !$0.hasPrefix("__") }
				let usable = vaultIds.filter(EnvValidation.isSafeVaultId).sorted()
				guard listed.keys.allSatisfy({ listing[$0] != nil }) else {
					throw KeychainStoreError.status(operation: "read indexed vault data", code: errSecItemNotFound)
				}
				let (readable, companion) = try backupCompanionNotesUnlocked(usable, listed: listed, listing: listing)
				let brokerListing = try store.brokerStore?.listing() ?? [:]
				// Parse broker accounts once in a single batch FFI call instead of 4N per-project calls.
				var brokerProtectionVaultIds = Set<String>()
				var brokerBindingsVaultIds = Set<String>()
				var pendingConversionVaultIds = Set<String>()
				if !brokerListing.isEmpty {
					let sortedBrokerKeys = Array(brokerListing.keys).sorted()
					let parsedBroker = try BrokeredEngine.accounts(parse: sortedBrokerKeys).parsed
					for (account, entry) in zip(sortedBrokerKeys, parsedBroker) {
						if let entry, let id = entry.vaultId {
							if entry.role == .protection { brokerProtectionVaultIds.insert(id) }
							if entry.role == .bindings { brokerBindingsVaultIds.insert(id) }
						} else if account.hasPrefix(SharedKeychainStore.pendingConversionAccountPrefix) {
							let encoded = account.dropFirst(SharedKeychainStore.pendingConversionAccountPrefix.count)
							var b64 = String(encoded).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
							let rem = b64.count % 4
							if rem != 0 { b64.append(String(repeating: "=", count: 4 - rem)) }
							if let raw = Data(base64Encoded: b64), let id = String(data: raw, encoding: .utf8) {
								pendingConversionVaultIds.insert(id)
							}
						}
					}
				}
				let hasAnySharedCompanion = listing.keys.contains { $0.hasPrefix("__vault_companion_") || $0.hasPrefix("__vault_features_") }
				let projects = try store.map(accounts: readable) { vaultId, data in
					guard let data, case .success(let cliAccess)? = listing[vaultId] else {
						throw KeychainStoreError.status(operation: "read vault data", code: errSecItemNotFound)
					}
					var stateUnknown = pendingConversionVaultIds.contains(vaultId)
					var sharedProtection: ProtectionRecord?
					var markerHasProtected = false
					var markerHasBrokered = false
					if hasAnySharedCompanion {
						let markerAccount = try CompanionEngine.markerAccount(vaultId: vaultId)
						let sharedProtectionAccount = try CompanionEngine.recordAccount(kind: ProtectionMarkerPlanner.protectionKind, vaultId: vaultId)
						if listing[sharedProtectionAccount] != nil {
							do { sharedProtection = try store.readSharedProtectionUnlocked(vaultId: vaultId) } catch { stateUnknown = true }
						}
						if listing[markerAccount] != nil {
							do {
								if let marker = try store.markerUnlocked(vaultId) {
									let parsed = try LPMConfigJSON(parsing: marker, rejectDuplicateKeys: true)
									if case .object(let features)? = parsed["features"] {
										markerHasProtected = features.contains { $0.key == ProtectionMarkerPlanner.featureName }
										markerHasBrokered = features.contains { $0.key == ProtectionMarkerPlanner.brokeredFeatureName }
									} else {
										stateUnknown = true
									}
								}
							} catch {
								stateUnknown = true
							}
						}
					}
					var brokerProtection: ProtectionRecord?
					if brokerProtectionVaultIds.contains(vaultId) {
						do { brokerProtection = try store.brokerStore?.readProtection(vaultId: vaultId) } catch { stateUnknown = true }
					}
					let effectiveProtection: ProtectionRecord? = {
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
					}()
					var brokerBindings: ProjectBindingsRecord?
					if brokerBindingsVaultIds.contains(vaultId) {
						do { brokerBindings = try store.brokerStore?.readBindings(vaultId: vaultId)?.record } catch { stateUnknown = true }
					}
					if markerHasProtected && effectiveProtection == nil { stateUnknown = true }
					if markerHasBrokered && (brokerBindings?.bindings.isEmpty ?? true) { stateUnknown = true }
					return VaultBackupProject(
						vaultId: vaultId,
						listing: listed[vaultId].map { VaultBackupProject.Listing(name: $0.name, folder: $0.path) },
						environments: try Self.decodeEnvironments(data),
						cliAccess: cliAccess,
						protection: effectiveProtection,
						brokerBindings: brokerBindings,
						protectionStateUnknown: stateUnknown
					)
				}
				return VaultBackupInventory(projects: projects, unusableItems: vaultIds.count - usable.count, companion: companion)
			})
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func backupCompanionNotesResult() -> Result<VaultBackupCompanionNotes, KeychainError> {
		do {
			return .success(try VaultKeychainTransactionLock.withLock {
				let listed = Dictionary(uniqueKeysWithValues: try readProjectMetadataThrowing().map { ($0.id, $0) })
				let listing = try store.listing()
				let usable = listing.keys.filter(EnvValidation.isSafeVaultId).sorted()
				return try backupCompanionNotesUnlocked(usable, listed: listed, listing: listing).notes
			})
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	/// Which of `vaultIds` a backup reads, and what it says about the others'
	/// newer data: a project whose newer data keeps its values on the Mac,
	/// or whose interrupted change can't be finished, is left out with why.
	private func backupCompanionNotesUnlocked(
		_ vaultIds: [String],
		listed: [String: VaultProjectMetadata],
		listing: [String: Result<VaultCliAccess, KeychainStoreError>]
	) throws -> (readable: [String], notes: VaultBackupCompanionNotes) {
		let names = try store.companionNames()
		var readable: [String] = []
		var notes = VaultBackupCompanionNotes()
		for vaultId in vaultIds {
			let projectNames = names[vaultId] ?? []
			let contradicts = if case .failure? = listing[vaultId] { true } else { false }
			guard !projectNames.isEmpty || contradicts else {
				readable.append(vaultId)
				continue
			}
			let backupListing = listed[vaultId].map { VaultBackupProject.Listing(name: $0.name, folder: $0.path) }
			let assessment: CompanionEngine.Assessment?
			do {
				assessment = try store.displayAssessment(vaultId: vaultId)
			} catch KeychainStoreError.companion(let refusal) {
				notes.excluded.append(VaultBackupExclusion(
					vaultId: vaultId, listing: backupListing, reason: refusal.backupReason(listed: backupListing != nil)))
				continue
			}
			guard let assessment else {
				readable.append(vaultId)
				continue
			}
			guard assessment.allows.readExcludingOverrides else {
				notes.excluded.append(VaultBackupExclusion(
					vaultId: vaultId, listing: backupListing,
					reason: CompanionRefusal(assessment).backupReason(listed: backupListing != nil)))
				continue
			}
			readable.append(vaultId)
			// Every backup leaves local history out, which the export sheet
			// says once, so it alone doesn't name a project. Format v2 carries
			// `protected` and `brokered` directly.
			let uncarried = assessment.features.filter {
				!CompanionEngine.localHistoryFeatures.contains($0.name)
					&& !CompanionEngine.carriedBackupFeatures.contains($0.name)
			}
			let records = projectNames.count - (assessment.marker == .absent ? 0 : 1)
			if !uncarried.isEmpty || (assessment.features.isEmpty && records > 0) { notes.withNewerData.insert(vaultId) }
		}
		return (readable, notes)
	}

	func storedVaultIdsResult() -> Result<Set<String>, KeychainError> {
		do {
			return .success(Set(try store.listing().keys.lazy.filter { !$0.hasPrefix("__") }))
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.unexpectedStatus(errSecInternalComponent))
		}
	}

	func preflightCreateRestoredProjectResult(_ project: VaultProject) -> VaultRestoreWriteResult? {
		do {
			return try VaultKeychainTransactionLock.withLock {
				_ = try prepareProjectPayload(project)
				try store.authorizeCompanion(vaultId: project.id, .write)
				if try store.listingUnlocked()[project.id] != nil {
					return .failure(.duplicateItem)
				}
				return nil
			}
		} catch let error as KeychainStoreError where error.statusCode == errSecDuplicateItem {
			return .failure(.duplicateItem)
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.encodingFailed)
		}
	}

	func preflightMergeRestoredProjectResult(
		vaultId: String,
		expected: [String: [String: String]],
		merged: [String: [String: String]]
	) -> VaultRestoreWriteResult? {
		do {
			return try VaultKeychainTransactionLock.withLock {
				guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
				try store.authorizeCompanion(vaultId: vaultId, .write)
				guard let current = try getEnvironmentsThrowing(vaultId: vaultId), current.isExactly(expected) else {
					return .changedSinceReview
				}
				let environments = Self.normalizedEnvironments(merged)
				guard EnvValidation.areValidEnvironments(environments) else { return .failure(.encodingFailed) }
				let payload = try prepareProjectPayload(environments: environments)
				guard payload.data.count <= VaultConstants.maxVaultSizeWarning else {
					return .failure(.dataTooLarge(payload.data.count))
				}
				return nil
			}
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.encodingFailed)
		}
	}

	func createRestoredProjectResult(_ project: VaultProject, listed: Bool, source: VaultHistorySource) -> KeychainResult {
		do {
			return try VaultKeychainTransactionLock.withLock {
				let payload = try prepareProjectPayload(project)
				try store.authorizeCompanion(vaultId: project.id, .write)
				store.noteHistoryBefore(vaultId: project.id, data: nil, source: source)
				try store.add(account: project.id, data: payload.data, access: .requireApproval)
				store.noteHistoryAfter(vaultId: project.id, data: payload.data)
				guard listed else { return .success }
				try createProjectRecordsThrowing(
					vaultId: project.id,
					projectName: project.name,
					projectPath: project.path,
					payload: payload,
					requirePayloadAbsent: false,
					source: source
				)
				return projectSizeWarning(payload.data.count).map(KeychainResult.successWithWarning) ?? .success
			}
		} catch let error as KeychainStoreError where error.statusCode == errSecDuplicateItem {
			return .failure(.duplicateItem)
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.encodingFailed)
		}
	}

	func mergeRestoredProjectResult(
		vaultId: String,
		expected: [String: [String: String]],
		merged: [String: [String: String]],
		additionalMutations: [VaultKeychainMutation],
		source: VaultHistorySource
	) -> VaultRestoreWriteResult {
		do {
			return try VaultKeychainTransactionLock.withLock {
				guard EnvValidation.isSafeVaultId(vaultId) else { return .failure(.accessDenied) }
				try store.authorizeCompanion(vaultId: vaultId, .write)
				// Exactly: Swift's == calls canonically equivalent values equal.
				guard let current = try getEnvironmentsThrowing(vaultId: vaultId), current.isExactly(expected) else {
					return .changedSinceReview
				}
				let environments = Self.normalizedEnvironments(merged)
				guard EnvValidation.areValidEnvironments(environments) else { return .failure(.encodingFailed) }
				let payload = try prepareProjectPayload(environments: environments)
				guard payload.data.count <= VaultConstants.maxVaultSizeWarning else {
					return .failure(.dataTooLarge(payload.data.count))
				}
				let state = try ensureProjectIndexThrowing()
				if try readProjectMetadataRecordThrowing(vaultId: vaultId, state: state) != nil {
					try updateProjectPayloadThrowing(
						vaultId: vaultId, payload: payload, source: source, additionalMutations: additionalMutations)
				} else {
					try store.applyVaultTransaction(
						[.write(account: vaultId, preparedProjectPayload: payload)] + additionalMutations, history: source)
				}
				return .written(warning: projectSizeWarning(payload.data.count))
			}
		} catch let error as KeychainStoreError {
			return .failure(keychainError(from: error))
		} catch {
			return .failure(.encodingFailed)
		}
	}

	/// Remove from sidebar only — keeps Keychain data intact.
	/// The project can be re-added by opening the same folder.
	func removeFromSidebar(vaultId: String) -> Bool {
		guard EnvValidation.isSafeVaultId(vaultId) else { return false }
		do {
			return try VaultKeychainTransactionLock.withLock {
				try removeProjectRecordsThrowing(vaultId: vaultId, deletePayload: false)
				return true
			}
		} catch {
			return false
		}
	}

	// MARK: - Private: Low-level Keychain Operations

	private func readItem(account: String) -> Data? {
		do {
			return try readItemThrowing(account: account)
		} catch {
			keychainLogger.error(
				"Keychain read failed: \(String(describing: error), privacy: .public)")
			return nil
		}
	}

	private func writeItem(account: String, data: Data) -> Bool {
		do {
			try writeItemThrowing(account: account, data: data)
			return true
		} catch {
			keychainLogger.error(
				"Keychain write failed: \(String(describing: error), privacy: .public)")
			return false
		}
	}

	private func readItemThrowing(account: String) throws -> Data? {
		try store.read(account: account)
	}

	private func writeItemThrowing(account: String, data: Data) throws {
		try store.write(account: account, data: data)
	}

	/// Whether `account` holds a project's values or companion data, which
	/// only the calls that apply the companion gate may touch.
	private func isGatedAccount(_ account: String) throws -> Bool {
		if EnvValidation.isSafeVaultId(account) { return true }
		guard account.hasPrefix("__vault_") else { return false }
		do {
			guard case .outside = try CompanionEngine.describe([account])[0] else { return true }
			return false
		} catch {
			throw KeychainStoreError.companion(.engine(error.message))
		}
	}

	private func keychainError(from error: KeychainStoreError) -> KeychainError {
		if case .companion(let refusal) = error { return .companion(refusal) }
		if case .brokered(let code, let message) = error { return .brokered(code: code, message: message) }
		if error == .keychainUnavailable { return .keychainUnavailable }
		if error == .contradictoryApproval { return .contradictoryApproval }
		if error == .projectDiscoveryCapacity { return .projectDiscoveryCapacity }
		if error == .transactionOutcomeIndeterminate {
			return .transactionOutcomeIndeterminate
		}
		if case .dataTooLarge(let byteCount) = error { return .dataTooLarge(byteCount) }
		return switch error.statusCode {
		case errSecItemNotFound:
			.itemNotFound
		case errSecDuplicateItem:
			.duplicateItem
		case errSecAuthFailed:
			.accessDenied
		case errSecInteractionNotAllowed:
			.keychainLocked
		case errSecMissingEntitlement:
			.missingEntitlement
		case let status?:
			.unexpectedStatus(status)
		case nil:
			.unexpectedStatus(errSecInternalComponent)
		}
	}

	// MARK: - Private: Project Discovery

	private func readProjectMetadataThrowing() throws -> [VaultProjectMetadata] {
		let state = try ensureProjectIndexThrowing()
		let shardAccounts = state.marker.activeShards.map {
			projectDiscoveryAccount(storageID: state.marker.storageId, shard: $0)
		}
		let shards = try store.map(accounts: shardAccounts) { account, data in
			guard let data else {
				throw KeychainStoreError.status(
					operation: "read project discovery shard", code: errSecItemNotFound)
			}
			return try decodeProjectDiscoveryShard(
				data,
				account: account,
				state: state
			)
		}
		var shardsByIdentifier: [String: Int] = [:]
		shardsByIdentifier.reserveCapacity(shards.reduce(0) { $0 + $1.envelope.ids.count })
		for shard in shards {
			for vaultID in shard.envelope.ids {
				guard shardsByIdentifier.updateValue(shard.envelope.shard, forKey: vaultID) == nil
				else {
					throw KeychainStoreError.status(
						operation: "validate project discovery", code: errSecDecode)
				}
			}
		}

		let identifiers = shardsByIdentifier.keys.sorted()
		let accounts = identifiers.map {
			projectMetadataAccount(storageID: state.marker.storageId, vaultId: $0)
		}
		return try store.map(accounts: accounts) { account, data in
			guard let data else {
				throw KeychainStoreError.status(
					operation: "read project metadata", code: errSecItemNotFound)
			}
			let record = try decodeProjectMetadataRecord(
				data,
				account: account,
				state: state
			)
			guard shardsByIdentifier[record.id] == record.discoveryShard else {
				throw KeychainStoreError.status(
					operation: "validate project metadata discovery", code: errSecDecode)
			}
			return record.metadata
		}
	}

	private func ensureProjectIndexThrowing() throws -> VaultProjectIndexState {
		if let data = try readItemThrowing(account: Self.projectIndexMarkerAccount) {
			return try decodeProjectIndexMarker(data)
		}
		let marker = VaultProjectIndexMarker(
			schemaVersion: Self.projectIndexSchemaVersion,
			storageId: UUID().uuidString.lowercased(),
			activeShards: [],
			writableShard: nil
		)
		let markerData = try JSONEncoder().encode(marker)
		do {
			try store.add(account: Self.projectIndexMarkerAccount, data: markerData)
			return VaultProjectIndexState(marker: marker, markerData: markerData)
		} catch let error as KeychainStoreError where error.statusCode == errSecDuplicateItem {
			guard let winner = try readItemThrowing(account: Self.projectIndexMarkerAccount) else {
				throw KeychainStoreError.concurrentModification
			}
			return try decodeProjectIndexMarker(winner)
		}
	}

	private func decodeProjectIndexMarker(_ data: Data) throws -> VaultProjectIndexState {
		let marker = try JSONDecoder().decode(VaultProjectIndexMarker.self, from: data)
		guard marker.schemaVersion == Self.projectIndexSchemaVersion,
			isValidProjectStorageID(marker.storageId),
			marker.activeShards.count <= Self.projectDiscoveryShardCount,
			marker.activeShards == marker.activeShards.sorted(),
			Set(marker.activeShards).count == marker.activeShards.count,
			marker.activeShards.allSatisfy({ 0..<Self.projectDiscoveryShardCount ~= $0 }),
			marker.writableShard.map(marker.activeShards.contains) ?? true
		else {
			throw KeychainStoreError.status(
				operation: "decode project-index marker", code: errSecDecode)
		}
		return VaultProjectIndexState(marker: marker, markerData: data)
	}

	private func readProjectMetadataRecordThrowing(
		vaultId: String,
		state: VaultProjectIndexState
	) throws -> VaultProjectMetadataSnapshot? {
		let account = projectMetadataAccount(
			storageID: state.marker.storageId,
			vaultId: vaultId
		)
		guard let data = try readItemThrowing(account: account) else { return nil }
		return VaultProjectMetadataSnapshot(
			record: try decodeProjectMetadataRecord(data, account: account, state: state),
			data: data
		)
	}

	private func decodeProjectMetadataRecord(
		_ data: Data,
		account: String,
		state: VaultProjectIndexState
	) throws -> VaultProjectMetadataRecord {
		let record = try JSONDecoder().decode(VaultProjectMetadataRecord.self, from: data)
		guard record.schemaVersion == Self.projectIndexSchemaVersion,
			record.storageId == state.marker.storageId,
			EnvValidation.isSafeVaultId(record.id),
			0..<Self.projectDiscoveryShardCount ~= record.discoveryShard,
			isValidEnvironmentSummaries(record.environmentSummaries),
			account == projectMetadataAccount(
				storageID: state.marker.storageId,
				vaultId: record.id
			)
		else {
			throw KeychainStoreError.status(
				operation: "decode project metadata", code: errSecDecode)
		}
		return record
	}

	private func readProjectDiscoveryShardThrowing(
		shard: Int,
		state: VaultProjectIndexState
	) throws -> VaultProjectDiscoverySnapshot? {
		guard state.marker.activeShards.contains(shard) else { return nil }
		let account = projectDiscoveryAccount(
			storageID: state.marker.storageId,
			shard: shard
		)
		guard let data = try readItemThrowing(account: account) else {
			throw KeychainStoreError.status(
				operation: "read project discovery shard", code: errSecItemNotFound)
		}
		return try decodeProjectDiscoveryShard(data, account: account, state: state)
	}

	private func decodeProjectDiscoveryShard(
		_ data: Data,
		account: String,
		state: VaultProjectIndexState
	) throws -> VaultProjectDiscoverySnapshot {
		let envelope = try JSONDecoder().decode(VaultProjectDiscoveryShard.self, from: data)
		guard envelope.schemaVersion == Self.projectIndexSchemaVersion,
			envelope.storageId == state.marker.storageId,
			0..<Self.projectDiscoveryShardCount ~= envelope.shard,
			envelope.ids.count <= Self.maximumProjectDiscoveryShardSize,
			envelope.ids == envelope.ids.sorted(),
			Set(envelope.ids).count == envelope.ids.count,
			envelope.ids.allSatisfy(EnvValidation.isSafeVaultId),
			account == projectDiscoveryAccount(
				storageID: state.marker.storageId,
				shard: envelope.shard
			)
		else {
			throw KeychainStoreError.status(
				operation: "decode project discovery shard", code: errSecDecode)
		}
		return VaultProjectDiscoverySnapshot(envelope: envelope, data: data)
	}

	/// Renames a listed project in its metadata record alone, so its values
	/// and newer data are never read.
	private func renameProjectRecordThrowing(
		vaultId: String,
		name: String,
		additionalMutations: [VaultKeychainMutation]
	) throws {
		let state = try ensureProjectIndexThrowing()
		guard let metadata = try readProjectMetadataRecordThrowing(vaultId: vaultId, state: state) else {
			throw KeychainStoreError.status(operation: "read project metadata", code: errSecItemNotFound)
		}
		var renamed = metadata.record
		renamed.name = name
		try store.applyVaultTransaction([
			.write(
				account: projectMetadataAccount(storageID: state.marker.storageId, vaultId: vaultId),
				data: JSONEncoder().encode(renamed)),
		] + additionalMutations, history: nil)
	}

	private func upsertProjectRecordsThrowing(
		vaultId: String,
		projectName: String,
		projectPath: String,
		payload: PreparedProjectPayload,
		source: VaultHistorySource,
		additionalMutations: [VaultKeychainMutation] = []
	) throws {
		let state = try ensureProjectIndexThrowing()
		guard let metadata = try readProjectMetadataRecordThrowing(
			vaultId: vaultId,
			state: state
		) else {
			try createProjectRecordsThrowing(
				vaultId: vaultId,
				projectName: projectName,
				projectPath: projectPath,
				payload: payload,
				requirePayloadAbsent: false,
				state: state,
				source: source,
				additionalMutations: additionalMutations
			)
			return
		}

		guard let current = try readItemThrowing(account: vaultId) else {
			throw KeychainStoreError.status(
				operation: "read indexed vault data", code: errSecItemNotFound)
		}
		store.noteHistoryBefore(vaultId: vaultId, data: current, source: source)
		var updated = metadata.record
		updated.name = projectName
		updated.path = projectPath
		updated.environmentSummaries = payload.environmentSummaries
		if updated == metadata.record {
			try store.applyVaultTransaction(
				[.write(account: vaultId, preparedProjectPayload: payload)] + additionalMutations, history: source)
			return
		}

		let metadataAccount = projectMetadataAccount(
			storageID: state.marker.storageId,
			vaultId: vaultId
		)
		try store.applyVaultTransaction([
			.write(account: vaultId, preparedProjectPayload: payload),
			.write(account: metadataAccount, data: JSONEncoder().encode(updated)),
		] + additionalMutations, history: source)
	}

	private func updateProjectPayloadThrowing(
		vaultId: String,
		payload: PreparedProjectPayload,
		source: VaultHistorySource,
		additionalMutations: [VaultKeychainMutation] = []
	) throws {
		let state = try ensureProjectIndexThrowing()
		guard let metadata = try readProjectMetadataRecordThrowing(
			vaultId: vaultId,
			state: state
		) else {
			throw KeychainStoreError.status(
				operation: "read project metadata", code: errSecItemNotFound)
		}
		guard let current = try readItemThrowing(account: vaultId) else {
			throw KeychainStoreError.status(
				operation: "read indexed vault data", code: errSecItemNotFound)
		}
		store.noteHistoryBefore(vaultId: vaultId, data: current, source: source)
		var updated = metadata.record
		updated.environmentSummaries = payload.environmentSummaries
		if updated == metadata.record {
			try store.applyVaultTransaction(
				[.write(account: vaultId, preparedProjectPayload: payload)] + additionalMutations, history: source)
			return
		}

		let metadataAccount = projectMetadataAccount(
			storageID: state.marker.storageId,
			vaultId: vaultId
		)
		try store.applyVaultTransaction([
			.write(account: vaultId, preparedProjectPayload: payload),
			.write(account: metadataAccount, data: JSONEncoder().encode(updated)),
		] + additionalMutations, history: source)
	}

	private func createProjectRecordsThrowing(
		vaultId: String,
		projectName: String,
		projectPath: String,
		payload: PreparedProjectPayload,
		requirePayloadAbsent: Bool,
		state providedState: VaultProjectIndexState? = nil,
		source: VaultHistorySource,
		additionalMutations: [VaultKeychainMutation] = []
	) throws {
		var state = try providedState ?? ensureProjectIndexThrowing()
		let metadataAccount = projectMetadataAccount(
			storageID: state.marker.storageId,
			vaultId: vaultId
		)
		guard try readItemThrowing(account: metadataAccount) == nil else {
			throw KeychainStoreError.status(operation: "add project metadata", code: errSecDuplicateItem)
		}
		let previousPayload = try readItemThrowing(account: vaultId)
		if requirePayloadAbsent, previousPayload != nil {
			throw KeychainStoreError.status(operation: "add project payload", code: errSecDuplicateItem)
		}

		let selected = try selectProjectDiscoveryShard(vaultId: vaultId, state: state)
		var shard = selected.snapshot?.envelope ?? VaultProjectDiscoveryShard(
			schemaVersion: Self.projectIndexSchemaVersion,
			storageId: state.marker.storageId,
			shard: selected.shard,
			ids: []
		)
		guard !shard.ids.contains(vaultId) else {
			throw KeychainStoreError.status(
				operation: "validate project discovery", code: errSecDecode)
		}
		shard.ids.append(vaultId)
		shard.ids.sort()
		let shardAccount = projectDiscoveryAccount(
			storageID: state.marker.storageId,
			shard: selected.shard
		)
		let metadata = VaultProjectMetadataRecord(
			schemaVersion: Self.projectIndexSchemaVersion,
			storageId: state.marker.storageId,
			id: vaultId,
			name: projectName,
			path: projectPath,
			discoveryShard: selected.shard,
			environmentSummaries: payload.environmentSummaries
		)
		let activatesShard = selected.snapshot == nil
		if activatesShard {
			state.marker.activeShards.append(selected.shard)
			state.marker.activeShards.sort()
		}
		let previousWritableShard = state.marker.writableShard
		state.marker.writableShard =
			shard.ids.count < Self.maximumProjectDiscoveryShardSize ? selected.shard : nil

		var mutations: [VaultKeychainMutation] = [
			.write(account: vaultId, preparedProjectPayload: payload),
			.write(account: metadataAccount, data: try JSONEncoder().encode(metadata)),
			.write(account: shardAccount, data: try JSONEncoder().encode(shard)),
		]
		if activatesShard || state.marker.writableShard != previousWritableShard {
			mutations.append(.write(
				account: Self.projectIndexMarkerAccount,
				data: try JSONEncoder().encode(state.marker)
			))
		}
		try store.applyVaultTransaction(mutations + additionalMutations, history: source)
	}

	private func selectProjectDiscoveryShard(
		vaultId: String,
		state: VaultProjectIndexState
	) throws -> (shard: Int, snapshot: VaultProjectDiscoverySnapshot?) {
		if let writableShard = state.marker.writableShard {
			guard state.marker.activeShards.contains(writableShard),
				let snapshot = try readProjectDiscoveryShardThrowing(
					shard: writableShard,
					state: state
				), snapshot.envelope.ids.count < Self.maximumProjectDiscoveryShardSize
			else {
				throw KeychainStoreError.status(
					operation: "validate writable project discovery shard", code: errSecDecode)
			}
			return (writableShard, snapshot)
		}
		let activeShards = Set(state.marker.activeShards)
		let probe = projectDiscoveryProbe(for: vaultId)
		for attempt in 0..<Self.projectDiscoveryShardCount {
			let shard = projectDiscoveryShard(probe: probe, attempt: attempt)
			if !activeShards.contains(shard) {
				let account = projectDiscoveryAccount(
					storageID: state.marker.storageId,
					shard: shard
				)
				guard try readItemThrowing(account: account) == nil else {
					throw KeychainStoreError.status(
						operation: "validate inactive project discovery shard", code: errSecDecode)
				}
				return (shard, nil)
			}
		}
		throw KeychainStoreError.projectDiscoveryCapacity
	}

	private func removeProjectRecordsThrowing(
		vaultId: String,
		deletePayload: Bool,
		additionalMutations: [VaultKeychainMutation] = []
	) throws {
		try store.authorizeCompanion(vaultId: vaultId, .maintenance)
		var state = try ensureProjectIndexThrowing()
		guard let metadata = try readProjectMetadataRecordThrowing(
			vaultId: vaultId,
			state: state
		) else {
			var mutations = additionalMutations
			if deletePayload {
				mutations.insert(.delete(account: vaultId), at: 0)
				try store.deleteProject(vaultId: vaultId, with: mutations)
			} else if !mutations.isEmpty {
				try store.applyVaultTransaction(mutations, history: nil)
			}
			return
		}
		guard let shardSnapshot = try readProjectDiscoveryShardThrowing(
			shard: metadata.record.discoveryShard,
			state: state
		), shardSnapshot.envelope.ids.filter({ $0 == vaultId }).count == 1
		else {
			throw KeychainStoreError.status(
				operation: "validate project discovery", code: errSecDecode)
		}

		let metadataAccount = projectMetadataAccount(
			storageID: state.marker.storageId,
			vaultId: vaultId
		)
		let shardAccount = projectDiscoveryAccount(
			storageID: state.marker.storageId,
			shard: metadata.record.discoveryShard
		)
		var updatedShard = shardSnapshot.envelope
		updatedShard.ids.removeAll { $0 == vaultId }
		let deactivatesShard = updatedShard.ids.isEmpty
		let previousWritableShard = state.marker.writableShard
		if deactivatesShard {
			state.marker.activeShards.removeAll { $0 == metadata.record.discoveryShard }
			if state.marker.writableShard == metadata.record.discoveryShard {
				state.marker.writableShard = nil
			}
		} else if shardSnapshot.envelope.ids.count == Self.maximumProjectDiscoveryShardSize,
			state.marker.writableShard == nil
		{
			state.marker.writableShard = metadata.record.discoveryShard
		}
		let markerChanged = deactivatesShard || state.marker.writableShard != previousWritableShard

		var mutations: [VaultKeychainMutation] = []
		if deletePayload { mutations.append(.delete(account: vaultId)) }
		mutations.append(.delete(account: metadataAccount))
		if deactivatesShard {
			mutations.append(.delete(account: shardAccount))
			mutations.append(.write(
				account: Self.projectIndexMarkerAccount,
				data: try JSONEncoder().encode(state.marker)
			))
		} else {
			mutations.append(.write(
				account: shardAccount,
				data: try JSONEncoder().encode(updatedShard)
			))
			if markerChanged {
				mutations.append(.write(
					account: Self.projectIndexMarkerAccount,
					data: try JSONEncoder().encode(state.marker)
				))
			}
		}
		if deletePayload {
			try store.deleteProject(vaultId: vaultId, with: mutations + additionalMutations)
		} else {
			try store.applyVaultTransaction(mutations + additionalMutations, history: nil)
		}
	}

	private func rollbackListedCreateIndexAndPayloadThrowing(vaultId: String) throws {
		var mutations: [VaultKeychainMutation] = [.delete(account: vaultId)]
		guard let markerData = try readItemThrowing(account: Self.projectIndexMarkerAccount) else {
			throw KeychainStoreError.transactionOutcomeIndeterminate
		}
		var state = try decodeProjectIndexMarker(markerData)
		if let metadata = try readProjectMetadataRecordThrowing(vaultId: vaultId, state: state) {
			guard let shardSnapshot = try readProjectDiscoveryShardThrowing(
				shard: metadata.record.discoveryShard,
				state: state
			), shardSnapshot.envelope.ids.filter({ $0 == vaultId }).count == 1
			else {
				throw KeychainStoreError.status(
					operation: "validate project discovery", code: errSecDecode)
			}
			let metadataAccount = projectMetadataAccount(
				storageID: state.marker.storageId,
				vaultId: vaultId
			)
			let shardAccount = projectDiscoveryAccount(
				storageID: state.marker.storageId,
				shard: metadata.record.discoveryShard
			)
			var updatedShard = shardSnapshot.envelope
			updatedShard.ids.removeAll { $0 == vaultId }
			let deactivatesShard = updatedShard.ids.isEmpty
			let previousWritableShard = state.marker.writableShard
			if deactivatesShard {
				state.marker.activeShards.removeAll { $0 == metadata.record.discoveryShard }
				if state.marker.writableShard == metadata.record.discoveryShard {
					state.marker.writableShard = nil
				}
			} else if shardSnapshot.envelope.ids.count == Self.maximumProjectDiscoveryShardSize,
				state.marker.writableShard == nil
			{
				state.marker.writableShard = metadata.record.discoveryShard
			}
			let markerChanged = deactivatesShard || state.marker.writableShard != previousWritableShard
			mutations.append(.delete(account: metadataAccount))
			if deactivatesShard {
				mutations.append(.delete(account: shardAccount))
				mutations.append(.write(
					account: Self.projectIndexMarkerAccount,
					data: try JSONEncoder().encode(state.marker)
				))
			} else {
				mutations.append(.write(
					account: shardAccount,
					data: try JSONEncoder().encode(updatedShard)
				))
				if markerChanged {
					mutations.append(.write(
						account: Self.projectIndexMarkerAccount,
						data: try JSONEncoder().encode(state.marker)
					))
				}
			}
		} else {
			// If metadata is missing for a committed listed create, confirm that vaultId
			// is also absent from every active discovery shard before deleting its payload;
			// otherwise refuse payload-only deletion to avoid dangling discovery membership.
			for shard in state.marker.activeShards {
				guard let shardSnapshot = try readProjectDiscoveryShardThrowing(
					shard: shard,
					state: state
				) else {
					throw KeychainStoreError.transactionOutcomeIndeterminate
				}
				if shardSnapshot.envelope.ids.contains(vaultId) {
					throw KeychainStoreError.transactionOutcomeIndeterminate
				}
			}
		}
		try store.applyVaultTransaction(
			mutations,
			history: nil,
			allowOmittedHistoryForBrokerPurge: true
		)
	}

	private func projectDiscoveryProbe(for vaultId: String) -> (start: Int, step: Int) {
		let digest = SHA256.hash(data: Data(vaultId.utf8))
		let bytes = digest.withUnsafeBytes { Array($0) }
		let start = (Int(bytes[0]) << 8 | Int(bytes[1]))
			% Self.projectDiscoveryShardCount
		let rawStep = (Int(bytes[2]) << 8 | Int(bytes[3]))
			% Self.projectDiscoveryShardCount
		let step = rawStep | 1
		return (start, step)
	}

	private func projectDiscoveryShard(
		probe: (start: Int, step: Int),
		attempt: Int
	) -> Int {
		(probe.start + attempt * probe.step) % Self.projectDiscoveryShardCount
	}

	private func projectMetadataAccount(storageID: String, vaultId: String) -> String {
		let encoded = Data(vaultId.utf8).base64EncodedString()
			.replacingOccurrences(of: "+", with: "-")
			.replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: "=", with: "")
		return "\(Self.projectMetadataPrefix)\(storageID):\(encoded)"
	}

	private func projectDiscoveryAccount(storageID: String, shard: Int) -> String {
		String(format: "\(Self.projectDiscoveryPrefix)\(storageID):%03x", shard)
	}

	private func isValidProjectStorageID(_ storageID: String) -> Bool {
		storageID.utf8.count == 36 && UUID(uuidString: storageID) != nil
	}

	private func environmentSummaries(
		_ environments: [String: [String: String]]
	) -> [VaultProjectEnvironmentSummary] {
		environments.map { name, secrets in
			VaultProjectEnvironmentSummary(name: name, keyCount: secrets.count)
		}.sorted { $0.name < $1.name }
	}

	private func isValidEnvironmentSummaries(
		_ summaries: [VaultProjectEnvironmentSummary]
	) -> Bool {
		!summaries.isEmpty
			&& summaries.map(\.name) == summaries.map(\.name).sorted()
			&& Set(summaries.map(\.name)).count == summaries.count
			&& summaries.allSatisfy {
				EnvValidation.isValidEnvironmentName($0.name) && $0.keyCount >= 0
			}
	}

	private func getEnvironmentsThrowing(vaultId: String) throws -> [String: [String: String]]? {
		guard let data = try readItemThrowing(account: vaultId) else { return nil }
		return try Self.decodeEnvironments(data)
	}

	/// A values item's environments, as strictly as the LPM CLI writes them.
	static func decodeEnvironments(_ data: Data) throws -> [String: [String: String]] {
		do {
			try StrictJSONKeyValidator.validate(data)
			guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
				Set(object.keys) == ["environments"]
			else {
				throw KeychainStoreError.status(
					operation: "decode vault data", code: errSecDecode)
			}
			let payload = try JSONDecoder().decode(EnvironmentsWrapper.self, from: data)
			let environments = Self.normalizedEnvironments(payload.environments)
			guard EnvValidation.areValidEnvironments(environments) else {
				throw KeychainStoreError.status(
					operation: "validate vault data", code: errSecDecode)
			}
			return environments
		} catch {
			throw KeychainStoreError.status(operation: "decode vault data", code: errSecDecode)
		}
	}

	private static func normalizedEnvironments(
		_ environments: [String: [String: String]]
	) -> [String: [String: String]] {
		environments.isEmpty ? ["default": [:]] : environments
	}
}
