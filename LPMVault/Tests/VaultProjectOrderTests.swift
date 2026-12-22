import AppKit
import Foundation
import SwiftUI
import Testing

@testable import LPMVault

@Suite("Sidebar project order")
@MainActor
struct VaultProjectOrderUnitTests {
	@Test("a dragged group lands once its leading edge passes the middle of the group it moves over",
		arguments: [(1, CGFloat(-14), 1), (1, -16, 0), (1, 14, 1), (1, 16, 2), (1, 46, 3), (0, 0, 0), (3, -100, 0)])
	func landing(sample: (Int, CGFloat, Int)) {
		let order = ["a", "b", "c", "d"]
		let frames = Dictionary(uniqueKeysWithValues: order.enumerated().map {
			($0.element, CGRect(x: 0, y: CGFloat($0.offset) * 30, width: 280, height: 30))
		})
		let (from, offset, expected) = sample
		#expect(VaultSidebarReorder.landing(from: from, order: order, frames: frames,
			origin: CGFloat(from) * 30, height: 30, offset: offset) == expected)
	}

	@Test("landing stops at a group whose place isn't known")
	func landingStopsAtUnknownGroups() {
		let order = ["a", "b", "c", "d"]
		let frames = ["a": CGRect(x: 0, y: 0, width: 280, height: 30), "b": CGRect(x: 0, y: 30, width: 280, height: 30),
			"d": CGRect(x: 0, y: 90, width: 280, height: 30)]
		#expect(VaultSidebarReorder.landing(from: 1, order: order, frames: frames, origin: 30, height: 30, offset: 46) == 1)
	}

	@Test("dragging near an edge scrolls toward it, faster the closer it gets, and never against the drag")
	func autoscrollVelocity() {
		let speed = VaultSidebarReorder.autoscrollSpeed
		func velocity(_ pointer: CGFloat, grab: CGFloat = 200, height: CGFloat = 400) -> CGFloat {
			VaultSidebarReorder.autoscrollVelocity(pointerY: pointer, grabY: grab, viewportHeight: height)
		}
		#expect(velocity(200) == 0)
		#expect(velocity(16) == -speed / 2)
		#expect(velocity(0) == -speed)
		#expect(velocity(-80) == -speed)
		#expect(velocity(384) == speed / 2)
		#expect(velocity(480) == speed)
		#expect(velocity(16, grab: 10) == 0, "A pointer moving down mustn't scroll up")
		#expect(velocity(390, grab: 395) == 0, "A pointer moving up mustn't scroll down")
		#expect(velocity(10, height: 80) == -speed / 2, "A short list narrows the edges to a quarter of its height")
		#expect(velocity(10, height: 0) == 0)
	}

	@Test("sidebar keys are ⌥↑, ⌥↓ and Esc, whatever flags arrow keys carry")
	func sidebarKeys() {
		#expect(VaultSidebarKeys.key(modifiers: .option, keyCode: 126) == .move(-1))
		#expect(VaultSidebarKeys.key(modifiers: [.option, .numericPad, .function], keyCode: 125) == .move(1))
		#expect(VaultSidebarKeys.key(modifiers: [], keyCode: 53) == .cancelDrag)
		#expect(VaultSidebarKeys.key(modifiers: [], keyCode: 126) == nil)
		#expect(VaultSidebarKeys.key(modifiers: [.option, .shift], keyCode: 126) == nil)
		#expect(VaultSidebarKeys.key(modifiers: .command, keyCode: 125) == nil)
		#expect(VaultSidebarKeys.key(modifiers: .option, keyCode: 53) == nil)
	}

	@Test("the drag model reports the move, the room it makes and where it lands, and forgets all of it once it ends")
	func reorderModel() {
		let order = ["a", "b", "c", "d"]
		let reorder = modelWithRows(order)
		reorder.drag("b", in: order, from: CGPoint(x: 100, y: 45), to: CGPoint(x: 100, y: 95))
		#expect(reorder.lift == VaultSidebarReorder.Lift(projectId: "b", order: order, from: 1, height: 30))
		#expect(reorder.offset == 50)
		#expect(reorder.target == 3)
		#expect([0, 1, 2, 3].map(reorder.shift(at:)) == [0, 0, -30, -30])
		#expect([0, 1, 2, 3].map(reorder.landingEdge(at:)) == [nil, nil, nil, .bottom])
		#expect(reorder.finish() == VaultSidebarReorder.Move(projectId: "b", targetId: "d", placement: .after))
		#expect(reorder.lift == nil && reorder.offset == 0 && reorder.landingEdge(at: 3) == nil)

		reorder.drag("c", in: order, from: CGPoint(x: 100, y: 75), to: CGPoint(x: 100, y: 20))
		#expect(reorder.target == 0)
		#expect([0, 1, 2, 3].map(reorder.shift(at:)) == [30, 30, 0, 0])
		#expect([0, 1, 2, 3].map(reorder.landingEdge(at:)) == [.top, nil, nil, nil])
		#expect(reorder.finish() == VaultSidebarReorder.Move(projectId: "c", targetId: "a", placement: .before))

		reorder.drag("b", in: order, from: CGPoint(x: 100, y: 45), to: CGPoint(x: 100, y: 900))
		#expect(reorder.offset == 60, "The group stops at the end of the list")
		reorder.drag("b", in: order, from: CGPoint(x: 100, y: 45), to: CGPoint(x: -20, y: 900))
		#expect(reorder.target == 1, "Outside the sidebar the drag lands where it began")
		#expect(reorder.autoscrollVelocity == 0)
		#expect(reorder.finish() == nil)
	}

	@Test("a cancelled drag ignores the rest of its gesture, and a new gesture starts afresh")
	func cancelledDrag() {
		let order = ["a", "b", "c"]
		let reorder = modelWithRows(order)
		#expect(!reorder.cancel())
		reorder.drag("a", in: order, from: CGPoint(x: 100, y: 15), to: CGPoint(x: 100, y: 60))
		#expect(reorder.target == 1)
		#expect(reorder.cancel())
		#expect(reorder.lift == nil)
		reorder.drag("a", in: order, from: CGPoint(x: 100, y: 15), to: CGPoint(x: 100, y: 80))
		#expect(reorder.lift == nil)
		#expect(reorder.finish() == nil)
		reorder.drag("a", in: order, from: CGPoint(x: 100, y: 15), to: CGPoint(x: 100, y: 60))
		#expect(reorder.lift?.projectId == "a")
		reorder.cancel(unlessShowing: order)
		#expect(reorder.lift != nil)
		reorder.cancel(unlessShowing: ["c", "a", "b"])
		#expect(reorder.lift == nil)
		reorder.end()
		reorder.drag("a", in: order, from: CGPoint(x: 100, y: 15), to: CGPoint(x: 100, y: 60))
		#expect(reorder.lift?.projectId == "a")
	}

	@Test("the lifted group stays under the pointer when the list scrolls or something above it changes size")
	func liftedGroupFollowsLayout() {
		let order = ["a", "b", "c"]
		let reorder = modelWithRows(order)
		reorder.drag("b", in: order, from: CGPoint(x: 100, y: 45), to: CGPoint(x: 100, y: 55))
		#expect(reorder.offset == 10)
		reorder.setContentTop(-20)
		#expect(reorder.offset == 30, "Scrolling 20 points carries the pointer 20 points further down the list")
		reorder.setFrame(CGRect(x: 0, y: 0, width: 280, height: 50), for: "a")
		reorder.setFrame(CGRect(x: 0, y: 80, width: 280, height: 30), for: "c")
		reorder.setFrame(CGRect(x: 0, y: 50, width: 280, height: 30), for: "b")
		#expect(reorder.offset == 10, "A taller group above pushes B's place down, and B stays where it was drawn")
		reorder.setFrame(CGRect(x: 0, y: 50, width: 280, height: 40), for: "b")
		#expect(reorder.lift?.height == 40)
	}

	@Test("new projects appear at the top before and after manual reordering")
	func createsAtTop() async throws {
		let (store, _, preferences, domain) = try Self.fixture()
		defer { store.lock(); preferences.removePersistentDomain(forName: domain) }
		#expect(await store.createVault(name: "Z newest", vaultId: "newest") == .completed)
		#expect(store.visibleVaults(matching: "").map(\.id) == ["newest", "alpha", "middle", "zulu"])
		#expect(store.moveProject(id: "middle", relativeTo: "newest", placement: .before))
		#expect(await store.addProjectWithVaultId(vaultId: "next", name: "Z next", environments: ["default": [:]]))
		#expect(store.visibleVaults(matching: "").map(\.id) == ["next", "middle", "newest", "alpha", "zulu"])
	}

	@Test("a CLI refresh prepends newly discovered projects without sorting the existing sidebar")
	func discoversAtTop() async throws {
		let (store, keychain, preferences, domain) = try Self.fixture()
		defer { store.lock(); preferences.removePersistentDomain(forName: domain) }
		keychain.envStorage["newest"] = (name: "Z newest", path: "", environments: ["default": [:]])
		keychain.envStorage["alpha"]?.name = "Z renamed"
		await store.refreshLocalState()
		#expect(store.visibleVaults(matching: "").map(\.id) == ["newest", "alpha", "middle", "zulu"])
	}

	@Test("moving projects works in both directions and persists without changing selection")
	func movesAndPersists() async throws {
		let (store, keychain, preferences, domain) = try Self.fixture()
		defer { store.lock(); preferences.removePersistentDomain(forName: domain) }
		store.openProject(id: "alpha")
		store.selectEnvironment("staging")
		let original = store.projects
		#expect(store.moveProject(id: "zulu", relativeTo: "alpha", placement: .before))
		#expect(store.visibleVaults(matching: "").map(\.id) == ["zulu", "alpha", "middle"])
		#expect(store.moveProject(id: "alpha", relativeTo: "middle", placement: .after))
		#expect(store.visibleVaults(matching: "").map(\.id) == ["zulu", "middle", "alpha"])
		#expect(store.selectedProjectId == "alpha")
		#expect(store.selectedEnvironment == "staging")
		#expect(store.projects == original)
		#expect(keychain.saveEnvironmentsCallCount == 0)
		#expect(keychain.applyVaultTransactionCallCount == 0)
		#expect(preferences.stringArray(forKey: VaultStore.projectOrderKey) == ["zulu", "middle", "alpha"])
		let reopened = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
			apiService: MockAPIService(), preferences: preferences, authTokenProvider: { _, _ in nil })
		defer { reopened.lock() }
		#expect(await reopened.loadProjects())
		#expect(reopened.visibleVaults(matching: "").map(\.id) == ["zulu", "middle", "alpha"])
	}

	@Test("search preserves saved order and a move keeps hidden projects in their relative order")
	func filteredMove() throws {
		let (store, _, preferences, domain) = try Self.fixture()
		defer { store.lock(); preferences.removePersistentDomain(forName: domain) }
		store.projects[0].name = "Match Alpha"
		store.projects[2].name = "Match Zulu"
		store.projects.insert(VaultProject(id: "hidden", name: "Hidden", path: "", environments: ["default": [:]]), at: 1)
		#expect(store.moveProject(id: "hidden", relativeTo: "alpha", placement: .after))
		#expect(store.visibleVaults(matching: " match ").map(\.id) == ["alpha", "zulu"])
		#expect(store.moveProject(id: "zulu", relativeTo: "alpha", placement: .before))
		#expect(store.visibleVaults(matching: "match").map(\.id) == ["zulu", "alpha"])
		#expect(store.visibleVaults(matching: "").map(\.id) == ["zulu", "alpha", "hidden", "middle"])
	}

	@Test("self moves, missing projects, already adjacent moves and a locked vault leave preferences untouched")
	func invalidAndNoOpMoves() throws {
		let (store, _, preferences, domain) = try Self.fixture()
		defer { store.lock(); preferences.removePersistentDomain(forName: domain) }
		for (source, target, placement) in [
			("alpha", "alpha", VaultProjectPlacement.before),
			("missing", "alpha", .before), ("alpha", "missing", .after),
			("alpha", "middle", .before), ("middle", "alpha", .after),
		] {
			#expect(!store.moveProject(id: source, relativeTo: target, placement: placement))
		}
		store.lock()
		#expect(!store.moveProject(id: "zulu", relativeTo: "alpha", placement: .before))
		#expect(preferences.stringArray(forKey: VaultStore.projectOrderKey) == ["alpha", "middle", "zulu"])
	}

	@Test("personal and organization projects reorder only within their active account")
	func accountOrdering() throws {
		let (store, _, preferences, domain) = try Self.fixture()
		defer { store.lock(); preferences.removePersistentDomain(forName: domain) }
		store.currentUser = LPMUser(id: "user", username: "user", name: nil, email: nil, avatarUrl: nil,
			plan: nil, createdAt: nil, orgs: [LPMOrg(id: "team-id", slug: "team", name: "Team", avatarUrl: nil, role: "owner")])
		store.projects += ["org-first", "org-last"].map {
			VaultProject(id: $0, name: $0, path: "", environments: ["default": [:]])
		}
		store.vaultOrgAssociations = ["org-first": "team", "org-last": "team"]
		#expect(!store.moveProject(id: "org-last", relativeTo: "alpha", placement: .before))
		#expect(!store.moveProject(id: "alpha", relativeTo: "org-first", placement: .after))
		#expect(store.moveProject(id: "zulu", relativeTo: "alpha", placement: .before))
		store.selectAccount(.org("team"))
		#expect(store.visibleVaults(matching: "").map(\.id) == ["org-first", "org-last"])
		#expect(store.moveProject(id: "org-last", relativeTo: "org-first", placement: .before))
		#expect(store.visibleVaults(matching: "").map(\.id) == ["org-last", "org-first"])
		store.selectAccount(.personal)
		#expect(store.visibleVaults(matching: "").map(\.id) == ["zulu", "alpha", "middle"])
	}

	@Test("deleting a project prunes its saved position and a newly created project appears first")
	func deletionAndInsertion() async throws {
		let (store, _, preferences, domain) = try Self.fixture()
		defer { store.lock(); preferences.removePersistentDomain(forName: domain) }
		#expect(store.moveProject(id: "zulu", relativeTo: "alpha", placement: .before))
		let removed = try #require(store.projects.first { $0.id == "alpha" })
		#expect(await store.deleteLocalVault(removed))
		#expect(preferences.stringArray(forKey: VaultStore.projectOrderKey) == ["zulu", "middle"])
		store.projects.insert(VaultProject(id: "new", name: "A new project", path: "", environments: ["default": [:]]), at: 0)
		#expect(store.visibleVaults(matching: "").map(\.id) == ["new", "zulu", "middle"])
	}

	@Test("the sidebar restores saved project order before and after a local refresh")
	func restoresSavedOrder() async throws {
		let domain = "sidebar-project-order-" + UUID().uuidString
		let preferences = try #require(UserDefaults(suiteName: domain))
		defer { preferences.removePersistentDomain(forName: domain) }
		preferences.set(["zulu", "alpha", "middle"], forKey: "lpm-vault-project-order")
		let keychain = MockKeychainService()
		for (id, name) in [("alpha", "Alpha"), ("middle", "Middle"), ("zulu", "Zulu")] {
			keychain.envStorage[id] = (name: name, path: "", environments: ["default": [:]])
		}
		let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
			apiService: MockAPIService(), preferences: preferences, authTokenProvider: { _, _ in nil })
		store.isUnlocked = true
		defer { store.lock() }
		#expect(await store.loadProjects())
		#expect(store.visibleVaults(matching: "").map(\.id) == ["zulu", "alpha", "middle"])
		keychain.envStorage["alpha"]?.name = "A renamed project"
		await store.refreshLocalState()
		#expect(store.visibleVaults(matching: "").map(\.id) == ["zulu", "alpha", "middle"])
	}

	@Test("saved order ignores deleted and duplicate IDs and prepends new projects")
	func reconcilesSavedOrder() throws {
		let domain = "sidebar-project-order-" + UUID().uuidString
		let preferences = try #require(UserDefaults(suiteName: domain))
		defer { preferences.removePersistentDomain(forName: domain) }
		preferences.set(["deleted", "zulu", "zulu", "alpha"], forKey: "lpm-vault-project-order")
		let store = VaultStore(keychainService: MockKeychainService(), biometricService: MockBiometricService(),
			apiService: MockAPIService(), preferences: preferences, authTokenProvider: { _, _ in nil })
		store.projects = ["alpha", "middle", "zulu"].map {
			VaultProject(id: $0, name: $0, path: "", environments: ["default": [:]])
		}
		#expect(store.visibleVaults(matching: "").map(\.id) == ["middle", "zulu", "alpha"])
		#expect(preferences.stringArray(forKey: VaultStore.projectOrderKey) == ["middle", "zulu", "alpha"])
	}

	private func modelWithRows(_ order: [String]) -> VaultSidebarReorder {
		let reorder = VaultSidebarReorder()
		reorder.setViewportSize(CGSize(width: 280, height: 500))
		for (index, id) in order.enumerated() {
			reorder.setFrame(CGRect(x: 0, y: CGFloat(index) * 30, width: 280, height: 30), for: id)
		}
		return reorder
	}

	static func fixture(count: Int = 3) throws -> (VaultStore, MockKeychainService, UserDefaults, String) {
		let domain = "sidebar-project-order-" + UUID().uuidString
		let preferences = try #require(UserDefaults(suiteName: domain))
		let keychain = MockKeychainService()
		let ids = ["alpha", "middle", "zulu"] + (0..<max(0, count - 3)).map { String(format: "zz-%02d", $0) }
		let projects = ids.map {
			VaultProject(id: $0, name: $0.capitalized, path: "", environments: ["default": [:], "staging": [:]])
		}
		for project in projects {
			keychain.envStorage[project.id] = (name: project.name, path: project.path, environments: project.environments)
		}
		let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
			apiService: MockAPIService(), preferences: preferences, authTokenProvider: { _, _ in nil })
		store.projects = projects
		store.isUnlocked = true
		return (store, keychain, preferences, domain)
	}
}

