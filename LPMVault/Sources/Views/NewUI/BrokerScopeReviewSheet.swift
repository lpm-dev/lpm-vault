import SwiftUI

/// Compares a binding's approved scope with the one lpm.json now proposes,
/// field by field, and approves the proposal. The credential and its stand-in
/// stay as they are; only what LPM may send it to changes.
struct BrokerScopeReviewSheet: View {
	@Bindable var store: VaultStore
	let project: VaultProject
	let target: BrokerConversionTarget

	@Environment(\.dismiss) private var dismiss

	/// Whether the zone typed is lpm.json's. It confirms, never replaces:
	/// a different zone is set with Change scope….
	@State private var zoneIsConfirmed = false
	@State private var showsDetails = false
	@State private var isApproving = false
	@State private var isRemoving = false
	@State private var confirmsRemoval = false
	@State private var error: String?
	/// lpm.json's request as last read: when the sheet opens, when Vault comes back to the front
	/// from wherever lpm.json was edited, when the binding changes, and when Approve finds it changed.
	@State private var lookup: Lookup?

	private struct Lookup {
		let request: ResolvedBrokerRequest?
	}

	private static let labelWidth: CGFloat = 104

	private var binding: ProjectBindingsRecord.BindingRecord? {
		guard let id = target.existingBindingId else { return nil }
		return store.brokerBindings(for: project.id).first { $0.id == id }
	}

