import AppKit
import SwiftUI
import Testing

@testable import LPMVault

@Suite("Vault appearance")
@MainActor
struct VaultAppearanceTests {
	@Test("new and unknown preferences follow macOS")
	func defaultFollowsSystem() throws {
		let (defaults, domain) = try Self.isolatedDefaults()
		defer { defaults.removePersistentDomain(forName: domain) }
		for rawValue in [nil, "unknown"] as [String?] {
			defaults.set(rawValue, forKey: VaultAppearanceSettings.defaultsKey)
			let settings = VaultAppearanceSettings(defaults: defaults)
			#expect(settings.selection == .system)
			#expect(settings.selection.nativeAppearance == nil)
		}
	}

	@Test("appearance choices survive relaunch without changing other preferences", arguments: VaultAppearance.allCases)
	func preferencePersists(choice: VaultAppearance) throws {
		let (defaults, domain) = try Self.isolatedDefaults()
		defer { defaults.removePersistentDomain(forName: domain) }
		defaults.set("production", forKey: "lpm-vault-environment")
		let settings = VaultAppearanceSettings(defaults: defaults)
		settings.selection = choice
		let restarted = VaultAppearanceSettings(defaults: try #require(UserDefaults(suiteName: domain)))
		#expect(restarted.selection == choice)
		#expect(defaults.string(forKey: "lpm-vault-environment") == "production")
		settings.selection = .system
		#expect(VaultAppearanceSettings(defaults: defaults).selection == .system)
	}

	@Test("explicit choices override either system appearance, and System leaves it to macOS")
	func overrideMapping() {
		#expect(VaultAppearance.system.nativeAppearance == nil)
		#expect(VaultAppearance.light.nativeAppearance?.name == .aqua)
		#expect(VaultAppearance.dark.nativeAppearance?.name == .darkAqua)
	}

	@Test("a hovered row steps away from the content the way a selected row does, but less", arguments: [ColorScheme.light, .dark])
	func rowStatesStepFromContent(scheme: ColorScheme) {
		var environment = EnvironmentValues()
		environment.colorScheme = scheme
		func lightness(_ color: Color) -> Float {
			let resolved = color.resolve(in: environment)
			return 0.2126 * resolved.linearRed + 0.7152 * resolved.linearGreen + 0.0722 * resolved.linearBlue
		}
		let content = lightness(VaultPalette.content)
		let hover = lightness(VaultPalette.rowHover) - content
		let selected = lightness(VaultPalette.rowSelected) - content
		#expect(hover != 0 && (hover > 0) == (selected > 0), "Hover moves \(hover) from the content, selection \(selected)")
		#expect(abs(hover) < abs(selected), "Hover moves \(hover) from the content, selection \(selected)")
	}

	@Test("a selected chip, segment, toggle or row is neutral, and a step past a control's hover", arguments: [ColorScheme.light, .dark])
	func neutralSelection(scheme: ColorScheme) {
		var environment = EnvironmentValues()
		environment.colorScheme = scheme
		for color in [VaultPalette.selectedFill, VaultPalette.selectedBorder, VaultPalette.selectedText, VaultPalette.rowSelected] {
			let resolved = color.resolve(in: environment)
			let channels = [resolved.red, resolved.green, resolved.blue]
			// The app's grays are faintly cool; the accent's tints are several times further from gray.
			#expect(channels.max()! - channels.min()! < 0.04, "\(color) in \(scheme) has a hue: \(channels)")
		}
		func lightness(_ color: Color) -> Float {
			let resolved = color.resolve(in: environment)
			return 0.2126 * resolved.linearRed + 0.7152 * resolved.linearGreen + 0.0722 * resolved.linearBlue
		}
		let content = lightness(VaultPalette.content)
		#expect(abs(lightness(VaultPalette.selectedFill) - content) > abs(lightness(VaultPalette.controlHover) - content),
			"A selected chip stands further from the page than a hovered one in \(scheme)")
	}

	@Test("text, status labels and selected controls keep 4.5:1 contrast in both appearances", arguments: [ColorScheme.light, .dark])
	func textContrast(scheme: ColorScheme) {
		for (foreground, background) in [
			(VaultPalette.textPrimary, VaultPalette.content),
			(VaultPalette.textSecondary, VaultPalette.control),
			(VaultPalette.textTertiary, VaultPalette.sidebar),
			(VaultPalette.textTertiary, VaultPalette.content),
			(VaultPalette.accentForeground, VaultPalette.accentTint),
			(VaultPalette.accentText, VaultPalette.sidebarSelection),
			(VaultPalette.accentForeground, VaultPalette.sidebarSelection),
			(VaultPalette.greenTintText, VaultPalette.greenTint),
			(VaultPalette.orangeTintText, VaultPalette.orangeTint),
			(VaultPalette.redText, VaultPalette.redTint),
			(VaultPalette.textFaint, VaultPalette.content),
			(VaultPalette.textFaint, VaultPalette.inspector),
			(VaultPalette.textFaint, VaultPalette.card),
			(VaultPalette.placeholder, VaultPalette.control),
			(VaultPalette.placeholder, VaultPalette.content),
			(VaultPalette.placeholder, VaultPalette.inspector),
			(VaultPalette.placeholder, VaultPalette.sidebar),
			(VaultPalette.textTertiary, VaultPalette.card),
			(VaultPalette.textSecondary, VaultPalette.inspector),
			(VaultPalette.selectedText, VaultPalette.selectedFill),
			(VaultPalette.accentForeground, VaultPalette.content),
			(VaultPalette.orangeTintText, VaultPalette.content),
			(Color.white, VaultPalette.accent),
			(Color.white, VaultPalette.accentHover),
			(VaultPalette.curtainText, VaultPalette.curtain),
		] {
			#expect(Self.contrast(foreground, on: background, in: scheme) >= 4.5, "\(foreground) on \(background) in \(scheme)")
		}
	}

