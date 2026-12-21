import AppKit
import SwiftUI

/// One environment's route through LPM in the key inspector, drawn as the
/// path the key takes: your app, LPM Vault on this Mac, then the destination.
/// The credential belongs to the Vault stop and the scope to the destination,
/// so replacing one never competes with changing the other.
///
/// It also shows what lpm.json asks for before there's a route: the paste
/// field of a prepared key, or, under an ordinary value, the offer to send it
/// through LPM.
struct VaultBrokerRouteSection: View {
	@Bindable var store: VaultStore
	let project: VaultProject
	let key: String
	let environment: String
	/// lpm.json's request for the key here, as the inspector read it this render.
	let request: ResolvedBrokerRequest?
	let environmentColor: Color
	/// Opens the broker sheet to set up, change or review the scope; nil where there's no sheet to open.
	var onOpenBrokerSheet: ((BrokerConversionTarget) -> Void)?
	/// Adds an ordinary value instead, when lpm.json's request can't be used.
	var onAddValue: () -> Void = {}
	var agentRegistration: AgentRegistrationService = .shared

	@State private var secretDraft = ""
	@State private var zoneInput = ""
	@State private var allowsSuperuser = false
	/// The server, database and role the superuser override was given for.
	@State private var superuserTarget = ""
	@State private var isSaving = false
	@State private var saveError: String?
	/// Bumped to read lpm.json again after Save found it changed.
	@State private var refreshCount = 0
	@State private var helperStatus: AgentRegistrationStatus = .enabled
	@State private var isEnablingHelper = false
	@State private var helperError: String?

	@State private var revealedSecret: String?
	/// Moves with every hide, so a reveal still reading when values were hidden shows nothing.
	@State private var revealRequest = 0
	@State private var isRevealing = false
	@State private var revealError: String?
	@State private var hideRevealed: Task<Void, Never>?
	@State private var isReplacing = false
	@State private var replacementDraft = ""
	@State private var isSavingReplacement = false
	@State private var replaceError: String?
	@State private var replaceConfirmation: String?

