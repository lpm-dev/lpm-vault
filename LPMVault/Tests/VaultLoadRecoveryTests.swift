import AppKit
import LocalAuthentication
import SwiftUI
import Testing

@testable import LPMVault

@Suite("Vault load recovery")
@MainActor
struct VaultLoadRecoveryStoreTests {
	private func makeStore(
		_ keychain: MockKeychainService,
		biometric: MockBiometricService = MockBiometricService()
	) throws -> (VaultStore, UserDefaults, String) {
		let domain = "vault-load-recovery-\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: domain))
		let store = VaultStore(keychainService: keychain, biometricService: biometric, apiService: MockAPIService(), preferences: defaults)
		return (store, defaults, domain)
	}

	@Test("project load failures do not become obsolete general alerts after navigation")
	func projectFailureOwnsItsPresentation() async throws {
		let keychain = MockKeychainService()
		keychain.failProjectReads = true
		keychain.failureError = .unexpectedStatus(-12345)
		keychain.envStorage["project"] = (name: "Dummy", path: "", environments: ["default": [:]])
		let (store, defaults, domain) = try makeStore(keychain)
		defer { defaults.removePersistentDomain(forName: domain) }
		store.projects = [VaultProject(metadata: VaultProject(id: "project", name: "Dummy", path: "", environments: ["default": [:]]).metadata)]
		store.isUnlocked = true
		store.openProject(id: "project")
		try #require(try await waitUntil { !store.isLoadingSelectedProject })
		#expect(store.selectedProjectLoadFailure == .unavailable)
		#expect(store.error == nil)
		store.selectedProjectId = nil
		#expect(store.selectedProjectLoadFailure == nil)
		#expect(store.error == nil)
		store.lock()
	}

	@Test("retry preserves an independent operation error")
	func retryPreservesIndependentError() async throws {
		let keychain = MockKeychainService()
		keychain.failProjectReads = true
		keychain.envStorage["project"] = (name: "Dummy", path: "", environments: ["default": [:]])
		let (store, defaults, domain) = try makeStore(keychain)
		defer { defaults.removePersistentDomain(forName: domain) }
		store.projects = [VaultProject(metadata: VaultProject(id: "project", name: "Dummy", path: "", environments: ["default": [:]]).metadata)]
		store.isUnlocked = true
		store.openProject(id: "project")
		try #require(try await waitUntil { !store.isLoadingSelectedProject })
		store.error = "Could not clear the shared LPM session."
		keychain.failProjectReads = false
		store.retrySelectedProjectLoad()
		#expect(store.error == "Could not clear the shared LPM session.")
		try #require(try await waitUntil { !store.isLoadingSelectedProject })
		#expect(store.selectedProjectLoadFailure == nil)
		#expect(store.error == "Could not clear the shared LPM session.")
		store.lock()
	}

	@Test("authentication cancellation clears a previous failure without reporting another")
	func cancellationIsQuiet() async throws {
		let biometric = MockBiometricService()
		biometric.shouldSucceed = false
		biometric.failureOutcome = .failed
		let (store, defaults, domain) = try makeStore(MockKeychainService(), biometric: biometric)
		defer { defaults.removePersistentDomain(forName: domain) }
		await store.unlock()
		#expect(store.unlockFailure == .authentication)
		biometric.failureOutcome = .cancelled
		await store.unlock()
		#expect(store.unlockFailure == nil)
		#expect(!store.isUnlocked)
		#expect(!store.isUnlocking)
	}

	@Test("native authentication cancellations stay quiet", arguments: [LAError.Code.userCancel, .appCancel, .systemCancel, .userFallback])
	func nativeCancellationIsQuiet(code: LAError.Code) {
		#expect(BiometricService.outcome(for: NSError(domain: LAError.errorDomain, code: code.rawValue)) == .cancelled)
	}

	@Test("recovery messages distinguish macOS authentication from Keychain access")
	func recoveryMessagesNameTheSystem() {
		#expect(VaultLoadFailure.keychainLocked.message == "macOS did not allow Keychain access. Unlock your Mac and retry. If access still fails, check your login Keychain.")
		#expect(VaultLoadFailure.authentication.message == "Could not authenticate with macOS. Try Touch ID or your Mac login password again.")
	}

	@Test("native authentication failure is actionable without exposing native details")
	func nativeFailureIsActionable() {
		#expect(BiometricService.outcome(for: NSError(domain: LAError.errorDomain, code: LAError.Code.authenticationFailed.rawValue)) == .failed)
		#expect(!VaultLoadFailure(.unexpectedStatus(-12345)).message.contains("12345"))
		#expect(VaultLoadFailure(.missingEntitlement) == .unsupportedBuild)
		#expect(VaultLoadFailure(.encodingFailed) == .invalidState)
	}
}

extension SheetInteractionTests {
	@Suite("Vault load recovery, rendered", .serialized)
	@MainActor
	struct VaultLoadRecoveryTests {
		@Test("failed protected-state loading explains recovery on the locked screen")
		func unlockFailureIsVisible() async throws {
			let keychain = MockKeychainService()
			keychain.failProjectReads = true
			keychain.failureError = .keychainLocked
			let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(), apiService: MockAPIService())
			await store.unlock()
			#expect(!store.isUnlocked)
			let text = try await AccessibilityTree.text(
				of: ContentView(store: store).environment(\.colorScheme, .light),
				size: CGSize(width: 1040, height: 640))
			#expect(text.contains("macOS did not allow Keychain access"))
			#expect(text.contains("Support"))
			keychain.failProjectReads = false
			await store.unlock()
			#expect(store.isUnlocked)
			#expect(store.unlockFailure == nil)
		}

		@Test("failed project loading offers retry instead of an empty vault")
		func projectFailureIsVisible() async throws {
			let keychain = MockKeychainService()
			keychain.failProjectReads = true
			keychain.failureError = .keychainLocked
			let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(), apiService: MockAPIService())
			let project = VaultProject(id: "project", name: "Dummy", path: "", environments: ["default": ["TOKEN": "dummy-secret"]])
			keychain.envStorage["project"] = (name: project.name, path: project.path, environments: project.environments)
			store.projects = [VaultProject(metadata: project.metadata)]
			store.isUnlocked = true
			store.openProject(id: "project")
			try #require(try await waitUntil { !store.isLoadingSelectedProject })
			let text = try await AccessibilityTree.text(
				of: ContentView(store: store).environment(UpdateChecker()).environment(\.colorScheme, .light),
				size: CGSize(width: 1040, height: 640))
			#expect(text.contains("Retry"))
			#expect(text.contains("macOS did not allow Keychain access"))
			#expect(!text.contains("dummy-secret"))
			keychain.failProjectReads = false
			store.retrySelectedProjectLoad()
			try #require(try await waitUntil { !store.isLoadingSelectedProject })
			#expect(store.selectedProjectLoadFailure == nil)
			#expect(store.selectedProject?.secrets(for: "default")["TOKEN"] == "dummy-secret")
			store.lock()
			#expect(store.selectedProjectLoadFailure == nil)
			#expect(store.selectedProject?.hasLoadedEnvironments == false)
		}
	}
}
