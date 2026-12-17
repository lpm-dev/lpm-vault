import SwiftUI
import UserNotifications

/// Sessions panel showing open approval windows, nested active DB/API broker
/// sessions, persistent Security Alerts (with Acknowledge & Release Held Binding),
/// and the secret-free session activity log.
struct VaultSessionsSheet: View {
	@Bindable var store: VaultStore
	@Environment(\.dismiss) private var dismiss

	@State private var selectedTab: Tab = .active
	@State private var logEntries: [AgentSessionLogEntry] = []
	@State private var logError: String?
	@State private var isLoadingLog = false

	enum Tab: String, CaseIterable, Identifiable {
		case active = "Windows & Sessions"
		case alerts = "Security Alerts"
		case log = "Activity Log"
		var id: String { rawValue }
	}

	private var snapshot: AgentManageSnapshot? { store.agentSnapshot }

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			header
			VaultHairline()

			HStack(spacing: 12) {
				Picker("Section", selection: $selectedTab) {
					ForEach(Tab.allCases) { tab in
						Text(tabTitle(tab)).tag(tab)
					}
				}
				.pickerStyle(.segmented)
				.labelsHidden()

				Spacer()

				VaultBarButton(
					systemImage: "arrow.clockwise",
					title: store.isRefreshingAgentState ? "Refreshing…" : "Refresh",
					disabled: store.isRefreshingAgentState,
					height: 26
				) {
					Task {
						await store.refreshAgentState()
						if selectedTab == .log { await loadLog() }
					}
				}
			}
			.padding(.horizontal, 20)
			.padding(.vertical, 12)

			if let error = store.agentManageError {
				VaultInlineWarning(text: error)
					.padding(.horizontal, 20)
					.padding(.bottom, 8)
			}

			VaultHairline()

			ScrollView {
				VStack(alignment: .leading, spacing: 14) {
					switch selectedTab {
					case .active:
						activeWindowsAndSessions
					case .alerts:
						alertsSection
					case .log:
						activityLogSection
					}
				}
				.padding(20)
			}

