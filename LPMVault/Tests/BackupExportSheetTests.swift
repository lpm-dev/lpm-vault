import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Backup export sheet", .serialized) @MainActor struct BackupExportSheetTests {
		private static let strong = "harbor velvet ninety cactus orbit maple"

		private struct Fixture {
			let store: VaultStore
			let biometric: MockBiometricService
			let folder: URL

			var destination: URL { folder.appending(path: "LPM Vault.lpmbackup") }

			func tearDown() {
				try? FileManager.default.removeItem(at: folder)
				UserDefaults().removePersistentDomain(forName: folder.lastPathComponent)
			}
		}

		private func fixture(keys: InMemoryKeychainBackend = InMemoryKeychainBackend()) async throws -> Fixture {
			let folder = FileManager.default.temporaryDirectory.appending(path: "lpm-backup-sheet-\(UUID().uuidString)", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			let defaults = try #require(UserDefaults(suiteName: folder.lastPathComponent))
			let keychain = MockKeychainService()
			let environments = ["default": ["TOKEN": "a", "URL": "https://x"]]
			keychain.envStorage["vault-a"] = (name: "api", path: "/tmp/api", environments: environments)
			let biometric = MockBiometricService()
			let store = VaultStore(
				keychainService: keychain, biometricService: biometric, apiService: MockAPIService(), preferences: defaults,
				projectIconsDirectory: folder.appending(path: "icons", directoryHint: .isDirectory),
				backupKeys: .inMemory(keys, home: try testLPMHome(in: folder)),
				backupCodec: TestBackupCodec.fast)
			store.projects = [VaultProject(id: "vault-a", name: "api", path: "/tmp/api", environments: environments)]
			store.isUnlocked = true
			_ = try await store.publishing.save(vercelDestination(source: "default"), to: "vault-a").get()
			return Fixture(store: store, biometric: biometric, folder: folder)
		}

		private func host(_ fixture: Fixture, chosen: @escaping @MainActor (String) -> URL? = { _ in nil }) -> SheetTestHost<BackupExportSheet> {
			SheetTestHost(BackupExportSheet(store: fixture.store, chooseDestination: chosen), size: NSSize(width: 560, height: 760))
		}

		private func element(_ label: String, in window: NSWindow) -> AccessibilityTree.Element? {
			guard let content = window.contentView else { return nil }
			content.layoutSubtreeIfNeeded()
			return AccessibilityTree.visibleElements(in: window, of: content).first { $0.isInteractive && $0.says(label, as: .leading) }
		}

		@Test("Generate fills both fields with six words, shown with Copy, and the backup it seals is saved where chosen")
		func generateAndExport() async throws {
			let fixture = try await fixture()
			defer { fixture.tearDown() }
			var offered: String?
			let host = host(fixture) { name in
				offered = name
				return fixture.destination
			}
			defer { host.window.close() }
			try await host.settle()
			try await host.click("Generate")
			_ = try await host.waitForElement(saying: "Copy passphrase")
			#expect(element("Passphrase strength", in: host.window) == nil, "Generated passphrases show their words, not a meter")
			#expect(try await host.waitUntil { element("Export…", in: host.window)?.isEnabled == true })

			try await host.click("Export…")
			#expect(try await host.waitForText("Backup exported"))
			#expect(fixture.biometric.confirmationReasons == ["export a backup of your env projects"])
			#expect(offered?.hasPrefix("LPM Vault ") == true && offered?.hasSuffix(".lpmbackup") == true)
			for text in ["LPM Vault.lpmbackup", "1 project, 1 destination, settings", "Show in Finder",
				"Encrypted with your passphrase.", "Last backup is now shown in Settings."]
			{
				#expect(try await host.waitForText(text), "The done state says \(text)")
			}
			#expect(FileManager.default.fileExists(atPath: fixture.destination.path))
			#expect(fixture.store.lastBackup != nil)
		}

		@Test("a cancelled Touch ID prompt leaves the sheet as it was and asks for no file")
		func cancelledAuthentication() async throws {
			let fixture = try await fixture()
			defer { fixture.tearDown() }
			fixture.biometric.shouldSucceed = false
			var asked = false
			let host = host(fixture) { _ in
				asked = true
				return fixture.destination
			}
			defer { host.window.close() }
			try await host.settle()
			try host.enterValue(Self.strong, at: 0)
			try host.enterValue(Self.strong, at: 1)
			#expect(try await host.waitUntil { element("Export…", in: host.window)?.isEnabled == true })
			try await host.click("Export…")
			#expect(try await host.waitUntil { fixture.biometric.confirmationReasons.count == 1 })
			#expect(try await host.waitUntil { element("Export…", in: host.window)?.isEnabled == true }, "The sheet can export again")
			#expect(!asked)
			#expect(!FileManager.default.fileExists(atPath: fixture.destination.path))
		}

	}
}
