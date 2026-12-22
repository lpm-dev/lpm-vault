import Foundation

@testable import LPMVault

final class BackupTestGate: @unchecked Sendable {
	private let condition = NSCondition()
	private var entered = false
	private var released = false

	var isWaiting: Bool { condition.withLock { entered && !released } }

	func pause() {
		condition.lock()
		entered = true
		while !released { condition.wait() }
		condition.unlock()
	}

	func release() {
		condition.lock()
		released = true
		condition.broadcast()
		condition.unlock()
	}
}

final class GatedBackupKeyBackend: KeychainStoreBackend, @unchecked Sendable {
	let base = InMemoryKeychainBackend()
	let gate = BackupTestGate()
	private let lock = NSLock()
	private var armed = false

	func arm() { lock.withLock { armed = true } }

	func read(service: String, account: String) throws -> Data? { try base.read(service: service, account: account) }
	func write(service: String, account: String, data: Data) throws { try base.write(service: service, account: account, data: data) }
	func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		try base.write(service: service, account: account, data: data, access: access)
	}
	func cliAccess(service: String, account: String) throws -> VaultCliAccess { try base.cliAccess(service: service, account: account) }
	func setCliAccess(service: String, account: String, access: VaultCliAccess) throws -> VaultCliAccess {
		try base.setCliAccess(service: service, account: account, access: access)
	}
	func add(service: String, account: String, data: Data) throws {
		let pause = lock.withLock {
			let pause = armed
			armed = false
			return pause
		}
		if pause { gate.pause() }
		try base.add(service: service, account: account, data: data)
	}
	func add(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		let pause = lock.withLock {
			let pause = armed
			armed = false
			return pause
		}
		if pause { gate.pause() }
		try base.add(service: service, account: account, data: data, access: access)
	}
	func delete(service: String, account: String) throws -> Bool { try base.delete(service: service, account: account) }
	func accounts(service: String) throws -> [String: VaultCliAccess] { try base.accounts(service: service) }
}

/// Fast in-process backup codec for behavioral export/restore tests.
/// Real Argon2id sealing, opening, and format validation remain tested in `BackupFormatTests`
/// and in the live store integration tests in `BackupExportTests` and `BackupRestoreTests`.
enum TestBackupCodec {
	private static let magic = Data("LPMTESTBAK1\0".utf8)
	private static let allowedKeyFields: Set<String> = [
		"personalRoots", "sharingKeys", "wrappingKey", "keyFloors", "brokerCredentials",
	]

	static let fast = BackupEngine.Codec(seal: seal, openSplit: openSplit)

	static func seal(payload: SecretBytes, passphrase: String) -> Result<Data, BackupEngine.Failure> {
		guard !passphrase.isEmpty else { return .failure(.passphraseEmpty) }
		guard passphrase.utf8.count <= BackupEngine.maximumPassphraseBytes else { return .failure(.passphraseTooLong) }
		switch BackupEngine.strength(of: passphrase) {
		case .success(let strength) where !strength.acceptable:
			return .failure(.passphraseWeak(guessesLog10: strength.guessesLog10))
		case .failure(let failure):
			return .failure(failure)
		case .success:
			break
		}
		guard payload.count <= BackupEngine.maximumFileBytes else { return .failure(.tooLarge) }
		let phraseData = Data(passphrase.utf8)
		let totalBytes = magic.count + 4 + phraseData.count + payload.count
		guard totalBytes <= BackupEngine.maximumFileBytes else { return .failure(.tooLarge) }
		var length = UInt32(phraseData.count).bigEndian
		var out = Data()
		out.reserveCapacity(totalBytes)
		out.append(magic)
		withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
		out.append(phraseData)
		payload.withUnsafeBytes { out.append(contentsOf: $0) }
		return .success(out)
	}

	static func open(_ file: Data, passphrase: String) -> Result<SecretBytes, BackupEngine.Failure> {
		guard !passphrase.isEmpty else { return .failure(.passphraseEmpty) }
		guard passphrase.utf8.count <= BackupEngine.maximumPassphraseBytes else { return .failure(.passphraseTooLong) }
		guard file.count <= BackupEngine.maximumFileBytes else { return .failure(.tooLarge) }
		guard file.starts(with: magic) else { return .failure(.notABackup) }
		let base = file.startIndex
		let lengthStart = base + magic.count
		guard file.count >= magic.count + 4 else { return .failure(.damaged) }
		let phraseLength = Int(
			UInt32(file[lengthStart]) << 24
			| UInt32(file[lengthStart + 1]) << 16
			| UInt32(file[lengthStart + 2]) << 8
			| UInt32(file[lengthStart + 3])
		)
		let phraseStart = lengthStart + 4
		let payloadStart = phraseStart + phraseLength
		guard payloadStart <= file.endIndex else { return .failure(.damaged) }
		guard Data(file[phraseStart..<payloadStart]) == Data(passphrase.utf8) else {
			return .failure(.wrongPassphrase)
		}
		let payload = file[payloadStart..<file.endIndex]
		return .success(payload.withUnsafeBytes { SecretBytes(copying: $0) })
	}

