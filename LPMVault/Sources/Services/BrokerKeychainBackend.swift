import Foundation
import LocalAuthentication
import Security

/// Keychain items in the broker access group (`823S8YKMRW.dev.lpm.vault.broker`),
/// shared between LPM Vault and LPM Vault Agent only (never readable by the CLI
/// or the sandboxed Relay).
protocol BrokerKeychainItemBackend: Sendable {
	func setAuthenticationContext(_ context: LAContext?)
	func read(account: String) throws -> Data?
	func readSecret(account: String) throws -> SecretBytes?
	func write(account: String, data: Data, access: VaultCliAccess) throws
	func writeSecret(account: String, secret: SecretBytes, access: VaultCliAccess) throws
	@discardableResult
	func delete(account: String) throws -> Bool
	func cliAccess(account: String) throws -> VaultCliAccess
	@discardableResult
	func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess
	func setCliAccessIfPresent(account: String, access: VaultCliAccess) throws -> Bool
	func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>]
	func probe(account: String, openAccounts: [String]) -> KeychainProbeOutcome
}

extension BrokerKeychainItemBackend {
	func setAuthenticationContext(_ context: LAContext?) {}

	func readSecret(account: String) throws -> SecretBytes? {
		guard var data = try read(account: account) else { return nil }
		defer { data.resetBytes(in: 0..<data.count) }
		return data.withUnsafeBytes { SecretBytes(copying: $0) }
	}

	func writeSecret(account: String, secret: SecretBytes, access: VaultCliAccess) throws {
		let copy = secret.withUnsafeBytes { Data($0) }
		try write(account: account, data: copy, access: access)
	}

	func setCliAccessIfPresent(account: String, access: VaultCliAccess) throws -> Bool {
		do {
			_ = try setCliAccess(account: account, access: access)
			return true
		} catch let error as KeychainStoreError where error.statusCode == errSecItemNotFound {
			return false
		}
	}

	func probe(account: String, openAccounts: [String]) -> KeychainProbeOutcome {
		do {
			guard try read(account: account) != nil else { return .absent }
			return try cliAccess(account: account) == .requireApproval ? .protected : .automatic
		} catch {
			return .inconclusive
		}
	}
}

/// Data Protection Keychain backend for the broker access group
/// (`823S8YKMRW.dev.lpm.vault.broker`). Every `SecItem*` call specifies
/// `kSecAttrAccessGroup` explicitly, sets `kSecAttrSynchronizable = false`,
/// and stores items `WhenUnlockedThisDeviceOnly`.
struct BrokerKeychainBackend: BrokerKeychainItemBackend {
	let service: String
	private let authentication: KeychainAuthenticationContext

	init(
		service: String = LPMHome.current.service(VaultConstants.brokerKeychainService),
		authentication: KeychainAuthenticationContext = KeychainAuthenticationContext()
	) {
		self.service = service
		self.authentication = authentication
	}

	func setAuthenticationContext(_ context: LAContext?) {
		authentication.replace(with: context)
	}

