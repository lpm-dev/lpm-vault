import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Import sheet", .serialized) @MainActor struct EnvImportSheetTests {

		@Test("pasted text is read as it's pasted, then reviewed and imported, keeping existing values")
		func pasteReviewImport() async throws {
			let fixture = try ImportWorkspace()
			defer { fixture.tearDown() }
			let host = try await fixture.workspace()
			defer { host.window.close() }
			let sheet = try await fixture.openImport(in: host)
			try await host.click("Paste text", in: sheet)
			try paste("TOKEN=new\nexport NEW_KEY=\"hello world\"\n# a comment\n\n", into: sheet)
			#expect(try await host.waitForText("2 variables", in: sheet))
			try await clickEnabled("Review 2 variables, ⏎", in: sheet, of: host)
			#expect(try await host.waitForText("Review import", in: sheet))
			let review = try await host.text(in: sheet)
			#expect(review.contains("Pasted text") && review.contains("NEW_KEY") && review.contains("CHANGED · 1"))
			try pressReturn(in: sheet)
			#expect(try await host.waitForText("Import complete", in: sheet))
			#expect(fixture.stored("default") == ["TOKEN": "a", "NEW_KEY": "hello world"], "The review keeps existing values unless Replace is chosen")
		}

		@Test("New file reviews its keys once it has a name no environment has, and creates the environment with those left on")
		func newFile() async throws {
			let fixture = try ImportWorkspace()
			defer { fixture.tearDown() }
			let host = try await fixture.workspace()
			defer { host.window.close() }
			let sheet = try await fixture.openImport(in: host)
			try await host.click("Paste text", in: sheet)
			try paste("A=1\nB=2", into: sheet)
			try await host.click("New file", in: sheet)
			#expect(try await host.waitForText("See its keys first, and leave out any you don’t want", in: sheet))
			#expect(element("Review before applying", in: sheet)?.isOn == true)
			#expect(try await host.waitUntil { element("Review 2 variables", in: sheet)?.isEnabled == false }, "A new file needs a name")
			try host.typeText("production", placeholder: "staging", in: sheet)
			#expect(try await host.waitForText("That environment already exists.", in: sheet))
			try host.typeText("preview", placeholder: "staging", in: sheet)
			try await clickEnabled("Review 2 variables", in: sheet, of: host)
			#expect(try await host.waitForText("Review new file", in: sheet))
			for text in [".env.preview", "NEW · 2", "+2 added · 0 skipped", "Create .env.preview"] {
				#expect(try await host.waitForText(text, in: sheet), "The review says \(text)")
			}
			#expect(fixture.store.selectedEnvironment == "default", "The window shows its environment until the new one exists")
			#expect(fixture.stored("preview") == nil)
			try await host.click("Add B", in: sheet)
			#expect(try await host.waitForText("+1 added · 1 skipped", in: sheet))
			try pressReturn(in: sheet)
			#expect(try await host.waitUntil { host.window.attachedSheet == nil })
			#expect(fixture.stored("preview") == ["A": "1"])
			#expect(fixture.store.selectedEnvironment == "preview")
		}

		@Test("the sheet stays open under the curtain while the app is inactive, keeping what was pasted, and closes as the vault locks")
		func privacyAndLock() async throws {
			let fixture = try ImportWorkspace()
			defer { fixture.tearDown() }
			let host = try await fixture.workspace()
			defer { host.window.close() }
			let sheet = try await fixture.openImport(in: host)
			try await host.click("Paste text", in: sheet)
			try paste("SECRET_VALUE=hidden-while-inactive", into: sheet)
			#expect(try await host.waitForText("1 variable", in: sheet))
			fixture.presentation.isObscured = true
			try await host.settle()
			#expect(host.window.attachedSheet === sheet)
			#expect(try await !host.text(in: sheet).contains("1 variable"), "The curtain hides the sheet")
			fixture.presentation.isObscured = false
			#expect(try await host.waitForText("1 variable", in: sheet))
			#expect(try pasteEditor(in: sheet).string == "SECRET_VALUE=hidden-while-inactive")
			fixture.store.lock()
			#expect(try await host.waitUntil { host.window.attachedSheet == nil })
		}

	}
}

/// Answers Choose File… and Change with `files`, one at a time, as a person
/// picks them in the open panel.
@MainActor
private final class ChosenFiles {
	private var files: [URL]

	init(_ files: [URL]) { self.files = files }

	var chooser: VaultEnvFileChooser {
		VaultEnvFileChooser { [self] in files.isEmpty ? nil : files.removeFirst() }
	}
}

/// A workspace showing a project with two environments, whose import reads
/// real files and text.
@MainActor
private struct ImportWorkspace {
	static let projectID = "import-sheet"

	let store: VaultStore
	let keychain: MockKeychainService
	let presentation = ImportPresentation()
	let folder: URL

