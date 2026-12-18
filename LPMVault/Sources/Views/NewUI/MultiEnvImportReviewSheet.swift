import SwiftUI

/// Grouped per-environment review sheet for atomic multi-environment bulk
/// imports, with Touch ID reveal, schema/broker blocking diagnostics, explicit
/// Production-class confirmation, and atomic Undo.
struct MultiEnvImportReviewSheet: View {
	@Bindable var store: VaultStore
	@State private var review: MultiEnvImportReview
	@Environment(\.dismiss) private var dismiss

	@State private var replacingByEnv: [String: Set<String>] = [:]
	@State private var skippingByEnv: [String: Set<String>] = [:]
	@State private var confirmedProduction = false
	@State private var revealed = false
	@State private var isApplying = false
	@State private var failure: String?
	@State private var completedReceipt: EnvironmentChangeReceipt?
	@State private var undoStatus: String?

	init(store: VaultStore, review: MultiEnvImportReview) {
		_store = Bindable(wrappedValue: store)
		_review = State(initialValue: review)
	}

	private var validation: MultiEnvImportReview.ValidationSummary {
		review.validation(replacingByEnv: replacingByEnv, skippingByEnv: skippingByEnv)
	}

	private var canApply: Bool {
		!isApplying
			&& completedReceipt == nil
			&& !validation.isBlocked
			&& validation.totalOutcome.changes > 0
			&& (!review.requiresProductionConfirmation || confirmedProduction)
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			header
			VaultHairline()
			ScrollView {
				VStack(alignment: .leading, spacing: 14) {
					if let preflightError = validation.preflightError {
						VaultInlineWarning(text: preflightError)
					}
					if let failure {
						VaultInlineWarning(text: failure)
					}
					if let receipt = completedReceipt {
						completionBanner(receipt)
					}
					ForEach(review.environments, id: \.self) { env in
						if let envReview = review.perEnvironment[env] {
							environmentSection(env, envReview: envReview)
						}
					}
					if review.requiresProductionConfirmation && completedReceipt == nil {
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
		.onChange(of: store.valueAccess.hideGeneration) { _, _ in revealed = false }
		.onChange(of: store.isUnlocked) { _, unlocked in if !unlocked { dismiss() } }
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
					revealed = false
				} else {
					store.valueAccess.reveal { revealed = true }
				}
			}
			.buttonStyle(.link)
			.font(.system(size: 11.5))
			VaultSheetCloseButton { dismiss() }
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

		VStack(alignment: .leading, spacing: 8) {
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
				if revealed, let value = review.imported.secrets[row.key] {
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
				if completedReceipt == nil {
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

	private func completionBanner(_ receipt: EnvironmentChangeReceipt) -> some View {
		HStack {
			Text(undoStatus ?? "Imported atomically into \(receipt.environments.count) environments.")
				.font(.system(size: 12, weight: .medium))
				.foregroundStyle(VaultPalette.textPrimary)
			Spacer()
			if undoStatus == nil && receipt.changed {
				Button("Undo all") {
					Task {
						let outcome = await store.undoEnvironmentChange(receipt)
						switch outcome {
						case .saved: undoStatus = "Undid all \(receipt.environments.count) environments."
						case .changed: undoStatus = "Could not undo because an environment changed since import."
						case .unavailable: undoStatus = "Could not undo right now."
						case .failed(let msg): undoStatus = msg
						}
					}
				}
				.buttonStyle(.link)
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
			VaultBarButton(title: completedReceipt == nil ? "Cancel" : "Done", height: 30) { dismiss() }
				.keyboardShortcut(.cancelAction)
			if completedReceipt == nil {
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
		guard canApply else { return }
		isApplying = true
		failure = nil
		Task {
			defer { isApplying = false }
			let result = await store.applyMultiEnvImport(
				review,
				replacingByEnv: replacingByEnv,
				skippingByEnv: skippingByEnv,
				confirmedProduction: confirmedProduction
			)
			switch result {
			case .success(let receipt):
				completedReceipt = receipt
			case .failure(let error):
				failure = error.description(for: review.source)
			}
		}
	}
}