	func read(account: String) throws -> Data? {
		var query = identityQuery(account: account)
		query[kSecUseAuthenticationContext as String] = authentication.current()
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne
		var result: AnyObject?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "read broker item", code: status)
		}
		guard let data = result as? Data else {
			throw KeychainStoreError.status(operation: "read broker item", code: errSecInternalComponent)
		}
		return data
	}

	func readSecret(account: String) throws -> SecretBytes? {
		var query = identityQuery(account: account)
		query[kSecUseAuthenticationContext as String] = authentication.current()
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne
		var result: AnyObject?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "read broker item", code: status)
		}
		guard let cfData = result as? NSData else {
			throw KeychainStoreError.status(operation: "read broker item", code: errSecInternalComponent)
		}
		return withExtendedLifetime(cfData) {
			let raw = UnsafeRawBufferPointer(start: cfData.bytes, count: cfData.length)
			return SecretBytes(copying: raw)
		}
	}

	func writeSecret(account: String, secret: SecretBytes, access: VaultCliAccess) throws {
		try secret.withUnsafeBytes { bytes in
			guard let base = bytes.baseAddress else {
				try write(account: account, data: Data(), access: access)
				return
			}
			// Safe because SecItemAdd/SecItemUpdate copy the CFData bytes
			// synchronously before returning.
			let view = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: bytes.count, deallocator: .none)
			try write(account: account, data: view, access: access)
		}
	}

	func write(account: String, data: Data, access: VaultCliAccess) throws {
		var query = identityQuery(account: account)
		query[kSecUseAuthenticationContext as String] = authentication.current()
		var attributes = try SecurityKeychainStoreBackend.approvalAttributes(access)
		attributes[kSecValueData as String] = data
		let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
		if status == errSecSuccess { return }
		guard status == errSecItemNotFound else {
			throw KeychainStoreError.status(operation: "write broker item", code: status)
		}
		var addQuery = identityQuery(account: account)
		addQuery.merge(try SecurityKeychainStoreBackend.approvalAttributes(access)) { _, replacement in replacement }
		addQuery[kSecValueData as String] = data
		let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
		if addStatus == errSecDuplicateItem {
			let retryStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
			guard retryStatus == errSecSuccess else {
				throw KeychainStoreError.status(operation: "write broker item", code: retryStatus)
			}
			return
		}
		guard addStatus == errSecSuccess else {
			throw KeychainStoreError.status(operation: "add broker item", code: addStatus)
		}
	}

	@discardableResult
	func delete(account: String) throws -> Bool {
		let status = SecItemDelete(identityQuery(account: account) as CFDictionary)
		if status == errSecItemNotFound { return false }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "delete broker item", code: status)
		}
		return true
	}

	func cliAccess(account: String) throws -> VaultCliAccess {
		var query = identityQuery(account: account)
		query[kSecReturnAttributes as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne
		query[kSecUseAuthenticationContext as String] = authentication.current()
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return .automatic }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "read broker item approval", code: status)
		}
		guard let attributes = result as? [String: Any] else {
			throw KeychainStoreError.integrityValidationFailed
		}
		return try SecurityKeychainStoreBackend.cliAccess(attributes: attributes)
	}

	@discardableResult
	func setCliAccess(account: String, access: VaultCliAccess) throws -> VaultCliAccess {
		var query = identityQuery(account: account)
		let attributes = try SecurityKeychainStoreBackend.approvalAttributes(access)
		let saved = try authentication.withoutPrompts {
			query[kSecUseAuthenticationContext as String] = authentication.current()
			let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
			guard status == errSecSuccess else {
				throw KeychainStoreError.status(operation: "change broker item approval", code: status)
			}
			return try cliAccess(account: account)
		}
		guard saved == access else {
			throw KeychainStoreError.integrityValidationFailed
		}
		return saved
	}

	func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
		var query = Self.serviceQuery(service)
		query[kSecReturnAttributes as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitAll
		query[kSecUseAuthenticationContext as String] = authentication.current()
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return [:] }
		guard status == errSecSuccess else {
			throw KeychainStoreError.status(operation: "list broker items", code: status)
		}
		guard let records = result as? [[String: Any]] else {
			throw KeychainStoreError.integrityValidationFailed
		}
		return try SecurityKeychainStoreBackend.listing(records: records).readings
	}

	func probe(account: String, openAccounts: [String]) -> KeychainProbeOutcome {
		let context = LAContext()
		context.interactionNotAllowed = true
		context.touchIDAuthenticationAllowableReuseDuration = 0
		defer { context.invalidate() }
		func status(of itemAccount: String) -> OSStatus {
			var query = identityQuery(account: itemAccount)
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

	func identityQuery(account: String) -> [String: Any] {
		var query = Self.serviceQuery(service)
		query[kSecAttrAccount as String] = account
		return query
	}

	static func serviceQuery(_ service: String) -> [String: Any] {
		[
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccessGroup as String: VaultConstants.brokerKeychainAccessGroup,
			kSecAttrSynchronizable as String: false,
			kSecUseDataProtectionKeychain as String: true,
		]
	}
}

/// Adapts the broker Keychain group for `LPMHomeMove`, preserving each item's
/// `VaultCliAccess` (including `.requireApproval` on `credentials:<b64url>`).
struct BrokerGroupKeychain: LPMHomeKeychain {
	private let authentication: KeychainAuthenticationContext

	init(authentication: KeychainAuthenticationContext = KeychainAuthenticationContext()) {
		self.authentication = authentication
	}

	func setAuthenticationContext(_ context: LAContext?) {
		authentication.replace(with: context)
	}

	func accounts(service: String) throws -> [String: VaultCliAccess] {
		let readings = try BrokerKeychainBackend(service: service, authentication: authentication).listing()
		return try readings.mapValues { try $0.get() }
	}

	func read(service: String, account: String) throws -> Data? {
		try BrokerKeychainBackend(service: service, authentication: authentication).read(account: account)
	}

	func write(service: String, account: String, data: Data, access: VaultCliAccess) throws {
		try BrokerKeychainBackend(service: service, authentication: authentication).write(account: account, data: data, access: access)
	}

	@discardableResult
	func delete(service: String, account: String) throws -> Bool {
		try BrokerKeychainBackend(service: service, authentication: authentication).delete(account: account)
	}
}

/// Typed high-level operations on the broker Keychain group for bindings,
/// credentials, authoritative protection copies, and session log.
struct BrokerKeychainStore: Sendable {
	let backend: any BrokerKeychainItemBackend

	init(backend: any BrokerKeychainItemBackend = BrokerKeychainBackend()) {
		self.backend = backend
	}

	func setAuthenticationContext(_ context: LAContext?) {
		backend.setAuthenticationContext(context)
	}

	func readProtection(vaultId: String) throws -> ProtectionRecord? {
		let account = try BrokeredEngine.protectionAccount(vaultId: vaultId)
		guard let data = try backend.read(account: account) else { return nil }
		return try ProtectionRecord.parse(vaultId: vaultId, data: data)
	}

	func writeProtection(_ record: ProtectionRecord) throws {
		let account = try BrokeredEngine.protectionAccount(vaultId: record.vaultId)
		let data = try record.encoded()
		try backend.write(account: account, data: data, access: .automatic)
	}

	@discardableResult
	func deleteProtection(vaultId: String) throws -> Bool {
		let account = try BrokeredEngine.protectionAccount(vaultId: vaultId)
		return try backend.delete(account: account)
	}

	func readBindings(vaultId: String) throws -> (record: ProjectBindingsRecord, raw: Data)? {
		let account = try BrokeredEngine.bindingsAccount(vaultId: vaultId)
		guard let data = try backend.read(account: account) else { return nil }
		_ = try BrokeredEngine.validateBindings(vaultId: vaultId, bindings: data)
		return (try ProjectBindingsRecord.decode(data), data)
	}

	func writeBindings(_ record: ProjectBindingsRecord) throws -> Data {
		let data = try record.encoded()
		_ = try BrokeredEngine.validateBindings(vaultId: record.vaultId, bindings: data)
		try writeValidatedBindings(raw: data, vaultId: record.vaultId)
		return data
	}

	func writeValidatedBindings(raw data: Data, vaultId: String) throws {
		let account = try BrokeredEngine.bindingsAccount(vaultId: vaultId)
		try backend.write(account: account, data: data, access: .automatic)
	}

	@discardableResult
	func deleteBindings(vaultId: String) throws -> Bool {
		let account = try BrokeredEngine.bindingsAccount(vaultId: vaultId)
		return try backend.delete(account: account)
	}

	func readCredentials(vaultId: String) throws -> SecretBytes? {
		let account = try BrokeredEngine.credentialsAccount(vaultId: vaultId)
		return try backend.readSecret(account: account)
	}

	func writeCredentials(vaultId: String, record: SecretBytes, access: VaultCliAccess) throws {
		let account = try BrokeredEngine.credentialsAccount(vaultId: vaultId)
		try backend.writeSecret(account: account, secret: record, access: access)
	}

	@discardableResult
	func deleteCredentials(vaultId: String) throws -> Bool {
		let account = try BrokeredEngine.credentialsAccount(vaultId: vaultId)
		return try backend.delete(account: account)
	}

	func setCredentialsCliAccess(vaultId: String, access: VaultCliAccess) throws -> Bool {
		let account = try BrokeredEngine.credentialsAccount(vaultId: vaultId)
		return try backend.setCliAccessIfPresent(account: account, access: access)
	}

	func deleteAllProjectRecords(vaultId: String) throws {
		let accounts = try BrokeredEngine.accounts(spell: [
			.init(role: .bindings, vaultId: vaultId),
			.init(role: .credentials, vaultId: vaultId),
			.init(role: .protection, vaultId: vaultId),
		]).spelled
		for account in accounts {
			_ = try backend.delete(account: account)
		}
		_ = try backend.delete(account: SharedKeychainStore.pendingConversionAccount(vaultId: vaultId))
		_ = try backend.delete(account: SharedKeychainStore.pendingDisableProtectionAccount(vaultId: vaultId))
	}

	func listing() throws -> [String: Result<VaultCliAccess, KeychainStoreError>] {
		try backend.listing()
	}

	func probeCredentials(vaultId: String) throws -> KeychainProbeOutcome {
		let accounts = try BrokeredEngine.accounts(spell: [
			.init(role: .credentials, vaultId: vaultId),
			.init(role: .bindings, vaultId: vaultId),
			.init(role: .protection, vaultId: vaultId),
			.init(role: .sessionLog, vaultId: nil),
		]).spelled
		guard accounts.count == 4 else { return .inconclusive }
		return backend.probe(account: accounts[0], openAccounts: Array(accounts.dropFirst()))
	}
}