	static func openSplit(_ file: Data, passphrase: String) -> Result<(payload: SecretBytes, keys: BackupKeys), BackupEngine.Failure> {
		open(file, passphrase: passphrase).flatMap { raw in
			let rawData = raw.withUnsafeBytes { Data($0) }
			guard var root = try? LPMConfigJSON(parsing: rawData, rejectDuplicateKeys: true) else {
				return .failure(.invalidContents(reason: "syntax", offset: nil))
			}
			guard case .object(var members) = root else {
				return .failure(.invalidContents(reason: "structure", offset: nil))
			}
			var keys = BackupKeys()
			if let index = members.firstIndex(where: { $0.key == "keys" }) {
				let keyValue = members.remove(at: index).value
				guard let parsed = parseKeys(keyValue) else {
					return .failure(.invalidContents(reason: "structure", offset: nil))
				}
				keys = parsed
				root = .object(members)
			}
			guard let stripped = try? root.compactData(maximumBytes: BackupEngine.maximumFileBytes) else {
				return .failure(.tooLarge)
			}
			let strippedBytes = stripped.withUnsafeBytes { SecretBytes(copying: $0) }
			return .success((strippedBytes, keys))
		}
	}

	private static func hasOnlyAllowedFields(_ value: LPMConfigJSON, allowed: Set<String>) -> Bool {
		guard case .object(let members) = value else { return false }
		return members.allSatisfy { allowed.contains($0.key) }
	}

	private static func parseKeys(_ value: LPMConfigJSON) -> BackupKeys? {
		guard hasOnlyAllowedFields(value, allowed: allowedKeyFields) else { return nil }
		var keys = BackupKeys()
		if let rawRoots = value["personalRoots"] {
			guard case .array(let roots) = rawRoots else { return nil }
			for item in roots {
				guard hasOnlyAllowedFields(item, allowed: ["account", "key"]),
					case .string(let account)? = item["account"],
					case .string(let key)? = item["key"]
				else { return nil }
				keys.personalRoots.append(.init(account: account, key: SecretBytes(utf8: key)))
			}
		}
		if let rawSharing = value["sharingKeys"] {
			guard case .array(let sharing) = rawSharing else { return nil }
			for item in sharing {
				guard hasOnlyAllowedFields(item, allowed: ["account", "live", "pending"]),
					case .string(let account)? = item["account"]
				else { return nil }
				let live: SecretBytes?
				if let rawLive = item["live"] {
					guard case .string(let s) = rawLive else { return nil }
					live = SecretBytes(utf8: s)
				} else {
					live = nil
				}
				let pending: SecretBytes?
				if let rawPending = item["pending"] {
					guard case .string(let s) = rawPending else { return nil }
					pending = SecretBytes(utf8: s)
				} else {
					pending = nil
				}
				keys.sharingKeys.append(.init(account: account, live: live, pending: pending))
			}
		}
		if let rawWrapping = value["wrappingKey"] {
			guard case .string(let wrapping) = rawWrapping else { return nil }
			keys.wrappingKey = SecretBytes(utf8: wrapping)
		}
		if let rawFloors = value["keyFloors"] {
			guard case .array(let floors) = rawFloors else { return nil }
			for item in floors {
				guard hasOnlyAllowedFields(item, allowed: ["name", "version"]),
					case .string(let digest)? = item["name"],
					case .number(let raw)? = item["version"],
					let version = Int(raw), version > 0
				else { return nil }
				keys.floors.append(.init(digest: digest, version: version))
			}
		}
		if let rawCreds = value["brokerCredentials"] {
			guard case .array(let creds) = rawCreds else { return nil }
			for item in creds {
				guard hasOnlyAllowedFields(item, allowed: ["vaultId", "bindingId", "credential"]),
					case .string(let vaultId)? = item["vaultId"],
					case .string(let bindingId)? = item["bindingId"],
					case .string(let credential)? = item["credential"]
				else { return nil }
				keys.brokerCredentials.append(.init(
					vaultId: vaultId,
					bindingId: bindingId,
					credential: SecretBytes(utf8: credential)
				))
			}
		}
		return keys
	}
}
