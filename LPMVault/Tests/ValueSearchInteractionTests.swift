import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Value search interactions", .serialized)
	@MainActor
	struct ValueSearchInteractionTests {
		static let shared = "sk_live_51HqLyjWDarjtT1zdp7dcXZ"

		@Test("Find Value… opens a masked search that lists every place by name, and a place opens its key, marked found")
		func findAndOpen() async throws {
			let fixture = try await ValueSearchWorkspace([
				(id: "alpha", name: "Alpha", environments: [
					"default": ["DATABASE_URL": Self.shared, "PORT": "3000"], "production": ["STRIPE_KEY": Self.shared],
				]),
				(id: "bravo", name: "Bravo", environments: ["default": ["PAYMENTS": Self.shared]]),
				(id: "charlie", name: "Charlie", environments: ["default": ["PAYMENTS": Self.shared]]),
			])
			defer { fixture.tearDown() }
			fixture.keychain.companionRefusals["charlie"] = .unsupported(feature: "history", version: 2, level: .refuse)
			let host = try await fixture.host()
			defer { host.window.close() }

			NotificationCenter.default.post(name: .findValue, object: nil)
			let sheet = try await fixture.sheet(of: host)
			#expect(try await host.waitForText("Nothing searched yet", in: sheet))
			#expect(try await host.waitForText(ValueSearchWording.findCoverage, in: sheet))
			#expect(try await host.waitForText("Press Return to search 3 projects in Personal vault. Nothing is searched as you type.", in: sheet))
			let field = try #require(secureField(in: sheet))
			#expect(field.accessibilityLabel() == "Value to find")

			let editor = try type(Self.shared, into: field, of: sheet)
			#expect(!editor.allowsUndo, "The term never enters undo history")
			#expect(editor.undoManager?.canUndo != true)
			submit(field, editor: editor)
			#expect(try await host.waitForText("3 places in 2 projects. 1 project couldn’t be searched.", in: sheet))
			let text = try await host.text(in: sheet)
			#expect(text.contains("Alpha, .env, DATABASE_URL, exact match"))
			#expect(text.contains("Alpha, .env.production, STRIPE_KEY, exact match"))
			#expect(text.contains("Bravo, .env, PAYMENTS, exact match"))
			#expect(text.contains("Charlie, not searched: Made with a newer LPM version. Update LPM Vault to read it."))
			#expect(text.contains("Check for Updates…, Charlie"))
			#expect(!text.contains(Self.shared), "The value is never shown or read out")

			try await host.click("Bravo, .env, PAYMENTS, exact match", in: sheet)
			#expect(try await host.waitUntil { host.window.attachedSheet == nil })
			#expect(fixture.store.selectedProjectId == "bravo")
			#expect(try await host.waitForText("Value search · 3 places in 2 projects"))
			#expect(try await host.waitForText("PAYMENTS, value hidden, found by value search"))
			#expect(try await host.waitForText("More for the .env value"), "The inspector shows the key")
			#expect(fixture.store.valueSearch.term.text.isEmpty, "The term goes as the sheet closes")

			try await host.click("Show Results")
			let reopened = try await fixture.sheet(of: host)
			#expect(try await host.waitForText("3 places in 2 projects · from your last search. The value wasn’t kept.", in: reopened))
			#expect(secureField(in: reopened)?.stringValue == "")
			try await host.click("Clear Results", in: reopened)
			#expect(try await host.waitForText("Nothing searched yet", in: reopened))
			try await host.click("Cancel", in: reopened)
			#expect(try await host.waitUntil { host.window.attachedSheet == nil })
			#expect(try await host.waitForTextToDisappear("Value search ·"))
		}

		@Test("Find Reused Values… lists values stored in more than one place riskiest first, with configuration left out but counted")
		func reusedValuesReport() async throws {
			let databaseURL = "postgres://app:p4ssw0rd@db.example.com/app"
			let fixture = try await ValueSearchWorkspace([
				(id: "alpha", name: "Alpha", environments: [
					"default": ["DATABASE_URL": databaseURL, "PORT": "3000", "SESSION_SECRET": "s3cret-session"],
					"production": ["SESSION_SECRET": "s3cret-session", "PORT": "3000"],
				]),
				(id: "bravo", name: "Bravo", environments: ["production": ["DB_CONNECTION": databaseURL, "PORT": "3000"]]),
			])
			defer { fixture.tearDown() }
			let host = try await fixture.host()
			defer { host.window.close() }

			NotificationCenter.default.post(name: .findReusedValues, object: nil)
			let sheet = try await fixture.sheet(of: host)
			#expect(try await host.waitForText("Nothing compared yet", in: sheet))
			try await host.click("Scan", in: sheet)
			#expect(try await host.waitForText("2 groups in 2 projects. Riskiest first.", in: sheet))
			let text = try await host.text(in: sheet)
			#expect(text.contains("Shared by 2 keys across 2 projects. Across projects."))
			#expect(text.contains("Shared by 2 keys in Alpha, .env and .env.production. Across environments."))
			#expect(text.contains(ValueSearchWording.leftOut(1)))
			#expect(!text.contains(databaseURL))
			let projects = try #require(text.lines.firstIndex { $0.contains("Across projects.") })
			let environments = try #require(text.lines.firstIndex { $0.contains("Across environments.") })
			#expect(projects < environments, "Groups spanning projects come first")

			try await host.click("Show configuration groups", in: sheet)
			try scroll(sheet, toEnd: true)
			#expect(try await host.waitForText("Configuration · 1", in: sheet))
			#expect(try await host.waitForText("Shared by 3 keys across 2 projects. Across projects.", in: sheet), "Ports repeat for good reason")
			try scroll(sheet, toEnd: false)
			try await host.click("Bravo, .env.production, DB_CONNECTION", in: sheet)
			#expect(try await host.waitUntil { host.window.attachedSheet == nil })
			#expect(fixture.store.selectedProjectId == "bravo")
			#expect(fixture.store.selectedEnvironment == "production")
			#expect(try await host.waitForText("Reused values · 2 groups in 2 projects"))
			#expect(try await host.waitForText("DB_CONNECTION, value hidden, found by value search"))
		}

		@Test("a running search can be stopped, shows what it didn't read, continues, and reads a project again")
		func stopContinueAndRetry() async throws {
			let fixture = try await ValueSearchWorkspace(["Alpha", "Bravo", "Charlie", "Delta"].map { name in
				(id: name.lowercased(), name: name, environments: ["default": ["API_TOKEN": Self.shared]])
			})
			defer { fixture.tearDown() }
			fixture.keychain.unpromptedReadFailures["delta"] = .unexpectedStatus(-25300)
			let gate = ValueSearchReadGate()
			fixture.keychain.beforeUnpromptedProjectRead = { gate.hold($0) }
			let host = try await fixture.host()
			defer { host.window.close() }

			NotificationCenter.default.post(name: .findValue, object: nil)
			let sheet = try await fixture.sheet(of: host)
			let field = try #require(secureField(in: sheet))
			submit(field, editor: try type(Self.shared, into: field, of: sheet))
			#expect(try await host.waitForText("Searching 2 of 4 projects…", in: sheet))
			#expect(try await host.waitForText("Found so far · 1", in: sheet))
			try await host.click("Stop", in: sheet)
			fixture.keychain.beforeUnpromptedProjectRead = nil
			gate.open()
			#expect(try await host.waitForText("Search stopped. 3 projects weren’t read.", in: sheet))
			#expect(try await host.waitForText("Found in 1 of 4 projects · 1", in: sheet))
			try await host.click("Show Projects", in: sheet)
			try scroll(sheet, toEnd: true)
			#expect(try await host.waitForText("Charlie", in: sheet))
			#expect(try await host.waitForText("Delta", in: sheet))
			try scroll(sheet, toEnd: false)

			try await host.click("Continue", in: sheet)
			#expect(try await host.waitForText("3 places in 3 projects. 1 project couldn’t be searched.", in: sheet))
			try scroll(sheet, toEnd: true)
			#expect(try await host.waitForText("Delta, not searched: The Keychain couldn’t read it.", in: sheet))
			fixture.keychain.unpromptedReadFailures = [:]
			try await host.click("Try Again, Delta", in: sheet)
			#expect(try await host.waitForText("4 places in 4 projects in Personal vault.", in: sheet))

			let again = ValueSearchReadGate()
			fixture.keychain.beforeUnpromptedProjectRead = { again.hold($0) }
			try await host.click("Search Again", in: sheet)
			#expect(try await host.waitForText("Searching 2 of 4 projects…", in: sheet))
			try await host.click("Cancel", in: sheet)
			fixture.keychain.beforeUnpromptedProjectRead = nil
			again.open()
			#expect(try await host.waitUntil { host.window.attachedSheet == nil })
			#expect(try await host.waitForText("Value search · 1 place in 1 project, stopped after 1 of 4"))
		}

		@Test("text the sidebar finds no names for can be searched as a value, and moves out of the plain field")
		func sidebarOffersValueSearch() async throws {
			let fixture = try await ValueSearchWorkspace([
				(id: "alpha", name: "Alpha", environments: ["default": ["API_TOKEN": Self.shared]]),
			])
			defer { fixture.tearDown() }
			let host = try await fixture.host()
			defer { host.window.close() }

			let search = try #require(sidebarSearchField(of: host))
			host.window.makeFirstResponder(search)
			let editor = try #require(search.currentEditor() as? NSTextView)
			editor.insertText(Self.shared, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
			search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
			#expect(try await host.waitForText("No matching projects or keys"))
			let undo = try #require(editor.undoManager)
			#expect(undo.canUndo, "Typing in the plain field can be undone")
			try await host.click("Find it as a value")
			let sheet = try await fixture.sheet(of: host)
			#expect(try await host.waitForText("1 place in 1 project in Personal vault.", in: sheet))
			#expect(try await host.waitForText("Alpha, .env, API_TOKEN, exact match", in: sheet))
			#expect(try await host.waitUntil { search.stringValue.isEmpty }, "The sidebar's plain field no longer holds it")
			#expect(!undo.canUndo, "Undo can't bring it back into the plain field")
		}

		@Test("locking closes the sheet and forgets the term and the results")
		func lockForgets() async throws {
			let fixture = try await ValueSearchWorkspace([
				(id: "alpha", name: "Alpha", environments: ["default": ["API_TOKEN": Self.shared]]),
			])
			defer { fixture.tearDown() }
			let host = try await fixture.host()
			defer { host.window.close() }

			NotificationCenter.default.post(name: .findValue, object: nil)
			let sheet = try await fixture.sheet(of: host)
			let field = try #require(secureField(in: sheet))
			let editor = try type(Self.shared, into: field, of: sheet)
			submit(field, editor: editor)
			#expect(try await host.waitForText("1 place in 1 project in Personal vault.", in: sheet))
			fixture.store.lock()
			#expect(try await host.waitUntil { host.window.attachedSheet == nil })
			#expect(fixture.store.valueSearch.find == nil)
			#expect(fixture.store.valueSearch.term.text.isEmpty)
			await fixture.store.unlock()
			NotificationCenter.default.post(name: .findValue, object: nil)
			let again = try await fixture.sheet(of: host)
			#expect(try await host.waitForText("Nothing searched yet", in: again))
			#expect(secureField(in: again)?.stringValue == "")
		}
	}
}