			VaultSheetFooter {
				if let snapshot, snapshot.hasOpenApprovalsOrSessions {
					VaultBarButton(title: "End All Windows & Sessions") {
						Task {
							await store.revokeAllAgentWindows()
							await store.revokeAllAgentSessions()
						}
					}
					.accessibilityIdentifier("sessions-end-all")
				}
			} actions: {
				VaultBarButton(title: "Done", filled: true) { dismiss() }
					.keyboardShortcut(.escape, modifiers: [])
			}
		}
		.frame(width: 680, height: 560)
		.background(VaultPalette.content)
		.task {
			await store.refreshAgentState()
		}
		.onChange(of: selectedTab) { _, tab in
			if tab == .log { Task { await loadLog() } }
		}
	}

	private var header: some View {
		HStack {
			VStack(alignment: .leading, spacing: 3) {
				Text("Active Sessions & Approvals")
					.font(.system(size: 16, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
				Text("Live approval windows, database & API broker sessions, and security alerts from LPM Vault Agent.")
					.font(.system(size: 12))
					.foregroundStyle(VaultPalette.textTertiary)
			}
			Spacer()
			VaultSheetCloseButton { dismiss() }
		}
		.padding(.horizontal, 20)
		.padding(.vertical, 14)
	}

	private func tabTitle(_ tab: Tab) -> String {
		switch tab {
		case .active:
			let count = (snapshot?.windows.count ?? 0) + (snapshot?.sessions.count ?? 0)
			return count > 0 ? "Windows & Sessions (\(count))" : "Windows & Sessions"
		case .alerts:
			let unread = snapshot?.unacknowledgedAlertCount ?? 0
			return unread > 0 ? "Security Alerts (\(unread))" : "Security Alerts"
		case .log:
			return "Activity Log"
		}
	}

	@ViewBuilder
	private var activeWindowsAndSessions: some View {
		let windows = snapshot?.windows ?? []
		let sessions = snapshot?.sessions ?? []
		if windows.isEmpty, sessions.isEmpty {
			emptyState(
				symbol: "checkmark.shield",
				title: "No open approval windows or broker sessions",
				detail: "When a CLI command accesses a protected project, its window and nested database or API sessions appear here."
			)
		} else {
			if !windows.isEmpty {
				Text("APPROVAL WINDOWS").vaultSectionLabel()
				ForEach(windows) { window in
					windowCard(window, nestedSessions: sessions.filter {
						$0.vaultId == window.vaultId && $0.environmentClass == window.environmentClass && $0.appLabel == window.appLabel
					})
				}
			}

			let matchedSessionIds = Set(windows.flatMap { window in
				sessions.filter {
					$0.vaultId == window.vaultId && $0.environmentClass == window.environmentClass && $0.appLabel == window.appLabel
				}.map(\.sessionId)
			})
			let standaloneSessions = sessions.filter { !matchedSessionIds.contains($0.sessionId) }
			if !standaloneSessions.isEmpty {
				Text("BROKER SESSIONS").vaultSectionLabel()
				ForEach(standaloneSessions) { session in
					sessionRow(session)
						.padding(12)
						.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
						.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
				}
			}
		}
	}

	private func windowCard(_ window: AgentApprovalWindowSummary, nestedSessions: [AgentActiveSessionSummary]) -> some View {
		let projectName = store.projects.first { $0.id == window.vaultId }?.name ?? window.vaultId
		return VStack(alignment: .leading, spacing: 10) {
			HStack(alignment: .top, spacing: 10) {
				VStack(alignment: .leading, spacing: 3) {
					HStack(spacing: 6) {
						Text(window.appLabel)
							.font(.system(size: 13, weight: .semibold))
							.foregroundStyle(VaultPalette.textPrimary)
						if let qualifier = window.agentQualifier, !qualifier.isEmpty {
							Text("· \(qualifier)")
								.font(.system(size: 12))
								.foregroundStyle(VaultPalette.textSecondary)
						}
						Text(window.environmentClass)
							.font(.system(size: 10.5, weight: .medium))
							.foregroundStyle(window.environmentClass == "live" ? VaultPalette.redText : VaultPalette.textSecondary)
							.padding(.horizontal, 6)
							.padding(.vertical, 2)
							.background(RoundedRectangle(cornerRadius: 4).fill(window.environmentClass == "live" ? VaultPalette.redTint : VaultPalette.neutralTint))
					}
					Text(projectName)
						.font(.system(size: 12))
						.foregroundStyle(VaultPalette.textSecondary)
					Text("Approved \(formatTime(window.approvedAtMs)) · Last used \(formatTime(window.lastUsedAtMs)) · Ends by \(formatTime(min(window.idleExpiresAtMs, window.hardExpiresAtMs)))")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textTertiary)
				}

				Spacer()

				VaultBarButton(title: "End", height: 24) {
					Task { await store.revokeAgentWindow(window.windowId) }
				}
			}

			if !nestedSessions.isEmpty {
				VaultHairline()
				VStack(alignment: .leading, spacing: 8) {
					ForEach(nestedSessions) { session in
						sessionRow(session)
					}
				}
				.padding(.leading, 12)
			}
		}
		.padding(12)
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
		.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
	}

	private func sessionRow(_ session: AgentActiveSessionSummary) -> some View {
		HStack(alignment: .top, spacing: 8) {
			VStack(alignment: .leading, spacing: 2) {
				HStack(spacing: 6) {
					Text(session.commandLabel ?? "Broker session")
						.font(VaultTypography.tabular(11.5))
						.foregroundStyle(VaultPalette.textPrimary)
					Text("(\(VaultProject.displayName(for: session.environment)))")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textTertiary)
				}
				if let root = session.projectRoot, !root.isEmpty {
					Text((root as NSString).abbreviatingWithTildeInPath)
						.font(VaultTypography.tabular(11))
						.foregroundStyle(VaultPalette.textTertiary)
						.lineLimit(1)
						.truncationMode(.middle)
				}
				HStack(spacing: 10) {
					if session.pgBindingCount > 0 {
						Text("\(session.pgBindingCount) DB")
					}
					if session.httpBindingCount > 0 {
						Text("\(session.httpBindingCount) API")
					}
					if !session.touchedDatabases.isEmpty {
						Text("Databases: \(session.touchedDatabases.joined(separator: ", "))")
					}
					let totalUses = session.bindingUseCounts.values.reduce(0, +)
					if totalUses > 0 {
						Text("\(Int(totalUses).counted("request"))")
					}
				}
				.font(.system(size: 11))
				.foregroundStyle(VaultPalette.textSecondary)
			}

			Spacer()

			VaultBarButton(title: "End Session", height: 22) {
				Task { await store.revokeAgentSession(session.sessionId) }
			}
		}
	}

	@ViewBuilder
	private var alertsSection: some View {
		let alerts = snapshot?.alerts ?? []
		if alerts.isEmpty {
			emptyState(
				symbol: "bell.badge",
				title: "No security alerts",
				detail: "Mismatch attempts, held credentials, and certificate pin changes appear here until you review them."
			)
		} else {
			ForEach(alerts) { alert in
				VStack(alignment: .leading, spacing: 8) {
					HStack(alignment: .top, spacing: 10) {
						Image(systemName: alert.acknowledged ? "checkmark.circle" : "exclamationmark.shield.fill")
							.foregroundStyle(alert.acknowledged ? VaultPalette.textTertiary : VaultPalette.redText)
						VStack(alignment: .leading, spacing: 3) {
							Text(alert.summary)
								.font(.system(size: 12.5, weight: alert.acknowledged ? .regular : .semibold))
								.foregroundStyle(VaultPalette.textPrimary)
							Text("\(alert.kind) · \(formatTime(alert.timestampMs))")
								.font(.system(size: 11))
								.foregroundStyle(VaultPalette.textTertiary)
						}
						Spacer()
					}

					HStack(spacing: 8) {
						if !alert.acknowledged {
							VaultBarButton(title: "Mark Read", height: 24) {
								Task { await store.acknowledgeAgentAlert(alert.alertId) }
							}
						}
						if alert.holdsBinding, let bindingId = alert.bindingId {
							VaultBarButton(title: "Release Held Binding", filled: true, height: 24) {
								Task { await store.releaseHeldBinding(vaultId: alert.vaultId, bindingId: bindingId) }
							}
						}
					}
				}
				.padding(12)
				.background(RoundedRectangle(cornerRadius: 8).fill(alert.acknowledged ? VaultPalette.card : VaultPalette.redTint.opacity(0.6)))
				.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
			}
		}
	}

	@ViewBuilder
	private var activityLogSection: some View {
		if isLoadingLog {
			ProgressView("Loading session activity…")
				.frame(maxWidth: .infinity, alignment: .center)
				.padding(.vertical, 24)
		} else if let logError {
			VaultInlineWarning(text: logError)
		} else if logEntries.isEmpty {
			emptyState(
				symbol: "list.bullet.rectangle",
				title: "No broker activity recorded yet",
				detail: "Secret-free entries show binding, host, method, path prefix, status class, bytes, duration, and outcome."
			)
		} else {
			ForEach(Array(logEntries.enumerated()), id: \.offset) { _, entry in
				HStack(spacing: 8) {
					Text(formatTime(entry.timestampMs))
						.font(VaultTypography.tabular(10.5))
						.foregroundStyle(VaultPalette.textTertiary)
					Text(entry.bindingKey ?? entry.kind)
						.font(VaultTypography.tabular(11))
						.foregroundStyle(VaultPalette.textPrimary)
					if let host = entry.host {
						Text(host)
							.font(VaultTypography.tabular(11))
							.foregroundStyle(VaultPalette.textSecondary)
					}
					if let method = entry.method, let path = entry.pathPrefix {
						Text("\(method) \(path)")
							.font(VaultTypography.tabular(11))
							.foregroundStyle(VaultPalette.textSecondary)
							.lineLimit(1)
							.truncationMode(.middle)
					}
					Spacer()
					if let status = entry.statusClass {
						Text("\(status)")
							.font(VaultTypography.tabular(10.5))
							.foregroundStyle(VaultPalette.textSecondary)
					}
					Text(entry.outcome)
						.font(.system(size: 10.5, weight: .medium))
						.foregroundStyle(entry.outcome == "substituted" || entry.outcome == "ok" ? VaultPalette.greenTintText : VaultPalette.orangeTintText)
				}
				.padding(.vertical, 5)
				.padding(.horizontal, 10)
				.background(RoundedRectangle(cornerRadius: 6).fill(VaultPalette.card))
			}
		}
	}

	private func emptyState(symbol: String, title: String, detail: String) -> some View {
		VStack(spacing: 8) {
			Image(systemName: symbol)
				.font(.system(size: 24))
				.foregroundStyle(VaultPalette.textFaint)
			Text(title)
				.font(.system(size: 13.5, weight: .semibold))
				.foregroundStyle(VaultPalette.textPrimary)
			Text(detail)
				.font(.system(size: 12))
				.foregroundStyle(VaultPalette.textTertiary)
				.multilineTextAlignment(.center)
				.frame(maxWidth: 420)
		}
		.frame(maxWidth: .infinity)
		.padding(.vertical, 40)
	}

	private func loadLog() async {
		isLoadingLog = true
		logError = nil
		defer { isLoadingLog = false }
		switch await store.fetchSessionLog(vaultId: store.selectedProjectId, limit: 200) {
		case .success(let entries):
			logEntries = entries
		case .failure(let err):
			logError = VaultStore.describeAgentManageError(err)
		}
	}

	private func formatTime(_ ms: UInt64) -> String {
		let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
		return date.formatted(date: .omitted, time: .shortened)
	}
}