	var body: some View {
		let binding = store.binding(for: key, in: environment, projectId: project.id)
		// The inspector's read serves until a typed zone, or lpm.json changing under Save, asks for another.
		let request = zoneInput.isEmpty && refreshCount == 0 ? self.request : resolvedRequest()
		Group {
			if let binding {
				approvedRoute(binding, request: request)
			} else if let request, project.value(for: key, in: environment) != nil {
				requestOffer(request)
			} else if let request {
				if request.status == .invalid {
					invalidRequest(request)
				} else {
					preparedRoute(request)
				}
			}
		}
		.task(id: "\(project.id)/\(environment)/\(key)") {
			await refreshHelperStatus()
			if store.binding(for: key, in: environment, projectId: project.id) != nil {
				await store.refreshAgentStateUnlessRefreshing()
			}
		}
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
			Task {
				await refreshHelperStatus()
				if store.binding(for: key, in: environment, projectId: project.id) != nil {
					await store.refreshAgentStateUnlessRefreshing()
				}
			}
		}
		.onChange(of: [saveError, replaceError, revealError, helperError].compactMap { $0 }) { old, new in
			// A problem appearing after a save, replace or reveal is said as it appears, where it can't be seen from the focused control.
			if let added = new.first(where: { !old.contains($0) }) {
				AccessibilityNotification.Announcement(added).post()
			}
		}
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
			hideSecret()
		}
		.onChange(of: store.valueAccess.hideGeneration) { _, _ in
			hideSecret()
			clearDrafts()
		}
		.onChange(of: store.binding(for: key, in: environment, projectId: project.id)?.generation) { _, _ in
			hideSecret()
		}
		.onDisappear {
			hideSecret()
			clearDrafts()
		}
	}

	// MARK: - Approved route

	private func approvedRoute(_ binding: ProjectBindingsRecord.BindingRecord, request: ResolvedBrokerRequest?) -> some View {
		let scope = BrokerScope(binding: binding)
		let line: VaultRouteLine.Style = switch binding.state {
		case .active: .open
		case .held: .held
		case .disabled: .closed
		}
		return VStack(alignment: .leading, spacing: 12) {
			VaultRouteHeader(environment: environment, color: environmentColor, chip: chip(for: binding.state))
			VStack(alignment: .leading, spacing: 0) {
				VaultRouteStop(symbol: "terminal", title: "Your app and agents", line: line) {
					appStopDetail(binding)
				}
				VaultRouteStop(symbol: "shield.lefthalf.filled", title: "LPM Vault on this Mac", tileEdge: line.color, line: line) {
					credentialDetail(binding)
				}
				VaultRouteStop(symbol: scope.kind == .postgresql ? "cylinder.split.1x2" : "globe",
					title: scope.destinations.first ?? "No destination", moreTitles: Array(scope.destinations.dropFirst()),
					isAddress: !scope.destinations.isEmpty, role: "Destination") {
					scopeLines(scope)
					if let request, request.status == .pendingScopeChange, let proposal = request.proposal {
						pendingChange(BrokerScopeChange(approved: scope, proposed: BrokerScope(proposal: proposal, environment: environment)),
							binding: binding, proposal: proposal)
					} else if let request, request.status == .invalid, let diagnostic = request.diagnostic {
						Text("lpm.json’s request is ignored, and the approved scope stays in force: \(diagnostic.escapingDirectionControls)")
							.font(.system(size: 11))
							.foregroundStyle(VaultPalette.orangeTintText)
							.fixedSize(horizontal: false, vertical: true)
					}
					changeScopeButton {
						BrokerConversionTarget(projectId: project.id, environment: environment, key: key, existingBindingId: binding.id)
					}
				}
			}
		}
	}

	private func chip(for state: ProjectBindingsRecord.BindingState) -> VaultRouteChip {
		switch state {
		case .active: .open
		case .held: .held
		case .disabled: .off
		}
	}

	@ViewBuilder
	private func appStopDetail(_ binding: ProjectBindingsRecord.BindingRecord) -> some View {
		// A route that's off has no stand-in out, so no sessions use it.
		let sessions = binding.state == .disabled ? nil : store.activeSessionCount(projectId: project.id, environment: environment)
		let sessionsText = sessions.map { $0 == 0 ? "No active sessions" : $0.counted("active session") }
		if case .postgresql = binding.spec {
			VaultRouteDetail(text: ["Gets a local connection URL in place of this one", sessionsText].compactMap { $0 }.joined(separator: " · "))
		} else {
			let standIn = HStack(alignment: .firstTextBaseline, spacing: 5) {
				Text("Stand-in").fixedSize()
				Text(Self.standIn(of: binding).escapingInvisibleCharacters)
					.font(VaultTypography.tabular(11.5))
					.foregroundStyle(VaultPalette.textSecondary)
					.fixedSize()
			}
			ViewThatFits(in: .horizontal) {
				HStack(alignment: .firstTextBaseline, spacing: 5) {
					standIn
					if let sessionsText {
						Text("·").accessibilityHidden(true)
						Text(sessionsText).fixedSize()
					}
				}
				VStack(alignment: .leading, spacing: 2) {
					standIn
					if let sessionsText { Text(sessionsText) }
				}
			}
			.font(.system(size: 11.5))
			.foregroundStyle(VaultPalette.textTertiary)
			.accessibilityElement(children: .combine)
		}
	}

	/// The stand-in an app gets in place of an HTTP key, as its display form begins.
	static func standIn(of binding: ProjectBindingsRecord.BindingRecord) -> String {
		binding.hiddenForm.components(separatedBy: " → ").first ?? binding.hiddenForm
	}

	@ViewBuilder
	private func credentialDetail(_ binding: ProjectBindingsRecord.BindingRecord) -> some View {
		let isPostgres = if case .postgresql = binding.spec { true } else { false }
		HStack(alignment: .firstTextBaseline, spacing: 8) {
			Text(isPostgres ? "Connection URL stored" : "Token stored")
				.font(.system(size: 11.5))
				.foregroundStyle(VaultPalette.textSecondary)
			if revealedSecret == nil {
				VaultValueText(text: VaultValueText.mask, masked: true, size: 11.5)
			}
		}
		if let revealedSecret {
			// Whole, in the code font, where every character reads unambiguously; not selectable, since the
			// system's Copy would take it past the clipboard's clearing and concealment.
			Text(revealedSecret)
				.font(VaultTypography.code(11.5))
				.foregroundStyle(VaultPalette.textPrimary)
				.fixedSize(horizontal: false, vertical: true)
				.accessibilityIdentifier("broker-revealed-secret-\(environment)")
		}
		ViewThatFits(in: .horizontal) {
			HStack(spacing: 6) { credentialButtons(binding, isPostgres: isPostgres) }
			VStack(alignment: .leading, spacing: 6) { credentialButtons(binding, isPostgres: isPostgres) }
		}
		.padding(.top, 2)
		if let revealError { VaultRouteDetail(text: revealError, tone: .problem) }
		if let replaceConfirmation { VaultRouteDetail(text: replaceConfirmation, tone: .done) }
		if isReplacing { replacementEditor(binding, isPostgres: isPostgres) }
		if case .held(let reason) = binding.state {
			VaultRouteDetail(text: "LPM is holding this credential back: \(reason.escapingDirectionControls). Review it in Sessions.", tone: .caution)
		} else if case .disabled = binding.state {
			VaultRouteDetail(text: "Turned off. Your app gets no stand-in for this key.", tone: .quiet)
		}
	}

	@ViewBuilder
	private func credentialButtons(_ binding: ProjectBindingsRecord.BindingRecord, isPostgres: Bool) -> some View {
		VaultBarButton(
			title: revealedSecret == nil ? (isPostgres ? "Reveal password" : "Reveal") : (isPostgres ? "Hide password" : "Hide"),
			disabled: !store.canUseLocalSecrets || isRevealing,
			height: 24
		) { toggleReveal(binding) }
		.accessibilityIdentifier("broker-reveal-\(environment)")
		if !isReplacing {
			VaultBarButton(
				title: isPostgres ? "Replace connection URL…" : "Replace token…",
				disabled: !store.isUnlocked || isSavingReplacement,
				height: 24
			) {
				hideSecret()
				replaceError = nil
				replaceConfirmation = nil
				replacementDraft = ""
				isReplacing = true
			}
			.accessibilityIdentifier("broker-replace-\(environment)")
		}
	}

	private func replacementEditor(_ binding: ProjectBindingsRecord.BindingRecord, isPostgres: Bool) -> some View {
		VStack(alignment: .leading, spacing: 6) {
			SecureField(
				isPostgres ? "Paste replacement PostgreSQL URL" : "Paste replacement token",
				text: Binding(get: { replacementDraft }, set: { replacementDraft = $0; replaceError = nil })
			)
			.textFieldStyle(.plain)
			.font(VaultTypography.tabular(11.5))
			.padding(.horizontal, 8)
			.frame(height: 28)
			.vaultInputBox()
			.disabled(isSavingReplacement)
			.accessibilityIdentifier("broker-replace-input-\(environment)")
			if let replaceError { VaultRouteDetail(text: replaceError, tone: .problem) }
			HStack(spacing: 6) {
				VaultBarButton(title: "Cancel", disabled: isSavingReplacement, height: 24) {
					isReplacing = false
					replacementDraft = ""
					replaceError = nil
				}
				.accessibilityIdentifier("broker-replace-cancel-\(environment)")
				VaultBarButton(
					title: isSavingReplacement ? "Saving…" : "Save",
					filled: true,
					disabled: isSavingReplacement || replacementDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
					height: 24
				) { commitReplacement(for: binding) }
				.accessibilityIdentifier("broker-replace-save-\(environment)")
			}
		}
		.padding(.top, 4)
	}

	/// What the scope allows, its zone, and where it applies, as the destination stop lists them.
	@ViewBuilder
	private func scopeLines(_ scope: BrokerScope, allows: String? = nil, showsZone: Bool = true) -> some View {
		let allowsLine = Text(allows ?? scope.allowsText)
			.font(.system(size: 11.5))
			.foregroundStyle(VaultPalette.textSecondary)
		if scope.isBroad && allows == nil {
			let broad = VaultTagBadge(text: "Broad", foreground: VaultPalette.orangeTintText, background: VaultPalette.orangeTint, size: 10)
				.help("LPM adds the key to every call it can make")
			ViewThatFits(in: .horizontal) {
				HStack(alignment: .firstTextBaseline, spacing: 6) { allowsLine.fixedSize(); broad }
				VStack(alignment: .leading, spacing: 4) { allowsLine.fixedSize(horizontal: false, vertical: true); broad }
			}
			.accessibilityElement(children: .combine)
		} else {
			allowsLine.fixedSize(horizontal: false, vertical: true)
		}
		if showsZone, let zone = scope.zone {
			VaultRouteZone(zone: zone)
		}
		if let placement = scope.placementText {
			VaultRouteDetail(text: placement)
		}
		VaultRouteDetail(text: scope.environmentText)
	}

	private func pendingChange(_ change: BrokerScopeChange, binding: ProjectBindingsRecord.BindingRecord,
		proposal: BrokerRequestProposal) -> some View {
		VStack(alignment: .leading, spacing: 6) {
			HStack(alignment: .firstTextBaseline, spacing: 7) {
				Image(systemName: "exclamationmark.triangle.fill")
					.font(.system(size: 10.5))
					.foregroundStyle(VaultPalette.warningMark)
					.accessibilityHidden(true)
				Text(change.headline)
					.font(.system(size: 11.5, weight: .semibold))
					.foregroundStyle(VaultPalette.orangeTintText)
					.fixedSize(horizontal: false, vertical: true)
			}
			if let value = change.proposedValue {
				VaultWholeText(text: value, size: 11)
			}
			if onOpenBrokerSheet != nil {
				ViewThatFits(in: .horizontal) {
					HStack(spacing: 10) { reviewChange(binding: binding, proposal: proposal) }
					VStack(alignment: .leading, spacing: 4) { reviewChange(binding: binding, proposal: proposal) }
				}
				.padding(.top, 2)
			}
		}
		.padding(.horizontal, 11)
		.padding(.vertical, 9)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.cautionFill))
		.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.cautionEdge, lineWidth: 1))
		.padding(.top, 4)
		.accessibilityElement(children: .contain)
	}

	@ViewBuilder
	private func reviewChange(binding: ProjectBindingsRecord.BindingRecord, proposal: BrokerRequestProposal) -> some View {
		VaultBarButton(title: "Review change…", tinted: true, height: 24) {
			onOpenBrokerSheet?(BrokerConversionTarget(
				projectId: project.id,
				environment: environment,
				key: key,
				existingBindingId: binding.id,
				prefilledProposal: proposal,
				purpose: .reviewScopeChange
			))
		}
		.accessibilityIdentifier("broker-review-scope-change-\(environment)")
		Text("Not in force yet")
			.font(.system(size: 11))
			.foregroundStyle(VaultPalette.textTertiary)
			.fixedSize()
	}

	@ViewBuilder
	private func changeScopeButton(_ target: @escaping () -> BrokerConversionTarget) -> some View {
		if let onOpenBrokerSheet {
			Button("Change scope…") { onOpenBrokerSheet(target()) }
				.buttonStyle(.plain)
				.font(.system(size: 11.5, weight: .medium))
				.foregroundStyle(VaultPalette.accentForeground)
				.vaultPointingHand()
				.padding(.top, 2)
				.accessibilityIdentifier("broker-change-scope-\(environment)")
		}
	}

	// MARK: - Prepared route

	private var isProtected: Bool { store.isProjectProtected(project.id) }

	private var helperBlocks: Bool {
		isProtected && (helperStatus == .notRegistered || helperStatus == .requiresApproval)
	}

	private var trimmedDraft: String { secretDraft.trimmingCharacters(in: .whitespacesAndNewlines) }

	private func parsedPostgres(_ request: ResolvedBrokerRequest) -> ParsedPostgresCredential? {
		guard case .postgresql = request.proposal, !trimmedDraft.isEmpty else { return nil }
		return PostgresCredentialParser.parse(trimmedDraft)
	}

	private func preparedRoute(_ request: ResolvedBrokerRequest) -> some View {
		let parsed = parsedPostgres(request)
		let scope = request.proposal.map { BrokerScope(proposal: $0, environment: environment) }
		let isPostgres = if case .postgresql = request.proposal { true } else { false }
		return VStack(alignment: .leading, spacing: 12) {
			VaultRouteHeader(environment: environment, color: environmentColor, chip: .notOpenYet)
			VStack(alignment: .leading, spacing: 0) {
				VaultRouteStop(symbol: "terminal", title: "Your app and agents", line: .waiting) {
					VaultRouteDetail(text: isPostgres
						? "Get a local connection URL in place of the real one."
						: "Get a stand-in in place of the key.")
				}
				VaultRouteStop(symbol: "shield.lefthalf.filled", title: "LPM Vault on this Mac",
					tileEdge: VaultRouteLine.Style.waiting.color, line: .waiting) {
					VaultRouteDetail(text: "Holds the real key and adds it to allowed requests.")
					credentialField(request)
					if isPostgres, !trimmedDraft.isEmpty, parsed == nil {
						VaultRouteDetail(text: "Enter a valid PostgreSQL connection URL (postgresql://user:pass@host:5432/db).", tone: .problem)
					}
					setupBlockers
				}
				let destinations = preparedDestinations(request, parsed: parsed)
				VaultRouteStop(symbol: isPostgres ? "cylinder.split.1x2" : "globe",
					title: destinations.first ?? "No destination yet", moreTitles: Array(destinations.dropFirst()),
					isAddress: preparedDestinationIsAddress(request, parsed: parsed), role: "Destination") {
					preparedScopeDetail(request, scope: scope, parsed: parsed)
				}
			}
			VaultHairline()
			if let saveError { VaultRouteDetail(text: saveError, tone: .problem) }
			HStack(spacing: 8) {
				VaultBarButton(
					title: isSaving ? "Saving…" : "Save & allow",
					filled: true,
					disabled: !canSave(request, parsed: parsed),
					height: 28,
					fillsWidth: true
				) {
					save(reviewed: request, secret: secretDraft)
				}
				.accessibilityIdentifier("prepared-broker-save-\(environment)")
				// Throws the pasted key away, which otherwise stays until saved or hidden.
				if !secretDraft.isEmpty {
					VaultBarButton(title: "Cancel", disabled: isSaving, height: 28) {
						clearDrafts()
						saveError = nil
					}
				}
			}
			VaultRouteDetail(text: "Saving stores the key in Vault and opens this route. Nothing else can use the key.")
		}
	}

	private func credentialField(_ request: ResolvedBrokerRequest) -> some View {
		SecureField(
			request.proposal?.secretInputPrompt ?? "Paste credential value",
			text: Binding(
				get: { secretDraft },
				set: { next in
					secretDraft = next
					saveError = nil
					if case .postgresql = request.proposal {
						let parsed = PostgresCredentialParser.parse(next.trimmingCharacters(in: .whitespacesAndNewlines))
						let target = parsed.map { "\($0.host.lowercased()):\($0.port)/\($0.database):\($0.username)" } ?? ""
						if target != superuserTarget {
							superuserTarget = target
							allowsSuperuser = false
						}
					}
				}
			)
		)
		.textFieldStyle(.plain)
		.font(VaultTypography.tabular(11.5))
		.padding(.horizontal, 8)
		.frame(height: 30)
		.vaultInputBox()
		.disabled(isSaving)
		.padding(.top, 2)
		.accessibilityIdentifier("prepared-broker-secret-\(environment)")
	}

	/// What stops Save until it's done, where it's done, keeping the pasted key.
	@ViewBuilder
	private var setupBlockers: some View {
		if !isProtected {
			VaultRouteBlocker(text: "Turn on secret hiding to save Through LPM.") {
				VaultBarButton(
					title: store.isUpdatingProtection ? "Turning On…" : "Turn On Secret Hiding",
					disabled: store.isUpdatingProtection,
					height: 24
				) {
					Task { _ = await store.setProjectHidingEnabled(true, for: project) }
				}
				.accessibilityIdentifier("prepared-enable-hiding-\(environment)")
			}
		} else if helperBlocks {
			VaultRouteBlocker(text: helperStatus == .requiresApproval
				? "Allow LPM Vault Agent in Login Items to finish saving."
				: "Enable the background helper to save Through LPM.", error: helperError) {
				if helperStatus == .requiresApproval {
					VaultBarButton(title: "Open Login Items", height: 24) { agentRegistration.openLoginItemsSettings() }
					VaultBarButton(title: "Check Again", height: 24) { Task { await refreshHelperStatus() } }
				} else {
					VaultBarButton(title: isEnablingHelper ? "Enabling…" : "Enable Helper", disabled: isEnablingHelper, height: 24) {
						enableHelper()
					}
					.accessibilityIdentifier("prepared-enable-helper-\(environment)")
				}
			}
		}
	}

	/// Every place a prepared key would go, listed whole, since saving approves them all.
	private func preparedDestinations(_ request: ResolvedBrokerRequest, parsed: ParsedPostgresCredential?) -> [String] {
		if case .postgresql = request.proposal {
			return [parsed.map(Self.server) ?? "Your PostgreSQL database"]
		}
		if let proposal = request.proposal {
			return BrokerScope(proposal: proposal, environment: environment).destinations
		}
		if let preset = Self.preset(for: request.presetId) {
			return preset.requiresTenantHost ? ["Your \(preset.displayName) project"] : preset.defaultHosts
		}
		return []
	}

	private static func server(_ parsed: ParsedPostgresCredential) -> String {
		"\(parsed.host):\(parsed.port)".escapingInvisibleCharacters
	}

	private func preparedDestinationIsAddress(_ request: ResolvedBrokerRequest, parsed: ParsedPostgresCredential?) -> Bool {
		if case .postgresql = request.proposal { return parsed != nil }
		if request.proposal != nil { return true }
		return Self.preset(for: request.presetId).map { !$0.requiresTenantHost } ?? false
	}

	@ViewBuilder
	private func preparedScopeDetail(_ request: ResolvedBrokerRequest, scope: BrokerScope?, parsed: ParsedPostgresCredential?) -> some View {
		let needsZone = request.missingInputs.contains("CLOUDFLARE_ZONE_ID")
		if request.missingInputs.contains("host") {
			VaultRouteDetail(text: (request.diagnostic ?? "Set your project hostname in Change scope… before saving.").escapingDirectionControls,
				tone: .caution)
		}
		if let scope {
			scopeLines(scope, allows: postgresAllows(request, parsed: parsed), showsZone: !needsZone && zoneInput.isEmpty)
		} else {
			let action = BrokerTaskCatalog.action(id: request.actionId, forProviderId: request.presetId ?? BrokerTaskCatalog.customProviderId)
			VaultRouteDetail(text: action.isCloudflareDnsRead ? "Read DNS records · GET only" : action.title, tone: .secondary)
		}
		if needsZone || !zoneInput.isEmpty {
			zoneField(needed: needsZone)
		}
		if scope == nil {
			VaultRouteDetail(text: "\(BrokerTaskCatalog.reviewEnvironmentLabel(for: environment)) only")
		}
		if let parsed {
			postgresCautions(parsed, request: request)
		}
		if let reason = request.reason {
			VaultRouteDetail(text: "lpm.json: \(reason.escapingDirectionControls)", tone: .quiet)
		}
		changeScopeButton {
			BrokerConversionTarget(projectId: project.id, environment: environment, key: key, prefilledProposal: request.proposal)
		}
	}

	/// What a database URL needs before it's saved here: a superuser role confirmed, or a CA certificate
	/// that only the broker sheet can take.
	@ViewBuilder
	private func postgresCautions(_ parsed: ParsedPostgresCredential, request: ResolvedBrokerRequest) -> some View {
		if let certificate = parsed.sslRootCertPath {
			VaultRouteDetail(text: "This URL names its own CA certificate (sslrootcert=\(certificate.escapingInvisibleCharacters)). Set it up with Change scope…, where you add the certificate.", tone: .caution)
		}
		if parsed.isSuperuserRole, Self.expectsReadOnlyRole(request) {
			VaultRouteDetail(text: "Role \(parsed.username.escapingInvisibleCharacters) looks like a superuser role rather than a read-only role.", tone: .caution)
			Toggle("Proceed with \(parsed.username.escapingInvisibleCharacters) anyway", isOn: $allowsSuperuser)
				.toggleStyle(.checkbox)
				.font(.system(size: 11.5))
		}
	}

	/// Whether a database URL can be saved from here: readable, with a plain host, no CA certificate of its
	/// own, and a superuser role confirmed where a read-only one was asked for.
	private func canSavePostgres(_ parsed: ParsedPostgresCredential?, proposal: BrokerRequestPostgresProposal) -> Bool {
		guard let parsed, parsed.ambiguousCharacters.isEmpty, parsed.sslRootCertPath == nil else { return false }
		return !(proposal.readOnlyRoleExpected && parsed.isSuperuserRole && !allowsSuperuser)
	}

	/// A database scope's line once a URL names the server: the role it connects as, and whether that needs confirming.
	private func postgresAllows(_ request: ResolvedBrokerRequest, parsed: ParsedPostgresCredential?) -> String? {
		guard case .postgresql(let proposal) = request.proposal, let parsed else { return nil }
		let target = "Database \(parsed.database.escapingInvisibleCharacters) · role \(parsed.username.escapingInvisibleCharacters)"
		if parsed.isSuperuserRole && proposal.readOnlyRoleExpected {
			return allowsSuperuser
				? "Connect with superuser role (override) · \(target)"
				: "Superuser role (\(parsed.username.escapingInvisibleCharacters)) requires confirmation before saving."
		}
		return "\(BrokerScope(proposal: .postgresql(proposal), environment: environment).allowsText) · \(target)"
	}

	private static func expectsReadOnlyRole(_ request: ResolvedBrokerRequest) -> Bool {
		if case .postgresql(let pg) = request.proposal { return pg.readOnlyRoleExpected }
		return false
	}

	private func zoneField(needed: Bool) -> some View {
		VStack(alignment: .leading, spacing: 4) {
			TextField(vaultPrompt: "Enter 32-character Cloudflare Zone ID", text: Binding(
				get: { zoneInput },
				set: { zoneInput = $0; saveError = nil }
			))
			.textFieldStyle(.plain)
			.font(VaultTypography.tabular(11.5))
			.padding(.horizontal, 8)
			.frame(height: 28)
			.vaultInputBox(invalid: !zoneInput.isEmpty && BrokerTaskCatalog.normalizedCloudflareZoneId(zoneInput) == nil)
			.accessibilityIdentifier("prepared-zone-input-\(environment)")
			if needed {
				VaultRouteDetail(text: "Enter a valid 32-character Cloudflare Zone ID to review scope.", tone: .quiet)
			}
		}
	}

	private func canSave(_ request: ResolvedBrokerRequest, parsed: ParsedPostgresCredential?) -> Bool {
		guard !isSaving, store.isUnlocked, isProtected, !helperBlocks,
			request.status == .prepared, let proposal = request.proposal, !trimmedDraft.isEmpty
		else { return false }
		switch proposal {
		case .http:
			return true
		case .postgresql(let pg):
			return canSavePostgres(parsed, proposal: pg)
		}
	}

	// MARK: - lpm.json's offer for an ordinary value

	private func requestOffer(_ request: ResolvedBrokerRequest) -> some View {
		let scope = request.proposal.map { BrokerScope(proposal: $0, environment: environment) }
		let value = project.value(for: key, in: environment) ?? ""
		let storedPostgres: ParsedPostgresCredential? = if case .postgresql = request.proposal {
			PostgresCredentialParser.parse(value.trimmingCharacters(in: .whitespacesAndNewlines))
		} else {
			nil
		}
		return VStack(alignment: .leading, spacing: 6) {
			HStack(alignment: .firstTextBaseline, spacing: 6) {
				Image(systemName: "shield.lefthalf.filled")
					.font(.system(size: 10.5, weight: .semibold))
					.foregroundStyle(VaultPalette.accentForeground)
					.accessibilityHidden(true)
				Text("lpm.json asks to send this key through LPM")
					.font(.system(size: 11.5, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
					.fixedSize(horizontal: false, vertical: true)
			}
			if request.status == .invalid {
				VaultRouteDetail(text: (request.diagnostic ?? "lpm.json’s request for this key can’t be used.").escapingDirectionControls, tone: .problem)
			} else if let scope {
				// Enabling approves this whole scope for the stored value, so it shows all of it first.
				switch scope.kind {
				case .http:
					ForEach(Array(scope.destinations.enumerated()), id: \.offset) { _, destination in
						VaultWholeText(text: destination, size: 12, weight: .medium)
					}
					scopeLines(scope)
				case .postgresql:
					if let storedPostgres {
						VaultWholeText(text: Self.server(storedPostgres), size: 12, weight: .medium)
						scopeLines(scope, allows: postgresAllows(request, parsed: storedPostgres))
						postgresCautions(storedPostgres, request: request)
					} else {
						VaultRouteDetail(text: "The stored value isn’t a PostgreSQL URL Vault can read. Set it up with Change scope….", tone: .caution)
					}
				}
			} else if let diagnostic = request.diagnostic {
				VaultRouteDetail(text: diagnostic.escapingDirectionControls, tone: .caution)
			}
			if let saveError { VaultRouteDetail(text: saveError, tone: .problem) }
			ViewThatFits(in: .horizontal) {
				HStack(spacing: 10) { offerActions(request, value: value, stored: storedPostgres) }
				VStack(alignment: .leading, spacing: 6) { offerActions(request, value: value, stored: storedPostgres) }
			}
			.padding(.top, 2)
		}
		.padding(10)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.accentTint))
		.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.accentTintEdge, lineWidth: 1))
	}

	@ViewBuilder
	private func offerActions(_ request: ResolvedBrokerRequest, value: String, stored: ParsedPostgresCredential?) -> some View {
		if !isProtected {
			VaultBarButton(title: store.isUpdatingProtection ? "Turning On…" : "Turn On Secret Hiding",
				disabled: store.isUpdatingProtection, height: 24) {
				Task { _ = await store.setProjectHidingEnabled(true, for: project) }
			}
		} else if helperBlocks {
			VaultBarButton(title: isEnablingHelper ? "Enabling…" : "Enable Helper", disabled: isEnablingHelper, height: 24) {
				enableHelper()
			}
		} else if request.status == .prepared {
			VaultBarButton(title: isSaving ? "Enabling…" : "Enable Through LPM", filled: true,
				disabled: isSaving || value.isEmpty || !store.isUnlocked || !canEnable(request, stored: stored), height: 24) {
				save(reviewed: request, secret: value)
			}
			.accessibilityIdentifier("prepared-enable-through-lpm-\(environment)")
		}
		if request.status != .invalid, let onOpenBrokerSheet {
			Button("Change scope…") {
				onOpenBrokerSheet(BrokerConversionTarget(projectId: project.id, environment: environment, key: key,
					prefilledProposal: request.proposal))
			}
			.buttonStyle(.plain)
			.font(.system(size: 11.5, weight: .medium))
			.foregroundStyle(VaultPalette.accentForeground)
			.fixedSize()
			.vaultPointingHand()
		}
	}

	private func canEnable(_ request: ResolvedBrokerRequest, stored: ParsedPostgresCredential?) -> Bool {
		if case .postgresql(let proposal) = request.proposal { return canSavePostgres(stored, proposal: proposal) }
		return true
	}

	private func invalidRequest(_ request: ResolvedBrokerRequest) -> some View {
		VStack(alignment: .leading, spacing: 8) {
			VaultRouteHeader(environment: environment, color: environmentColor, chip: .invalid)
			VaultRouteDetail(text: (request.diagnostic ?? "lpm.json’s request for this key can’t be used.").escapingDirectionControls, tone: .problem)
			Button("Add ordinary value", action: onAddValue)
				.buttonStyle(.plain)
				.font(.system(size: 11.5, weight: .medium))
				.foregroundStyle(VaultPalette.accentForeground)
				.vaultPointingHand()
		}
	}

	// MARK: - Actions

	private func resolvedRequest(fresh: Bool = false) -> ResolvedBrokerRequest? {
		let folder = store.projectFolder(for: project)
		guard !folder.isEmpty else { return nil }
		let zone = zoneInput.trimmingCharacters(in: .whitespacesAndNewlines)
		return BrokerRequests.resolve(
			key: key,
			inEnvironment: environment,
			project: project,
			folder: folder,
			protection: store.protectionRecords[project.id],
			brokeredBindings: store.brokerBindings(for: project.id),
			schemaOverview: store.keyDescriptions[project.id]?.schema?.overview,
			overrideCloudflareZoneId: zone.isEmpty ? nil : zone,
			fresh: fresh
		)
	}

	private func refreshHelperStatus() async {
		let current = await BlockingWork.run { agentRegistration.status }
		guard !Task.isCancelled else { return }
		helperStatus = current
	}

	private func enableHelper() {
		guard !isEnablingHelper else { return }
		isEnablingHelper = true
		helperError = nil
		Task {
			defer { isEnablingHelper = false }
			do {
				let updated = try await BlockingWork.run { try agentRegistration.registerIfNeeded() }
				guard !Task.isCancelled else { return }
				helperStatus = updated
				if updated == .enabled {
					await store.refreshAgentState(suppressUnavailableError: true)
				}
			} catch {
				guard !Task.isCancelled else { return }
				helperError = error.localizedDescription
			}
		}
	}

	/// Reveals the credential once the person approves as any reveal asks, and shows it only while
	/// nothing hid values, and the binding stayed the one revealed, as it was read.
	private func toggleReveal(_ binding: ProjectBindingsRecord.BindingRecord) {
		if revealedSecret != nil {
			hideSecret()
			return
		}
		guard store.canUseLocalSecrets, !isRevealing else { return }
		store.valueAccess.reveal {
			let request = revealRequest
			let hideGeneration = store.valueAccess.hideGeneration
			isRevealing = true
			revealError = nil
			Task {
				defer { isRevealing = false }
				let result = await store.revealBrokeredCredential(vaultId: project.id, bindingId: binding.id)
				guard request == revealRequest,
					hideGeneration == store.valueAccess.hideGeneration,
					store.canUseLocalSecrets,
					store.binding(for: key, in: environment, projectId: project.id)?.generation == binding.generation
				else { return }
				switch result {
				case .success(let secret):
					revealedSecret = secret.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
					hideRevealed?.cancel()
					hideRevealed = Task {
						try? await Task.sleep(for: .seconds(30))
						guard !Task.isCancelled else { return }
						hideSecret()
					}
				case .failure(let error):
					revealError = error.localizedDescription
				}
			}
		}
	}

	private func hideSecret() {
		revealRequest &+= 1
		hideRevealed?.cancel()
		hideRevealed = nil
		revealedSecret = nil
	}

	private func clearDrafts() {
		secretDraft = ""
		allowsSuperuser = false
		superuserTarget = ""
		isReplacing = false
		replacementDraft = ""
		replaceError = nil
	}

	private func commitReplacement(for binding: ProjectBindingsRecord.BindingRecord) {
		guard !isSavingReplacement else { return }
		let raw = replacementDraft.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !raw.isEmpty else {
			replaceError = "Enter a replacement credential before saving."
			return
		}
		replaceError = nil
		replaceConfirmation = nil
		let secret: SecretBytes
		let confirmation: String
		if case .postgresql(let pg) = binding.spec {
			guard let parsed = PostgresCredentialParser.parse(raw) else {
				replaceError = "Enter a valid PostgreSQL connection URL (postgresql://user:pass@host:5432/db)."
				return
			}
			// Anything that changes where or how LPM connects, not just the server, database and role,
			// is a new scope, which the sheet reviews before anything is stored.
			let sameTarget = parsed.host.lowercased() == pg.host.lowercased()
				&& parsed.port == pg.port
				&& parsed.database == pg.database
				&& parsed.username == pg.user
				&& parsed.routingOptions == pg.routingOptions
				&& parsed.keptParameters == pg.keptParams
				&& parsed.requireChannelBinding == pg.requireChannelBinding
				&& parsed.requireAuth == pg.requireAuth
				&& parsed.sslRootCertPath == nil
				&& parsed.ambiguousCharacters.isEmpty
			guard sameTarget else {
				onOpenBrokerSheet?(BrokerConversionTarget(
					projectId: project.id,
					environment: environment,
					key: key,
					existingBindingId: binding.id,
					prefilledReplacementSecret: raw
				))
				return
			}
			secret = SecretBytes(utf8: parsed.password)
			confirmation = "Password replaced."
		} else {
			secret = SecretBytes(utf8: raw)
			confirmation = "Token replaced."
		}
		isSavingReplacement = true
		Task {
			defer { isSavingReplacement = false }
			switch await store.replaceBrokeredCredential(vaultId: project.id, bindingId: binding.id, newSecret: secret) {
			case .success:
				isReplacing = false
				replacementDraft = ""
				replaceConfirmation = confirmation
			case .failure(let error):
				replaceError = error.localizedDescription
			}
		}
	}

	/// Stores `secret` for the scope that was on screen, once lpm.json, read
	/// again now, still asks for exactly that scope.
	private func save(reviewed: ResolvedBrokerRequest, secret: String) {
		guard !isSaving else { return }
		let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else {
			saveError = "Paste a credential value before saving."
			return
		}
		saveError = nil
		guard let fresh = resolvedRequest(fresh: true),
			fresh.status == .prepared,
			fresh.scopeFingerprint == reviewed.scopeFingerprint,
			let proposal = fresh.proposal
		else {
			refreshCount &+= 1
			saveError = "lpm.json or public scope inputs changed while this panel was open. Review the updated scope and click Save & allow again."
			return
		}

		let bindingId = UUID().uuidString.lowercased()
		let binding: ProjectBindingsRecord.BindingRecord
		let credential: SecretBytes
		switch proposal {
		case .http(let http):
			binding = http.makeBindingRecord(
				id: bindingId,
				key: key,
				environment: environment,
				rawSecretForPlaceholder: trimmed,
				useMacTrustedCertificates: store.settings.useMacTrustedCertificates
			)
			credential = SecretBytes(utf8: trimmed)
		case .postgresql(let pgProposal):
			guard let pg = PostgresCredentialParser.parse(trimmed) else {
				saveError = "Enter a valid PostgreSQL connection URL (postgresql://user:pass@host:5432/db)."
				return
			}
			guard pg.ambiguousCharacters.isEmpty else {
				saveError = "Hostname contains ambiguous characters. Use Change scope… to confirm it."
				return
			}
			guard pg.sslRootCertPath == nil else {
				saveError = "This URL names its own CA certificate. Set it up with Change scope…, where you add the certificate."
				return
			}
			if pgProposal.readOnlyRoleExpected, pg.isSuperuserRole, !allowsSuperuser {
				saveError = "Confirm superuser role override or use a read-only role."
				return
			}
			let syntax: ProjectBindingsRecord.PgUrlSyntax = switch pg.rawForm {
			case .uri: .uri
			case .keywordValue: .keywordValue
			case .jdbc: .jdbc
			}
			binding = ProjectBindingsRecord.BindingRecord(
				id: bindingId,
				generation: 1,
				environment: environment,
				key: key,
				label: pg.targetLabel,
				hiddenForm: pg.hiddenDisplayForm,
				placeholderShape: "postgresql-stand-in",
				credentialGroup: pg.credentialGroupKey,
				state: .active,
				policy: .init(),
				spec: .postgresql(ProjectBindingsRecord.PostgresqlBinding(
					host: pg.host,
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
					trust: pg.trustPreset,
					routingOptions: pg.routingOptions,
					discreteKeys: nil
				))
			)
			credential = SecretBytes(utf8: pg.password)
		}

		let request = VaultBrokerConversionRequest(
			vaultId: project.id,
			projectLabel: project.name,
			bindings: [binding],
			secrets: [.init(bindingId: bindingId, secret: credential)],
			aliasKeysByEnvironment: [:],
			purgeValues: [SecretBytes(utf8: trimmed)],
			home: store.lpmHome
		)
		isSaving = true
		Task {
			defer { isSaving = false }
			switch await store.convertToBrokered(request) {
			case .success:
				clearDrafts()
				zoneInput = ""
			case .failure(let error):
				saveError = error.localizedDescription
			}
		}
	}

	private static func preset(for presetId: String?) -> ApiKeyProviderPreset? {
		ApiKeyProviderCatalog.preset(for: presetId)
	}
}

