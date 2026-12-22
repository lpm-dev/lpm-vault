import AppKit
import SwiftUI
import Testing

@testable import LPMVault

@Suite("Schema page states")
struct SchemaPageStateTests {
	struct Press: Sendable, CustomTestStringConvertible {
		let modifiers: UInt
		let keyCode: UInt16
		let characters: String
		let expected: VaultSchemaShortcuts.Shortcut?

		init(_ modifiers: NSEvent.ModifierFlags, _ keyCode: UInt16, _ characters: String, _ expected: VaultSchemaShortcuts.Shortcut?) {
			self.modifiers = modifiers.rawValue
			self.keyCode = keyCode
			self.characters = characters
			self.expected = expected
		}

		var testDescription: String { "key \(keyCode) with modifiers \(modifiers)" }
	}

	static let presses: [Press] = [
		Press(.command, 6, "z", .undo),
		Press([.command, .shift], 6, "Z", .redo),
		Press(.command, 51, "\u{7f}", .remove),
		Press([], 53, "\u{1b}", .close),
		Press([.numericPad, .function], 126, "\u{f700}", .move(-1)),
		Press([.numericPad, .function], 125, "\u{f701}", .move(1)),
		Press([.numericPad, .function, .shift], 125, "\u{f701}", nil),
		Press([.numericPad, .function, .option], 126, "\u{f700}", nil),
		Press(.command, 53, "\u{1b}", nil),
		Press([], 6, "z", nil),
	]

	@Test("the page's keys: ⌘Z, ⇧⌘Z, ⌘⌫, Esc, ↑ and ↓, and nothing with other modifiers", arguments: presses)
	func shortcuts(press: Press) {
		let shortcut = VaultSchemaShortcuts.shortcut(modifiers: NSEvent.ModifierFlags(rawValue: press.modifiers), keyCode: press.keyCode,
			characters: press.characters)
		#expect(shortcut == press.expected)
	}

	@Test("failing keys list the environments they fail in, in the page's order, with names escaped")
	func failures() {
		var production = ProjectEnvValueCheck.Environment()
		production.problems = ["PORT": [.init(key: "PORT", kind: .format("port"))], "API_URL": [.init(key: "API_URL", kind: .required)]]
		var staging = ProjectEnvValueCheck.Environment()
		staging.problems = ["PORT": [.init(key: "PORT", kind: .format("port"))]]
		let check = ProjectEnvValueCheck(environments: [
			"production": production, "stag\u{202E}ing": staging, "default": ProjectEnvValueCheck.Environment(),
		])
		let failures = VaultSchemaView.failures(in: check, environments: ["default", "stag\u{202E}ing", "production"])
		#expect(failures == ["PORT": [".env.stag\\u{202e}ing", ".env.production"], "API_URL": [".env.production"]])
	}

	@Test("↑ and ↓ stop at either end, and start from the first or last row when the selection isn't one")
	func rows() {
		let rows: [VaultSchemaSelection] = [.key("A"), .key("B"), .group("g")]
		#expect(VaultSchemaView.row(1, from: nil, in: rows) == .key("A"))
		#expect(VaultSchemaView.row(-1, from: nil, in: rows) == .group("g"))
		#expect(VaultSchemaView.row(1, from: .newKey, in: rows) == .key("A"))
		#expect(VaultSchemaView.row(1, from: .key("A"), in: rows) == .key("B"))
		#expect(VaultSchemaView.row(1, from: .group("g"), in: rows) == .group("g"))
		#expect(VaultSchemaView.row(-1, from: .key("A"), in: rows) == .key("A"))
		#expect(VaultSchemaView.row(1, from: nil, in: []) == nil)
	}

	@Test("declaring every stored key leaves out ignored keys, letter-case variants of declared keys, and of each other")
	func declarableTogether() {
		typealias Stored = VaultStore.StoredSchemaKey
		let keys = [
			Stored(key: "API_KEY", environments: 1), Stored(key: "api_key", environments: 1), Stored(key: "PORT", environments: 1),
			Stored(key: "Port_Number", environments: 1, conflict: "PORT_NUMBER"), Stored(key: "PATH", environments: 1, isIgnored: true),
		]
		#expect(Stored.declarableTogether(keys) == ["PORT"])
	}

