import SwiftUI

/// What opens the import sheet: the project and environment shown, and a
/// file dropped on the window.
struct EnvImportRequest: Identifiable {
	let id = UUID()
	let projectID: String
	let environment: String
	let file: URL?
}

/// The step before an import's review: what to import, from a file or pasted
/// text, and which environment it goes into, or a new one. The review, or
/// what an import without one did, then shows in the same sheet.
struct EnvImportSheet: View {
	enum Target: Hashable {
		case environment(String)
		case newEnvironment
	}

	private enum Step {
		case choosing
		case reviewing(EnvFileImportReview)
		case reviewingMulti(MultiEnvImportReview)
		case imported(EnvFileImportReview, EnvironmentChangeReceipt)
	}

	private enum Work {
		case reviewing, importing, creating
	}

	@Bindable var store: VaultStore
	let projectID: String
	@Environment(\.dismiss) private var dismiss

	@State private var source: EnvImportSourceState
	@State private var target: Target
	@State private var multiSelectEnvironments = false
	@State private var selectedEnvironments: Set<String>
	@State private var nameDraft = VaultEnvironmentNameDraft()
	@State private var reviewsFirst = true
	@State private var step = Step.choosing
	@State private var work: Work?
	@State private var task: Task<Void, Never>?
	@State private var failure: String?
	/// The keys of the read values that hold characters that are hard to see, and the read they came from.
	@State private var characterKeys: (read: ImportedEnvFile, keys: [String])?

	/// `file` is one dropped on the window, which the sheet opens reading.
	init(store: VaultStore, projectID: String, environment: String, file: URL? = nil) {
		_store = Bindable(wrappedValue: store)
		self.projectID = projectID
		_source = State(initialValue: EnvImportSourceState(file: file))
		_target = State(initialValue: .environment(environment))
		_selectedEnvironments = State(initialValue: [environment])
	}

	private var project: VaultProject? { store.projects.first { $0.id == projectID } }
	private var environments: [String] { project.map { store.orderedEnvironmentNames(for: $0) } ?? [] }

	var body: some View {
		Group {
			switch step {
			case .choosing: choosing
			case .reviewing(let review): EnvFileImportReviewSheet(store: store, review: review)
			case .reviewingMulti(let review): MultiEnvImportReviewSheet(store: store, review: review)
			case .imported(let review, let receipt): EnvFileImportReviewSheet(store: store, review: review, importedWithoutReview: receipt)
			}
		}
		.onChange(of: store.isUnlocked) { _, unlocked in if !unlocked { close() } }
		.onChange(of: store.selectedProjectId) { _, id in if id != projectID { close() } }
		.onChange(of: store.selectedAccount) { _, _ in close() }
		.onChange(of: store.isShowingAccountPage) { _, showing in if showing { close() } }
		.onChange(of: project == nil) { _, gone in if gone { close() } }
		.onDisappear {
			task?.cancel()
			task = nil
			step = .choosing
			source = EnvImportSourceState()
			characterKeys = nil
		}
	}

	// MARK: - Choosing

	private var choosing: some View {
		VStack(alignment: .leading, spacing: 0) {
			header
			VaultHairline()
			VStack(alignment: .leading, spacing: 18) {
				EnvImportSourcePicker(store: store, projectID: projectID, state: $source, disabled: work != nil)
				if let keys = currentCharacterKeys, !keys.isEmpty { characterNote(keys) }
				targetSection
				reviewOption
				if let failure {
					Text(failure)
						.font(.system(size: 11.5))
						.foregroundStyle(VaultPalette.redText)
						.lineLimit(3)
						.fixedSize(horizontal: false, vertical: true)
				}
			}
			.padding(.horizontal, 24)
			.padding(.top, 18)
			.padding(.bottom, 20)
			footer
		}
		.frame(width: 520)
		.background(VaultPalette.content)
		.vaultUnsavedSheetWork(store, projectID: projectID, projectName: project?.name ?? "", title: "Import variables",
			detail: source.source.map { "\($0.name) into \(targetName)" })
		.onChange(of: source.source, initial: true) { _, source in nameDraft.follow(source) }
		.task(id: source.imported) { await checkCharacters(source.imported) }
		.onChange(of: target) { _, _ in failure = nil }
		.onChange(of: source.textRevision) { _, _ in failure = nil }
		.onChange(of: source.fileRevision) { _, _ in failure = nil }
		.onChange(of: environments) { _, names in
			// The environment was deleted meanwhile, as from the LPM CLI.
			guard case .environment(let name) = target, !names.contains(name) else { return }
			target = names.contains(store.selectedEnvironment) ? .environment(store.selectedEnvironment) : .newEnvironment
		}
	}