// MARK: - Route chrome

/// The status a route's header shows.
enum VaultRouteChip: Equatable {
	case open
	case notOpenYet
	case held
	case off
	case invalid

	var title: String {
		switch self {
		case .open: "Open"
		case .notOpenYet: "Not open yet"
		case .held: "Held"
		case .off: "Off"
		case .invalid: "lpm.json error"
		}
	}

	var help: String {
		switch self {
		case .open: "Your app gets a stand-in, and LPM adds the real key to allowed requests."
		case .notOpenYet: "Nothing reaches the destination until the key is saved."
		case .held: "LPM holds the key back until you review the alert in Sessions."
		case .off: "Turned off: your app gets no stand-in."
		case .invalid: "lpm.json asks for this key in a way Vault can’t use."
		}
	}

	var foreground: Color {
		switch self {
		case .open: VaultPalette.greenTintText
		case .notOpenYet: VaultPalette.orangeTintText
		case .held, .invalid: VaultPalette.redText
		case .off: VaultPalette.textSecondary
		}
	}

	var background: Color {
		switch self {
		case .open: VaultPalette.greenTint
		case .notOpenYet: VaultPalette.orangeTint
		case .held, .invalid: VaultPalette.redTint
		case .off: VaultPalette.neutralTint
		}
	}
}

