import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Companion banner", .serialized) @MainActor struct CompanionBannerTests {
		private struct Fixture {
			let store: VaultStore
			let keychain: MockKeychainService
			let defaults: UserDefaults
			let folder: URL

			func tearDown() {
				try? FileManager.default.removeItem(at: folder)
				defaults.removePersistentDomain(forName: folder.lastPathComponent)
			}
		}

		/// An unlocked store showing `project`, whose newer data is `marker`, as
		/// a snapshot reads it.
		private func fixture(marker: String, inventory: [String]? = nil, unfinished: String? = nil) async throws -> Fixture {
			let folder = FileManager.default.temporaryDirectory.appending(path: "lpm-companion-banner-\(UUID().uuidString)", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			let defaults = try #require(UserDefaults(suiteName: folder.lastPathComponent))
			let keychain = MockKeychainService()
			keychain.envStorage["project"] = (name: "Project", path: "", environments: ["default": ["TOKEN": "a"]])
			keychain.companionStates["project"] = try CompanionEngine.assess(
				vaultId: "project", .init(marker: Data(marker.utf8), inventory: inventory, unfinished: unfinished))
			let store = VaultStore(
				keychainService: keychain, biometricService: MockBiometricService(), apiService: MockAPIService(), preferences: defaults,
				projectIconsDirectory: folder.appending(path: "icons", directoryHint: .isDirectory),
				backupKeys: .inMemory(InMemoryKeychainBackend(), home: try testLPMHome(in: folder)))
			store.isUnlocked = true
			#expect(await store.loadProjects())
			store.openProject(id: "project")
			return Fixture(store: store, keychain: keychain, defaults: defaults, folder: folder)
		}

		private func workspace(_ fixture: Fixture) -> SheetTestHost<some View> {
			SheetTestHost(ContentView(store: fixture.store).environment(UpdateChecker())
				.environment(VaultAppearanceSettings(defaults: fixture.defaults)).environment(VaultQuitSettings(defaults: fixture.defaults)),
				size: NSSize(width: 1100, height: 700), keepsRequestedSize: true)
		}

		private func question<V: View>(_ host: SheetTestHost<V>) async throws -> NSWindow {
			#expect(try await host.waitUntil { host.window.sheets.first != nil }, "Repair asks first")
			return try #require(host.window.sheets.first)
		}

		@Test("a damaged project says what's wrong, and Repair asks first, then repairs and the banner goes")
		func damagedBanner() async throws {
			let fixture = try await fixture(marker: #"{"schemaVersion":1}"#)
			defer { fixture.tearDown() }
			let host = workspace(fixture)
			defer { host.window.close() }
			try await host.settle()
			for text in ["This project’s newer data is damaged", "Its feature marker is invalid.", "Its values stay hidden"] {
				#expect(try await host.waitForText(text), "The banner says \(text)")
			}

			try await host.click("Repair…")
			let cancelled = try await question(host)
			#expect(try await host.waitForText("Repair this project’s newer data?", exactly: true, in: cancelled))
			try await host.click("Cancel", in: cancelled)
			#expect(try await host.waitUntil { host.window.sheets.isEmpty })
			#expect(fixture.keychain.companionRepairs.isEmpty, "Cancel changes nothing")

			try await host.click("Repair…")
			let repair = try await question(host)
			for text in ["discards all of this project’s newer data on this Mac", "Its values stay as they are.", "Project"] {
				#expect(try await host.waitForText(text, in: repair), "The question says \(text)")
			}
			try await host.click("Repair", in: repair)
			#expect(try await host.waitForTextToDisappear("This project’s newer data is damaged"))
			#expect(fixture.keychain.companionRepairs.map(\.reviewed.repairs) == [[.init(action: .discardProject, feature: nil)]])
		}

		@Test("an interrupted change says values stay hidden until it's finished, and Try Again tries")
		func interruptedBanner() async throws {
			let deleting = #"{"schemaVersion":1,"vaultId":"project","state":"deleting","features":{}}"#
			let fixture = try await fixture(marker: deleting)
			defer { fixture.tearDown() }
			let host = workspace(fixture)
			defer { host.window.close() }
			try await host.settle()
			for text in ["This project’s newer data has an unfinished change", "its values stay hidden until then"] {
				#expect(try await host.waitForText(text), "The banner says \(text)")
			}
			fixture.keychain.companionStates["project"] = nil
			try await host.click("Try Again")
			#expect(try await host.waitForTextToDisappear("This project’s newer data has an unfinished change"))
		}

		/// An unlocked store showing `project`, with `other` in the sidebar, each
		/// with newer data as `states` says, as a snapshot reads it. With
		/// `loadGate`, `project`'s values stay loading until the gate is signaled.
		private func twoProjects(_ states: [String: String], refusals: [String: CompanionRefusal] = [:],
			loadGate: DispatchSemaphore? = nil) async throws -> Fixture
		{
			let folder = FileManager.default.temporaryDirectory.appending(path: "lpm-companion-banner-\(UUID().uuidString)", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			let defaults = try #require(UserDefaults(suiteName: folder.lastPathComponent))
			let keychain = MockKeychainService()
			keychain.envStorage["project"] = (name: "Project", path: "", environments: ["default": ["TOKEN": "a"]])
			keychain.envStorage["other"] = (name: "Other", path: "", environments: ["default": ["TOKEN": "b"]])
			for (vaultId, marker) in states {
				keychain.companionStates[vaultId] = try CompanionEngine.assess(
					vaultId: vaultId, .init(marker: Data(marker.replacingOccurrences(of: "VAULT", with: vaultId).utf8)))
			}
			keychain.companionRefusals = refusals
			let store = VaultStore(
				keychainService: keychain, biometricService: MockBiometricService(), apiService: MockAPIService(), preferences: defaults,
				projectIconsDirectory: folder.appending(path: "icons", directoryHint: .isDirectory),
				backupKeys: .inMemory(InMemoryKeychainBackend(), home: try testLPMHome(in: folder)))
			store.isUnlocked = true
			#expect(await store.loadProjects())
			if let loadGate {
				keychain.blockNextListProjects = { _ = loadGate.wait(timeout: .now() + testWaitSeconds) }
			}
			store.openProject(id: "project")
			return Fixture(store: store, keychain: keychain, defaults: defaults, folder: folder)
		}

		@Test("a repair question for one project goes when another project opens, and never repairs it")
		func repairQuestionStaysWithItsProject() async throws {
			let invalid = #"{"schemaVersion":1}"#
			let fixture = try await twoProjects(["project": invalid, "other": invalid])
			defer { fixture.tearDown() }
			let host = workspace(fixture)
			defer { host.window.close() }
			try await host.settle()
			#expect(try await host.waitForText("This project’s newer data is damaged"))
			try await host.click("Repair…")
			_ = try await question(host)

			fixture.store.openProject(id: "other")

			#expect(try await host.waitUntil { host.window.sheets.isEmpty }, "the question about Project goes")
			#expect(fixture.keychain.companionRepairs.isEmpty)
		}

		@Test("a project this version can only read offers no edits")
		func readOnlyProjectOffersNoEdits() async throws {
			let readOnly = #"{"schemaVersion":1,"vaultId":"VAULT","state":"active","features":{"future":{"version":1,"ifUnsupported":"readOnly","kinds":["future-log"],"state":"active"}}}"#
			let load = DispatchSemaphore(value: 0)
			defer { load.signal() }
			let fixture = try await twoProjects(["project": readOnly], loadGate: load)
			defer { fixture.tearDown() }
			let host = workspace(fixture)
			defer { host.window.close() }
			try await host.settle()
			#expect(try await host.waitForText("This project uses data from a newer LPM"))
			#expect(try await host.waitForText("Loading Project…"))
			load.signal()
			let newKey = try await host.waitForElement(saying: "New Key")
			#expect(!newKey.isEnabledNow, "New key is disabled")
			let importer = try await host.waitForElement(saying: "Import into .env…")
			#expect(!importer.isEnabledNow, "Import is disabled")
		}

	}
}