	private var header: some View {
		HStack(alignment: .top, spacing: 12) {
			VStack(alignment: .leading, spacing: 3) {
				Text("Import variables")
					.font(.system(size: 17, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
				Text("into \(Text(project?.name ?? "").fontWeight(.semibold).foregroundStyle(VaultPalette.textSecondary))")
					.font(.system(size: 12.5))
					.foregroundStyle(VaultPalette.textTertiary)
					.lineLimit(1)
					.truncationMode(.middle)
			}
			Spacer(minLength: 12)
			VaultSheetCloseButton(action: close)
		}
		.padding(.horizontal, 24)
		.padding(.top, 20)
		.padding(.bottom, 16)
	}

	/// The keys whose read values hold characters that are hard to see, for the read shown now.
	private var currentCharacterKeys: [String]? {
		guard let characterKeys, characterKeys.read == source.imported else { return nil }
		return characterKeys.keys
	}

	private func checkCharacters(_ read: ImportedEnvFile?) async {
		guard let read, !read.secrets.isEmpty else {
			characterKeys = nil
			return
		}
		guard let check = await store.characterChecker.check(["default": read.secrets]), !Task.isCancelled else { return }
		characterKeys = (read, (check.environments["default"] ?? [:]).keys.sorted())
	}

	/// Says which values hold characters that are hard to see before anything is imported.
	private func characterNote(_ keys: [String]) -> some View {
		let listed = keys.prefix(3).joined(separator: ", ") + (keys.count > 3 ? " and \(keys.count - 3) more" : "")
		let place = reviewsFirst ? "The review shows where." : "Importing keeps them; the inspector shows where."
		let text = keys.count == 1
			? "\(listed) has hidden characters. \(place)"
			: "\(keys.count) values have hidden characters: \(listed). \(place)"
		return Label {
			Text(text).fixedSize(horizontal: false, vertical: true)
		} icon: {
			Image(systemName: "exclamationmark.triangle")
		}
		.font(.system(size: 11.5))
		.foregroundStyle(VaultPalette.orangeTintText)
		.accessibilityElement(children: .ignore)
		.accessibilityLabel("Warning: \(text)")
	}

	private var targetSection: some View {
		let names = environments
		let rows = (names.count + 1 + 2) / 3
		return VStack(alignment: .leading, spacing: 7) {
			HStack(spacing: 8) {
				VaultFieldLabel(title: "Import into")
				Spacer()
				if names.count > 1 {
					Toggle("Multiple environments", isOn: $multiSelectEnvironments)
						.toggleStyle(.checkbox)
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textSecondary)
						.onChange(of: multiSelectEnvironments) { _, enabled in
							if enabled {
								if case .environment(let env) = target {
									selectedEnvironments = [env]
								} else if let first = names.first {
									selectedEnvironments = [first]
								}
								reviewsFirst = true
							} else if let first = orderedSelectedEnvironments.first {
								target = .environment(first)
							}
						}
				} else {
					Text("one file per import")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textFaint)
				}
			}
			ScrollView(.vertical) {
				LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), alignment: .leading, spacing: 8) {
					ForEach(Array(names.enumerated()), id: \.element) { index, name in
						let isSelected = multiSelectEnvironments ? selectedEnvironments.contains(name) : (target == .environment(name))
						EnvImportTargetTile(
							title: VaultProject.displayName(for: name), swatch: VaultPalette.environment(index),
							selected: isSelected
						) {
							if multiSelectEnvironments {
								if selectedEnvironments.contains(name) {
									selectedEnvironments.remove(name)
								} else {
									selectedEnvironments.insert(name)
								}
							} else {
								target = .environment(name)
							}
						}
					}
					if !multiSelectEnvironments {
						EnvImportTargetTile(title: "New file", swatch: nil, selected: target == .newEnvironment) {
							target = .newEnvironment
						}
					}
				}
			}
			.frame(height: CGFloat(min(rows, 3)) * EnvImportTargetTile.height + CGFloat(min(rows, 3) - 1) * 8)
			.disabled(work != nil)
			.accessibilityElement(children: .contain)
			.accessibilityLabel("Import into")
			if target == .newEnvironment {
				VaultEnvironmentNameField(
					name: $nameDraft.name, existing: Set(names), swatch: VaultPalette.environment(names.count),
					focusesOnAppear: true, disabled: work != nil, onSubmit: submit)
			}
		}
	}

	private var reviewOption: some View {
		let caption = switch (target == .newEnvironment, reviewsFirst) {
		case (true, true): "See its keys first, and leave out any you don’t want"
		case (true, false): "Creates it with every key"
		case (false, true): "See new, changed and unchanged keys first"
		case (false, false): "Adds new keys and keeps every existing value"
		}
		return HStack(spacing: 10) {
			Toggle("Review before applying", isOn: $reviewsFirst)
				.toggleStyle(VaultSwitchStyle())
				.controlSize(.small)
				.disabled(work != nil)
			VStack(alignment: .leading, spacing: 1) {
				// The switch says its name.
				Text("Review before applying")
					.font(.system(size: 12, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
					.accessibilityHidden(true)
				Text(caption)
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.textTertiary)
			}
			Spacer(minLength: 0)
		}
		.padding(.horizontal, 12)
		.padding(.vertical, 10)
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.neutralTint.opacity(0.4)))
		.overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1) }
	}

	private var footer: some View {
		VaultSheetFooter {
			Text("Parsed locally. Comments and blank lines are ignored.")
				.font(.system(size: 11))
				.foregroundStyle(VaultPalette.textFaint)
				.lineLimit(2)
		} actions: {
			VaultBarButton(title: "Cancel", height: 30, action: close)
				.keyboardShortcut(.cancelAction)
			VaultBarButton(title: primaryTitle, shortcut: "⏎", filled: true, disabled: !canSubmit, height: 30, action: submit)
				.keyboardShortcut(.defaultAction)
		}
	}

	private var newEnvironmentName: String? {
		let name = nameDraft.name.trimmingCharacters(in: .whitespaces)
		return VaultEnvironmentNameField.isValid(name, existing: Set(environments)) ? name : nil
	}

	private var orderedSelectedEnvironments: [String] {
		environments.filter { selectedEnvironments.contains($0) }
	}

	private var targetName: String {
		if multiSelectEnvironments {
			let list = orderedSelectedEnvironments.map(VaultProject.displayName(for:))
			return list.isEmpty ? "selected environments" : list.joined(separator: ", ")
		}
		switch target {
		case .environment(let name): return VaultProject.displayName(for: name)
		case .newEnvironment: return newEnvironmentName.map(VaultProject.displayName(for:)) ?? "a new file"
		}
	}

	private var primaryTitle: String {
		switch work {
		case .reviewing: return "Reviewing…"
		case .importing: return "Importing…"
		case .creating: return "Creating…"
		case nil: break
		}
		// The count read last stays while newer pasted text is read, so it doesn't flicker as it's typed.
		let count = (try? source.shownRead?.get()).map { " \($0.countDescription)" } ?? ""
		if target == .newEnvironment, !reviewsFirst {
			return newEnvironmentName.map { "Create \(VaultProject.displayName(for: $0))" } ?? "Create file"
		}
		return (reviewsFirst ? "Review" : "Import") + count
	}

	private var canSubmit: Bool {
		guard work == nil, source.imported != nil else { return false }
		if multiSelectEnvironments {
			return !orderedSelectedEnvironments.isEmpty
		}
		return target != .newEnvironment || newEnvironmentName != nil
	}

	// MARK: - Actions

	private func submit() {
		guard canSubmit, let imported = source.imported, let origin = source.source else { return }
		failure = nil
		store.recordUserActivity()
		if multiSelectEnvironments {
			let targets = orderedSelectedEnvironments
			if targets.count > 1 {
				prepareMulti(imported, from: origin, into: targets)
				return
			}
			if let single = targets.first {
				store.selectEnvironment(single)
				prepare(imported, from: origin, into: single, creating: false)
				return
			}
			return
		}
		switch target {
		case .newEnvironment:
			guard let name = newEnvironmentName else { return }
			prepare(imported, from: origin, into: name, creating: true)
		case .environment(let environment):
			// The window shows the environment the import goes into, under the
			// sheet; the review holds only while it does.
			store.selectEnvironment(environment)
			guard store.selectedEnvironment == environment else {
				failure = EnvFileImportError.targetUnavailable.description(for: origin)
				return
			}
			prepare(imported, from: origin, into: environment, creating: false)
		}
	}

	private func prepareMulti(_ imported: ImportedEnvFile, from origin: EnvImportSource, into targets: [String]) {
		work = .reviewing
		task = Task {
			let prepared = await store.prepareMultiEnvImport(imported, from: origin, to: projectID, environments: targets)
			guard !Task.isCancelled else { return }
			switch prepared {
			case .success(let review): show(.reviewingMulti(review))
			case .failure(let error): fail(error, from: origin)
			}
		}
	}

	/// Compares `imported` with `environment`, or with nothing for a new one
	/// it's `creating`, then reviews it. When Review before applying is off,
	/// any blocking schema error or Through LPM shadow still routes to review
	/// rather than bypassing validation.
	private func prepare(_ imported: ImportedEnvFile, from origin: EnvImportSource, into environment: String, creating: Bool) {
		work = reviewsFirst ? .reviewing : (creating ? .creating : .importing)
		task = Task {
			let prepared = await store.prepareEnvImport(
				imported, from: origin, to: projectID, environment: environment, creating: creating)
			guard !Task.isCancelled else { return }
			let review: EnvFileImportReview
			switch prepared {
			case .success(let prepared): review = prepared
			case .failure(let error): return fail(error, from: origin)
			}
			let validation = await Task.detached(priority: .userInitiated) {
				review.validation()
			}.value
			guard !Task.isCancelled else { return }
			if reviewsFirst || validation.isBlocked || !validation.shadowedBrokered.isEmpty || !validation.fallbackDroppedKeys.isEmpty {
				return show(.reviewing(review))
			}
			if creating {
				let created = await store.createEnvironment(from: review)
				guard !Task.isCancelled else { return }
				switch created {
				case .success:
					work = nil
					task = nil
					dismiss()
				case .failure(let error): fail(error, from: origin)
				}
				return
			}
			let applied = await store.applyEnvFileImport(review, replacingKeys: [])
			guard !Task.isCancelled else { return }
			switch applied {
			case .success(let receipt): show(.imported(review, receipt))
			case .failure(let error): fail(error, from: origin)
			}
		}
	}

	private func show(_ next: Step) {
		work = nil
		task = nil
		step = next
	}

	private func fail(_ error: EnvFileImportError, from origin: EnvImportSource) {
		work = nil
		task = nil
		switch error {
		case .cancelled, .vaultLocked: close()
		default: failure = error.description(for: origin)
		}
	}

	private func close() {
		task?.cancel()
		task = nil
		step = .choosing
		source = EnvImportSourceState()
		characterKeys = nil
		dismiss()
	}
}

