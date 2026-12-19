import AppKit
import SwiftUI

struct VaultInspectorView: View {
	@Bindable var store: VaultStore
	let project: VaultProject
	let environments: [String]
	let mode: VaultWorkspaceMode
	let selectedKey: String?
	/// The environment whose value of the selected key was just copied.
	var copiedEnvironment: String?
	@Binding var revealedKeys: Set<String>
	let onClose: () -> Void
	let onCopy: (VaultValueCopy) -> Void
	let onDelete: (_ key: String, _ environment: String) -> Void
	let onAddElsewhere: (_ key: String, _ environment: String) -> Void
	let onRenamed: (_ key: String, _ newKey: String) -> Void
	/// Opens the key's rules on the Schema page, declaring it first when it can be.
	var onOpenRules: (_ key: String) -> Void = { _ in }
	/// Finds where the stored value of the key in an environment is used.
	var onFindValue: (_ key: String, _ environment: String) -> Void = { _, _ in }
	/// Opens the "Send through LPM" conversion / binding sheet.
	var onSendThroughLPM: ((_ key: String, _ environment: String) -> Void)? = nil
	/// Opens the conversion / binding sheet with an optional replacement secret or declarative proposal.
	var onOpenBrokerSheet: ((BrokerConversionTarget) -> Void)? = nil
	var agentRegistration: AgentRegistrationService = .shared

	var body: some View {
		Group {
			if let key = selectedKey, isEditable(key) {
				VaultKeyEditor(
					store: store,
					project: project,
					environments: environments,
					key: key,
					singleEnvironment: singleEnvironment,
					copiedEnvironment: copiedEnvironment,
					revealedKeys: $revealedKeys,
					onClose: onClose,
					onCopy: onCopy,
					onDelete: onDelete,
					onAddElsewhere: onAddElsewhere,
					onRenamed: onRenamed,
					onOpenRules: onOpenRules,
					onFindValue: onFindValue,
					onSendThroughLPM: onSendThroughLPM,
					onOpenBrokerSheet: onOpenBrokerSheet,
					agentRegistration: agentRegistration
				)
				// Reveal and focus state belong to one key in one view of the project.
				.id(VaultKeyEditor.Identity(projectID: project.id, key: key, environment: store.selectedEnvironment, singleEnvironment: singleEnvironment))
			} else {
				emptySelection
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
		.background(VaultPalette.inspector)
	}

	private var singleEnvironment: String? {
		if case .environment(let environment) = mode { return environment }
		return nil
	}

	/// A key stays editable while any environment has it, a broker binding owns it,
	/// `lpm.json` declares a rule or `brokerRequests` entry for it, or the draft adds it somewhere.
	private func isEditable(_ key: String) -> Bool {
		let hasBrokerRequest: Bool = {
			let doc = BrokerRequests.loadFromFolder(store.projectFolder(for: project))
			guard case .parsed(_, _, let byEnv) = doc else { return false }
			return byEnv.values.contains { $0[key] != nil }
		}()
		return project.environments.values.contains { $0[key] != nil }
			|| store.brokerBindings(for: project.id).contains { binding in
				binding.key == key || {
					if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
						return discrete.allKeys.contains(key)
					}
					return false
				}()
			}
			|| hasBrokerRequest
			|| (try? store.keyDescriptions[project.id]?.rules.get().keys.contains(key)) == true
			|| store.keyDrafts.draft(VaultKeyDraft.ID(projectID: project.id, key: key)).map { !$0.isOrphaned } == true
	}

	private var emptySelection: some View {
		VStack(alignment: .leading, spacing: 9) {
			HStack {
				Text("INSPECTOR").vaultSectionLabel()
				Spacer()
				VaultRowIconButton(systemImage: "xmark", help: "Hide inspector", action: onClose)
			}
			Text("Select a key to inspect or edit it.")
				.font(.system(size: 12.5))
				.foregroundStyle(VaultPalette.textTertiary)
		}
		.padding(18)
	}
}

private struct VaultKeyEditor: View {
	struct Identity: Hashable {
		let projectID: String
		let key: String
		let environment: String
		let singleEnvironment: String?
	}

	private struct EditCheckInput: Hashable {
		let newKey: String
		let values: [String: ExactText]
		let effectiveSchema: Data
		let workspaceSnapshotIdentity: UUID
	}

	private struct GateInput: Equatable {
		let newKey: String
		let values: [String: ExactText]
		let schemaState: ProjectEnvSchemaState?
		let ownsSourceRule: Bool
		let workspaceSnapshotIdentity: UUID
		let brokeredByEnv: [String: Set<String>]
	}

	private enum Field: Hashable {
		case name
		case description
	}

	@Bindable var store: VaultStore
	let project: VaultProject
	let environments: [String]
	let key: String
	/// The environment of the single-environment view, or nil in the project view.
	let singleEnvironment: String?
	let copiedEnvironment: String?
	@Binding var revealedKeys: Set<String>
	let onClose: () -> Void
	let onCopy: (VaultValueCopy) -> Void
	let onDelete: (String, String) -> Void
	let onAddElsewhere: (String, String) -> Void
	let onRenamed: (String, String) -> Void
	let onOpenRules: (String) -> Void
	let onFindValue: (String, String) -> Void
	var onSendThroughLPM: ((String, String) -> Void)? = nil
	var onOpenBrokerSheet: ((BrokerConversionTarget) -> Void)? = nil
	var agentRegistration: AgentRegistrationService = .shared

	@State private var revealedEnvironments: Set<String> = []
	/// Whether the key looks secret, by its rules, its name and its stored
	/// values, which the same-value note needs.
	@State private var looksSecret = false
	/// The engine's look at each card's value that's edited, or revealed
	/// while it holds characters that are hard to see, by environment.
	@State private var characterInspections: [String: ValueCharacterChecker.Inspection] = [:]
	@State private var saveError: VaultKeyEditError?
	/// The engine's check of the unsaved values, and the inputs it checked.
	@State private var editCheck: (input: EditCheckInput, preview: ProjectEnvValueCheckWorker.Preview?)?
	@FocusState private var focus: Field?
	/// The environment whose value field is being edited; value fields are
	/// AppKit's, so SwiftUI's focus doesn't reach them.
	@State private var focusedValue: String?
	/// The environment whose value the generator is making, from its field's More menu.
	@State private var generatingEnvironment: String?
	@State private var brokerSuggestion: BrokerConversionSuggestion?
	@State private var gateEvaluation: (input: GateInput, verdict: VaultSchemaWriteGate.Verdict?)?
	/// The environment whose value's More menu is showing.
	@State private var moreMenuEnvironment: String?
	/// Whether the menu of environments to delete the key from is showing.
	@State private var choosingDeletion = false
	@State private var generatorKind: SecretValueKind = .base64
	@State private var generatorLength = SecretValueGenerator.defaultLength

	// Unified sidebar state for declarative `brokerRequests` and active broker bindings.
	@State private var preparedSecretDrafts: [String: String] = [:]
	@State private var preparedZoneInputs: [String: String] = [:]
	@State private var preparedPgSuperuserOverrides: [String: Bool] = [:]
	@State private var preparedPgLastTargets: [String: String] = [:]
	@State private var preparedRequestSavingEnv: String? = nil
	@State private var preparedRequestErrors: [String: String] = [:]
	@State private var preparedRequestRefreshNonce: Int = 0
	@State private var helperStatus: AgentRegistrationStatus = .enabled
	@State private var isEnablingHelper: Bool = false
	@State private var helperError: String? = nil

	// Local-only per-binding secret reveal and inline credential replacement.
	@State private var revealedBrokerSecrets: [String: String] = [:]
	@State private var revealingBrokerBindingId: String? = nil
	@State private var brokerRevealErrors: [String: String] = [:]
	@State private var brokerRevealTimers: [String: Task<Void, Never>] = [:]
	@State private var replacingBindingIds: Set<String> = []
	@State private var replacingSecretDrafts: [String: String] = [:]
	@State private var replacingSavingBindingId: String? = nil
	@State private var replacingErrors: [String: String] = [:]
	@State private var replacingSuccessMessage: [String: String] = [:]

	private var checkedKey: String { store.keyDrafts.draft(id)?.name ?? key }

	private var currentPreview: ProjectEnvValueCheckWorker.Preview? {
		let draft = store.keyDrafts.draft(id)
		let edits = unsavedValues(draft, cards: cardEnvironments(draft))
		guard let input = editCheckInput(edits, newKey: checkedKey), editCheck?.input == input else { return nil }
		return editCheck?.preview
	}

	private var id: VaultKeyDraft.ID { VaultKeyDraft.ID(projectID: project.id, key: key) }

	/// What decides whether the key looks secret.
	private struct SecrecyInput: Equatable {
		let key: String
		let values: [ExactText]
		let schema: ProjectEnvSchemaState?
	}

	private var secrecyInput: SecrecyInput {
		SecrecyInput(key: key, values: environments.compactMap { project.value(for: key, in: $0) }.map(ExactText.init),
			schema: store.keyDescriptions[project.id]?.schema)
	}

	private func configuredEnvironments() -> [String] {
		environments.filter {
			project.value(for: key, in: $0) != nil
				|| store.binding(for: key, in: $0, projectId: project.id) != nil
		}
	}