	@Test("an off switch's edge keeps 3:1 against the cards and pages switches sit on, in both appearances",
		arguments: [ColorScheme.light, .dark])
	func switchBorderContrast(scheme: ColorScheme) {
		for surface in [VaultPalette.card, VaultPalette.content, VaultPalette.inspector] {
			#expect(Self.contrast(VaultPalette.switchOffBorder, on: surface, in: scheme) >= 3, "The switch's edge on \(surface) in \(scheme)")
		}
	}

	@Test("a text field's edge keeps 3:1 against the field and the surfaces fields sit on, in both appearances",
		arguments: [ColorScheme.light, .dark])
	func inputBorderContrast(scheme: ColorScheme) {
		for surface in [VaultPalette.control, VaultPalette.content, VaultPalette.inspector, VaultPalette.card, VaultPalette.headerRow] {
			#expect(Self.contrast(VaultPalette.inputBorder, on: surface, in: scheme) >= 3, "The field edge on \(surface) in \(scheme)")
		}
	}

	/// A filled button's focus ring was the accent on the accent, so keyboard focus didn't show on it.
	@Test("keyboard focus keeps 3:1 against a filled button and against a plain control's surroundings, in both appearances",
		arguments: [ColorScheme.light, .dark])
	func focusRingContrast(scheme: ColorScheme) {
		for fill in [VaultPalette.accent, VaultPalette.accentHover] {
			#expect(Self.contrast(VaultFocusRing.color(onFill: true), on: fill, in: scheme) >= 3, "Focus on \(fill) in \(scheme)")
		}
		for surface in [VaultPalette.content, VaultPalette.control, VaultPalette.inspector, VaultPalette.titleBar] {
			#expect(Self.contrast(VaultFocusRing.color(onFill: false), on: surface, in: scheme) >= 3, "Focus on \(surface) in \(scheme)")
		}
	}

	/// The contrast ratio of `foreground` drawn over `background`, which a translucent foreground shows through.
	static func contrast(_ foreground: Color, on background: Color, in scheme: ColorScheme) -> Double {
		var environment = EnvironmentValues()
		environment.colorScheme = scheme
		func linear(_ value: Double) -> Double {
			value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
		}
		func luminance(_ color: Color, over background: Color.Resolved? = nil) -> Double {
			let resolved = color.resolve(in: environment)
			let alpha = Double(resolved.opacity)
			func channel(_ value: Float, _ under: Float?) -> Double {
				linear(Double(value) * alpha + Double(under ?? 0) * (1 - alpha))
			}
			return 0.2126 * channel(resolved.red, background?.red) + 0.7152 * channel(resolved.green, background?.green)
				+ 0.0722 * channel(resolved.blue, background?.blue)
		}
		let values = [luminance(foreground, over: background.resolve(in: environment)), luminance(background)].sorted()
		return (values[1] + 0.05) / (values[0] + 0.05)
	}

	@Test("the Settings page's Appearance card exposes a working picker")
	func appearancePicker() async throws {
		let (defaults, domain) = try Self.isolatedDefaults()
		defer { defaults.removePersistentDomain(forName: domain) }
		let settings = VaultAppearanceSettings(defaults: defaults)
		let host = NSHostingView(rootView: VaultAppearanceSettingsSection().environment(settings))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 700),
			styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.contentView = host
		window.orderBack(nil)
		defer { window.close() }
		try #require(try await waitUntil {
			host.layoutSubtreeIfNeeded()
			return segmentedControl(in: host) != nil
		})
		let picker = try #require(segmentedControl(in: host))
		#expect(picker.segmentCount == 3)
		for (index, choice) in VaultAppearance.allCases.enumerated() {
			#expect(picker.label(forSegment: index) == choice.title)
		}
		for choice in [VaultAppearance.dark, .light, .system] {
			let index = try #require(VaultAppearance.allCases.firstIndex(of: choice))
			picker.selectedSegment = index
			#expect(picker.sendAction(picker.action, to: picker.target))
			#expect(settings.selection == choice)
			#expect(VaultAppearanceSettings(defaults: defaults).selection == choice)
		}
	}

	static func isolatedDefaults() throws -> (UserDefaults, String) {
		let domain = "dev.lpm.vault.appearance-tests.\(UUID().uuidString)"
		return (try #require(UserDefaults(suiteName: domain)), domain)
	}

	private func makeStore() -> VaultStore {
		VaultStore(keychainService: MockKeychainService(), biometricService: MockBiometricService(),
			apiService: MockAPIService(), authTokenProvider: { _, _ in nil })
	}

	private func segmentedControl(in view: NSView) -> NSSegmentedControl? {
		if let control = view as? NSSegmentedControl { return control }
		for child in view.subviews {
			if let control = segmentedControl(in: child) { return control }
		}
		return nil
	}

}

