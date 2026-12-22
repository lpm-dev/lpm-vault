import CryptoKit
import Foundation
import LocalAuthentication
import Security
import Testing

@testable import LPMVault

@Suite("Mock Keychain concurrent storage")
struct MockKeychainConcurrencyTests {
	@Test("direct fixture reads wait for the complete transaction", arguments: ["environments", "data"])
	func storageReadWaitsForTransaction(storage: String) async throws {
		let keychain = MockKeychainService()
		let entered = AsyncStream<Void>.makeStream()
		let release = DispatchSemaphore(value: 0)
		let readerStarted = AsyncStream<Void>.makeStream()
		let readFinished = DispatchSemaphore(value: 0)
		defer { release.signal() }
		let writer = startBlocking {
			keychain.withKeychainTransaction {
				keychain.envStorage["project"] = (name: "Project", path: "", environments: ["default": ["KEY": "intermediate"]])
				keychain.dataStorage["record"] = Data("intermediate".utf8)
				entered.continuation.yield(())
				entered.continuation.finish()
				release.wait()
				keychain.envStorage["project"]?.environments["default"]?["KEY"] = "committed"
				keychain.dataStorage["record"] = Data("committed".utf8)
			}
		}
		try #require(await entered.stream.first { _ in true } != nil)
		let reader = startBlocking {
			readerStarted.continuation.yield(())
			readerStarted.continuation.finish()
			let value = storage == "environments"
				? keychain.envStorage["project"]?.environments["default"]?["KEY"]
				: keychain.dataStorage["record"].map { String(decoding: $0, as: UTF8.self) }
			readFinished.signal()
			return value
		}
		try #require(await readerStarted.stream.first { _ in true } != nil)
		let prematureRead = await wait(readFinished, seconds: 0.1)
		release.signal()
		_ = await writer.first { _ in true }
		let value = try #require(await reader.first { _ in true })
		#expect(!prematureRead)
		#expect(value == "committed")
	}

	private func startBlocking<T: Sendable>(_ operation: @escaping @Sendable () -> T) -> AsyncStream<T> {
		let result = AsyncStream<T>.makeStream()
		Thread.detachNewThread {
			result.continuation.yield(operation())
			result.continuation.finish()
		}
		return result.stream
	}

	private func wait(_ semaphore: DispatchSemaphore, seconds: Double) async -> Bool {
		await runBlocking { semaphore.wait(timeout: .now() + seconds) == .success }
	}

	private func runBlocking<T: Sendable>(_ operation: @escaping @Sendable () -> T) async -> T {
		await withCheckedContinuation { continuation in
			Thread.detachNewThread {
				continuation.resume(returning: operation())
			}
		}
	}

	@Test("concurrent direct fixture mutations preserve every key")
	func storageMutationsAreAtomic() {
		let keychain = MockKeychainService()
		keychain.envStorage["project"] = (name: "Project", path: "", environments: ["default": [:]])
		DispatchQueue.concurrentPerform(iterations: 200) { index in
			keychain.envStorage["project"]?.environments["default"]?["KEY_\(index)"] = "\(index)"
		}
		#expect(keychain.envStorage["project"]?.environments["default"]?.count == 200)
	}
}

private final class KeychainServiceTestBackend: KeychainStoreBackend, @unchecked Sendable {
	private let lock = NSLock()
	private var storage: [String: Data] = [:]
	private var policies: [String: VaultCliAccess] = [:]
	private var accessReadCount = 0
	private var accessWrites: [(String, VaultCliAccess)] = []

	var recordedAccessReadCount: Int { lock.withLock { accessReadCount } }
	var recordedAccessWrites: [(String, VaultCliAccess)] { lock.withLock { accessWrites } }
	/// Writes to accounts starting with this fail, as a crash or a full Keychain would stop them.
	var failingWritePrefix: String? {
		get { lock.withLock { failingPrefix } }
		set { lock.withLock { failingPrefix = newValue } }
	}
	private var failingPrefix: String?

	func accounts(service: String) throws -> [String: VaultCliAccess] {
		lock.withLock {
			let prefix = "\(service)\u{0}"
			var accounts: [String: VaultCliAccess] = [:]
			for storageKey in storage.keys where storageKey.hasPrefix(prefix) {
				accounts[String(storageKey.dropFirst(prefix.count))] = policies[storageKey] ?? .automatic
			}
			return accounts
		}
	}

	func cliAccess(service: String, account: String) throws -> VaultCliAccess {
		lock.withLock {
			accessReadCount += 1
			return policies[key(service: service, account: account)] ?? .automatic
		}
	}

	func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess {
		try lock.withLock {
			let storageKey = key(service: service, account: account)
			guard storage[storageKey] != nil else {
				throw KeychainStoreError.status(operation: "change CLI approval", code: errSecItemNotFound)
			}
			policies[storageKey] = access
		}
		let saved = try cliAccess(service: service, account: account)
		guard saved == access else { throw KeychainStoreError.integrityValidationFailed }
		return saved
	}

	func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		lock.withLock {
			let storageKey = key(service: service, account: account)
			storage[storageKey] = data
			if access == .requireApproval { policies[storageKey] = access }
			accessWrites.append((account, access))
		}
	}

	private func key(service: String, account: String) -> String {
		"\(service)\u{0}\(account)"
	}

	private var promptRefusals = 0
	private var reads: [(account: String, canPrompt: Bool)] = []
	/// Each account read, and whether macOS could have asked for approval to read it.
	var recordedReads: [(account: String, canPrompt: Bool)] { lock.withLock { reads } }

	func withoutApprovalPrompts<T>(_ body: () throws -> T) rethrows -> T {
		lock.withLock { promptRefusals += 1 }
		defer { lock.withLock { promptRefusals -= 1 } }
		return try body()
	}

	func read(service: String, account: String) throws -> Data? {
		lock.withLock {
			reads.append((account, promptRefusals == 0))
			return storage[key(service: service, account: account)]
		}
	}

	func write(service: String, account: String, data: Data) throws {
		try lock.withLock {
			if let failingPrefix, account.hasPrefix(failingPrefix) {
				throw KeychainStoreError.status(operation: "write", code: errSecIO)
			}
			storage[key(service: service, account: account)] = data
		}
	}

	func add(service: String, account: String, data: Data) throws {
		try lock.withLock {
			let storageKey = key(service: service, account: account)
			guard storage[storageKey] == nil else {
				throw KeychainStoreError.status(operation: "add", code: errSecDuplicateItem)
			}
			storage[storageKey] = data
		}
	}

	func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		try lock.withLock {
			let storageKey = key(service: service, account: account)
			guard storage[storageKey] == nil else {
				throw KeychainStoreError.status(operation: "add", code: errSecDuplicateItem)
			}
			storage[storageKey] = data
			if access == .requireApproval { policies[storageKey] = access }
			accessWrites.append((account, access))
		}
	}

	func delete(service: String, account: String) throws -> Bool {
		lock.withLock { storage.removeValue(forKey: key(service: service, account: account)) != nil }
	}
}

@Suite("KeychainService", .serialized)
struct KeychainServiceTests {
	private func makeService() -> KeychainService {
		KeychainService(
			testingService: "dev.lpm.vault.test.\(UUID().uuidString)",
			backend: KeychainServiceTestBackend()
		)
	}

	/// A vault's values as the store holds them, listed in the sidebar or not.
	private func storedEnvironments(_ service: KeychainService, _ vaultId: String) throws -> [String: [String: String]]? {
		try service.backupInventoryResult().get().projects.first { $0.vaultId == vaultId }?.environments
	}

	/// Every listed project with its values.
	private func listedProjects(_ service: KeychainService) throws -> [VaultProject] {
		try service.listProjectMetadataResult().get().compactMap { try service.getProjectResult(vaultId: $0.id).get() }
	}

	private func cleanup(service: KeychainService, vaultIds: [String]) {
		for id in vaultIds {
			_ = service.applyVaultTransaction(
				project: .delete(vaultId: id, deletePayload: true),
				data: []
			)
		}
	}

	private func succeeded(_ result: KeychainResult) -> Bool {
		switch result {
		case .success, .successWithWarning: true
		case .failure: false
		}
	}