	var body: some View {
		let draft = store.keyDrafts.draft(id)
		let issue = Self.issue(for: draft, in: project)
		let saved = environments.filter { project.value(for: key, in: $0) != nil }
		let configuredCount = configuredEnvironments().count
		let cards = cardEnvironments(draft)
		let descriptions = store.keyDescriptions[project.id]
		let edits = unsavedValues(draft, cards: cards)
		let newKey = draft?.name ?? key
		let checkInput = editCheckInput(edits, newKey: newKey)
		let checks = valueChecks(edits, newKey: newKey, input: checkInput)
		let gateInput = writeGateInput(draft, descriptions: descriptions)
		let suggestionFolder = store.projectFolder(for: project)
		let suggestionRulePublic: Bool? = {
			guard case .loaded(let savedOverview, _)? = descriptions?.schema else { return nil }
			return (currentPreview?.rules ?? savedOverview).rule(for: newKey)?.isPublic
		}()
		VStack(spacing: 0) {
			ScrollView {
				VStack(alignment: .leading, spacing: 0) {
					header(draft, issue: issue, saved: saved, configuredCount: configuredCount, cards: cards)
					nameSection(draft, issue: issue, saved: saved, descriptions: descriptions)
					VaultHairline()
					valuesSection(draft, cards: cards, checks: checks)
					VaultHairline()
					storedOnThisMacSection(checks)
					suggestedConversionSection()
					VaultHairline()
					rulesSection(checks)
					descriptionSection(draft, descriptions: descriptions)
					VaultHairline()
					VaultKeyHistorySection(store: store, project: project, key: key)
				}
				.padding(.bottom, VaultMetrics.scrollEndPadding)
				.frame(maxWidth: .infinity, alignment: .leading)
			}
			// History can run past the footer; its cut line fades instead of being sliced through.
			.vaultBottomFade()
			VaultHairline()
			footer(draft, issue: issue, gateInput: gateInput)
		}
		.background(VaultEscapeResponder(onEscape: onClose))
		.task(id: checkInput) { await checkEdits(checkInput) }
		.task(id: gateInput) { await evaluateWriteGate(gateInput) }
		.task(id: project.id) {
			await store.ensurePersonalOverridePresenceLoaded(for: project.id)
		}
		.task(id: "\(project.id):\(newKey):\(suggestionFolder):\(suggestionRulePublic.map(String.init) ?? "nil")") {
			let folder = suggestionFolder
			let currentKey = newKey
			let rule: ProjectEnvSchemaOverview.Rule? = {
				guard case .loaded(let savedOverview, _)? = store.keyDescriptions[project.id]?.schema else { return nil }
				return (currentPreview?.rules ?? savedOverview).rule(for: currentKey)
			}()
			let resolved = await VaultSchemaWriteGate.runCancellableDetached(priority: .utility) {
				BrokerSuggestions.resolve(key: currentKey, inFolder: folder, schemaRule: rule)
			}
			guard !Task.isCancelled else { return }
			brokerSuggestion = resolved
		}
		.task(id: secrecyInput) {
			let input = secrecyInput
			looksSecret = await ValueSecrecyRules(overview: input.schema?.overview).anyLooksSecret(key: input.key, values: input.values.map(\.text))
		}
		.task(id: inspectedValues(draft, cards: cards).mapValues(ExactText.init)) {
			await inspectCharacters(inspectedValues(draft, cards: cards))
		}
		.task(id: "\(project.id):\(key)") {
			await refreshSidebarHelperStatus()
		}
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
			Task { await refreshSidebarHelperStatus() }
		}
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
			clearAllRevealedBrokerSecrets()
		}
		.onChange(of: store.valueAccess.hideGeneration) { _, _ in
			revealedEnvironments.removeAll()
			clearAllRevealedBrokerSecrets()
			clearBrokerSecretDrafts()
		}
		.onDisappear {
			characterInspections = [:]
			gateEvaluation = nil
			clearAllRevealedBrokerSecrets()
			clearBrokerSecretDrafts()
		}
	}

	// MARK: - Hidden characters

	/// The values to look at more closely than the stored check does: each
	/// edited one, and each revealed one whose stored value holds characters
	/// that are hard to see, which the preview shows.
	private func inspectedValues(_ draft: VaultKeyDraft?, cards: [String]) -> [String: String] {
		var values: [String: String] = [:]
		for environment in cards {
			let value = currentValue(in: environment, draft: draft)
			if !isStored(value, in: environment) || (isRevealed(environment) && storedCharacters(in: environment) != nil) {
				values[environment] = value
			}
		}
		return values
	}

	/// Whether `value` is the stored value, byte for byte, which the stored check describes.
	private func isStored(_ value: String, in environment: String) -> Bool {
		project.value(for: key, in: environment).map { ExactText($0) == ExactText(value) } ?? false
	}

	private func storedCharacters(in environment: String) -> ValueCharacters? {
		store.valueCharacters(of: key, in: environment, projectID: project.id)
	}

	/// Looks at each value once typing pauses, keeping what's already known of values that didn't change.
	private func inspectCharacters(_ values: [String: String]) async {
		characterInspections = characterInspections.filter { environment, inspection in
			values[environment].map(inspection.isOf) ?? false
		}
		let pending = values.filter { characterInspections[$0.key] == nil }
		guard !pending.isEmpty else { return }
		do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
		for (environment, value) in pending.sorted(by: { $0.key < $1.key }) {
			guard let inspection = await store.characterChecker.inspect(value), !Task.isCancelled else { return }
			characterInspections[environment] = inspection
		}
	}

	/// What the card's value, as shown now, holds that's hard to see.
	private func characters(in environment: String, draft: VaultKeyDraft?) -> (found: ValueCharacters, shown: ShownValueCharacters?)? {
		let value = currentValue(in: environment, draft: draft)
		let inspection = characterInspections[environment].flatMap { $0.isOf(value) ? $0 : nil }
		let found = isStored(value, in: environment) ? storedCharacters(in: environment) : inspection?.found
		guard let found else { return nil }
		return (found, isRevealed(environment) ? inspection?.shown : nil)
	}

	/// Applies a fix the person chose to the card's value, as an unsaved edit.
	private func fixCharacters(in environment: String, _ fix: RustSchemaEngine.CharacterFix) {
		let value = currentValue(in: environment, draft: store.keyDrafts.draft(id))
		guard let fixed = RustSchemaEngine.fixCharacters(in: value, fix), fixed != value else { return }
		edit { $0.setValue(fixed, in: environment) }
	}

	// MARK: - Checks

	/// Each card's value that differs from the saved one.
	private func unsavedValues(_ draft: VaultKeyDraft?, cards: [String]) -> [String: String] {
		var values: [String: String] = [:]
		for environment in cards where !(draft?.orphanedEnvironments.contains(environment) ?? false) {
			let value = currentValue(in: environment, draft: draft)
			if !isStored(value, in: environment) { values[environment] = value }
		}
		return values
	}

	/// The inputs of a pending value edit or rename.
	private func editCheckInput(_ edits: [String: String], newKey: String) -> EditCheckInput? {
		guard !edits.isEmpty || newKey != key,
			let effectiveSchema = store.keyDescriptions[project.id]?.schema?.overview?.effectiveSchema,
			store.valueChecks[project.id] != nil
		else { return nil }
		return EditCheckInput(
			newKey: newKey,
			values: edits.mapValues(ExactText.init),
			effectiveSchema: effectiveSchema,
			workspaceSnapshotIdentity: project.workspaceSnapshotIdentity
		)
	}

	private func valueChecks(_ edits: [String: String], newKey: String, input: EditCheckInput?) -> VaultValueCheckPresentation {
		let rules = store.keyDescriptions[project.id]?.schema?.overview
		guard let stored = store.valueChecks[project.id] else { return .none }
		guard !edits.isEmpty || newKey != key else { return VaultValueCheckPresentation(check: stored, rules: rules, project: project) }
		guard let input, let editCheck, editCheck.input == input, let preview = editCheck.preview else { return .none }
		return VaultValueCheckPresentation(check: preview.check, rules: preview.rules, project: preview.project)
	}

	private func checkEdits(_ input: EditCheckInput?) async {
		guard let input,
			let rules = store.keyDescriptions[project.id]?.schema?.overview,
			rules.effectiveSchema == input.effectiveSchema,
			project.workspaceSnapshotIdentity == input.workspaceSnapshotIdentity,
			store.valueChecks[project.id] != nil
		else {
			editCheck = nil
			return
		}
		do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
		guard !Task.isCancelled else { return }
		let edit = VaultKeyEdit(key: key, environments: project.environments, newKey: input.newKey, values: input.values.mapValues(\.text))
		let preview = await store.valueCheckWorker.preview(edit: edit, project: project, rules: rules)
		guard !Task.isCancelled,
			store.projects.first(where: { $0.id == project.id })?.workspaceSnapshotIdentity == input.workspaceSnapshotIdentity,
			store.keyDescriptions[project.id]?.schema?.overview?.effectiveSchema == input.effectiveSchema
		else { return }
		editCheck = (input, preview)
	}

	// MARK: - Sections

	/// Every inspector's header: what it shows and what acts on all of it on
	/// the first line, with closing last; the name, renamed in place with the
	/// pencil beside it; then where its values are kept.
	private func header(_ draft: VaultKeyDraft?, issue: VaultKeyEditError?, saved: [String], configuredCount: Int, cards: [String]) -> some View {
		VStack(alignment: .leading, spacing: 0) {
			HStack(spacing: 4) {
				Text("KEY").vaultSectionLabel()
				Spacer(minLength: 4)
				// A line sets deleting apart from closing, so none when there's nothing to delete.
				let deletable = deletionTargets(saved: saved)
				if !deletable.isEmpty {
					deleteControl(targets: deletable)
					Rectangle().fill(VaultPalette.divider).frame(width: 1, height: 14).padding(.horizontal, 2)
				}
				VaultRowIconButton(systemImage: "xmark", help: "Hide inspector", compact: true, action: onClose)
			}
			nameField(draft, issue: issue)
				.frame(maxWidth: .infinity, alignment: .leading)
				.padding(.top, 4)
			HStack(spacing: 5) {
				Image(systemName: "lock.fill")
					.font(.system(size: 9, weight: .semibold))
					.accessibilityHidden(true)
				Text("Encrypted · \(configuredCount == 1 ? "in 1 env" : "in \(configuredCount) envs")")
					.font(.system(size: 11.5))
					.lineLimit(1)
			}
			.foregroundStyle(VaultPalette.textTertiary)

			let activeEnv = singleEnvironment ?? store.selectedEnvironment
			if let badge = store.protectionBadge(for: key, in: activeEnv, projectId: project.id) {
				let hasStoredInActive = project.value(for: key, in: activeEnv) != nil
				let hasBindingInActive = store.binding(for: key, in: activeEnv, projectId: project.id) != nil
				if singleEnvironment != nil || hasStoredInActive || hasBindingInActive {
					HStack(spacing: 8) {
						VaultKeyProtectionBadge(kind: badge)
						if badge == .publicValue, !VaultSecretClassifier.hasPublicPrefix(key) {
							Button("Make Hidden") {
								Task { _ = await store.setKeyHidden(key, in: activeEnv, for: project) }
							}
							.buttonStyle(.plain)
							.font(.system(size: 11.5, weight: .medium))
							.foregroundStyle(VaultPalette.textSecondary)
							.disabled(store.isUpdatingProtection)
							.vaultPointingHand()
						} else if badge == .hidden, hasStoredInActive {
							Button("Make Public") {
								Task { _ = await store.setKeysPublic([key], in: activeEnv, for: project) }
							}
							.buttonStyle(.plain)
							.font(.system(size: 11.5, weight: .medium))
							.foregroundStyle(VaultPalette.textSecondary)
							.disabled(store.isUpdatingProtection)
							.vaultPointingHand()
						}
						Spacer(minLength: 0)
					}
					.padding(.top, 8)
				}
			}
		}
		.padding(.leading, 16)
		.padding(.trailing, 12)
		.padding(.top, 12)
		.padding(.bottom, 14)
	}

	/// The name, at rest as wide as it is with the pencil just after it, and
	/// across the row while it's being changed.
	private func nameField(_ draft: VaultKeyDraft?, issue: VaultKeyEditError?) -> some View {
		let name = draft?.name ?? key
		let renamed = name != key
		let focused = focus == .name
		let editing = focused || renamed || issue != nil
		let stroke = issue != nil ? VaultPalette.problemMark : (focused ? VaultPalette.focusRing : (renamed ? VaultPalette.border : .clear))
		let font = VaultTypography.tabular(16, .semibold)
		return VaultLeadingFitLayout(fits: !editing, spacing: 2) {
			ZStack(alignment: .leading) {
				// Sizes the field to the name, with room for the insertion point.
				Text(name.isEmpty ? "KEY_NAME" : name).font(font).padding(.trailing, 4).hidden().accessibilityHidden(true)
				TextField(vaultPrompt: "KEY_NAME", text: nameBinding)
					.textFieldStyle(.plain)
					.font(font)
					.foregroundStyle(VaultPalette.textPrimary)
					.autocorrectionDisabled()
					.focused($focus, equals: .name)
					.disabled(draft?.isSaveInFlight == true)
					.onSubmit(save)
					.accessibilityLabel("Key name")
			}
			.padding(.horizontal, 9)
			.frame(height: 34)
			.background(RoundedRectangle(cornerRadius: 7).fill(editing ? VaultPalette.control : .clear))
			.overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(stroke, lineWidth: focused ? 2 : (issue != nil ? 1.5 : 1)) }
			// The field's box reaches into the margin, so the name lines up with the section labels.
			.padding(.horizontal, -9)
			if !editing {
				VaultRowIconButton(systemImage: "pencil", help: "Rename key", disabled: draft?.isSaveInFlight == true, compact: true) {
					focus = .name
				}
			}
		}
	}

	@ViewBuilder
	private func revealAllControl(cards: [String]) -> some View {
		let allPublic = !cards.isEmpty && cards.allSatisfy { isPublic(in: $0) }
		let allRevealed = store.canUseLocalSecrets
			&& (allPublic || revealedKeys.contains(key) || (!cards.isEmpty && cards.allSatisfy { isPublic(in: $0) || revealedEnvironments.contains($0) }))
		if !allPublic, cards.count > 1 {
			// Named, as the page's own Reveal All is, beside the menu that sets every environment; just the eye where a narrow inspector has no room.
			let name = allRevealed ? "Hide this key in all environments" : "Reveal this key in all environments"
			ViewThatFits(in: .horizontal) {
				VaultBarButton(systemImage: allRevealed ? "eye.slash" : "eye", title: allRevealed ? "Hide" : "Reveal", borderless: true,
					disabled: !store.canUseLocalSecrets, height: 26) {
					toggleRevealAll(allRevealed)
				}
				VaultBarButton(systemImage: allRevealed ? "eye.slash" : "eye", borderless: true, disabled: !store.canUseLocalSecrets, height: 26) {
					toggleRevealAll(allRevealed)
				}
			}
			.help(name)
			.accessibilityLabel(name)
		}
	}

	/// The environments the header's trash deletes the key from: the one shown, or each that stores it.
	private func deletionTargets(saved: [String]) -> [String] {
		singleEnvironment.map { environment in saved.filter { $0 == environment } } ?? saved
	}

	@ViewBuilder
	private func deleteControl(targets: [String]) -> some View {
		if targets.count == 1, let environment = targets.first {
			VaultRowIconButton(systemImage: "trash", help: "Delete from \(VaultProject.displayName(for: environment))", destructive: true, compact: true) {
				onDelete(key, environment)
			}
		} else if targets.count > 1 {
			VaultRowIconButton(systemImage: "trash", help: "Delete from an environment", destructive: true, compact: true,
				active: choosingDeletion) { choosingDeletion.toggle() }
				.vaultMenu(isPresented: $choosingDeletion, rows: targets.map {
					VaultMenuList<String>.Row(id: $0, title: "Delete from \(VaultProject.displayName(for: $0))", destructive: true)
				}, width: 240, label: "Delete from an environment") { environment in
					onDelete(key, environment)
				}
		}
	}

	private func nameSection(
		_ draft: VaultKeyDraft?, issue: VaultKeyEditError?, saved: [String], descriptions: ProjectKeyDescriptions?
	) -> some View {
		let name = draft?.name ?? key
		let renamed = name != key
		return VStack(alignment: .leading, spacing: 6) {
			if renamed {
				HStack(spacing: 5) {
					Text(key).strikethrough()
					Image(systemName: "arrow.right").font(.system(size: 8, weight: .bold))
					Text(name).foregroundStyle(VaultPalette.textSecondary)
				}
				.font(VaultTypography.tabular(10.5))
				.foregroundStyle(VaultPalette.textFaint)
				.lineLimit(1)
				.truncationMode(.middle)
				if let scope = renameScope(saved) {
					Text(scope)
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textTertiary)
				}
				if case .success(let rules)? = descriptions?.rules, rules.keys.contains(key) {
					Text(rules.keys.contains(name)
						? "lpm.json already has a rule for \(name), so the rule for \(key) stays."
						: "Also moves its rule in lpm.json.")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textTertiary)
						.fixedSize(horizontal: false, vertical: true)
				}
			}
			if let issue {
				Text(issue.localizedDescription)
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.redText)
					.fixedSize(horizontal: false, vertical: true)
			}
		}
		.padding(.horizontal, 16)
		.padding(.bottom, renamed || issue != nil ? 14 : 0)
	}

	private func valuesSection(_ draft: VaultKeyDraft?, cards: [String], checks: VaultValueCheckPresentation) -> some View {
		let _ = preparedRequestRefreshNonce
		let visibleEnvs = singleEnvironment.map { [$0] } ?? environments
		let requestsByEnv: [String: ResolvedBrokerRequest] = visibleEnvs.reduce(into: [:]) { acc, env in
			if let req = resolvedBrokerRequest(for: env) {
				acc[env] = req
			}
		}
		let brokeredEnvs = visibleEnvs.filter { env in
			project.value(for: key, in: env) == nil
				&& draft?.values[env] == nil
				&& store.binding(for: key, in: env, projectId: project.id) != nil
		}
		let preparedMissingEnvs = visibleEnvs.filter { env in
			project.value(for: key, in: env) == nil
				&& draft?.values[env] == nil
				&& store.binding(for: key, in: env, projectId: project.id) == nil
				&& requestsByEnv[env] != nil
		}
		let addable = environments.filter { env in
			project.value(for: key, in: env) == nil
				&& draft?.values[env] == nil
				&& store.binding(for: key, in: env, projectId: project.id) == nil
				&& !preparedMissingEnvs.contains(env)
		}
		return VStack(alignment: .leading, spacing: 12) {
			HStack(spacing: 8) {
				Text(singleEnvironment == nil ? "VALUES" : "VALUE").vaultSectionLabel()
					.fixedSize()
				Spacer(minLength: 4)
				// The values' own controls, together at the trailing edge.
				HStack(spacing: 2) {
					revealAllControl(cards: cards)
					if singleEnvironment == nil, environments.count > 1 {
						sameValueMenu(draft, cards: cards)
					}
				}
			}
			let sameValues = sameValueEnvironments(draft, cards: cards)
			ForEach(cards, id: \.self) { environment in
				VStack(alignment: .leading, spacing: 6) {
					card(environment, draft: draft, cards: cards, problem: checks.reason(for: checkedKey, in: environment),
						sameAs: sameValues.others(of: environment))
					if let request = requestsByEnv[environment],
						project.value(for: key, in: environment) != nil,
						store.binding(for: key, in: environment, projectId: project.id) == nil
					{
						rawKeyPreparedBrokerStrip(environment: environment, request: request)
					} else if store.isProjectProtected(project.id),
						store.binding(for: key, in: environment, projectId: project.id) == nil,
						requestsByEnv[environment] == nil,
						store.protectionBadge(for: key, in: environment, projectId: project.id) == .hidden,
						project.value(for: key, in: environment) != nil,
						onOpenBrokerSheet != nil || onSendThroughLPM != nil
					{
						HStack {
							Button("Send Through LPM…") {
								openBrokerSheet(environment: environment)
							}
							.buttonStyle(.plain)
							.font(.system(size: 11, weight: .medium))
							.foregroundStyle(VaultPalette.accentForeground)
							.vaultPointingHand()
							Spacer(minLength: 0)
						}
					}
				}
			}
			ForEach(brokeredEnvs, id: \.self) { environment in
				if let binding = store.binding(for: key, in: environment, projectId: project.id) {
					brokeredEnvironmentCard(environment, binding: binding, request: requestsByEnv[environment])
				}
			}
			ForEach(preparedMissingEnvs, id: \.self) { environment in
				if let request = requestsByEnv[environment] {
					preparedBrokerCard(environment, request: request)
				}
			}
			addRows(addable, draft: draft, checks: checks)
		}
		.padding(.horizontal, 16)
		.padding(.vertical, 12)
	}

	private func openBrokerSheet(
		environment: String,
		existingBindingId: String? = nil,
		prefilledReplacementSecret: String? = nil,
		prefilledProposal: BrokerRequestProposal? = nil
	) {
		if let onOpenBrokerSheet {
			onOpenBrokerSheet(
				BrokerConversionTarget(
					projectId: project.id,
					environment: environment,
					key: key,
					existingBindingId: existingBindingId,
					prefilledReplacementSecret: prefilledReplacementSecret,
					prefilledProposal: prefilledProposal
				)
			)
		} else {
			onSendThroughLPM?(key, environment)
		}
	}

	private func resolvedBrokerRequest(for environment: String, fresh: Bool = false) -> ResolvedBrokerRequest? {
		let folder = store.projectFolder(for: project)
		guard !folder.isEmpty else { return nil }
		let schemaOverview = store.keyDescriptions[project.id]?.schema?.overview
		let inlineZone = preparedZoneInputs[environment]?.trimmingCharacters(in: .whitespacesAndNewlines)
		let overrideZone = (inlineZone?.isEmpty == false) ? inlineZone : nil
		return BrokerRequests.resolve(
			key: key,
			inEnvironment: environment,
			project: project,
			folder: folder,
			protection: store.protectionRecords[project.id],
			brokeredBindings: store.brokerBindings(for: project.id),
			schemaOverview: schemaOverview,
			overrideCloudflareZoneId: overrideZone,
			fresh: fresh
		)
	}

	private func brokeredEnvironmentCard(
		_ environment: String,
		binding: ProjectBindingsRecord.BindingRecord,
		request: ResolvedBrokerRequest?
	) -> some View {
		let displayName = VaultProject.displayName(for: environment)
		let isPostgres: Bool = if case .postgresql = binding.spec { true } else { false }
		let revealedSecret = revealedBrokerSecrets[binding.id]
		let isReplacing = replacingBindingIds.contains(binding.id)
		let isSavingReplace = replacingSavingBindingId == binding.id

		return VStack(alignment: .leading, spacing: 8) {
			HStack(spacing: 6) {
				VaultEnvSwatch(color: environments.firstIndex(of: environment).map(VaultPalette.environment) ?? VaultPalette.textFaint)
				Text(displayName)
					.font(.system(size: 12, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
					.lineLimit(1)
					.truncationMode(.middle)
				VaultKeyProtectionBadge(kind: .throughLPM, compact: true)
				if case .held = binding.state {
					VaultTagBadge(text: "HELD", foreground: VaultPalette.orangeTintText, background: VaultPalette.orangeTint, size: 9)
				}
				Spacer(minLength: 4)
			}
			.frame(height: 18)

			// Value box: masked by default with local-only Reveal and inline Replace.
			VStack(alignment: .leading, spacing: 6) {
				HStack(spacing: 8) {
					VStack(alignment: .leading, spacing: 3) {
						Text(isPostgres ? "Connection URL stored" : "Token stored")
							.font(.system(size: 11.5, weight: .semibold))
							.foregroundStyle(VaultPalette.textPrimary)
						if case .postgresql(let pg) = binding.spec {
							Text("\(pg.database) on \(pg.host):\(pg.port) · role: \(pg.user)")
								.font(VaultTypography.tabular(11))
								.foregroundStyle(VaultPalette.textSecondary)
								.lineLimit(2)
						}
						if let revealedSecret {
							Text(revealedSecret)
								.font(VaultTypography.tabular(11.5))
								.foregroundStyle(VaultPalette.textPrimary)
								.textSelection(.enabled)
								.lineLimit(3)
								.accessibilityIdentifier("broker-revealed-secret-\(environment)")
						} else {
							VaultValueText(text: VaultValueText.mask, masked: true, size: 11.5)
						}
					}
					Spacer(minLength: 6)
				}

				HStack(spacing: 10) {
					Button(revealedSecret == nil ? (isPostgres ? "Reveal password" : "Reveal") : (isPostgres ? "Hide password" : "Hide")) {
						toggleLocalBrokerReveal(for: binding)
					}
					.buttonStyle(.plain)
					.font(.system(size: 11, weight: .medium))
					.foregroundStyle(VaultPalette.accentForeground)
					.disabled(!store.isUnlocked || revealingBrokerBindingId == binding.id)
					.vaultPointingHand()
					.accessibilityIdentifier("broker-reveal-\(environment)")

					if !isReplacing {
						Button(isPostgres ? "Replace connection URL…" : "Replace token…") {
							clearRevealedBrokerSecret(bindingId: binding.id)
							replacingErrors[binding.id] = nil
							replacingSuccessMessage[binding.id] = nil
							replacingSecretDrafts[binding.id] = ""
							replacingBindingIds.insert(binding.id)
						}
						.buttonStyle(.plain)
						.font(.system(size: 11, weight: .medium))
						.foregroundStyle(VaultPalette.textSecondary)
						.disabled(!store.isUnlocked || isSavingReplace)
						.vaultPointingHand()
						.accessibilityIdentifier("broker-replace-\(environment)")
					}

					Spacer(minLength: 0)
				}

				if let revealErr = brokerRevealErrors[binding.id] {
					Text(revealErr)
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.redText)
						.fixedSize(horizontal: false, vertical: true)
				}

				if let successMsg = replacingSuccessMessage[binding.id] {
					Text(successMsg)
						.font(.system(size: 11, weight: .medium))
						.foregroundStyle(VaultPalette.greenTintText)
				}

				if isReplacing {
					VStack(alignment: .leading, spacing: 6) {
						SecureField(
							isPostgres ? "Paste replacement PostgreSQL URL" : "Paste replacement token",
							text: Binding(
								get: { replacingSecretDrafts[binding.id] ?? "" },
								set: { replacingSecretDrafts[binding.id] = $0; replacingErrors[binding.id] = nil }
							)
						)
						.textFieldStyle(.plain)
						.font(VaultTypography.tabular(11.5))
						.padding(.horizontal, 8)
						.frame(height: 28)
						.vaultInputBox()
						.disabled(isSavingReplace)
						.accessibilityIdentifier("broker-replace-input-\(environment)")

						if let err = replacingErrors[binding.id] {
							Text(err)
								.font(.system(size: 11))
								.foregroundStyle(VaultPalette.redText)
								.fixedSize(horizontal: false, vertical: true)
						}

						HStack(spacing: 8) {
							VaultBarButton(title: "Cancel", disabled: isSavingReplace, height: 24) {
								replacingBindingIds.remove(binding.id)
								replacingSecretDrafts.removeValue(forKey: binding.id)
								replacingErrors.removeValue(forKey: binding.id)
							}
							.accessibilityIdentifier("broker-replace-cancel-\(environment)")

							VaultBarButton(
								title: isSavingReplace ? "Saving…" : "Save",
								filled: true,
								disabled: isSavingReplace || (replacingSecretDrafts[binding.id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
								height: 24
							) {
								commitBrokerReplacement(for: binding)
							}
							.accessibilityIdentifier("broker-replace-save-\(environment)")
							Spacer(minLength: 0)
						}
					}
					.padding(.top, 4)
				}
			}
			.padding(10)
			.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.card))
			.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.border, lineWidth: 1))

			// Approved scope summary + single Change scope… link.
			HStack(alignment: .top, spacing: 6) {
				Text(BrokerRequests.compactApprovedSummary(for: binding))
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.textSecondary)
					.fixedSize(horizontal: false, vertical: true)
				Spacer(minLength: 4)
				if onOpenBrokerSheet != nil || onSendThroughLPM != nil {
					Button("Change scope…") {
						openBrokerSheet(environment: environment, existingBindingId: binding.id)
					}
					.buttonStyle(.plain)
					.font(.system(size: 11, weight: .medium))
					.foregroundStyle(VaultPalette.accentForeground)
					.fixedSize()
					.vaultPointingHand()
					.accessibilityIdentifier("broker-change-scope-\(environment)")
				}
			}

			if let request, request.status == .pendingScopeChange {
				VStack(alignment: .leading, spacing: 5) {
					Text("Pending scope change")
						.font(.system(size: 11.5, weight: .semibold))
						.foregroundStyle(VaultPalette.orangeTintText)
					if let approved = request.approvedSummary {
						Text("Approved: \(approved)")
							.font(.system(size: 11))
							.foregroundStyle(VaultPalette.textSecondary)
							.fixedSize(horizontal: false, vertical: true)
					}
					if let proposed = request.proposedSummary {
						Text("Proposed: \(proposed)")
							.font(.system(size: 11))
							.foregroundStyle(VaultPalette.textPrimary)
							.fixedSize(horizontal: false, vertical: true)
					}
					if onOpenBrokerSheet != nil || onSendThroughLPM != nil {
						Button("Review scope change…") {
							openBrokerSheet(
								environment: environment,
								existingBindingId: binding.id,
								prefilledProposal: request.proposal
							)
						}
						.buttonStyle(.plain)
						.font(.system(size: 11, weight: .semibold))
						.foregroundStyle(VaultPalette.accentForeground)
						.vaultPointingHand()
						.accessibilityIdentifier("broker-review-scope-change-\(environment)")
					}
				}
				.padding(9)
				.frame(maxWidth: .infinity, alignment: .leading)
				.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.orangeTint.opacity(0.45)))
				.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.orangeTintText.opacity(0.35), lineWidth: 1))
			} else if let request, request.status == .invalid, let diagnostic = request.diagnostic {
				Text("lpm.json request ignored (approved binding stays active): \(diagnostic)")
					.font(.system(size: 10.5))
					.foregroundStyle(VaultPalette.orangeTintText)
					.fixedSize(horizontal: false, vertical: true)
			}
		}
	}

	private func preparedBrokerCard(_ environment: String, request: ResolvedBrokerRequest) -> some View {
		let displayName = VaultProject.displayName(for: environment)
		let isSaving = preparedRequestSavingEnv == environment
		let secretText = preparedSecretDrafts[environment] ?? ""
		let isProtected = store.isProjectProtected(project.id)
		let helperBlocked = isProtected && (helperStatus == .notRegistered || helperStatus == .requiresApproval)
		let needsZone = request.missingInputs.contains("CLOUDFLARE_ZONE_ID")
		let needsTenantHost = request.missingInputs.contains("host")

		let parsedPg: ParsedPostgresCredential? = {
			guard case .postgresql = request.proposal else { return nil }
			let trimmed = secretText.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !trimmed.isEmpty else { return nil }
			return PostgresCredentialParser.parse(trimmed)
		}()
		let pgReadOnlyExpected: Bool = {
			if case .postgresql(let pg) = request.proposal { return pg.readOnlyRoleExpected }
			return false
		}()
		let pgSuperuserBlocked: Bool = {
			guard let pg = parsedPg, pgReadOnlyExpected, pg.isSuperuserRole else { return false }
			return preparedPgSuperuserOverrides[environment] != true
		}()

		let canSavePrepared: Bool = {
			guard !isSaving, store.isUnlocked, isProtected, !helperBlocked else { return false }
			guard request.status == .prepared, let proposal = request.proposal else { return false }
			let trimmed = secretText.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !trimmed.isEmpty else { return false }
			switch proposal {
			case .http:
				return true
			case .postgresql:
				guard let pg = parsedPg, pg.ambiguousCharacters.isEmpty else { return false }
				return !pgSuperuserBlocked
			}
		}()

		return VStack(alignment: .leading, spacing: 8) {
			HStack(spacing: 6) {
				VaultEnvSwatch(color: environments.firstIndex(of: environment).map(VaultPalette.environment) ?? VaultPalette.textFaint)
				Text(displayName)
					.font(.system(size: 12, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
					.lineLimit(1)
					.truncationMode(.middle)
				VaultTagBadge(text: "PREPARED", foreground: VaultPalette.accentForeground, background: VaultPalette.accent.opacity(0.12), size: 9)
				Spacer(minLength: 4)
			}
			.frame(height: 18)

			if request.status == .invalid {
				VStack(alignment: .leading, spacing: 6) {
					Text(request.diagnostic ?? "Invalid broker request in lpm.json.")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.redText)
						.fixedSize(horizontal: false, vertical: true)
					Button("Add ordinary value") {
						add(environment)
					}
					.buttonStyle(.plain)
					.font(.system(size: 11, weight: .medium))
					.foregroundStyle(VaultPalette.accentForeground)
					.vaultPointingHand()
				}
				.padding(10)
				.frame(maxWidth: .infinity, alignment: .leading)
				.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.card))
				.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.border, lineWidth: 1))
			} else {
				VStack(alignment: .leading, spacing: 8) {
					if needsZone {
						VStack(alignment: .leading, spacing: 4) {
							TextField(
								"Enter 32-character Cloudflare Zone ID",
								text: Binding(
									get: { preparedZoneInputs[environment] ?? "" },
									set: { preparedZoneInputs[environment] = $0; preparedRequestErrors[environment] = nil }
								)
							)
							.textFieldStyle(.plain)
							.font(VaultTypography.tabular(11.5))
							.padding(.horizontal, 8)
							.frame(height: 28)
							.vaultInputBox()
							.accessibilityIdentifier("prepared-zone-input-\(environment)")
							Text("Enter a valid 32-character Cloudflare Zone ID to review scope.")
								.font(.system(size: 10.5))
								.foregroundStyle(VaultPalette.textTertiary)
						}
					}

					if needsTenantHost {
						Text(request.diagnostic ?? "Set your project hostname in Change scope… before saving.")
							.font(.system(size: 11))
							.foregroundStyle(VaultPalette.orangeTintText)
							.fixedSize(horizontal: false, vertical: true)
					}

					let prompt = request.proposal?.secretInputPrompt ?? "Paste credential value"
					SecureField(
						prompt,
						text: Binding(
							get: { preparedSecretDrafts[environment] ?? "" },
							set: { nextValue in
								preparedSecretDrafts[environment] = nextValue
								preparedRequestErrors[environment] = nil
								if case .postgresql = request.proposal {
									let parsed = PostgresCredentialParser.parse(nextValue.trimmingCharacters(in: .whitespacesAndNewlines))
									let nextTarget = parsed.map { "\($0.host.lowercased()):\($0.port)/\($0.database):\($0.username)" } ?? ""
									if preparedPgLastTargets[environment] != nextTarget {
										preparedPgLastTargets[environment] = nextTarget
										preparedPgSuperuserOverrides[environment] = false
									}
								}
							}
						)
					)
					.textFieldStyle(.plain)
					.font(VaultTypography.tabular(11.5))
					.padding(.horizontal, 8)
					.frame(height: 30)
					.vaultInputBox()
					.disabled(isSaving)
					.accessibilityIdentifier("prepared-broker-secret-\(environment)")

					if case .postgresql = request.proposal,
						!secretText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
					{
						if let pg = parsedPg {
							Text("\(pg.database) on \(pg.host):\(pg.port) · role: \(pg.username)")
								.font(VaultTypography.tabular(11))
								.foregroundStyle(VaultPalette.textSecondary)
							if pg.isSuperuserRole && pgReadOnlyExpected {
								VStack(alignment: .leading, spacing: 4) {
									Text("Role \(pg.username) looks like a superuser role rather than a read-only role.")
										.font(.system(size: 11))
										.foregroundStyle(VaultPalette.orangeTintText)
										.fixedSize(horizontal: false, vertical: true)
									Toggle(
										"Proceed with \(pg.username) anyway",
										isOn: Binding(
											get: { preparedPgSuperuserOverrides[environment] == true },
											set: { preparedPgSuperuserOverrides[environment] = $0 }
										)
									)
									.toggleStyle(.checkbox)
									.font(.system(size: 11.5))
								}
							}
						} else {
							Text("Enter a valid PostgreSQL connection URL (postgresql://user:pass@host:5432/db).")
								.font(.system(size: 11))
								.foregroundStyle(VaultPalette.redText)
								.fixedSize(horizontal: false, vertical: true)
						}
					}

					// Compact scope summary + Change scope…
					let displayedSummary: String = {
						if case .postgresql = request.proposal, let pg = parsedPg, pg.isSuperuserRole {
							let envLabel = BrokerTaskCatalog.reviewEnvironmentLabel(for: environment)
							if preparedPgSuperuserOverrides[environment] == true {
								return "Through LPM · \(envLabel) · Connect with superuser role (override) · \(pg.database) on \(pg.host):\(pg.port) (role: \(pg.username))."
							}
							if pgReadOnlyExpected {
								return "Through LPM · \(envLabel) · Superuser role (\(pg.username)) requires confirmation before saving."
							}
						}
						return request.compactSummary
					}()
					HStack(alignment: .top, spacing: 6) {
						VStack(alignment: .leading, spacing: 2) {
							Text(displayedSummary)
								.font(.system(size: 11))
								.foregroundStyle(VaultPalette.textSecondary)
								.fixedSize(horizontal: false, vertical: true)
							if let reason = request.reason {
								Text(reason)
									.font(.system(size: 10.5))
									.foregroundStyle(VaultPalette.textTertiary)
									.fixedSize(horizontal: false, vertical: true)
							}
						}
						Spacer(minLength: 4)
						if onOpenBrokerSheet != nil || onSendThroughLPM != nil {
							Button("Change scope…") {
								openBrokerSheet(
									environment: environment,
									prefilledProposal: request.proposal
								)
							}
							.buttonStyle(.plain)
							.font(.system(size: 11, weight: .medium))
							.foregroundStyle(VaultPalette.accentForeground)
							.fixedSize()
							.vaultPointingHand()
							.accessibilityIdentifier("prepared-change-scope-\(environment)")
						}
					}

					// Inline setup blockers right where they block Save (retaining pasted credential draft).
					if !isProtected {
						HStack(spacing: 8) {
							Text("Turn on secret hiding to save Through LPM.")
								.font(.system(size: 11))
								.foregroundStyle(VaultPalette.textSecondary)
								.fixedSize(horizontal: false, vertical: true)
							Spacer(minLength: 4)
							VaultBarButton(
								title: store.isUpdatingProtection ? "Turning On…" : "Turn On Secret Hiding",
								disabled: store.isUpdatingProtection,
								height: 24
							) {
								Task { _ = await store.setProjectHidingEnabled(true, for: project) }
							}
							.accessibilityIdentifier("prepared-enable-hiding-\(environment)")
						}
						.padding(8)
						.background(RoundedRectangle(cornerRadius: 6).fill(VaultPalette.accent.opacity(0.08)))
					} else if helperBlocked {
						VStack(alignment: .leading, spacing: 6) {
							HStack(spacing: 8) {
								Text(helperStatus == .requiresApproval
									? "Allow LPM Vault Agent in Login Items to finish saving."
									: "Enable the background helper to save Through LPM.")
									.font(.system(size: 11))
									.foregroundStyle(VaultPalette.textSecondary)
									.fixedSize(horizontal: false, vertical: true)
								Spacer(minLength: 4)
								if helperStatus == .requiresApproval {
									VaultBarButton(title: "Open Login Items", height: 24) {
										agentRegistration.openLoginItemsSettings()
									}
									VaultBarButton(title: "Check Again", height: 24) {
										Task { await refreshSidebarHelperStatus() }
									}
								} else {
									VaultBarButton(
										title: isEnablingHelper ? "Enabling…" : "Enable Helper",
										disabled: isEnablingHelper,
										height: 24
									) {
										enableSidebarHelperInline()
									}
									.accessibilityIdentifier("prepared-enable-helper-\(environment)")
								}
							}
							if let helperError {
								Text(helperError)
									.font(.system(size: 10.5))
									.foregroundStyle(VaultPalette.redText)
							}
						}
						.padding(8)
						.background(RoundedRectangle(cornerRadius: 6).fill(VaultPalette.orangeTint.opacity(0.4)))
					}

					if let err = preparedRequestErrors[environment] {
						Text(err)
							.font(.system(size: 11))
							.foregroundStyle(VaultPalette.redText)
							.fixedSize(horizontal: false, vertical: true)
					}

					HStack(spacing: 8) {
						if !secretText.isEmpty {
							VaultBarButton(title: "Cancel", disabled: isSaving, height: 24) {
								preparedSecretDrafts.removeValue(forKey: environment)
								preparedPgSuperuserOverrides.removeValue(forKey: environment)
								preparedPgLastTargets.removeValue(forKey: environment)
								preparedRequestErrors.removeValue(forKey: environment)
							}
						}
						VaultBarButton(
							title: isSaving ? "Saving…" : "Save",
							filled: true,
							disabled: !canSavePrepared,
							height: 24
						) {
							savePreparedBrokerRequest(
								environment: environment,
								reviewedRequest: request,
								secretValue: secretText
							)
						}
						.accessibilityIdentifier("prepared-broker-save-\(environment)")
						Spacer(minLength: 0)
					}
				}
				.padding(10)
				.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.card))
				.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.border, lineWidth: 1))
			}
		}
	}

	private func rawKeyPreparedBrokerStrip(environment: String, request: ResolvedBrokerRequest) -> some View {
		let isSaving = preparedRequestSavingEnv == environment
		let isProtected = store.isProjectProtected(project.id)
		let helperBlocked = isProtected && (helperStatus == .notRegistered || helperStatus == .requiresApproval)
		let rawValue = project.value(for: key, in: environment) ?? ""

		return VStack(alignment: .leading, spacing: 6) {
			HStack(alignment: .top, spacing: 6) {
				Text(request.compactSummary)
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.textSecondary)
					.fixedSize(horizontal: false, vertical: true)
				Spacer(minLength: 4)
				if onOpenBrokerSheet != nil || onSendThroughLPM != nil {
					Button("Change scope…") {
						openBrokerSheet(environment: environment, prefilledProposal: request.proposal)
					}
					.buttonStyle(.plain)
					.font(.system(size: 11, weight: .medium))
					.foregroundStyle(VaultPalette.accentForeground)
					.fixedSize()
					.vaultPointingHand()
				}
			}

			if let err = preparedRequestErrors[environment] {
				Text(err)
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.redText)
					.fixedSize(horizontal: false, vertical: true)
			}

			if !isProtected {
				VaultBarButton(
					title: store.isUpdatingProtection ? "Turning On…" : "Turn On Secret Hiding",
					disabled: store.isUpdatingProtection,
					height: 24
				) {
					Task { _ = await store.setProjectHidingEnabled(true, for: project) }
				}
			} else if helperBlocked {
				VaultBarButton(
					title: isEnablingHelper ? "Enabling…" : "Enable Helper",
					disabled: isEnablingHelper,
					height: 24
				) {
					enableSidebarHelperInline()
				}
			} else if request.status == .prepared {
				VaultBarButton(
					title: isSaving ? "Enabling…" : "Enable Through LPM",
					filled: true,
					disabled: isSaving || rawValue.isEmpty,
					height: 24
				) {
					savePreparedBrokerRequest(
						environment: environment,
						reviewedRequest: request,
						secretValue: rawValue
					)
				}
				.accessibilityIdentifier("prepared-enable-through-lpm-\(environment)")
			}
		}
		.padding(9)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.accent.opacity(0.06)))
		.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.border, lineWidth: 1))
	}

	private func refreshSidebarHelperStatus() async {
		let current = await BlockingWork.run { agentRegistration.status }
		guard !Task.isCancelled else { return }
		helperStatus = current
	}

	private func enableSidebarHelperInline() {
		guard !isEnablingHelper else { return }
		isEnablingHelper = true
		helperError = nil
		Task {
			defer { isEnablingHelper = false }
			do {
				let updated = try await BlockingWork.run {
					try agentRegistration.registerIfNeeded()
				}
				guard !Task.isCancelled else { return }
				helperStatus = updated
				if updated == .enabled {
					await store.refreshAgentState(suppressUnavailableError: true)
				}
			} catch {
				guard !Task.isCancelled else { return }
				helperError = error.localizedDescription
			}
		}
	}

	private func toggleLocalBrokerReveal(for binding: ProjectBindingsRecord.BindingRecord) {
		if revealedBrokerSecrets[binding.id] != nil {
			clearRevealedBrokerSecret(bindingId: binding.id)
			return
		}
		guard store.isUnlocked, revealingBrokerBindingId == nil else { return }
		revealingBrokerBindingId = binding.id
		brokerRevealErrors.removeValue(forKey: binding.id)
		Task {
			defer { revealingBrokerBindingId = nil }
			switch await store.revealBrokeredCredential(vaultId: project.id, bindingId: binding.id) {
			case .success(let secretBytes):
				guard store.isUnlocked else { return }
				let text = secretBytes.withUnsafeBytes { raw in
					String(decoding: raw, as: UTF8.self)
				}
				revealedBrokerSecrets[binding.id] = text
				brokerRevealTimers[binding.id]?.cancel()
				brokerRevealTimers[binding.id] = Task {
					try? await Task.sleep(for: .seconds(30))
					guard !Task.isCancelled else { return }
					await MainActor.run {
						clearRevealedBrokerSecret(bindingId: binding.id)
					}
				}
			case .failure(let err):
				brokerRevealErrors[binding.id] = err.localizedDescription
			}
		}
	}

	private func clearRevealedBrokerSecret(bindingId: String) {
		brokerRevealTimers[bindingId]?.cancel()
		brokerRevealTimers.removeValue(forKey: bindingId)
		revealedBrokerSecrets.removeValue(forKey: bindingId)
	}

	private func clearAllRevealedBrokerSecrets() {
		for task in brokerRevealTimers.values { task.cancel() }
		brokerRevealTimers.removeAll()
		revealedBrokerSecrets.removeAll()
	}

	private func clearBrokerSecretDrafts() {
		preparedSecretDrafts.removeAll()
		preparedPgSuperuserOverrides.removeAll()
		preparedPgLastTargets.removeAll()
		replacingBindingIds.removeAll()
		replacingSecretDrafts.removeAll()
		replacingErrors.removeAll()
	}

	private func commitBrokerReplacement(for binding: ProjectBindingsRecord.BindingRecord) {
		guard replacingSavingBindingId == nil else { return }
		let raw = (replacingSecretDrafts[binding.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
		guard !raw.isEmpty else {
			replacingErrors[binding.id] = "Enter a replacement credential before saving."
			return
		}
		replacingErrors.removeValue(forKey: binding.id)
		replacingSuccessMessage.removeValue(forKey: binding.id)

		if case .postgresql(let existingPg) = binding.spec {
			guard let parsed = PostgresCredentialParser.parse(raw) else {
				replacingErrors[binding.id] = "Enter a valid PostgreSQL connection URL (postgresql://user:pass@host:5432/db)."
				return
			}
			let sameTarget = parsed.host.lowercased() == existingPg.host.lowercased()
				&& parsed.port == existingPg.port
				&& parsed.database == existingPg.database
				&& parsed.username == existingPg.user
			if !sameTarget {
				// Destination, database, or role changed: require explicit scope review before committing.
				openBrokerSheet(
					environment: binding.environment,
					existingBindingId: binding.id,
					prefilledReplacementSecret: raw
				)
				return
			}
			replacingSavingBindingId = binding.id
			let secret = Self.brokerSecretBytes(from: parsed.password)
			Task {
				defer { replacingSavingBindingId = nil }
				switch await store.replaceBrokeredCredential(
					vaultId: project.id,
					bindingId: binding.id,
					newSecret: secret,
					updatedBinding: nil
				) {
				case .success:
					replacingBindingIds.remove(binding.id)
					replacingSecretDrafts.removeValue(forKey: binding.id)
					replacingSuccessMessage[binding.id] = "Password replaced."
				case .failure(let err):
					replacingErrors[binding.id] = err.localizedDescription
				}
			}
			return
		}

		// HTTP credential swap preserves the approved hosts, placement, and path policy.
		replacingSavingBindingId = binding.id
		let secret = Self.brokerSecretBytes(from: raw)
		Task {
			defer { replacingSavingBindingId = nil }
			switch await store.replaceBrokeredCredential(
				vaultId: project.id,
				bindingId: binding.id,
				newSecret: secret,
				updatedBinding: nil
			) {
			case .success:
				replacingBindingIds.remove(binding.id)
				replacingSecretDrafts.removeValue(forKey: binding.id)
				replacingSuccessMessage[binding.id] = "Token replaced."
			case .failure(let err):
				replacingErrors[binding.id] = err.localizedDescription
			}
		}
	}

	private func savePreparedBrokerRequest(
		environment: String,
		reviewedRequest: ResolvedBrokerRequest,
		secretValue: String
	) {
		guard preparedRequestSavingEnv == nil else { return }
		let trimmed = secretValue.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else {
			preparedRequestErrors[environment] = "Paste a credential value before saving."
			return
		}
		preparedRequestErrors.removeValue(forKey: environment)

		// Recheck lpm.json and public inputs fresh at Save time so a repo edit
		// while the sidebar was open can never silently approve a changed scope.
		guard let fresh = resolvedBrokerRequest(for: environment, fresh: true),
			fresh.status == .prepared,
			fresh.scopeFingerprint == reviewedRequest.scopeFingerprint,
			let proposal = fresh.proposal
		else {
			preparedRequestRefreshNonce &+= 1
			preparedRequestErrors[environment] = "lpm.json or public scope inputs changed while this panel was open. Review the updated scope and click Save again."
			return
		}

		let bindingId = UUID().uuidString.lowercased()
		let bindingRecord: ProjectBindingsRecord.BindingRecord
		let secretBytes: SecretBytes
		var purgeValues: [SecretBytes] = []

		switch proposal {
		case .http(let httpProposal):
			bindingRecord = httpProposal.makeBindingRecord(
				id: bindingId,
				key: key,
				environment: environment,
				rawSecretForPlaceholder: trimmed,
				useMacTrustedCertificates: store.settings.useMacTrustedCertificates
			)
			secretBytes = Self.brokerSecretBytes(from: trimmed)
			purgeValues.append(Self.brokerSecretBytes(from: trimmed))

		case .postgresql(let pgProposal):
			guard let pg = PostgresCredentialParser.parse(trimmed) else {
				preparedRequestErrors[environment] = "Enter a valid PostgreSQL connection URL (postgresql://user:pass@host:5432/db)."
				return
			}
			guard pg.ambiguousCharacters.isEmpty else {
				preparedRequestErrors[environment] = "Hostname contains ambiguous characters. Use Change scope… to confirm it."
				return
			}
			if pgProposal.readOnlyRoleExpected, pg.isSuperuserRole, preparedPgSuperuserOverrides[environment] != true {
				preparedRequestErrors[environment] = "Confirm superuser role override or use a read-only role."
				return
			}
			let syntax: ProjectBindingsRecord.PgUrlSyntax = switch pg.rawForm {
			case .uri: .uri
			case .keywordValue: .keywordValue
			case .jdbc: .jdbc
			}
			let pgSpec = ProjectBindingsRecord.PostgresqlBinding(
				host: pg.host,
				port: pg.port,
				database: pg.database,
				user: pg.username,
				provider: pg.provider,
				mode: pg.connectionMode,
				urlSyntax: syntax,
				keptParams: pg.keptParameters,
				upstreamAuth: pg.upstreamAuth,
				requireChannelBinding: pg.requireChannelBinding,
				requireAuth: pg.requireAuth,
				plaintextLoopback: pg.plaintextLoopback,
				trust: pg.trustPreset,
				routingOptions: pg.routingOptions,
				discreteKeys: nil
			)
			bindingRecord = ProjectBindingsRecord.BindingRecord(
				id: bindingId,
				generation: 1,
				environment: environment,
				key: key,
				label: pg.targetLabel,
				hiddenForm: pg.hiddenDisplayForm,
				placeholderShape: "postgresql-stand-in",
				credentialGroup: pg.credentialGroupKey,
				state: .active,
				policy: .init(),
				spec: .postgresql(pgSpec)
			)
			secretBytes = Self.brokerSecretBytes(from: pg.password)
			purgeValues.append(Self.brokerSecretBytes(from: pg.password))
		}

		let request = VaultBrokerConversionRequest(
			vaultId: project.id,
			projectLabel: project.name,
			bindings: [bindingRecord],
			secrets: [.init(bindingId: bindingId, secret: secretBytes)],
			aliasKeysByEnvironment: [:],
			purgeValues: purgeValues,
			home: store.lpmHome
		)

		preparedRequestSavingEnv = environment
		Task {
			defer { preparedRequestSavingEnv = nil }
			switch await store.convertToBrokered(request) {
			case .success:
				preparedSecretDrafts.removeValue(forKey: environment)
				preparedPgSuperuserOverrides.removeValue(forKey: environment)
				preparedPgLastTargets.removeValue(forKey: environment)
				preparedRequestErrors.removeValue(forKey: environment)
			case .failure(let err):
				preparedRequestErrors[environment] = err.localizedDescription
			}
		}
	}

	private static func brokerSecretBytes(from string: String) -> SecretBytes {
		let utf8 = Array(string.utf8)
		return SecretBytes(count: utf8.count) { buf in
			utf8.withUnsafeBytes { src in
				guard let dstBase = buf.baseAddress, let srcBase = src.baseAddress, !utf8.isEmpty else { return }
				dstBase.copyMemory(from: srcBase, byteCount: utf8.count)
			}
		}
	}

	private func sameValueMenu(_ draft: VaultKeyDraft?, cards: [String]) -> some View {
		let sources = cards.filter { environments.contains($0) && !currentValue(in: $0, draft: draft).isEmpty }
		let rows = sources.map { VaultMenuList<String>.Row(id: $0, title: "Use the \(VaultProject.displayName(for: $0)) value") }
		return VaultBarMenu(accessibilityLabel: "Set All Environments", borderless: true, height: 24, menuWidth: 260, rows: rows) { source in
			let value = currentValue(in: source, draft: draft)
			edit { $0.setValue(value, in: environments) }
		} label: {
			// Short beside Reveal; its menu and its name for VoiceOver say what it sets.
			Text("Set All")
				.font(.system(size: 12, weight: .medium))
				.foregroundStyle(sources.isEmpty ? VaultPalette.textFaint : VaultPalette.textSecondary)
		}
		.disabled(sources.isEmpty || draft?.isSaveInFlight == true)
		.help("Give every environment the value of one of them")
	}

	/// For each environment, the others whose value of a secret-looking key
	/// is exactly the same: what each card shows, and what the environments
	/// without a card store.
	private func sameValueEnvironments(_ draft: VaultKeyDraft?, cards: [String]) -> SameValueEnvironments {
		guard looksSecret else { return .none }
		let shown = Set(cards)
		var values: [String: String] = [:]
		for environment in environments {
			if draft?.orphanedEnvironments.contains(environment) == true { continue }
			values[environment] = shown.contains(environment)
				? currentValue(in: environment, draft: draft) : project.value(for: key, in: environment)
		}
		return SameValueEnvironments(values, order: environments)
	}

	private func card(
		_ environment: String, draft: VaultKeyDraft?, cards: [String], problem: String?, sameAs: [String]
	) -> some View {
		let entry = draft?.values[environment]
		let isAddition = draft?.additions.contains(environment) == true
		let isOrphan = draft?.orphanedEnvironments.contains(environment) == true
		let hasConflict = entry?.hasExternalConflict == true
		let isChanged = !isAddition && !isOrphan && entry?.isDirty == true
		let isSaving = draft?.isSaveInFlight == true
		let revealed = isRevealed(environment)
		let displayName = VaultProject.displayName(for: environment)
		return VStack(alignment: .leading, spacing: 6) {
			HStack(spacing: 6) {
				VaultEnvSwatch(color: environments.firstIndex(of: environment).map(VaultPalette.environment) ?? VaultPalette.textFaint)
				Text(displayName)
					.font(.system(size: 12, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
					.lineLimit(1)
					.truncationMode(.middle)
				if isOrphan {
					VaultTagBadge(text: "DELETED", foreground: VaultPalette.redText, background: VaultPalette.redTint, size: 9)
				} else if isAddition {
					VaultTagBadge(text: "NEW", foreground: VaultPalette.greenTintText, background: VaultPalette.greenTint, size: 9)
				} else if isChanged {
					VaultTagBadge(text: "CHANGED", foreground: VaultPalette.orangeTintText, background: VaultPalette.orangeTint, size: 9)
				}
				Spacer(minLength: 4)
				if copiedEnvironment == environment {
					Label("Copied", systemImage: "checkmark")
						.font(.system(size: 11, weight: .medium))
						.foregroundStyle(VaultPalette.greenTintText)
				}
			}
			.frame(height: 18)

			VaultHoverRow { hovering in
				HStack(spacing: 0) {
					valueField(environment, revealed: revealed, disabled: isSaving)
					VaultRowIconButton(systemImage: revealed ? "eye.slash" : "eye", help: "\(revealed ? "Hide" : "Reveal") the \(displayName) value") {
						toggleReveal(environment, cards: cards)
					}
					.disabled(!store.canUseLocalSecrets)
					.opacity(store.canUseLocalSecrets ? 1 : 0.45)
					.hidden(isPublic(in: environment))
					valueControls(
						environment,
						canGenerate: store.canUseLocalSecrets && !isSaving && !hasConflict && !isOrphan,
						search: project.value(for: key, in: environment)?.isEmpty == false
							? (store.canUseLocalSecrets && isStored(currentValue(in: environment, draft: draft), in: environment)) : nil,
						menuShowing: moreMenuEnvironment == environment || generatingEnvironment == environment
					)
				}
				.padding(.leading, 10)
				.padding(.trailing, 3)
				.frame(minHeight: 34)
				.vaultInputField(focused: focusedValue == environment, invalid: hasConflict || isOrphan || problem != nil)
				.help(problem ?? "")
			}

			if let characters = characters(in: environment, draft: draft) {
				VaultValueCharacterWarning(
					found: characters.found,
					subject: "the value in \(displayName)",
					shown: characters.shown,
					onRemoveHiddenCharacters: { fixCharacters(in: environment, .removeHiddenCharacters) },
					onTrimEnds: { fixCharacters(in: environment, .trimEnds) },
					disabled: isSaving || hasConflict || isOrphan || !store.canUseLocalSecrets || !store.canEditValues(of: project.id)
				)
			}

			if !sameAs.isEmpty, !isOrphan {
				sameValueNote(environment, as: sameAs, draft: draft, disabled: isSaving || hasConflict || !store.canEditValues(of: project.id))
			}

			if hasConflict {
				cardMessage("Changed outside the editor.") {
					cardAction("Use latest") { edit { $0.revert(environment) } }
					cardAction("Keep mine") { edit { $0.keepEdit(in: environment) } }
				}
			} else if isOrphan {
				let environmentExists = project.environments[environment] != nil
				cardMessage(environmentExists ? "Deleted outside the editor." : "\(displayName) was deleted outside the editor.") {
					if environmentExists {
						cardAction("Add again") { edit { $0.readd(environment, environments: project.environments) } }
					}
					cardAction("Discard") { edit { $0.revert(environment) } }
				}
			}
		}
	}

	@ViewBuilder
	private func valueField(_ environment: String, revealed: Bool, disabled: Bool) -> some View {
		let conceals = !revealed && focusedValue != environment && !valueBinding(environment).wrappedValue.isEmpty
		VaultValueField(
			text: valueBinding(environment),
			isFocused: Binding(
				get: { focusedValue == environment },
				set: { focused in
					if focused { focusedValue = environment } else if focusedValue == environment { focusedValue = nil }
				}
			),
			label: "Value in \(VaultProject.displayName(for: environment))",
			placeholder: "Empty",
			isSecure: !revealed,
			// Hidden values show as dots, which need no code font; the system font's are lighter.
			font: revealed ? VaultTypography.codeNSFont(11.5) : .systemFont(ofSize: 11),
			maxLines: revealed ? 4 : 1,
			isEnabled: !disabled,
			concealsDots: conceals,
			onSubmit: save,
			onCopySelection: { selection, copied in
				onCopy(VaultValueCopy(projectID: project.id, key: key, environment: environment, format: .value,
					selection: selection, onCopied: copied))
			}
		)
		.id(revealed)
		.overlay(alignment: .leading) {
			if conceals {
				VaultValueText(text: VaultValueText.mask, masked: true, size: 12)
					.allowsHitTesting(false)
			}
		}
		.padding(.vertical, 8)
		.padding(.trailing, 8)
		.frame(maxWidth: .infinity, alignment: .leading)
	}

	/// Copy, and a More menu with the other formats, the generator and the value
	/// search, so a field holds three controls. `search` says whether the value
	/// search can run, or is nil when there's no stored value to look for.
	/// Each of the menu's actions is also the More button's own accessibility
	/// action, which VoiceOver's Actions rotor runs without opening the menu.
	/// What the value's More menu can do.
	private enum ValueAction: Hashable {
		case copy(VaultCopyFormat)
		case generate
		case find
	}

	/// The value's own controls, always shown so the field's end never looks empty:
	/// copy, and a More menu of the other ways to copy it and what else it can do.
	private func valueControls(_ environment: String, canGenerate: Bool, search: Bool?, menuShowing: Bool) -> some View {
		let displayName = VaultProject.displayName(for: environment)
		let canCopy = store.canUseLocalSecrets
		return HStack(spacing: 0) {
			VaultRowIconButton(systemImage: "doc.on.doc", help: "Copy \(displayName) value", quiet: true) {
				copy(environment, as: .value)
			}
			.disabled(!canCopy)
			.opacity(canCopy ? 1 : 0.45)
			VaultRowIconButton(systemImage: "ellipsis", help: "More for the \(displayName) value", active: menuShowing, quiet: true) {
				moreMenuEnvironment = moreMenuEnvironment == environment ? nil : environment
			}
			.vaultPopover(isPresented: Binding(
				get: { moreMenuEnvironment == environment },
				set: { if !$0, moreMenuEnvironment == environment { moreMenuEnvironment = nil } }
			), arrowEdge: .bottom) {
				VaultMenuList(rows: valueActionRows(canCopy: canCopy, canGenerate: canGenerate, search: search), width: 240,
					label: "More for the \(displayName) value") { action in
					moreMenuEnvironment = nil
					switch action {
					case .copy(let format): copy(environment, as: format)
					case .generate: generatingEnvironment = environment
					case .find: onFindValue(key, environment)
					}
				}
			}
			.accessibilityActions {
				if canCopy {
					ForEach(VaultCopyFormat.allCases) { format in
						Button("\(format.title) of \(displayName)") { copy(environment, as: format) }
					}
				}
				if generatingEnvironment == environment {
					Button("Close the value generator for \(displayName)") { generatingEnvironment = nil }
				} else if canGenerate {
					Button("Generate a value for \(displayName)") { generatingEnvironment = environment }
				}
				if search == true {
					Button("Find where the \(displayName) value is used") { onFindValue(key, environment) }
				}
			}
			.vaultPopover(isPresented: Binding(
				get: { generatingEnvironment == environment },
				set: { if !$0, generatingEnvironment == environment { generatingEnvironment = nil } }
			), arrowEdge: .trailing) {
				SecretGeneratorPanel(kind: $generatorKind, length: $generatorLength) {
					guard canGenerate else { return }
					let generated = SecretValueGenerator.generate(generatorKind, length: generatorLength)
					edit { $0.setValue(generated, in: environment) }
				}
				.disabled(!canGenerate)
			}
			.onChange(of: canGenerate) { _, available in
				if !available, generatingEnvironment == environment { generatingEnvironment = nil }
			}
		}
	}

	private func valueActionRows(canCopy: Bool, canGenerate: Bool, search: Bool?) -> [VaultMenuList<ValueAction>.Row] {
		var rows = VaultCopyFormat.allCases.enumerated().map { index, format in
			VaultMenuList<ValueAction>.Row(id: .copy(format), title: format.shortTitle, detail: format.includesValue ? nil : "name only",
				isEnabled: canCopy, section: index == 0 ? "COPY AS" : nil, code: format != .value)
		}
		rows.append(.init(id: .generate, title: "Generate Value…", isEnabled: canGenerate, separated: true))
		if let search {
			rows.append(.init(id: .find, title: "Find Where This Value Is Used", detail: search ? nil : "save it first", isEnabled: search))
		}
		return rows
	}

	@ViewBuilder
	private func addRows(_ addable: [String], draft: VaultKeyDraft?, checks: VaultValueCheckPresentation) -> some View {
		let isSaving = draft?.isSaveInFlight == true
		let canEdit = store.canEditValues(of: project.id)
		if let singleEnvironment {
			if addable.contains(singleEnvironment) {
				addRow("Add to \(VaultProject.displayName(for: singleEnvironment))", note: addNote(singleEnvironment, checks: checks), disabled: isSaving || !canEdit) { add(singleEnvironment) }
			}
			if let other = addable.first(where: { $0 != singleEnvironment }) {
				addRow("Add to another environment", disabled: !canEdit) { onAddElsewhere(key, other) }
			}
		} else {
			ForEach(addable, id: \.self) { environment in
				addRow("Add to \(VaultProject.displayName(for: environment))", note: addNote(environment, checks: checks), disabled: isSaving || !canEdit) { add(environment) }
			}
		}
	}

	/// What the environment uses without a value: nothing a rule accepts, or a default.
	private func addNote(_ environment: String, checks: VaultValueCheckPresentation) -> (text: String, isProblem: Bool)? {
		if checks.isRequiredAndUnset(checkedKey, in: environment) { return ("Required", true) }
		if let value = checks.defaultValue(of: checkedKey, in: environment) { return ("uses the default \(value)", false) }
		return nil
	}

	private func addRow(_ title: String, note: (text: String, isProblem: Bool)? = nil, disabled: Bool, action: @escaping () -> Void) -> some View {
		HStack(spacing: 6) {
			Button(action: action) {
				Label(title, systemImage: "plus")
					.font(.system(size: 11.5, weight: .medium))
					.foregroundStyle(disabled ? VaultPalette.textFaint : VaultPalette.accentForeground)
					.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			.disabled(disabled)
			.vaultPointingHand(enabled: !disabled)
			if let note {
				Text("· \(note.text)")
					.font(.system(size: 11.5, weight: note.isProblem ? .semibold : .regular))
					.foregroundStyle(note.isProblem ? VaultPalette.redText : VaultPalette.textTertiary)
					.lineLimit(1)
					.truncationMode(.middle)
			}
		}
	}

	/// A secret-looking value another environment holds too: where else it's
	/// used, and a new value for this environment, unless it's an address,
	/// such as a database URL, whose password is what to change.
	private func sameValueNote(_ environment: String, as others: [String], draft: VaultKeyDraft?, disabled: Bool) -> some View {
		let text = ValueSearchWording.sameValue(as: others)
		let value = currentValue(in: environment, draft: draft)
		let isSaved = isStored(value, in: environment)
		let displayName = VaultProject.displayName(for: environment)
		return VStack(alignment: .leading, spacing: 4) {
			HStack(alignment: .firstTextBaseline, spacing: 5) {
				Image(systemName: "exclamationmark.triangle")
					.font(.system(size: 10, weight: .semibold))
				Text(text)
					.font(.system(size: 11))
					.fixedSize(horizontal: false, vertical: true)
			}
			.foregroundStyle(VaultPalette.orangeTintText)
			.accessibilityElement(children: .ignore)
			.accessibilityLabel("Warning: \(text.prefix(1).lowercased() + text.dropFirst())")
			HStack(spacing: 14) {
				if isSaved {
					cardAction("Show where") { onFindValue(key, environment) }
						.accessibilityLabel("Show where the \(displayName) value is used")
				}
				if !Self.isAddress(value) {
					SecretGeneratorButton(
						disabled: disabled || !store.canUseLocalSecrets,
						linkTitle: "Generate new…",
						label: "Generate new value for \(displayName)"
					) { generated in
						edit { $0.setValue(generated, in: environment) }
					}
				}
			}
		}
	}

	private func cardMessage<Actions: View>(_ message: String, @ViewBuilder actions: () -> Actions) -> some View {
		VStack(alignment: .leading, spacing: 4) {
			Text(message)
				.font(.system(size: 11))
				.foregroundStyle(VaultPalette.redText)
				.fixedSize(horizontal: false, vertical: true)
			HStack(spacing: 14) { actions() }
		}
	}

	/// What the Schema page can do with the key, with the schema draft
	/// applied: edit its rules, or declare it when it can be declared.
	private var schemaAction: String? {
		if store.schemaOverview(for: project.id)?.rule(for: checkedKey) != nil { return "Edit in Schema" }
		guard store.canEditSchema(of: project.id), store.valueChecks[project.id] != nil, let stored = store.undeclaredSchemaKey(checkedKey, for: project.id),
			!stored.isIgnored, stored.conflict == nil
		else { return nil }
		return "Declare in Schema"
	}

	/// A value with a scheme and a host, such as postgres://app:secret@db/app.
	static func isAddress(_ value: String) -> Bool {
		guard let components = URLComponents(string: value) else { return false }
		return components.scheme != nil && components.host?.isEmpty == false
	}

	private func cardAction(_ title: String, action: @escaping () -> Void) -> some View {
		Button(title, action: action)
			.buttonStyle(.plain)
			.font(.system(size: 11, weight: .semibold))
			.foregroundStyle(VaultPalette.accentForeground)
			.fixedSize()
			.vaultPointingHand()
	}

	private func storedOnThisMacSummary() -> VaultStoredOnThisMacSummary {
		let activeEnv = singleEnvironment ?? store.selectedEnvironment
		let effectiveOverview: ProjectEnvSchemaOverview? = {
			guard case .loaded(let savedOverview, _)? = store.keyDescriptions[project.id]?.schema else {
				return nil
			}
			return currentPreview?.rules ?? savedOverview
		}()
		let rule = effectiveOverview?.rule(for: checkedKey)
		let isProtected = store.isProjectProtected(project.id)
		let isExplicitlyPublic = store.publicKeysInProtection(in: activeEnv, projectId: project.id).contains(checkedKey)
		let isExplicitlyPublicInDefault = store.publicKeysInProtection(in: "default", projectId: project.id).contains(checkedKey)
		let hasSchemaDefault = effectiveOverview?.hasDefault(for: checkedKey, in: activeEnv) ?? false
		let overrideState = store.personalOverridePresenceByProject[project.id]
		return VaultStoredOnThisMacSummary.build(
			key: checkedKey,
			environment: activeEnv,
			environments: project.environments,
			overrides: overrideState?.presenceMap ?? [:],
			brokerBindings: store.brokerBindings(for: project.id),
			isProtected: isProtected,
			isExplicitlyPublic: isExplicitlyPublic,
			isExplicitlyPublicInDefault: isExplicitlyPublicInDefault,
			isSchemaSecret: rule?.isSecret ?? false,
			hasSchemaDefault: hasSchemaDefault,
			overridesUnavailable: overrideState?.isUnavailable ?? false,
			protectionUnavailable: !store.hasLoadedProtectionState(for: project.id)
		)
	}

	/// Effective-value breakdown for what is stored locally on this Mac.
	@ViewBuilder
	private func storedOnThisMacSection(_ checks: VaultValueCheckPresentation) -> some View {
		let summary = storedOnThisMacSummary()
		let activeEnv = summary.environment
		VStack(alignment: .leading, spacing: 8) {
			HStack(spacing: 6) {
				Text("STORED ON THIS MAC")
					.vaultSectionLabel()
				Spacer(minLength: 4)
				Text(summary.setupStatus.rawValue)
					.font(.system(size: 10.5, weight: .semibold))
					.padding(.horizontal, 6)
					.padding(.vertical, 2)
					.background(
						Capsule()
							.fill(storedStatusColor(summary.setupStatus).opacity(0.14))
					)
					.foregroundStyle(storedStatusColor(summary.setupStatus))
			}
			VStack(alignment: .leading, spacing: 4) {
				Text(summary.winnerLabel)
					.font(.system(size: 12, weight: .medium))
					.foregroundStyle(VaultPalette.textPrimary)
				if let fallbackNote = summary.fallbackNote {
					Text(fallbackNote)
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textSecondary)
				}
				if let overrideNote = summary.overrideNote {
					Text(overrideNote)
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textSecondary)
				}
				Text("Vault shows values stored on this Mac. Shell variables, .env files, and task filters apply at run time via lpm env inspect.")
					.font(.system(size: 10.5))
					.foregroundStyle(VaultPalette.textTertiary)
				if summary.setupStatus == .missing,
					project.environments[activeEnv] != nil,
					resolvedBrokerRequest(for: activeEnv) == nil
				{
					Button("Add value in \(activeEnv)") {
						onAddElsewhere(key, activeEnv)
					}
					.buttonStyle(.link)
					.font(.system(size: 11.5, weight: .medium))
				}
			}
		}
		.padding(.horizontal, 16)
		.padding(.vertical, 12)
	}

	private func storedStatusColor(_ status: VaultStoredOnThisMacSummary.SetupStatus) -> Color {
		switch status {
		case .throughLPM: VaultPalette.accent
		case .hidden: VaultPalette.textSecondary
		case .public: Color.green
		case .missing: Color.orange
		}
	}

	/// Displays a preset-ID-only Through LPM conversion suggestion clearly
	/// distinct from an active Through LPM binding, without auto-applying.
	@ViewBuilder
	private func suggestedConversionSection() -> some View {
		let activeEnv = singleEnvironment ?? store.selectedEnvironment
		let hasActiveBinding = store.binding(for: checkedKey, in: activeEnv, projectId: project.id) != nil
		let hasDeclarativeRequest = resolvedBrokerRequest(for: activeEnv) != nil
		if !hasActiveBinding, !hasDeclarativeRequest, let suggestion = brokerSuggestion {
			VStack(alignment: .leading, spacing: 6) {
				HStack(spacing: 6) {
					Text("SUGGESTED CONVERSION (\(suggestion.source.rawValue.uppercased()))")
						.vaultSectionLabel()
					Spacer(minLength: 4)
					Text("Not active")
						.font(.system(size: 10.5, weight: .semibold))
						.foregroundStyle(VaultPalette.textTertiary)
				}
				let titleLine = if let actionTitle = suggestion.actionTitle {
					"\(suggestion.displayName) · \(actionTitle)"
				} else {
					"\(suggestion.displayName) built-in preset (\(suggestion.presetId))"
				}
				Text(titleLine)
					.font(.system(size: 12, weight: .medium))
					.foregroundStyle(VaultPalette.textPrimary)
				if !suggestion.catalogHosts.isEmpty {
					Text("Catalog host: \(suggestion.catalogHosts.joined(separator: ", ")) · \(suggestion.placementsSummary)")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textSecondary)
				}
				if let reason = suggestion.reason {
					Text(reason)
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textSecondary)
				}
				Text("Requires secret hiding, refuses cloud-synced projects, removes any raw value, and scrubs local history and personal overrides.")
					.font(.system(size: 10.5))
					.foregroundStyle(VaultPalette.textTertiary)
				if let onSendThroughLPM {
					let hasStoredValue = project.value(for: checkedKey, in: activeEnv) != nil
					Button(hasStoredValue ? "Review conversion…" : "Set up Through LPM…") {
						onSendThroughLPM(checkedKey, activeEnv)
					}
					.buttonStyle(.link)
					.font(.system(size: 11.5, weight: .medium))
				}
			}
			.padding(.horizontal, 16)
			.padding(.vertical, 10)
			VaultHairline()
		}
	}

	/// The key's rules from lpm.json, read-only; the Schema page edits them.
	@ViewBuilder
	private func rulesSection(_ checks: VaultValueCheckPresentation) -> some View {
		switch store.keyDescriptions[project.id]?.schema {
		case .loaded(let savedOverview, _)?:
			let overview = currentPreview?.rules ?? savedOverview
			let rule = overview.rule(for: checkedKey)
			let groups = overview.groups.filter { $0.members.contains(checkedKey) }
			VStack(alignment: .leading, spacing: 8) {
				HStack(spacing: 6) {
					Text("RULES").vaultSectionLabel()
					Spacer(minLength: 4)
					Label("Managed in \(rule?.source ?? "lpm.json")", systemImage: "doc.text")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textTertiary)
						.help("Rules are declared in lpm.json, and the LPM CLI enforces them")
						.lineLimit(1)
						.truncationMode(.middle)
				}
				let showsRulePublicBadge = rule?.isPublic == true && !store.isProjectProtected(project.id) && store.hasLoadedProtectionState(for: project.id)
				if let rule, showsRulePublicBadge || !rule.badges.isEmpty || rule.source != nil {
					VaultFlowLayout {
						if showsRulePublicBadge { VaultPublicBadge() }
						ForEach(rule.badges, id: \.self) { VaultRuleBadge(badge: $0) }
						if let source = rule.source { VaultSourceBadge(source: source) }
					}
				} else {
					Text("No rules for this key.")
						.font(.system(size: 11.5))
						.foregroundStyle(VaultPalette.textTertiary)
				}
				ForEach(groups, id: \.name) { group in
					Text(group.summary)
						.font(.system(size: 11.5))
						.foregroundStyle(VaultPalette.textSecondary)
						.fixedSize(horizontal: false, vertical: true)
				}
				ForEach(problemEnvironments(checks), id: \.self) { environment in
					problemLine(environment, reason: checks.reason(for: checkedKey, in: environment) ?? "")
				}
				if let action = schemaAction {
					cardAction(action) { onOpenRules(checkedKey) }
				}
			}
			.padding(.horizontal, 16)
			.padding(.vertical, 12)
			VaultHairline()
		case .unreadable?:
			VStack(alignment: .leading, spacing: 6) {
				Text("RULES").vaultSectionLabel()
				Text("lpm.json can’t be read, so rules aren’t checked. Schema shows where.")
					.font(.system(size: 11.5))
					.foregroundStyle(VaultPalette.textTertiary)
					.fixedSize(horizontal: false, vertical: true)
			}
			.padding(.horizontal, 16)
			.padding(.vertical, 12)
			VaultHairline()
		case .noFolder?, nil:
			EmptyView()
		}
	}

	/// The environments in view where the key fails its rules.
	private func problemEnvironments(_ checks: VaultValueCheckPresentation) -> [String] {
		(singleEnvironment.map { [$0] } ?? environments).filter { checks.reason(for: checkedKey, in: $0) != nil }
	}

	private func problemLine(_ environment: String, reason: String) -> some View {
		HStack(alignment: .firstTextBaseline, spacing: 6) {
			VaultEnvSwatch(color: environments.firstIndex(of: environment).map(VaultPalette.environment) ?? VaultPalette.textFaint)
			Text(VaultProject.displayName(for: environment))
				.font(VaultTypography.tabular(11, .semibold))
				.foregroundStyle(VaultPalette.textPrimary)
				.lineLimit(1)
			Text(reason)
				.font(.system(size: 11.5, weight: .semibold))
				.foregroundStyle(VaultPalette.redText)
				.fixedSize(horizontal: false, vertical: true)
		}
		.accessibilityElement(children: .combine)
	}

	private func descriptionSection(_ draft: VaultKeyDraft?, descriptions: ProjectKeyDescriptions?) -> some View {
		let entry = draft?.keyDescription
		let hasConflict = entry?.hasExternalConflict == true
		return VStack(alignment: .leading, spacing: 8) {
			HStack(spacing: 6) {
				Text("DESCRIPTION").vaultSectionLabel()
				if entry?.isDirty == true, !hasConflict {
					VaultTagBadge(text: "CHANGED", foreground: VaultPalette.orangeTintText, background: VaultPalette.orangeTint, size: 9)
				}
				Spacer(minLength: 0)
			}
			switch descriptions?.rules {
			case nil:
				Text("Reading lpm.json…")
					.font(.system(size: 11.5))
					.foregroundStyle(VaultPalette.textTertiary)
			case .failure(let failure)?:
				Text(failure.localizedDescription)
					.font(.system(size: 11.5))
					.foregroundStyle(VaultPalette.textTertiary)
					.fixedSize(horizontal: false, vertical: true)
			case .success(let rules)?:
				if EnvValidation.isValidVariableName(draft?.name ?? key) {
					// Said before the field, where it's read before anything is typed.
					if !hasConflict {
						Text("Stored in lpm.json, not encrypted")
							.font(.system(size: 11.5))
							.foregroundStyle(VaultPalette.textTertiary)
							.help(descriptions.map { "\($0.folder)/lpm.json, which the LPM CLI reads" } ?? "")
							.padding(.top, -2)
					}
					TextField(
						"Description",
						text: descriptionBinding(saved: rules.descriptions[key] ?? ""),
						prompt: Text("Purpose, owner, when to rotate").foregroundStyle(VaultPalette.placeholder),
						axis: .vertical
					)
					.lineLimit(2...6)
					.textFieldStyle(.plain)
					.font(.system(size: 12))
					.foregroundStyle(VaultPalette.textPrimary)
					.focused($focus, equals: .description)
					.disabled(draft?.isSaveInFlight == true)
					.padding(.horizontal, 10)
					.padding(.vertical, 8)
					.vaultInputField(focused: focus == .description, invalid: hasConflict)
					if hasConflict {
						cardMessage("Changed in lpm.json.") {
							cardAction("Use latest") { edit { $0.revertKeyDescription() } }
							cardAction("Keep mine") { edit { $0.keepKeyDescription() } }
						}
					}
				} else {
					Text("Descriptions need a key name of letters, numbers, and underscores.")
						.font(.system(size: 11.5))
						.foregroundStyle(VaultPalette.textTertiary)
						.fixedSize(horizontal: false, vertical: true)
				}
			}
		}
		.padding(.horizontal, 16)
		.padding(.vertical, 12)
	}

	private func writeGateInput(_ draft: VaultKeyDraft?, descriptions: ProjectKeyDescriptions?) -> GateInput? {
		guard let draft, draft.unsavedChangeCount > 0 else { return nil }
		let hasValueOrNameChanges = draft.isRenamed || !draft.additions.isEmpty || draft.values.values.contains(where: \.isDirty)
		guard hasValueOrNameChanges else { return nil }
		var brokeredByEnv: [String: Set<String>] = [:]
		for env in project.environments.keys {
			brokeredByEnv[env] = store.brokeredKeys(in: env, projectId: project.id)
		}
		brokeredByEnv["default"] = store.brokeredKeys(in: "default", projectId: project.id)
		let ownsSourceRule: Bool = if case .success(let rules)? = descriptions?.rules {
			rules.keys.contains(key)
		} else {
			false
		}
		var draftValues: [String: ExactText] = [:]
		for (env, value) in draft.values {
			draftValues[env] = ExactText(value.draft)
		}
		return GateInput(
			newKey: draft.name,
			values: draftValues,
			schemaState: descriptions?.schema,
			ownsSourceRule: ownsSourceRule,
			workspaceSnapshotIdentity: project.workspaceSnapshotIdentity,
			brokeredByEnv: brokeredByEnv
		)
	}

	private func evaluateWriteGate(_ input: GateInput?) async {
		guard let input else {
			gateEvaluation = nil
			return
		}
		if case .unreadable(let problem)? = input.schemaState {
			gateEvaluation = (input, .invalidSchema(problem.reason))
			return
		}
		do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
		guard !Task.isCancelled else { return }
		guard let draft = store.keyDrafts.draft(id) else {
			gateEvaluation = nil
			return
		}
		let keyEdit = draft.keyEdit()
		let beforeEnvs = project.environments
		let sourceKey = key
		let newKey = input.newKey
		let brokeredByEnv = input.brokeredByEnv
		let savedOverview = input.schemaState?.overview
		let ownsSourceRule = input.ownsSourceRule
		let verdict: VaultSchemaWriteGate.Verdict? = await VaultSchemaWriteGate.runCancellableDetached {
			guard case .success(let candidateEnvs) = keyEdit.applied(to: beforeEnvs) else { return nil }
			let touchedEnvs = Array(Set(beforeEnvs.keys).union(candidateEnvs.keys)).sorted()
			let editsByEnv = VaultSchemaWriteGate.editsDiff(
				before: beforeEnvs,
				after: candidateEnvs,
				environments: touchedEnvs
			)
			guard !editsByEnv.isEmpty else { return nil }
			// When renaming a key whose own rule lives in lpm.json and the
			// destination is not already declared, coordinatedKeyRename moves
			// that rule before validating; preview against the renamed schema
			// so renaming a required key is not falsely blocked.
			let effectiveSchema: Data? = {
				guard let savedOverview else { return nil }
				if newKey != sourceKey,
					ownsSourceRule,
					savedOverview.rule(for: newKey) == nil,
					let renamed = savedOverview.renamingKey(from: sourceKey, to: newKey)
				{
					return renamed.effectiveSchema
				}
				return savedOverview.effectiveSchema
			}()
			return VaultSchemaWriteGate.evaluate(
				effectiveSchema: effectiveSchema,
				beforeEnvironments: beforeEnvs,
				editsByEnvironment: editsByEnv,
				brokeredKeys: brokeredByEnv,
				cancellable: true
			)
		}
		guard !Task.isCancelled else { return }
		gateEvaluation = (input, verdict)
	}

	private func footer(_ draft: VaultKeyDraft?, issue: VaultKeyEditError?, gateInput: GateInput?) -> some View {
		let changes = draft?.unsavedChangeCount ?? 0
		let isSaving = draft?.isSaveInFlight == true
		let gateVerdict: VaultSchemaWriteGate.Verdict? = (gateInput != nil && gateEvaluation?.input == gateInput)
			? gateEvaluation?.verdict
			: nil
		let gateBlockingMessage: String? = switch gateVerdict {
		case .blocked(let problems, let shadowed):
			VaultSchemaWriteGate.formatBlockingMessage(problems: problems, shadowedBrokered: shadowed)
		case .invalidSchema(let reason):
			"Could not validate against lpm.json: \(reason)"
		case .schemaChanged:
			"lpm.json changed before saving."
		case .allowed, nil:
			nil
		}
		let fallbackWarnings: [String] = if case .allowed(let droppedByEnv) = gateVerdict {
			droppedByEnv.keys.sorted().compactMap { env in
				VaultSchemaWriteGate.formatFallbackWarning(environment: env, droppedKeys: droppedByEnv[env] ?? [])
			}
		} else {
			[]
		}
		let canSave = draft?.canSave == true && issue == nil && gateBlockingMessage == nil && store.canUseLocalSecrets && store.canEditValues(of: project.id)
		return VStack(alignment: .leading, spacing: 8) {
			if let gateBlockingMessage {
				Text(gateBlockingMessage)
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.redText)
					.fixedSize(horizontal: false, vertical: true)
			} else if let saveError = draft?.saveError ?? saveError {
				Text(saveError.localizedDescription)
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.redText)
					.fixedSize(horizontal: false, vertical: true)
			}
			ForEach(fallbackWarnings, id: \.self) { warning in
				Label {
					Text(warning).fixedSize(horizontal: false, vertical: true)
				} icon: {
					Image(systemName: "exclamationmark.triangle")
				}
				.font(.system(size: 11))
				.foregroundStyle(VaultPalette.orangeTintText)
			}
			HStack(spacing: 8) {
				HStack(spacing: 6) {
					if changes > 0 { VaultStatusDot(color: VaultPalette.orange) }
					Text(changes == 0 ? "No unsaved changes" : (changes == 1 ? "1 unsaved change" : "\(changes) unsaved changes"))
						.font(.system(size: 11.5, weight: changes > 0 ? .medium : .regular))
						.foregroundStyle(changes > 0 ? VaultPalette.orangeTintText : VaultPalette.textTertiary)
						.lineLimit(1)
						.minimumScaleFactor(0.8)
				}
				.layoutPriority(-1)
				Spacer(minLength: 0)
				// Revert and Save show only once there's an edit, so neither reads as available when nothing is.
				if changes > 0 || isSaving {
					VaultBarButton(title: "Revert", disabled: isSaving, height: 28) {
						edit { $0.revert() }
					}
					VaultBarButton(title: isSaving ? "Saving…" : "Save", shortcut: "⌘S", filled: true, disabled: !canSave, height: 28, action: save)
						.keyboardShortcut("s", modifiers: .command)
				}
			}
			// The content's status bar is as tall, so the two panes' bottom lines meet.
			.frame(minHeight: VaultMetrics.statusBar - 8)
		}
		.padding(.horizontal, 16)
		.padding(.vertical, 4)
	}

	// MARK: - State

	private var nameBinding: Binding<String> {
		Binding(
			get: { store.keyDrafts.draft(id)?.name ?? key },
			set: { name in edit { $0.name = name } }
		)
	}

	private func descriptionBinding(saved: String) -> Binding<String> {
		Binding(
			get: { store.keyDrafts.draft(id)?.keyDescription?.draft ?? saved },
			set: { text in edit { $0.setKeyDescription(text, saved: saved) } }
		)
	}

	private func valueBinding(_ environment: String) -> Binding<String> {
		Binding(
			get: { currentValue(in: environment, draft: store.keyDrafts.draft(id)) },
			set: { value in
				edit { $0.setValue(value, in: environment) }
				store.valueAccess.keepShowing()
			}
		)
	}

	private func currentValue(in environment: String, draft: VaultKeyDraft?) -> String {
		draft?.value(in: environment) ?? project.value(for: key, in: environment) ?? ""
	}

	/// Environments with a value card, in project order. The single-environment
	/// view adds other environments only while they hold unsaved edits, so a save
	/// never includes changes the person cannot see.
	private func cardEnvironments(_ draft: VaultKeyDraft?) -> [String] {
		var listed = environments.filter { project.value(for: key, in: $0) != nil || draft?.values[$0] != nil }
		if let draft {
			let known = Set(environments)
			listed += draft.values.keys.filter { !known.contains($0) }.sorted()
		}
		guard let singleEnvironment else { return listed }
		return listed.filter { environment in
			guard environment != singleEnvironment else { return true }
			guard let draft, let entry = draft.values[environment] else { return false }
			return entry.isDirty || entry.hasExternalConflict
				|| draft.additions.contains(environment) || draft.orphanedEnvironments.contains(environment)
		}
	}

	private func renameScope(_ saved: [String]) -> String? {
		switch saved.count {
		case 0: nil
		case 1: "Renames it in \(VaultProject.displayName(for: saved[0]))"
		default: "Renames it in all \(saved.count) environments that have it"
		}
	}

	/// A problem with the draft's name that saving would report, shown while typing.
	static func issue(for draft: VaultKeyDraft?, in project: VaultProject) -> VaultKeyEditError? {
		guard let draft, draft.isRenamed || !draft.additions.isEmpty else { return nil }
		switch draft.keyEdit().applied(to: project.environments) {
		case .failure(.invalidName): return .invalidName
		case .failure(.collision(let environment, let existingKey)):
			return .collision(environment: environment, existingKey: existingKey, newKey: draft.name)
		case .failure(.changed), .success: return nil
		}
	}

	/// Public values show unmasked; under secret hiding, Vault's `ProtectionRecord`
	/// is authoritative rather than `lpm.json`.
	private func isPublic(in environment: String) -> Bool {
		guard store.hasLoadedProtectionState(for: project.id) else { return false }
		if store.isProjectProtected(project.id) {
			return VaultSecretClassifier.hasPublicPrefix(key)
				|| store.publicKeysInProtection(in: environment, projectId: project.id).contains(key)
		}
		return store.publicKeys(in: project.id).contains(key)
	}

	private func isRevealed(_ environment: String) -> Bool {
		store.canUseLocalSecrets && (isPublic(in: environment) || revealedKeys.contains(key) || revealedEnvironments.contains(environment))
	}

	private func toggleRevealAll(_ allRevealed: Bool) {
		guard store.canUseLocalSecrets else { return }
		if allRevealed {
			revealedKeys.remove(key)
			revealedEnvironments.removeAll()
		} else {
			let key = key
			store.valueAccess.reveal { revealedKeys.insert(key) }
		}
	}

	private func toggleReveal(_ environment: String, cards: [String]) {
		guard store.canUseLocalSecrets else { return }
		if revealedKeys.contains(key) {
			revealedKeys.remove(key)
			revealedEnvironments = Set(cards)
		}
		if revealedEnvironments.contains(environment) {
			revealedEnvironments.remove(environment)
		} else {
			store.valueAccess.reveal { revealedEnvironments.insert(environment) }
		}
	}

	private func edit(_ change: (inout VaultKeyDraft) -> Void) {
		saveError = nil
		store.keyDrafts.edit(project, key: key, change)
	}

	private func add(_ environment: String) {
		edit { $0.add(environment) }
		// The field appears with the next render.
		Task { @MainActor in focusedValue = environment }
	}

	private func copy(_ environment: String, as format: VaultCopyFormat) {
		onCopy(VaultValueCopy(projectID: project.id, key: key, environment: environment, format: format))
	}

	private func save() {
		guard let draft = store.keyDrafts.draft(id), draft.canSave,
			Self.issue(for: draft, in: project) == nil,
			store.canUseLocalSecrets, store.canEditValues(of: project.id)
		else { return }
		let currentGate = writeGateInput(draft, descriptions: store.keyDescriptions[project.id])
		if let currentGate, gateEvaluation?.input == currentGate, let verdict = gateEvaluation?.verdict, !verdict.isAllowed {
			return
		}
		let renamedTo = draft.isRenamed ? draft.name : nil
		let generation = store.keyDrafts.generation
		saveError = nil
		Task { @MainActor in
			guard generation == store.keyDrafts.generation else { return }
			do throws(VaultKeyEditError) {
				try await store.saveKeyDraft(id)
				guard generation == store.keyDrafts.generation else { return }
				if let renamedTo { onRenamed(key, renamedTo) }
			} catch {
				guard generation == store.keyDrafts.generation else { return }
				if case .description(_, keySaved: true) = error, let renamedTo { onRenamed(key, renamedTo) }
				saveError = error
			}
		}
	}
}