	@Test("one stored key's entry is the one the whole list has")
	@MainActor
	func undeclaredKeyMatchesTheList() async throws {
		let folder = FileManager.default.temporaryDirectory.appending(path: "schema-page-state-\(UUID().uuidString)").path
		try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(atPath: folder) }
		try #"{"envSchema":{"vars":{"PORT":{"format":"port"},"Api_Url":{}}}}"#.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
		let store = try await Self.store(folder: folder, values: ["PORT": "3000", "API_URL": "x", "EXTRA": "y", "Extra2": "z"])
		try #require(try await waitUntil { !store.undeclaredSchemaKeys(for: "schema-page-state").isEmpty })
		store.editSchemaDraft(in: "schema-page-state") { $0.set(.declared(.object([])), for: .key("extra2")) }
		let listed = store.undeclaredSchemaKeys(for: "schema-page-state")
		#expect(listed.map(\.key).sorted() == ["API_URL", "EXTRA", "Extra2"])
		for entry in listed { #expect(store.undeclaredSchemaKey(entry.key, for: "schema-page-state") == entry) }
		#expect(store.undeclaredSchemaKey("PORT", for: "schema-page-state") == nil)
		#expect(store.undeclaredSchemaKey("API_URL", for: "schema-page-state")?.conflict == "Api_Url")
		#expect(store.undeclaredSchemaKey("Extra2", for: "schema-page-state")?.conflict == "extra2")
	}

	@Test("the page says why the draft can't be saved, and a check still running doesn't keep the review closed")
	@MainActor
	func pageBlocker() async throws {
		let folder = FileManager.default.temporaryDirectory.appending(path: "schema-page-state-\(UUID().uuidString)").path
		try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(atPath: folder) }
		try #"{"envSchema":{"vars":{"PORT":{"format":"port","default":"3000"},"API_TOKEN":{"secret":true}}}}"#
			.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
		let store = try await Self.store(folder: folder)

		store.editSchemaDraft(in: "schema-page-state") { $0.set(.declared(.object([.init(key: "format", value: .string("port"))])), for: .key("PORT")) }
		let checking = try #require(VaultSchemaEditorFooter.blocker(store: store, projectID: "schema-page-state", item: nil))
		#expect(checking.checking && !checking.blocksReview, "The review opens and waits for the check")
		try await Self.waitForEvaluation(store)
		#expect(VaultSchemaEditorFooter.blocker(store: store, projectID: "schema-page-state", item: nil) == nil)

		store.editSchemaDraft(in: "schema-page-state") {
			$0.set(.declared(.object([.init(key: "secret", value: .bool(true)), .init(key: "default", value: .string("x"))])), for: .key("API_TOKEN"))
		}
		try await Self.waitForEvaluation(store)
		let rejected = try #require(VaultSchemaEditorFooter.blocker(store: store, projectID: "schema-page-state", item: nil))
		#expect(rejected.blocksReview)
		#expect(rejected.show == .key("API_TOKEN"))
		#expect(rejected.message.hasPrefix("Can’t save: API_TOKEN has a problem."))
		let panel = try #require(VaultSchemaEditorFooter.blocker(store: store, projectID: "schema-page-state", item: .key("API_TOKEN")))
		#expect(panel.message == "Fix the problem above to save.", "The panel showing the key points at it instead")
	}

	@MainActor
	static func waitForEvaluation(_ store: VaultStore) async throws {
		try #require(try await waitUntil { store.currentSchemaDraftEvaluation(for: "schema-page-state") != nil })
	}

	@MainActor
	static func store(folder: String, values: [String: String] = ["PORT": "3000"]) async throws -> VaultStore {
		let keychain = MockKeychainService()
		let project = VaultProject(id: "schema-page-state", name: "billing-app", path: folder, environments: ["default": values])
		keychain.envStorage[project.id] = (name: project.name, path: folder, environments: project.environments)
		let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
			apiService: MockAPIService(), authTokenProvider: { _, _ in nil })
		store.isUnlocked = true
		store.projects = [project]
		store.openProject(id: project.id)
		await store.refreshCliAccess()
		store.reloadKeyDescriptions()
		try #require(try await waitUntil { store.keyDescriptions[project.id]?.schema?.overview != nil })
		return store
	}
}

