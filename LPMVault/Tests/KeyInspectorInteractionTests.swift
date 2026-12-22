import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Key inspector interactions", .serialized)
	@MainActor
	struct KeyInspectorInteractionTests {
		@Test("a rename and a value edit save together and the inspector follows the new name")
		func renameAndValueSaveTogether() async throws {
			let (store, keychain) = makeStore(["default": ["TOKEN": "dev", "OTHER": "other"], "staging": ["TOKEN": "stg"]])
			defer { store.lock() }
			let host = SheetTestHost(KeyInspectorFixture(store: store), size: NSSize(width: 300, height: 640))
			defer { host.window.close() }
			try await host.settle()
			try host.enterKey("API_TOKEN")
			try host.enterValue("dev-2")
			#expect(try await host.waitForText("2 unsaved changes"))
			#expect(try await host.text().contains("Renames it in all 2 environments"))
			try await host.click("Save")
			let expected: [String: [String: String]] = ["default": ["API_TOKEN": "dev-2", "OTHER": "other"], "staging": ["API_TOKEN": "stg"]]
			#expect(try await host.waitUntil { keychain.envStorage["inspector"]?.environments == expected })
			#expect(try await host.waitForText("No unsaved changes"))
			#expect(try await host.text().contains("API_TOKEN"))
			#expect(keychain.applyVaultTransactionCallCount == 1)
		}

		@Test("a value pasted into the masked field keeps its line breaks")
		func maskedMultilineEdit() async throws {
			let (store, keychain) = makeStore(["default": ["TOKEN": "dev"]])
			defer { store.lock() }
			let host = SheetTestHost(KeyInspectorFixture(store: store), size: NSSize(width: 300, height: 640))
			defer { host.window.close() }
			try await host.settle()
			let value = "line one\r\nline two\n"
			try host.enterValue(value)
			#expect(try await host.waitForText("1 unsaved change"))
			try await host.click("Save")
			#expect(try await host.waitUntil { stored(keychain, "default", "TOKEN").map(ExactText.init) == ExactText(value) })
		}

		@Test("value fields mark their content so macOS doesn't offer saved passwords")
		func valueFieldsOfferNoPasswords() async throws {
			let (store, _) = makeStore(["default": ["TOKEN": "dev"], "staging": ["TOKEN": "stg"]])
			defer { store.lock() }
			let host = SheetTestHost(KeyInspectorFixture(store: store), size: NSSize(width: 300, height: 640))
			defer { host.window.close() }
			try await host.settle()
			#expect(host.secureFieldContentTypes == [.oneTimeCode, .oneTimeCode])
		}

		@Test("a name that collides with another key is reported and never saved")
		func nameCollision() async throws {
			let (store, keychain) = makeStore(["default": ["TOKEN": "dev", "OTHER": "other"]])
			defer { store.lock() }
			let host = SheetTestHost(KeyInspectorFixture(store: store), size: NSSize(width: 300, height: 640))
			defer { host.window.close() }
			try await host.settle()
			try host.enterKey("other")
			#expect(try await host.waitForText("OTHER already exists in .env"))
			try await host.click("Save")
			try host.returnWhileEditing("key", modifiers: [])
			try await host.settle()
			#expect(keychain.applyVaultTransactionCallCount == 0)
			#expect(keychain.envStorage["inspector"]?.environments["default"] == ["TOKEN": "dev", "OTHER": "other"])
		}

		@Test("copying or cutting a revealed value's text goes through the guarded copy, never straight to the clipboard, and it can't be dragged out")
		func revealedFieldCopy() async throws {
			let clipboard = GeneralPasteboardBackup()
			defer { clipboard.restore() }
			let (store, _) = makeStore(["default": ["TOKEN": "s3cret-token"], "staging": ["TOKEN": "stg"]])
			defer { store.lock() }
			let copies = CopiedRequests()
			let host = SheetTestHost(KeyInspectorFixture(store: store, onCopy: { request in
				copies.requests.append(request)
				if copies.succeeds { request.onCopied?() }
			}), size: NSSize(width: 300, height: 700))
			defer { host.window.close() }
			try await host.click("Reveal this key in all environments")
			var found: NSTextField?
			#expect(try await host.waitUntil {
				found = Self.field(in: host.view) { !($0 is NSSecureTextField) && $0.stringValue == "s3cret-token" }
				return found != nil
			})
			let field = try #require(found)
			#expect(host.window.makeFirstResponder(field))
			let editor = try #require(field.currentEditor() as? NSTextView)

			editor.setSelectedRange(NSRange(location: 0, length: 6))
			#expect(NSApp.sendAction(#selector(NSText.copy(_:)), to: editor, from: nil))
			#expect(try await host.waitUntil { copies.requests.map(\.selection) == ["s3cret"] })
			#expect(copies.requests.first?.environment == "default" && copies.requests.first?.key == "TOKEN")

			copies.succeeds = false
			editor.setSelectedRange(NSRange(location: 6, length: 6))
			#expect(NSApp.sendAction(#selector(NSText.cut(_:)), to: editor, from: nil))
			#expect(try await host.waitUntil { copies.requests.map(\.selection) == ["s3cret", "-token"] })
			#expect(editor.string == "s3cret-token", "A cut whose copy wasn't made, as when approval is declined, takes nothing out")

			copies.succeeds = true
			editor.setSelectedRange(NSRange(location: 6, length: 6))
			#expect(NSApp.sendAction(#selector(NSText.cut(_:)), to: editor, from: nil))
			#expect(try await host.waitUntil { copies.requests.count == 3 })
			#expect(try await host.waitUntil { editor.string == "s3cret" }, "Once copied, Cut takes the text out of the field")

			let click = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
				windowNumber: host.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
			let actions = Set((editor.menu(for: click)?.items ?? []).compactMap(\.action))
			#expect(actions == [#selector(NSText.cut(_:)), #selector(NSText.copy(_:)), #selector(NSText.paste(_:)), #selector(NSText.selectAll(_:))],
				"No Share, Look Up, Translate or Services")

			editor.selectAll(nil)
			#expect(!editor.writeSelection(to: NSPasteboard(name: .drag), types: [.string]), "Nothing drags out or goes to a Service")
			#expect(!clipboard.changed, "The clipboard itself was never written")
		}

		private static func field(in view: NSView, where matches: (NSTextField) -> Bool) -> NSTextField? {
			if let field = view as? NSTextField, matches(field) { return field }
			for subview in view.subviews {
				if let found = field(in: subview, where: matches) { return found }
			}
			return nil
		}

		@Test("an edit to characters Swift calls equal to the last edit is checked against the rules again")
		func canonicallyEqualEditIsRechecked() async throws {
			let folder = FileManager.default.temporaryDirectory.appending(path: "inspector-recheck-\(UUID().uuidString)").path
			try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(atPath: folder) }
			try #"{"envSchema":{"vars":{"TOKEN":{"minLength":2}}}}"#.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
			let (store, _) = makeStore(["default": ["TOKEN": "ok"]], path: folder)
			defer { store.lock() }
			store.reloadKeyDescriptions()
			let host = SheetTestHost(KeyInspectorFixture(store: store), size: NSSize(width: 300, height: 640))
			defer { host.window.close() }
			#expect(try await host.waitUntil { store.valueChecks["inspector"] != nil })
			try host.enterValue("\u{E9}")
			#expect(try await host.waitForText("Too short"))
			try host.enterValue("e\u{301}")
			#expect(try await host.waitForTextToDisappear("Too short"), "two scalars meet the rule")
			#expect(store.isUnlocked && store.selectedProject != nil, "the inspector is still shown, so the rule is what passed")
		}

		@Test("a deferred Save action cannot save a later account's draft")
		func deferredSaveSessionLifetime() async throws {
			let (store, keychain) = makeStore(["default": ["TOKEN": "dev"]])
			defer { store.lock() }
			let host = SheetTestHost(KeyInspectorFixture(store: store), size: NSSize(width: 300, height: 640))
			defer { host.window.close() }
			try await host.settle()
			try host.enterValue("Old session")
			try await host.settle()
			try host.returnWhileEditing("value", modifiers: [])
			store.selectedAccount = .org("other")
			store.selectedAccount = .personal
			let id = VaultKeyDraft.ID(projectID: "inspector", key: "TOKEN")
			store.keyDrafts.edit(try #require(store.selectedProject), key: "TOKEN") { $0.setValue("Fresh session", in: "default") }
			let fresh = store.keyDrafts.draft(id)
			try await host.settle()
			#expect(store.keyDrafts.draft(id) == fresh)
			#expect(keychain.applyVaultTransactionCallCount == 0)
		}

		private func makeStore(_ environments: [String: [String: String]], path: String = "") -> (VaultStore, MockKeychainService) {
			let keychain = MockKeychainService()
			keychain.envStorage["inspector"] = (name: "Inspector", path: path, environments: environments)
			let preferences = UserDefaults(suiteName: "key-inspector-\(UUID().uuidString)")!
			let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(), apiService: MockAPIService(), preferences: preferences)
			store.selectedProjectId = "inspector"
			store.projects = [VaultProject(id: "inspector", name: "Inspector", path: path, environments: environments)]
			store.isUnlocked = true
			return (store, keychain)
		}

		private func stored(_ keychain: MockKeychainService, _ environment: String, _ key: String) -> String? {
			keychain.envStorage["inspector"]?.environments[environment]?[key]
		}
	}
}