/// "ROUTE", the environment, and the route's status.
struct VaultRouteHeader: View {
	let environment: String
	let color: Color
	let chip: VaultRouteChip

	var body: some View {
		HStack(spacing: 8) {
			Text("ROUTE").vaultSectionLabel()
			VaultEnvSwatch(color: color, size: 8)
				.accessibilityHidden(true)
			Text(VaultProject.displayName(for: environment))
				.font(.system(size: 12, weight: .semibold))
				.foregroundStyle(VaultPalette.textPrimary)
				.lineLimit(1)
				.truncationMode(.middle)
			Spacer(minLength: 6)
			VaultTagBadge(text: chip.title, foreground: chip.foreground, background: chip.background, size: 10.5)
				.help(chip.help)
		}
		.frame(minHeight: 20)
		.accessibilityElement(children: .ignore)
		.accessibilityLabel("Route, \(VaultProject.displayName(for: environment)), \(chip.title)")
		.accessibilityAddTraits(.isHeader)
	}
}

/// The line between a route's stops: solid once the route is open, dashed until then.
struct VaultRouteLine: Shape {
	enum Style: Equatable {
		case open
		case waiting
		case held
		case closed

		var color: Color {
			switch self {
			case .open: VaultPalette.greenEdge
			case .waiting: VaultPalette.accentTintEdge
			case .held: VaultPalette.warningMark
			case .closed: VaultPalette.border
			}
		}
	}