/// One environment an import can go into, or a new one, chosen as a radio button is.
private struct EnvImportTargetTile: View {
	static let height: CGFloat = 36

	let title: String
	/// The environment's color; nil for a new file.
	let swatch: Color?
	let selected: Bool
	let action: () -> Void

	@State private var hovering = false

	var body: some View {
		let stroke = selected ? VaultPalette.accent : (hovering ? VaultPalette.textFaint.opacity(0.5) : VaultPalette.border)
		Button(action: action) {
			HStack(spacing: 8) {
				if let swatch {
					VaultEnvSwatch(color: swatch, size: 6)
				} else {
					Image(systemName: "plus")
						.font(.system(size: 10, weight: .semibold))
						.foregroundStyle(selected ? VaultPalette.accentForeground : VaultPalette.textTertiary)
				}
				Text(title)
					.font(swatch == nil ? .system(size: 12) : VaultTypography.tabular(12))
					.foregroundStyle(selected ? VaultPalette.textPrimary : (swatch == nil ? VaultPalette.textTertiary : VaultPalette.textSecondary))
					.lineLimit(1)
					.truncationMode(.middle)
				Spacer(minLength: 0)
			}
			.padding(.horizontal, 10)
			.frame(height: Self.height)
			.background(RoundedRectangle(cornerRadius: 8).fill(selected ? VaultPalette.accent.opacity(0.14) : .clear))
			.overlay {
				RoundedRectangle(cornerRadius: 8)
					.strokeBorder(stroke, style: StrokeStyle(lineWidth: 1.5, dash: swatch == nil && !selected ? [4, 3] : []))
			}
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.onHover { hovering = $0 }
		.help(title)
		.accessibilityAddTraits(selected ? .isSelected : [])
	}
}
