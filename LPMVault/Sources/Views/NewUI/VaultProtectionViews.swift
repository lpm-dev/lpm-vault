import SwiftUI

/// Per-key protection badge shown on protected projects:
/// - Hidden: "your app gets it; agents don't see it"
/// - Through LPM: "your app gets a stand-in; LPM adds the real one as it leaves your Mac"
/// - Public: "Visible to your app and AI agents"
struct VaultKeyProtectionBadge: View {
	let kind: VaultKeyProtectionBadgeKind
	var compact = false

	private var tintBackground: Color {
		switch kind {
		case .hidden: VaultPalette.neutralTint
		case .throughLPM: VaultPalette.greenTint
		case .publicValue: VaultPalette.publicTint
		}
	}

	private var tintForeground: Color {
		switch kind {
		case .hidden: VaultPalette.textSecondary
		case .throughLPM: VaultPalette.greenTintText
		case .publicValue: VaultPalette.publicText
		}
	}

	var body: some View {
		HStack(spacing: 4) {
			Image(systemName: kind.symbol)
				.font(.system(size: compact ? 10.5 : 9.5, weight: .semibold))
			if !compact {
				Text(kind.label)
					.font(.system(size: 10.5, weight: .medium))
					.lineLimit(1)
			}
		}
		.foregroundStyle(tintForeground)
		.padding(.horizontal, compact ? 4 : 6)
		.padding(.vertical, compact ? 2 : 2.5)
		.background(RoundedRectangle(cornerRadius: 5).fill(tintBackground))
		.help("\(kind.label): \(kind.helpText)")
		.accessibilityElement(children: .ignore)
		.accessibilityLabel("\(kind.label): \(kind.helpText)")
	}
}

/// One-click banner on unprotected projects that turns secret hiding on.
struct VaultEnableHidingCard: View {
	let projectName: String
	let cliVersionWarning: String?
	let isBusy: Bool
	let onEnable: () -> Void
	let onDismiss: () -> Void

