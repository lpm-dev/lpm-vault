import AppKit
import SwiftUI
import Testing

@testable import LPMVault

@Suite("Schema groups")
struct SchemaGroupModelTests {
	typealias SchemaGroup = ProjectEnvSchemaGroup

	private func json(_ text: String) throws -> LPMConfigJSON {
		try LPMConfigJSON(parsing: Data(text.utf8), rejectDuplicateKeys: true)
	}

	@Test("a group reads its mode and members, and writes them back in place")
	func readsAndWrites() throws {
		let declared = try json(#"{"vars":["PASSWORD","TOKEN"],"mode":"exactlyOne"}"#)
		var group = try #require(SchemaGroup(declared))
		#expect(group == SchemaGroup(mode: .exactlyOne, members: ["PASSWORD", "TOKEN"]))
		group.mode = .atLeastOne
		group.members.append("SSO")
		#expect(group.json(updating: declared) == (try json(#"{"vars":["PASSWORD","TOKEN","SSO"],"mode":"atLeastOne"}"#)), "lpm.json's member order stays")
		#expect(SchemaGroup().json() == (try json(#"{"mode":"allOrNone","vars":[]}"#)))
	}

	@Test("a group's line names its first members and counts the rest, however many it has")
	func memberPreview() {
		typealias Group = ProjectEnvSchemaOverview.Group
		#expect(Group(name: "auth", members: ["PASSWORD", "TOKEN"], mode: "exactlyOne").summary == "Exactly one of PASSWORD, TOKEN")
		let short = Group(name: "big", members: (0..<4096).map { "KEY_\($0)" }, mode: "allOrNone").memberPreview
		#expect(short.hasPrefix("KEY_0, KEY_1, KEY_2, "))
		#expect(short.utf8.count <= 200)
		let shownCount = short.components(separatedBy: ", ").count
		#expect(short.hasSuffix(" +\((4096 - shownCount).formatted()) more"), "Every member the line leaves out is counted")
		let long = Group(name: "long", members: (0..<4096).map { String(repeating: "N", count: 240) + "_\($0)" }, mode: "allOrNone").memberPreview
		#expect(long.utf8.count <= 200)
		#expect(long.hasSuffix("… +\(4095.formatted()) more"), "A first member too long for the line is cut, not left out")
		#expect(Group(name: "odd", members: ["A\u{202E}B", "C"], mode: "allOrNone").memberPreview == "A\\u{202e}B, C")
	}

	@Test("removing a key from a group of thousands names the group in a line that stays short")
	func referenceTitleStaysShort() throws {
		let keys = (0..<4096).map { String(format: "KEY_%04d", $0) }
		let vars = keys.map { LPMConfigJSON.Member(key: $0, value: .object([])) }
		let group = LPMConfigJSON.object([.init(key: "mode", value: .string("allOrNone")), .init(key: "vars", value: .array(keys.map(LPMConfigJSON.string)))])
		let draft = ProjectEnvSchemaDraft(schema: .object([.init(key: "vars", value: .object(vars)), .init(key: "groups", value: .object([.init(key: "many", value: group)]))]))
		let title = try #require(ProjectEnvSchemaReference.references(to: "KEY_0000", in: draft, rules: nil).first?.title)
		#expect(title.hasPrefix("Group many: All or none of KEY_0000, KEY_0001"))
		#expect(title.utf8.count <= 256)
	}

	@Test("the key picker lists declared keys from A to Z, with the draft's additions and without the group's members")
	func pickableKeys() throws {
		let base = try json(#"{"vars":{"A_KEY":{},"PASSWORD":{},"PORT":{},"TOKEN":{},"Z_KEY":{}}}"#)
		let rules = ProjectEnvSchemaOverview(rules: ["Z_KEY", "TOKEN", "PORT", "PASSWORD", "A_KEY"].map {
			.init(key: $0, isPublic: false, source: nil, badges: [])
		}, groups: []).rules
		var draft = ProjectEnvSchemaDraft(schema: base)
		draft.set(.declared(.object([])), for: .key("B_NEW"))
		draft.set(.declared(.object([])), for: .key("TOKEN_2"))
		draft.set(.absent, for: .key("PORT"))
		#expect(VaultSchemaGroupEditor.pickableKeys(evaluated: rules, draft: draft, excluding: ["PASSWORD", "TOKEN_2"]) == ["A_KEY", "B_NEW", "TOKEN", "Z_KEY"])
	}

	@Test("the panel's footer names an item with hidden characters escaped")
	func footerEscapesNames() {
		#expect(VaultSchemaEditorFooter.name(of: .group("g\u{202E}x")) == "the group g\\u{202e}x")
		#expect(VaultSchemaEditorFooter.name(of: .key("K\u{202E}")) == "K\\u{202e}")
	}

	@Test("only a declaration the LPM CLI reads is a group", arguments: [
		#"{"mode":"someOf","vars":["A"]}"#, #"{"mode":"allOrNone"}"#, #"{"mode":"allOrNone","vars":[1]}"#,
	])
	func rejectsOtherShapes(text: String) throws {
		#expect(SchemaGroup(try json(text)) == nil)
	}

	@Test("a group of one says what its mode does with a single key", arguments: [
		(SchemaGroup.Mode.allOrNone, "With one key this always passes."),
		(.exactlyOne, "With one key this works like Required."),
		(.atLeastOne, "With one key this works like Required."),
	])
	func singleMember(mode: SchemaGroup.Mode, hint: String) {
		#expect(SchemaGroup(mode: mode, members: ["A"]).hint == hint)
		#expect(SchemaGroup(mode: mode, members: ["A", "B"]).hint == nil)
	}

	@Test("a renamed group keeps its place in lpm.json, renaming it back ends the rename, and discarding restores it")
	func renames() throws {
		var draft = ProjectEnvSchemaDraft(schema: try json(#"{"vars":{"A":{},"B":{}},"groups":{"auth":{"mode":"exactlyOne","vars":["A","B"]},"zeta":{"mode":"allOrNone","vars":["A"]}}}"#))
		draft.renameGroup("auth", to: "signin")
		#expect(draft.originalName(ofGroup: "signin") == "auth")
		#expect(draft.newName(ofGroup: "auth") == "signin")
		guard case .object(let groups)? = try draft.applied(to: draft.schema)?["groups"] else { Issue.record("No groups"); return }
		#expect(groups.map(\.key) == ["signin", "zeta"], "The renamed group keeps its place")
		draft.renameGroup("signin", to: "login")
		#expect(draft.originalName(ofGroup: "login") == "auth")
		#expect(!draft.hasChange(to: .group("signin")))
		draft.renameGroup("login", to: "auth")
		#expect(draft.isEmpty, "Renaming back to lpm.json's name ends the rename")
		draft.renameGroup("auth", to: "signin")
		draft.discardGroup("signin")
		#expect(draft.isEmpty)
		#expect(draft.originalName(ofGroup: "signin") == nil)
	}

	@Test("a rename ends however the draft stops making it: discarding the old name, removing the new one, a conflict, or a merge")
	func renameEndsWithTheDraft() throws {
		let schema = try json(#"{"vars":{"A":{},"B":{}},"groups":{"auth":{"mode":"exactlyOne","vars":["A","B"]},"zeta":{"mode":"allOrNone","vars":["A"]}}}"#)
		var discarded = ProjectEnvSchemaDraft(schema: schema)
		discarded.renameGroup("auth", to: "signin")
		discarded.discardGroup("auth")
		#expect(discarded.isEmpty, "Discarding the old name takes the whole rename back")
		#expect(discarded.newName(ofGroup: "auth") == nil)

		var removed = ProjectEnvSchemaDraft(schema: schema)
		removed.renameGroup("auth", to: "signin")
		removed.set(.absent, for: .group("signin"))
		#expect(removed.newName(ofGroup: "auth") == nil, "Removing the renamed group is a removal, not a rename")
		#expect(removed.originalName(ofGroup: "signin") == nil)

		var conflicted = ProjectEnvSchemaDraft(schema: schema)
		conflicted.renameGroup("auth", to: "signin")
		let changed = try json(#"{"vars":{"A":{},"B":{}},"groups":{"auth":{"mode":"atLeastOne","vars":["A","B"]},"zeta":{"mode":"allOrNone","vars":["A"]}}}"#)
		conflicted.rebase(onto: changed)
		conflicted.resolveConflict(.group("auth"), keepingMine: false)
		#expect(conflicted.declaration(of: .group("auth")) != .absent)
		#expect(conflicted.originalName(ofGroup: "signin") == nil, "Taking lpm.json's version keeps the group under its old name")

		var merged = ProjectEnvSchemaDraft(schema: schema)
		merged.renameGroup("auth", to: "signin")
		let renamedOnDisk = try json(#"{"vars":{"A":{},"B":{}},"groups":{"signin":{"mode":"exactlyOne","vars":["A","B"]},"zeta":{"mode":"allOrNone","vars":["A"]}}}"#)
		merged.rebase(onto: renamedOnDisk)
		#expect(merged.isEmpty)
		#expect(merged.originalName(ofGroup: "signin") == nil, "lpm.json made the rename itself")
		merged.renameGroup("signin", to: "login")
		guard case .object(let groups)? = try merged.applied(to: merged.schema)?["groups"] else { Issue.record("No groups"); return }
		#expect(groups.map(\.key) == ["login", "zeta"], "A later rename keeps the group's place")
	}

	@Test("keeping a key puts it back in its group renamed since, whichever side of the removal the renames are on")
	func keepAfterGroupRename() throws {
		let schema = try json(#"{"vars":{"A":{},"B":{},"C":{}},"groups":{"g":{"mode":"allOrNone","vars":["A","B","C"]},"zeta":{"mode":"allOrNone","vars":["C"]}}}"#)
		func removeA(from draft: inout ProjectEnvSchemaDraft) {
			let references = ProjectEnvSchemaReference.references(to: "A", in: draft, rules: nil)
			draft.remove("A", settling: references.map { ($0, .dropFromGroup) })
		}
		var after = ProjectEnvSchemaDraft(schema: schema)
		removeA(from: &after)
		after.renameGroup("g", to: "h")
		after.keep("A")
		#expect(after.declaration(of: .group("h")).json?["vars"] == .array(["A", "B", "C"].map(LPMConfigJSON.string)))
		#expect(after.originalName(ofGroup: "h") == "g", "The rename stands")

		var around = ProjectEnvSchemaDraft(schema: schema)
		around.renameGroup("g", to: "h")
		removeA(from: &around)
		around.renameGroup("h", to: "i")
		around.keep("A")
		#expect(around.declaration(of: .group("i")).json?["vars"] == .array(["A", "B", "C"].map(LPMConfigJSON.string)))

		var back = ProjectEnvSchemaDraft(schema: schema)
		removeA(from: &back)
		back.renameGroup("g", to: "h")
		back.renameGroup("h", to: "g")
		back.keep("A")
		#expect(back.isEmpty, "Renamed back, keeping the key leaves the group as lpm.json has it")
	}

	@Test("keeping a key puts it back in a group the draft adds, renamed since")
	func keepAfterNewGroupRename() throws {
		var draft = ProjectEnvSchemaDraft(schema: try json(#"{"vars":{"A":{},"B":{}}}"#))
		draft.set(.declared(try json(#"{"mode":"allOrNone","vars":["A","B"]}"#)), for: .group("n"))
		let references = ProjectEnvSchemaReference.references(to: "A", in: draft, rules: nil)
		draft.remove("A", settling: references.map { ($0, .dropFromGroup) })
		// The group panel renames a group it adds as its name is typed.
		let group = draft.declaration(of: .group("n"))
		draft.set(.absent, for: .group("n"))
		draft.set(group, for: .group("m"))
		draft.renameReferences(toGroup: "n", as: "m")
		draft.keep("A")
		#expect(draft.declaration(of: .group("m")).json?["vars"] == .array(["A", "B"].map(LPMConfigJSON.string)))
		#expect(draft.changedItems == [.group("m")])
	}

	@Test("renames that free each other's names keep every group's place")
	func renameChain() throws {
		var draft = ProjectEnvSchemaDraft(schema: try json(#"{"vars":{"A":{}},"groups":{"g":{"mode":"allOrNone","vars":["A"]},"h":{"mode":"atLeastOne","vars":["A"]},"z":{"mode":"exactlyOne","vars":["A"]}}}"#))
		draft.renameGroup("h", to: "i")
		draft.renameGroup("g", to: "h")
		guard case .object(let groups)? = try draft.applied(to: draft.schema)?["groups"] else { Issue.record("No groups"); return }
		#expect(groups.map(\.key) == ["h", "i", "z"])
		#expect(groups.first?.value["mode"] == .string("allOrNone"), "g's rules move to h, in g's place")
		#expect(draft.originalName(ofGroup: "h") == "g" && draft.originalName(ofGroup: "i") == "h")

		var swapped = ProjectEnvSchemaDraft(schema: draft.schema)
		swapped.renameGroup("g", to: "t")
		swapped.renameGroup("h", to: "g")
		swapped.renameGroup("t", to: "h")
		guard case .object(let swaps)? = try swapped.applied(to: swapped.schema)?["groups"] else { Issue.record("No groups"); return }
		#expect(swaps.map(\.key) == ["h", "g", "z"])
		#expect(swaps.first?.value["mode"] == .string("allOrNone"), "Swapped names keep each group's place")
	}

	@Test("a key the draft no longer adds leaves a renamed group of lpm.json's without members, never removing it")
	func dropReferencesKeepsRenamedGroups() throws {
		var draft = ProjectEnvSchemaDraft(schema: try json(#"{"vars":{"A":{}},"groups":{"auth":{"mode":"allOrNone","vars":["A"]}}}"#))
		draft.set(.declared(.object([])), for: .key("NEW"))
		draft.set(.declared(try json(#"{"mode":"allOrNone","vars":["NEW"]}"#)), for: .group("auth"))
		draft.renameGroup("auth", to: "signin")
		draft.discard(.key("NEW"))
		draft.dropReferences(to: "NEW")
		#expect(ProjectEnvSchemaGroup(draft.declaration(of: .group("signin")).json)?.members == [], "The engine reports the empty group")
		#expect(draft.originalName(ofGroup: "signin") == "auth")
	}

	@Test("a key the draft no longer adds leaves the draft's groups and conditions, and a group of only it goes")
	func dropsReferences() throws {
		var draft = ProjectEnvSchemaDraft(schema: try json(#"{"vars":{"A":{}},"groups":{"pair":{"mode":"allOrNone","vars":["A"]}}}"#))
		draft.set(.declared(.object([])), for: .key("NEW"))
		draft.set(.declared(try json(#"{"requiredWhen":{"variable":"NEW","present":true}}"#)), for: .key("A"))
		draft.set(.declared(try json(#"{"mode":"allOrNone","vars":["A","NEW"]}"#)), for: .group("pair"))
		draft.set(.declared(try json(#"{"mode":"exactlyOne","vars":["NEW"]}"#)), for: .group("solo"))
		draft.discard(.key("NEW"))
		draft.dropReferences(to: "NEW")
		#expect(draft.isEmpty, "Everything the key brought along goes with it")
	}

	@Test("with nested imports, an override names the import whose declaration it replaces, before and after it's evaluated")
	func nestedOverridesNameWhatTheyReplace() throws {
		let folder = FileManager.default.temporaryDirectory.appending(path: "nested-overrides-\(UUID().uuidString)").path
		try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(atPath: folder) }
		try #"{"vars":{"SSO":{},"OTP":{}},"groups":{"login":{"mode":"atLeastOne","vars":["SSO","OTP"]}}}"#
			.write(toFile: folder + "/base.json", atomically: true, encoding: .utf8)
		try #"{"extends":["base.json"],"overrides":{"OTP":{"required":true}},"groupOverrides":{"login":{"mode":"allOrNone","vars":["SSO","OTP"]}}}"#
			.write(toFile: folder + "/middle.json", atomically: true, encoding: .utf8)
		try #"{"envSchema":{"extends":["middle.json"],"overrides":{"OTP":{}},"groupOverrides":{"login":{"mode":"exactlyOne","vars":["SSO","OTP"]}}}}"#
			.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
		let overridden = try #require(ProjectEnvSchemaFile.load(inFolder: folder, vaultID: "project").schema.overview)
		#expect(overridden.groups.first { $0.name == "login" }?.overrides == "middle.json", "lpm.json replaces middle.json's override")
		#expect(overridden.rule(for: "OTP")?.overrides == "middle.json")

		// Without lpm.json's overrides, the groups and keys are middle.json's, which overrides base.json's.
		try #"{"envSchema":{"extends":["middle.json"]}}"#.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
		let loaded = ProjectEnvSchemaFile.load(inFolder: folder, vaultID: "project")
		let inherited = try #require(loaded.schema.overview)
		let login = try #require(inherited.groups.first { $0.name == "login" })
		#expect(login.source == "middle.json")
		#expect(login.declaringPath == "base.json", "A group another import overrides names where it was declared")
		#expect(inherited.rule(for: "OTP")?.declaringPath == "base.json")

		var draft = ProjectEnvSchemaDraft(schema: loaded.rootSchema)
		draft.set(.overridden(ProjectEnvSchemaGroup(mode: .exactlyOne, members: ["SSO", "OTP"]).json()), for: .group("login"))
		let row = try #require(ProjectEnvSchemaOverview.Group(name: "login", draft: ProjectEnvSchemaGroup(mode: .exactlyOne, members: ["SSO", "OTP"]).json(),
			isOverride: true, saved: login))
		let evaluated = try #require(ProjectEnvSchemaFile.evaluate(draft, inFolder: folder, environments: [:]).overview?.groups.first { $0.name == "login" })
		#expect(row.overrides == "middle.json")
		#expect(evaluated.overrides == row.overrides, "The row doesn't change file once the draft is evaluated")
	}

	@Test("lpm.json's override of an imported group names the file whose group it replaces")
	func overriddenGroupsMarked() throws {
		let folder = FileManager.default.temporaryDirectory.appending(path: "group-overrides-\(UUID().uuidString)").path
		try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(atPath: folder) }
		try #"{"vars":{"SSO":{},"OTP":{}},"groups":{"login":{"mode":"atLeastOne","vars":["SSO","OTP"]}}}"#
			.write(toFile: folder + "/base.json", atomically: true, encoding: .utf8)
		try #"{"envSchema":{"extends":["base.json"],"groupOverrides":{"login":{"mode":"exactlyOne","vars":["SSO","OTP"]}}}}"#
			.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
		let overview = try #require(ProjectEnvSchemaFile.load(inFolder: folder, vaultID: "project").schema.overview)
		let login = try #require(overview.groups.first { $0.name == "login" })
		#expect(login.overrides == "base.json")
		#expect(login.overridesPath == "base.json")
		#expect(login.source == nil, "lpm.json holds the group in effect")
	}

	@Test("the review names the file a group override replaces, and the one a removed override brings back")
	func reviewSources() throws {
		let folder = FileManager.default.temporaryDirectory.appending(path: "group-review-\(UUID().uuidString)").path
		try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(atPath: folder) }
		try #"{"vars":{"SSO":{},"OTP":{}},"groups":{"login":{"mode":"atLeastOne","vars":["SSO","OTP"]},"mfa":{"mode":"allOrNone","vars":["OTP"]}}}"#
			.write(toFile: folder + "/base.json", atomically: true, encoding: .utf8)
		try #"{"envSchema":{"extends":["base.json"],"groupOverrides":{"mfa":{"mode":"exactlyOne","vars":["OTP"]}}}}"#
			.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
		let loaded = ProjectEnvSchemaFile.load(inFolder: folder, vaultID: "project")
		var draft = ProjectEnvSchemaDraft(schema: loaded.rootSchema)
		draft.set(.overridden(try json(#"{"mode":"exactlyOne","vars":["SSO","OTP"]}"#)), for: .group("login"))
		draft.set(.absent, for: .group("mfa"))
		let evaluation = ProjectEnvSchemaFile.evaluate(draft, inFolder: folder, environments: [:])
		let project = VaultProject(id: "project", name: "Project", path: folder, environments: [:])
		let review = try #require(ProjectEnvSchemaReview(draft: draft, evaluation: evaluation, savedRules: loaded.schema.overview,
			savedCheck: nil, project: project, environments: []))
		#expect(review.items.first { $0.item == .group("login") }?.state == .override(source: "base.json"))
		#expect(review.items.first { $0.item == .group("mfa") }?.state == .resetOverride(source: "base.json"))
	}
}

extension SheetInteractionTests {
	@Suite("Editing groups from the panel", .serialized)
	@MainActor
	struct SchemaGroupInteractionTests {
		private typealias SchemaGroup = ProjectEnvSchemaGroup
		static let sample = #"""
			{"envSchema":{"extends":["schemas/base.json"],
				"vars":{
					"PASSWORD":{"secret":true},
					"TOKEN":{"secret":true},
					"PORT":{"format":"port"}
				},
				"groups":{"auth":{"mode":"exactlyOne","vars":["PASSWORD","TOKEN"]}}
			}}
			"""#

		@Test("a new group joins the draft once it has a name and a key, and its mode can change")
		func addGroup() async throws {
			let (store, host, folder) = try await workspace()
			defer { host.window.close(); store.lock(); try? FileManager.default.removeItem(atPath: folder) }
			try await host.click("Add Group")
			#expect(try await host.waitForText("NEW GROUP", exactly: true))
			#expect(try await host.waitUntil { host.isEditing(placeholder: "group_name") }, "Add Group puts the cursor in the name")
			try await host.typeCharacters("auth", placeholder: "group_name")
			#expect(try await host.waitForText("already declared"))
			try host.enterText("smtp", placeholder: "group_name")
			#expect(try await host.waitForText("Add a key to add the group"))
			#expect(store.schemaDraft(for: "schema-groups") == nil, "A group without a key isn't added")

			try await host.click("Add a key to the group")
			try await host.click("PORT", in: try await host.popoverWindow())
			#expect(try await host.waitUntil {
				store.schemaDraft(for: "schema-groups")?.declaration(of: .group("smtp")) == .declared(ProjectEnvSchemaGroup(members: ["PORT"]).json())
			})
			#expect(try await host.waitForText("always passes"))

			try await host.click("Exactly one of")
			#expect(try await host.waitUntil {
				ProjectEnvSchemaGroup(store.schemaDraft(for: "schema-groups")?.declaration(of: .group("smtp")).json)?.mode == .exactlyOne
			})
			#expect(try await host.waitForText("works like Required"))
			#expect(try await host.waitUntil { store.currentSchemaDraftEvaluation(for: "schema-groups")?.rejection == nil && store.currentSchemaDraftEvaluation(for: "schema-groups") != nil })
		}

		@Test("a group's mode changes in the draft, which the review shows and Save writes to lpm.json")
		func editAndSave() async throws {
			let (store, host, folder) = try await workspace()
			defer { host.window.close(); store.lock(); try? FileManager.default.removeItem(atPath: folder) }
			try await host.click("auth")
			#expect(try await host.waitForText("MEMBERS"))
			try await host.click("At least one of")
			#expect(try await host.waitUntil { store.schemaDraft(for: "schema-groups")?.changedItems == [.group("auth")] })
			// Review & Save stays off until the draft is checked, which a slow runner can still be doing.
			#expect(try await host.waitUntil { store.currentSchemaDraftEvaluation(for: "schema-groups") != nil })
			try await host.click("Review & Save")
			#expect(try await host.waitUntil { host.window.sheets.first != nil })
			let sheet = try #require(host.window.sheets.first)
			#expect(try await host.waitForText(#"Added "mode": "atLeastOne""#, in: sheet))
			try await host.click("Save to", in: sheet)
			#expect(try await host.waitUntil { store.schemaDraft(for: "schema-groups") == nil })
			let written = try String(contentsOfFile: folder + "/lpm.json", encoding: .utf8)
			#expect(written.contains(#""mode": "atLeastOne""#) || written.contains(#""mode":"atLeastOne""#))
		}

		/// A store with the project open on `sample` as its lpm.json, with `files` beside it, and the project's folder.
		private func store(sample: String, files: [String: String] = [:]) async throws -> (VaultStore, VaultProject) {
			let folder = FileManager.default.temporaryDirectory.appending(path: "schema-groups-\(UUID().uuidString)").path
			try FileManager.default.createDirectory(atPath: folder + "/schemas", withIntermediateDirectories: true)
			try sample.write(toFile: folder + "/lpm.json", atomically: true, encoding: .utf8)
			try #"{"vars":{"SSO":{},"OTP":{}},"groups":{"login":{"mode":"atLeastOne","vars":["SSO","OTP"]}}}"#
				.write(toFile: folder + "/schemas/base.json", atomically: true, encoding: .utf8)
			for (path, content) in files { try content.write(toFile: folder + "/" + path, atomically: true, encoding: .utf8) }
			let keychain = MockKeychainService()
			let project = VaultProject(id: "schema-groups", name: "billing-app", path: folder, environments: [
				"default": ["PASSWORD": "long-enough-pass", "PORT": "3000", "SSO": "on"],
			])
			keychain.envStorage[project.id] = (name: project.name, path: folder, environments: project.environments)
			let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(),
				apiService: MockAPIService(), authTokenProvider: { _, _ in nil })
			store.isUnlocked = true
			store.projects = [project]
			store.openProject(id: project.id)
			await store.refreshCliAccess()
			return (store, project)
		}

		/// Clicks the × that removes `member` in the panel.
		private func removeMember(_ member: String, from host: SheetTestHost<some View>, region: CGRect? = nil) async throws {
			try await host.click("Remove \(member) from the group", region: region)
		}

		private func workspace(overridesOTP: Bool = false) async throws -> (VaultStore, SheetTestHost<some View>, String) {
			let sample = overridesOTP ? Self.sample.replacingOccurrences(of: #""vars":{"#, with: #""overrides":{"OTP":{"format":"url"}},"vars":{"#) : Self.sample
			let (store, project) = try await store(sample: sample)
			let defaults = try #require(UserDefaults(suiteName: "schema-groups-interaction"))
			defaults.set(VaultKeySortOrder.ascending.rawValue, forKey: VaultKeySortOrder.defaultsKey)
			let host = SheetTestHost(VaultWorkspaceView(store: store).environment(UpdateChecker())
				.environment(VaultAppearanceSettings(defaults: defaults)).defaultAppStorage(defaults),
				size: NSSize(width: 1400, height: 760), keepsRequestedSize: true, usesHostingView: true)
			#expect(try await host.waitUntil { store.keyDescriptions[project.id]?.schema?.overview != nil })
			try await host.click("Schema")
			#expect(try await host.waitForText("enforced by LPM CLI"))
			return (store, host, project.path)
		}

		/// lpm.json with `count` declared keys, all members of the group `many`, the last of them ZEBRA_TOKEN.
		static func largeGroup(count: Int) -> String {
			let keys = (0..<count - 1).map { String(format: "KEY_%04d", $0) } + ["ZEBRA_TOKEN"]
			let vars = keys.map { #""\#($0)":{}"# }.joined(separator: ",")
			let members = keys.map { #""\#($0)""# }.joined(separator: ",")
			return #"{"envSchema":{"vars":{\#(vars)},"groups":{"many":{"mode":"allOrNone","vars":[\#(members)]}}}}"#
		}

		/// The group's panel on its own, as the Schema page shows it beside the table; a new group's for an empty name.
		private func groupPanel(sample: String, group: String, files: [String: String] = [:]) async throws -> (VaultStore, SheetTestHost<some View>, String) {
			let (store, project) = try await store(sample: sample, files: files)
			// The workspace reads lpm.json as it appears; the panel alone doesn't.
			store.reloadKeyDescriptions()
			let selection: VaultSchemaSelection = group.isEmpty ? .newGroup : .group(group)
			let host = SheetTestHost(VaultSchemaPanel(store: store, project: project, environments: ["default"], selection: selection, session: UUID(),
				onSelect: { _ in }, onFollow: { _ in }, onReview: {}), size: NSSize(width: 320, height: 760), keepsRequestedSize: true, usesHostingView: true)
			#expect(try await host.waitUntil { store.keyDescriptions[project.id]?.schema?.overview != nil })
			return (store, host, project.path)
		}
	}
}
