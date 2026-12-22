import AppKit
import SwiftUI
import Testing

@testable import LPMVault

extension SheetInteractionTests {
	@Suite("Workspace interaction regressions", .serialized)
	@MainActor
	struct WorkspaceInteractionTests {
		@Test("unsaved edits stay with their key while the person selects other keys")
		func draftsFollowTheirKey() async throws {
			let (store, _) = makeStore(environments: ["default": ["TOKEN": "fixture-value", "ZETA": "zeta-value"]])
			defer { store.lock() }
			let host = try await workspace(store)
			defer { host.window.close() }
			try selectRow(0, in: host)
			try await host.settle()
			try host.enterValue("draft-for-token")
			try await host.settle()
			try selectRow(1, in: host)
			#expect(try await host.waitUntil { host.value == "zeta-value" })
			#expect(try await host.waitForText("UNSAVED"))
			#expect(try await host.waitForText("1 key with unsaved changes", footer: VaultMetrics.statusBar))
			try selectRow(0, in: host)
			#expect(try await host.waitUntil { host.value == "draft-for-token" })
			#expect(try await host.waitForText("1 unsaved change"))
		}

		@Test("a double-click on a row reveals its values")
		func doubleClickRevealsRow() async throws {
			let (store, _) = makeStore(environments: ["default": ["TOKEN": "fixture-value", "ZETA": "zeta-value"]])
			defer { store.lock() }
			let host = try await workspace(store)
			defer { host.window.close() }
			try doubleClickRow(0, in: host)
			#expect(try await host.waitForText("TOKEN, set in 1 of 1 environments, values shown"))
		}

		@Test("unsaved edits of a removed project stay recoverable, even after it returns", arguments: [false, true])
		func removedProjectKeepsEdits(hiddenInSettings: Bool) async throws {
			let keychain = MockKeychainService()
			let (store, biometric) = makeStore(keychain: keychain)
			defer { store.lock() }
			let host = try await workspace(store)
			defer { host.window.close() }
			try selectRow(0, in: host)
			try await host.settle()
			try host.enterValue("unsaved-removed-project")
			try await host.settle()
			if hiddenInSettings { store.showSettings(); try await host.settle() }
			let saved = keychain.envStorage.removeValue(forKey: "workspace")
			await store.refreshLocalState()
			try await host.settle()
			keychain.envStorage["workspace"] = saved
			await store.refreshLocalState()
			store.openProject(id: "workspace")
			#expect(try await host.waitForText("UNSAVED EDITS", exactly: true))
			#expect(try await host.waitForText("deleted outside the editor"))
			store.clipboard.pasteboard.clearContents()
			store.clipboard.pasteboard.setString("unsaved-removed-project", forType: .string)
			try await host.click("Copy value")
			#expect(try await host.waitUntil { store.clipboard.pasteboard.string(forType: .string) == "unsaved-removed-project" })
			#expect(biometric.authenticateCallCount == 0, "Copying asks nothing more than unlocking did")
			#expect(try await host.waitForText("Copied"))
			#expect(keychain.envStorage["workspace"]?.environments["default"]?["TOKEN"] == "fixture-value")
			try await host.click("Discard")
			try await host.settle()
			#expect(try await !host.text().contains("UNSAVED EDITS"))
			#expect(store.keyDrafts.drafts.isEmpty)
		}

		@Test("copy all during a refresh copies the values it publishes, without Touch ID")
		func copyAllWaitsForRefresh() async throws {
			let keychain = MockKeychainService()
			let (store, biometric) = makeStore(keychain: keychain)
			defer { store.lock() }
			let host = try await workspace(store)
			defer { host.window.close() }
			let release = try await holdRefresh(of: store, keychain: keychain)
			keychain.simulateCLISet(vaultId: "workspace", environment: "default", key: "TOKEN", value: "cli-updated")
			try await host.click("Copy all")
			#expect(try await host.waitForText("Copying all .env values"))
			#expect(store.clipboard.pasteboard.string(forType: .string) == nil)
			await release()
			#expect(try await host.waitUntil { store.clipboard.pasteboard.string(forType: .string) == "TOKEN=\"cli-updated\"\n" })
			#expect(try await host.waitForText("Copied"))
			#expect(biometric.authenticateCallCount == 0)
		}

		@Test("a failed refresh pauses secret actions behind a retry banner")
		func failedRefreshShowsRetryBanner() async throws {
			let keychain = MockKeychainService()
			let (store, _) = makeStore(keychain: keychain)
			defer { store.lock() }
			let host = try await workspace(store)
			defer { host.window.close() }
			keychain.failProjectReads = true
			await store.refreshLocalState()
			#expect(try await host.waitForText("Couldn’t reload changes from the LPM CLI"))
			#expect(!store.canUseLocalSecrets)
			keychain.failProjectReads = false
			try await host.click("Retry")
			#expect(try await host.waitUntil { store.canUseLocalSecrets })
			try await host.settle()
			#expect(try await !host.text().contains("Couldn’t reload changes"))
		}

