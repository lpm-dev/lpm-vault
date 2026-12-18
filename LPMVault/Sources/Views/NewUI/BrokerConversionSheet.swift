import SwiftUI

/// Target for opening the "Send through LPM" conversion or binding-edit sheet.
struct BrokerConversionTarget: Identifiable, Equatable {
	let projectId: String
	let environment: String
	let key: String
	/// Present when editing an existing Level-3 binding instead of converting a raw key.
	var existingBindingId: String?

	var id: String { "\(projectId)/\(environment)/\(key)/\(existingBindingId ?? "new")" }
}

/// Sheet for converting a database URL or API key to a Level-3 brokered
/// credential ("Send through LPM") or editing/removing an existing binding.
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

	@Bindable var store: VaultStore
	let project: VaultProject
	let target: BrokerConversionTarget

	@Environment(\.dismiss) private var dismiss

	@State private var kind: ConversionKind = .apiKey
	// Database state
	@State private var parsedPG: ParsedPostgresCredential?
	@State private var pgParseError: String?
	@State private var confirmedHost: String = ""
	@State private var trustPreset: String = "system"
	@State private var customCaPem: String = ""
	@State private var aliasMatches: [PostgresCredentialAliasMatch] = []
	// API key state
	@State private var selectedPresetId: String = "custom"
	@State private var detectedPreset: ApiKeyProviderPreset?
	@State private var allowInProcessOverride = false
	@State private var stickyAdminClass = false
	@State private var hostsText: String = ""
	@State private var placementChoice: PlacementChoice = .bearer
	@State private var headerName: String = "x-api-key"
	@State private var basicUsername: String = ""
	@State private var queryParam: String = "apikey"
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

	@State private var pathPrefix: String = ""
	@State private var httpMethodScope: HttpMethodScope = .allMethods
	@State private var pathExactMatch: Bool = false
	@State private var formBaseline = FormBaseline()
	@State private var customPlaceholderPrefix: String = BrokerConversionSheet.defaultCustomPlaceholderPrefix
	@State private var previousAppliedPresetId: String?
	@State private var previousAppliedHostsText: String?
	@State private var previousAppliedPathPrefix: String?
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

	private var currentRawValue: String {
		project.value(for: target.key, in: target.environment) ?? ""
	}

	private var activePreset: ApiKeyProviderPreset? {
		ApiKeyProviderCatalog.presets.first { $0.id == selectedPresetId }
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
		"\(target.id)|\(kind.rawValue)|\(selectedPresetId)"
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			header
			VaultHairline()

			ScrollView {
				VStack(alignment: .leading, spacing: 16) {
					explanationBanner

					if let existing = existingBinding {
						existingBindingStatus(existing)
					} else {
						Picker("Credential type", selection: $kind) {
							ForEach(ConversionKind.allCases) { option in
								Text(option.rawValue).tag(option)
							}
						}
						.pickerStyle(.segmented)
						.labelsHidden()
					}

					switch kind {
					case .database:
						databaseSection
					case .apiKey:
						apiKeySection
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
		.frame(width: 580, height: 610)
		.background(VaultPalette.content)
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
		Text("Hide this password from AI agents. Your app and your agents get a stand-in that only works through LPM on this Mac. There’s nothing to retype, and from now on nothing to rotate. If an agent or a tool has already seen this password, only changing it fixes that.")
			.font(.system(size: 12))
			.foregroundStyle(VaultPalette.textSecondary)
			.fixedSize(horizontal: false, vertical: true)
			.padding(12)
			.frame(maxWidth: .infinity, alignment: .leading)
			.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
			.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
	}

	private func existingBindingStatus(_ binding: ProjectBindingsRecord.BindingRecord) -> some View {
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
	}

	// MARK: - Database Section

	private var databaseSection: some View {
		VStack(alignment: .leading, spacing: 12) {
			if let pg = parsedPG {
				VStack(alignment: .leading, spacing: 6) {
					Text("UPSTREAM DATABASE").vaultSectionLabel()
					infoRow("Host", value: "\(pg.host):\(pg.port)")
					infoRow("User", value: pg.username)
					infoRow("Database", value: pg.database)
					infoRow("Mode", value: pg.connectionMode.rawValue)
					if let endpoint = pg.neonEndpointId {
						infoRow("Neon Endpoint", value: endpoint)
					}
					if pg.plaintextLoopback {
						infoRow("TLS", value: "Local loopback plaintext (sslmode=disable)")
					}
				}
				.padding(12)
				.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
				.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))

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
					VaultInlineWarning(text: "This database user (\(pg.username.escapingDirectionControls)) looks like a superuser or admin role. Consider using a scoped role for local development.")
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
					VaultInlineWarning(text: "This connection string references sslrootcert=\(rootCert.escapingDirectionControls). Paste the PEM CA certificate below or choose a built-in trust store before converting.")
				}

				VStack(alignment: .leading, spacing: 6) {
					Text("TLS TRUST").vaultSectionLabel()
					Picker("TLS Trust", selection: $trustPreset) {
						Text("System roots").tag("system")
						Text("Supabase Root 2021").tag(ProjectBindingsRecord.PgTrustPreset.supabaseRoot2021.rawValue)
						Text("RDS Global Bundle").tag(ProjectBindingsRecord.PgTrustPreset.rdsGlobalBundle.rawValue)
						Text("Custom CA").tag("custom-ca")
					}
					.pickerStyle(.segmented)
					.labelsHidden()

					if trustPreset == "custom-ca" {
						TextEditor(text: $customCaPem)
							.font(VaultTypography.tabular(11))
							.frame(height: 80)
							.padding(6)
							.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.control))
							.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.inputBorder, lineWidth: 1))
					}
				}
			} else if let existing = existingBinding, case .postgresql(let pgSpec) = existing.spec {
				VStack(alignment: .leading, spacing: 6) {
					Text("UPSTREAM DATABASE").vaultSectionLabel()
					infoRow("Host", value: "\(pgSpec.host):\(pgSpec.port)")
					infoRow("User", value: pgSpec.user)
					infoRow("Database", value: pgSpec.database)
				}
				.padding(12)
				.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
				.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))

				if case .firstContactPin = pgSpec.trust {
					VaultInlineWarning(text: "This binding uses a first-contact certificate pin. Changing TLS trust below will replace the pin.")
				} else if case .customCa = pgSpec.trust {
					VaultInlineWarning(text: "This binding uses a custom CA certificate. Editing it below replaces the stored CA.")
				}

				VStack(alignment: .leading, spacing: 6) {
					Text("TLS TRUST").vaultSectionLabel()
					Picker("TLS Trust", selection: $trustPreset) {
						Text("System roots").tag("system")
						Text("Supabase Root 2021").tag(ProjectBindingsRecord.PgTrustPreset.supabaseRoot2021.rawValue)
						Text("RDS Global Bundle").tag(ProjectBindingsRecord.PgTrustPreset.rdsGlobalBundle.rawValue)
						Text("Custom CA").tag("custom-ca")
					}
					.pickerStyle(.segmented)
					.labelsHidden()

					if trustPreset == "custom-ca" {
						TextEditor(text: $customCaPem)
							.font(VaultTypography.tabular(11))
							.frame(height: 80)
							.padding(6)
							.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.control))
							.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.inputBorder, lineWidth: 1))
					}
				}
			} else {
				VaultInlineWarning(text: pgParseError ?? "This value isn’t a supported single-host PostgreSQL URI, keyword/value string, or jdbc:postgresql URL.")
			}
		}
	}

	// MARK: - API Key Section

	private var apiKeySection: some View {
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

			if existingBinding == nil {
				VStack(alignment: .leading, spacing: 6) {
					Text("PROVIDER PRESET").vaultSectionLabel()
					Picker("Provider preset", selection: $selectedPresetId) {
						Text("Custom / Unknown site").tag("custom")
						ForEach(ApiKeyProviderCatalog.presets) { preset in
							Text(preset.displayName).tag(preset.id)
						}
					}
					.labelsHidden()
					.onChange(of: selectedPresetId) { _, newId in
						applyPreset(id: newId)
					}
				}
			}

			if let preset = activePreset {
				if preset.isAdminClass {
					VaultInlineWarning(text: "\(preset.displayName) is an admin-class key. Enter a specific API path prefix allow-list (never catch-all '/').")
				}
				if let note = preset.warning {
					VaultInlineWarning(text: note)
				}
				if preset.requiresTenantHost, parsedHosts.isEmpty, let hint = preset.tenantSuffixHint {
					VaultInlineWarning(text: "Enter your exact project hostname (for example \(hint)). Wildcards are not allowed for multi-tenant providers.")
				}
			} else if effectiveIsAdminClass {
				VaultInlineWarning(text: "Admin-class key detected. An explicit path prefix allow-list (not '/') is required.")
			}

			VStack(alignment: .leading, spacing: 6) {
				Text("ALLOWED HOSTS (ONE PER LINE)").vaultSectionLabel()
				TextEditor(text: $hostsText)
					.font(VaultTypography.tabular(12))
					.frame(height: 70)
					.padding(6)
					.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.control))
					.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.inputBorder, lineWidth: 1))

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

	// MARK: - Logic

	private var parsedHosts: [String] {
		hostsText
			.split(whereSeparator: { $0.isNewline || $0 == "," })
			.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
			.filter { !$0.isEmpty }
	}

	private var canSubmit: Bool {
		switch kind {
		case .database:
			if trustPreset == "custom-ca", !Self.isValidCustomCaPem(customCaPem) {
				return false
			}
			if existingBinding != nil { return true }
			guard let pg = parsedPG else { return false }
			if !pg.ambiguousCharacters.isEmpty {
				return confirmedHost.trimmingCharacters(in: .whitespaces).lowercased() == pg.host.lowercased()
			}
			return true
		case .apiKey:
			if existingBinding == nil {
				if isUnsupportedInBroker { return false }
				let advisory = activePreset ?? detectedPreset
				if advisory?.recommendedInProcess == true, !allowInProcessOverride {
					return false
				}
				if activePreset == nil, customPlaceholderPrefix.utf8.count > 64 {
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
		defer { snapshotFormBaseline() }
		customCaPem = ""

		if let existing = existingBinding {
			switch existing.spec {
			case .postgresql(let pg):
				kind = .database
				switch pg.trust {
				case .providerPreset(let preset):
					trustPreset = preset.rawValue
				case .customCa(let pem):
					trustPreset = "custom-ca"
					customCaPem = pem
				case .bundledRoots, .firstContactPin:
					trustPreset = "system"
				}
			case .http(let http):
				kind = .apiKey
				stickyAdminClass = http.isAdminClass
				hostsText = http.hosts.joined(separator: "\n")
				if let presetId = http.presetId {
					selectedPresetId = ApiKeyProviderCatalog.presets.first {
						$0.id == presetId || $0.rustPresetId == presetId
					}?.id ?? "custom"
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
				} else {
					httpMethodScope = .allMethods
					pathExactMatch = false
				}
				if case .prefixed(let prefix, _, _) = http.placeholder {
					customPlaceholderPrefix = prefix
				}
			}
			return
		}

		let raw = currentRawValue
		if let pg = PostgresCredentialParser.parse(raw) {
			kind = .database
			parsedPG = pg
			// Leave confirmedHost empty when ambiguous characters appear so the user must explicitly confirm.
			confirmedHost = pg.ambiguousCharacters.isEmpty ? pg.host : ""
			if pg.sslRootCertPath != nil {
				trustPreset = "custom-ca"
			} else if case .providerPreset(let preset) = pg.trustPreset {
				trustPreset = preset.rawValue
			} else {
				trustPreset = "system"
			}
			aliasMatches = PostgresCredentialParser.findCredentialGroupAliasesAcrossEnvironments(
				primaryEnvironment: target.environment,
				primaryKey: target.key,
				primary: pg,
				environments: project.environments
			)
		} else {
			kind = .apiKey
			if let detected = ApiKeyProviderCatalog.detect(keyName: target.key, value: raw) {
				detectedPreset = detected
				stickyAdminClass = detected.isAdminClass
				if !detected.recommendedInProcess {
					selectedPresetId = detected.id
					applyPreset(id: detected.id)
				}
			}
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
			secretValues.insert(currentRawValue)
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

	private func applyPreset(id: String) {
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
			rawValue: currentRawValue,
			environmentValues: envValues
		)
		hostsText = updated.hostsText
		customPlaceholderPrefix = updated.customPlaceholderPrefix
		pathPrefix = updated.pathPrefix
		previousAppliedPresetId = updated.previousAppliedPresetId
		previousAppliedHostsText = updated.previousAppliedHostsText
		previousAppliedPathPrefix = updated.previousAppliedPathPrefix

		guard let preset else { return }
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
		if case .allowList(let rules) = preset.defaultPathPolicy, let first = rules.first {
			pathPrefix = first.pathPrefix
			pathExactMatch = first.exact
		} else if case .queryParam = preset.defaultPlacements.first {
			// Preserve query-param default path prefix assigned above.
			pathExactMatch = false
		} else {
			pathPrefix = ""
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
				guard !currentRawValue.isEmpty else {
					localError = "The selected key has no stored value to convert."
					return
				}
				let bindingId = UUID().uuidString.lowercased()
				let preset = activePreset
				let resolvedPlaceholder = Self.resolveApiKeyPlaceholder(
					preset: preset,
					rawValue: currentRawValue,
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
				let label = preset?.displayName ?? parsedHosts.first ?? target.key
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
					let extracted = ApiKeyProviderCatalog.extractPrismaAccelerateSecret(from: currentRawValue)
				{
					effectiveSecret = extracted
					purgeValues.append(Self.secretBytes(from: currentRawValue))
				} else {
					effectiveSecret = currentRawValue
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
				completionSummary = "Converted \(totalRemoved.counted("key")) to Through LPM. Local history and overrides were scrubbed."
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
