import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Schema page", .serialized)
	@MainActor
	struct SchemaPageInteractionTests {
		private final class BadgeWidths {
			var rule: CGFloat = 0
			var source: CGFloat = 0
		}

		static let sample = #"""
			{"envSchema":{
				"extends":["schemas/base.json"],
				"vars":{
					"API_TOKEN":{"secret":true,"requiredIn":[{"environment":["production"]}],"description":"Bearer token for the admin API."},
					"NEXT_PUBLIC_API_URL":{"client":true,"format":"url","protocols":["https"]},
					"PORT":{"format":"port","default":"3000"},
					"PASSWORD":{"secret":true,"minLength":12},
					"OAUTH_TOKEN":{"secret":true}
				},
				"groups":{"credentials":{"mode":"exactlyOne","vars":["PASSWORD","OAUTH_TOKEN"]}}
			}}
			"""#

		@Test("the Schema row opens the project's rules read-only, with badges, sources, and groups")
		func schemaPageShowsRules() async throws {
			let folder = try makeFolder(Self.sample, files: ["schemas/base.json": #"{"vars":{"DATABASE_URL":{"format":"url","required":true}}}"#])
			defer { try? FileManager.default.removeItem(atPath: folder) }
			let store = makeStore(path: folder)
			defer { store.lock() }
			let host = try await workspace(store)
			defer { host.window.close() }
			#expect(try await host.waitUntil { store.keyDescriptions["schema-page"]?.schema?.overview != nil })
			try await host.click("Schema")
			#expect(try await host.waitForText("6 declared keys"))
			let text = try await host.text()
			for expected in ["Required in production", "Default: 3000", "https only", "12+ chars", "Public",
				"Exactly one of PASSWORD, OAUTH_TOKEN", "Bearer token for the admin API.", "1 inherited"] {
				#expect(text.contains(expected), "Missing \(expected)")
			}
			// Recognition misreads the small dashed source badge; the page renders the model's source.
			#expect(store.keyDescriptions["schema-page"]?.schema?.overview?.rule(for: "DATABASE_URL")?.source == "schemas/base.json")
			let inspector = host.lines(in: CGRect(x: 0.78, y: 0, width: 0.22, height: 1))
			#expect(!AccessibleText(inspector.map(\.text)).contains("VALUES"), "The inspector stays closed on the Schema page")
		}

		@Test("an unreadable lpm.json pauses checks with its location, and Recheck reads the fixed file")
		func unreadableStateRecovers() async throws {
			let folder = try makeFolder(#"{"envSchema":{"vars":{"PORT":{"rnage":"1"}}}}"#)
			defer { try? FileManager.default.removeItem(atPath: folder) }
			let store = makeStore(path: folder)
			defer { store.lock() }
			let host = try await workspace(store)
			defer { host.window.close() }
			#expect(try await host.waitUntil {
				if case .unreadable? = store.keyDescriptions["schema-page"]?.schema { true } else { false }
			})
			try await host.click("Schema")
			#expect(try await host.waitForText("Schema can’t be read"))
			let text = try await host.text()
			#expect(text.contains("LPM doesn’t know this field. Check its spelling"))
			#expect(text.contains("PORT.rnage"), "The location names the unknown field")
			#expect(text.contains("Checks paused"))

			// Opening the page reads lpm.json; Recheck has to start a read of its own.
			#expect(try await host.waitUntil { !store.isReloadingKeyDescriptions })
			// Found before the fix is written: the page also rereads lpm.json once
			// it changes, which takes Recheck away.
			let recheck = try await host.clickLater("Recheck")
			try Self.sample.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
			try FileManager.default.createDirectory(atPath: folder + "/schemas", withIntermediateDirectories: true)
			try #"{"vars":{}}"#.write(toFile: folder + "/schemas/base.json", atomically: true, encoding: .utf8)
			#expect(!store.isReloadingKeyDescriptions)
			try recheck()
			#expect(store.isReloadingKeyDescriptions, "Recheck reads lpm.json again before the page notices the change itself")
			#expect(try await host.waitForText("5 declared keys"))
			#expect(try await !host.text().contains("Schema can’t be read"))
		}

		private func makeStore(
			path: String, values: [String: String] = ["PORT": "3000", "PASSWORD": "long-enough-password", "UNDECLARED": "x"]
		) -> VaultStore {
			let keychain = MockKeychainService()
			let project = VaultProject(id: "schema-page", name: "billing-app", path: path, environments: ["default": values])
			keychain.envStorage[project.id] = (name: project.name, path: path, environments: project.environments)
			let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
				apiService: MockAPIService(), authTokenProvider: { _, _ in nil }, clipboard: ClipboardManager(pasteboard: .withUniqueName()))
			store.isUnlocked = true
			store.projects = [project]
			store.openProject(id: project.id)
			return store
		}

		private func workspace(_ store: VaultStore, editors: ProjectConfigOpener.Catalog = FakeEditors().catalog) async throws -> SheetTestHost<some View> {
			await store.refreshCliAccess()
			let defaults = try #require(UserDefaults(suiteName: "schema-page-interaction"))
			let host = SheetTestHost(VaultWorkspaceView(store: store).environment(UpdateChecker())
				.environment(VaultAppearanceSettings(defaults: defaults)).defaultAppStorage(defaults)
				.environment(\.vaultConfigEditors, editors),
				size: NSSize(width: 1400, height: 760), keepsRequestedSize: true, usesHostingView: true)
			#expect(try await host.waitUntil { store.workspaceSnapshots[store.selectedProjectId ?? ""] != nil })
			try await host.settle()
			return host
		}

		private func makeFolder(_ lpmJSON: String, files: [String: String] = [:]) throws -> String {
			let folder = FileManager.default.temporaryDirectory.appending(path: "schema-page-\(UUID().uuidString)").path
			try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
			try lpmJSON.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
			for (path, contents) in files {
				let url = URL(fileURLWithPath: folder).appending(path: path)
				try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
				try contents.write(to: url, atomically: true, encoding: .utf8)
			}
			return folder
		}
	}
}

/// Two apps that open JSON, Cursor the Mac's default, which remember the one
/// chosen as the Mac would, and record what they're asked to open.
private final class FakeEditors: @unchecked Sendable {
	static let cursor = URL(filePath: "/Applications/Cursor.app", directoryHint: .isDirectory)
	static let textEdit = URL(filePath: "/Applications/TextEdit.app", directoryHint: .isDirectory)

	private let lock = NSLock()
	private var chosen: String?
	private var openRequests: [(file: URL, editor: URL, keep: Bool)] = []

	var opened: [(file: URL, editor: URL, keep: Bool)] { lock.withLock { openRequests } }

	var catalog: ProjectConfigOpener.Catalog {
		ProjectConfigOpener.Catalog(
			list: { [self] in
				ProjectConfigOpener.editors(capable: [Self.cursor, Self.textEdit], systemDefault: Self.cursor, chosen: lock.withLock { chosen },
					name: { $0.deletingPathExtension().lastPathComponent }, version: { _ in nil })
			},
			open: { [self] file, editor, keep in
				lock.withLock {
					openRequests.append((file, editor, keep))
					if keep { chosen = editor.path }
				}
			})
	}
}