extension SheetInteractionTests {
	@Suite("Schema page keys and states", .serialized)
	@MainActor
	struct SchemaPageKeyboardTests {
		static let sample = #"""
			{"envSchema":{
				"extends":["schemas/base.json"],
				"vars":{
					"API_URL":{"format":"url"},
					"PORT":{"format":"port","default":"3000"},
					"RETRY_COUNT":{"format":"integer","min":0,"max":10}
				},
				"groups":{"limits":{"mode":"allOrNone","vars":["PORT","RETRY_COUNT"]}}
			}}
			"""#

		/// The side panel, by the share of the window it takes on the right.
		private static let panel = CGRect(x: 0.79, y: 0, width: 0.21, height: 1)

		@Test("with the panel closed, the status bar offers Review & Save and Discard; ⌘Z brings a discarded draft back")
		func statusBarActions() async throws {
			let (store, host, folder) = try await workspace()
			defer { host.window.close(); store.lock(); try? FileManager.default.removeItem(atPath: folder) }
			#expect(try await !host.text().contains("Review & Save"), "Nothing to review without a draft")
			store.editSchemaDraft(in: "schema-keys") { $0.set(.declared(.object([.init(key: "format", value: .string("port"))])), for: .key("PORT")) }
			#expect(try await host.waitForText("1 unsaved change", footer: 30))
			#expect(try await host.waitUntil { store.currentSchemaDraftEvaluation(for: "schema-keys") != nil })
			try await host.click("Review & Save")
			#expect(try await host.waitUntil { host.window.sheets.first != nil })
			let sheet = try #require(host.window.sheets.first)
			#expect(try await host.waitForText("Review changes to lpm.json", in: sheet))
			try closeSheet(sheet)
			#expect(try await host.waitUntil { host.window.sheets.isEmpty })

			try await host.click("Discard")
			#expect(try await host.waitUntil { store.schemaDraft(for: "schema-keys") == nil })
			try host.shortcut("z", code: 6)
			#expect(try await host.waitUntil { store.schemaDraft(for: "schema-keys") != nil }, "⌘Z works with the panel closed")

			try await host.click("API_URL")
			#expect(try await host.waitUntil { host.fieldText(placeholder: "KEY_NAME") == "API_URL" })
			try await host.settle()
			#expect(try await !statusBarText(in: host, panelOpen: true).contains("Discard"), "The panel's footer offers them instead")
		}

		@Test("a failing stored value's row says where it fails, first among its rules, and the status bar counts it")
		func failures() async throws {
			let (store, host, folder) = try await workspace()
			defer { host.window.close(); store.lock(); try? FileManager.default.removeItem(atPath: folder) }
			#expect(try await host.waitForText("1 key fails in .env", footer: 30))
			// The row reads as one line: its key, then where it fails, then its rules.
			let row = try await host.waitForElement(saying: "RETRY_COUNT, Fails its rules in .env, Integer, 0–10")
			#expect(row.texts == ["RETRY_COUNT, Fails its rules in .env, Integer, 0–10"])
		}

		@Test("⌘S doesn't reach the page while another sheet is attached")
		func commandSWaitsForSheets() async throws {
			let (store, host, folder) = try await workspace()
			defer { host.window.close(); store.lock(); try? FileManager.default.removeItem(atPath: folder) }
			store.editSchemaDraft(in: "schema-keys") { $0.set(.declared(.object([.init(key: "format", value: .string("port"))])), for: .key("PORT")) }
			#expect(try await host.waitUntil { store.currentSchemaDraftEvaluation(for: "schema-keys") != nil })
			try await host.click("API_URL")
			#expect(try await host.waitUntil { host.fieldText(placeholder: "KEY_NAME") == "API_URL" })
			try host.shortcut("\u{7f}", code: 51)
			#expect(try await host.waitUntil { host.window.sheets.count == 1 })
			let removal = try #require(host.window.sheets.first)
			try host.shortcut("s", code: 1)
			try await host.settle()
			try closeSheet(removal)
			#expect(try await host.waitUntil { host.window.sheets.isEmpty })
			try await host.settle()
			#expect(host.window.sheets.isEmpty, "No review opens after the removal prompt")
		}

		private func panelShows(_ text: String, in host: SheetTestHost<some View>) async throws -> Bool {
			let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
			while ContinuousClock.now < deadline {
				let lines = host.lines(in: Self.panel)
				if AccessibleText(lines.map(\.text)).contains(text) { return true }
				try await Task.sleep(for: .milliseconds(20))
			}
			return false
		}

		/// Closes a sheet with Esc, as its close button's shortcut.
		private func closeSheet(_ sheet: NSWindow) throws {
			let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
				windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
			#expect(sheet.performKeyEquivalent(with: event))
		}

		/// What the page's status bar reads, right of the sidebar and left of the panel.
		private func statusBarText(in host: SheetTestHost<some View>, panelOpen: Bool = false) async throws -> AccessibleText {
			let width = host.view.bounds.width
			let left = (VaultMetrics.sidebar + 4) / width
			let right = panelOpen ? (width - VaultMetrics.inspector) / width : 1
			let bar = CGRect(x: left, y: 0, width: right - left, height: 30 / host.view.bounds.height)
			let lines = host.lines(in: bar)
			return AccessibleText(lines.map(\.text))
		}

		private func waitForStatusBar(in host: SheetTestHost<some View>, _ condition: (AccessibleText) -> Bool) async throws -> Bool {
			let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
			while ContinuousClock.now < deadline {
				if try await condition(statusBarText(in: host)) { return true }
				try await Task.sleep(for: .milliseconds(20))
			}
			try host.attachSnapshot(named: "status-bar")
			print("The status bar read: \(try await statusBarText(in: host))")
			return false
		}

		/// What the table's key column reads, left of the panel.
		private func tableText(in host: SheetTestHost<some View>) async throws -> AccessibleText {
			let column = CGRect(x: 0.2, y: 0, width: 0.2, height: 1)
			let lines = host.lines(in: column)
			return AccessibleText(lines.map(\.text))
		}

		private func waitForTable(in host: SheetTestHost<some View>, _ condition: (AccessibleText) -> Bool) async throws -> Bool {
			let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
			while ContinuousClock.now < deadline {
				if try await condition(tableText(in: host)) { return true }
				try await Task.sleep(for: .milliseconds(20))
			}
			return false
		}

		private func workspace(_ lpmJSON: String = Self.sample, sortOrder: VaultKeySortOrder = .ascending, schemaPage: Bool = true,
			width: CGFloat = 1400, values: [String: String] = ["PORT": "3000", "RETRY_COUNT": "70", "DATABASE_URL": "postgres://db", "EXTRA": "x"]
		) async throws -> (VaultStore, SheetTestHost<some View>, String) {
			let folder = FileManager.default.temporaryDirectory.appending(path: "schema-keys-\(UUID().uuidString)").path
			try FileManager.default.createDirectory(atPath: folder + "/schemas", withIntermediateDirectories: true)
			try lpmJSON.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
			try #"{"vars":{"DATABASE_URL":{"format":"url","required":true}}}"#.write(toFile: folder + "/schemas/base.json", atomically: true, encoding: .utf8)
			let keychain = MockKeychainService()
			let project = VaultProject(id: "schema-keys", name: "billing-app", path: folder, environments: ["default": values])
			keychain.envStorage[project.id] = (name: project.name, path: folder, environments: project.environments)
			let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
				apiService: MockAPIService(), authTokenProvider: { _, _ in nil })
			store.isUnlocked = true
			store.projects = [project]
			store.openProject(id: project.id)
			await store.refreshCliAccess()
			let defaults = try #require(UserDefaults(suiteName: "schema-page-keys"))
			defaults.set(sortOrder.rawValue, forKey: VaultKeySortOrder.defaultsKey)
			let host = SheetTestHost(VaultWorkspaceView(store: store).environment(UpdateChecker())
				.environment(VaultAppearanceSettings(defaults: defaults)).defaultAppStorage(defaults),
				size: NSSize(width: width, height: 760), keepsRequestedSize: true, usesHostingView: true)
			#expect(try await host.waitUntil { store.keyDescriptions[project.id]?.schema != nil && store.workspaceSnapshots[project.id] != nil })
			if schemaPage {
				try await host.click("Schema")
				// The status bar gives up its parts to fit, the note that the LPM CLI enforces the rules first: in a
				// narrow window the note goes once a failing key is counted, so the count of declared keys says the page is up.
				if lpmJSON.contains("envSchema") {
					#expect(try await host.waitForText("declared key", footer: 30))
				} else {
					#expect(try await host.waitForText("No rules yet"))
				}
			}
			return (store, host, folder)
		}
	}
}
