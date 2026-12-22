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
/// Real Argon2id sealing, opening, and format validation remain tested in `BackupFormatTests`.
enum TestBackupCodec {
	private static let magic = Data("LPMTESTBAK1\0".utf8)

	static let fast = BackupEngine.Codec(seal: seal, openSplit: openSplit)

	static func seal(payload: SecretBytes, passphrase: String) -> Result<Data, BackupEngine.Failure> {
		guard !passphrase.isEmpty else { return .failure(.passphraseEmpty) }
		guard payload.count <= BackupEngine.maximumFileBytes else { return .failure(.tooLarge) }
		let phraseData = Data(passphrase.utf8)
		var length = UInt32(phraseData.count).bigEndian
		var out = Data()
		out.reserveCapacity(magic.count + 4 + phraseData.count + payload.count)
		out.append(magic)
		withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
		out.append(phraseData)
		payload.withUnsafeBytes { out.append(contentsOf: $0) }
		return .success(out)
	}

	static func open(_ file: Data, passphrase: String) -> Result<SecretBytes, BackupEngine.Failure> {
		guard file.count <= BackupEngine.maximumFileBytes else { return .failure(.tooLarge) }
		guard file.starts(with: magic) else { return .failure(.notABackup) }
		let lengthStart = magic.count
		guard file.count >= lengthStart + 4 else { return .failure(.damaged) }
		let phraseLength = Int(
			UInt32(file[lengthStart]) << 24
			| UInt32(file[lengthStart + 1]) << 16
			| UInt32(file[lengthStart + 2]) << 8
			| UInt32(file[lengthStart + 3])
		)
		let phraseStart = lengthStart + 4
		let payloadStart = phraseStart + phraseLength
		guard payloadStart <= file.count else { return .failure(.damaged) }
		guard Data(file[phraseStart..<payloadStart]) == Data(passphrase.utf8) else {
			return .failure(.wrongPassphrase)
		}
		let payload = file[payloadStart...]
		return .success(payload.withUnsafeBytes { SecretBytes(copying: $0) })
	}

	static func openSplit(_ file: Data, passphrase: String) -> Result<(payload: SecretBytes, keys: BackupKeys), BackupEngine.Failure> {
		open(file, passphrase: passphrase).flatMap { raw in
			let rawData = raw.withUnsafeBytes { Data($0) }
			guard var root = try? LPMConfigJSON(parsing: rawData, rejectDuplicateKeys: true),
				case .object(var members) = root
			else {
				return .failure(.invalidContents(reason: "invalid_json", offset: nil))
			}
			var keys = BackupKeys()
			if let index = members.firstIndex(where: { $0.key == "keys" }) {
				let keyValue = members.remove(at: index).value
				guard let parsed = parseKeys(keyValue) else {
					return .failure(.invalidContents(reason: "invalid_keys", offset: nil))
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

	private static func secretBytes(from string: String) -> SecretBytes {
		let data = Data(string.utf8)
		return data.withUnsafeBytes { SecretBytes(copying: $0) }
	}

	private static func parseKeys(_ value: LPMConfigJSON) -> BackupKeys? {
		guard case .object = value else { return nil }
		var keys = BackupKeys()
		if case .array(let roots)? = value["personalRoots"] {
			for item in roots {
				guard case .string(let account)? = item["account"],
					case .string(let key)? = item["key"]
				else { return nil }
				keys.personalRoots.append(.init(account: account, key: secretBytes(from: key)))
			}
		}
		if case .array(let sharing)? = value["sharingKeys"] {
			for item in sharing {
				guard case .string(let account)? = item["account"] else { return nil }
				let live: SecretBytes? = if case .string(let s)? = item["live"] { secretBytes(from: s) } else { nil }
				let pending: SecretBytes? = if case .string(let s)? = item["pending"] { secretBytes(from: s) } else { nil }
				keys.sharingKeys.append(.init(account: account, live: live, pending: pending))
			}
		}
		if case .string(let wrapping)? = value["wrappingKey"] {
			keys.wrappingKey = secretBytes(from: wrapping)
		}
		if case .array(let floors)? = value["keyFloors"] {
			for item in floors {
				guard case .string(let digest)? = item["name"],
					case .number(let raw)? = item["version"],
					let version = Int(raw)
				else { return nil }
				keys.floors.append(.init(digest: digest, version: version))
			}
		}
		if case .array(let creds)? = value["brokerCredentials"] {
			for item in creds {
				guard case .string(let vaultId)? = item["vaultId"],
					case .string(let bindingId)? = item["bindingId"],
					case .string(let credential)? = item["credential"]
				else { return nil }
				keys.brokerCredentials.append(.init(
					vaultId: vaultId,
					bindingId: bindingId,
					credential: secretBytes(from: credential)
				))
			}
		}
		return keys
	}
}