		@Test("a sync confirmation closes instead of retargeting a newly selected project")
		func syncConfirmationStaysWithItsProject() async throws {
			let (store, _) = makeStore(additionalProject: true)
			defer { store.lock() }
			let host = try await workspace(store)
			defer {
				if let sheet = host.window.attachedSheet { host.window.endSheet(sheet) }
				host.window.close()
			}

			NotificationCenter.default.post(name: .pullProject, object: nil)
			try await host.settle()
			#expect(host.window.attachedSheet != nil)
			store.openProject(id: "other")
			#expect(try await host.waitUntil {
				store.selectedProjectId == "other" && store.workspaceSnapshots["other"] != nil
			})
			try await host.settle()
			#expect(host.window.attachedSheet == nil)
		}

		@Test("a reveal approved after project navigation cannot unmask the new project's same-named value")
		func pendingRevealStaysWithItsProject() async throws {
			let defaultsDomain = "pending-reveal-\(UUID().uuidString)"
			let defaults = try #require(UserDefaults(suiteName: defaultsDomain))
			defer { defaults.removePersistentDomain(forName: defaultsDomain) }
			let keychain = MockKeychainService()
			let (store, biometric) = makeStore(additionalProject: true, keychain: keychain, preferences: defaults)
			defer { store.lock() }
			store.settings.valueApproval = .afterFiveMinutes
			let other = VaultProject(id: "other", name: "Other", path: "",
				environments: ["default": ["TOKEN": "other-project-value"]])
			keychain.envStorage[other.id] = (name: other.name, path: "", environments: other.environments)
			store.projects[1] = other
			let approval = WorkspaceApprovalGate()
			biometric.authenticateHandlers = [{
				await approval.arriveAndWait()
				return true
			}]
			let host = try await workspace(store, defaults: defaults)
			defer { host.window.close() }

			try await host.click("Reveal")
			await approval.waitUntilArrived()
			store.openProject(id: other.id)
			#expect(try await host.waitUntil {
				store.selectedProjectId == other.id && store.workspaceSnapshots[other.id] != nil
			})
			#expect(try await host.waitForText("TOKEN, set in 1 of 1 environments, values hidden"))
			await approval.release()
			try await host.settle()
			try await quietPeriod()

			#expect(try await !host.text().contains("TOKEN, set in 1 of 1 environments, values shown"))
		}

		@Test("a copy all waiting for a refresh copies nothing once its environment isn't shown",
			arguments: ["settings", "environment", "project", "lock"])
		func copyAllEndsWithItsContext(transition: String) async throws {
			let keychain = MockKeychainService()
			let (store, _) = makeStore(environments: ["default": ["TOKEN": "fixture-value"], "production": ["TOKEN": "other-value"]],
				additionalProject: true, keychain: keychain)
			defer { store.lock() }
			let host = try await workspace(store)
			defer { host.window.close() }
			let release = try await holdRefresh(of: store, keychain: keychain)
			try await host.click("Copy all")
			#expect(try await host.waitForText("Copying all .env values"))
			switch transition {
			case "settings": store.showSettings()
			case "environment": store.selectEnvironment("production")
			case "project": store.openProject(id: "other")
			default: store.lock()
			}
			try await host.settle()
			await release()
			try await host.settle()
			#expect(store.clipboard.pasteboard.string(forType: .string) == nil)
			#expect(try await !host.text().contains("Copied"))
			if transition == "settings" {
				store.openProject(id: "workspace")
				try await host.settle()
				#expect(try await !host.text().contains("Copied"))
			}
		}

		@Test("Settings shows over the workspace, hides it from VoiceOver, and closing returns to the project")
		func settingsOverTheWorkspace() async throws {
			let (store, _) = makeStore()
			defer { store.lock() }
			let host = try await workspace(store)
			defer { host.window.close() }
			store.showSettings()
			#expect(try await host.waitForText("Close Settings"))
			#expect(store.selectedProjectId == "workspace")
			#expect(!AccessibilityTree.visibleElements(in: host.window, of: host.view).contains { $0.says("Workspace") },
				"Under Settings, the workspace is out of VoiceOver's reach")
			try await host.click("Close Settings")
			#expect(try await host.waitUntil { !store.isShowingAccountPage })
			#expect(try await host.waitForText("All Keys"))
		}

		private func makeStore(
			environments: [String: [String: String]] = ["default": ["TOKEN": "fixture-value"]],
			additionalProject: Bool = false,
			keychain: MockKeychainService = MockKeychainService(),
			preferences: UserDefaults = .standard
		) -> (VaultStore, MockBiometricService) {
			let biometric = MockBiometricService()
			let project = VaultProject(id: "workspace", name: "Workspace", path: "", environments: environments)
			keychain.envStorage[project.id] = (name: project.name, path: "", environments: project.environments)
			let store = VaultStore(keychainService: keychain, biometricService: biometric,
				apiService: MockAPIService(), preferences: preferences, authTokenProvider: { _, _ in nil },
				clipboard: ClipboardManager(pasteboard: .withUniqueName()))
			store.isUnlocked = true
			store.projects = [project]
			if additionalProject {
				let other = VaultProject(id: "other", name: "Other", path: "", environments: ["default": ["SECOND": "second-value"]])
				keychain.envStorage[other.id] = (name: other.name, path: "", environments: other.environments)
				store.projects.append(other)
			}
			store.openProject(id: project.id)
			return (store, biometric)
		}

		private func holdRefresh(of store: VaultStore, keychain: MockKeychainService) async throws -> () async -> Void {
			let entered = DispatchSemaphore(value: 0)
			let release = DispatchSemaphore(value: 0)
			keychain.beforeKeychainTransaction = { entered.signal(); release.wait() }
			let refresh = Task { await store.refreshLocalState() }
			await withCheckedContinuation { continuation in
				DispatchQueue.global().async { entered.wait(); continuation.resume() }
			}
			keychain.beforeKeychainTransaction = nil
			#expect(store.isRefreshingLocalState)
			return {
				release.signal()
				await refresh.value
			}
		}

		private func workspace(
			_ store: VaultStore,
			defaults: UserDefaults? = nil
		) async throws -> SheetTestHost<some View> {
			await store.refreshCliAccess()
			let defaults = try defaults ?? #require(UserDefaults(suiteName: "workspace-interaction"))
			let host = SheetTestHost(VaultWorkspaceView(store: store).environment(UpdateChecker()).environment(VaultAppearanceSettings(defaults: defaults)).environment(VaultQuitSettings(defaults: defaults))
				.defaultAppStorage(defaults),
				size: NSSize(width: 1600, height: 800), keepsRequestedSize: true, usesHostingView: true)
			#expect(try await host.waitUntil { store.workspaceSnapshots["workspace"] != nil })
			try await host.settle()
			return host
		}

		private func selectRow<V: View>(_ index: Int, in host: SheetTestHost<V>) throws {
			try NativeTestClick.send(to: host.window, at: NSPoint(x: 330, y: 603 - CGFloat(index) * VaultMetrics.matrixRow))
		}

		private func doubleClickRow<V: View>(_ index: Int, in host: SheetTestHost<V>) throws {
			try selectRow(index, in: host)
			try selectRow(index, in: host)
		}
	}
}