	@Test("snapshot loading skips Keychain reads for absent sync metadata and org associations")
	func snapshotSkipsAbsentSyncMetadataReads() async throws {
		let backend = KeychainServiceTestBackend()
		let service = KeychainService(testingService: "snapshot-skip-\(UUID().uuidString)", backend: backend)
		let coordinator = VaultPersistenceCoordinator(service: service)
		for idx in 0..<8 {
			let id = "local-project-\(idx)"
			#expect(succeeded(service.createEnvironments(
				vaultId: id,
				projectName: "Local \(idx)",
				projectPath: "",
				environments: ["default": ["K": "V"]],
				source: VaultHistorySource(.set)
			)))
		}
		let syncMeta = SyncMetadata(
			lastSyncedAt: Date(),
			lastAction: "push",
			lastVersion: 1,
			isDirty: false,
			binding: SyncPrincipalBinding(registryURL: "https://lpm.dev", principalID: "user-1", scope: "personal")
		)
		struct SyncRecord: Encodable {
			let schemaVersion = VaultKeychainRecordContract.syncMetadataSchemaVersion
			let vaultId: String
			let metadata: SyncMetadata
		}
		let syncedAccount = VaultKeychainRecordContract.syncMetadataAccount(vaultId: "local-project-0")
		#expect(service.writeData(
			account: syncedAccount,
			data: try JSONEncoder().encode(SyncRecord(vaultId: "local-project-0", metadata: syncMeta))
		))

		let beforeCount = backend.recordedReads.count
		let snapshot = try await coordinator.loadSnapshot().get()
		let reads = backend.recordedReads.dropFirst(beforeCount).map(\.account)

		#expect(snapshot.projects.count == 8)
		#expect(Set(snapshot.syncMetadata.keys) == ["local-project-0"])
		#expect(reads.contains(syncedAccount))
		for idx in 1..<8 {
			let absentAccount = VaultKeychainRecordContract.syncMetadataAccount(vaultId: "local-project-\(idx)")
			#expect(!reads.contains(absentAccount))
		}
		#expect(!reads.contains("__org_associations__"))
	}

	@Test("selected project bundle loads values, approval, and protection in one transaction lock scope")
	func selectedProjectBundleUsesSingleTransactionScope() throws {
		final class ContradictoryBackend: KeychainStoreBackend, @unchecked Sendable {
			private let lock = NSLock()
			private var storage: [String: Data] = [:]
			var txMarkerReads = 0
			var combinedReads = 0
			var contradictoryAccounts: Set<String> = []

			private func key(_ service: String, _ account: String) -> String { "\(service)\u{0}\(account)" }
			func read(service: String, account: String) throws -> Data? {
				lock.withLock {
					if account == "__vault_transaction_v3__" { txMarkerReads += 1 }
					return storage[key(service, account)]
				}
			}
			func readWithAccessReading(service: String, account: String) throws -> (data: Data, access: Result<VaultCliAccess, KeychainStoreError>)? {
				lock.withLock {
					combinedReads += 1
					guard let data = storage[key(service, account)] else { return nil }
					let access: Result<VaultCliAccess, KeychainStoreError> = contradictoryAccounts.contains(account)
						? .failure(.contradictoryApproval)
						: .success(.automatic)
					return (data, access)
				}
			}
			func write(service: String, account: String, data: Data) throws {
				lock.withLock { storage[key(service, account)] = data }
			}
			func add(service: String, account: String, data: Data) throws {
				try lock.withLock {
					let k = key(service, account)
					guard storage[k] == nil else { throw KeychainStoreError.status(operation: "add", code: errSecDuplicateItem) }
					storage[k] = data
				}
			}
			func delete(service: String, account: String) throws -> Bool {
				lock.withLock { storage.removeValue(forKey: key(service, account)) != nil }
			}
			func accounts(service: String) throws -> [String: VaultCliAccess] { [:] }
		}

		let backend = ContradictoryBackend()
		let service = KeychainService(testingService: "bundle-\(UUID().uuidString)", backend: backend)
		#expect(succeeded(service.createEnvironments(
			vaultId: "proj-bundle",
			projectName: "Bundle",
			projectPath: "",
			environments: ["default": ["API_KEY": "secret"]],
			source: VaultHistorySource(.set)
		)))
		backend.contradictoryAccounts.insert("proj-bundle")
		backend.txMarkerReads = 0
		backend.combinedReads = 0

		let bundle = service.selectedProjectBundleResult(vaultId: "proj-bundle")
		#expect(backend.txMarkerReads == 1)
		#expect(backend.combinedReads == 1)
		let project = try #require(try bundle.project.get())
		#expect(project.value(for: "API_KEY", in: "default") == "secret")
		#expect(bundle.cliAccess == .failure(.contradictoryApproval))
		#expect(try bundle.protection.get() == nil)
		#expect(try bundle.bindings.get() == nil)
	}

	// MARK: - Backups

	@Test("a backup reads every vault, listed or removed from the sidebar, with its CLI approval, and leaves the store's records out")
	func backupInventory() throws {
		let backend = KeychainServiceTestBackend()
		let service = KeychainService(testingService: "backup-inventory", backend: backend)
		#expect(succeeded(service.createEnvironments(vaultId: "listed", projectName: "Listed", projectPath: "/tmp/listed", environments: ["default": ["A": "1"]], source: VaultHistorySource(.set))))
		#expect(succeeded(service.createEnvironments(vaultId: "removed", projectName: "Removed", projectPath: "", environments: ["staging": ["B": "2"]], source: VaultHistorySource(.set))))
		#expect(try service.setCliAccess(vaultId: "listed", access: .requireApproval).get() == .requireApproval)
		#expect(service.removeFromSidebar(vaultId: "removed"))
		try backend.write(service: "backup-inventory", account: "bad\u{200E}id", data: Data(#"{"environments":{}}"#.utf8))

		let inventory = try service.backupInventoryResult().get()
		#expect(inventory.projects == [
			VaultBackupProject(vaultId: "listed", listing: .init(name: "Listed", folder: "/tmp/listed"), environments: ["default": ["A": "1"]], cliAccess: .requireApproval),
			VaultBackupProject(vaultId: "removed", listing: nil, environments: ["staging": ["B": "2"]], cliAccess: .automatic),
		])
		#expect(inventory.unusableItems == 1)

		try backend.write(service: "backup-inventory", account: "removed", data: Data("not a payload".utf8))
		#expect(throws: KeychainError.self) { try service.backupInventoryResult().get() }
	}

	@Test("a restored project requires approval from the start, listed or not, and one already here is refused")
	func restoredProjectRequiresApproval() throws {
		let service = makeService()
		let project = VaultProject(id: "restored", name: "Restored", path: "", environments: ["default": ["TOKEN": "a"]])
		#expect(succeeded(service.createRestoredProjectResult(project, listed: true, source: VaultHistorySource(.set))))
		#expect(try service.cliAccessResult(vaultId: "restored").get() == .requireApproval)
		#expect(try service.listProjectMetadataResult().get().map(\.id) == ["restored"])
		#expect((try storedEnvironments(service, "restored")) == ["default": ["TOKEN": "a"]])

		let hidden = VaultProject(id: "hidden", name: "hidden", path: "", environments: ["default": ["OLD": "x"]])
		#expect(succeeded(service.createRestoredProjectResult(hidden, listed: false, source: VaultHistorySource(.set))))
		#expect(try service.cliAccessResult(vaultId: "hidden").get() == .requireApproval)
		#expect(try service.listProjectMetadataResult().get().map(\.id) == ["restored"])
		#expect(try service.backupInventoryResult().get().projects.map(\.vaultId) == ["hidden", "restored"])

		guard case .failure(.duplicateItem) = service.createRestoredProjectResult(project, listed: true, source: VaultHistorySource(.set)) else {
			Issue.record("a project already here was created again")
			return
		}
		cleanup(service: service, vaultIds: ["restored", "hidden"])
	}

	@Test("a restored project whose indexing fails is left unlisted, still requiring approval")
	func restoredProjectFailsClosed() throws {
		let backend = KeychainServiceTestBackend()
		let service = KeychainService(testingService: "restore-fails-closed", backend: backend)
		backend.failingWritePrefix = "__vault_transaction"
		let project = VaultProject(id: "restored", name: "Restored", path: "", environments: ["default": ["TOKEN": "a"]])
		guard case .failure = service.createRestoredProjectResult(project, listed: true, source: VaultHistorySource(.set)) else {
			Issue.record("the restore reported success")
			return
		}
		backend.failingWritePrefix = nil
		#expect(try service.cliAccessResult(vaultId: "restored").get() == .requireApproval)
		#expect(try service.listProjectMetadataResult().get().isEmpty)
		#expect(try service.backupInventoryResult().get().projects.map(\.vaultId) == ["restored"])
	}

	@Test("a merge writes only over the values the review read, listed or not, and within the size limit")
	func restoredMerge() throws {
		let service = makeService()
		#expect(succeeded(service.createEnvironments(vaultId: "listed", projectName: "Listed", projectPath: "", environments: ["default": ["A": "1"]], source: VaultHistorySource(.set))))
		#expect(try service.setCliAccess(vaultId: "listed", access: .requireApproval).get() == .requireApproval)
		#expect(service.mergeRestoredProjectResult(vaultId: "listed", expected: ["default": ["A": "1"]], merged: ["default": ["A": "1", "B": "2"]], additionalMutations: [], source: VaultHistorySource(.set)) == .written(warning: nil))
		#expect((try storedEnvironments(service, "listed")) == ["default": ["A": "1", "B": "2"]])
		#expect(try service.cliAccessResult(vaultId: "listed").get() == .requireApproval, "A merge keeps this Mac's CLI approval")
		#expect(try service.listProjectMetadataResult().get().first?.environmentSummaries.first?.keyCount == 2)

		#expect(service.mergeRestoredProjectResult(vaultId: "listed", expected: ["default": ["A": "1"]], merged: ["default": [:]], additionalMutations: [], source: VaultHistorySource(.set)) == .changedSinceReview)

		let hidden = VaultProject(id: "hidden", name: "hidden", path: "", environments: ["default": ["OLD": "x"]])
		#expect(succeeded(service.createRestoredProjectResult(hidden, listed: false, source: VaultHistorySource(.set))))
		#expect(service.mergeRestoredProjectResult(vaultId: "hidden", expected: ["default": ["OLD": "x"]], merged: ["default": ["OLD": "y"]], additionalMutations: [], source: VaultHistorySource(.set)) == .written(warning: nil))
		#expect((try storedEnvironments(service, "hidden")) == ["default": ["OLD": "y"]])

		let big = ["default": ["BIG": String(repeating: "x", count: VaultConstants.maxVaultSizeWarning)]]
		guard case .failure(.dataTooLarge) = service.mergeRestoredProjectResult(vaultId: "listed", expected: ["default": ["A": "1", "B": "2"]], merged: big, additionalMutations: [], source: VaultHistorySource(.set)) else {
			Issue.record("a merge past the size limit was written")
			return
		}
		cleanup(service: service, vaultIds: ["listed", "hidden"])
	}

	// MARK: - CRUD

	@Test("CLI approval returns one verified readback without querying it again")
	func cliApprovalChangeReadsBackOnlyOnce() throws {
		let backend = KeychainServiceTestBackend()
		let service = KeychainService(testingService: "readback-fixture", backend: backend)
		#expect(succeeded(service.createEnvironments(vaultId: "first", projectName: "First", projectPath: "", environments: ["default": [:]], source: VaultHistorySource(.set))))
		let before = backend.recordedAccessReadCount
		#expect(try service.setCliAccess(vaultId: "first", access: .requireApproval).get() == .requireApproval)
		#expect(backend.recordedAccessReadCount - before == 1)
	}

	@Test("CLI approval defaults to automatic and changes only the selected project")
	func cliApprovalIsLocalToOneProject() throws {
		let service = makeService()
		let first = "approval-first"
		let second = "approval-second"
		let environments = ["default": ["TOKEN": "synthetic-fixture"]]
		for id in [first, second] {
			#expect(succeeded(service.createEnvironments(vaultId: id, projectName: id, projectPath: "", environments: environments, source: VaultHistorySource(.set))))
		}
		#expect(try service.cliAccessResult(vaultId: first).get() == .automatic)
		#expect(try service.setCliAccess(vaultId: first, access: .requireApproval).get() == .requireApproval)
		#expect(try service.cliAccessResult(vaultId: second).get() == .automatic)
		#expect((try storedEnvironments(service, first)) == environments)
		#expect(try service.setCliAccess(vaultId: first, access: .automatic).get() == .automatic)
		#expect((try storedEnvironments(service, first)) == environments)
	}

	@Test("secret updates protect the staged copy and preserve CLI approval")
	func updatesPreserveCliApprovalOnStagingAndLiveData() throws {
		let backend = KeychainServiceTestBackend()
		let service = KeychainService(testingService: "fixture", backend: backend)
		let id = "approval-update"
		#expect(succeeded(service.createEnvironments(vaultId: id, projectName: id, projectPath: "", environments: ["default": ["TOKEN": "original"]], source: VaultHistorySource(.set))))
		_ = try service.setCliAccess(vaultId: id, access: .requireApproval).get()
		// What the update writes, after turning approval on rotated history's key.
		let earlier = backend.recordedAccessWrites.count
		#expect(succeeded(service.applyVaultTransaction(project: .update(vaultId: id, environments: ["default": ["TOKEN": "replacement"]], source: VaultHistorySource(.set)), data: [])))
		#expect(try service.cliAccessResult(vaultId: id).get() == .requireApproval)
		let protectedWrites = backend.recordedAccessWrites.dropFirst(earlier).filter { $0.1 == .requireApproval }
		let valuesWrites = protectedWrites.filter { !$0.0.hasPrefix("__vault_companion_v1__:") }
		#expect(valuesWrites.count == 2)
		#expect(valuesWrites[0].0.hasPrefix("__vault_transaction_stage_v3__:"))
		#expect(valuesWrites[1].0 == id)
		let tail = try HistoryRecorder.account("history", id, part: 0)
		#expect(!protectedWrites.contains { $0.0 == tail }, "history's parts stay open, as the LPM CLI reads them")
		#expect(backend.recordedAccessWrites.dropFirst(earlier).contains { $0.0 == tail && $0.1 == .automatic })
	}

	@Test("CLI approval cannot target internal Keychain records")
	func cliApprovalRejectsInternalRecordNames() {
		let service = makeService()
		guard case .failure(.accessDenied) = service.setCliAccess(vaultId: "__vault_transaction_v3__", access: .automatic) else {
			Issue.record("Internal records must not be valid project IDs")
			return
		}
	}

	@Test("an unknown CLI approval marker fails closed")
	func unknownCliApprovalMarkerIsRejected() {
		#expect(throws: KeychainStoreError.contradictoryApproval) {
			try SecurityKeychainStoreBackend.cliAccess(attributes: [kSecAttrGeneric as String: Data("unknown-policy".utf8)])
		}
	}

	@Test("an approval marker without native access control fails closed")
	func cliApprovalRequiresNativeAccessControl() {
		#expect(throws: KeychainStoreError.contradictoryApproval) {
			try SecurityKeychainStoreBackend.cliAccess(attributes: [kSecAttrGeneric as String: VaultCliAccess.approvalMarker])
		}
	}

	@Test("a listing gives each item its persistent reference and modification date as its version")
	func listingReadsVersions() throws {
		let modified = Date(timeIntervalSinceReferenceDate: 815_000_000.123456)
		let listing = try SecurityKeychainStoreBackend.listing(records: [
			[kSecAttrAccount as String: "versioned", kSecValuePersistentRef as String: Data([1, 2]), kSecAttrModificationDate as String: modified],
			[kSecAttrAccount as String: "no-reference", kSecAttrModificationDate as String: modified],
			[kSecAttrAccount as String: "no-date", kSecValuePersistentRef as String: Data([3])],
		])
		#expect(listing.readings.mapValues { try? $0.get() } == ["versioned": .automatic, "no-reference": .automatic, "no-date": .automatic])
		#expect(listing.versions == ["versioned": KeychainItemVersion(reference: Data([1, 2]), modified: modified)])
	}

	@Test("two items that claim one account have no version")
	func duplicateAccountsHaveNoVersion() throws {
		let modified = Date(timeIntervalSinceReferenceDate: 815_000_000)
		let listing = try SecurityKeychainStoreBackend.listing(records: [
			[kSecAttrAccount as String: "twice", kSecValuePersistentRef as String: Data([1]), kSecAttrModificationDate as String: modified],
			[kSecAttrAccount as String: "twice", kSecValuePersistentRef as String: Data([2]), kSecAttrModificationDate as String: modified],
		])
		#expect(listing.readings["twice"] == .failure(.integrityValidationFailed))
		#expect(listing.versions.isEmpty)
	}

	@Test("approval uses user presence with password fallback and automatic access does not")
	func cliApprovalUsesNativeUserPresence() throws {
		#expect(VaultCliAccess.requireApproval.keychainFlags == .userPresence)
		#expect(VaultCliAccess.automatic.keychainFlags.isEmpty)
		let attributes = try SecurityKeychainStoreBackend.approvalAttributes(.requireApproval)
		#expect(attributes[kSecAttrAccessible as String] == nil)
		#expect(try SecurityKeychainStoreBackend.cliAccess(attributes: attributes) == .requireApproval)
		#expect(try SecurityKeychainStoreBackend.cliAccess(attributes: SecurityKeychainStoreBackend.approvalAttributes(.automatic)) == .automatic)
	}

	@Test("batch approval metadata includes requested projects and ignores internal records")
	func batchCliApprovalFiltersAccounts() throws {
		var required = try SecurityKeychainStoreBackend.approvalAttributes(.requireApproval)
		required[kSecAttrAccount as String] = "protected"
		let values = try SecurityKeychainStoreBackend.cliAccess(
			accounts: ["protected", "automatic", "missing"],
			records: [required,
				[kSecAttrAccount as String: "automatic"],
				[kSecAttrAccount as String: "__internal__", kSecAttrGeneric as String: Data("unknown".utf8)]]
		)
		#expect(values == ["protected": .requireApproval, "automatic": .automatic])
	}

	@Test("batch approval metadata rejects unknown policy markers and duplicate identities")
	func batchCliApprovalRejectsInvalidMetadata() {
		let automatic: [String: Any] = [kSecAttrAccount as String: "project"]
		let unknown: [String: Any] = [
			kSecAttrAccount as String: "project", kSecAttrGeneric as String: Data("unknown".utf8)
		]
		#expect(throws: KeychainStoreError.self) {
			try SecurityKeychainStoreBackend.cliAccess(accounts: ["project"], records: [unknown])
		}
		#expect(throws: KeychainStoreError.self) {
			try SecurityKeychainStoreBackend.cliAccess(accounts: ["project"], records: [automatic, automatic])
		}
	}

	@Test("batch approval readings keep each project's policy apart from one whose metadata is malformed or claimed twice")
	func batchCliApprovalReadingsIsolateInvalidMetadata() throws {
		var required = try SecurityKeychainStoreBackend.approvalAttributes(.requireApproval)
		required[kSecAttrAccount as String] = "protected"
		let readings = SecurityKeychainStoreBackend.cliAccessReadings(
			accounts: ["protected", "automatic", "malformed", "duplicated", "missing"],
			records: [required,
				[kSecAttrAccount as String: "automatic"],
				[kSecAttrAccount as String: "malformed", kSecAttrGeneric as String: Data("unknown".utf8)],
				[kSecAttrAccount as String: "duplicated"],
				[kSecAttrAccount as String: "duplicated"]]
		)
		#expect(try readings["protected"]?.get() == .requireApproval)
		#expect(try readings["automatic"]?.get() == .automatic)
		#expect(readings["malformed"].map { if case .failure(.contradictoryApproval) = $0 { true } else { false } } == true)
		#expect(readings["duplicated"].map { if case .failure(.integrityValidationFailed) = $0 { true } else { false } } == true)
		#expect(readings["missing"] == nil)
	}

	@Test("round-trip: create then read returns the same environments")
	func roundTrip() throws {
		let service = makeService()
		let vaultId = "test-\(UUID().uuidString.prefix(8))"
		defer { cleanup(service: service, vaultIds: [vaultId]) }

		let secrets = ["DB_HOST": "localhost", "API_KEY": "sk-123", "PORT": "3000"]

		let environments = ["default": secrets]
		let result = service.createEnvironments(
			vaultId: vaultId,
			projectName: "test-project",
			projectPath: "/tmp/test-project",
			environments: environments, source: VaultHistorySource(.set)
		)

		guard case .success = result else {
			Issue.record("Save failed: \(result)")
			return
		}

		let retrieved = (try storedEnvironments(service, vaultId))
		#expect(retrieved == environments)
	}

	@Test("update overwrites existing secrets")
	func update() throws {
		let service = makeService()
		let vaultId = "test-\(UUID().uuidString.prefix(8))"
		defer { cleanup(service: service, vaultIds: [vaultId]) }

		// Create
		_ = service.createEnvironments(
			vaultId: vaultId,
			projectName: "project",
			projectPath: "/tmp/p",
			environments: ["default": ["KEY": "old-value"]], source: VaultHistorySource(.set)
		)

		// Update
		let result = service.applyVaultTransaction(
			project: .upsert(VaultProject(
				id: vaultId, name: "project-renamed", path: "/tmp/p-new",
				environments: ["default": ["KEY": "new-value", "NEW_KEY": "added"]]
			), source: VaultHistorySource(.set)),
			data: []
		)

		guard case .success = result else {
			Issue.record("Update failed: \(result)")
			return
		}

		let retrieved = (try storedEnvironments(service, vaultId))
		#expect(retrieved?["default"]?["KEY"] == "new-value")
		#expect(retrieved?["default"]?["NEW_KEY"] == "added")
	}

	@Test("delete removes item")
	func delete() throws {
		let service = makeService()
		let vaultId = "test-\(UUID().uuidString.prefix(8))"

		// Create
		_ = service.createEnvironments(
			vaultId: vaultId,
			projectName: "to-delete",
			projectPath: "/tmp/d",
			environments: ["default": ["KEY": "val"]], source: VaultHistorySource(.set)
		)

		// Delete
		let deleted = service.applyVaultTransaction(
			project: .delete(vaultId: vaultId, deletePayload: true),
			data: []
		)
		#expect(succeeded(deleted))

		// Verify gone
		let retrieved = (try storedEnvironments(service, vaultId))
		#expect(retrieved == nil)
	}

	@Test("delete non-existent item returns true (idempotent)")
	func deleteNonExistent() {
		let service = makeService()
		let deleted = service.applyVaultTransaction(
			project: .delete(
				vaultId: "nonexistent-\(UUID().uuidString)",
				deletePayload: true
			),
			data: []
		)
		#expect(succeeded(deleted))
	}

	@Test("get non-existent environment map returns nil")
	func getNonExistent() throws {
		let service = makeService()
		let result = try storedEnvironments(service, "nonexistent-\(UUID().uuidString)")
		#expect(result == nil)
	}

	// MARK: - List

	@Test("list projects returns all vault items")
	func listProjects() throws {
		// Isolated service to avoid race conditions with parallel tests sharing the index
		let isolatedService = KeychainService(
			testingService: "dev.lpm.vault.list.\(UUID().uuidString.prefix(8))",
			backend: KeychainServiceTestBackend()
		)
		let id1 = "list-\(UUID().uuidString.prefix(8))"
		let id2 = "list-\(UUID().uuidString.prefix(8))"
		defer {
			cleanup(service: isolatedService, vaultIds: [id1, id2])
		}

		_ = isolatedService.createEnvironments(
			vaultId: id1,
			projectName: "project-alpha",
			projectPath: "/tmp/alpha",
			environments: ["default": ["A": "1"]], source: VaultHistorySource(.set)
		)
		_ = isolatedService.createEnvironments(
			vaultId: id2,
			projectName: "project-beta",
			projectPath: "/tmp/beta",
			environments: ["default": ["B": "2"]], source: VaultHistorySource(.set)
		)

		let projects = try listedProjects(isolatedService)

		#expect(projects.count == 2)

		let alpha = projects.first { $0.id == id1 }
		#expect(alpha?.name == "project-alpha")
		#expect(alpha?.path == "/tmp/alpha")
		#expect(alpha?.secrets(for: "default") == ["A": "1"])

		let beta = projects.first { $0.id == id2 }
		#expect(beta?.name == "project-beta")
		#expect(beta?.secrets(for: "default") == ["B": "2"])
	}

	@Test("list projects when empty returns empty array")
	func listEmpty() throws {
		// Use a unique service that definitely has no items
		let service = KeychainService(
			testingService: "dev.lpm.vault.empty.\(UUID().uuidString.prefix(8))",
			backend: KeychainServiceTestBackend()
		)
		let projects = try listedProjects(service)
		#expect(projects.isEmpty)
	}

	// MARK: - Edge Cases

	@Test("empty default environment is valid")
	func emptySecrets() throws {
		let service = makeService()
		let vaultId = "test-\(UUID().uuidString.prefix(8))"
		defer { cleanup(service: service, vaultIds: [vaultId]) }

		let result = service.createEnvironments(
			vaultId: vaultId,
			projectName: "empty-project",
			projectPath: "/tmp/empty",
			environments: ["default": [:]], source: VaultHistorySource(.set)
		)

		guard case .success = result else {
			Issue.record("Save empty secrets failed")
			return
		}

		let retrieved = (try storedEnvironments(service, vaultId))
		#expect(retrieved == ["default": [:]])
	}

	@Test("secrets with special characters preserved")
	func specialCharacters() throws {
		let service = makeService()
		let vaultId = "test-\(UUID().uuidString.prefix(8))"
		defer { cleanup(service: service, vaultIds: [vaultId]) }

		let secrets = [
			"URL": "postgres://user:p@ss=w0rd@host:5432/db?ssl=true&timeout=30",
			"JSON": "{\"key\": \"value\", \"nested\": {\"a\": 1}}",
			"MULTILINE": "line1\nline2\nline3",
			"UNICODE": "hello \u{1F512} world \u{00E9}\u{00E8}\u{00EA}",
		]

		_ = service.createEnvironments(
			vaultId: vaultId,
			projectName: "special",
			projectPath: "/tmp/special",
			environments: ["default": secrets], source: VaultHistorySource(.set)
		)

		let retrieved = (try storedEnvironments(service, vaultId))
		#expect(retrieved == ["default": secrets])
	}

	@Test("invalid decoded environment maps fail closed")
	func invalidDecodedEnvironmentMapFailsClosed() throws {
		let backend = KeychainServiceTestBackend()
		let serviceName = "dev.lpm.vault.test.\(UUID().uuidString)"
		let service = KeychainService(testingService: serviceName, backend: backend)
		let vaultId = "test-\(UUID().uuidString.prefix(8))"
		defer { cleanup(service: service, vaultIds: [vaultId]) }
		guard case .success = service.createEnvironments(
			vaultId: vaultId,
			projectName: "invalid",
			projectPath: "",
			environments: ["default": [:]], source: VaultHistorySource(.set)
		) else {
			Issue.record("Could not create the indexed test project")
			return
		}
		let invalid = try JSONSerialization.data(withJSONObject: [
			"environments": ["../unsafe": ["VALID_KEY": "value"]]
		])
		#expect(!service.writeData(account: vaultId, data: invalid), "values never go through the generic data calls")
		try backend.write(service: serviceName, account: vaultId, data: invalid)

		guard case .failure = service.getProjectResult(vaultId: vaultId) else {
			Issue.record("Invalid decoded environments were accepted")
			return
		}
	}

	@Test("invalid environment maps are rejected before writes")
	func invalidEnvironmentMapWriteIsRejected() throws {
		let service = makeService()
		let vaultId = "test-\(UUID().uuidString.prefix(8))"
		defer { cleanup(service: service, vaultIds: [vaultId]) }

		guard case .failure = service.applyVaultTransaction(
			project: .upsert(VaultProject(
				id: vaultId, name: "invalid", path: "",
				environments: ["default": ["BAD-KEY": "value"]]
			), source: VaultHistorySource(.set)),
			data: []
		) else {
			Issue.record("Invalid environment data was written")
			return
		}
		#expect((try storedEnvironments(service, vaultId)) == nil)
	}

	@Test("an empty environment wrapper normalizes to the default environment")
	func emptyEnvironmentWrapperNormalizesToDefault() throws {
		let backend = KeychainServiceTestBackend()
		let serviceName = "dev.lpm.vault.test.\(UUID().uuidString)"
		let service = KeychainService(testingService: serviceName, backend: backend)
		let vaultId = "test-\(UUID().uuidString.prefix(8))"
		defer { cleanup(service: service, vaultIds: [vaultId]) }
		guard case .success = service.createEnvironments(
			vaultId: vaultId,
			projectName: "empty",
			projectPath: "",
			environments: ["default": [:]], source: VaultHistorySource(.set)
		) else {
			Issue.record("Could not create the indexed test project")
			return
		}
		let empty = try JSONSerialization.data(withJSONObject: ["environments": [:]])
		try backend.write(service: serviceName, account: vaultId, data: empty)

		#expect((try storedEnvironments(service, vaultId)) == ["default": [:]])
	}

	@Test("a read for a search of many projects reads every record of the project where macOS can't ask for approval")
	func searchReadNeverPrompts() throws {
		let backend = KeychainServiceTestBackend()
		let service = KeychainService(testingService: "dev.lpm.vault.test.\(UUID().uuidString)", backend: backend)
		let vaultId = "test-\(UUID().uuidString.prefix(8))"
		defer { cleanup(service: service, vaultIds: [vaultId]) }
		guard case .success = service.createEnvironments(
			vaultId: vaultId, projectName: "search", projectPath: "", environments: ["default": ["TOKEN": "value"]], source: VaultHistorySource(.set)
		) else {
			Issue.record("Could not create the indexed test project")
			return
		}
		let before = backend.recordedReads.count
		let read = try service.getProjectResultWithoutPrompting(vaultId: vaultId).get()
		#expect(read?.environments == ["default": ["TOKEN": "value"]])
		let searchReads = backend.recordedReads.dropFirst(before)
		#expect(searchReads.contains { $0.account == vaultId }, "The values item is read")
		#expect(searchReads.allSatisfy { !$0.canPrompt }, "No read of the search could ask")

		let selectionBefore = backend.recordedReads.count
		_ = try service.getProjectResult(vaultId: vaultId).get()
		#expect(backend.recordedReads.dropFirst(selectionBefore).allSatisfy { $0.canPrompt }, "Selecting a project still reads as it did")
	}
}

