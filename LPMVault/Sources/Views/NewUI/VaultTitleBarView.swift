import SwiftUI

struct VaultTitleBarView: View {
	@Bindable var store: VaultStore
	@Environment(UpdateChecker.self) private var updateChecker
	let mode: VaultWorkspaceMode
	var sidebarVisible = true
	var onToggleSidebar: () -> Void = {}
	let onConnectCLI: () -> Void
	let onPull: () -> Void
	let onPush: () -> Void
	var isConnectSheetPresented = false
	/// Opens the Publish sheet, on a saved destination's review or for a new one.
	var onPublish: (PublishDestination?) -> Void = { _ in }
	/// Whether the menu of saved destinations shows under Publish….
	var showsPublishMenu: Binding<Bool> = .constant(false)
	/// Opens the project's All Keys, from its name in the breadcrumb.
	var onShowAllKeys: () -> Void = {}
	/// Opens the Active Sessions & Approvals panel.
	var onOpenSessions: () -> Void = {}

	private var project: VaultProject? { store.selectedProject }

	@State private var showsSyncMenu = false
	@State private var syncHovering = false
	@State private var appHovering = false
	@State private var projectHovering = false

	private enum SyncChoice: Hashable { case pull, push, signIn }

	private var syncLabel: String {
		if store.isSyncing { return "Syncing" }
		guard let project else { return store.isLoggedIn ? "Select project" : "Local" }
		switch store.syncStatus(for: project.id) {
		case .synced: return "Synced"
		case .localChanges: return "Local changes"
		case .neverSynced: return store.isLoggedIn ? "Not synced" : "Local"
		}
	}

	/// Gray while the vault is only local, amber while lpm.dev is behind, and
	/// green when it matches; the label always says which.
	private var syncColor: Color {
		guard let project, store.isLoggedIn else { return VaultPalette.textFaint }
		switch store.syncStatus(for: project.id) {
		case .synced: return VaultPalette.greenTintText
		case .localChanges, .neverSynced: return VaultPalette.warningMark
		}
	}

	/// What the sync state means, under it in the sync menu. `last` is when
	/// the project last synced under the selected account, and which way.
	static func syncExplanation(isLoggedIn: Bool, status: ProjectSyncStatus?, last: (date: Date, pushed: Bool)?) -> String {
		guard isLoggedIn else { return "Values stay on this Mac. Sign in to sync them with lpm.dev." }
		guard let status else { return "Choose a project to sync it." }
		let when = last.map { "\($0.pushed ? "push" : "pull"), \($0.date.formatted(date: .abbreviated, time: .shortened))" }
		switch status {
		case .synced:
			return when.map { "Matches lpm.dev as of the last \($0)." } ?? "Matches lpm.dev."
		case .localChanges:
			return when.map { "Changed on this Mac since the last \($0)." } ?? "Changed on this Mac since the last sync."
		case .neverSynced:
			return "Not pulled or pushed with this account yet."
		}
	}

	private var lockTitle: String {
		guard let seconds = store.autoLockCountdownSeconds else { return "Lock" }
		return "Lock \(seconds)s"
	}

	private var lockAccessibilityLabel: String {
		guard let seconds = store.autoLockCountdownSeconds else { return "Lock LPM Vault" }
		return "Lock LPM Vault, auto-lock in \(seconds) \(seconds == 1 ? "second" : "seconds")"
	}

	var body: some View {
		HStack(spacing: 6) {
			VaultTrafficLights()
			VaultBarButton(systemImage: "sidebar.left", borderless: true, active: false, action: onToggleSidebar)
				.keyboardShortcut("s", modifiers: [.control, .command])
				.help(sidebarVisible ? "Hide Sidebar (⌃⌘S)" : "Show Sidebar (⌃⌘S)")
				.accessibilityLabel(sidebarVisible ? "Hide sidebar" : "Show sidebar")
				.padding(.leading, 10)
			breadcrumb

			Spacer(minLength: 8)

			// Where the vault's state comes from, and reloading it, before the line;
			// what to do with the project after it.
			VaultBarButton(
				systemImage: "arrow.clockwise",
				borderless: true,
				disabled: store.isRefreshingLocalState || store.isChangingCliAccess
			) { Task { await store.refreshLocalState() } }
			.help("Reload from the Keychain, with any changes the LPM CLI made")
			.accessibilityLabel("Refresh")
			.accessibilityIdentifier("vault-refresh-local-state")

			syncMenu

			Rectangle()
				.fill(VaultPalette.divider)
				.frame(width: 1, height: 16)
				.padding(.horizontal, 4)
				.accessibilityHidden(true)

			if let project {
				VaultBarButton(systemImage: "link", title: "Connect CLI", borderless: true, active: isConnectSheetPresented, action: onConnectCLI)
					.help("Connect \(project.name) to the LPM CLI")
			}

			sessionsControl

			if let version = updateChecker.availableUpdateVersion {
				VaultBarButton(
					systemImage: "arrow.down.circle",
					title: "Update available",
					borderless: true,
					disabled: !updateChecker.canCheckForUpdates
				) {
					updateChecker.checkForUpdates()
				}
				.help("LPM Vault \(version) is available. Show update details.")
				.accessibilityIdentifier("vault-update-available")
				.accessibilityLabel("Update available: LPM Vault \(version)")
			}

			publishControl
				.padding(.horizontal, 2)

			// The shortcut is in the tooltip and the menu; the bar keeps to words.
			VaultBarButton(
				systemImage: "lock",
				title: lockTitle,
				borderless: true
			) {
				store.lock()
			}
			.help("Lock LPM Vault (⌘L)")
			.accessibilityLabel(lockAccessibilityLabel)
		}
		.padding(.leading, VaultMetrics.windowButtonsInset)
		.padding(.trailing, 10)
		.frame(height: VaultMetrics.titleBar)
		.background {
			VaultPalette.titleBar
			VaultWindowDragArea()
		}
	}