	func path(in rect: CGRect) -> Path {
		var path = Path()
		path.move(to: CGPoint(x: rect.midX, y: rect.minY))
		path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
		return path
	}
}

/// One stop on a route: its symbol in a tile, the line on to the next stop,
/// and its title with what belongs to it.
struct VaultRouteStop<Content: View>: View {
	let symbol: String
	let title: String
	/// Further addresses under the title, as a route to several hosts lists them all.
	var moreTitles: [String] = []
	/// Whether the title is an address, set in tabular figures and never cut short.
	var isAddress = false
	/// What the stop is, which VoiceOver says before its title, as "Destination: api.example.com".
	var role: String?
	var tileEdge: Color = VaultPalette.border
	/// The line on to the next stop; nil for the last.
	var line: VaultRouteLine.Style?
	@ViewBuilder let content: Content

	var body: some View {
		HStack(alignment: .top, spacing: 12) {
			VStack(spacing: 0) {
				Image(systemName: symbol)
					.font(.system(size: 12, weight: .medium))
					.foregroundStyle(VaultPalette.textSecondary)
					.frame(width: 28, height: 28)
					.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.control))
					.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(tileEdge, lineWidth: 1))
				if let line {
					VaultRouteLine()
						.stroke(line.color, style: StrokeStyle(lineWidth: 2, dash: line == .open ? [] : [4, 3]))
						.frame(width: 2)
						.frame(maxHeight: .infinity)
						.padding(.vertical, 4)
				}
			}
			.frame(width: 28)
			.frame(maxHeight: .infinity, alignment: .top)
			.accessibilityHidden(true)
			VStack(alignment: .leading, spacing: 5) {
				Group {
					if isAddress {
						VStack(alignment: .leading, spacing: 2) {
							ForEach(Array(([title] + moreTitles).enumerated()), id: \.offset) { _, address in
								VaultWholeText(text: address, size: 12.5, weight: .medium)
							}
						}
					} else {
						Text(title.escapingDirectionControls)
							.font(.system(size: 12.5, weight: .semibold))
							.foregroundStyle(VaultPalette.textPrimary)
							.fixedSize(horizontal: false, vertical: true)
					}
				}
				.accessibilityElement(children: .ignore)
				.accessibilityLabel(spokenTitle)
				.accessibilityAddTraits(.isHeader)
				content
			}
			.padding(.top, 5)
			.padding(.bottom, line == nil ? 0 : 16)
			.frame(maxWidth: .infinity, alignment: .leading)
		}
		.fixedSize(horizontal: false, vertical: true)
		.accessibilityElement(children: .contain)
	}
}