/// Unsaved key edits whose project or key disappeared, kept so their values can
/// be copied before they are discarded.
struct VaultKeyRecoveryView: View {
	@Bindable var store: VaultStore
	var copied: VaultCopyFeedback.Target?
	let onCopy: (VaultKeyDraft.ID, String) -> Void
	let onDiscard: (VaultKeyDraft.ID) -> Void

	var body: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 0) {
				ForEach(store.keyDrafts.orphanIDs, id: \.self) { id in
					if let draft = store.keyDrafts.draft(id) {
						section(draft)
						VaultHairline()
					}
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
		}
		.background(VaultPalette.inspector)
	}

	private func section(_ draft: VaultKeyDraft) -> some View {
		VStack(alignment: .leading, spacing: 10) {
			Text("UNSAVED EDITS").vaultSectionLabel()
			Text(draft.isRenamed ? "\(draft.key) → \(draft.name)" : draft.key)
				.font(VaultTypography.tabular(14, .bold))
				.foregroundStyle(VaultPalette.textPrimary)
				.fixedSize(horizontal: false, vertical: true)
			Text(draft.projectName)
				.font(.system(size: 12))
				.foregroundStyle(VaultPalette.textSecondary)
			Text("The env project or this key was deleted outside the editor. Your unsaved values are kept here so you can copy them before you discard them.")
				.font(.system(size: 12))
				.foregroundStyle(VaultPalette.redText)
				.fixedSize(horizontal: false, vertical: true)
			ForEach(draft.changedEnvironments, id: \.self) { environment in
				HStack(spacing: 8) {
					Text(VaultProject.displayName(for: environment))
						.font(VaultTypography.tabular(11.5, .bold))
						.foregroundStyle(VaultPalette.textPrimary)
						.lineLimit(1)
						.truncationMode(.middle)
					Spacer(minLength: 4)
					VaultValueText(text: VaultValueText.mask, size: 11)
					let isCopied = copied == .unsaved(draft.id, environment: environment)
					VaultBarButton(
						systemImage: isCopied ? "checkmark" : "doc.on.doc",
						title: isCopied ? "Copied" : "Copy value",
						height: 24
					) { onCopy(draft.id, environment) }
				}
			}
			VaultBarButton(title: "Discard", height: 28) { onDiscard(draft.id) }
		}
		.padding(18)
	}
}

