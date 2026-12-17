import Foundation

enum VaultConstants {
	/// Keychain service name — shared with LPM CLI (Rust)
	static let keychainService = "dev.lpm.vault"

	/// Team-ID-scoped Data Protection Keychain group shared with the signed CLI.
	static let keychainAccessGroup = "823S8YKMRW.dev.lpm.vault.shared"

	/// Team-ID-scoped Data Protection Keychain group shared with LPM Vault Agent only
	/// (never readable by the CLI or the sandboxed Relay).
	static let brokerKeychainAccessGroup = "823S8YKMRW.dev.lpm.vault.broker"

	/// Keychain service for broker bindings, credentials, authoritative protection
	/// copies, and session log inside `brokerKeychainAccessGroup`.
	static let brokerKeychainService = "dev.lpm.vault.broker"

	/// Mac-level open account in `keychainService` holding the 32-byte task-cache
	/// HMAC key for hidden-value fingerprints.
	static let cacheHmacKeychainAccount = "__lpm_cache_hmac__"

	/// Open account in `keychainService` written by LPM Vault after Touch ID for
	/// short-lived browser pairing allowances read by the CLI.
	static let pairingAllowanceKeychainAccount = "__lpm_pairing_allowance__"

	/// Keychain service for CLI auth tokens
	static let cliAuthService = "lpm-cli"

	/// Keychain service for the folders on this Mac that may use each
	/// project's values through the LPM CLI, shared with the CLI, without
	/// approval so the CLI checks a folder without asking.
	static let cliFolderLinksKeychainService = "dev.lpm.vault.links"

	/// The app's own Keychain group, named by its application identifier. The
	/// signed CLI has a different identifier, so it can't read these items.
	static let appKeychainAccessGroup = "823S8YKMRW.dev.lpm.vault"

	/// Keychain service for publish destinations, publish history and the
	/// fingerprint key, kept in `appKeychainAccessGroup`.
	static let publishingKeychainService = "dev.lpm.vault.publishing"

	/// Keychain service for platform connections and their access tokens,
	/// kept in `appKeychainAccessGroup`.
	static let platformConnectionsKeychainService = "dev.lpm.vault.platforms"

	/// Keychain service for the cleanup of platform connections LPM Vault
	/// retired: the tokens it's still revoking, the notes of those it couldn't
	/// confirm, and the salt of Cloudflare logins' labels, kept in `appKeychainAccessGroup`.
	static let platformCleanupKeychainService = "dev.lpm.vault.platform-cleanup"

	/// Maximum recommended vault size in bytes (90KB warning threshold)
	static let maxVaultSizeWarning = 90 * 1024

	/// Biometric auth cache duration in seconds (2 minutes)
	static let biometricCacheDuration: TimeInterval = 2 * 60

	/// How long before the vault locks itself the title bar counts down.
	static let vaultAutoLockCountdownDuration: TimeInterval = 30

	/// LPM API base URL
	static let apiBaseURL = URL(string: "https://lpm.dev")!

	#if DEBUG
	/// Local API base URL used only by debug builds.
	static let localAPIBaseURL = URL(string: "http://localhost:3000")!
	#endif
}
