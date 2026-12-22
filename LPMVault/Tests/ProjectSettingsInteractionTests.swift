import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Project settings rendering", .serialized)
	@MainActor
	struct ProjectSettingsRenderingTests {
		private struct Fixture {
			let store: VaultStore
			let keychain: MockKeychainService
			let preferences: UserDefaults
			let domain: String
			let images: URL

			@MainActor func tearDown() {
				store.lock()
				store.clipboard.pasteboard.releaseGlobally()
				preferences.removePersistentDomain(forName: domain)
				try? FileManager.default.removeItem(at: images)
			}
		}

		/// `chosenFolder` is a folder Connect CLI chose for the project before the app last launched.
		private func makeFixture(path: String, otherProject: Bool = false, chosenFolder: String? = nil) throws -> Fixture {
			let domain = "project-settings-ui-\(UUID().uuidString)"
			let preferences = try #require(UserDefaults(suiteName: domain))
			let images = FileManager.default.temporaryDirectory.appending(path: "project-settings-ui-images-\(UUID().uuidString)", directoryHint: .isDirectory)
			let keychain = MockKeychainService()
			keychain.envStorage["demo"] = (name: "demo-api", path: path, environments: ["default": ["TOKEN": "x"]])
			let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(), apiService: MockAPIService(),
				preferences: preferences, authTokenProvider: { _, _ in nil }, projectIconsDirectory: images,
				clipboard: ClipboardManager(pasteboard: .withUniqueName()))
			if let chosenFolder { ProjectCLILink.rememberFolder(chosenFolder, vaultId: "demo", defaults: preferences) }
			store.projects = [VaultProject(id: "demo", name: "demo-api", path: path, environments: ["default": ["TOKEN": "x"]])]
			if otherProject {
				keychain.envStorage["other"] = (name: "web-dashboard", path: "", environments: ["default": [:]])
				store.projects.append(VaultProject(id: "other", name: "web-dashboard", path: "", environments: ["default": [:]]))
			}
			store.isUnlocked = true
			store.selectedProjectId = "demo"
			return Fixture(store: store, keychain: keychain, preferences: preferences, domain: domain, images: images)
		}

		@Test("Project Settings, opened by the request its ⌘I command posts, shows the detected icon, folder, CLI approval and Delete Locally, and Save renames the project")
		func pageOpensAndSaves() async throws {
			let folder = try ProjectIconFixture.folder()
			defer { try? FileManager.default.removeItem(at: folder) }
			try ProjectIconFixture.write(try ProjectIconFixture.png(red: 255, green: 0, blue: 0), to: "public/favicon.png", in: folder)
			let fixture = try makeFixture(path: folder.path)
			defer { fixture.tearDown() }
			let host = SheetTestHost(ContentView(store: fixture.store).environment(UpdateChecker())
				.environment(VaultAppearanceSettings(defaults: fixture.preferences)),
				size: NSSize(width: 1100, height: 720), keepsRequestedSize: true)
			defer { host.window.close() }
			try await host.settle()
			NotificationCenter.default.post(name: .showProjectSettings, object: nil)
			#expect(try await host.waitForText("Project Settings"))
			#expect(try await host.waitForText("public/favicon.png"))
			#expect(try await host.waitForText("CLI approval"))
			#expect(try await host.waitForText("When on, the LPM CLI asks for Touch ID or your Mac password before it reads this project’s values."))
			for claim in ["Changing it asks", "Turning it off asks", "Turning it on asks"] {
				#expect(try await !host.text().contains(claim), "Changing CLI approval asks for nothing more: Vault is already unlocked")
			}
			try await host.scrollToEnd(ofScrollViewShowing: "CLI approval")
			#expect(try await host.waitForText("HISTORY", exactly: true))
			#expect(try await host.waitForText("Delete Locally"))
			#expect(try await !host.text().contains("Unsaved changes"))
			try host.enterText("renamed-project", placeholder: "Project name")
			#expect(try await host.waitForText("Unsaved changes"))
			try await host.click("Save")
			#expect(try await host.waitUntil { fixture.keychain.envStorage["demo"]?.name == "renamed-project" })
			#expect(try await host.waitUntil { fixture.store.projectSettingsDrafts.isEmpty })
			#expect(try await host.waitForTextToDisappear("Unsaved changes"))
			try await host.click("All Keys")
			#expect(try await host.waitForText("New Key", exactly: true))
		}

		@Test("Change Folder… refuses a folder another project uses, saying which, and the project keeps its folder")
		func changeFolderRefusesAnotherProjectsFolder() async throws {
			let own = try ProjectIconFixture.folder(), shared = try ProjectIconFixture.folder()
			defer { for folder in [own, shared] { try? FileManager.default.removeItem(at: folder) } }
			let fixture = try makeFixture(path: own.path, otherProject: true)
			defer { fixture.tearDown() }
			fixture.store.chooseProjectFolder(shared.path, for: "other")
			let project = try #require(fixture.store.projects.first { $0.id == "demo" })
			let host = SheetTestHost(VaultProjectSettingsView(store: fixture.store, project: project, folderPicker: { shared }, onBack: {}, onDelete: {}),
				size: NSSize(width: 820, height: 680), keepsRequestedSize: true)
			defer { host.window.close() }
			try await host.settle()
			try await host.click("Change Folder…")
			#expect(try await host.waitForText("web-dashboard uses \(shared.lastPathComponent), and a folder’s lpm.json links one project."))
			#expect(fixture.store.projectFolder(for: project) == own.path)
		}

		@Test("Delete Locally on the page asks to delete its project")
		func pageDeletes() async throws {
			let fixture = try makeFixture(path: "")
			defer { fixture.tearDown() }
			let project = try #require(fixture.store.projects.first)
			var deletes = 0
			let host = SheetTestHost(VaultProjectSettingsView(store: fixture.store, project: project, onBack: {}, onDelete: { deletes += 1 }),
				size: NSSize(width: 820, height: 680), keepsRequestedSize: true)
			defer { host.window.close() }
			try await host.settle()
			try host.scrollToEnd()
			try await host.click("Delete Locally…")
			#expect(try await host.waitUntil { deletes == 1 })
		}

		@Test("the CLI approval switch can't be changed while the policy can't be read, and can once it can")
		func cliSwitchFollowsPolicy() async throws {
			let fixture = try makeFixture(path: "")
			defer { fixture.tearDown() }
			let project = try #require(fixture.store.projects.first)
			let host = SheetTestHost(VaultProjectSettingsView(store: fixture.store, project: project, onBack: {}, onDelete: {}),
				size: NSSize(width: 820, height: 680), keepsRequestedSize: true)
			defer { host.window.close() }
			func cliSwitch() -> AccessibilityTree.Element? {
				AccessibilityTree.visibleElements(in: host.window, of: host.view).first {
					$0.role == .checkBox && ($0.label ?? $0.title) == "CLI approval"
				}
			}
			#expect(try await host.waitUntil { cliSwitch() != nil })
			#expect(fixture.store.projectCliAccess["demo"] == nil)
			#expect(cliSwitch()?.isEnabledNow == false, "An unreadable policy can't be changed from here")
			#expect(try await host.waitUntil { cliSwitch()?.value == "Unavailable" })
			fixture.keychain.cliAccessPolicies["demo"] = .requireApproval
			#expect(await fixture.store.loadProjects())
			fixture.store.isUnlocked = true
			#expect(try await host.waitUntil { cliSwitch()?.isEnabledNow == true })
			#expect(cliSwitch()?.isOn == true)
			#expect(try await host.waitUntil { cliSwitch()?.value == "Required" })
		}
	}
}