	/// Where the window is: the app, which closes the project for the start
	/// page, then the project, which opens its All Keys, then the page shown in it.
	private var breadcrumb: some View {
		HStack(spacing: 4) {
			if let project {
				Button { store.closeProject() } label: {
					appName
						.background(RoundedRectangle(cornerRadius: 6).fill(appHovering ? VaultPalette.controlHover : .clear))
						.vaultHoverAnimation(appHovering)
						.contentShape(Rectangle())
				}
				.buttonStyle(VaultPressStyle(cornerRadius: 6))
				.onHover { appHovering = $0 }
				.help("Close \(project.name) and show the start page")
				.accessibilityLabel("LPM Vault")
				.accessibilityHint("Closes the project and shows the start page")
			} else {
				// The start page is where the window is without a project, so the name is only a name there.
				appName
			}

			if let project {
				pathMark
				Button(action: onShowAllKeys) {
					// The project's own icon, or the folder the sidebar shows for one without.
					HStack(spacing: 6) {
						VaultProjectIconView(appearance: store.projectIcons.appearance(for: project.id), size: 16)
						Text(project.name)
							.font(.system(size: 13, weight: .medium))
							.foregroundStyle(VaultPalette.textPrimary)
							.lineLimit(1)
					}
					.padding(.horizontal, 6)
					.frame(height: 26)
					.background(RoundedRectangle(cornerRadius: 6).fill(projectHovering ? VaultPalette.controlHover : .clear))
					.vaultHoverAnimation(projectHovering)
					.contentShape(Rectangle())
				}
				.buttonStyle(VaultPressStyle(cornerRadius: 6))
				.onHover { projectHovering = $0 }
				.help("Show All Keys")
				.accessibilityLabel(project.name)

				if let page = Self.pageName(for: mode) {
					pathMark
					Text(page)
						.font(.system(size: 13))
						.foregroundStyle(VaultPalette.textSecondary)
						.lineLimit(1)
						.padding(.leading, 3)
				}
			}
		}
		.fixedSize(horizontal: false, vertical: true)
	}

	private var appName: some View {
		HStack(spacing: 7) {
			VaultAppMark(size: 18)
			Text("LPM Vault")
				.font(.system(size: 13, weight: .semibold))
				.foregroundStyle(VaultPalette.textPrimary)
				.fixedSize()
		}
		.padding(.horizontal, 6)
		.frame(height: 26)
	}

	/// The chevron Settings' header draws between the parts of its path.
	private var pathMark: some View {
		Image(systemName: "chevron.right")
			.font(.system(size: 9, weight: .semibold))
			.foregroundStyle(VaultPalette.textFaint)
			.padding(.horizontal, 4)
			.accessibilityHidden(true)
	}

	/// The page after the project in the breadcrumb, named as the sidebar and
	/// its header name it; All Keys is the project's own page, so none.
	static func pageName(for mode: VaultWorkspaceMode) -> String? {
		switch mode {
		case .matrix: nil
		case .environment(let environment): VaultProject.displayName(for: environment)
		case .schema: "Schema"
		case .history: "History"
		case .projectSettings: "Project Settings"
		}
	}