private actor WorkspaceApprovalGate {
	private var arrived = false
	private var released = false
	private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
	private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

	func waitUntilArrived() async {
		guard !arrived else { return }
		await withCheckedContinuation { arrivalWaiters.append($0) }
	}

	func arriveAndWait() async {
		arrived = true
		arrivalWaiters.forEach { $0.resume() }
		arrivalWaiters.removeAll()
		guard !released else { return }
		await withCheckedContinuation { releaseWaiters.append($0) }
	}

	func release() {
		released = true
		releaseWaiters.forEach { $0.resume() }
		releaseWaiters.removeAll()
	}
}

@Suite("Matrix row double-clicks")
@MainActor
struct VaultRowClicksTests {
	@Test("two clicks on one row within the interval are a double-click, and a click on another row in between starts over")
	func doubleClicks() {
		var time: TimeInterval = 100
		let clicks = VaultRowClicks(now: { time }, interval: 0.5)
		#expect(!clicks.isDoubleClick(on: "TOKEN"))
		time += 0.2
		#expect(clicks.isDoubleClick(on: "TOKEN"))
		time += 0.2
		#expect(!clicks.isDoubleClick(on: "TOKEN"), "A third click starts a new double-click")
		time += 0.1
		#expect(!clicks.isDoubleClick(on: "ZETA"))
		time += 0.1
		#expect(!clicks.isDoubleClick(on: "TOKEN"), "A click on another row in between starts over")
		time += 0.6
		#expect(!clicks.isDoubleClick(on: "TOKEN"), "Too slow for a double-click")
		time += 0.5
		#expect(clicks.isDoubleClick(on: "TOKEN"), "Exactly the interval still counts")
	}
}