	var body: some View {
		let binding = binding
		let request = binding.flatMap { _ in lookup.map(\.request) ?? resolvedRequest() }
		let review = binding.flatMap { binding in request.flatMap { Review(binding: binding, request: $0) } }
		VStack(alignment: .leading, spacing: 0) {
			header
			VaultHairline()
			ScrollView {
				VStack(alignment: .leading, spacing: 16) {
					if let review {
						content(review, zoneSource: zoneSource(of: review))
					} else {
						Text(binding == nil
							? "This binding no longer exists."
							: "lpm.json no longer asks for a change. The approved scope stays as it is.")
							.font(.system(size: 12.5))
							.foregroundStyle(VaultPalette.textSecondary)
							.fixedSize(horizontal: false, vertical: true)
					}
					if let error { VaultInlineWarning(text: error) }
				}
				.padding(20)
				.frame(maxWidth: .infinity, alignment: .leading)
			}
			.vaultBottomFade()
			VaultSheetFooter {
				if binding != nil {
					VaultBarButton(title: "Remove Binding…", destructive: true, disabled: isApproving || isRemoving) {
						confirmsRemoval = true
					}
					.accessibilityIdentifier("broker-remove-binding")
				}
			} actions: {
				VaultBarButton(title: review == nil ? "Done" : "Cancel", disabled: isApproving) { dismiss() }
					.keyboardShortcut(.escape, modifiers: [])
				if let review {
					VaultBarButton(
						title: isApproving ? "Approving…" : "Approve change",
						filled: true,
						disabled: isApproving || isRemoving || !review.canApprove || !zoneConfirmed(review),
						action: { approve(review) }
					)
					.keyboardShortcut(.defaultAction)
					.accessibilityIdentifier("broker-approve-scope-change")
				}
			}
		}
		.frame(width: 640, height: 640)
		.background(VaultPalette.content)
		.onAppear { if lookup == nil { lookUp() } }
		.onChange(of: binding?.generation) { lookUp() }
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in lookUp() }
		.vaultConfirmation(isPresented: $confirmsRemoval) {
			VaultConfirmation(
				symbol: "trash",
				title: "Remove broker binding for \(target.key.escapingDirectionControls)?",
				message: "This permanently deletes the brokered credential stored for \(target.key.escapingDirectionControls) in \(VaultProject.displayName(for: target.environment)). You’ll need to paste a new value if your app still needs it.",
				actions: [.init(title: "Remove Binding") { removeBinding() }]
			)
		}
	}

	private var header: some View {
		HStack(alignment: .center, spacing: 10) {
			VStack(alignment: .leading, spacing: 3) {
				Text("Approve scope change")
					.font(.system(size: 16, weight: .semibold))
					.foregroundStyle(VaultPalette.textPrimary)
					.accessibilityAddTraits(.isHeader)
				Text("\(target.key.escapingDirectionControls) · \(project.name.escapingDirectionControls) · \(VaultProject.displayName(for: target.environment))")
					.font(.system(size: 12))
					.foregroundStyle(VaultPalette.textTertiary)
					.lineLimit(1)
					.truncationMode(.middle)
			}
			Spacer()
			VaultSheetCloseButton { if !isApproving { dismiss() } }
				.disabled(isApproving)
		}
		.padding(.horizontal, 20)
		.padding(.vertical, 14)
	}

	@ViewBuilder
	private func content(_ review: Review, zoneSource: String?) -> some View {
		Text(review.change.explanation(key: target.key, zoneSource: zoneSource))
			.font(.system(size: 12.5))
			.foregroundStyle(VaultPalette.textSecondary)
			.fixedSize(horizontal: false, vertical: true)
		if let reason = review.request.reason {
			Text("lpm.json: \(reason.escapingDirectionControls)")
				.font(.system(size: 11.5))
				.foregroundStyle(VaultPalette.textTertiary)
				.fixedSize(horizontal: false, vertical: true)
		}
		comparison(review.change)
		if let blocker = review.blocker {
			VaultInlineWarning(text: blocker)
		}
		if review.confirmsZone {
			ZoneConfirmation(approvedZone: review.change.approved.zone, proposedZone: review.change.proposed.zone,
				zoneSource: zoneSource, isConfirmed: $zoneIsConfirmed, onEdit: { if error != nil { error = nil } })
		}
		statusLine(review)
		details(review)
	}

	// MARK: - Comparison

	private func comparison(_ change: BrokerScopeChange) -> some View {
		let rows = Self.rows(for: change)
		return VStack(spacing: 0) {
			HStack(spacing: 0) {
				Color.clear.frame(width: Self.labelWidth, height: 1)
				Text("APPROVED NOW").vaultSectionLabel().padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading)
				Text("PROPOSED").vaultSectionLabel().padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading)
			}
			.padding(.vertical, 8)
			.accessibilityHidden(true)
			ForEach(rows) { row in
				VaultHairline()
				comparisonRow(row)
			}
		}
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
		.clipShape(RoundedRectangle(cornerRadius: 8))
		.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
	}

	private func comparisonRow(_ row: ComparisonRow) -> some View {
		HStack(alignment: .top, spacing: 0) {
			VStack(alignment: .leading, spacing: 5) {
				Text(row.title)
					.font(.system(size: 12))
					.foregroundStyle(VaultPalette.textTertiary)
				if row.changed {
					VaultTagBadge(text: "Changed", foreground: VaultPalette.orangeTintText, background: VaultPalette.orangeTint, size: 10)
				}
			}
			.padding(.horizontal, 12)
			.frame(width: Self.labelWidth, alignment: .leading)
			cell(row.approved, row: row, side: .approved)
			cell(row.proposed, row: row, side: .proposed)
		}
		.padding(.vertical, 9)
		.background(row.changed ? VaultPalette.cautionFill : .clear)
		.accessibilityElement(children: .ignore)
		.accessibilityLabel(row.spokenLabel)
	}

	private enum Side { case approved, proposed }

	private func cell(_ lines: [ComparisonRow.Line], row: ComparisonRow, side: Side) -> some View {
		VStack(alignment: .leading, spacing: 3) {
			ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
				let emphasized = row.changed && side == .proposed
				let color = !row.changed ? VaultPalette.textPrimary : (side == .approved ? VaultPalette.textTertiary : VaultPalette.orangeTintText)
				if line.isCode {
					VaultWholeText(text: line.text, size: 11.5, weight: emphasized ? .medium : .regular, color: color,
						struckThrough: row.changed && side == .approved)
				} else {
					Text(line.text)
						.font(.system(size: 12, weight: emphasized ? .medium : .regular))
						.strikethrough(row.changed && side == .approved)
						.foregroundStyle(color)
						.fixedSize(horizontal: false, vertical: true)
				}
			}
		}
		.padding(.horizontal, 12)
		.frame(maxWidth: .infinity, alignment: .leading)
	}

	/// One field of the comparison, and whether lpm.json changes it.
	struct ComparisonRow: Identifiable, Equatable {
		struct Line: Equatable {
			let text: String
			var isCode = false
			/// What VoiceOver reads, when it's more than the screen shows, as a path's whole zone.
			var spoken: String?

			var spokenText: String { spoken ?? text }
		}

		let title: String
		let approved: [Line]
		let proposed: [Line]
		let changed: Bool

		var id: String { title }

		/// The row as VoiceOver reads it: both sides whenever they read differently, changed or not.
		var spokenLabel: String {
			let approvedText = approved.map(\.spokenText).joined(separator: ", ")
			let proposedText = proposed.map(\.spokenText).joined(separator: ", ")
			if changed { return "\(title), changed: approved now \(approvedText); proposed \(proposedText)" }
			if approvedText != proposedText { return "\(title): approved now \(approvedText); proposed \(proposedText)" }
			return "\(title): \(approvedText)"
		}
	}

	/// The rows a review shows: the environment, every field either scope has,
	/// and the service or kind of credential when lpm.json changes it. When the
	/// kind changes, every field that reads differently is marked as changed.
	nonisolated static func rows(for change: BrokerScopeChange) -> [ComparisonRow] {
		let approved = change.approved
		let proposed = change.proposed
		var rows = [ComparisonRow(
			title: "Environment",
			approved: [.init(text: environmentText(approved.environment))],
			proposed: [.init(text: environmentText(proposed.environment))],
			changed: false
		)]
		let kindChanged = change.fields == [.kind]
		for field in BrokerScope.Field.allCases {
			let before = lines(of: field, in: approved)
			let after = lines(of: field, in: proposed)
			let changed = change.fields.contains(field) || (kindChanged && before != after)
			if field == .kind || field == .service, !changed { continue }
			guard changed || !before.isEmpty || !after.isEmpty else { continue }
			rows.append(ComparisonRow(
				title: field.title,
				approved: before.isEmpty ? [.init(text: "—")] : before,
				proposed: after.isEmpty ? [.init(text: "—")] : after,
				changed: changed
			))
		}
		return rows
	}

	nonisolated private static func environmentText(_ environment: String) -> String {
		"\(BrokerTaskCatalog.reviewEnvironmentLabel(for: environment)) (\(VaultProject.displayName(for: environment)))"
	}

	nonisolated private static func lines(of field: BrokerScope.Field, in scope: BrokerScope) -> [ComparisonRow.Line] {
		switch field {
		case .kind:
			return [.init(text: scope.kind == .postgresql ? "Database connection" : "API key")]
		case .service:
			return [.init(text: scope.service ?? (scope.kind == .postgresql ? "PostgreSQL" : "Custom HTTP service"))]
		case .destination:
			return scope.destinations.map { .init(text: $0, isCode: true) }
		case .zone:
			return scope.zone.map { [.init(text: $0, isCode: true)] } ?? []
		case .database:
			return scope.database.map { [.init(text: $0.escapingInvisibleCharacters, isCode: true)] } ?? []
		case .role:
			return scope.role.map { [.init(text: $0.escapingInvisibleCharacters, isCode: true)] } ?? []
		case .permissions:
			let whole = scope.permissionLines(shortensZone: false)
			return zip(scope.permissionLines(), whole).map { shown, spoken in
				.init(text: shown.text, isCode: shown.isPath, spoken: spoken.text == shown.text ? nil : spoken.text)
			}
		}
	}

	// MARK: - Zone

	private func zoneConfirmed(_ review: Review) -> Bool {
		!review.confirmsZone || zoneIsConfirmed
	}

	/// The environment whose public CLOUDFLARE_ZONE_ID gave the proposed zone, if it did.
	private func zoneSource(of review: Review) -> String? {
		guard let zone = review.change.proposed.zone,
			case .prefilled(let prefilled, let source) = BrokerTaskCatalog.prefillPublicCloudflareZoneId(
				in: project,
				environment: target.environment,
				protection: store.protectionRecords[project.id],
				brokeredBindings: store.brokerBindings(for: project.id),
				schemaOverview: store.keyDescriptions[project.id]?.schema?.overview
			),
			prefilled == zone
		else { return nil }
		return source
	}

	// MARK: - Status and details

	/// What stays as it is, which wraps rather than cut a stand-in short.
	private func statusLine(_ review: Review) -> some View {
		let sessions = store.activeSessionCount(projectId: project.id, environment: target.environment)
		let sessionsText = sessions.map { $0 == 0 ? "No active sessions" : $0.counted("active session") }
		var words = sessionsText.map { Text($0) }
		if case .http = review.binding.spec {
			let stays = Text("Stays the same: stored token, stand-in ")
				+ Text(VaultBrokerRouteSection.standIn(of: review.binding).escapingInvisibleCharacters)
					.font(VaultTypography.tabular(11.5))
					.foregroundColor(VaultPalette.textSecondary)
			words = words.map { $0 + Text(" · ") + stays } ?? stays
		}
		return HStack(alignment: .firstTextBaseline, spacing: 8) {
			VaultKeyProtectionBadge(kind: .throughLPM)
			if let words {
				words
					.fixedSize(horizontal: false, vertical: true)
			}
		}
		.font(.system(size: 12))
		.foregroundStyle(VaultPalette.textTertiary)
		.accessibilityElement(children: .combine)
	}

	private func details(_ review: Review) -> some View {
		VStack(alignment: .leading, spacing: 0) {
			Button {
				showsDetails.toggle()
			} label: {
				HStack(spacing: 6) {
					Image(systemName: showsDetails ? "chevron.down" : "chevron.right")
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
			.accessibilityLabel("Advanced")
			.accessibilityValue(showsDetails ? "Expanded" : "Collapsed")
			if showsDetails {
				VStack(alignment: .leading, spacing: 8) {
					detail("Binding", review.binding.label)
					if review.change.proposed.kind == .http, !review.change.proposed.destinations.isEmpty {
						detail("Allowed hosts", review.change.proposed.destinations.joined(separator: "\n"), code: true)
					}
					if let paths = review.proposedPaths { detail("Allowed paths", paths, code: true) }
					if let placement = review.change.proposed.placement { detail("Credential placement", placement) }
				}
				.padding(.horizontal, 12)
				.padding(.bottom, 12)
			}
		}
		.background(RoundedRectangle(cornerRadius: 8).fill(VaultPalette.card))
		.overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaultPalette.border, lineWidth: 1))
	}

	private func detail(_ label: String, _ value: String, code: Bool = false) -> some View {
		HStack(alignment: .firstTextBaseline, spacing: 10) {
			Text(label)
				.font(.system(size: 11.5))
				.foregroundStyle(VaultPalette.textTertiary)
				.frame(width: 130, alignment: .leading)
			Text(value.escapingInvisibleCharacters)
				.font(code ? VaultTypography.tabular(11.5) : .system(size: 11.5))
				.foregroundStyle(VaultPalette.textPrimary)
				.textSelection(.enabled)
				.fixedSize(horizontal: false, vertical: true)
			Spacer(minLength: 0)
		}
		.accessibilityElement(children: .combine)
	}

	// MARK: - Actions

	private func lookUp() {
		lookup = Lookup(request: resolvedRequest())
	}

	private func resolvedRequest(fresh: Bool = false) -> ResolvedBrokerRequest? {
		let folder = store.projectFolder(for: project)
		guard !folder.isEmpty else { return nil }
		return BrokerRequests.resolve(
			key: target.key,
			inEnvironment: target.environment,
			project: project,
			folder: folder,
			protection: store.protectionRecords[project.id],
			brokeredBindings: store.brokerBindings(for: project.id),
			schemaOverview: store.keyDescriptions[project.id]?.schema?.overview,
			fresh: fresh
		)
	}

	/// Approves the scope on screen, once lpm.json, read again now, still
	/// proposes exactly it and the binding is still the one compared.
	private func approve(_ review: Review) {
		guard !isApproving, review.canApprove, zoneConfirmed(review) else { return }
		error = nil
		let fresh = resolvedRequest(fresh: true)
		guard let current = binding,
			BrokerScope(binding: current) == review.change.approved,
			let fresh,
			fresh.status == .pendingScopeChange,
			fresh.scopeFingerprint == review.request.scopeFingerprint,
			let updated = review.approvedBinding(from: current)
		else {
			store.invalidateBrokerRequestsCache(for: project.id)
			lookup = Lookup(request: fresh)
			error = "lpm.json or the approved scope changed while this sheet was open. Review the change again before approving."
			return
		}
		isApproving = true
		Task {
			defer { isApproving = false }
			switch await store.updateBrokeredBinding(updated, for: project) {
			case .success: dismiss()
			case .failure(let failure): error = failure.localizedDescription
			}
		}
	}

	private func removeBinding() {
		guard let binding, !isRemoving else { return }
		isRemoving = true
		error = nil
		Task {
			defer { isRemoving = false }
			switch await store.removeBrokeredBinding(vaultId: project.id, bindingId: binding.id) {
			case .success: dismiss()
			case .failure(let failure): error = failure.localizedDescription
			}
		}
	}

	/// The zone to confirm, prefilled with lpm.json's. It keeps what's typed to itself,
	/// so a keystroke redraws the field and its warning, not the review around it.
	private struct ZoneConfirmation: View {
		let approvedZone: String?
		let proposedZone: String?
		let zoneSource: String?
		@Binding var isConfirmed: Bool
		let onEdit: () -> Void
		@State private var text: String

		init(approvedZone: String?, proposedZone: String?, zoneSource: String?, isConfirmed: Binding<Bool>, onEdit: @escaping () -> Void) {
			self.approvedZone = approvedZone
			self.proposedZone = proposedZone
			self.zoneSource = zoneSource
			_isConfirmed = isConfirmed
			self.onEdit = onEdit
			_text = State(initialValue: proposedZone ?? "")
		}

		var body: some View {
			let normalized = BrokerTaskCatalog.normalizedCloudflareZoneId(text)
			VStack(alignment: .leading, spacing: 6) {
				Text("CONFIRM CLOUDFLARE ZONE").vaultSectionLabel()
					.accessibilityAddTraits(.isHeader)
				TextField(vaultPrompt: "32-character Cloudflare Zone ID", text: $text)
					.textFieldStyle(.plain)
					.font(VaultTypography.tabular(12))
					.padding(.horizontal, 10)
					.frame(height: 32)
					.vaultInputBox(invalid: !text.isEmpty && normalized == nil)
					.accessibilityIdentifier("broker-review-zone")
				if !text.isEmpty, normalized == nil {
					VaultInlineWarning(text: "Enter a valid 32-character hexadecimal Cloudflare Zone ID (0–9, a–f).")
				} else if normalized == proposedZone {
					if let zoneSource {
						Text("Prefilled from public CLOUDFLARE_ZONE_ID in \(VaultProject.displayName(for: zoneSource)).")
							.font(.system(size: 11.5))
							.foregroundStyle(VaultPalette.textTertiary)
					}
				} else if normalized == approvedZone {
					VaultInlineWarning(text: "This is the zone already approved. Confirm the zone lpm.json asks for to approve the change.")
				} else if normalized != nil {
					VaultInlineWarning(text: "This zone doesn’t match the zone lpm.json asks for. To use a different zone, set it with Change scope….")
				}
			}
			.onChange(of: text) { onEdit() }
			.onChange(of: proposedZone != nil && normalized == proposedZone, initial: true) { _, confirmed in
				if isConfirmed != confirmed { isConfirmed = confirmed }
			}
		}
	}

	/// A pending change to review: the binding, lpm.json's request, and how they differ.
	struct Review {
		let binding: ProjectBindingsRecord.BindingRecord
		let request: ResolvedBrokerRequest
		let proposal: BrokerRequestProposal
		let change: BrokerScopeChange

		init?(binding: ProjectBindingsRecord.BindingRecord, request: ResolvedBrokerRequest) {
			guard request.status == .pendingScopeChange, let proposal = request.proposal else { return nil }
			self.binding = binding
			self.request = request
			self.proposal = proposal
			change = BrokerScopeChange(
				approved: BrokerScope(binding: binding),
				proposed: BrokerScope(proposal: proposal, environment: binding.environment)
			)
		}

		/// Whether the person confirms the zone before approving: a Cloudflare DNS read.
		var confirmsZone: Bool { change.proposed.zone != nil }

		var canApprove: Bool { blocker == nil }

		/// Why the proposal can't replace the approved scope.
		var blocker: String? {
			if let blocker = change.blocker { return blocker }
			if case .http(let http) = binding.spec, http.isAdminClass, case .http(let proposed) = proposal,
				case .denyList = proposed.pathPolicy
			{
				return "This key was approved as an admin credential, which LPM only adds to allow-listed paths. lpm.json now asks for every call, so it can’t be approved here."
			}
			return nil
		}

		/// The proposal's paths in full, as Advanced lists them.
		var proposedPaths: String? {
			guard case .http(let http) = proposal, case .allowList(let rules) = http.pathPolicy, !rules.isEmpty else { return nil }
			return rules.map { rule in
				let methods = rule.methods.isEmpty ? "Any method" : rule.methods.joined(separator: ", ")
				return "\(methods) \(rule.pathPrefix)\(rule.exact ? "" : " (prefix)")"
			}.joined(separator: "\n")
		}

		/// `current` with the proposed scope, keeping its credential, stand-in and state.
		func approvedBinding(from current: ProjectBindingsRecord.BindingRecord) -> ProjectBindingsRecord.BindingRecord? {
			guard canApprove, case .http(let proposed) = proposal, case .http(var spec) = current.spec else { return nil }
			let preset = ApiKeyProviderCatalog.preset(for: proposed.presetId)
			spec.hosts = proposed.hosts
			spec.placements = proposed.placements
			spec.pathPolicy = proposed.pathPolicy
			spec.presetId = preset?.rustPresetId ?? proposed.presetId
			// Once an admin credential, always one: it keeps needing an allow-list.
			spec.isAdminClass = spec.isAdminClass || proposed.isAdminClass
			var updated = current
			updated.spec = .http(spec)
			updated.label = proposed.bindingLabel
			updated.hiddenForm = BrokerRequestHttpProposal.hiddenForm(previewPrefix: current.placeholderShape, hosts: proposed.hosts)
			return updated
		}
	}
}