	/// The vault's sync state, which opens what can be done about it. Pull and
	/// Push keep their shortcuts in the Env Project menu.
	private var syncMenu: some View {
		Button { showsSyncMenu.toggle() } label: {
			HStack(spacing: 6) {
				if store.isSyncing {
					ProgressView().controlSize(.mini)
				} else {
					VaultStatusDot(color: syncColor)
				}
				Text(syncLabel).font(.system(size: 12.5))
				Image(systemName: "chevron.down")
					.font(.system(size: 8, weight: .bold))
					.foregroundStyle(VaultPalette.textTertiary)
			}
			.foregroundStyle(VaultPalette.textSecondary)
			.padding(.horizontal, 8)
			.frame(height: 28)
			.background(RoundedRectangle(cornerRadius: 7).fill(syncHovering || showsSyncMenu ? VaultPalette.controlHover : .clear))
			.contentShape(Rectangle())
			.vaultHoverAnimation(syncHovering)
		}
		.buttonStyle(VaultPressStyle())
		.disabled(store.isSyncing || (store.isLoggedIn && project == nil))
		.onHover { syncHovering = $0 }
		.accessibilityLabel("Sync status: \(syncLabel)")
		.accessibilityHint("Shows how to sync this project")
		.vaultPopover(isPresented: $showsSyncMenu, arrowEdge: .bottom) {
			VStack(alignment: .leading, spacing: 0) {
				syncSummary
				VaultHairline()
				VaultMenuList(rows: syncRows, width: Self.syncMenuWidth, label: "Sync") { choice in
					showsSyncMenu = false
					switch choice {
					case .pull: onPull()
					case .push: onPush()
					case .signIn: store.showSettings(.account)
					}
				}
			}
			.frame(width: Self.syncMenuWidth)
		}
	}

	private static let syncMenuWidth: CGFloat = 264

	/// The state the button shows and what it means, above what can be done about it.
	private var syncSummary: some View {
		VStack(alignment: .leading, spacing: 3) {
			HStack(spacing: 7) {
				VaultStatusDot(color: syncColor)
				Text(syncLabel)
					.font(.system(size: 12.5, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
			}
			Text(Self.syncExplanation(
				isLoggedIn: store.isLoggedIn,
				status: project.map { store.syncStatus(for: $0.id) },
				last: project.flatMap { store.lastSync(for: $0.id) }))
				.font(.system(size: 11.5))
				.foregroundStyle(VaultPalette.textTertiary)
				.fixedSize(horizontal: false, vertical: true)
				.padding(.leading, 13)
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.padding(.horizontal, 16)
		.padding(.top, 12)
		.padding(.bottom, 10)
		.accessibilityElement(children: .combine)
	}

	private var syncRows: [VaultMenuList<SyncChoice>.Row] {
		guard store.isLoggedIn else {
			return [.init(id: .signIn, title: "Sign In to Sync…", detail: "Settings")]
		}
		return [
			.init(id: .pull, title: "Pull from lpm.dev…", detail: "⇧⌘L", detailIsShortcut: true),
			.init(id: .push, title: isOrganization ? "Share with Organization…" : "Push to lpm.dev…", detail: "⇧⌘P", detailIsShortcut: true),
		]
	}

	@ViewBuilder
	private var sessionsControl: some View {
		let unreadAlerts = store.agentSnapshot?.unacknowledgedAlertCount ?? 0
		let activeSessions = store.agentSnapshot?.hasOpenApprovalsOrSessions == true
		let dotColor: Color? = unreadAlerts > 0 ? VaultPalette.redText : (activeSessions ? VaultPalette.greenTintText : nil)
		Button(action: onOpenSessions) {
			HStack(spacing: 5) {
				if let dotColor {
					VaultStatusDot(color: dotColor)
				} else {
					Image(systemName: "shield.lefthalf.filled")
						.font(.system(size: 11.5, weight: .medium))
				}
				Text("Sessions")
					.font(.system(size: 12.5))
			}
			.foregroundStyle(VaultPalette.textSecondary)
			.padding(.horizontal, 8)
			.frame(height: 28)
			.contentShape(Rectangle())
		}
		.buttonStyle(VaultPressStyle())
		.help(unreadAlerts > 0
			? "\(unreadAlerts.counted("unread security alert")) in Sessions"
			: (activeSessions ? "Active CLI approvals or broker sessions are open" : "View active CLI approvals and broker sessions"))
		.accessibilityLabel(unreadAlerts > 0 ? "Sessions, \(unreadAlerts) security alerts" : (activeSessions ? "Sessions, active" : "Sessions"))
		.accessibilityIdentifier("vault-titlebar-sessions")
	}

	@ViewBuilder
	private var publishControl: some View {
		if let project {
			let hasSaved = !(store.publishDestinations[project.id] ?? []).isEmpty
			VaultBarButton(systemImage: "arrow.up.to.line", title: "Publish…", borderless: true, active: showsPublishMenu.wrappedValue) {
				if hasSaved {
					showsPublishMenu.wrappedValue.toggle()
				} else {
					onPublish(nil)
				}
			}
			.anchorPreference(key: VaultPublishButtonAnchor.self, value: .bounds) { $0 }
			.help(hasSaved ? "Publish to a saved destination or a new one" : "Publish an environment to a platform")
			.task(id: project.id) { await store.loadPublishDestinations(for: project.id) }
		}
	}

	private var isOrganization: Bool {
		if case .org = store.selectedAccount { return true }
		return false
	}
}
