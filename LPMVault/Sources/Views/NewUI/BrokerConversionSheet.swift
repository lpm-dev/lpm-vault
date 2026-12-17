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
		case bearer = "Authorization: Bearer"
		case header = "Header"
		case basic = "HTTP Basic"
		case query = "Query parameter"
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
	@State private var aliasKeys: [String] = []
	// API key state
	@State private var selectedPresetId: String = "custom"
	@State private var detectedPreset: ApiKeyProviderPreset?
	@State private var hostsText: String = ""
	@State private var placementChoice: PlacementChoice = .bearer
	@State private var headerName: String = "x-api-key"
	@State private var queryParam: String = "apikey"
	@State private var pathPrefix: String = ""
	@State private var customPlaceholderPrefix: String = "lpm_"
	// Disk cleanup preview
	@State private var diskMatches: [EnvFileCleanupMatch] = []
	@State private var cleanDiskCopies = true
	@State private var undoSnapshot: EnvFileCleanupSnapshot?
	// Submission
	@State private var isSubmitting = false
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
				if let existing = existingBinding {
					VaultBarButton(title: "Remove Binding", disabled: isSubmitting) {
						removeBinding(existing)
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
		.frame(width: 560, height: 580)
		.background(VaultPalette.content)
		.onAppear(perform: initializeState)
	}

	private var header: some View {
		HStack(alignment: .center, spacing: 10) {
			VStack(alignment: .leading, spacing: 3) {
				Text(existingBinding == nil ? "Send \(target.key) through LPM" : "Broker binding for \(target.key)")
					.font(.system(size: 16, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
				Text("\(project.name) · \(VaultProject.displayName(for: target.environment))")
					.font(.system(size: 12))
					.foregroundStyle(VaultPalette.textTertiary)
			}
			Spacer()
			VaultSheetCloseButton { dismiss() }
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
				}
				.padding(12)
				.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
				.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))

				if !pg.ambiguousCharacters.isEmpty {
					VStack(alignment: .leading, spacing: 6) {
						VaultInlineWarning(text: "The password or URL contains raw \(pg.ambiguousCharacters.joined(separator: ", ")). Confirm the exact upstream host before converting.")
						TextField(vaultPrompt: "Confirm upstream host", text: $confirmedHost)
							.textFieldStyle(.plain)
							.font(VaultTypography.tabular(12))
							.padding(.horizontal, 10)
							.frame(height: 30)
							.vaultInputBox()
					}
				}

				if pg.isSuperuserRole {
					VaultInlineWarning(text: "This database user (\(pg.username)) looks like a superuser or admin role. Consider using a scoped role for local development.")
				}

				if aliasKeys.count > 1 {
					let companions = aliasKeys.filter { $0 != target.key }
					VStack(alignment: .leading, spacing: 4) {
						Text("CREDENTIAL GROUP").vaultSectionLabel()
						Text("These keys share the same database login and will convert together: \(companions.joined(separator: ", "))")
							.font(.system(size: 12))
							.foregroundStyle(VaultPalette.textSecondary)
							.fixedSize(horizontal: false, vertical: true)
					}
				}

				VStack(alignment: .leading, spacing: 6) {
					Text("TLS TRUST").vaultSectionLabel()
					Picker("TLS Trust", selection: $trustPreset) {
						Text("System roots").tag("system")
						Text("Supabase Root 2021").tag("supabase-root-2021")
						Text("RDS Global Bundle").tag("rds-global-bundle")
					}
					.pickerStyle(.segmented)
					.labelsHidden()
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

				VStack(alignment: .leading, spacing: 6) {
					Text("TLS TRUST").vaultSectionLabel()
					Picker("TLS Trust", selection: $trustPreset) {
						Text("System roots").tag("system")
						Text("Supabase Root 2021").tag("supabase-root-2021")
						Text("RDS Global Bundle").tag("rds-global-bundle")
					}
					.pickerStyle(.segmented)
					.labelsHidden()
				}
			} else {
				VaultInlineWarning(text: pgParseError ?? "This value isn’t a recognized PostgreSQL URI, keyword/value string, or jdbc:postgresql URL.")
			}
		}
	}

	// MARK: - API Key Section

	private var apiKeySection: some View {
		VStack(alignment: .leading, spacing: 12) {
			if let detectedPreset, detectedPreset.recommendedInProcess, let warning = detectedPreset.warning {
				VaultInlineWarning(text: warning)
			}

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

			if let preset = ApiKeyProviderCatalog.presets.first(where: { $0.id == selectedPresetId }) {
				if preset.isAdminClass {
					VaultInlineWarning(text: "\(preset.displayName) is an admin-class key. LPM holds it in the broker and pins its exact host and header placement.")
				}
				if let note = preset.warning {
					VaultInlineWarning(text: note)
				}
			}

			VStack(alignment: .leading, spacing: 6) {
				Text("ALLOWED HOSTS (ONE PER LINE)").vaultSectionLabel()
				TextEditor(text: $hostsText)
					.font(VaultTypography.tabular(12))
					.frame(height: 70)
					.padding(6)
					.background(RoundedRectangle(cornerRadius: 7).fill(VaultPalette.control))
					.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaultPalette.inputBorder, lineWidth: 1))

				if !observedHosts.isEmpty {
					VStack(alignment: .leading, spacing: 4) {
						Text("Sites your app talked to")
							.font(.system(size: 11, weight: .semibold))
							.foregroundStyle(VaultPalette.textTertiary)
						VaultFlowLayout(spacing: 6, lineSpacing: 6) {
							ForEach(observedHosts, id: \.self) { host in
								Button("+ \(host)") {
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
				} else if placementChoice == .query {
					TextField(vaultPrompt: "Query parameter name", text: $queryParam)
						.textFieldStyle(.plain)
						.font(VaultTypography.tabular(12))
						.padding(.horizontal, 10)
						.frame(height: 30)
						.vaultInputBox()
					VaultInlineWarning(text: "Query-parameter credentials can appear in upstream proxy logs. Restrict the path prefix whenever possible.")
				}

				TextField(vaultPrompt: "Optional path prefix (e.g. /v1/)", text: $pathPrefix)
					.textFieldStyle(.plain)
					.font(VaultTypography.tabular(12))
					.padding(.horizontal, 10)
					.frame(height: 30)
					.vaultInputBox()
			}
		}
	}

	// MARK: - Disk Cleanup

	private var diskCleanupSection: some View {
		VStack(alignment: .leading, spacing: 8) {
			Toggle(isOn: $cleanDiskCopies) {
				VStack(alignment: .leading, spacing: 2) {
					Text("Comment out raw copies in \(diskMatches.count.counted(".env file"))")
						.font(.system(size: 12.5, weight: .medium))
					Text("Replaces each assignment with a comment instead of a fake [hidden] value so tools outside LPM never trigger failed-login lockouts.")
						.font(.system(size: 11))
						.foregroundStyle(VaultPalette.textTertiary)
				}
			}
			.toggleStyle(.checkbox)

			ForEach(diskMatches) { match in
				Text("\(match.fileURL.lastPathComponent):\(match.lineNumber) → \(match.replacementComment)")
					.font(VaultTypography.tabular(11))
					.foregroundStyle(VaultPalette.textSecondary)
					.lineLimit(1)
					.truncationMode(.middle)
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
				VaultBarButton(title: "Undo .env Edit", height: 24) {
					try? EnvFileCommentCleaner.undo(snapshot)
					undoSnapshot = nil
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
			Text(value)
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
			if existingBinding != nil { return true }
			guard let pg = parsedPG else { return false }
			if !pg.ambiguousCharacters.isEmpty {
				return !confirmedHost.trimmingCharacters(in: .whitespaces).isEmpty
			}
			return true
		case .apiKey:
			guard !parsedHosts.isEmpty else { return false }
			if placementChoice == .header, headerName.trimmingCharacters(in: .whitespaces).isEmpty { return false }
			if placementChoice == .query, queryParam.trimmingCharacters(in: .whitespaces).isEmpty { return false }
			return true
		}
	}

	private func initializeState() {
		if let existing = existingBinding {
			switch existing.spec {
			case .postgresql(let pg):
				kind = .database
				if case .providerPreset(let preset) = pg.trust {
					trustPreset = preset.rawValue
				} else {
					trustPreset = "system"
				}
			case .http(let http):
				kind = .apiKey
				hostsText = http.hosts.joined(separator: "\n")
				if let presetId = http.presetId { selectedPresetId = presetId }
				if let firstPlacement = http.placements.first {
					switch firstPlacement {
					case .authorizationBearer, .rawAuthorization, .authorizationScheme:
						placementChoice = .bearer
					case .header(let name):
						placementChoice = .header
						headerName = name
					case .basicUsername, .basicPassword:
						placementChoice = .basic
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
			confirmedHost = pg.host
			if case .providerPreset(let preset) = pg.trustPreset {
				trustPreset = preset.rawValue
			} else {
				trustPreset = "system"
			}
			let envValues = project.environments[target.environment] ?? [:]
			aliasKeys = PostgresCredentialParser.findCredentialGroupAliases(
				primaryKey: target.key,
				primary: pg,
				values: envValues
			)
		} else {
			kind = .apiKey
			if let detected = ApiKeyProviderCatalog.detect(keyName: target.key, value: raw) {
				detectedPreset = detected
				if !detected.recommendedInProcess {
					selectedPresetId = detected.id
					applyPreset(id: detected.id)
				}
			}
		}

		let folder = store.projectFolder(for: project)
		if !folder.isEmpty {
			var forms: [String: String] = [:]
			let hiddenPreview = kind == .database
				? (parsedPG?.hiddenDisplayForm ?? "[hidden]")
				: "[\(customPlaceholderPrefix)***]"
			let keysToScan = aliasKeys.isEmpty ? [target.key] : aliasKeys
			for k in keysToScan {
				forms[k] = hiddenPreview
			}
			diskMatches = EnvFileCommentCleaner.scan(
				projectFolder: URL(fileURLWithPath: folder),
				keysAndHiddenForms: forms
			)
		}
	}

	private func applyPreset(id: String) {
		guard let preset = ApiKeyProviderCatalog.presets.first(where: { $0.id == id }) else { return }
		hostsText = preset.defaultHosts.joined(separator: "\n")
		customPlaceholderPrefix = preset.placeholderPrefix
		if id == "anthropic" || id == "anthropic-admin" {
			placementChoice = .header
			headerName = "x-api-key"
		} else if id == "supabase-secret" || id == "supabase-legacy" {
			placementChoice = .header
			headerName = "apikey"
		} else {
			placementChoice = .bearer
		}
	}

	private func appendHost(_ host: String) {
		var current = parsedHosts
		guard !current.contains(host.lowercased()) else { return }
		current.append(host.lowercased())
		hostsText = current.joined(separator: "\n")
	}

	private func resolvePgTrust() -> ProjectBindingsRecord.PgUpstreamTrust {
		switch trustPreset {
		case "supabase-root-2021": .providerPreset(preset: .supabaseRoot2021)
		case "rds-global-bundle": .providerPreset(preset: .rdsGlobalBundle)
		default: .bundledRoots
		}
	}

	private func makeHttpPlacement() -> ProjectBindingsRecord.HttpPlacement {
		let trimmedPath = pathPrefix.trimmingCharacters(in: .whitespaces)
		switch placementChoice {
		case .bearer: return .authorizationBearer
		case .basic: return .basicUsername
		case .header: return .header(name: headerName.trimmingCharacters(in: .whitespaces))
		case .query:
			return .queryParam(
				name: queryParam.trimmingCharacters(in: .whitespaces),
				pathPrefix: trimmedPath.isEmpty ? nil : trimmedPath
			)
		}
	}

	private func makeHttpPathPolicy() -> ProjectBindingsRecord.HttpPathPolicy {
		let trimmed = pathPrefix.trimmingCharacters(in: .whitespaces)
		guard !trimmed.isEmpty else { return .denyList(denied: []) }
		return .allowList(allowed: [.init(pathPrefix: trimmed)])
	}

	private func submit() {
		localError = nil
		isSubmitting = true
		Task {
			defer { isSubmitting = false }

			if let existing = existingBinding {
				var updated = existing
				switch existing.spec {
				case .postgresql(var pg):
					pg.trust = resolvePgTrust()
					updated.spec = .postgresql(pg)
				case .http(var http):
					http.hosts = parsedHosts
					http.placements = [makeHttpPlacement()]
					http.pathPolicy = makeHttpPathPolicy()
					updated.spec = .http(http)
				}
				switch await store.updateBrokeredBinding(updated, for: project) {
				case .success:
					dismiss()
				case .failure(let err):
					localError = err.localizedDescription
				}
				return
			}

			let bindingId = UUID().uuidString.lowercased()
			let binding: ProjectBindingsRecord.BindingRecord
			let secretBytes: SecretBytes
			var purgeValues: [SecretBytes] = []
			let extraAliases = aliasKeys.filter { $0 != target.key }

			switch kind {
			case .database:
				guard let pg = parsedPG else {
					localError = "Enter or select a valid PostgreSQL connection string."
					return
				}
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
					trust: resolvePgTrust(),
					routingOptions: pg.keptParameters["options"]
				)
				binding = ProjectBindingsRecord.BindingRecord(
					id: bindingId,
					generation: 1,
					environment: target.environment,
					key: target.key,
					label: pg.targetLabel,
					hiddenForm: pg.hiddenDisplayForm,
					placeholderShape: "postgresql-stand-in",
					credentialGroup: pg.credentialGroupKey,
					state: .active,
					policy: .init(),
					spec: .postgresql(pgSpec)
				)
				secretBytes = Self.secretBytes(from: pg.password)
				purgeValues.append(Self.secretBytes(from: currentRawValue))
			case .apiKey:
				guard !currentRawValue.isEmpty else {
					localError = "The selected key has no stored value to convert."
					return
				}
				let preset = ApiKeyProviderCatalog.presets.first { $0.id == selectedPresetId }
				let placeholderPrefix = customPlaceholderPrefix.isEmpty ? "lpm_" : customPlaceholderPrefix
				let placeholderLength = UInt16(min(512, max(48, placeholderPrefix.utf8.count + 24)))
				let httpSpec = ProjectBindingsRecord.HttpBinding(
					hosts: parsedHosts,
					placements: [makeHttpPlacement()],
					pathPolicy: makeHttpPathPolicy(),
					presetId: preset?.id,
					placeholder: .prefixed(prefix: placeholderPrefix, charset: .alphanumeric, length: placeholderLength),
					upstreamTrust: store.settings.useMacTrustedCertificates ? .systemTrustedCerts : .bundledRoots,
					isAdminClass: preset?.isAdminClass ?? false
				)
				let label = preset?.displayName ?? parsedHosts.first ?? target.key
				binding = ProjectBindingsRecord.BindingRecord(
					id: bindingId,
					generation: 1,
					environment: target.environment,
					key: target.key,
					label: label,
					hiddenForm: "\(placeholderPrefix)*** → \(parsedHosts.joined(separator: ", "))",
					placeholderShape: placeholderPrefix,
					credentialGroup: nil,
					state: .active,
					policy: .init(),
					spec: .http(httpSpec)
				)
				secretBytes = Self.secretBytes(from: currentRawValue)
			}

			var request = VaultBrokerConversionRequest(
				vaultId: project.id,
				projectLabel: project.name,
				bindings: [binding],
				secrets: [.init(bindingId: bindingId, secret: secretBytes)],
				aliasKeysByEnvironment: extraAliases.isEmpty ? [:] : [target.environment: extraAliases],
				purgeValues: purgeValues,
				home: store.lpmHome
			)
			for alias in extraAliases {
				if let aliasVal = project.value(for: alias, in: target.environment), !aliasVal.isEmpty {
					request.purgeValues.append(Self.secretBytes(from: aliasVal))
				}
			}

			switch await store.convertToBrokered(request) {
			case .success(let outcome):
				if cleanDiskCopies, !diskMatches.isEmpty {
					undoSnapshot = try? EnvFileCommentCleaner.apply(diskMatches)
				}
				let count = (outcome.removedRawKeys[target.environment] ?? []).count
				completionSummary = "Converted \(count.counted("key")) to Through LPM. Local history and overrides were scrubbed."
			case .failure(let err):
				localError = err.localizedDescription
			}
		}
	}

	private func removeBinding(_ binding: ProjectBindingsRecord.BindingRecord) {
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
