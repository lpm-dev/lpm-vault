import SwiftUI

/// Grouped per-environment review sheet for atomic multi-environment bulk
/// imports, with Touch ID reveal, schema/broker blocking diagnostics, explicit
/// Production-class confirmation, and atomic Undo.
struct MultiEnvImportReviewSheet: View {
	private struct ValidationInput: Equatable, Hashable {
		let replacingByEnv: [String: Set<String>]
		let skippingByEnv: [String: Set<String>]
	}

	@Bindable var store: VaultStore
	@State private var review: MultiEnvImportReview
	@Environment(\.dismiss) private var dismiss
	@Environment(\.vaultContentObscured) private var isObscured
	@Environment(\.vaultImportUndoTimer) private var undoTimer

	@State private var replacingByEnv: [String: Set<String>] = [:]
	@State private var skippingByEnv: [String: Set<String>] = [:]
	@State private var confirmedProduction = false
	@State private var revealed = false
	@State private var revealGeneration = 0
	@State private var isApplying = false
	@State private var activeTask: Task<Void, Never>?
	@State private var failure: String?
	@State private var completedReceipt: EnvironmentChangeReceipt?
	@State private var completedEnvironmentCount: Int?
	@State private var undoStatus: String?
	@State private var undoExpired = false
	@State private var cachedValidation: MultiEnvImportReview.ValidationSummary?
	@State private var isValidating = true

	private var isCompleted: Bool { completedEnvironmentCount != nil }

	init(store: VaultStore, review: MultiEnvImportReview) {
		_store = Bindable(wrappedValue: store)
		_review = State(initialValue: review)
	}

	private var validationInput: ValidationInput {
		ValidationInput(replacingByEnv: replacingByEnv, skippingByEnv: skippingByEnv)
	}

	private var validation: MultiEnvImportReview.ValidationSummary {
		cachedValidation ?? MultiEnvImportReview.ValidationSummary(
			perEnvironment: [:],
			preflightError: nil,
			totalOutcome: EnvFileImportReview.Outcome(added: 0, replaced: 0, kept: 0, skipped: 0)
		)
	}