/// Esc in the key inspector: the first leaves the field being edited and keeps
/// its edit as a draft, and the next closes the inspector. An AppKit responder
/// handles it because SwiftUI can only focus a container while system keyboard
/// navigation is on. Esc anywhere else, such as in the sidebar search, is left alone.
struct VaultEscapeResponder: NSViewRepresentable {
	let onEscape: () -> Void

	func makeNSView(context: Context) -> ResponderView { ResponderView() }

	func updateNSView(_ view: ResponderView, context: Context) {
		view.onEscape = onEscape
	}

	final class ResponderView: NSView {
		var onEscape: () -> Void = {}
		private var monitor: Any?

		override var acceptsFirstResponder: Bool { true }

		override func hitTest(_ point: NSPoint) -> NSView? { nil }

		override func viewDidMoveToWindow() {
			super.viewDidMoveToWindow()
			if let monitor {
				NSEvent.removeMonitor(monitor)
				self.monitor = nil
			}
			guard window != nil else { return }
			monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
				guard event.keyCode == 53,
					event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
				else { return event }
				let windowNumber = event.windowNumber
				let handled = MainActor.assumeIsolated { self?.handleEscape(inWindow: windowNumber) ?? false }
				return handled ? nil : event
			}
		}

		private func handleEscape(inWindow windowNumber: Int) -> Bool {
			guard let window, window.windowNumber == windowNumber, window.attachedSheet == nil else { return false }
			if window.firstResponder === self {
				onEscape()
				return true
			}
			// The field editor's delegate is the field being edited; only fields inside the inspector count.
			guard let editor = window.firstResponder as? NSText, let field = editor.delegate as? NSView,
				convert(bounds, to: nil).contains(field.convert(field.bounds, to: nil))
			else { return false }
			window.makeFirstResponder(self)
			return true
		}
	}
}