extension VaultRouteStop {
	/// The stop's title as VoiceOver reads it: every address, after what the stop is.
	fileprivate var spokenTitle: String {
		let titles = ([title] + moreTitles).map(\.escapingInvisibleCharacters).joined(separator: ", ")
		return role.map { "\($0): \(titles)" } ?? titles
	}
}

/// A line of a route stop's detail.
struct VaultRouteDetail: View {
	enum Tone {
		case quiet
		case secondary
		case caution
		case problem
		case done
	}

	let text: String
	var tone: Tone = .quiet

	var body: some View {
		Text(text)
			.font(.system(size: tone == .secondary ? 11.5 : 11))
			.foregroundStyle(color)
			.fixedSize(horizontal: false, vertical: true)
	}

	private var color: Color {
		switch tone {
		case .quiet: VaultPalette.textTertiary
		case .secondary: VaultPalette.textSecondary
		case .caution: VaultPalette.orangeTintText
		case .problem: VaultPalette.redText
		case .done: VaultPalette.greenTintText
		}
	}
}

/// A Cloudflare zone, shortened to its ends, which VoiceOver and the tooltip read whole.
struct VaultRouteZone: View {
	let zone: String

	var body: some View {
		HStack(alignment: .firstTextBaseline, spacing: 6) {
			Text("Zone")
				.font(.system(size: 11.5))
				.foregroundStyle(VaultPalette.textTertiary)
			Text(BrokerScope.shortZone(zone))
				.font(VaultTypography.tabular(11.5))
				.foregroundStyle(VaultPalette.textPrimary)
		}
		.help(zone)
		.accessibilityElement(children: .ignore)
		.accessibilityLabel("Zone \(zone)")
	}
}

