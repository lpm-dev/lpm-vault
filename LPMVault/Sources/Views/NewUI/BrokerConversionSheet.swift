import AppKit
import SwiftUI

/// Target for opening the "Send through LPM" conversion or binding-edit sheet.
struct BrokerConversionTarget: Identifiable, Equatable {
	let projectId: String
	let environment: String
	let key: String
	/// Present when editing an existing Level-3 binding instead of converting a raw key.
	var existingBindingId: String?
	/// Present when replacing a PostgreSQL credential whose destination, database,
	/// or role changed and requires explicit scope review before committing.
	var prefilledReplacementSecret: String? = nil
	/// Optional declarative `brokerRequests` proposal when opened from
	/// `Change scope…` or `Pending scope change`.
	var prefilledProposal: BrokerRequestProposal? = nil

	var id: String { "\(projectId)/\(environment)/\(key)/\(existingBindingId ?? "new")" }
}

/// Task-first sheet for setting up or editing a Level-3 brokered credential ("Send through LPM").
struct BrokerConversionSheet: View {
	enum ConversionKind: String, CaseIterable, Identifiable {
		case database = "Database"
		case apiKey = "API Key"
		var id: String { rawValue }
	}

	enum PlacementChoice: String, CaseIterable, Identifiable {
		case bearer = "Bearer"
		case header = "Header"
		case basicUsername = "Basic (user)"
		case basicPassword = "Basic (pass)"
		case query = "Query param"
		var id: String { rawValue }
	}

	enum HttpMethodScope: Hashable, Identifiable, Equatable {
		case allMethods
		case getOnly
		case getAndHead
		case custom([String])

		static let standardCases: [HttpMethodScope] = [.allMethods, .getOnly, .getAndHead]

		var id: String { displayLabel }

		var displayLabel: String {
			switch self {
			case .allMethods: "All methods"
			case .getOnly: "GET only (read-only)"
			case .getAndHead: "GET & HEAD"
			case .custom(let methods): "Custom (\(methods.joined(separator: ", ")))"
			}
		}

		var methods: [String] {
			switch self {
			case .allMethods: []
			case .getOnly: ["GET"]
			case .getAndHead: ["GET", "HEAD"]
			case .custom(let methods): methods
			}
		}

		static func from(methods: [String]) -> HttpMethodScope {
			let normalized = methods.map { $0.uppercased() }.filter { !$0.isEmpty }
			if normalized.isEmpty { return .allMethods }
			let unique = Set(normalized)
			if unique == ["GET"] { return .getOnly }
			if unique == ["GET", "HEAD"] { return .getAndHead }
			return .custom(Array(unique).sorted())
		}
	}

	struct FormBaseline: Equatable {
		var trustPreset: String = "system"
		var customCaPem: String = ""
		var placementChoice: PlacementChoice = .bearer
		var headerName: String = "x-api-key"
		var basicUsername: String = ""
		var queryParam: String = "apikey"
		var pathPrefix: String = ""
		var httpMethodScope: HttpMethodScope = .allMethods
		var pathExactMatch: Bool = false
	}

	nonisolated static let defaultCustomPlaceholderPrefix = "lpm_"

	@Bindable var store: VaultStore
	let project: VaultProject
	let target: BrokerConversionTarget
	var agentRegistration: AgentRegistrationService = .shared

	@Environment(\.dismiss) private var dismiss

	// Task-first provider & action selection
	@State private var selectedProviderId: String = BrokerTaskCatalog.customProviderId
	@State private var selectedActionId: String = BrokerTaskCatalog.customActionId
	@State private var repoSuggestion: BrokerConversionSuggestion?
	@State private var showAdvanced = false

	// Optional direct credential input when setting up a missing key
	@State private var enteredSecretValue: String = ""

	// Cloudflare task input
	@State private var cloudflareZoneId: String = ""
	@State private var cloudflareZonePrefill: CloudflareZonePrefill = .absent
	@State private var lastGeneratedCloudflarePath: String = ""

	// Database state
	@State private var parsedPG: ParsedPostgresCredential?
	@State private var pgParseError: String?
	@State private var confirmedHost: String = ""
	@State private var allowSuperuserRoleOverride = false
	@State private var trustPreset: String = "system"
	@State private var customCaPem: String = ""
	@State private var aliasMatches: [PostgresCredentialAliasMatch] = []

	// API key technical settings
	@State private var detectedPreset: ApiKeyProviderPreset?
	@State private var allowInProcessOverride = false
	@State private var stickyAdminClass = false
	@State private var hostsText: String = ""
	@State private var placementChoice: PlacementChoice = .bearer
	@State private var headerName: String = "x-api-key"
	@State private var basicUsername: String = ""
	@State private var queryParam: String = "apikey"
	@State private var pathPrefix: String = ""
	@State private var httpMethodScope: HttpMethodScope = .allMethods
	@State private var pathExactMatch: Bool = false
	@State private var formBaseline = FormBaseline()
	@State private var customPlaceholderPrefix: String = BrokerConversionSheet.defaultCustomPlaceholderPrefix
	@State private var previousAppliedPresetId: String?
	@State private var previousAppliedHostsText: String?
	@State private var previousAppliedPathPrefix: String?

	// Background helper inline enablement
	@State private var helperStatus: AgentRegistrationStatus?
	@State private var isEnablingHelper = false
	@State private var helperError: String?
	@State private var helperJustEnabled = false

	// Disk cleanup preview
	@State private var diskMatches: [EnvFileCleanupMatch] = []
	@State private var selectedDiskMatchIds: Set<String> = []
	@State private var cleanDiskCopies = true
	@State private var undoSnapshot: EnvFileCleanupSnapshot?
	@State private var initializedTargetId: String?

	// Submission & confirmations
	@State private var isSubmitting = false
	@State private var isUndoing = false
	@State private var confirmsRemoval = false
	@State private var localError: String?
	@State private var completionSummary: String?

	private var existingBinding: ProjectBindingsRecord.BindingRecord? {
		if let id = target.existingBindingId {
			return store.brokerBindings(for: project.id).first { $0.id == id }
		}
		return store.binding(for: target.key, in: target.environment, projectId: project.id)
	}

	private var activeProvider: BrokerTaskProvider {
		BrokerTaskCatalog.provider(for: selectedProviderId)
			?? BrokerTaskCatalog.provider(for: BrokerTaskCatalog.customProviderId)!
	}

	private var activeAction: BrokerTaskAction {
		BrokerTaskCatalog.action(id: selectedActionId, forProviderId: activeProvider.id)
	}

	private var kind: ConversionKind {
		if case .postgresql = activeProvider.kind { return .database }
		return .apiKey
	}

	private var isCustomProvider: Bool {
		activeProvider.kind == .customHttp
	}

	private var activePreset: ApiKeyProviderPreset? {
		guard case .http(let presetId) = activeProvider.kind else { return nil }
		return ApiKeyProviderCatalog.presets.first { $0.id == presetId }
	}

	private var currentRawValue: String {
		project.value(for: target.key, in: target.environment) ?? ""
	}

	private var effectiveRawValue: String {
		currentRawValue.isEmpty ? enteredSecretValue : currentRawValue
	}

	private var effectiveIsAdminClass: Bool {
		stickyAdminClass || (activePreset?.isAdminClass ?? false) || {
			if case .http(let http) = existingBinding?.spec { return http.isAdminClass }
			return false
		}()
	}

	private var observedHosts: [String] {
		store.agentSnapshot?.observedHostsByVault[project.id] ?? []
	}

	private var totalUsageCount: UInt64 {
		guard let bindingId = existingBinding?.id, let sessions = store.agentSnapshot?.sessions else { return 0 }
		return sessions.reduce(0) { $0 + ($1.bindingUseCounts[bindingId] ?? 0) }
	}

	private var hasObservedSessions: Bool {
		guard let sessions = store.agentSnapshot?.sessions else { return false }
		return sessions.contains { $0.vaultId == project.id }
	}

	private var isUnsupportedInBroker: Bool {
		Self.isUnsupportedPreset(activePreset: activePreset, detectedPreset: detectedPreset)
	}

	private var helperBlocksSubmission: Bool {
		helperStatus == .notRegistered || helperStatus == .requiresApproval
	}

	private var trustEdited: Bool {
		trustPreset != formBaseline.trustPreset || customCaPem != formBaseline.customCaPem
	}

	private var placementEdited: Bool {
		placementChoice != formBaseline.placementChoice
			|| headerName != formBaseline.headerName
			|| basicUsername != formBaseline.basicUsername
			|| queryParam != formBaseline.queryParam
	}

	private var pathPolicyEdited: Bool {
		pathPrefix != formBaseline.pathPrefix
			|| httpMethodScope != formBaseline.httpMethodScope
			|| pathExactMatch != formBaseline.pathExactMatch
	}

	static func isUnsupportedPreset(
		activePreset: ApiKeyProviderPreset?,
		detectedPreset: ApiKeyProviderPreset?
	) -> Bool {
		detectedPreset?.rustPresetId == "prisma-accelerate"
			|| activePreset?.rustPresetId == "prisma-accelerate"
	}

	private var scanTriggerId: String {
		"\(target.id)|\(selectedProviderId)|\(selectedActionId)"
	}

	private var effectivePlacementLabel: String {
		if !placementEdited, let existing = existingBinding, case .http(let http) = existing.spec, !http.placements.isEmpty {
			return Self.describePlacements(http.placements)
		}
		if !placementEdited, activeAction.isCloudflareDnsRead {
			return "Authorization: Bearer"
		}
		if !placementEdited, let preset = activePreset, !preset.defaultPlacements.isEmpty {
			return Self.describePlacements(preset.defaultPlacements)
		}
		switch placementChoice {
		case .bearer: return "Authorization: Bearer"
		case .header:
			let name = headerName.trimmingCharacters(in: .whitespaces).lowercased()
			return name.isEmpty ? "Header" : "Header: \(name)"
		case .basicUsername: return "HTTP Basic (username)"
		case .basicPassword: return "HTTP Basic (password)"
		case .query:
			let name = queryParam.trimmingCharacters(in: .whitespaces)
			return name.isEmpty ? "Query parameter" : "Query: \(name)"
		}
	}