	var body: some View {
		HStack(alignment: .center, spacing: 12) {
			Image(systemName: "eye.slash.circle.fill")
				.font(.system(size: 16))
				.foregroundStyle(VaultPalette.accentForeground)
				.accessibilityHidden(true)

			VStack(alignment: .leading, spacing: 2) {
				Text("Hide \(projectName.escapingDirectionControls)’s secrets from AI agents")
					.font(.system(size: 12.5, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
				Text(cliVersionWarning
					?? "All keys start hidden by default. Needs LPM CLI \(VaultStore.minimumProtectionCLIVersion) or newer.")
					.font(.system(size: 11.5))
					.foregroundStyle(cliVersionWarning != nil ? VaultPalette.orangeTintText : VaultPalette.textSecondary)
					.fixedSize(horizontal: false, vertical: true)
			}

			Spacer(minLength: 8)

			VaultBarButton(title: isBusy ? "Enabling…" : "Turn On Hiding", filled: true, disabled: isBusy, height: 26, action: onEnable)
				.accessibilityIdentifier("vault-enable-hiding-button")

			VaultRowIconButton(systemImage: "xmark", help: "Not now", compact: true, action: onDismiss)
		}
		.padding(.horizontal, 16)
		.padding(.vertical, 10)
		.background(VaultPalette.card)
		.overlay(alignment: .bottom) { VaultHairline() }
	}
}

/// Batch review banner for newly added keys that look like non-secret settings
/// or are suggested by `lpm.json` (`lpm.json` hints start unchecked until reviewed).
struct VaultReviewNewKeysBanner: View {
	let suggestions: [VaultKeyReviewSuggestion]
	let environmentName: String
	let isBusy: Bool
	let onMakePublic: (Set<String>) -> Void
	let onKeepHidden: ([String]) -> Void

	@State private var deselectedKeys: Set<String> = []
	@State private var initializedKeys: Set<String> = []
	@State private var expanded = false

	private var effectiveSelection: Set<String> {
		let currentKeys = Set(suggestions.map(\.key))
		// Uninitialized `lpm.json` schema hints default to unchecked until explicitly picked.
		var excluded = deselectedKeys
		for item in suggestions where item.fromSchemaHint && !initializedKeys.contains(item.key) {
			excluded.insert(item.key)
		}
		return currentKeys.subtracting(excluded)
	}

	private func collapsedPreview(selection: Set<String>) -> String {
		let selected = suggestions.filter { selection.contains($0.key) }.map(\.key)
		let shown = selected.prefix(3)
		if shown.isEmpty {
			return "Review suggested keys before marking any public. Keys from lpm.json start unchecked."
		}
		let extra = selected.count - shown.count
		let list = shown.joined(separator: ", ") + (extra > 0 ? ", +\(extra) more" : "")
		return "Selected to mark public: \(list). Expand to review or uncheck."
	}

	var body: some View {
		let selection = effectiveSelection
		VStack(alignment: .leading, spacing: 8) {
			HStack(spacing: 10) {
				Image(systemName: "sparkles")
					.font(.system(size: 13, weight: .semibold))
					.foregroundStyle(VaultPalette.accentForeground)
					.accessibilityHidden(true)

				VStack(alignment: .leading, spacing: 2) {
					Text("Review \(suggestions.count.counted("key")) in \(environmentName)")
						.font(.system(size: 12.5, weight: .semibold))
						.foregroundStyle(VaultPalette.textPrimary)
					Text(collapsedPreview(selection: selection))
						.font(.system(size: 11.5))
						.foregroundStyle(VaultPalette.textSecondary)
						.lineLimit(2)
				}

				Spacer(minLength: 8)

				Button(expanded ? "Hide List" : "Choose…") {
					expanded.toggle()
				}
				.buttonStyle(.plain)
				.font(.system(size: 12, weight: .medium))
				.foregroundStyle(VaultPalette.accentForeground)
				.vaultPointingHand()

				VaultBarButton(title: "Keep Hidden", disabled: isBusy, height: 26) {
					onKeepHidden(suggestions.map(\.key))
				}

				VaultBarButton(
					title: "Mark \(selection.count) Public",
					filled: true,
					disabled: isBusy || selection.isEmpty,
					height: 26
				) {
					onMakePublic(selection)
				}
				.accessibilityIdentifier("vault-review-mark-public")
			}

			if expanded {
				ScrollView {
					LazyVStack(alignment: .leading, spacing: 4) {
						ForEach(suggestions) { item in
							let isSelected = selection.contains(item.key)
							HStack(spacing: 8) {
								Toggle("Mark \(item.key) public", isOn: Binding(
									get: { isSelected },
									set: { checked in
										initializedKeys.insert(item.key)
										if checked {
											deselectedKeys.remove(item.key)
										} else {
											deselectedKeys.insert(item.key)
										}
									}
								))
								.labelsHidden()
								.toggleStyle(.checkbox)
								.accessibilityLabel("Mark \(item.key) public")

								Text(item.key)
									.font(VaultTypography.tabular(11.5, .medium))
									.foregroundStyle(VaultPalette.textPrimary)
								Text(item.reason)
									.font(.system(size: 11))
									.foregroundStyle(VaultPalette.textTertiary)
								Spacer(minLength: 0)
							}
						}
					}
					.padding(.top, 2)
				}
				.frame(maxHeight: 160)
			}
		}
		.padding(.horizontal, 16)
		.padding(.vertical, 10)
		.background(VaultPalette.accent.opacity(0.06))
		.overlay(alignment: .bottom) { VaultHairline() }
	}
}

/// Persistent security alert banner shown on a project whenever unacknowledged
/// broker alerts exist (visible even when macOS notification permission is denied).
struct VaultProjectSecurityAlertBanner: View {
	let alerts: [AgentSecurityAlert]
	let onOpenSessions: () -> Void

	var body: some View {
		if let latest = alerts.first {
			HStack(spacing: 10) {
				Image(systemName: "exclamationmark.shield.fill")
					.font(.system(size: 14, weight: .semibold))
					.foregroundStyle(VaultPalette.redText)
					.accessibilityHidden(true)

				VStack(alignment: .leading, spacing: 2) {
					Text(alerts.count == 1
						? "Security alert from LPM Vault Agent"
						: "\(alerts.count) unread security alerts from LPM Vault Agent")
						.font(.system(size: 12.5, weight: .semibold))
						.foregroundStyle(VaultPalette.redText)
					Text(latest.summary.escapingDirectionControls)
						.font(.system(size: 11.5))
						.foregroundStyle(VaultPalette.textPrimary)
						.lineLimit(2)
				}

				Spacer(minLength: 8)

				VaultBarButton(title: "Review in Sessions…", height: 26, action: onOpenSessions)
					.accessibilityIdentifier("vault-security-alert-review")
			}
			.padding(.horizontal, 16)
			.padding(.vertical, 10)
			.background(VaultPalette.redTint)
			.overlay(alignment: .bottom) { VaultHairline() }
		}
	}
}