	private var canApply: Bool {
		!isApplying
			&& !isValidating
			&& cachedValidation != nil
			&& !isCompleted
			&& !validation.isBlocked
			&& validation.totalOutcome.changes > 0
			&& (!review.requiresProductionConfirmation || confirmedProduction)
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			header
			VaultHairline()
			ScrollView {
				LazyVStack(alignment: .leading, spacing: 14) {
					if let preflightError = validation.preflightError {
						VaultInlineWarning(text: preflightError)
					}
					if let failure {
						VaultInlineWarning(text: failure)
					}
					if let envCount = completedEnvironmentCount {
						completionBanner(environmentCount: envCount, receipt: completedReceipt)
					}
					ForEach(review.environments, id: \.self) { env in
						if let envReview = review.perEnvironment[env] {
							environmentSection(env, envReview: envReview)
						}
					}
					if review.requiresProductionConfirmation && !isCompleted {
						productionConfirmationBox
					}
				}
				.padding(20)
			}
			VaultHairline()
			footer
		}
		.frame(width: 600, height: 520)
		.background(VaultPalette.content)
		.vaultUnsavedSheetWork(
			store,
			projectID: review.projectId,
			projectName: review.projectName,
			title: "Multi-environment import review",
			detail: !isCompleted ? review.source.name : nil
		)
		.task(id: validationInput) {
			isValidating = true
			let currentReview = review
			let replacing = replacingByEnv
			let skipping = skippingByEnv
			let summary = await VaultSchemaWriteGate.runCancellableDetached {
				currentReview.validation(replacingByEnv: replacing, skippingByEnv: skipping)
			}
			guard !Task.isCancelled else { return }
			cachedValidation = summary
			isValidating = false
		}
		.task(id: completedReceipt != nil && undoStatus == nil && !undoExpired) {
			guard let receipt = completedReceipt, receipt.changed, undoStatus == nil, !undoExpired else { return }
			do { try await undoTimer.wait() } catch { return }
			if completedReceipt != nil && undoStatus == nil {
				undoExpired = true
				completedReceipt = nil
			}
		}
		.onChange(of: store.valueAccess.hideGeneration) { _, _ in hideValues() }
		.onChange(of: isObscured) { _, obscured in if obscured { hideValues() } }
		.onChange(of: store.isUnlocked) { _, unlocked in if !unlocked { close() } }
		.onChange(of: store.selectedProjectId) { _, id in if id != review.projectId { close() } }
		.onChange(of: store.selectedAccount) { _, _ in close() }
		.onChange(of: store.isShowingAccountPage) { _, showing in if showing { close() } }
		.onDisappear {
			activeTask?.cancel()
			activeTask = nil
			replacingByEnv.removeAll()
			skippingByEnv.removeAll()
			completedReceipt = nil
			cachedValidation = nil
			hideValues()
		}
	}

	private func hideValues() {
		revealGeneration += 1
		revealed = false
	}

	private func close() {
		activeTask?.cancel()
		activeTask = nil
		hideValues()
		dismiss()
	}

	private var header: some View {
		HStack(alignment: .top, spacing: 12) {
			VStack(alignment: .leading, spacing: 3) {
				Text("Review multi-environment import")
					.font(.system(size: 16, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
				Text("\(review.source.name) → \(review.environments.map(VaultProject.displayName(for:)).joined(separator: ", "))")
					.font(.system(size: 12))
					.foregroundStyle(VaultPalette.textSecondary)
					.lineLimit(1)
					.truncationMode(.middle)
			}
			Spacer()
			Button(revealed ? "Hide values" : "Reveal values") {
				if revealed {
					hideValues()
				} else {
					guard !isObscured, !isApplying, !isCompleted else { return }
					revealGeneration += 1
					let expectedRevealGen = revealGeneration
					let expectedHideGen = store.valueAccess.hideGeneration
					store.valueAccess.reveal {
						guard revealGeneration == expectedRevealGen,
							store.valueAccess.hideGeneration == expectedHideGen,
							!isObscured,
							!isApplying,
							!isCompleted,
							store.isUnlocked
						else { return }
						revealed = true
					}
				}
			}
			.buttonStyle(.link)
			.font(.system(size: 11.5))
			.disabled(isObscured || isApplying || isCompleted)
			VaultSheetCloseButton { close() }
		}
		.padding(.horizontal, 20)
		.padding(.vertical, 14)
	}

	@ViewBuilder
	private func environmentSection(_ env: String, envReview: EnvFileImportReview) -> some View {
		let envValidation = validation.perEnvironment[env] ?? .empty
		let replacing = replacingByEnv[env] ?? []
		let skipping = skippingByEnv[env] ?? []
		let outcome = envReview.outcome(replacing: replacing, skipping: skipping)
		let isProd = MultiEnvImportReview.isProductionClassEnvironment(env, sensitiveEnvironments: review.sensitiveEnvironments)

		LazyVStack(alignment: .leading, spacing: 8) {
			HStack {
				Text(VaultProject.displayName(for: env))
					.font(.system(size: 13, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
				if isProd {
					Text("Production")
						.font(.system(size: 10, weight: .semibold))
						.padding(.horizontal, 6)
						.padding(.vertical, 2)
						.background(Capsule().fill(Color.orange.opacity(0.18)))
						.foregroundStyle(Color.orange)
				}
				Spacer()
				Text(outcome.summary)
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.textTertiary)
			}
			if let schemaError = envValidation.schemaError {
				VaultInlineWarning(text: schemaError)
			}
			if !envValidation.generalBlocking.isEmpty {
				VStack(alignment: .leading, spacing: 4) {
					ForEach(envValidation.generalBlocking.indices, id: \.self) { index in
						Text(envValidation.generalBlocking[index].message)
							.font(.system(size: 11))
							.foregroundStyle(VaultPalette.redText)
							.fixedSize(horizontal: false, vertical: true)
					}
				}
			}
			if let fallbackText = VaultSchemaWriteGate.formatFallbackWarning(
				environment: env,
				droppedKeys: envValidation.fallbackDroppedKeys
			) {
				VaultInlineWarning(text: fallbackText)
			}
			ForEach(envReview.rows) { row in
				rowView(row, env: env, envReview: envReview, envValidation: envValidation)
			}
		}
		.padding(12)
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.neutralTint.opacity(0.35)))
		.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
	}

	@ViewBuilder
	private func rowView(
		_ row: EnvFileImportReview.Row,
		env: String,
		envReview: EnvFileImportReview,
		envValidation: EnvFileImportReview.ValidationSummary
	) -> some View {
		let isReplacing = replacingByEnv[env]?.contains(row.key) == true
		let isSkipping = skippingByEnv[env]?.contains(row.key) == true
		let problems = envValidation.blockingByKey[row.key] ?? []

		VStack(alignment: .leading, spacing: 3) {
			HStack(spacing: 8) {
				Text(row.key)
					.font(VaultTypography.tabular(11.5))
					.foregroundStyle(VaultPalette.textPrimary)
				Text(row.change.rawValue)
					.font(.system(size: 10.5, weight: .medium))
					.foregroundStyle(row.change == .blocked ? VaultPalette.redText : VaultPalette.textTertiary)
				Spacer()
				if revealed, !isObscured, let value = review.imported.secrets[row.key] {
					Text(value)
						.font(VaultTypography.tabular(11))
						.foregroundStyle(VaultPalette.textSecondary)
						.lineLimit(1)
						.truncationMode(.middle)
				} else {
					Text("••••••••")
						.font(VaultTypography.tabular(11))
						.foregroundStyle(VaultPalette.textFaint)
				}
				if !isCompleted {
					if row.change == .changed {
						Toggle("Replace", isOn: Binding(
							get: { isReplacing },
							set: { on in
								var set = replacingByEnv[env] ?? []
								if on { set.insert(row.key) } else { set.remove(row.key) }
								replacingByEnv[env] = set
							}
						))
						.toggleStyle(.checkbox)
						.font(.system(size: 11))
					} else if row.change == .added {
						Toggle("Include", isOn: Binding(
							get: { !isSkipping },
							set: { include in
								var set = skippingByEnv[env] ?? []
								if include { set.remove(row.key) } else { set.insert(row.key) }
								skippingByEnv[env] = set
							}
						))
						.toggleStyle(.checkbox)
						.font(.system(size: 11))
					}
				}
			}
			ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
				Text(problem.message)
					.font(.system(size: 10.5))
					.foregroundStyle(VaultPalette.redText)
			}
		}
	}

	private var productionConfirmationBox: some View {
		let targets = review.productionTargetEnvironments.map(VaultProject.displayName(for:)).joined(separator: ", ")
		return Toggle(isOn: $confirmedProduction) {
			VStack(alignment: .leading, spacing: 2) {
				Text("Confirm Production-class update (\(targets))")
					.font(.system(size: 12, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
				Text("This atomic import modifies a Production or sensitive environment alongside your other selected environments.")
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.textSecondary)
			}
		}
		.toggleStyle(.checkbox)
		.padding(12)
		.background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.08)))
		.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.4), lineWidth: 1))
	}

	private func completionBanner(environmentCount: Int, receipt: EnvironmentChangeReceipt?) -> some View {
		HStack {
			Text(undoStatus ?? "Imported atomically into \(environmentCount) environments.")
				.font(.system(size: 12, weight: .medium))
				.foregroundStyle(VaultPalette.textPrimary)
			Spacer()
			if let receipt, undoStatus == nil && receipt.changed && !undoExpired {
				Button("Undo all") {
					guard activeTask == nil else { return }
					isApplying = true
					activeTask = Task {
						defer {
							isApplying = false
							activeTask = nil
						}
						let outcome = await store.undoEnvironmentChange(receipt)
						guard !Task.isCancelled else { return }
						switch outcome {
						case .saved: undoStatus = "Undid all \(receipt.environments.count) environments."
						case .changed: undoStatus = "Could not undo because an environment changed since import."
						case .unavailable: undoStatus = "Could not undo right now."
						case .failed(let msg): undoStatus = msg
						}
						completedReceipt = nil
					}
				}
				.buttonStyle(.link)
				.disabled(isApplying)
			}
		}
		.padding(10)
		.background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.1)))
	}

	private var footer: some View {
		VaultSheetFooter {
			Text(validation.totalOutcome.summary)
				.font(.system(size: 11))
				.foregroundStyle(VaultPalette.textTertiary)
		} actions: {
			VaultBarButton(title: !isCompleted ? "Cancel" : "Done", height: 30) { close() }
				.keyboardShortcut(.cancelAction)
			if !isCompleted {
				VaultBarButton(
					title: isApplying ? "Applying…" : "Apply to \(review.environments.count) environments",
					shortcut: "⏎",
					filled: true,
					disabled: !canApply,
					height: 30
				) {
					apply()
				}
				.keyboardShortcut(.defaultAction)
			}
		}
	}

	private func apply() {
		guard canApply, activeTask == nil else { return }
		hideValues()
		isApplying = true
		failure = nil
		activeTask = Task {
			defer {
				isApplying = false
				activeTask = nil
			}
			let result = await store.applyMultiEnvImport(
				review,
				replacingByEnv: replacingByEnv,
				skippingByEnv: skippingByEnv,
				confirmedProduction: confirmedProduction
			)
			guard !Task.isCancelled else { return }
			switch result {
			case .success(let receipt):
				completedEnvironmentCount = receipt.environments.count
				completedReceipt = receipt.changed ? receipt : nil
			case .failure(let error):
				failure = error.description(for: review.source)
			}
		}
	}
}