/// One-time helper onboarding sheet shown before `SMAppService.register()`,
/// explaining macOS's "Background Items Added" banner and requesting notification
/// permission for security alerts (routine use notifications stay off by default).
struct AgentOnboardingSheet: View {
	@Bindable var store: VaultStore
	@Environment(\.dismiss) private var dismiss

	@State private var registrationError: String?
	@State private var isEnabling = false
	@State private var needsSystemSettingsApproval = false

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			VStack(alignment: .leading, spacing: 14) {
				HStack(spacing: 10) {
					Image(systemName: "shield.lefthalf.filled.badge.checkmark")
						.font(.system(size: 26))
						.foregroundStyle(VaultPalette.accentForeground)
					VStack(alignment: .leading, spacing: 2) {
						Text("Enable LPM Vault Agent")
							.font(.system(size: 17, weight: .semibold))
							.foregroundStyle(VaultPalette.textPrimary)
						Text("Keeps hidden secrets and brokered credentials out of AI agents.")
							.font(.system(size: 12.5))
							.foregroundStyle(VaultPalette.textSecondary)
					}
				}

				VStack(alignment: .leading, spacing: 8) {
					bullet("Background Items Added",
						"macOS will show a “Background Items Added” notification for “LPM Vault Agent”. That’s expected — it lets the LPM CLI talk to Vault without exposing raw secrets to child processes.")
					bullet("Security alerts only",
						"Routine CLI use never sends notifications. LPM Vault Agent only notifies you about security alerts (blocked mismatches or certificate pin changes). If notifications are turned off, alerts still appear in the Sessions panel.")
				}
				.padding(12)
				.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
				.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))

				if needsSystemSettingsApproval {
					VaultInlineWarning(text: "macOS requires your approval in System Settings → General → Login Items & Extensions → LPM Vault Agent.")
				}

				if let registrationError {
					VaultInlineWarning(text: registrationError)
				}
			}
			.padding(22)

			VaultSheetFooter {
				if needsSystemSettingsApproval {
					VaultBarButton(title: "Open Login Items…") {
						AgentRegistrationService.shared.openLoginItemsSettings()
					}
				}
			} actions: {
				VaultBarButton(title: "Not Now", disabled: isEnabling) {
					store.markAgentOnboardingCompleted()
					dismiss()
				}
				VaultBarButton(title: isEnabling ? "Enabling…" : "Enable Helper", filled: true, disabled: isEnabling) {
					enableHelper()
				}
				.keyboardShortcut(.defaultAction)
				.accessibilityIdentifier("agent-onboarding-enable")
			}
		}
		.frame(width: 480)
		.background(VaultPalette.content)
	}

	private func bullet(_ title: String, _ detail: String) -> some View {
		VStack(alignment: .leading, spacing: 2) {
			Text(title)
				.font(.system(size: 12, weight: .semibold))
				.foregroundStyle(VaultPalette.textPrimary)
			Text(detail)
				.font(.system(size: 11.5))
				.foregroundStyle(VaultPalette.textSecondary)
				.fixedSize(horizontal: false, vertical: true)
		}
	}

	private func enableHelper() {
		isEnabling = true
		registrationError = nil
		Task {
			defer { isEnabling = false }
			_ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
			do {
				let status = try AgentRegistrationService.shared.registerIfNeeded()
				if status == .requiresApproval {
					needsSystemSettingsApproval = true
					return
				}
				store.markAgentOnboardingCompleted()
				await store.refreshAgentState()
				dismiss()
			} catch {
				registrationError = error.localizedDescription
			}
		}
	}
}