@Suite("Remembered probes")
struct KeychainProbeMemoryTests {
	private let first = KeychainItemVersion(reference: Data([1]), modified: Date(timeIntervalSinceReferenceDate: 1))
	private let moved = KeychainItemVersion(reference: Data([1]), modified: Date(timeIntervalSinceReferenceDate: 1.000001))
	private let addedBack = KeychainItemVersion(reference: Data([2]), modified: Date(timeIntervalSinceReferenceDate: 1))

	@Test("a probe's outcome answers only for the version the item had")
	func outcomeAnswersForItsVersion() {
		let memory = KeychainProbeMemory()
		memory.remember(.protected, of: "item", at: first)
		#expect(memory.outcome(of: "item", at: first) == .protected)
		#expect(memory.outcome(of: "item", at: moved) == nil, "a microsecond later is another version")
		#expect(memory.outcome(of: "item", at: addedBack) == nil, "an item added back has a new reference")
		#expect(memory.outcome(of: "other", at: first) == nil)
	}

	@Test("only a probe that could tell is remembered, and one that couldn't forgets the last")
	func onlyConclusiveOutcomesAreRemembered() {
		let memory = KeychainProbeMemory()
		memory.remember(.inconclusive, of: "unavailable", at: first)
		memory.remember(.absent, of: "gone", at: first)
		#expect(memory.outcome(of: "unavailable", at: first) == nil)
		#expect(memory.outcome(of: "gone", at: first) == nil)
		memory.remember(.automatic, of: "item", at: first)
		memory.remember(.inconclusive, of: "item", at: moved)
		#expect(memory.outcome(of: "item", at: first) == nil)
	}

