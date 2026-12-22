import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Security, CLI and About settings, rendered")
	@MainActor
	struct SecuritySettingsInteractionTests {
		private struct Fixture {
			let store: VaultStore
			let biometric: MockBiometricService
			let defaults: UserDefaults
			let folder: String

			@MainActor func tearDown() {
				store.lock()
				store.clipboard.pasteboard.releaseGlobally()
				try? FileManager.default.removeItem(atPath: folder)
			}
		}

		/// `clock`, when there is one, is the time the store's guard on values reads.
		private func makeFixture(clock: LockedTime? = nil, _ configure: (VaultSettings) -> Void = { _ in }) throws -> Fixture {
			let now: @Sendable () -> TimeInterval = { clock?.value ?? ProcessInfo.processInfo.systemUptime }
			let folder = FileManager.default.temporaryDirectory.appending(path: "security-settings-\(UUID().uuidString)").path
			try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
			let defaults = try isolatedDefaults()
			let settings = VaultSettings(defaults: defaults)
			configure(settings)
			let keychain = MockKeychainService()
			let project = VaultProject(id: "guarded", name: "guarded-app", path: folder,
				environments: ["default": ["PORT": "8080", "TOKEN": "s3cret-token"]])
			keychain.envStorage[project.id] = (name: project.name, path: project.path, environments: project.environments)
			let biometric = MockBiometricService()
			let store = VaultStore(keychainService: keychain, biometricService: biometric,
				apiService: MockAPIService(), preferences: defaults, authTokenProvider: { _, _ in nil }, autoLockNow: now, settings: settings,
				clipboard: ClipboardManager(pasteboard: .withUniqueName()))
			store.isUnlocked = true
			store.projects = [project]
			store.openProject(id: project.id)
			store.locateCLI = { .found(path: "/opt/homebrew/bin/lpm", version: "1.4.2") }
			return Fixture(store: store, biometric: biometric, defaults: defaults, folder: folder)
		}

		private func overlay(_ fixture: Fixture, _ category: VaultSettingsCategory, updates: UpdateChecker = UpdateChecker(),
			size: NSSize = NSSize(width: 1040, height: 760)) async throws -> SheetTestHost<some View>
		{
			let host = SheetTestHost(VaultSettingsOverlay(store: fixture.store, category: category)
				.environment(updates)
				.environment(VaultAppearanceSettings(defaults: fixture.defaults))
				.environment(VaultQuitSettings(defaults: fixture.defaults)),
				size: size, keepsRequestedSize: true)
			try await host.settle()
			return host
		}

		private func workspace(_ fixture: Fixture) async throws -> SheetTestHost<some View> {
			await fixture.store.refreshCliAccess()
			let host = SheetTestHost(VaultWorkspaceView(store: fixture.store).environment(UpdateChecker())
				.environment(VaultAppearanceSettings(defaults: fixture.defaults)).environment(VaultQuitSettings(defaults: fixture.defaults))
				.defaultAppStorage(fixture.defaults),
				size: NSSize(width: 1400, height: 800), keepsRequestedSize: true, usesHostingView: true)
			#expect(try await host.waitUntil { fixture.store.workspaceSnapshots["guarded"] != nil })
			try await host.settle()
			return host
		}

		private func revealToggle<V: View>(in host: SheetTestHost<V>) -> AccessibilityTree.Element? {
			AccessibilityTree.visibleElements(in: host.window, of: host.view).first { $0.role == .checkBox && $0.says("Reveal all values") }
		}

		@Test("a lock time chosen from its menu is saved and applies, and Restore Defaults puts the page back")
		func choosesAndRestores() async throws {
			let fixture = try makeFixture()
			defer { fixture.tearDown() }
			let host = try await overlay(fixture, .security)
			defer { host.window.close() }
			try await host.click("Lock after")
			let menu = try await host.popoverWindow()
			try await host.click("15 min", in: menu)
			#expect(try await host.waitUntil { fixture.store.settings.lockAfter == .fifteenMinutes })
			#expect(VaultSettings(defaults: fixture.defaults).lockAfter == .fifteenMinutes)
			#expect(try await host.waitForText("Restore Defaults", exactly: true))
			try await host.scrollToEnd(ofScrollViewShowing: "Lock after")
			try await host.click("Hide from screenshots and screen sharing")
			#expect(try await host.waitUntil { !fixture.store.settings.hidesFromCapture })

			try await host.click("Restore Defaults")
			#expect(try await host.waitUntil { fixture.store.settings.security == VaultSettings.standard.security })
			#expect(try await host.waitForTextToDisappear("Restore Defaults"))
		}

		#if DEBUG
		#endif

		@Test("with asking again on, Reveal All asks once for Touch ID, then reveals, and asks nothing more while the approval holds")
		func revealAsksAgain() async throws {
			let fixture = try makeFixture { $0.valueApproval = .afterFiveMinutes }
			defer { fixture.tearDown() }
			let host = try await workspace(fixture)
			defer { host.window.close() }
			try #require(revealToggle(in: host)).press()
			#expect(try await host.waitUntil { revealToggle(in: host)?.isOn == true })
			#expect(fixture.biometric.confirmationReasons == [VaultValueAccess.reason])
			try #require(revealToggle(in: host)).press()
			#expect(try await host.waitUntil { revealToggle(in: host)?.isOn == false })
			try #require(revealToggle(in: host)).press()
			#expect(try await host.waitUntil { revealToggle(in: host)?.isOn == true })
			#expect(fixture.biometric.confirmationReasons.count == 1, "The approval holds for five minutes")

			fixture.store.valueAccess.hideRevealed()
			#expect(try await host.waitUntil { revealToggle(in: host)?.isOn == false }, "Masking again clears what the table shows")
		}

		@Test("Raw text's Edit asks first, as revealing does; masking values again hides the editor, keeping the edit, until it's shown again")
		func rawEditAsksFirst() async throws {
			let fixture = try makeFixture { $0.valueApproval = .afterFiveMinutes }
			defer { fixture.tearDown() }
			let host = try await workspace(fixture)
			defer { host.window.close() }
			try await host.clickSidebarEnvironment(".env")
			try await host.click("Raw Text")
			let target = VaultEnvironmentTarget(projectId: "guarded", environment: "default")
			fixture.biometric.shouldSucceed = false
			try await host.click("Edit .env as text")
			#expect(try await host.waitUntil { fixture.biometric.confirmationReasons.count == 1 })
			try await quietPeriod()
			#expect(fixture.store.rawTextDraft(for: target) == nil, "Declined, no edit shows the values")

			fixture.biometric.shouldSucceed = true
			try await host.click("Edit .env as text")
			#expect(try await host.waitUntil { fixture.store.rawTextDraft(for: target) != nil })
			#expect(try await host.waitForText("TOKEN=s3cret-token"))
			let editor = try #require(Self.rawEditor(in: host.view))
			editor.setSelectedRange(NSRange(location: 2, length: 3))

			fixture.store.valueAccess.hideRevealed()
			#expect(try await host.waitForTextToDisappear("TOKEN=s3cret-token"))
			#expect(try await host.waitForText("Show Edit", exactly: true))
			#expect(try await host.waitForText("Editing · values hidden"))
			#expect(fixture.store.rawTextDraft(for: target) != nil, "The edit is kept")
			try await host.click("Show Edit")
			#expect(try await host.waitForText("TOKEN=s3cret-token"))
			#expect(try await host.waitForText("Editing · real values shown"))
			let shown = try #require(Self.rawEditor(in: host.view))
			#expect(shown === editor && shown.selectedRange() == NSRange(location: 2, length: 3), "It's the same editor, as it was left")
		}

		private static func rawEditor(in view: NSView) -> VaultRawTextEditor.EditorTextView? {
			if let editor = view as? VaultRawTextEditor.EditorTextView { return editor }
			return view.subviews.lazy.compactMap { rawEditor(in: $0) }.first
		}

		@Test("Cut in a revealed inspector value takes text out only once the guarded copy is made: declined, the value stays and nothing is copied")
		func inspectorCutThroughTheGuard() async throws {
			let clock = LockedTime(0)
			let fixture = try makeFixture(clock: clock) { $0.valueApproval = .afterFiveMinutes }
			defer { fixture.tearDown() }
			let host = try await workspace(fixture)
			defer { host.window.close() }
			try #require(revealToggle(in: host)).press()
			#expect(try await host.waitUntil { revealToggle(in: host)?.isOn == true })
			try await host.click("TOKEN")
			var found: NSTextField?
			#expect(try await host.waitUntil {
				found = Self.textField(in: host.view) { !($0 is NSSecureTextField) && $0.stringValue == "s3cret-token" }
				return found != nil
			})
			let field = try #require(found)
			#expect(host.window.makeFirstResponder(field))
			let editor = try #require(field.currentEditor() as? NSTextView)

			clock.value = 301
			fixture.biometric.shouldSucceed = false
			editor.setSelectedRange(NSRange(location: 6, length: 6))
			#expect(NSApp.sendAction(#selector(NSText.cut(_:)), to: editor, from: nil))
			#expect(try await host.waitUntil { fixture.biometric.confirmationReasons.count == 2 }, "Five minutes on, Cut asks again")
			try await quietPeriod()
			#expect(editor.string == "s3cret-token", "Declined, the text stays")
			#expect(fixture.store.clipboard.pasteboard.string(forType: .string) == nil)

			fixture.biometric.shouldSucceed = true
			editor.setSelectedRange(NSRange(location: 6, length: 6))
			#expect(NSApp.sendAction(#selector(NSText.cut(_:)), to: editor, from: nil))
			#expect(try await host.waitUntil { fixture.store.clipboard.pasteboard.string(forType: .string) == "-token" })
			#expect(try await host.waitUntil { editor.string == "s3cret" }, "Copied, the text comes out")
		}

		private static func textField(in view: NSView, where matches: (NSTextField) -> Bool) -> NSTextField? {
			if let field = view as? NSTextField, matches(field) { return field }
			for subview in view.subviews {
				if let found = textField(in: subview, where: matches) { return found }
			}
			return nil
		}

		@Test("a declined approval reveals and copies nothing")
		func declinedApproval() async throws {
			let fixture = try makeFixture { $0.valueApproval = .afterFifteenMinutes }
			defer { fixture.tearDown() }
			let host = try await workspace(fixture)
			defer { host.window.close() }
			fixture.biometric.shouldSucceed = false
			try #require(revealToggle(in: host)).press()
			try await host.click("Copy all .env values")
			#expect(try await host.waitUntil { fixture.biometric.confirmationReasons.count >= 1 })
			try await host.settle()
			#expect(revealToggle(in: host)?.isOn == false)
			#expect(fixture.store.clipboard.pasteboard.string(forType: .string) == nil)
		}

	}
}

