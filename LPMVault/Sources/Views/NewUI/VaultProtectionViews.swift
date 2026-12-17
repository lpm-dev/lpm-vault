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
				Text("Hide \(projectName)’s secrets from AI agents")
					.font(.system(size: 12.5, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
				Text(cliVersionWarning
					?? "Masks secret output and blocks raw reads from AI agents. Needs LPM CLI \(VaultStore.minimumProtectionCLIVersion) or newer.")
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
/// or are marked public in `lpm.json`.
struct VaultReviewNewKeysBanner: View {
	let suggestions: [VaultKeyReviewSuggestion]
	let environmentName: String
	let isBusy: Bool
	let onMakePublic: (Set<String>) -> Void
	let onKeepHidden: ([String]) -> Void

	@State private var selectedKeys: Set<String> = []
	@State private var expanded = false

	private var effectiveSelection: Set<String> {
		selectedKeys.isEmpty ? Set(suggestions.map(\.key)) : selectedKeys.intersection(Set(suggestions.map(\.key)))
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 8) {
			HStack(spacing: 10) {
				Image(systemName: "sparkles")
					.font(.system(size: 13, weight: .semibold))
					.foregroundStyle(VaultPalette.accentForeground)
					.accessibilityHidden(true)

				VStack(alignment: .leading, spacing: 2) {
					Text("Review \(suggestions.count.counted("new key")) in \(environmentName)")
						.font(.system(size: 12.5, weight: .semibold))
						.foregroundStyle(VaultPalette.textPrimary)
					Text("These keys look like non-secret settings. New keys start hidden until you mark them public.")
						.font(.system(size: 11.5))
						.foregroundStyle(VaultPalette.textSecondary)
				}

				Spacer(minLength: 8)

				Button(expanded ? "Hide List" : "Choose…") {
					if selectedKeys.isEmpty {
						selectedKeys = Set(suggestions.map(\.key))
					}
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
					title: "Mark \(effectiveSelection.count) Public",
					filled: true,
					disabled: isBusy || effectiveSelection.isEmpty,
					height: 26
				) {
					onMakePublic(effectiveSelection)
				}
				.accessibilityIdentifier("vault-review-mark-public")
			}

			if expanded {
				VStack(alignment: .leading, spacing: 4) {
					ForEach(suggestions) { item in
						let isSelected = effectiveSelection.contains(item.key)
						HStack(spacing: 8) {
							Toggle("", isOn: Binding(
								get: { isSelected },
								set: { checked in
									var next = effectiveSelection
									if checked { next.insert(item.key) } else { next.remove(item.key) }
									selectedKeys = next
								}
							))
							.labelsHidden()
							.toggleStyle(.checkbox)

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
					Text(latest.summary)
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