	@Test("accounts a listing no longer has are forgotten")
	func unlistedAccountsAreForgotten() {
		let memory = KeychainProbeMemory()
		memory.remember(.automatic, of: "kept", at: first)
		memory.remember(.protected, of: "deleted", at: first)
		memory.forget(allBut: ["kept": VaultCliAccess.automatic])
		#expect(memory.outcome(of: "kept", at: first) == .automatic)
		#expect(memory.outcome(of: "deleted", at: first) == nil)
	}
}

@Suite("Keychain authentication context")
struct KeychainAuthenticationContextTests {
	@Test("while prompts are refused, a context no unlock evaluated is replaced by one that can't ask and isn't kept")
	func refusedPromptsNeverAsk() {
		let authentication = KeychainAuthenticationContext()
		let unevaluated = authentication.current()
		#expect(!unevaluated.interactionNotAllowed)
		authentication.withoutPrompts {
			let refusing = authentication.current()
			#expect(refusing.interactionNotAllowed)
			#expect(refusing !== unevaluated)
		}
		#expect(authentication.current() === unevaluated, "The context reads use outside the search is unchanged")
	}

	@Test("while prompts are refused, the context an unlock evaluated still answers for approval, and can't ask")
	func unlockContextStillAnswers() {
		let authentication = KeychainAuthenticationContext()
		let unlock = LAContext()
		authentication.replace(with: unlock)
		authentication.withoutPrompts {
			let reading = authentication.current()
			#expect(reading === unlock)
			#expect(reading.interactionNotAllowed, "What the unlock's approval doesn't cover fails instead of asking")
			authentication.withoutPrompts {
				#expect(authentication.current().interactionNotAllowed)
			}
			#expect(authentication.current().interactionNotAllowed, "An inner scope ending doesn't let the outer one ask")
		}
		#expect(authentication.current() === unlock)
		#expect(!unlock.interactionNotAllowed, "Reads outside the search can ask again")
		authentication.replace(with: nil)
		authentication.withoutPrompts {
			#expect(authentication.current().interactionNotAllowed, "After locking, a read that can't ask fails instead")
		}
	}