	private static func describePlacements(_ placements: [ProjectBindingsRecord.HttpPlacement]) -> String {
		placements.map { placement in
			switch placement {
			case .authorizationBearer: "Authorization: Bearer"
			case .rawAuthorization: "Authorization"
			case .authorizationScheme(let scheme): "Authorization: \(scheme)"
			case .basicUsername: "HTTP Basic (username)"
			case .basicPassword: "HTTP Basic (password)"
			case .header(let name): "Header: \(name)"
			case .queryParam(let name, _): "Query: \(name)"
			case .websocketJsonField: "WebSocket JSON field"
			}
		}.joined(separator: ", ")
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			header
			VaultHairline()

			ScrollView {
				VStack(alignment: .leading, spacing: 14) {
					explanationBanner

					if helperBlocksSubmission || helperJustEnabled {
						helperStatusSection
					}

					if let existing = existingBinding {
						existingBindingStatus(existing)
					} else {
						providerAndTaskSection
					}

					switch kind {
					case .database:
						databaseSetupSection
					case .apiKey:
						httpSetupSection
					}

					if let summary = currentReviewSummary {
						reviewSummaryCard(summary)
					}

					if !isCustomProvider {
						advancedDisclosureSection
					}

					if existingBinding == nil, !diskMatches.isEmpty {
						diskCleanupSection
					}

					if let localError {
						VaultInlineWarning(text: localError)
					}

					if let completionSummary {
						completionCard(completionSummary)
					}
				}
				.padding(20)
				.frame(maxWidth: .infinity, alignment: .leading)
			}

			VaultSheetFooter {
				if existingBinding != nil {
					VaultBarButton(title: "Remove Binding…", disabled: isSubmitting) {
						confirmsRemoval = true
					}
					.accessibilityIdentifier("broker-remove-binding")
				}
			} actions: {
				VaultBarButton(title: completionSummary == nil ? "Cancel" : "Done", disabled: isSubmitting) {
					dismiss()
				}
				.keyboardShortcut(.escape, modifiers: [])

				if completionSummary == nil {
					VaultBarButton(
						title: existingBinding == nil ? "Send Through LPM" : "Save Changes",
						filled: true,
						disabled: isSubmitting || !canSubmit,
						action: submit
					)
					.keyboardShortcut(.defaultAction)
					.accessibilityIdentifier("broker-submit-conversion")
				}
			}
		}
		.frame(width: 600, height: 640)
		.background(VaultPalette.content)
		.task {
			await refreshHelperStatus()
		}
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
			if helperBlocksSubmission {
				Task { await refreshHelperStatus(markEnabledOnTransition: true) }
			}
		}
		.task(id: scanTriggerId) {
			if initializedTargetId != target.id {
				let previousTrigger = scanTriggerId
				initializeState()
				initializedTargetId = target.id
				if scanTriggerId != previousTrigger {
					return
				}
			}
			await scanDiskMatches()
		}
		.onDisappear {
			enteredSecretValue = ""
		}
		.vaultConfirmation(isPresented: $confirmsRemoval) {
			VaultConfirmation(
				symbol: "trash",
				title: "Remove broker binding for \(target.key.escapingDirectionControls)?",
				message: "This permanently deletes the brokered credential stored for \(target.key.escapingDirectionControls) in \(VaultProject.displayName(for: target.environment)). You’ll need to paste a new value if your app still needs it.",
				actions: [
					.init(title: "Remove Binding") {
						if let existing = existingBinding {
							removeBinding(existing)
						}
					}
				]
			)
		}
	}

	private var header: some View {
		HStack(alignment: .center, spacing: 10) {
			VStack(alignment: .leading, spacing: 3) {
				Text(existingBinding == nil ? "Send \(target.key.escapingDirectionControls) through LPM" : "Broker binding for \(target.key.escapingDirectionControls)")
					.font(.system(size: 16, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
				Text("\(project.name.escapingDirectionControls) · \(VaultProject.displayName(for: target.environment))")
					.font(.system(size: 12))
					.foregroundStyle(VaultPalette.textTertiary)
			}
			Spacer()
			VaultSheetCloseButton {
				if !isSubmitting { dismiss() }
			}
			.disabled(isSubmitting)
		}
		.padding(.horizontal, 20)
		.padding(.vertical, 14)
	}

	private var explanationBanner: some View {
		Text("Your app receives a stand-in. LPM uses the credential for requests allowed by this binding. If an agent or tool has already seen this credential, rotate it at the provider.")
			.font(.system(size: 12))
			.foregroundStyle(VaultPalette.textSecondary)
			.fixedSize(horizontal: false, vertical: true)
			.padding(12)
			.frame(maxWidth: .infinity, alignment: .leading)
			.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
			.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
	}

	// MARK: - Inline Background Helper

	@ViewBuilder
	private var helperStatusSection: some View {
		if helperStatus == .notRegistered {
			VStack(alignment: .leading, spacing: 8) {
				HStack(spacing: 8) {
					Image(systemName: "bolt.shield")
						.foregroundStyle(VaultPalette.orangeTintText)
					Text("Background helper required")
						.font(.system(size: 12.5, weight: .semibold))
						.foregroundStyle(VaultPalette.textPrimary)
					Spacer()
					VaultBarButton(
						title: isEnablingHelper ? "Enabling…" : "Enable Helper",
						filled: true,
						disabled: isEnablingHelper,
						height: 26
					) {
						enableHelperInline()
					}
					.accessibilityIdentifier("broker-enable-helper")
				}
				Text("Enable the LPM Vault background helper so LPM can broker requests for this binding. Your choices below stay ready while it turns on.")
					.font(.system(size: 11.5))
					.foregroundStyle(VaultPalette.textSecondary)
					.fixedSize(horizontal: false, vertical: true)
				if let helperError {
					Text(helperError)
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.redText)
						.fixedSize(horizontal: false, vertical: true)
				}
			}
			.padding(12)
			.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
			.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.orangeTintText.opacity(0.4), lineWidth: 1))
		} else if helperStatus == .requiresApproval {
			VStack(alignment: .leading, spacing: 8) {
				HStack(spacing: 8) {
					Image(systemName: "exclamationmark.shield")
						.foregroundStyle(VaultPalette.orangeTintText)
					Text("Approve LPM Vault Agent in Login Items")
						.font(.system(size: 12.5, weight: .semibold))
						.foregroundStyle(VaultPalette.textPrimary)
					Spacer()
					VaultBarButton(title: "Open Login Items…", filled: true, disabled: isEnablingHelper, height: 26) {
						agentRegistration.openLoginItemsSettings()
					}
					VaultBarButton(title: "Check Again", disabled: isEnablingHelper, height: 26) {
						Task { await refreshHelperStatus(markEnabledOnTransition: true) }
					}
				}
				Text("Turn on LPM Vault Agent in System Settings → General → Login Items & Extensions. Return here to resume setup automatically.")
					.font(.system(size: 11.5))
					.foregroundStyle(VaultPalette.textSecondary)
					.fixedSize(horizontal: false, vertical: true)
			}
			.padding(12)
			.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
			.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.orangeTintText.opacity(0.4), lineWidth: 1))
		} else if helperJustEnabled, helperStatus == .enabled {
			HStack(spacing: 8) {
				Image(systemName: "checkmark.circle.fill")
					.foregroundStyle(VaultPalette.greenTintText)
				Text("Background helper enabled. Review the scope below and confirm.")
					.font(.system(size: 11.5, weight: .medium))
					.foregroundStyle(VaultPalette.greenTintText)
				Spacer()
			}
			.padding(10)
			.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.greenTint))
		}
	}

	private func refreshHelperStatus(markEnabledOnTransition: Bool = false) async {
		let previous = helperStatus
		let current = await BlockingWork.run { agentRegistration.status }
		guard !Task.isCancelled else { return }
		helperStatus = current
		if markEnabledOnTransition,
			current == .enabled,
			(previous == .notRegistered || previous == .requiresApproval)
		{
			helperJustEnabled = true
			await store.refreshAgentState(suppressUnavailableError: true)
		}
	}

	private func enableHelperInline() {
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
					helperJustEnabled = true
					await store.refreshAgentState(suppressUnavailableError: true)
				}
			} catch {
				guard !Task.isCancelled else { return }
				helperError = error.localizedDescription
			}
		}
	}

	private func existingBindingStatus(_ binding: ProjectBindingsRecord.BindingRecord) -> some View {
		VStack(alignment: .leading, spacing: 6) {
			HStack(spacing: 10) {
				VaultKeyProtectionBadge(kind: .throughLPM)
				if totalUsageCount > 0 {
					Text("Used \(Int(totalUsageCount).counted("time")) in active sessions")
						.font(.system(size: 12))
						.foregroundStyle(VaultPalette.greenTintText)
				} else if hasObservedSessions {
					Text("Never seen: this tool may not use LPM’s proxy")
						.font(.system(size: 12))
						.foregroundStyle(VaultPalette.orangeTintText)
				} else {
					Text("No active sessions yet")
						.font(.system(size: 12))
						.foregroundStyle(VaultPalette.textTertiary)
				}
				Spacer()
			}
			HStack(spacing: 6) {
				Text("Stand-in:")
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.textTertiary)
				Text(binding.hiddenForm.escapingDirectionControls)
					.font(VaultTypography.tabular(11))
					.foregroundStyle(VaultPalette.textSecondary)
					.lineLimit(1)
					.truncationMode(.middle)
			}
			.accessibilityIdentifier("broker-binding-standin-detail")
		}
	}

	// MARK: - Step 1: Provider & Task

	private var providerAndTaskSection: some View {
		VStack(alignment: .leading, spacing: 10) {
			VStack(alignment: .leading, spacing: 6) {
				HStack(spacing: 6) {
					Text("PROVIDER").vaultSectionLabel()
					if let suggestion = repoSuggestion,
						BrokerTaskCatalog.provider(for: suggestion.presetId)?.id == activeProvider.id
					{
						Text(suggestion.source == .lpmJson ? "Suggested in lpm.json" : "Suggested from key")
							.font(.system(size: 10.5, weight: .medium))
							.foregroundStyle(VaultPalette.accentForeground)
							.padding(.horizontal, 6)
							.padding(.vertical, 2)
							.background(Capsule().fill(VaultPalette.accent.opacity(0.12)))
					}
				}
				Picker("Provider", selection: $selectedProviderId) {
					ForEach(BrokerTaskCatalog.providers) { provider in
						Text(provider.displayName).tag(provider.id)
					}
				}
				.labelsHidden()
				.accessibilityIdentifier("broker-provider-picker")
				.onChange(of: selectedProviderId) { _, newProviderId in
					applyProviderSelection(providerId: newProviderId, preferredActionId: nil)
				}
			}

			if activeProvider.tasks.count > 1 {
				VStack(alignment: .leading, spacing: 6) {
					Text("WHAT SHOULD THE AGENT BE ABLE TO DO?").vaultSectionLabel()
					VStack(spacing: 6) {
						ForEach(activeProvider.tasks) { task in
							let selected = activeAction.id == task.id
							Button {
								selectTaskAction(task)
							} label: {
								HStack(alignment: .top, spacing: 10) {
									Image(systemName: selected ? "largecircle.fill.circle" : "circle")
										.font(.system(size: 13))
										.foregroundStyle(selected ? VaultPalette.accentForeground : VaultPalette.textTertiary)
										.padding(.top, 1)
									VStack(alignment: .leading, spacing: 2) {
										Text(task.title)
											.font(.system(size: 12.5, weight: .semibold))
											.foregroundStyle(VaultPalette.textPrimary)
										Text(task.subtitle)
											.font(.system(size: 11))
											.foregroundStyle(VaultPalette.textSecondary)
											.fixedSize(horizontal: false, vertical: true)
									}
									Spacer(minLength: 0)
								}
								.padding(10)
								.frame(maxWidth: .infinity, alignment: .leading)
								.background(
									RoundedRectangle(cornerRadius: 8)
										.fill(selected ? VaultPalette.accent.opacity(0.08) : VaultPalette.card)
								)
								.overlay(
									RoundedRectangle(cornerRadius: 8)
										.strokeBorder(selected ? VaultPalette.accent : VaultPalette.border, lineWidth: selected ? 1.5 : 1)
								)
							}
							.buttonStyle(.plain)
							.vaultPointingHand()
							.accessibilityIdentifier("broker-task-\(task.id)")
						}
					}
				}
			}
		}
	}

	// MARK: - Step 2: Database Setup Section

	private var databaseSetupSection: some View {
		VStack(alignment: .leading, spacing: 12) {
			if (existingBinding == nil && currentRawValue.isEmpty) || target.prefilledReplacementSecret != nil {
				VStack(alignment: .leading, spacing: 6) {
					Text("POSTGRESQL CONNECTION URL").vaultSectionLabel()
					SecureField(activeAction.secretInputPrompt, text: $enteredSecretValue)
						.textFieldStyle(.plain)
						.font(VaultTypography.tabular(12))
						.padding(.horizontal, 10)
						.frame(height: 32)
						.vaultInputBox()
						.accessibilityIdentifier("broker-secret-value-input")
						.onChange(of: enteredSecretValue) { _, newValue in
							reparsePostgresInput(newValue)
						}
					Text("Stored directly in the broker Keychain group and never written as a plaintext env value.")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textTertiary)
				}
			}

			if let pg = parsedPG {
				if !pg.ambiguousCharacters.isEmpty {
					VStack(alignment: .leading, spacing: 6) {
						VaultInlineWarning(text: "The password or URL contains raw \(pg.ambiguousCharacters.joined(separator: ", ")). Type the exact upstream host (\(pg.host.escapingDirectionControls)) to confirm before converting.")
						TextField(vaultPrompt: "Type upstream host to confirm", text: $confirmedHost)
							.textFieldStyle(.plain)
							.font(VaultTypography.tabular(12))
							.padding(.horizontal, 10)
							.frame(height: 30)
							.vaultInputBox()
					}
				}

				if pg.isSuperuserRole {
					VStack(alignment: .leading, spacing: 6) {
						VaultInlineWarning(text: activeAction.isPostgresReadOnly
							? "This database role (\(pg.username.escapingDirectionControls)) looks like a superuser or admin role, not a read-only role. Use a read-only role configured on the server, or confirm below if you intend to proceed."
							: "This database user (\(pg.username.escapingDirectionControls)) looks like a superuser or admin role. Consider using a scoped role for local development.")
						if activeAction.isPostgresReadOnly {
							Toggle("Proceed with \(pg.username.escapingDirectionControls) anyway", isOn: $allowSuperuserRoleOverride)
								.toggleStyle(.checkbox)
								.font(.system(size: 12))
						}
					}
				}

				let companions = aliasMatches.filter { !($0.environment == target.environment && $0.key == target.key) }
				if !companions.isEmpty {
					let bindingLabels = companions.filter(\.createsBinding).map {
						$0.environment == target.environment ? $0.key : "\($0.key) (\($0.environment))"
					}
					let purgeLabels = companions.filter { !$0.createsBinding }.map {
						$0.environment == target.environment ? $0.key : "\($0.key) (\($0.environment))"
					}
					VStack(alignment: .leading, spacing: 4) {
						Text("CREDENTIAL GROUP").vaultSectionLabel()
						if !bindingLabels.isEmpty {
							Text("These keys share the same database login and will convert together: \(bindingLabels.joined(separator: ", "))")
								.font(.system(size: 12))
								.foregroundStyle(VaultPalette.textSecondary)
								.fixedSize(horizontal: false, vertical: true)
						}
						if !purgeLabels.isEmpty {
							Text("These standalone password keys hold the same password and will be removed: \(purgeLabels.joined(separator: ", "))")
								.font(.system(size: 12))
								.foregroundStyle(VaultPalette.textSecondary)
								.fixedSize(horizontal: false, vertical: true)
						}
					}
				}

				if let rootCert = pg.sslRootCertPath {
					VaultInlineWarning(text: "This connection string references sslrootcert=\(rootCert.escapingDirectionControls). Paste the PEM CA certificate in Advanced or choose a built-in trust store before confirming.")
				}
			} else if let existing = existingBinding, case .postgresql(let pgSpec) = existing.spec {
				if case .firstContactPin = pgSpec.trust {
					VaultInlineWarning(text: "This binding uses a first-contact certificate pin. Changing TLS trust in Advanced will replace the pin.")
				} else if case .customCa = pgSpec.trust {
					VaultInlineWarning(text: "This binding uses a custom CA certificate. Editing it in Advanced replaces the stored CA.")
				}
			} else if !effectiveRawValue.isEmpty {
				VaultInlineWarning(text: pgParseError ?? "This value isn’t a supported single-host PostgreSQL URI, keyword/value string, or jdbc:postgresql URL.")
			}
		}
	}

	private var postgresTlsAdvancedSection: some View {
		VStack(alignment: .leading, spacing: 8) {
			if let pg = parsedPG {
				VStack(alignment: .leading, spacing: 4) {
					Text("CONNECTION DETAILS").vaultSectionLabel()
					infoRow("Mode", value: pg.connectionMode.rawValue)
					if let endpoint = pg.neonEndpointId {
						infoRow("Neon Endpoint", value: endpoint)
					}
					if pg.plaintextLoopback {
						infoRow("TLS", value: "Local loopback plaintext (sslmode=disable)")
					}
				}
			}

			VStack(alignment: .leading, spacing: 6) {
				Text("TLS TRUST").vaultSectionLabel()
				Picker("TLS Trust", selection: $trustPreset) {
					Text("System roots").tag("system")
					Text("Supabase Root 2021").tag(ProjectBindingsRecord.PgTrustPreset.supabaseRoot2021.rawValue)
					Text("RDS Global Bundle").tag(ProjectBindingsRecord.PgTrustPreset.rdsGlobalBundle.rawValue)
					Text("Custom CA").tag("custom-ca")
				}
				.pickerStyle(.menu)
				.labelsHidden()
				.frame(maxWidth: .infinity, alignment: .leading)
				.accessibilityIdentifier("broker-pg-tls-trust-picker")

				if trustPreset == "custom-ca" {
					TextEditor(text: $customCaPem)
						.font(VaultTypography.tabular(11))
						.frame(height: 80)
						.padding(6)
						.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.control))
						.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.inputBorder, lineWidth: 1))
				}
			}
		}
	}

	// MARK: - Step 2: HTTP Setup Section

	private var httpSetupSection: some View {
		VStack(alignment: .leading, spacing: 12) {
			if let advisoryPreset = activePreset ?? detectedPreset, advisoryPreset.recommendedInProcess {
				if let warning = advisoryPreset.warning {
					VaultInlineWarning(text: warning)
				}
				if !isUnsupportedInBroker {
					Toggle("Convert anyway (not recommended for this key type)", isOn: $allowInProcessOverride)
						.toggleStyle(.checkbox)
						.font(.system(size: 12))
				}
			}

			if let preset = activePreset, !preset.recommendedInProcess {
				if let note = preset.warning {
					VaultInlineWarning(text: note)
				}
			}

			switch activeAction.scopeRequirement {
			case .cloudflareZone:
				cloudflareZoneScopeSection
			case .tenantHost(_, let hint):
				tenantHostScopeSection(hint: hint)
			case .adminPathPrefix(let example):
				adminPathScopeSection(example: example)
			case .customHttp:
				httpTechnicalSettingsSection
			case .none, .postgresqlTarget:
				EmptyView()
			}

			if (existingBinding == nil && currentRawValue.isEmpty) || target.prefilledReplacementSecret != nil {
				VStack(alignment: .leading, spacing: 6) {
					Text(activeAction.isCloudflareDnsRead ? "ZONE-SCOPED DNS READ TOKEN" : "CREDENTIAL VALUE").vaultSectionLabel()
					SecureField(activeAction.secretInputPrompt, text: $enteredSecretValue)
						.textFieldStyle(.plain)
						.font(VaultTypography.tabular(12))
						.padding(.horizontal, 10)
						.frame(height: 32)
						.vaultInputBox()
						.accessibilityIdentifier("broker-secret-value-input")
					Text("Stored directly in the broker Keychain group and never written as a plaintext env value.")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textTertiary)
				}
			}
		}
	}

	private var cloudflareZoneScopeSection: some View {
		let trimmedZone = cloudflareZoneId.trimmingCharacters(in: .whitespacesAndNewlines)
		let normalizedZone = BrokerTaskCatalog.normalizedCloudflareZoneId(trimmedZone)
		return VStack(alignment: .leading, spacing: 6) {
			Text("CONFIRM CLOUDFLARE ZONE").vaultSectionLabel()
			TextField(vaultPrompt: "32-character Cloudflare Zone ID", text: $cloudflareZoneId)
				.textFieldStyle(.plain)
				.font(VaultTypography.tabular(12))
				.padding(.horizontal, 10)
				.frame(height: 32)
				.vaultInputBox()
				.accessibilityIdentifier("broker-cloudflare-zone-id")
				.onChange(of: cloudflareZoneId) { _, newValue in
					syncCloudflareZonePath(newValue)
				}

			if case .prefilled(let prefilledZone, let sourceEnv) = cloudflareZonePrefill,
				normalizedZone == prefilledZone
			{
				Text("Prefilled from public CLOUDFLARE_ZONE_ID in \(VaultProject.displayName(for: sourceEnv)).")
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.textTertiary)
			} else if case .skippedHidden(let sourceEnv) = cloudflareZonePrefill, trimmedZone.isEmpty {
				Text("CLOUDFLARE_ZONE_ID in \(VaultProject.displayName(for: sourceEnv)) is Hidden and isn’t prefilled automatically. Enter the 32-character Zone ID.")
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.textSecondary)
					.fixedSize(horizontal: false, vertical: true)
			} else if !trimmedZone.isEmpty, normalizedZone == nil {
				VaultInlineWarning(text: "Enter a valid 32-character hexadecimal Cloudflare Zone ID (0–9, a–f).")
			} else {
				Text("Supply a zone-scoped Cloudflare DNS Read token. LPM locks requests to GET /client/v4/zones/<zone>/dns_records.")
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.textTertiary)
					.fixedSize(horizontal: false, vertical: true)
			}
		}
	}

	private func tenantHostScopeSection(hint: String) -> some View {
		VStack(alignment: .leading, spacing: 6) {
			Text("PROJECT HOSTNAME").vaultSectionLabel()
			TextField(vaultPrompt: hint, text: $hostsText)
				.textFieldStyle(.plain)
				.font(VaultTypography.tabular(12))
				.padding(.horizontal, 10)
				.frame(height: 32)
				.vaultInputBox()
			if parsedHosts.isEmpty {
				Text("Enter your exact project hostname (for example \(hint)). Wildcards are not allowed.")
					.font(.system(size: 11))
					.foregroundStyle(VaultPalette.textTertiary)
					.fixedSize(horizontal: false, vertical: true)
			}
			if let lookalike = ApiKeyProviderCatalog.lookalikeWarning(forHosts: parsedHosts) {
				VaultInlineWarning(text: lookalike)
			}
		}
	}

	private func adminPathScopeSection(example: String) -> some View {
		VStack(alignment: .leading, spacing: 6) {
			Text("ALLOWED API PATH PREFIX").vaultSectionLabel()
			TextField(vaultPrompt: "Required path prefix (e.g. \(example))", text: $pathPrefix)
				.textFieldStyle(.plain)
				.font(VaultTypography.tabular(12))
				.padding(.horizontal, 10)
				.frame(height: 32)
				.vaultInputBox()
				.disabled(existingMultiRuleAllowListCount > 1)
			Text("Admin-class credentials require a specific API path prefix allow-list (never catch-all '/').")
				.font(.system(size: 11))
				.foregroundStyle(VaultPalette.textSecondary)
				.fixedSize(horizontal: false, vertical: true)
		}
	}

	// MARK: - Step 3: Summary-First Review Card

	private var currentReviewSummary: BrokerTaskReviewSummary? {
		switch kind {
		case .database:
			if let pg = parsedPG {
				return BrokerTaskCatalog.buildPostgresReviewSummary(
					environment: target.environment,
					action: activeAction,
					host: !pg.ambiguousCharacters.isEmpty && !confirmedHost.isEmpty ? confirmedHost : pg.host,
					port: pg.port,
					database: pg.database,
					role: pg.username,
					isSuperuserOverride: pg.isSuperuserRole && allowSuperuserRoleOverride
				)
			}
			if let existing = existingBinding, case .postgresql(let pgSpec) = existing.spec {
				return BrokerTaskCatalog.buildPostgresReviewSummary(
					environment: target.environment,
					action: activeAction,
					host: pgSpec.host,
					port: pgSpec.port,
					database: pgSpec.database,
					role: pgSpec.user
				)
			}
			return nil
		case .apiKey:
			return BrokerTaskCatalog.buildHttpReviewSummary(
				environment: target.environment,
				provider: activeProvider,
				action: activeAction,
				cloudflareZoneId: cloudflareZoneId,
				hosts: parsedHosts,
				placementLabel: effectivePlacementLabel,
				pathPrefix: pathPrefix,
				methods: httpMethodScope.methods,
				exactPath: pathExactMatch,
				multiRuleCount: existingMultiRuleAllowListCount
			)
		}
	}

	private func reviewSummaryCard(_ summary: BrokerTaskReviewSummary) -> some View {
		VStack(alignment: .leading, spacing: 8) {
			HStack(spacing: 6) {
				Text("REVIEW SCOPE").vaultSectionLabel()
				Spacer()
				if summary.isCustomizedFromPreset {
					Text("Customized in Advanced")
						.font(.system(size: 10.5, weight: .semibold))
						.foregroundStyle(VaultPalette.orangeTintText)
				}
			}

			Text(summary.headline)
				.font(.system(size: 13, weight: .semibold))
				.foregroundStyle(VaultPalette.textPrimary)
				.fixedSize(horizontal: false, vertical: true)
				.accessibilityIdentifier("broker-review-headline")

			VStack(alignment: .leading, spacing: 5) {
				infoRow("Environment", value: summary.environmentLabel)
				infoRow(kind == .database ? "Database" : "Destination", value: summary.destinationLabel)
				if let role = summary.roleLabel {
					infoRow("Role", value: role)
				}
				HStack(alignment: .top) {
					Text("Permissions")
						.font(.system(size: 11.5))
						.foregroundStyle(VaultPalette.textTertiary)
						.frame(width: 96, alignment: .leading)
					Text(summary.permissionsLabel.escapingDirectionControls)
						.font(.system(size: 11.5))
						.foregroundStyle(VaultPalette.textPrimary)
						.fixedSize(horizontal: false, vertical: true)
					Spacer(minLength: 0)
				}
			}
		}
		.padding(12)
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
		.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
	}

	// MARK: - Collapsed Advanced Section

	private var advancedDisclosureSection: some View {
		VStack(alignment: .leading, spacing: 0) {
			Button {
				showAdvanced.toggle()
			} label: {
				HStack(spacing: 6) {
					Image(systemName: showAdvanced ? "chevron.down" : "chevron.right")
						.font(.system(size: 10, weight: .semibold))
						.foregroundStyle(VaultPalette.textTertiary)
						.frame(width: 12)
						.accessibilityHidden(true)
					Text("Advanced")
						.font(.system(size: 12, weight: .semibold))
						.foregroundStyle(VaultPalette.textSecondary)
					Spacer(minLength: 0)
				}
				.padding(12)
				.frame(maxWidth: .infinity, alignment: .leading)
				.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			.vaultPointingHand()
			.onKeyPress(.return, phases: .down) { _ in
				showAdvanced.toggle()
				return .handled
			}
			.accessibilityIdentifier("broker-advanced-toggle")
			.accessibilityLabel("Advanced")
			.accessibilityValue(showAdvanced ? "Expanded" : "Collapsed")

			if showAdvanced {
				VStack(alignment: .leading, spacing: 12) {
					if kind == .database {
						postgresTlsAdvancedSection
					} else {
						httpTechnicalSettingsSection
					}
				}
				.padding(.horizontal, 12)
				.padding(.bottom, 12)
				.frame(maxWidth: .infinity, alignment: .leading)
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
		.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
	}

	private var httpTechnicalSettingsSection: some View {
		VStack(alignment: .leading, spacing: 12) {
			VStack(alignment: .leading, spacing: 6) {
				Text("ALLOWED HOSTS (ONE PER LINE)").vaultSectionLabel()
				TextEditor(text: $hostsText)
					.font(VaultTypography.tabular(12))
					.frame(height: 64)
					.padding(6)
					.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.control))
					.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.inputBorder, lineWidth: 1))
					.accessibilityIdentifier("broker-hosts-input")

				if let lookalike = ApiKeyProviderCatalog.lookalikeWarning(forHosts: parsedHosts) {
					VaultInlineWarning(text: lookalike)
				}

				if !observedHosts.isEmpty {
					VStack(alignment: .leading, spacing: 4) {
						Text("Sites your app talked to")
							.font(.system(size: 11, weight: .semibold))
							.foregroundStyle(VaultPalette.textTertiary)
						VaultFlowLayout(spacing: 6, lineSpacing: 6) {
							ForEach(observedHosts, id: \.self) { host in
								Button("+ \(host.escapingDirectionControls)") {
									appendHost(host)
								}
								.buttonStyle(.plain)
								.font(VaultTypography.tabular(11))
								.foregroundStyle(VaultPalette.accentForeground)
								.padding(.horizontal, 8)
								.padding(.vertical, 3)
								.background(RoundedRectangle(cornerRadius: 5).fill(VaultPalette.accent.opacity(0.10)))
								.vaultPointingHand()
							}
						}
					}
				}
			}

			VStack(alignment: .leading, spacing: 6) {
				Text("PINNED PLACEMENT").vaultSectionLabel()
				Picker("Placement", selection: $placementChoice) {
					ForEach(PlacementChoice.allCases) { option in
						Text(option.rawValue).tag(option)
					}
				}
				.pickerStyle(.segmented)
				.labelsHidden()

				if placementChoice == .header {
					TextField(vaultPrompt: "Header name (e.g. x-api-key)", text: $headerName)
						.textFieldStyle(.plain)
						.font(VaultTypography.tabular(12))
						.padding(.horizontal, 10)
						.frame(height: 30)
						.vaultInputBox()
				} else if placementChoice == .basicPassword {
					TextField(vaultPrompt: "Optional Basic auth username (e.g. api)", text: $basicUsername)
						.textFieldStyle(.plain)
						.font(VaultTypography.tabular(12))
						.padding(.horizontal, 10)
						.frame(height: 30)
						.vaultInputBox()
				} else if placementChoice == .query {
					TextField(vaultPrompt: "Query parameter name", text: $queryParam)
						.textFieldStyle(.plain)
						.font(VaultTypography.tabular(12))
						.padding(.horizontal, 10)
						.frame(height: 30)
						.vaultInputBox()
					VaultInlineWarning(text: "Query-parameter credentials can appear in upstream proxy logs. Restrict the path prefix whenever possible.")
				}

				TextField(
					vaultPrompt: effectiveIsAdminClass ? "Required path prefix allow-list (e.g. /v1/organization)" : "Optional path prefix (e.g. /v1/)",
					text: $pathPrefix
				)
				.textFieldStyle(.plain)
				.font(VaultTypography.tabular(12))
				.padding(.horizontal, 10)
				.frame(height: 30)
				.vaultInputBox()
				.disabled(existingMultiRuleAllowListCount > 1)
				.accessibilityIdentifier("broker-path-prefix-input")

				if existingMultiRuleAllowListCount > 1 {
					Text("This binding has \(existingMultiRuleAllowListCount) path rules. Path and method rules are preserved as configured and cannot be edited from this single-rule form.")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textSecondary)
						.fixedSize(horizontal: false, vertical: true)
				}

				if !pathPrefix.trimmingCharacters(in: .whitespaces).isEmpty {
					HStack {
						Text("Allowed HTTP methods")
							.font(.system(size: 11.5))
							.foregroundStyle(VaultPalette.textSecondary)
						Spacer()
						Picker("", selection: $httpMethodScope) {
							let choices: [HttpMethodScope] = {
								if case .custom = httpMethodScope {
									return HttpMethodScope.standardCases + [httpMethodScope]
								}
								return HttpMethodScope.standardCases
							}()
							ForEach(choices) { scope in
								Text(scope.displayLabel).tag(scope)
							}
						}
						.labelsHidden()
						.frame(width: 190)
						.disabled(existingMultiRuleAllowListCount > 1)
					}

					if existingMultiRuleAllowListCount <= 1 {
						Toggle("Exact path only (do not allow sub-paths)", isOn: $pathExactMatch)
							.toggleStyle(.checkbox)
							.font(.system(size: 11.5))
							.foregroundStyle(VaultPalette.textSecondary)
					}
				}
			}
		}
	}

	private var existingMultiRuleAllowListCount: Int {
		guard case .http(let http)? = existingBinding?.spec,
			case .allowList(let rules) = http.pathPolicy,
			rules.count > 1
		else {
			return 0
		}
		return rules.count
	}

	// MARK: - Disk Cleanup

	private var diskCleanupSection: some View {
		VStack(alignment: .leading, spacing: 8) {
			Toggle(isOn: $cleanDiskCopies) {
				VStack(alignment: .leading, spacing: 2) {
					Text("Comment out raw copies in \(diskMatches.count.counted(".env file"))")
						.font(.system(size: 12.5, weight: .medium))
					Text("Replaces matching secret assignments with a comment instead of a fake [hidden] value so tools outside LPM never trigger failed-login lockouts.")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textTertiary)
				}
			}
			.toggleStyle(.checkbox)

			ForEach(diskMatches) { match in
				let lineSpan = match.endLineNumber > match.lineNumber
					? "\(match.lineNumber)-\(match.endLineNumber)"
					: "\(match.lineNumber)"
				let isSelected = Binding<Bool>(
					get: { selectedDiskMatchIds.contains(match.id) },
					set: { checked in
						if checked {
							selectedDiskMatchIds.insert(match.id)
						} else {
							selectedDiskMatchIds.remove(match.id)
						}
					}
				)
				Toggle(isOn: isSelected) {
					Text("\(match.fileURL.lastPathComponent):\(lineSpan) → \(match.replacementComment)")
						.font(VaultTypography.tabular(11))
						.foregroundStyle(VaultPalette.textSecondary)
						.lineLimit(1)
						.truncationMode(.middle)
				}
				.toggleStyle(.checkbox)
				.disabled(!cleanDiskCopies)
			}
		}
		.padding(12)
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
		.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
	}

	private func completionCard(_ message: String) -> some View {
		HStack(spacing: 10) {
			Image(systemName: "checkmark.shield.fill")
				.foregroundStyle(VaultPalette.greenTintText)
			Text(message)
				.font(.system(size: 12))
				.foregroundStyle(VaultPalette.textPrimary)
			Spacer()
			if let snapshot = undoSnapshot {
				VaultBarButton(title: "Undo .env Edit", disabled: isUndoing, height: 24) {
					guard !isUndoing else { return }
					isUndoing = true
					Task {
						defer { isUndoing = false }
						do {
							try await BlockingWork.run { try EnvFileCommentCleaner.undo(snapshot) }
							undoSnapshot = nil
						} catch {
							localError = error.localizedDescription
						}
					}
				}
			}
		}
		.padding(12)
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.greenTint))
	}

	private func infoRow(_ label: String, value: String) -> some View {
		HStack {
			Text(label)
				.font(.system(size: 11.5))
				.foregroundStyle(VaultPalette.textTertiary)
				.frame(width: 96, alignment: .leading)
			Text(value.escapingDirectionControls)
				.font(VaultTypography.tabular(11.5))
				.foregroundStyle(VaultPalette.textPrimary)
				.lineLimit(1)
				.truncationMode(.middle)
			Spacer()
		}
	}

	// MARK: - Validation & Submission Readiness

	private var parsedHosts: [String] {
		hostsText
			.split(whereSeparator: { $0.isNewline || $0 == "," })
			.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
			.filter { !$0.isEmpty }
	}

	private var canSubmit: Bool {
		if helperBlocksSubmission { return false }
		switch kind {
		case .database:
			if trustPreset == "custom-ca", !Self.isValidCustomCaPem(customCaPem) {
				return false
			}
			if existingBinding != nil && target.prefilledReplacementSecret == nil { return true }
			guard let pg = parsedPG else { return false }
			if !pg.ambiguousCharacters.isEmpty {
				guard confirmedHost.trimmingCharacters(in: .whitespaces).lowercased() == pg.host.lowercased() else {
					return false
				}
			}
			if activeAction.isPostgresReadOnly, pg.isSuperuserRole, !allowSuperuserRoleOverride {
				return false
			}
			return true
		case .apiKey:
			if existingBinding == nil {
				if isUnsupportedInBroker { return false }
				if effectiveRawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
					return false
				}
				let advisory = activePreset ?? detectedPreset
				if advisory?.recommendedInProcess == true, !allowInProcessOverride {
					return false
				}
				if activePreset == nil, customPlaceholderPrefix.utf8.count > 64 {
					return false
				}
			}
			if activeAction.isCloudflareDnsRead {
				let expectedZone = BrokerTaskCatalog.normalizedCloudflareZoneId(cloudflareZoneId)
				if expectedZone == nil && !pathPolicyEdited {
					return false
				}
			}
			guard !parsedHosts.isEmpty else { return false }
			if placementChoice == .header, headerName.trimmingCharacters(in: .whitespaces).isEmpty { return false }
			if placementChoice == .query, queryParam.trimmingCharacters(in: .whitespaces).isEmpty { return false }
			if effectiveIsAdminClass {
				let trimmed = pathPrefix.trimmingCharacters(in: .whitespaces)
				if existingBinding == nil || pathPolicyEdited {
					if trimmed.isEmpty || trimmed == "/" { return false }
				}
			}
			return true
		}
	}

	private func snapshotFormBaseline() {
		formBaseline = FormBaseline(
			trustPreset: trustPreset,
			customCaPem: customCaPem,
			placementChoice: placementChoice,
			headerName: headerName,
			basicUsername: basicUsername,
			queryParam: queryParam,
			pathPrefix: pathPrefix,
			httpMethodScope: httpMethodScope,
			pathExactMatch: pathExactMatch
		)
	}

	private func initializeState() {
		var skipBaselineSnapshot = false
		defer { if !skipBaselineSnapshot { snapshotFormBaseline() } }
		customCaPem = ""
		enteredSecretValue = ""
		allowSuperuserRoleOverride = false

		let folder = store.projectFolder(for: project)
		let schemaOverview = store.keyDescriptions[project.id]?.schema?.overview
		let schemaRule = schemaOverview?.rule(for: target.key)

		cloudflareZonePrefill = BrokerTaskCatalog.prefillPublicCloudflareZoneId(
			in: project,
			environment: target.environment,
			protection: store.protectionRecords[project.id],
			brokeredBindings: store.brokerBindings(for: project.id),
			schemaOverview: schemaOverview
		)
		if case .prefilled(let zoneId, _) = cloudflareZonePrefill {
			cloudflareZoneId = zoneId
		} else {
			cloudflareZoneId = ""
		}

		if let existing = existingBinding {
			repoSuggestion = nil
			switch existing.spec {
			case .postgresql(let pg):
				selectedProviderId = BrokerTaskCatalog.postgresqlProviderId
				selectedActionId = BrokerTaskCatalog.postgresqlConnectActionId
				switch pg.trust {
				case .providerPreset(let preset):
					trustPreset = preset.rawValue
				case .customCa(let pem):
					trustPreset = "custom-ca"
					customCaPem = pem
					showAdvanced = true
				case .bundledRoots, .firstContactPin:
					trustPreset = "system"
				}
			case .http(let http):
				stickyAdminClass = http.isAdminClass
				hostsText = http.hosts.joined(separator: "\n")
				if let presetId = http.presetId,
					let matched = BrokerTaskCatalog.provider(for: presetId)
				{
					selectedProviderId = matched.id
					selectedActionId = matched.tasks[0].id
				} else {
					selectedProviderId = BrokerTaskCatalog.customProviderId
					selectedActionId = BrokerTaskCatalog.customActionId
				}
				if let firstPlacement = http.placements.first {
					switch firstPlacement {
					case .authorizationBearer, .rawAuthorization, .authorizationScheme:
						placementChoice = .bearer
					case .header(let name):
						placementChoice = .header
						headerName = name
					case .basicUsername:
						placementChoice = .basicUsername
					case .basicPassword(let user):
						placementChoice = .basicPassword
						basicUsername = user ?? ""
					case .queryParam(let name, let prefix):
						placementChoice = .query
						queryParam = name
						pathPrefix = prefix ?? ""
					case .websocketJsonField(let prefix, _, _):
						placementChoice = .header
						pathPrefix = prefix
					}
				}
				if case .allowList(let rules) = http.pathPolicy, let firstRule = rules.first {
					pathPrefix = firstRule.pathPrefix
					httpMethodScope = HttpMethodScope.from(methods: firstRule.methods)
					pathExactMatch = firstRule.exact
					if selectedProviderId == BrokerTaskCatalog.cloudflareProviderId,
						rules.count == 1,
						firstRule.exact,
						httpMethodScope == .getOnly,
						let zone = BrokerTaskCatalog.extractCloudflareZoneId(fromPath: firstRule.pathPrefix)
					{
						selectedActionId = BrokerTaskCatalog.cloudflareReadDnsActionId
						cloudflareZoneId = zone
						lastGeneratedCloudflarePath = firstRule.pathPrefix
					} else if selectedProviderId == BrokerTaskCatalog.cloudflareProviderId {
						selectedActionId = BrokerTaskCatalog.defaultHttpActionId
					}
				} else {
					httpMethodScope = .allMethods
					pathExactMatch = false
					if selectedProviderId == BrokerTaskCatalog.cloudflareProviderId {
						selectedActionId = BrokerTaskCatalog.defaultHttpActionId
					}
				}
				if case .prefixed(let prefix, _, _) = http.placeholder {
					customPlaceholderPrefix = prefix
				}
			}
			if let replacement = target.prefilledReplacementSecret,
				case .postgresql = existing.spec
			{
				selectedActionId = BrokerTaskCatalog.postgresqlReadOnlyActionId
				enteredSecretValue = replacement
				reparsePostgresInput(replacement)
			}
			if let proposed = target.prefilledProposal {
				// Snapshot the currently approved scope as baseline before applying
				// the proposed scope so path/placement edits commit cleanly on Save.
				snapshotFormBaseline()
				skipBaselineSnapshot = true
				applyProposal(proposed)
			}
			return
		}

		let resolvedRequest = BrokerRequests.resolve(
			key: target.key,
			inEnvironment: target.environment,
			project: project,
			folder: folder,
			protection: store.protectionRecords[project.id],
			brokeredBindings: store.brokerBindings(for: project.id),
			schemaOverview: schemaOverview
		)
		if let proposal = target.prefilledProposal ?? resolvedRequest?.proposal {
			applyProposal(proposal)
			let raw = currentRawValue
			if case .postgresql = proposal, let pg = PostgresCredentialParser.parse(raw) {
				applyParsedPostgres(pg)
			}
			return
		}

		let resolvedSuggestion = BrokerSuggestions.resolve(key: target.key, inFolder: folder, schemaRule: schemaRule)
		repoSuggestion = resolvedSuggestion

		let raw = currentRawValue
		if let pg = PostgresCredentialParser.parse(raw) {
			selectedProviderId = BrokerTaskCatalog.postgresqlProviderId
			let suggestedAction = (resolvedSuggestion?.presetId == BrokerTaskCatalog.postgresqlProviderId)
				? resolvedSuggestion?.actionId
				: nil
			selectedActionId = suggestedAction ?? BrokerTaskCatalog.postgresqlReadOnlyActionId
			applyParsedPostgres(pg)
			return
		}

		if let detected = ApiKeyProviderCatalog.detect(keyName: target.key, value: raw) {
			detectedPreset = detected
			stickyAdminClass = detected.isAdminClass
		}

		if let suggestion = resolvedSuggestion,
			suggestion.source == .lpmJson,
			let suggestedProvider = BrokerTaskCatalog.provider(for: suggestion.presetId)
		{
			selectedProviderId = suggestedProvider.id
			applyProviderSelection(providerId: suggestedProvider.id, preferredActionId: suggestion.actionId)
		} else if let detected = detectedPreset, !detected.recommendedInProcess {
			selectedProviderId = detected.id
			applyProviderSelection(providerId: detected.id, preferredActionId: nil)
		} else if let suggestion = resolvedSuggestion,
			let suggestedProvider = BrokerTaskCatalog.provider(for: suggestion.presetId)
		{
			selectedProviderId = suggestedProvider.id
			applyProviderSelection(providerId: suggestedProvider.id, preferredActionId: suggestion.actionId)
		} else {
			selectedProviderId = BrokerTaskCatalog.customProviderId
			selectedActionId = BrokerTaskCatalog.customActionId
		}
	}

	private func applyProposal(_ proposal: BrokerRequestProposal) {
		switch proposal {
		case .postgresql(let pg):
			selectedProviderId = BrokerTaskCatalog.postgresqlProviderId
			selectedActionId = pg.actionId
		case .http(let http):
			if let presetId = http.presetId,
				let matched = BrokerTaskCatalog.provider(for: presetId)
			{
				selectedProviderId = matched.id
				selectedActionId = http.actionId ?? matched.tasks[0].id
			} else {
				selectedProviderId = BrokerTaskCatalog.customProviderId
				selectedActionId = BrokerTaskCatalog.customActionId
			}
			hostsText = http.hosts.joined(separator: "\n")
			stickyAdminClass = stickyAdminClass || http.isAdminClass
			if let firstPlacement = http.placements.first {
				switch firstPlacement {
				case .authorizationBearer, .rawAuthorization, .authorizationScheme:
					placementChoice = .bearer
				case .header(let name):
					placementChoice = .header
					headerName = name
				case .basicUsername:
					placementChoice = .basicUsername
				case .basicPassword(let user):
					placementChoice = .basicPassword
					basicUsername = user ?? ""
				case .queryParam(let name, let prefix):
					placementChoice = .query
					queryParam = name
					pathPrefix = prefix ?? ""
				case .websocketJsonField(let prefix, _, _):
					placementChoice = .header
					pathPrefix = prefix
				}
			}
			if let zone = http.cloudflareZoneId {
				cloudflareZoneId = zone
			}
			switch http.pathPolicy {
			case .allowList(let rules):
				if let first = rules.first {
					pathPrefix = first.pathPrefix
					httpMethodScope = HttpMethodScope.from(methods: first.methods)
					pathExactMatch = first.exact
					if http.cloudflareZoneId != nil {
						lastGeneratedCloudflarePath = first.pathPrefix
					}
				}
			case .denyList:
				pathPrefix = ""
				httpMethodScope = .allMethods
				pathExactMatch = false
			}
		}
	}

	private func applyParsedPostgres(_ pg: ParsedPostgresCredential) {
		parsedPG = pg
		pgParseError = nil
		// Leave confirmedHost empty when ambiguous characters appear so the user must explicitly confirm.
		confirmedHost = pg.ambiguousCharacters.isEmpty ? pg.host : ""
		if pg.sslRootCertPath != nil {
			trustPreset = "custom-ca"
			showAdvanced = true
		} else if case .providerPreset(let preset) = pg.trustPreset {
			trustPreset = preset.rawValue
		} else {
			trustPreset = "system"
		}
		if !currentRawValue.isEmpty {
			aliasMatches = PostgresCredentialParser.findCredentialGroupAliasesAcrossEnvironments(
				primaryEnvironment: target.environment,
				primaryKey: target.key,
				primary: pg,
				environments: project.environments
			)
		} else {
			aliasMatches = []
		}
	}

	private func reparsePostgresInput(_ raw: String) {
		let previousTarget = parsedPG.map { ($0.host.lowercased(), $0.port, $0.database, $0.username) }
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else {
			parsedPG = nil
			pgParseError = nil
			aliasMatches = []
			allowSuperuserRoleOverride = false
			return
		}
		if let pg = PostgresCredentialParser.parse(trimmed) {
			let nextTarget = (pg.host.lowercased(), pg.port, pg.database, pg.username)
			if previousTarget == nil || previousTarget! != nextTarget {
				allowSuperuserRoleOverride = false
			}
			applyParsedPostgres(pg)
		} else {
			parsedPG = nil
			pgParseError = "Enter a valid single-host PostgreSQL URI (postgresql://user:pass@host:5432/db), keyword/value string, or jdbc:postgresql URL."
			aliasMatches = []
			allowSuperuserRoleOverride = false
		}
	}

	private func applyProviderSelection(providerId: String, preferredActionId: String?) {
		let provider = BrokerTaskCatalog.provider(for: providerId)
			?? BrokerTaskCatalog.provider(for: BrokerTaskCatalog.customProviderId)!
		let action = BrokerTaskCatalog.action(id: preferredActionId, forProviderId: provider.id)
		selectedActionId = action.id
		allowSuperuserRoleOverride = false

		switch provider.kind {
		case .postgresql:
			reparsePostgresInput(effectiveRawValue)
			snapshotFormBaseline()
		case .http(let presetId):
			applyPreset(id: presetId, action: action)
		case .customHttp:
			applyPreset(id: BrokerTaskCatalog.customProviderId, action: action)
		}
	}

	private func selectTaskAction(_ action: BrokerTaskAction) {
		selectedActionId = action.id
		allowSuperuserRoleOverride = false
		if case .http(let presetId) = activeProvider.kind {
			applyPreset(id: presetId, action: action)
		}
	}

	private func syncCloudflareZonePath(_ rawZone: String) {
		guard activeAction.isCloudflareDnsRead else { return }
		let trimmedCurrent = pathPrefix.trimmingCharacters(in: .whitespaces)
		let canAutoUpdate = trimmedCurrent.isEmpty || trimmedCurrent == lastGeneratedCloudflarePath
		guard canAutoUpdate else { return }
		let nextPath = BrokerTaskCatalog.cloudflareDnsRecordsPath(zoneId: rawZone) ?? ""
		pathPrefix = nextPath
		lastGeneratedCloudflarePath = nextPath
		previousAppliedPathPrefix = nextPath
		httpMethodScope = .getOnly
		pathExactMatch = true
		if existingBinding == nil {
			snapshotFormBaseline()
		}
	}

	private func scanDiskMatches() async {
		guard existingBinding == nil else { return }
		let folder = store.projectFolder(for: project)
		guard !folder.isEmpty else { return }

		let hiddenPreview: String
		var secretValues = Set<String>()
		if kind == .database, let pg = parsedPG {
			hiddenPreview = pg.hiddenDisplayForm
			secretValues.insert(pg.password)
			if !currentRawValue.isEmpty {
				secretValues.insert(currentRawValue)
			}
			for match in aliasMatches {
				if let val = project.value(for: match.key, in: match.environment), !val.isEmpty {
					secretValues.insert(val)
				}
			}
		} else {
			let resolved = Self.resolveApiKeyPlaceholder(
				preset: activePreset,
				rawValue: currentRawValue,
				customPrefix: customPlaceholderPrefix
			)
			hiddenPreview = "[\(resolved.previewPrefix)***]"
			if !currentRawValue.isEmpty {
				secretValues.insert(currentRawValue)
				if let extracted = ApiKeyProviderCatalog.extractPrismaAccelerateSecret(from: currentRawValue) {
					secretValues.insert(extracted)
				}
			}
		}

		guard !secretValues.isEmpty else {
			diskMatches = []
			selectedDiskMatchIds = []
			return
		}

		var forms: [String: String] = [target.key: hiddenPreview]
		for match in aliasMatches {
			forms[match.key] = match.parsed?.hiddenDisplayForm ?? hiddenPreview
		}
		let folderURL = URL(fileURLWithPath: folder)
		let formsSnapshot = forms
		let secretsSnapshot = secretValues
		let pgGroupKey = kind == .database ? parsedPG?.credentialGroupKey : nil
		let matches = await BlockingWork.run {
			EnvFileCommentCleaner.scan(
				projectFolder: folderURL,
				keysAndHiddenForms: formsSnapshot,
				secretValues: secretsSnapshot,
				pgCredentialGroupKey: pgGroupKey
			)
		}
		guard !Task.isCancelled else { return }
		diskMatches = matches
		selectedDiskMatchIds = Set(matches.map(\.id))
	}

	struct PresetFormState: Equatable, Sendable {
		var hostsText: String
		var customPlaceholderPrefix: String
		var pathPrefix: String
		var previousAppliedPresetId: String?
		var previousAppliedHostsText: String?
		var previousAppliedPathPrefix: String?
	}

	nonisolated static func resolveApiKeyPlaceholder(
		preset: ApiKeyProviderPreset?,
		rawValue: String,
		customPrefix: String
	) -> (placeholder: ProjectBindingsRecord.HttpPlaceholderKind, previewPrefix: String) {
		if let preset {
			return preset.resolvedPlaceholder(for: rawValue)
		}
		return ApiKeyProviderCatalog.resolveCustomPlaceholder(prefix: customPrefix)
	}

	nonisolated static func transitionPresetFormState(
		_ current: PresetFormState,
		to presetId: String,
		rawValue: String,
		environmentValues: [String: String]
	) -> (state: PresetFormState, preset: ApiKeyProviderPreset?) {
		var next = current
		guard let preset = ApiKeyProviderCatalog.presets.first(where: { $0.id == presetId }) else {
			// Switching to Custom resets any previously applied preset prefix so a
			// detected provider's prefix (e.g. Stripe's `sk_live_`) never leaks into Custom.
			next.customPlaceholderPrefix = defaultCustomPlaceholderPrefix
			if next.previousAppliedPresetId != nil {
				if let prevHosts = next.previousAppliedHostsText, next.hostsText == prevHosts {
					next.hostsText = ""
				}
				if let prevPath = next.previousAppliedPathPrefix, next.pathPrefix == prevPath {
					next.pathPrefix = ""
				}
			}
			next.previousAppliedPresetId = nil
			next.previousAppliedHostsText = nil
			next.previousAppliedPathPrefix = nil
			return (next, nil)
		}

		if preset.requiresTenantHost {
			if let inferred = ApiKeyProviderCatalog.inferTenantHost(presetId: preset.id, environmentValues: environmentValues) {
				next.hostsText = inferred
			} else {
				next.hostsText = ""
			}
		} else {
			next.hostsText = preset.defaultHosts.joined(separator: "\n")
		}
		let resolved = preset.resolvedPlaceholder(for: rawValue)
		if case .prefixed(let prefix, _, _) = resolved.placeholder {
			next.customPlaceholderPrefix = prefix
		} else {
			next.customPlaceholderPrefix = defaultCustomPlaceholderPrefix
		}
		if case .allowList(let rules) = preset.defaultPathPolicy, let first = rules.first {
			next.pathPrefix = first.pathPrefix
		} else {
			next.pathPrefix = ""
		}
		next.previousAppliedPresetId = preset.id
		next.previousAppliedHostsText = next.hostsText
		next.previousAppliedPathPrefix = next.pathPrefix
		return (next, preset)
	}

	private func applyPreset(id: String, action: BrokerTaskAction) {
		defer { snapshotFormBaseline() }
		let envValues = project.environments[target.environment] ?? [:]
		let (updated, preset) = Self.transitionPresetFormState(
			PresetFormState(
				hostsText: hostsText,
				customPlaceholderPrefix: customPlaceholderPrefix,
				pathPrefix: pathPrefix,
				previousAppliedPresetId: previousAppliedPresetId,
				previousAppliedHostsText: previousAppliedHostsText,
				previousAppliedPathPrefix: previousAppliedPathPrefix
			),
			to: id,
			rawValue: effectiveRawValue,
			environmentValues: envValues
		)
		hostsText = updated.hostsText
		customPlaceholderPrefix = updated.customPlaceholderPrefix
		pathPrefix = updated.pathPrefix
		previousAppliedPresetId = updated.previousAppliedPresetId
		previousAppliedHostsText = updated.previousAppliedHostsText
		previousAppliedPathPrefix = updated.previousAppliedPathPrefix

		guard let preset else {
			httpMethodScope = .allMethods
			pathExactMatch = false
			lastGeneratedCloudflarePath = ""
			return
		}
		if let primaryPlacement = preset.defaultPlacements.first {
			switch primaryPlacement {
			case .authorizationBearer, .rawAuthorization, .authorizationScheme:
				placementChoice = .bearer
			case .header(let name):
				placementChoice = .header
				headerName = name
			case .basicUsername:
				placementChoice = .basicUsername
			case .basicPassword(let user):
				placementChoice = .basicPassword
				basicUsername = user ?? ""
			case .queryParam(let name, let prefix):
				placementChoice = .query
				queryParam = name
				pathPrefix = prefix ?? ""
			case .websocketJsonField(let prefix, _, _):
				placementChoice = .header
				pathPrefix = prefix
			}
		}

		if action.isCloudflareDnsRead {
			let generated = BrokerTaskCatalog.cloudflareDnsRecordsPath(zoneId: cloudflareZoneId) ?? ""
			pathPrefix = generated
			lastGeneratedCloudflarePath = generated
			httpMethodScope = .getOnly
			pathExactMatch = true
			previousAppliedPathPrefix = generated
			return
		}

		lastGeneratedCloudflarePath = ""
		if case .allowList(let rules) = preset.defaultPathPolicy, let first = rules.first {
			pathPrefix = first.pathPrefix
			httpMethodScope = HttpMethodScope.from(methods: first.methods)
			pathExactMatch = first.exact
		} else if case .queryParam = preset.defaultPlacements.first {
			httpMethodScope = .allMethods
			pathExactMatch = false
		} else {
			pathPrefix = ""
			httpMethodScope = .allMethods
			pathExactMatch = false
		}
		previousAppliedPathPrefix = pathPrefix
	}

	private func appendHost(_ host: String) {
		var current = parsedHosts
		guard !current.contains(host.lowercased()) else { return }
		current.append(host.lowercased())
		hostsText = current.joined(separator: "\n")
	}

	static func isValidCustomCaPem(_ pem: String) -> Bool {
		let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
		return trimmed.contains("-----BEGIN CERTIFICATE-----")
			&& trimmed.contains("-----END CERTIFICATE-----")
	}

	static func resolvePostgresTrust(
		choice: String,
		customCaPem: String = "",
		existing: ProjectBindingsRecord.PgUpstreamTrust? = nil,
		trustEdited: Bool = true
	) -> ProjectBindingsRecord.PgUpstreamTrust {
		if let existing, !trustEdited {
			return existing
		}
		switch choice {
		case ProjectBindingsRecord.PgTrustPreset.supabaseRoot2021.rawValue:
			return .providerPreset(preset: .supabaseRoot2021)
		case ProjectBindingsRecord.PgTrustPreset.rdsGlobalBundle.rawValue:
			return .providerPreset(preset: .rdsGlobalBundle)
		case "custom-ca":
			return .customCa(caPem: customCaPem.trimmingCharacters(in: .whitespacesAndNewlines))
		default:
			return .bundledRoots
		}
	}

	static func makeHttpHiddenForm(prefix: String, hosts: [String]) -> String {
		let sanitizedPrefix = BrokerDisplaySanitizer.sanitize(prefix)
		let sanitizedHosts = hosts.map { BrokerDisplaySanitizer.sanitize($0) }
		let raw = "\(sanitizedPrefix)*** → \(sanitizedHosts.joined(separator: ", "))"
		return BrokerDisplaySanitizer.truncateUTF8(raw, maxBytes: 256)
	}

	private func resolvePgTrust(existing: ProjectBindingsRecord.PgUpstreamTrust? = nil) -> ProjectBindingsRecord.PgUpstreamTrust {
		Self.resolvePostgresTrust(
			choice: trustPreset,
			customCaPem: customCaPem,
			existing: existing,
			trustEdited: trustEdited
		)
	}

	private func makeHttpPlacements(existing: [ProjectBindingsRecord.HttpPlacement]? = nil) -> [ProjectBindingsRecord.HttpPlacement] {
		if let existing, !placementEdited {
			return existing
		}
		if !placementEdited, activeAction.isCloudflareDnsRead {
			return [.authorizationBearer]
		}
		if !placementEdited, let preset = activePreset {
			return preset.defaultPlacements
		}
		let trimmedPath = pathPrefix.trimmingCharacters(in: .whitespaces)
		switch placementChoice {
		case .bearer: return [.authorizationBearer]
		case .basicUsername: return [.basicUsername]
		case .basicPassword:
			let user = basicUsername.trimmingCharacters(in: .whitespaces)
			return [.basicPassword(username: user.isEmpty ? nil : user)]
		case .header:
			return [.header(name: headerName.trimmingCharacters(in: .whitespaces).lowercased())]
		case .query:
			return [
				.queryParam(
					name: queryParam.trimmingCharacters(in: .whitespaces),
					pathPrefix: trimmedPath.isEmpty ? nil : trimmedPath
				)
			]
		}
	}

	private func makeHttpPathPolicy(existing: ProjectBindingsRecord.HttpPathPolicy? = nil) -> ProjectBindingsRecord.HttpPathPolicy {
		if let existing, !pathPolicyEdited {
			return existing
		}
		// Never silently drop extra rules from an existing multi-rule allow-list.
		if case .allowList(let existingRules) = existing, existingRules.count > 1 {
			return .allowList(allowed: existingRules)
		}
		if !pathPolicyEdited, activeAction.isCloudflareDnsRead,
			let policy = BrokerTaskCatalog.httpPolicyForAction(
				activeAction,
				preset: activePreset,
				cloudflareZoneId: cloudflareZoneId
			)?.pathPolicy
		{
			return policy
		}
		let trimmed = pathPrefix.trimmingCharacters(in: .whitespaces)
		if !trimmed.isEmpty {
			return .allowList(allowed: [
				.init(methods: httpMethodScope.methods, pathPrefix: trimmed, exact: pathExactMatch)
			])
		}
		if let preset = activePreset {
			return preset.defaultPathPolicy
		}
		return .denyList(denied: [])
	}

	private func submit() {
		guard !isSubmitting else { return }
		localError = nil
		isSubmitting = true
		Task {
			defer { isSubmitting = false }

			if let existing = existingBinding {
				var updated = existing
				if case .postgresql(let existingPg) = existing.spec,
					target.prefilledReplacementSecret != nil,
					let pg = parsedPG
				{
					let effectiveHost = !pg.ambiguousCharacters.isEmpty
						? confirmedHost.trimmingCharacters(in: .whitespaces)
						: pg.host
					let syntax: ProjectBindingsRecord.PgUrlSyntax = switch pg.rawForm {
					case .uri: .uri
					case .keywordValue: .keywordValue
					case .jdbc: .jdbc
					}
					let pgSpec = ProjectBindingsRecord.PostgresqlBinding(
						host: effectiveHost,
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
						trust: resolvePgTrust(existing: existingPg.trust),
						routingOptions: pg.routingOptions,
						discreteKeys: existingPg.discreteKeys
					)
					updated.label = pg.targetLabel
					updated.hiddenForm = pg.hiddenDisplayForm
					updated.credentialGroup = pg.credentialGroupKey
					updated.spec = .postgresql(pgSpec)
					switch await store.replaceBrokeredCredential(
						vaultId: project.id,
						bindingId: existing.id,
						newSecret: Self.secretBytes(from: pg.password),
						updatedBinding: updated
					) {
					case .success:
						enteredSecretValue = ""
						dismiss()
					case .failure(let err):
						localError = err.localizedDescription
					}
					return
				}
				switch existing.spec {
				case .postgresql(var pg):
					pg.trust = resolvePgTrust(existing: pg.trust)
					updated.spec = .postgresql(pg)
				case .http(var http):
					http.hosts = parsedHosts
					http.placements = makeHttpPlacements(existing: http.placements)
					http.pathPolicy = makeHttpPathPolicy(existing: http.pathPolicy)
					http.isAdminClass = http.isAdminClass || effectiveIsAdminClass
					updated.spec = .http(http)
					updated.hiddenForm = Self.makeHttpHiddenForm(prefix: updated.placeholderShape, hosts: http.hosts)
				}
				switch await store.updateBrokeredBinding(updated, for: project) {
				case .success:
					dismiss()
				case .failure(let err):
					localError = err.localizedDescription
				}
				return
			}

			var bindingsToCreate: [ProjectBindingsRecord.BindingRecord] = []
			var secretsToCreate: [BrokeredEngine.CredentialEntry] = []
			var aliasKeysByEnv: [String: [String]] = [:]
			var purgeValues: [SecretBytes] = []

			switch kind {
			case .database:
				guard let pg = parsedPG else {
					localError = "Enter or select a valid PostgreSQL connection string."
					return
				}
				let effectiveHost = !pg.ambiguousCharacters.isEmpty
					? confirmedHost.trimmingCharacters(in: .whitespaces)
					: pg.host

				let allMatches = aliasMatches.isEmpty
					? [PostgresCredentialAliasMatch(environment: target.environment, key: target.key, parsed: pg, createsBinding: true)]
					: aliasMatches

				let resolvedPrimaryTrust = resolvePgTrust()
				let propagatePrimaryTrust = trustEdited || trustPreset == "custom-ca"

				for match in allMatches {
					if let rawVal = project.value(for: match.key, in: match.environment), !rawVal.isEmpty {
						purgeValues.append(Self.secretBytes(from: rawVal))
					}
					if match.createsBinding, let matchPg = match.parsed {
						let matchId = UUID().uuidString.lowercased()
						let isPrimary = match.environment == target.environment && match.key == target.key
						let hostForBinding = isPrimary ? effectiveHost : matchPg.host
						let syntax: ProjectBindingsRecord.PgUrlSyntax
						if match.discreteKeys != nil {
							syntax = .discreteVars
						} else {
							syntax = switch matchPg.rawForm {
							case .uri: .uri
							case .keywordValue: .keywordValue
							case .jdbc: .jdbc
							}
						}
						let pgSpec = ProjectBindingsRecord.PostgresqlBinding(
							host: hostForBinding,
							port: matchPg.port,
							database: matchPg.database,
							user: matchPg.username,
							provider: matchPg.provider,
							mode: matchPg.connectionMode,
							urlSyntax: syntax,
							keptParams: matchPg.keptParameters,
							upstreamAuth: matchPg.upstreamAuth,
							requireChannelBinding: matchPg.requireChannelBinding,
							requireAuth: matchPg.requireAuth,
							plaintextLoopback: matchPg.plaintextLoopback,
							trust: (isPrimary || propagatePrimaryTrust) ? resolvedPrimaryTrust : matchPg.trustPreset,
							routingOptions: matchPg.routingOptions,
							discreteKeys: match.discreteKeys
						)
						let rec = ProjectBindingsRecord.BindingRecord(
							id: matchId,
							generation: 1,
							environment: match.environment,
							key: match.key,
							label: matchPg.targetLabel,
							hiddenForm: matchPg.hiddenDisplayForm,
							placeholderShape: "postgresql-stand-in",
							credentialGroup: matchPg.credentialGroupKey,
							state: .active,
							policy: .init(),
							spec: .postgresql(pgSpec)
						)
						bindingsToCreate.append(rec)
						secretsToCreate.append(.init(bindingId: matchId, secret: Self.secretBytes(from: matchPg.password)))
					} else {
						aliasKeysByEnv[match.environment, default: []].append(match.key)
					}
				}
				purgeValues.append(Self.secretBytes(from: pg.password))

			case .apiKey:
				let rawSecret = effectiveRawValue
				guard !rawSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
					localError = "Paste a credential value before sending through LPM."
					return
				}
				let bindingId = UUID().uuidString.lowercased()
				let preset = activePreset
				let resolvedPlaceholder = Self.resolveApiKeyPlaceholder(
					preset: preset,
					rawValue: rawSecret,
					customPrefix: customPlaceholderPrefix
				)
				let placeholder = resolvedPlaceholder.placeholder
				let previewPrefix = resolvedPlaceholder.previewPrefix
				let httpSpec = ProjectBindingsRecord.HttpBinding(
					hosts: parsedHosts,
					placements: makeHttpPlacements(),
					pathPolicy: makeHttpPathPolicy(),
					presetId: preset?.rustPresetId,
					placeholder: placeholder,
					upstreamTrust: store.settings.useMacTrustedCertificates ? .systemTrustedCerts : .bundledRoots,
					isAdminClass: effectiveIsAdminClass
				)
				let label = BrokerTaskCatalog.bindingLabel(
					provider: activeProvider,
					action: activeAction,
					preset: preset,
					hosts: parsedHosts,
					key: target.key
				)
				let rec = ProjectBindingsRecord.BindingRecord(
					id: bindingId,
					generation: 1,
					environment: target.environment,
					key: target.key,
					label: label,
					hiddenForm: Self.makeHttpHiddenForm(prefix: previewPrefix, hosts: parsedHosts),
					placeholderShape: previewPrefix,
					credentialGroup: nil,
					state: .active,
					policy: .init(),
					spec: .http(httpSpec)
				)
				let effectiveSecret: String
				if preset?.rustPresetId == "prisma-accelerate",
					let extracted = ApiKeyProviderCatalog.extractPrismaAccelerateSecret(from: rawSecret)
				{
					effectiveSecret = extracted
					purgeValues.append(Self.secretBytes(from: rawSecret))
				} else {
					effectiveSecret = rawSecret
				}
				bindingsToCreate.append(rec)
				secretsToCreate.append(.init(bindingId: bindingId, secret: Self.secretBytes(from: effectiveSecret)))
			}

			let request = VaultBrokerConversionRequest(
				vaultId: project.id,
				projectLabel: project.name,
				bindings: bindingsToCreate,
				secrets: secretsToCreate,
				aliasKeysByEnvironment: aliasKeysByEnv,
				purgeValues: purgeValues,
				home: store.lpmHome
			)

			switch await store.convertToBrokered(request) {
			case .success(let outcome):
				enteredSecretValue = ""
				let matchesToApply = cleanDiskCopies
					? diskMatches.filter { selectedDiskMatchIds.contains($0.id) }
					: []
				if !matchesToApply.isEmpty {
					do {
						undoSnapshot = try await BlockingWork.run {
							try EnvFileCommentCleaner.apply(matchesToApply)
						}
					} catch {
						localError = "Credential converted, but couldn’t clean .env files: \(error.localizedDescription)"
					}
				}
				let totalRemoved = outcome.removedRawKeys.values.reduce(0) { $0 + $1.count }
				if totalRemoved > 0 {
					completionSummary = "Converted \(totalRemoved.counted("key")) to Through LPM. Local history and overrides were scrubbed."
				} else {
					completionSummary = "Enabled Through LPM for \(bindingsToCreate.count.counted("key"))."
				}
			case .failure(let err):
				localError = err.localizedDescription
			}
		}
	}

	private func removeBinding(_ binding: ProjectBindingsRecord.BindingRecord) {
		guard !isSubmitting else { return }
		isSubmitting = true
		localError = nil
		Task {
			defer { isSubmitting = false }
			switch await store.removeBrokeredBinding(vaultId: project.id, bindingId: binding.id) {
			case .success:
				dismiss()
			case .failure(let err):
				localError = err.localizedDescription
			}
		}
	}

	private static func secretBytes(from string: String) -> SecretBytes {
		var utf8 = Array(string.utf8)
		defer {
			if !utf8.isEmpty {
				_ = memset_s(&utf8, utf8.count, 0, utf8.count)
			}
		}
		return utf8.withUnsafeBytes { SecretBytes(copying: $0) }
	}
}