extension SheetInteractionTests {
	@Suite("Sidebar project order, UI", .serialized)
	@MainActor
	struct VaultProjectOrderTests {
		@Test("⌥↑ and ⌥↓ move the selected project, but not while a field is being edited")
		func keyboardMoves() async throws {
			let (store, _, preferences, domain) = try VaultProjectOrderUnitTests.fixture()
			defer { store.lock(); preferences.removePersistentDomain(forName: domain) }
			store.openProject(id: "middle")
			let host = SheetTestHost(VaultSidebarView(store: store, mode: .constant(.matrix),
				filter: .constant(.all), searchText: .constant(""), showsAccountSwitcher: .constant(false),
				onNewProject: {}, onNewEnvironment: {}, onProjectSettings: { _ in }, onRenameProject: { _ in },
				onDeleteProject: { _ in }, onRenameEnvironment: { _ in }, onDuplicateEnvironment: { _ in },
				onClearEnvironment: { _ in }, onDeleteEnvironment: { _ in }, reorder: VaultSidebarReorder()),
				size: NSSize(width: 280, height: 500), keepsRequestedSize: true, usesHostingView: true)
			defer { host.window.close() }
			try await host.settle()
			try host.key("\u{F700}", code: 126, modifiers: [.option, .numericPad, .function], in: host.window)
			#expect(store.visibleVaults(matching: "").map(\.id) == ["middle", "alpha", "zulu"])
			for _ in 0..<3 { try host.key("\u{F701}", code: 125, modifiers: [.option, .numericPad, .function], in: host.window) }
			#expect(store.visibleVaults(matching: "").map(\.id) == ["alpha", "zulu", "middle"])
			try host.typeInFirstField("")
			try host.key("\u{F700}", code: 126, modifiers: [.option, .numericPad, .function], in: host.window)
			#expect(store.visibleVaults(matching: "").map(\.id) == ["alpha", "zulu", "middle"])
			#expect(preferences.stringArray(forKey: VaultStore.projectOrderKey) == ["alpha", "zulu", "middle"])
		}
	}
}
