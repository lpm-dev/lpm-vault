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
	enum Note: Hashable {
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
	/// What needs a look, most pressing first: a held key with a change pending says both.
	var notes: [Note] = []

	/// The access of `key` given its route, if it has one, and its protection badge.
	init(route: VaultBrokerRoute?, badge: VaultKeyProtectionBadgeKind?) {
		let base: Kind = badge == .publicValue ? .publicValue : .hidden
		guard let route else {
			self.init(kind: badge == .throughLPM ? .throughLPM : base)
			return
		}
		let pending: [Note] = route.hasPendingChange ? [.changePending] : []
		switch route.state {
		case .open:
			self.init(kind: .throughLPM, destination: route.destination, isOpen: true)
		case .changePending:
			self.init(kind: .throughLPM, destination: route.destination, isOpen: true, notes: pending)
		case .held:
			self.init(kind: .throughLPM, destination: route.destination, notes: [.held] + pending)
		case .off:
			self.init(kind: .throughLPM, destination: route.destination, notes: [.off])
		case .needsKey:
			self.init(kind: .throughLPM, destination: route.destination)
		case .requested:
			self.init(kind: base, notes: [.requested])
		case .invalid:
			self.init(kind: route.storesValue ? base : .throughLPM, notes: [.invalid])
		}
	}

	init(kind: Kind, destination: String? = nil, isOpen: Bool = false, notes: [Note] = []) {
		self.kind = kind
		self.destination = destination
		self.isOpen = isOpen
		self.notes = notes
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

	/// As VoiceOver reads it in a row: "through LPM to api.example.com, change pending", keeping LPM's capitals.
	var spokenText: String {
		var text = switch kind {
		case .hidden: "hidden"
		case .publicValue: "public"
		case .throughLPM: "through LPM"
		}
		if let destination { text += " to \(destination)" }
		if kind == .throughLPM, !isOpen, notes.isEmpty { text += ", not open yet" }
		for note in notes { text += ", \(note.title.lowercased())" }
		return text
	}
}

/// The Access column's cell: the access, its destination, and any notes. As the
/// column narrows it gives up the access's name, then shortens the destination
/// in its middle; the notes always show whole.
struct VaultAccessCell: View {
	let access: VaultKeyAccess

	private static let noteFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)

	/// The narrowest the cell gets with its symbol and its widest note whole, inside the column's insets.
	static var narrowestWidth: CGFloat {
		let widest = [VaultKeyAccess.Note.changePending, .held, .off, .requested, .invalid]
			.map { ceil(($0.title as NSString).size(withAttributes: [.font: noteFont]).width) + 12 }
			.max() ?? 0
		return 24 + 14 + 6 + widest
	}

	var body: some View {
		Group {
			if access.kind == .throughLPM, let destination = access.destination {
				ViewThatFits(in: .horizontal) {
					line(title: true, destination: destination).fixedSize()
					line(title: false, destination: destination).fixedSize()
					line(title: false, destination: destination)
				}
			} else {
				line(title: true, destination: nil)
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.help(access.notes.first?.help ?? helpText)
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

	/// One way to lay the cell out. Without `fixedSize` around it, its words
	/// shorten to fit, the destination in its middle, while the notes keep their size.
	private func line(title: Bool, destination: String?) -> some View {
		HStack(spacing: 6) {
			Image(systemName: access.symbol)
				.font(.system(size: 11, weight: .semibold))
				.foregroundStyle(symbolColor)
				.frame(width: 14)
			if title {
				Text(access.title)
					.font(.system(size: 12))
					.foregroundStyle(VaultPalette.textSecondary)
					.lineLimit(1)
					.layoutPriority(destination == nil ? 1 : 0)
			}
			if let destination {
				if title {
					Image(systemName: "arrow.right")
						.font(.system(size: 9, weight: .semibold))
						.foregroundStyle(VaultPalette.textFaint)
				}
				Text(destination)
					.font(VaultTypography.tabular(12))
					.foregroundStyle(VaultPalette.textSecondary)
					.lineLimit(1)
					.truncationMode(.middle)
			}
			ForEach(access.notes, id: \.self) { note in
				VaultTagBadge(text: note.title, foreground: note.foreground, background: note.background, size: 10.5)
			}
		}
	}
}
