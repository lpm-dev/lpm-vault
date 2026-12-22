import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	/// The workspace's confirmations and name prompts: what each asks, what it
	/// names in its card, and which keys answer it.
	@Suite("Confirmation dialogs", .serialized)
	@MainActor
	struct ConfirmDialogTests {
		private struct Fixture {
			let store: VaultStore
			let keychain: MockKeychainService

			@MainActor func tearDown() {
				store.lock()
				store.clipboard.pasteboard.releaseGlobally()
			}
		}

		private func makeFixture() -> Fixture {
			let keychain = MockKeychainService()
			let environments = ["default": ["TOKEN": "a"], "staging": ["TOKEN": "b", "EXTRA": "c"]]
			let project = VaultProject(id: "demo", name: "demo-api", path: "/tmp/demo-api", environments: environments)
			keychain.envStorage[project.id] = (name: project.name, path: project.path, environments: environments)
			let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
				apiService: MockAPIService(), authTokenProvider: { _, _ in nil }, clipboard: ClipboardManager(pasteboard: .withUniqueName()))
			store.isUnlocked = true
			store.projects = [project]
			store.openProject(id: project.id)
			return Fixture(store: store, keychain: keychain)
		}

		private func workspace(_ store: VaultStore) async throws -> SheetTestHost<some View> {
			let defaults = try #require(UserDefaults(suiteName: "confirm-dialogs"))
			let host = SheetTestHost(VaultWorkspaceView(store: store).environment(UpdateChecker())
				.environment(VaultAppearanceSettings(defaults: defaults)).defaultAppStorage(defaults),
				size: NSSize(width: 1200, height: 760), keepsRequestedSize: true, usesHostingView: true)
			#expect(try await host.waitUntil { store.workspaceSnapshots["demo"] != nil })
			try await host.settle()
			return host
		}

		private func choose<V: View>(_ title: String, fromRow row: String, in host: SheetTestHost<V>) async throws -> NSWindow {
			let menu = try await host.contextMenu(of: row, region: host.sidebarRegion)
			try host.choose(title, in: menu)
			#expect(try await host.waitUntil { host.window.sheets.first != nil }, "\(title) asks first")
			return try #require(host.window.sheets.first)
		}

		/// Presses `key` in `sheet` as its buttons' shortcuts hear it; returns whether one took it.
		private func press(_ key: String, code: UInt16, in sheet: NSWindow) throws -> Bool {
			let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
				timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
				characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
			return sheet.performKeyEquivalent(with: event)
		}

		private func pressReturn(in sheet: NSWindow) throws -> Bool { try press("\r", code: 36, in: sheet) }

		/// Presses Return in the field being edited, which submits it. The field's
		/// editor runs Return's command, as a key press does once AppKit has read
		/// it: the field's delegate, SwiftUI's submit, sees it first. Sending the
		/// key event itself depends on which window is key, which CI's runner
		/// doesn't keep; inserting a newline directly skips the delegate.
		private func submitField(in sheet: NSWindow) throws {
			let editor = try #require(sheet.firstResponder as? NSTextView, "A field is being edited")
			editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
		}

		private func isEnabled(_ title: String, in sheet: NSWindow) -> Bool {
			guard let content = sheet.contentView else { return false }
			return AccessibilityTree.visibleElements(in: sheet, of: content).first { $0.role == .button && $0.says(title) }?.isEnabledNow == true
		}
		private func pressEscape(in sheet: NSWindow) throws -> Bool { try press("\u{1b}", code: 53, in: sheet) }

		@Test("Delete Locally asks a short question, names the project and its folder in a card, ignores Return, and deletes on its button")
		func deleteProjectLocally() async throws {
			let fixture = makeFixture()
			defer { fixture.tearDown() }
			let host = try await workspace(fixture.store)
			defer { host.window.close() }
			let sheet = try await choose("Delete Locally…", fromRow: "demo-api", in: host)
			#expect(try await host.waitForText("Delete this project locally?", exactly: true, in: sheet))
			#expect(try await host.waitForText("Its folder, its lpm.json and a synced cloud copy stay.", in: sheet))
			#expect(try await host.waitForText("demo-api", in: sheet))
			#expect(try await host.waitForText("/tmp/demo-api", in: sheet))
			_ = try pressReturn(in: sheet)
			try await host.settle()
			#expect(fixture.keychain.envStorage["demo"] != nil && host.window.sheets.first === sheet, "Return never deletes")
			try await host.click("Delete Locally", in: sheet)
			#expect(try await host.waitUntil { fixture.keychain.envStorage["demo"] == nil })
			#expect(try await host.waitUntil { host.window.sheets.isEmpty })
		}

		@Test("Esc cancels a destructive question and leaves everything as it was")
		func escapeCancels() async throws {
			let fixture = makeFixture()
			defer { fixture.tearDown() }
			let host = try await workspace(fixture.store)
			defer { host.window.close() }
			let sheet = try await choose("Delete Environment", fromRow: ".env.staging", in: host)
			#expect(try await host.waitForText("Delete this environment?", exactly: true, in: sheet))
			#expect(try pressEscape(in: sheet))
			#expect(try await host.waitUntil { host.window.sheets.isEmpty })
			try await host.settle()
			#expect(fixture.store.projects.first?.environments["staging"] != nil)
		}

		@Test("deleting a key from an environment names the key and where it is, and changes only that environment")
		func deleteKey() async throws {
			let fixture = makeFixture()
			defer { fixture.tearDown() }
			let host = try await workspace(fixture.store)
			defer { host.window.close() }
			try await host.click(".env", region: host.sidebarRegion)
			try await host.click("Delete from this environment")
			#expect(try await host.waitUntil { host.window.sheets.first != nil })
			let sheet = try #require(host.window.sheets.first)
			#expect(try await host.waitForText("Delete this key?", exactly: true, in: sheet))
			#expect(try await host.waitForText("TOKEN", in: sheet))
			#expect(try await host.waitForText(".env · demo-api", in: sheet))
			try await host.click("Delete Key", in: sheet)
			#expect(try await host.waitUntil { fixture.keychain.envStorage["demo"]?.environments["default"]?["TOKEN"] == nil })
			#expect(fixture.keychain.envStorage["demo"]?.environments["staging"]?["TOKEN"] == "b")
		}

	}
}