/// A workspace whose projects a value search reads, unlocked as a person unlocks.
@MainActor
private struct ValueSearchWorkspace {
	let store: VaultStore
	let keychain: MockKeychainService
	let defaults: UserDefaults
	let domain: String

	/// `orgs` assigns projects to organizations the person belongs to.
	init(_ projects: [(id: String, name: String, environments: [String: [String: String]])], orgs: [String: String] = [:]) async throws {
		keychain = MockKeychainService()
		for project in projects { keychain.envStorage[project.id] = (name: project.name, path: "", environments: project.environments) }
		domain = "value-search-ui-\(UUID().uuidString)"
		defaults = try #require(UserDefaults(suiteName: domain))
		store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(), apiService: MockAPIService(), preferences: defaults)
		await store.unlock()
		if !orgs.isEmpty {
			store.currentUser = LPMUser(id: "user", username: "user", name: nil, email: nil, avatarUrl: nil, plan: nil, createdAt: nil,
				orgs: Set(orgs.values).sorted().map { LPMOrg(id: "\($0)-id", slug: $0, name: $0.capitalized, avatarUrl: nil, role: "owner") })
			for (project, slug) in orgs { store.vaultOrgAssociations[project] = slug }
		}
		let first = try #require(projects.first?.id)
		store.openProject(id: first)
		let store = store
		try #require(try await waitUntil { store.selectedProject?.hasLoadedEnvironments == true })
	}

	func host() async throws -> SheetTestHost<some View> {
		let host = SheetTestHost(VaultWorkspaceView(store: store).environment(UpdateChecker())
			.environment(VaultAppearanceSettings(defaults: defaults)).defaultAppStorage(defaults),
			size: NSSize(width: 1200, height: 760), keepsRequestedSize: true, usesHostingView: true)
		let store = store
		#expect(try await host.waitUntil { store.selectedProject.map { store.workspaceSnapshots[$0.id] != nil } ?? false })
		try await host.settle()
		return host
	}

	func sheet<V: View>(of host: SheetTestHost<V>) async throws -> NSWindow {
		try #require(try await host.waitUntil { host.window.attachedSheet != nil })
		return try #require(host.window.attachedSheet)
	}

	func tearDown() {
		store.lock()
		UserDefaults().removePersistentDomain(forName: domain)
	}
}