private struct KeyInspectorFixture: View {
	@Bindable var store: VaultStore
	var mode: VaultWorkspaceMode = .matrix
	var onClose: () -> Void = {}
	var onCopy: (VaultValueCopy) -> Void = { _ in }
	@State private var selectedKey: String? = "TOKEN"
	@State private var revealedKeys: Set<String> = []

	var body: some View {
		if let project = store.selectedProject {
			VaultInspectorView(
				store: store,
				project: project,
				environments: store.orderedEnvironmentNames(for: project),
				mode: mode,
				selectedKey: selectedKey,
				revealedKeys: $revealedKeys,
				onClose: onClose,
				onCopy: onCopy,
				onDelete: { _, _ in },
				onAddElsewhere: { _, _ in },
				onRenamed: { key, newKey in
					if selectedKey == key { selectedKey = newKey }
				}
			)
			.frame(width: 300, height: 640)
		}
	}
}

@MainActor
private final class CopiedRequests {
	var requests: [VaultValueCopy] = []
	/// Whether the copy is made, as an approval allows.
	var succeeds = true
}

/// The person's clipboard as a test found it, put back afterwards should the
/// test write it, so a failing run doesn't leave a value there.
@MainActor
final class GeneralPasteboardBackup {
	private let changeCount = NSPasteboard.general.changeCount
	private let items: [[NSPasteboard.PasteboardType: Data]] = (NSPasteboard.general.pasteboardItems ?? []).map { item in
		Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
	}

	var changed: Bool { NSPasteboard.general.changeCount != changeCount }

	func restore() {
		guard changed else { return }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.writeObjects(items.map { entries in
			let item = NSPasteboardItem()
			for (type, data) in entries { item.setData(data, forType: type) }
			return item
		})
	}
}