	@Test("changing CLI approval leaves the unlock's context able to ask afterwards")
	func changingCliApprovalLeavesUnlockContextAbleToAsk() {
		let authentication = KeychainAuthenticationContext()
		let unlock = LAContext()
		authentication.replace(with: unlock)
		let backend = SecurityKeychainStoreBackend(authentication: authentication)
		// The fixture service holds no item, so the change fails; the context
		// must still be restored whether it succeeds or not.
		let service = "dev.lpm.vault.approval-context-fixture.\(UUID().uuidString)"
		#expect(throws: (any Error).self) {
			try backend.setCliAccess(service: service, account: "values", access: .automatic)
		}
		#expect(authentication.current() === unlock)
		#expect(!unlock.interactionNotAllowed, "Reads after the change can ask again")
	}
}

@Suite("Shared Keychain migration")
struct SharedKeychainMigrationTests {
	@Test("transaction locks reject hard-linked files without changing their target")
	func transactionLockRejectsHardLinks() throws {
		let home = FileManager.default.temporaryDirectory
			.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let directory = home.appendingPathComponent(".lpm", isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: home) }
		let target = home.appendingPathComponent("target")
		let lock = directory.appendingPathComponent(".vault-keychain.lock")
		try Data("target".utf8).write(to: target)
		try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
		#expect(Darwin.link(target.path, lock.path) == 0)