@Test("unknown CLI approval never advertises automatic access")
func unknownCliApprovalPresentationIsTruthful() {
	let presentation = VaultCliAccessPresentation(access: nil)
	#expect(presentation.help == "CLI approval is unavailable until its policy can be read.")
	#expect(presentation.accessibilityValue == "Unavailable")
}

extension SheetInteractionTests {
	/// Serialized with the other window tests because it changes the app's appearance.
	@Suite("App appearance", .serialized)
	@MainActor
	struct AppAppearanceTests {
		/// SwiftUI's `preferredColorScheme` pins the scene's window to the explicit
		/// choice and does not unpin it for System, so the window kept Light or Dark.
		/// The choice is applied app-wide instead, and windows inherit it.
		@Test("choosing System after Light or Dark follows the system appearance again", arguments: [VaultAppearance.light, .dark])
		func systemAfterExplicitChoice(explicit: VaultAppearance) async throws {
			let app = NSApplication.shared
			let previous = app.appearance
			defer { app.appearance = previous }
			app.appearance = nil
			let system = app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
			let domain = "dev.lpm.vault.app-appearance-tests.\(UUID().uuidString)"
			let defaults = try #require(UserDefaults(suiteName: domain))
			defer { defaults.removePersistentDomain(forName: domain) }
			let settings = VaultAppearanceSettings(defaults: defaults)
			let host = SheetTestHost(AppearanceFixture(settings: settings), size: NSSize(width: 200, height: 100))
			defer { host.window.close() }
			try await host.settle()

			settings.selection = explicit
			try await host.settle()
			#expect(host.window.appearance == nil)
			#expect(host.window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == explicit.nativeAppearance?.name)

			settings.selection = .system
			try await host.settle()
			#expect(host.window.appearance == nil)
			#expect(host.window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == system)
		}
	}
}

private struct AppearanceFixture: View {
	let settings: VaultAppearanceSettings

	var body: some View {
		Color.clear.frame(width: 200, height: 100).vaultAppearance(settings.selection)
	}
}

/// Disabled controls kept showing the pointing hand, as if a click would do something.
@Suite("Pointing hand")
struct VaultPointingHandTests {
	@Test("a control shows the pointing hand only while the pointer is over it and it's enabled, and gives it back once")
	func followsHoverAndEnabled() {
		var state = VaultPointingHandState()
		#expect(state.update(hovering: true, enabled: false) == nil, "A disabled control keeps the arrow")
		#expect(state.update(hovering: false, enabled: false) == nil)
		#expect(state.update(hovering: true, enabled: true) == .push)
		#expect(state.update(hovering: true, enabled: true) == nil, "Hovering again pushes nothing more")
		#expect(state.update(hovering: true, enabled: false) == .pop, "Disabling under the pointer gives the arrow back")
		#expect(state.update(hovering: false, enabled: false) == nil, "Leaving after that pops nothing more")
		#expect(state.update(hovering: true, enabled: true) == .push)
		#expect(state.update(hovering: false, enabled: true) == .pop)
	}
}

@Suite("Value text")
struct VaultValueTextTests {
	@Test("a narrow cell shortens a URL to its scheme and host, never dropping the scheme, and leaves other values as they are")
	func urlOrigin() {
		#expect(VaultValueText.origin(of: "https://api.acme.io/v1/users") == "https://api.acme.io")
		#expect(VaultValueText.origin(of: "postgres+ssl://db.example.com:5432/app?sslmode=require") == "postgres+ssl://db.example.com:5432")
		#expect(VaultValueText.origin(of: "https://api.acme.io?debug=1") == "https://api.acme.io")
		#expect(VaultValueText.origin(of: "http://localhost:3000") == nil, "Nothing after the host to leave out")
		#expect(VaultValueText.origin(of: "https://api.acme.io/") == nil)
		#expect(VaultValueText.origin(of: "k3J9x2Lq8vR4mP7wZ1nB5cT6") == nil)
		#expect(VaultValueText.origin(of: "://nothing-before/x") == nil)
		#expect(VaultValueText.origin(of: "not a url: https://example.com/x") == nil, "Only a value that begins with a scheme is a URL")
	}

}
