import SwiftUI

/// What the table's Access column says about a key in one environment of a
/// project that hides secrets: who gets its value, and where LPM sends it.
struct VaultKeyAccess: Equatable {
	enum Kind: Equatable {
		case hidden
		case publicValue
		case throughLPM
	}

	/// Something about the access that needs a look.
	enum Note: Equatable {
		case changePending
		case held
		case off
		/// lpm.json asks to send the key through LPM, while it's still an ordinary value.
		case requested
		/// lpm.json asks for the key in a way Vault can't use.
		case invalid

		var title: String {
			switch self {
			case .changePending: "Change pending"
			case .held: "Held"
			case .off: "Off"
			case .requested: "LPM requested"
			case .invalid: "lpm.json error"
			}
		}

		var help: String {
			switch self {
			case .changePending: "lpm.json proposes a new scope. The approved one stays in force until you review it."
			case .held: "LPM holds the key back after a security alert. Review it in Sessions."
			case .off: "Turned off: your app gets no stand-in."
			case .requested: "lpm.json asks to send this key through LPM. Open it to enable that."
			case .invalid: "lpm.json asks for this key in a way Vault can’t use. Open it to see why."
			}
		}

		var foreground: Color {
			switch self {
			case .changePending: VaultPalette.orangeTintText
			case .held, .invalid: VaultPalette.redText
			case .off: VaultPalette.textSecondary
			case .requested: VaultPalette.accentText
			}
		}

		var background: Color {
			switch self {
			case .changePending: VaultPalette.orangeTint
			case .held, .invalid: VaultPalette.redTint
			case .off: VaultPalette.neutralTint
			case .requested: VaultPalette.accentTint
			}
		}
	}

	let kind: Kind
	/// Where LPM sends the key, when it goes through LPM.
	var destination: String?
	/// Whether the route is open: LPM adds the key to allowed requests now.
	var isOpen = false
	var note: Note?

	/// The access of `key` given its route, if it has one, and its protection badge.
	init(route: VaultBrokerRoute?, badge: VaultKeyProtectionBadgeKind?) {
		let base: Kind = badge == .publicValue ? .publicValue : .hidden
		guard let route else {
			self.init(kind: badge == .throughLPM ? .throughLPM : base)
			return
		}
		switch route.state {
		case .open:
			self.init(kind: .throughLPM, destination: route.destination, isOpen: true)
		case .changePending:
			self.init(kind: .throughLPM, destination: route.destination, isOpen: true, note: .changePending)
		case .held:
			self.init(kind: .throughLPM, destination: route.destination, note: .held)
		case .off:
			self.init(kind: .throughLPM, destination: route.destination, note: .off)
		case .needsKey:
			self.init(kind: .throughLPM, destination: route.destination)
		case .requested:
			self.init(kind: base, note: .requested)
		case .invalid:
			self.init(kind: route.storesValue ? base : .throughLPM, note: .invalid)
		}
	}

	init(kind: Kind, destination: String? = nil, isOpen: Bool = false, note: Note? = nil) {
		self.kind = kind
		self.destination = destination
		self.isOpen = isOpen
		self.note = note
	}

	var title: String {
		switch kind {
		case .hidden: "Hidden"
		case .publicValue: "Public"
		case .throughLPM: "Through LPM"
		}
	}

	var symbol: String {
		switch kind {
		case .hidden: "eye.slash"
		case .publicValue: "globe"
		case .throughLPM: "shield.lefthalf.filled"
		}
	}

	var spokenText: String {
		var text = title.lowercased()
		if let destination { text += " to \(destination)" }
		if kind == .throughLPM, !isOpen, note == nil { text += ", not open yet" }
		if let note { text += ", \(note.title.lowercased())" }
		return text
	}
}

/// The Access column's cell: the access, its destination, and any note, giving
/// up the access's name, then the destination, as the column narrows.
struct VaultAccessCell: View {
	let access: VaultKeyAccess

	var body: some View {
		ViewThatFits(in: .horizontal) {
			content(showsTitle: true, showsDestination: true)
			content(showsTitle: false, showsDestination: true)
			content(showsTitle: true, showsDestination: false)
			content(showsTitle: false, showsDestination: false)
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.clipped()
		.help(access.note?.help ?? helpText)
		.accessibilityElement(children: .ignore)
		.accessibilityLabel("Access: \(access.spokenText)")
	}

	private var helpText: String {
		switch access.kind {
		case .hidden: VaultKeyProtectionBadgeKind.hidden.helpText
		case .publicValue: VaultKeyProtectionBadgeKind.publicValue.helpText
		case .throughLPM: access.isOpen
			? VaultKeyProtectionBadgeKind.throughLPM.helpText
			: "Prepared in lpm.json: nothing reaches the destination until the key is saved."
		}
	}

	private var symbolColor: Color {
		switch access.kind {
		case .hidden: VaultPalette.textTertiary
		case .publicValue: VaultPalette.publicText
		case .throughLPM: access.isOpen ? VaultPalette.greenTintText : VaultPalette.textTertiary
		}
	}

	private func content(showsTitle: Bool, showsDestination: Bool) -> some View {
		HStack(spacing: 6) {
			Image(systemName: access.symbol)
				.font(.system(size: 11, weight: .semibold))
				.foregroundStyle(symbolColor)
				.frame(width: 14)
			if showsTitle || access.kind != .throughLPM || access.destination == nil {
				Text(access.title)
					.font(.system(size: 12))
					.foregroundStyle(VaultPalette.textSecondary)
			}
			if showsDestination, let destination = access.destination {
				if showsTitle {
					Image(systemName: "arrow.right")
						.font(.system(size: 9, weight: .semibold))
						.foregroundStyle(VaultPalette.textFaint)
				}
				Text(destination.escapingDirectionControls)
					.font(VaultTypography.tabular(12))
					.foregroundStyle(VaultPalette.textSecondary)
			}
			if let note = access.note {
				VaultTagBadge(text: note.title, foreground: note.foreground, background: note.background, size: 10.5)
			}
		}
		.lineLimit(1)
		.fixedSize()
	}
}