/// The CLI a test's shell finds, changed between checks.
final class LockedCLIStatus: @unchecked Sendable {
	private let lock = NSLock()
	private var stored: LPMCLIStatus
	init(_ status: LPMCLIStatus) { stored = status }
	var value: LPMCLIStatus {
		get { lock.withLock { stored } }
		set { lock.withLock { stored = newValue } }
	}
}

/// A date a test moves, read from a closure that can't say which actor it runs on.
final class LockedDate: @unchecked Sendable {
	private let lock = NSLock()
	private var stored: Date
	init(_ date: Date) { stored = date }
	var value: Date {
		get { lock.withLock { stored } }
		set { lock.withLock { stored = newValue } }
	}
}

/// A count a test reads, kept by a closure that can't say which actor it runs on.
final class LockedCount: @unchecked Sendable {
	private let lock = NSLock()
	private var stored = 0
	var value: Int { lock.withLock { stored } }
	func add() { lock.withLock { stored += 1 } }
}

/// A clock a test moves, read from a closure that can't say which actor it runs on.
final class LockedTime: @unchecked Sendable {
	private let lock = NSLock()
	private var stored: TimeInterval
	init(_ time: TimeInterval) { stored = time }
	var value: TimeInterval {
		get { lock.withLock { stored } }
		set { lock.withLock { stored = newValue } }
	}
}