/// The sidebar's search field: the one editable field over the sidebar.
@MainActor
private func sidebarSearchField<V: View>(of host: SheetTestHost<V>) -> NSTextField? {
	func fields(in view: NSView) -> [NSTextField] {
		if let field = view as? NSTextField { return field.isEditable ? [field] : [] }
		return view.subviews.flatMap(fields)
	}
	host.view.layoutSubtreeIfNeeded()
	return fields(in: host.view).first { $0.convert($0.bounds, to: nil).maxX < VaultMetrics.sidebar }
}

/// Scrolls the window's first scroll view to its end or back to its top:
/// only what's on screen is read, as VoiceOver reads it.
@MainActor
private func scroll(_ window: NSWindow, toEnd: Bool) throws {
	func first(in view: NSView) -> NSScrollView? {
		if let scrollView = view as? NSScrollView { return scrollView }
		for subview in view.subviews { if let found = first(in: subview) { return found } }
		return nil
	}
	let content = try #require(window.contentView)
	content.layoutSubtreeIfNeeded()
	let scrollView = try #require(first(in: content), "The window has a scroll view")
	let clip = scrollView.contentView
	let height = scrollView.documentView?.frame.height ?? 0
	let end = clip.isFlipped ? max(0, height - clip.bounds.height) : 0
	let top = clip.isFlipped ? 0 : max(0, height - clip.bounds.height)
	clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: toEnd ? end : top))
	scrollView.reflectScrolledClipView(clip)
	content.layoutSubtreeIfNeeded()
}

@MainActor
private func secureField(in window: NSWindow) -> NSSecureTextField? {
	func find(in view: NSView) -> NSSecureTextField? {
		if let field = view as? NSSecureTextField { return field }
		for subview in view.subviews { if let field = find(in: subview) { return field } }
		return nil
	}
	return window.contentView.flatMap(find)
}

/// Types `text` into `field` as a person pasting it does, leaving it focused.
@MainActor
private func type(_ text: String, into field: NSSecureTextField, of window: NSWindow) throws -> NSTextView {
	window.makeFirstResponder(field)
	let editor = try #require(field.currentEditor() as? NSTextView)
	editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
	field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
	return editor
}

/// Presses Return in the field being edited.
@MainActor
private func submit(_ field: NSSecureTextField, editor: NSTextView) {
	_ = field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
}
