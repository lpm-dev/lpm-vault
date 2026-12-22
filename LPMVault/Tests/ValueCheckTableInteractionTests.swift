import AppKit
import Observation
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Value checks in the tables", .serialized)
	@MainActor
	struct ValueCheckTableInteractionTests {
		@Observable
		final class CheckState {
			let project: VaultProject
			var check: ProjectEnvValueCheck?
			var filter = VaultWorkspaceFilter.invalid
			var addedKey: String?
			var selectedKey: String?
			var showsInspector = false

			init(project: VaultProject, check: ProjectEnvValueCheck) {
				self.project = project
				self.check = check
			}
		}

		struct CheckContent: View {
			@Bindable var state: CheckState
			var mode: VaultWorkspaceMode = .matrix

			var body: some View {
				VaultContentView(
					project: state.project,
					snapshot: VaultWorkspaceSnapshot(project: state.project),
					environments: ["default", "production"], selectedEnvironment: "production",
					mode: .constant(mode),
					filter: $state.filter, environmentViewMode: .constant(.table),
					sortOrder: .constant(.ascending), searchText: "",
					selectedKey: $state.selectedKey, revealedKeys: .constant([]), valueAccess: .unguarded,
					showsInspector: $state.showsInspector,
					columnWidths: .constant(VaultProjectTableColumnWidths()),
					isCopyingAll: false,
					cliAccess: nil,
					onCopyAll: {}, onImport: {}, onExport: {},
					valueChecks: VaultValueCheckPresentation(
						check: state.check, rules: nil, project: state.project),
					onAddSecret: {}, onAddKey: { state.addedKey = $0 }, onCopySecret: { _, _ in },
					onDeleteSecret: { _, _ in }, onResizeColumns: {})
			}
		}

		@Test("the tables mark failing values, show required and default values, and the Invalid view lists only failing keys")
		func tablesShowChecks() async throws {
			let folder = FileManager.default.temporaryDirectory.appending(path: "value-check-tables-\(UUID().uuidString)").path
			try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(atPath: folder) }
			try #"""
			{"envSchema":{"vars":{
				"API_TOKEN":{"secret":true,"requiredIn":[{"environment":["production"]}]},
				"DATABASE_URL":{"format":"url"},
				"NODE_ENV":{"enum":["development","production"]},
				"PORT":{"format":"port","default":"3000"},
				"PASSWORD":{"secret":true},
				"OAUTH_TOKEN":{"secret":true}
			},"groups":{"credentials":{"mode":"exactlyOne","vars":["PASSWORD","OAUTH_TOKEN"]}}}}
			"""#.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
			let keychain = MockKeychainService()
			let project = VaultProject(id: "checked-tables", name: "billing-api", path: folder, environments: [
				"default": ["DATABASE_URL": "https://db.example.com", "NODE_ENV": "development", "PASSWORD": "a", "PORT": "4000"],
				"production": ["DATABASE_URL": "not a url", "NODE_ENV": "production", "PASSWORD": "a", "OAUTH_TOKEN": "b"],
			])
			keychain.envStorage[project.id] = (name: project.name, path: folder, environments: project.environments)
			let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
				apiService: MockAPIService(), authTokenProvider: { _, _ in nil })
			store.isUnlocked = true
			store.projects = [project]
			store.openProject(id: project.id)
			defer { store.lock() }
			await store.refreshCliAccess()
			let defaults = try #require(UserDefaults(suiteName: "value-check-tables"))
			let host = SheetTestHost(VaultWorkspaceView(store: store).environment(UpdateChecker())
				.environment(VaultAppearanceSettings(defaults: defaults)).defaultAppStorage(defaults),
				size: NSSize(width: 1400, height: 760), keepsRequestedSize: true, usesHostingView: true)
			defer { host.window.close() }
			#expect(try await host.waitUntil { store.valueChecks[project.id] != nil })

			// The matrix says a row's key and how many environments set it; the
			// environment table below says each value's Required or default.
			#expect(try await host.waitForText("Invalid, 4"))
			var text = try await host.text()
			#expect(text.contains("API_TOKEN"))

			try await host.click("Invalid, 4")
			#expect(try await host.waitForTextToDisappear("NODE_ENV"))
			text = try await host.text()
			for expected in ["API_TOKEN", "DATABASE_URL", "PASSWORD", "OAUTH_TOKEN"] {
				#expect(text.contains(expected), "The Invalid view lists \(expected)")
			}

			try await host.clickSidebarEnvironment(".env.production")
			#expect(try await host.waitForText("Exactly one of PASSWORD, OAUTH_TOKEN"))
			text = try await host.text()
			#expect(text.contains("both set"))
			#expect(text.contains("required, no value"), "A key required in production shows in its table without a stored value")
			#expect(text.contains("PORT, default"), "A default fills PORT in production")
		}

		@Test("the inspector checks an unsaved edit against the current rules before it is saved")
		func inspectorChecksEdits() async throws {
			let folder = FileManager.default.temporaryDirectory.appending(path: "value-check-inspector-\(UUID().uuidString)").path
			try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(atPath: folder) }
			try #"{"envSchema":{"vars":{"DATABASE_URL":{"format":"url"}}}}"#.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
			let keychain = MockKeychainService()
			let project = VaultProject(id: "checked-inspector", name: "billing-api", path: folder, environments: [
				"default": ["DATABASE_URL": "https://db.example.com"],
				"production": ["DATABASE_URL": "not a url"],
			])
			keychain.envStorage[project.id] = (name: project.name, path: folder, environments: project.environments)
			let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
				apiService: MockAPIService(), authTokenProvider: { _, _ in nil })
			store.isUnlocked = true
			store.projects = [project]
			store.openProject(id: project.id)
			defer { store.lock() }
			await store.refreshCliAccess()
			let defaults = try #require(UserDefaults(suiteName: "value-check-inspector"))
			let host = SheetTestHost(VaultWorkspaceView(store: store).environment(UpdateChecker())
				.environment(VaultAppearanceSettings(defaults: defaults)).defaultAppStorage(defaults),
				size: NSSize(width: 1400, height: 760), keepsRequestedSize: true, usesHostingView: true)
			defer { host.window.close() }
			#expect(try await host.waitUntil { store.valueChecks[project.id] != nil })

			try await host.click("DATABASE_URL")
			#expect(try await host.waitForText("RULES", exactly: true))
			let inspector = CGRect(x: 0.78, y: 0, width: 0.22, height: 1)
			func inspectorText() async throws -> AccessibleText {
				let lines = host.lines(in: inspector)
				return AccessibleText(lines.map(\.text))
			}
			#expect(try await inspectorText().contains("Not a valid URL"))
			#expect(try await inspectorText().contains("production"))

			try host.enterValue("https://db.example.com", at: 1)
			#expect(try await waitUntil { try await !inspectorText().contains("Not a valid URL") }, "The fixed value passes before it is saved")
			#expect(store.valueChecks[project.id]?.problems(of: "DATABASE_URL", in: "production").isEmpty == false, "The saved value still fails until it is saved")

			try #"{"envSchema":{"vars":{"DATABASE_URL":{"format":"email"}}}}"#.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
			store.reloadKeyDescriptions()
			#expect(try await waitUntil { try await inspectorText().contains("Not a valid email address") },
				"Changing lpm.json rechecks the unchanged unsaved value")
		}
	}
}