	init(environments: [String: [String: String]] = ["default": ["TOKEN": "a"], "production": ["TOKEN": "b"]]) throws {
		folder = FileManager.default.temporaryDirectory.appending(path: "import-sheet-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		keychain = MockKeychainService()
		let project = VaultProject(id: Self.projectID, name: "billing-app", path: folder.path, environments: environments)
		keychain.envStorage[project.id] = (name: project.name, path: project.path, environments: project.environments)
		store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
			apiService: MockAPIService(), authTokenProvider: { _, _ in nil }, clipboard: ClipboardManager(pasteboard: .withUniqueName()))
		store.isUnlocked = true
		store.projects = [project]
		store.openProject(id: project.id)
	}

	func workspace() async throws -> SheetTestHost<ImportWorkspaceRoot> {
		await store.refreshCliAccess()
		let defaults = try #require(UserDefaults(suiteName: "import-sheet"))
		let host = SheetTestHost(ImportWorkspaceRoot(store: store, presentation: presentation, defaults: defaults),
			size: NSSize(width: 1200, height: 700), keepsRequestedSize: true, usesHostingView: true)
		#expect(try await host.waitUntil { store.workspaceSnapshots[Self.projectID] != nil })
		#expect(try await host.waitForText("TOKEN"))
		try await host.settle()
		return host
	}

	/// Clicks Import in the header and returns the sheet it opens.
	func openImport(in host: SheetTestHost<ImportWorkspaceRoot>) async throws -> NSWindow {
		try await host.click("Import into .env…")
		return try await sheet(of: host)
	}

	func sheet(of host: SheetTestHost<ImportWorkspaceRoot>) async throws -> NSWindow {
		#expect(try await host.waitUntil { host.window.attachedSheet != nil })
		let sheet = try #require(host.window.attachedSheet)
		#expect(try await host.waitForText("Import variables", in: sheet))
		return sheet
	}

	func file(_ name: String, _ contents: String) throws -> URL {
		let url = folder.appending(path: name)
		try Data(contents.utf8).write(to: url)
		return url
	}

	func stored(_ environment: String) -> [String: String]? {
		keychain.envStorage[Self.projectID]?.environments[environment]
	}

	func tearDown() {
		store.lock()
		try? FileManager.default.removeItem(at: folder)
	}
}

@Observable @MainActor
private final class ImportPresentation {
	var isObscured = false
}

private struct ImportWorkspaceRoot: View {
	let store: VaultStore
	var presentation: ImportPresentation
	let defaults: UserDefaults
	@State private var updateChecker = UpdateChecker()
	@State private var appearance: VaultAppearanceSettings

	init(store: VaultStore, presentation: ImportPresentation, defaults: UserDefaults) {
		self.store = store
		self.presentation = presentation
		self.defaults = defaults
		_appearance = State(initialValue: VaultAppearanceSettings(defaults: defaults))
	}

	var body: some View {
		VaultWorkspaceView(store: store)
			.environment(updateChecker)
			.environment(appearance)
			.defaultAppStorage(defaults)
			.environment(\.vaultContentObscured, presentation.isObscured)
	}
}

/// The first control saying exactly `label`, or `label` and the ⏎ it's
/// pressed with, as VoiceOver finds it.
@MainActor
private func element(_ label: String, in window: NSWindow) -> AccessibilityTree.Element? {
	guard let content = window.contentView else { return nil }
	content.layoutSubtreeIfNeeded()
	return AccessibilityTree.visibleElements(in: window, of: content).first {
		$0.isInteractive && ($0.says(label) || $0.says(label + ", ⏎"))
	}
}

/// Clicks the control saying `label` once it's enabled: a button can say
/// what it does a render before it enables.
@MainActor
private func clickEnabled<V: View>(_ label: String, in window: NSWindow, of host: SheetTestHost<V>) async throws {
	#expect(try await host.waitUntil { element(label, in: window)?.isEnabled == true }, "\(label) enables")
	try await host.click(label, in: window)
}

/// Presses Return in `window`, as a person does with nothing being edited.
@MainActor
private func pressReturn(in window: NSWindow) throws {
	window.makeFirstResponder(nil)
	let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
		windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
	#expect(window.performKeyEquivalent(with: event))
}

@MainActor
private func pasteEditor(in window: NSWindow) throws -> EnvImportPasteEditor.PasteTextView {
	func find(in view: NSView) -> EnvImportPasteEditor.PasteTextView? {
		if let editor = view as? EnvImportPasteEditor.PasteTextView { return editor }
		for subview in view.subviews { if let found = find(in: subview) { return found } }
		return nil
	}
	return try #require(window.contentView.flatMap(find), "The sheet shows the paste box")
}

/// Pastes `text` into the paste box as ⌘V does, from a pasteboard of the test's own.
@MainActor
private func paste(_ text: String, into window: NSWindow) throws {
	let editor = try pasteEditor(in: window)
	let pasteboard = NSPasteboard.withUniqueName()
	defer { pasteboard.releaseGlobally() }
	pasteboard.clearContents()
	pasteboard.setString(text, forType: .string)
	window.makeFirstResponder(editor)
	#expect(editor.readSelection(from: pasteboard, type: .string))
}