		#expect(throws: KeychainStoreError.self) {
			let descriptor = try VaultKeychainTransactionLock.openLockFile(home: LPMHome(defaultIn: home))
			_ = Darwin.close(descriptor)
		}
		let permissions = try #require(
			FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber
		)
		#expect(permissions.intValue & 0o777 == 0o640)
	}

	@Test("the transaction lock keeps the LPM home out of git, and is taken where git could commit it")
	func transactionLockKeepsHomeOutOfGit() throws {
		let home = FileManager.default.temporaryDirectory
			.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: home) }

		let descriptor = try VaultKeychainTransactionLock.openLockFile(home: LPMHome(defaultIn: home))
		_ = flock(descriptor, LOCK_UN)
		_ = Darwin.close(descriptor)
		let directory = home.appendingPathComponent(".lpm", isDirectory: true)
		#expect(try String(contentsOf: directory.appendingPathComponent(".gitignore"), encoding: .utf8)
			== "# LPM's machine-local state. Nothing here belongs in git.\n*\n")
		#expect((try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int) == 0o700)

		try FileManager.default.createDirectory(at: directory.appendingPathComponent(".git"), withIntermediateDirectories: true)
		let exposed = try VaultKeychainTransactionLock.openLockFile(home: LPMHome(defaultIn: home))
		_ = flock(exposed, LOCK_UN)
		_ = Darwin.close(exposed)
	}

	@Test("the transaction lock takes from the LPM home the access entries it inherited, as the CLI does")
	func transactionLockDropsInheritedAccess() throws {
		let home = FileManager.default.temporaryDirectory
			.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let directory = home.appendingPathComponent(".lpm", isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: home) }
		let chmod = Process()
		chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
		chmod.arguments = ["+a", "group:everyone allow read,list,file_inherit,directory_inherit", directory.path]
		try chmod.run()
		chmod.waitUntilExit()
		try #require(chmod.terminationStatus == 0)
		func hasExtendedACL() -> Bool {
			guard let acl = acl_get_file(directory.path, ACL_TYPE_EXTENDED) else { return false }
			acl_free(UnsafeMutableRawPointer(acl))
			return true
		}
		try #require(hasExtendedACL())

		let descriptor = try VaultKeychainTransactionLock.openLockFile(home: LPMHome(defaultIn: home))
		_ = flock(descriptor, LOCK_UN)
		_ = Darwin.close(descriptor)

		#expect(!hasExtendedACL())
	}

	@Test("transaction locks reject pathname replacement before admission")
	func transactionLockRejectsPathReplacement() throws {
		let home = FileManager.default.temporaryDirectory
			.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let directory = home.appendingPathComponent(".lpm", isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: home) }
		let lock = directory.appendingPathComponent(".vault-keychain.lock")
		let displaced = directory.appendingPathComponent("displaced.lock")
		try Data("original".utf8).write(to: lock)
		try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path)

		#expect(throws: KeychainStoreError.self) {
			let descriptor = try VaultKeychainTransactionLock.openLockFile(
				home: LPMHome(defaultIn: home),
				beforeLock: {
					try FileManager.default.moveItem(at: lock, to: displaced)
					try Data("replacement".utf8).write(to: lock)
					try FileManager.default.setAttributes(
						[.posixPermissions: 0o600],
						ofItemAtPath: lock.path
					)
				}
			)
			_ = Darwin.close(descriptor)
		}
		#expect(try Data(contentsOf: lock) == Data("replacement".utf8))
	}

	@Test("transaction locks reject directory replacement before admission")
	func transactionLockRejectsDirectoryReplacement() throws {
		let home = FileManager.default.temporaryDirectory
			.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let directory = home.appendingPathComponent(".lpm", isDirectory: true)
		let displaced = home.appendingPathComponent("displaced.lpm", isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: home) }
		let lock = directory.appendingPathComponent(".vault-keychain.lock")
		try Data("original".utf8).write(to: lock)
		try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path)

		#expect(throws: KeychainStoreError.self) {
			let descriptor = try VaultKeychainTransactionLock.openLockFile(
				home: LPMHome(defaultIn: home),
				beforeLock: {
					try FileManager.default.moveItem(at: directory, to: displaced)
					try FileManager.default.createDirectory(
						at: directory,
						withIntermediateDirectories: false
					)
					let replacement = directory.appendingPathComponent(".vault-keychain.lock")
					try Data("replacement".utf8).write(to: replacement)
					try FileManager.default.setAttributes(
						[.posixPermissions: 0o600],
						ofItemAtPath: replacement.path
					)
				}
			)
			_ = Darwin.close(descriptor)
		}
	}

	private final class FakeBackend: KeychainStoreBackend {
		var shared: [String: Data] = [:]
		var corruptSharedWrites = false
		var rejectSharedDelete = false
		var rejectSharedReads = false
		var sharedWriteFailuresRemaining = 0
		var sharedValueInsertedBeforeAdd: Data?
		var sharedValueUpdatedAfterAdd: Data?
		var sharedValueUpdatedAfterWrite: Data?
		var sharedReadCounts: [String: Int] = [:]
		var events: [String] = []
		var failCommittedMarkerVerificationOnce = false
		var failFinalMarkerDeletionVerificationOnce = false
		var finalMarkerWasDeleted = false
		var rejectReadsAfterCommittedMarker = false

		func readCount(account: String) -> Int {
			sharedReadCounts[account, default: 0]
		}

		func read(service: String, account: String) throws -> Data? {
			sharedReadCounts[account, default: 0] += 1
			if rejectReadsAfterCommittedMarker,
				shared["__vault_transaction_v3__"].map({
					String(decoding: $0, as: UTF8.self).contains(#""state":"committed""#)
				}) == true
			{
				throw KeychainStoreError.status(operation: "read", code: errSecNotAvailable)
			}
			if rejectSharedReads {
				throw KeychainStoreError.status(operation: "read", code: errSecMissingEntitlement)
			}
			if account == "__vault_transaction_v3__",
				failCommittedMarkerVerificationOnce,
				let marker = shared[account],
				String(decoding: marker, as: UTF8.self).contains(#""state":"committed""#)
			{
				failCommittedMarkerVerificationOnce = false
				throw KeychainStoreError.status(operation: "read", code: errSecNotAvailable)
			}
			if account == "__vault_transaction_v3__",
				failFinalMarkerDeletionVerificationOnce,
				finalMarkerWasDeleted,
				shared[account] == nil
			{
				failFinalMarkerDeletionVerificationOnce = false
				throw KeychainStoreError.status(operation: "read", code: errSecNotAvailable)
			}
			return shared[account]
		}

		func write(service: String, account: String, data: Data) throws {
			events.append("write:\(account)")
			if sharedWriteFailuresRemaining > 0 {
				sharedWriteFailuresRemaining -= 1
				throw KeychainStoreError.status(operation: "write", code: errSecNotAvailable)
			}
			shared[account] = corruptSharedWrites ? Data("corrupt".utf8) : data
			if let concurrent = sharedValueUpdatedAfterWrite {
				sharedValueUpdatedAfterWrite = nil
				shared[account] = concurrent
			}
		}

		func add(service: String, account: String, data: Data) throws {
			events.append("add:\(account)")
			if let concurrent = sharedValueInsertedBeforeAdd {
				sharedValueInsertedBeforeAdd = nil
				shared[account] = concurrent
				throw KeychainStoreError.status(operation: "add", code: errSecDuplicateItem)
			}
			guard shared[account] == nil else {
				throw KeychainStoreError.status(operation: "add", code: errSecDuplicateItem)
			}
			try write(service: service, account: account, data: data)
			if let concurrent = sharedValueUpdatedAfterAdd {
				sharedValueUpdatedAfterAdd = nil
				shared[account] = concurrent
			}
		}

		func delete(service: String, account: String) throws -> Bool {
			if rejectSharedDelete {
				throw KeychainStoreError.status(operation: "delete", code: errSecNotAvailable)
			}
			events.append("delete:\(account)")
			let markerWasCommitted = account == "__vault_transaction_v3__"
				&& shared[account].map {
					String(decoding: $0, as: UTF8.self).contains(#""state":"committed""#)
				} == true
			let deleted = shared.removeValue(forKey: account) != nil
			if markerWasCommitted, deleted { finalMarkerWasDeleted = true }
			return deleted
		}
	}

	@Test("committed journal recovery acknowledges transaction success")
	func committedJournalRecoveryAcknowledgesSuccess() throws {
		let backend = FakeBackend()
		backend.failCommittedMarkerVerificationOnce = true
		let store = SharedKeychainStore(service: "service", backend: backend)
		let payload = Data(#"{"environments":{"default":{"TOKEN":"secret"}}}"#.utf8)

		try store.applyVaultTransaction([
			.write(account: "vault-id", data: payload)
		], history: VaultHistorySource(.set))

		#expect(backend.shared["vault-id"] == payload)
		#expect(backend.shared["__vault_transaction_v3__"] == nil)
	}

	@Test("one outer transaction performs one recovery check per store")
	func outerTransactionRecoversEachStoreOnce() throws {
		let backend = FakeBackend()
		let store = SharedKeychainStore(service: "service", backend: backend)

		try VaultKeychainTransactionLock.withLock {
			let first = try store.read(account: "first")
			let second = try store.read(account: "second")
			let third = try store.read(account: "third")
			#expect(first == nil)
			#expect(second == nil)
			#expect(third == nil)
		}

		#expect(backend.readCount(account: "__vault_transaction_v3__") == 1)
		let fourth = try store.read(account: "fourth")
		#expect(fourth == nil)
		#expect(backend.readCount(account: "__vault_transaction_v3__") == 2)
	}

	@Test("an unverifiable committed transaction reports an indeterminate outcome")
	func committedJournalVerificationFailureIsIndeterminate() throws {
		let backend = FakeBackend()
		backend.rejectReadsAfterCommittedMarker = true
		let store = SharedKeychainStore(service: "service", backend: backend)
		let payload = Data(#"{"environments":{"default":{"TOKEN":"secret"}}}"#.utf8)

		#expect(throws: KeychainStoreError.transactionOutcomeIndeterminate) {
			try store.applyVaultTransaction([
				.write(account: "vault-id", data: payload)
			], history: VaultHistorySource(.set))
		}
		#expect(backend.shared["__vault_transaction_v3__"] != nil)
		#expect(backend.shared["vault-id"] == nil)

		backend.rejectReadsAfterCommittedMarker = false
		try store.recoverVaultTransaction()

		#expect(backend.shared["vault-id"] == payload)
		#expect(backend.shared["__vault_transaction_v3__"] == nil)
	}

	@Test("a final marker verification read failure acknowledges durable commit")
	func finalMarkerVerificationFailureAcknowledgesSuccess() throws {
		let backend = FakeBackend()
		backend.failFinalMarkerDeletionVerificationOnce = true
		let store = SharedKeychainStore(service: "service", backend: backend)
		let payload = Data(#"{"environments":{"default":{"TOKEN":"secret"}}}"#.utf8)

		try store.applyVaultTransaction([
			.write(account: "vault-id", data: payload)
		], history: VaultHistorySource(.set))

		#expect(backend.shared["vault-id"] == payload)
		#expect(backend.shared["__vault_transaction_v3__"] == nil)
	}

	@Test("journal updates remain authoritative on subsequent reads")
	func journalUpdateIsAuthoritativeOnRead() throws {
		let backend = FakeBackend()
		let oldPayload = Data(#"{"environments":{"default":{"TOKEN":"old"}}}"#.utf8)
		let newPayload = Data(#"{"environments":{"default":{"TOKEN":"new"}}}"#.utf8)
		backend.shared["vault-id"] = oldPayload
		let store = SharedKeychainStore(service: "service", backend: backend)

		try store.applyVaultTransaction([
			.write(account: "vault-id", data: newPayload)
		], history: VaultHistorySource(.set))

		#expect(try store.read(account: "vault-id") == newPayload)
		#expect(backend.shared["vault-id"] == newPayload)
	}

	@Test("live transaction roll-forward reuses staged source bytes")
	func liveTransactionRollForwardDoesNotRereadTheStage() throws {
		let backend = FakeBackend()
		let store = SharedKeychainStore(service: "service", backend: backend)
		let payload = Data(#"{"environments":{"default":{"TOKEN":"secret"}}}"#.utf8)

		try store.applyVaultTransaction([.write(account: "vault-id", data: payload)], history: VaultHistorySource(.set))

		let stageReadCounts = backend.sharedReadCounts.filter {
			$0.key.hasPrefix("__vault_transaction_stage_v3__:")
		}
		#expect(stageReadCounts.count == 1)
		#expect(stageReadCounts.values.first == 2)
	}

	@Test("typed project payloads are summarized without reparsing and hashed once")
	func preparedProjectPayloadAvoidsLiveReparsingAndRehashing() {
		let backend = FakeBackend()
		let counters = VaultKeychainPerformanceCounters()
		let service = KeychainService(
			testingService: "service",
			backend: backend,
			performanceCounters: counters
		)
		let result = service.createEnvironments(
			vaultId: "vault-id",
			projectName: "Project",
			projectPath: "",
			environments: ["default": ["TOKEN": "secret"]], source: VaultHistorySource(.set)
		)

		guard case .success = result else {
			Issue.record("Expected the project transaction to succeed.")
			return
		}
		let snapshot = counters.snapshot
		#expect(snapshot.projectPayloadParseCount == 0)
		#expect(snapshot.projectPayloadHashCount == 1)
		#expect(snapshot.livePayloadReuseCount > 0)
	}

	@Test("committed journals reject redirected write targets")
	func committedJournalRejectsRedirectedWriteTarget() throws {
		let backend = FakeBackend()
		let transactionId = "00000000-0000-4000-8000-000000000001"
		let stage = "__vault_transaction_stage_v3__:\(transactionId):0"
		let payload = Data(#"{"environments":{"default":{"TOKEN":"secret"}}}"#.utf8)
		backend.shared[stage] = payload
		backend.shared["__vault_transaction_v3__"] = try JSONSerialization.data(
			withJSONObject: [
				"schemaVersion": 3,
				"transactionId": transactionId,
				"state": "committed",
				"operations": [[
					"action": "write",
					"targetAccount": "redirected-vault",
					"stagedAccount": stage,
					"operationSha256": operationDigest(
						action: "write", target: "original-vault", data: payload),
				]],
			]
		)
		let store = SharedKeychainStore(service: "service", backend: backend)

		#expect(throws: KeychainStoreError.self) {
			try store.recoverVaultTransaction()
		}

		#expect(backend.shared["redirected-vault"] == nil)
	}

	@Test("persisted recovery independently validates and hashes staged project bytes")
	func persistedRecoveryDoesNotTrustLiveValidationProofs() throws {
		let backend = FakeBackend()
		let counters = VaultKeychainPerformanceCounters()
		let transactionId = "00000000-0000-4000-8000-000000000001"
		let target = "vault-id"
		let stage = "__vault_transaction_stage_v3__:\(transactionId):0"
		let payload = Data(#"{"environments":{"default":{"TOKEN":"secret"}}}"#.utf8)
		backend.shared[stage] = payload
		backend.shared["__vault_transaction_v3__"] = try JSONSerialization.data(
			withJSONObject: [
				"schemaVersion": 3,
				"transactionId": transactionId,
				"state": "committed",
				"operations": [[
					"action": "write",
					"targetAccount": target,
					"stagedAccount": stage,
					"operationSha256": operationDigest(
						action: "write", target: target, data: payload),
				]],
			]
		)
		let store = SharedKeychainStore(
			service: "service",
			backend: backend,
			performanceCounters: counters
		)

		try store.recoverVaultTransaction()

		#expect(backend.shared[target] == payload)
		#expect(counters.snapshot.projectPayloadParseCount == 1)
		#expect(counters.snapshot.projectPayloadHashCount == 1)
	}

	@Test("committed journals reject redirected delete targets")
	func committedJournalRejectsRedirectedDeleteTarget() throws {
		let backend = FakeBackend()
		let transactionId = "00000000-0000-4000-8000-000000000001"
		let payload = Data(#"{"environments":{"default":{}}}"#.utf8)
		backend.shared["redirected-vault"] = payload
		backend.shared["__vault_transaction_v3__"] = try JSONSerialization.data(
			withJSONObject: [
				"schemaVersion": 3,
				"transactionId": transactionId,
				"state": "committed",
				"operations": [[
					"action": "delete",
					"targetAccount": "redirected-vault",
					"operationSha256": operationDigest(
						action: "delete", target: "original-vault", data: nil),
				]],
			]
		)
		let store = SharedKeychainStore(service: "service", backend: backend)

		#expect(throws: KeychainStoreError.self) {
			try store.recoverVaultTransaction()
		}

		#expect(backend.shared["redirected-vault"] == payload)
	}

	@Test("journal decoding rejects unknown marker fields")
	func journalRejectsUnknownMarkerFields() throws {
		let backend = FakeBackend()
		backend.shared["__vault_transaction_v3__"] = Data(#"""
		{
			"schemaVersion":3,
			"transactionId":"00000000-0000-4000-8000-000000000001",
			"state":"committed",
			"operations":[],
			"unknown":true
		}
		"""#.utf8)
		let store = SharedKeychainStore(service: "service", backend: backend)

		#expect(throws: KeychainStoreError.self) {
			try store.recoverVaultTransaction()
		}
	}

	@Test("journal decoding rejects duplicate marker keys")
	func journalRejectsDuplicateMarkerKeys() throws {
		let backend = FakeBackend()
		let transactionId = "00000000-0000-4000-8000-000000000001"
		let target = "vault-id"
		let payload = Data(#"{"environments":{"default":{"TOKEN":"secret"}}}"#.utf8)
		let stage = "__vault_transaction_stage_v3__:\(transactionId):0"
		backend.shared[stage] = payload
		let digest = operationDigest(action: "write", target: target, data: payload)
		backend.shared["__vault_transaction_v3__"] = Data(#"""
		{"schemaVersion":3,"schemaVersion":3,"transactionId":"\#(transactionId)","state":"committed","operations":[{"action":"write","targetAccount":"\#(target)","stagedAccount":"\#(stage)","operationSha256":"\#(digest)"}]}
		"""#.utf8)
		let store = SharedKeychainStore(service: "service", backend: backend)

		#expect(throws: KeychainStoreError.self) {
			try store.recoverVaultTransaction()
		}
		#expect(backend.shared[target] == nil)
	}

	@Test("strict JSON validation accepts its maximum nesting depth")
	func strictJSONValidationAcceptsMaximumDepth() throws {
		let depth = 128
		let json = String(repeating: "[", count: depth)
			+ "0"
			+ String(repeating: "]", count: depth)

		try StrictJSONKeyValidator.validate(Data(json.utf8))
	}

	@Test("strict JSON validation rejects excessive nesting")
	func strictJSONValidationRejectsExcessiveDepth() {
		let depth = 129
		let json = String(repeating: "[", count: depth)
			+ "0"
			+ String(repeating: "]", count: depth)

		#expect(throws: KeychainStoreError.integrityValidationFailed) {
			try StrictJSONKeyValidator.validate(Data(json.utf8))
		}
	}

	@Test("strict JSON validation materializes only object keys without copying input")
	func strictJSONValidationAvoidsWholeInputAndValueCopies() throws {
		let value = String(repeating: "payload", count: 10_000)
		let data = Data(#"{"outer":{"key":"\#(value)"},"escaped\u004bey":"value"}"#.utf8)

		let profile = try StrictJSONKeyValidator.validationProfile(data)

		#expect(profile.materializedStringCount == 3)
		#expect(profile.copiedInputByteCount == 0)
	}

	@Test("strict JSON validation enforces scalar-valid UTF-8 and surrogate pairs")
	func strictJSONValidationEnforcesUnicodeScalarSemantics() throws {
		try StrictJSONKeyValidator.validate(Data(#"{"😀":"\uD83D\uDE00"}"#.utf8))

		let invalidRawSequences: [[UInt8]] = [
			[0xC0, 0x80],
			[0xE0, 0x80, 0x80],
			[0xED, 0xA0, 0x80],
			[0xF4, 0x90, 0x80, 0x80],
			[0x80],
			[0xF0, 0x9F, 0x98],
		]
		for sequence in invalidRawSequences {
			var bytes = Array(#"{"key":""#.utf8)
			bytes.append(contentsOf: sequence)
			bytes.append(contentsOf: Array(#""}"#.utf8))
			#expect(throws: KeychainStoreError.integrityValidationFailed) {
				try StrictJSONKeyValidator.validate(Data(bytes))
			}
		}

		for json in [
			#"{"\uD800":"value"}"#,
			#"{"\uDC00":"value"}"#,
			#"{"\uD800\u0041":"value"}"#,
		] {
			#expect(throws: KeychainStoreError.integrityValidationFailed) {
				try StrictJSONKeyValidator.validate(Data(json.utf8))
			}
		}
	}

	@Test("journal decoding rejects escaped duplicate operation keys")
	func journalRejectsDuplicateOperationKeys() throws {
		let backend = FakeBackend()
		let transactionId = "00000000-0000-4000-8000-000000000001"
		let target = "vault-id"
		let payload = Data(#"{"environments":{"default":{"TOKEN":"secret"}}}"#.utf8)
		let stage = "__vault_transaction_stage_v3__:\(transactionId):0"
		backend.shared[stage] = payload
		let digest = operationDigest(action: "write", target: target, data: payload)
		backend.shared["__vault_transaction_v3__"] = Data(#"""
		{"schemaVersion":3,"transactionId":"\#(transactionId)","state":"committed","operations":[{"action":"write","targetAccount":"\#(target)","target\u0041ccount":"\#(target)","stagedAccount":"\#(stage)","operationSha256":"\#(digest)"}]}
		"""#.utf8)
		let store = SharedKeychainStore(service: "service", backend: backend)

		#expect(throws: KeychainStoreError.self) {
			try store.recoverVaultTransaction()
		}
		#expect(backend.shared[target] == nil)
	}

	@Test("journal recovery rejects duplicate keys in a staged target")
	func journalRejectsDuplicateStagedTargetKeys() throws {
		let backend = FakeBackend()
		let transactionId = "00000000-0000-4000-8000-000000000001"
		let target = "vault-id"
		let payload = Data(
			#"{"environments":{"default":{"TOKEN":"one","TOKEN":"two"}}}"#.utf8)
		let stage = "__vault_transaction_stage_v3__:\(transactionId):0"
		backend.shared[stage] = payload
		let digest = operationDigest(action: "write", target: target, data: payload)
		backend.shared["__vault_transaction_v3__"] = Data(#"""
		{"schemaVersion":3,"transactionId":"\#(transactionId)","state":"committed","operations":[{"action":"write","targetAccount":"\#(target)","stagedAccount":"\#(stage)","operationSha256":"\#(digest)"}]}
		"""#.utf8)
		let store = SharedKeychainStore(service: "service", backend: backend)

		#expect(throws: KeychainStoreError.self) {
			try store.recoverVaultTransaction()
		}
		#expect(backend.shared[target] == nil)
	}

	@Test("sync metadata transaction targets require canonical vault ID encoding")
	func syncMetadataTargetRejectsBase64Alias() {
		let backend = FakeBackend()
		let store = SharedKeychainStore(service: "service", backend: backend)
		let record = Data(#"{"schemaVersion":3,"vaultId":"vault","metadata":{"isDirty":false,"checkpoints":[]}}"#.utf8)

		#expect(throws: KeychainStoreError.self) {
			try store.applyVaultTransaction([
				.write(account: "__sync_metadata__:dmF1bHQ=", data: record)
			], history: VaultHistorySource(.set))
		}
	}

	@Test("journal recovery rejects retired sync metadata targets")
	func journalRejectsRetiredSyncMetadataTargets() {
		let backend = FakeBackend()
		let store = SharedKeychainStore(service: "service", backend: backend)
		let record = Data(#"{"schemaVersion":2,"vaultId":"vault","metadata":{"isDirty":false,"checkpoints":[]}}"#.utf8)

		#expect(throws: KeychainStoreError.self) {
			try store.applyVaultTransaction([
				.write(account: "__sync_metadata_v2__:dmF1bHQ", data: record)
			], history: VaultHistorySource(.set))
		}
		#expect(throws: KeychainStoreError.self) {
			try store.applyVaultTransaction([
				.delete(account: "__sync_metadata_v2_marker__")
			], history: VaultHistorySource(.set))
		}
	}

	private func operationDigest(action: String, target: String, data: Data?) -> String {
		var input = Data("lpm-vault-transaction-operation\0".utf8)
		input.append(contentsOf: action.utf8)
		input.append(0)
		input.append(contentsOf: target.utf8)
		input.append(0)
		if let data { input.append(data) }
		return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
	}

	@Test("journal project mutations preserve exact oversized-payload errors")
	func journalProjectMutationPreservesOversizedPayloadError() {
		let backend = FakeBackend()
		let service = KeychainService(
			testingService: "oversized-project",
			backend: backend
		)
		let project = VaultProject(
			id: "vault-id",
			name: "Project",
			path: "",
			environments: ["default": ["TOKEN": String(repeating: "x", count: 100_000)]]
		)

		guard case .failure(.dataTooLarge(let byteCount)) = service.applyVaultTransaction(
			project: .create(project, source: VaultHistorySource(.set)),
			data: []
		) else {
			Issue.record("Expected the exact oversized-payload error.")
			return
		}

		#expect(byteCount > VaultConstants.maxVaultSizeWarning)
		#expect(backend.shared.isEmpty)
	}

	@Test("queries require the Team-scoped Data Protection Keychain")
	func protectedQueryContract() throws {
		let query = SecurityKeychainStoreBackend.identityQuery(
			service: "service",
			account: "account"
		)

		#expect(
			query[kSecAttrAccessGroup as String] as? String == VaultConstants.keychainAccessGroup)
		#expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)
		#expect(query[kSecUseKeychain as String] == nil)
	}


	@Test("write verification never rolls back a concurrent protected update")
	func concurrentUpdateAfterWrite() {
		let backend = FakeBackend()
		backend.shared["account"] = Data("previous".utf8)
		backend.sharedValueUpdatedAfterWrite = Data("concurrent".utf8)
		let store = SharedKeychainStore(service: "service", backend: backend)

		#expect(throws: KeychainStoreError.concurrentModification) {
			try store.write(account: "account", data: Data("requested".utf8))
		}
		#expect(backend.shared["account"] == Data("concurrent".utf8))
	}

	@Test("add verification never deletes a concurrent protected update")
	func concurrentUpdateAfterAdd() {
		let backend = FakeBackend()
		backend.sharedValueUpdatedAfterAdd = Data("concurrent".utf8)
		let store = SharedKeychainStore(service: "service", backend: backend)

		#expect(throws: KeychainStoreError.concurrentModification) {
			try store.add(account: "account", data: Data("requested".utf8))
		}
		#expect(backend.shared["account"] == Data("concurrent".utf8))
	}

	@Test("a protected delete failure preserves the protected copy")
	func sharedDeleteFailureIsRecoverable() throws {
		let backend = FakeBackend()
		let value = Data("secret".utf8)
		backend.shared["account"] = value
		backend.rejectSharedDelete = true
		let store = SharedKeychainStore(service: "service", backend: backend)

		#expect(throws: KeychainStoreError.status(operation: "delete", code: errSecNotAvailable)) {
			_ = try store.delete(account: "account")
		}
		#expect(backend.shared["account"] == value)

		backend.rejectSharedDelete = false
		#expect(try store.read(account: "account") == value)
	}

	@Test("a protected read error never creates or replaces key material")
	func readFailureDoesNotWrite() {
		let backend = FakeBackend()
		backend.rejectSharedReads = true
		let store = SharedKeychainStore(service: "service", backend: backend)

		#expect(
			throws: KeychainStoreError.status(operation: "read", code: errSecMissingEntitlement)
		) {
			try store.write(account: "account", data: Data("new".utf8))
		}
		#expect(backend.shared["account"] == nil)
	}

	@Test("general reads bypass cached negative listings and failed writes reset the listing")
	func generalReadsBypassNegativeListingAndFailedWritesResetListing() throws {
		final class ListingBackend: KeychainStoreBackend, @unchecked Sendable {
			var shared: [String: Data] = [:]
			var sharedValueUpdatedAfterAdd: Data?

			func read(service: String, account: String) throws -> Data? { shared[account] }
			func write(service: String, account: String, data: Data) throws { shared[account] = data }
			func add(service: String, account: String, data: Data) throws {
				shared[account] = sharedValueUpdatedAfterAdd ?? data
			}
			func delete(service: String, account: String) throws -> Bool {
				shared.removeValue(forKey: account) != nil
			}
			func accounts(service: String) throws -> [String: VaultCliAccess] {
				shared.mapValues { _ in .automatic }
			}
		}

		let backend = ListingBackend()
		let store = SharedKeychainStore(service: "service", backend: backend)
		try VaultKeychainTransactionLock.withLock {
			_ = try store.listing()
			// Out-of-band creation while listing is cached must still be seen by postcondition reads.
			backend.shared["out-of-band"] = Data("live".utf8)
			#expect(try store.readUnlocked(account: "out-of-band") == Data("live".utf8))
			#expect(try store.read(account: "out-of-band") == Data("live".utf8))
			// Snapshot opt-in still uses cached listing until invalidated.
			#expect(try store.read(account: "out-of-band", useListingCache: true) == nil)

			// A failed add verification must invalidate the cached listing so snapshot reads re-query.
			backend.sharedValueUpdatedAfterAdd = Data("concurrent".utf8)
			#expect(throws: KeychainStoreError.concurrentModification) {
				try store.add(account: "race-item", data: Data("requested".utf8))
			}
			#expect(try store.read(account: "race-item", useListingCache: true) == Data("concurrent".utf8))
		}
	}

	@Test("a refresh interrupting initial project load still loads protection and bindings")
	@MainActor
	func refreshAfterLoadProjectsStillLoadsProtectionAndBindings() async throws {
		let service = KeychainService(
			testingService: "dev.lpm.vault.test.\(UUID().uuidString)",
			backend: KeychainServiceTestBackend(),
			brokerBackend: GatedBrokerBackend()
		)
		let project = VaultProject(
			id: "prot-refresh-1",
			name: "Protected",
			path: "",
			environments: ["default": ["SECRET": "val"]]
		)
		guard case .success = service.createEnvironments(
			vaultId: project.id,
			projectName: project.name,
			projectPath: project.path,
			environments: project.environments,
			source: VaultHistorySource(.set)
		) else {
			Issue.record("Expected createEnvironments to succeed")
			return
		}
		let record = ProtectionRecord(
			vaultId: project.id,
			generation: 1,
			public: [:],
			destinations: []
		)
		_ = try service.enableProtectionResult(
			vaultId: project.id,
			record: record,
			home: LPMHome(defaultIn: URL(fileURLWithPath: "/tmp/lpm-test-home"))
		).get()

		let vaultStore = VaultStore(
			keychainService: service,
			biometricService: MockBiometricService(),
			apiService: MockAPIService()
		)
		vaultStore.isUnlocked = true
		#expect(await vaultStore.loadProjects())
		vaultStore.selectedProjectId = project.id
		await vaultStore.refreshLocalState()
		try #require(try await waitUntil { vaultStore.hasLoadedProtectionState(for: project.id) })
		#expect(vaultStore.isProjectProtected(project.id))
	}

	@Test("a missing selected project bundle does not record protection load state")
	@MainActor
	func missingSelectedProjectBundleLeavesNoProtectionState() async throws {
		let backend = KeychainServiceTestBackend()
		let service = KeychainService(
			testingService: "dev.lpm.vault.test.\(UUID().uuidString)",
			backend: backend
		)
		let project = VaultProject(id: "vanished-1", name: "Vanished", path: "", environments: ["default": ["K": "V"]])
		guard case .success = service.createEnvironments(
			vaultId: project.id,
			projectName: project.name,
			projectPath: project.path,
			environments: project.environments,
			source: VaultHistorySource(.set)
		) else {
			Issue.record("Expected createEnvironments to succeed")
			return
		}

		let vaultStore = VaultStore(
			keychainService: service,
			biometricService: MockBiometricService(),
			apiService: MockAPIService()
		)
		vaultStore.isUnlocked = true
		#expect(await vaultStore.loadProjects())
		guard case .success = service.applyVaultTransaction(
			project: .delete(vaultId: project.id, deletePayload: true),
			data: []
		) else {
			Issue.record("Expected project deletion to succeed")
			return
		}

		vaultStore.selectedProjectId = project.id
		try #require(try await waitUntil { vaultStore.selectedProjectId == nil })
		#expect(!vaultStore.hasLoadedProtectionState(for: project.id))
		#expect(vaultStore.protectionLoadStates[project.id] == nil)
	}

	@Test("a failed snapshot load preserves companion resume notices for the next snapshot")
	func failedSnapshotPreservesResumeNotices() async throws {
		let mock = MockKeychainService()
		let vaultId = "notice-proj-1"
		mock.envStorage[vaultId] = (name: "Notice", path: "", environments: ["default": ["A": "1"]])
		mock.pendingCompanionNotices = [vaultId: CompanionEngine.Plan.Notice(kind: "restore", features: ["protection"])]
		// Corrupt org associations so the first snapshot fails after `projectStatesResult`.
		mock.dataStorage["__org_associations__"] = Data("not-json".utf8)
		let coordinator = VaultPersistenceCoordinator(service: mock)

		let first = await coordinator.loadSnapshot()
		if case .success = first { Issue.record("Expected first snapshot to fail on invalid org associations") }
		#expect(mock.pendingCompanionNotices[vaultId]?.kind == "restore")

		// Repair org associations -> second snapshot succeeds and delivers the notice once.
		mock.dataStorage.removeValue(forKey: "__org_associations__")
		let second = try await coordinator.loadSnapshot().get()
		#expect(second.companionNotices[vaultId]?.kind == "restore")
		#expect(mock.pendingCompanionNotices.isEmpty)
	}
}

@Suite("Keychain error guidance")
struct KeychainErrorGuidanceTests {
	@Test("locked Data Protection Keychain guidance does not suggest legacy ACL approval")
	func lockedKeychainGuidance() {
		let message = KeychainError.keychainLocked.description

		#expect(message.contains("Unlock your login Keychain"))
		#expect(!message.contains("allow LPM Vault"))
	}

	@Test("missing shared entitlement guidance requires an official build")
	func missingEntitlementGuidance() {
		let message = KeychainError.missingEntitlement.description

		#expect(message.contains("shared Keychain access group"))
		#expect(message.contains("official build"))
	}
}