/// Something setup needs first, with the control that does it.
struct VaultRouteBlocker<Actions: View>: View {
	let text: String
	var error: String?
	@ViewBuilder let actions: Actions

	var body: some View {
		VStack(alignment: .leading, spacing: 6) {
			Text(text)
				.font(.system(size: 11))
				.foregroundStyle(VaultPalette.textSecondary)
				.fixedSize(horizontal: false, vertical: true)
			ViewThatFits(in: .horizontal) {
				HStack(spacing: 6) { actions }
				VStack(alignment: .leading, spacing: 6) { actions }
			}
			if let error { VaultRouteDetail(text: error, tone: .problem) }
		}
		.padding(8)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(RoundedRectangle(cornerRadius: 6).fill(VaultPalette.cautionFill))
		.overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(VaultPalette.cautionEdge, lineWidth: 1))
		.padding(.top, 2)
	}
}

/// The header badge of a key lpm.json prepares for LPM before it's stored.
struct VaultPreparedRouteBadge: View {
	var body: some View {
		HStack(spacing: 4) {
			Image(systemName: "shield.lefthalf.filled")
				.font(.system(size: 9.5, weight: .semibold))
			Text("Prepared · Through LPM")
				.font(.system(size: 10.5, weight: .medium))
				.lineLimit(1)
		}
		.foregroundStyle(VaultPalette.accentText)
		.padding(.horizontal, 6)
		.padding(.vertical, 2.5)
		.background(RoundedRectangle(cornerRadius: 5).fill(VaultPalette.accentTint))
		.help("Prepared in lpm.json: your app gets a stand-in once the key is saved.")
		.accessibilityElement(children: .ignore)
		.accessibilityLabel("Prepared · Through LPM: your app gets a stand-in once the key is saved.")
	}
}

/// Text a person approves, such as a host, zone or path: whole on one line where it fits, a size
/// smaller where that fits, and wrapped otherwise, but never cut short, so two that differ only in
/// the middle never read the same. Its hidden characters read escaped.
struct VaultWholeText: View {
	let text: String
	var size: CGFloat = 11.5
	var weight: Font.Weight = .regular
	var color: Color = VaultPalette.textPrimary
	var struckThrough = false

	var body: some View {
		let shown = text.escapingInvisibleCharacters
		ViewThatFits(in: .horizontal) {
			line(shown, size: size).fixedSize()
			line(shown, size: size - 1.5).fixedSize()
			line(shown, size: size - 1.5).fixedSize(horizontal: false, vertical: true)
		}
		.frame(maxWidth: .infinity, alignment: .leading)
	}

	private func line(_ shown: String, size: CGFloat) -> some View {
		Text(shown)
			.font(VaultTypography.tabular(size, weight))
			.foregroundStyle(color)
			.strikethrough(struckThrough)
	}
}
