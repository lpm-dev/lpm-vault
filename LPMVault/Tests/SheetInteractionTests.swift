import AppKit
import os
import SwiftUI
import Testing

@testable import LPMVault

/// The suite native UI tests belong to. It runs them one at a time, and CI
/// runs it on runners of its own: beside parallel tests, the load starves the
/// waits windows depend on.
enum UITestSuite {
	static let name = "SheetInteractionTests"

	/// Whether the suite is running, and the last of its tests to open a window.
	fileprivate static let running = OSAllocatedUnfairLock<(isRunning: Bool, test: String?)>(initialState: (false, nil))

	/// Prints where the process exits from when it ends while the suite runs,
	/// which otherwise ends the run with an incomplete report and no reason.
	static func reportExitsDuringTests() {
		atexit {
			let state = UITestSuite.running.withLock { $0 }
			guard state.isRunning else { return }
			print("The test process exited during \"\(state.test ?? "the UI suite")\":\n" + Thread.callStackSymbols.joined(separator: "\n"))
			fflush(stdout)
		}
	}

	/// Records an issue when the running test isn't in the suite or a suite nested in it.
	static func require(sourceLocation: SourceLocation = #_sourceLocation) {
		running.withLock { $0.test = Test.current.map { $0.displayName ?? $0.name } }
		guard let test = Test.current, test.id.nameComponents.first != name else { return }
		Issue.record("Native UI tests belong in \(name) or a suite nested in it, which runs them one at a time", sourceLocation: sourceLocation)
	}
}

private func samePixels(_ lhs: CFData, _ rhs: CFData) -> Bool {
	let count = CFDataGetLength(lhs)
	guard count == CFDataGetLength(rhs), let left = CFDataGetBytePtr(lhs), let right = CFDataGetBytePtr(rhs) else { return false }
	return memcmp(left, right, count) == 0
}

@MainActor
enum NativeTestClick {
	static func isMomentaryAction(_ button: NSButton) -> Bool {
		type(of: button) == NSButton.self && (button.cell as? NSButtonCell)?.showsStateBy.isEmpty == true && button.action != nil
	}

	static func send(to button: NSButton) {
		guard button.isEnabled else { return }
		if isMomentaryAction(button), let action = button.action {
			_ = NSApp.sendAction(action, to: button.target, from: button)
		} else {
			// AppKit mouse-down tracking requires a running event loop.
			button.performClick(nil)
		}
	}

	/// The AppKit button drawn at `point` of `window`, which SwiftUI uses for many of its buttons.
	static func button(in window: NSWindow, at point: NSPoint) -> NSButton? {
		guard let content = window.contentView else { return nil }
		// SwiftUI updates hit-testing for newly shown controls on a display pass,
		// which a slow runner may not have made yet.
		content.layoutSubtreeIfNeeded()
		window.displayIfNeeded()
		var hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
		while let view = hit {
			if let button = view as? NSButton { return button }
			hit = view.superview
		}
		return nil
	}

	static func send(to window: NSWindow, at point: NSPoint) throws {
		let content = try #require(window.contentView)
		if let button = button(in: window, at: point) {
			send(to: button)
			return
		}
		let hitPoint = content.superview?.convert(point, from: nil) ?? point
		var hit = content.hitTest(hitPoint)
		let events = try [NSEvent.EventType.leftMouseDown, .leftMouseUp].map { type in
			try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
		}
		// A segmented control tracks the mouse in its mouse-down, reading events
		// until a mouse-up the window server never sends a test, so the segment
		// under the point, found as VoiceOver finds it, is selected and the
		// control's action sent, as a click does.
		hit = content.hitTest(hitPoint)
		while let view = hit {
			if let control = view as? NSSegmentedControl {
				let screenPoint = window.convertPoint(toScreen: point)
				let controlFrame = window.convertToScreen(control.convert(control.bounds, to: nil))
				let segments = AccessibilityTree.elements(in: window)
					.filter { $0.role == .radioButton && controlFrame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
					.sorted { $0.frame.minX < $1.frame.minX }
				try #require(segments.count == control.segmentCount, "Read \(segments.count) of \(control.segmentCount) segments")
				let segment = try #require(segments.firstIndex { $0.frame.contains(screenPoint) }, "No segment at \(point)")
				guard control.isEnabled, control.isEnabled(forSegment: segment) else { return }
				control.selectedSegment = segment
				_ = control.sendAction(control.action, to: control.target)
				return
			}
			hit = view.superview
		}
		for event in events { window.sendEvent(event) }
	}
}

extension NSTextField {
	/// The placeholder as drawn: SwiftUI sets a styled prompt as attributed text only.
	var shownPlaceholder: String? { placeholderAttributedString?.string ?? placeholderString }
}

@MainActor
final class SheetTestHost<V: View> {
	let view: NSView
	let window: NSWindow

	/// `keepsRequestedSize` stops the hosting view from shrinking to the content's minimum size.
	init(_ root: V, size: NSSize, keepsRequestedSize: Bool = false, usesHostingView: Bool = false) {
		UITestSuite.require()
		AccessibilityTree.activate()
		window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.animationBehavior = .none
		if usesHostingView {
			let host = NSHostingView(rootView: root)
			if keepsRequestedSize { host.sizingOptions = [] }
			view = host
			window.contentView = host
		} else {
			let controller = NSHostingController(rootView: root)
			if keepsRequestedSize { controller.sizingOptions = [] }
			view = controller.view
			window.contentViewController = controller
		}
		// The window takes the requested size too: SwiftUI exposes nothing to
		// accessibility from a window with no area.
		window.setContentSize(size)
		view.frame = NSRect(origin: .zero, size: size)
		window.orderBack(nil)
		view.layoutSubtreeIfNeeded()
	}

	/// Lets SwiftUI apply pending updates, for example before asserting that
	/// something did not happen. Each turn runs layout and gives the run loop a
	/// chance to commit a frame. Settling ends once the rendered frame stays the
	/// same for two turns, or after eight turns for animated content.
	func settle() async throws {
		var previous: CFData?
		var unchangedTurns = 0
		for _ in 1...8 {
			view.layoutSubtreeIfNeeded()
			try await Task.sleep(for: .milliseconds(10))
			let frame = try snapshot(view).dataProvider?.data
			if let frame, let previous, samePixels(frame, previous) {
				unchangedTurns += 1
				if unchangedTurns >= 2 { return }
			} else {
				unchangedTurns = 0
			}
			previous = frame
		}
	}

	/// Scrolls the view's first scroll view to its end, as a person scrolls
	/// to the bottom of a page taller than the window. Only what's on screen
	/// is read, as VoiceOver reads it.
	func scrollToEnd() throws {
		view.layoutSubtreeIfNeeded()
		try scrollToEnd(try #require(Self.firstScrollView(in: view), "The view has a scroll view"))
	}

	/// Scrolls the scroll view that shows `label` now to its end, for a
	/// window with several, such as the sidebar's and a page's.
	func scrollToEnd(ofScrollViewShowing label: String) async throws {
		let point = AccessibilityTree.center(of: try await waitForElement(saying: label), in: window)
		let scrollView = try #require(
			Self.scrollViews(in: view).last { $0.convert($0.bounds, to: nil).contains(point) }, "A scroll view shows \(label)")
		try scrollToEnd(scrollView)
	}

	/// Scrolls `targetWindow`'s first scroll view to its end, as a person
	/// scrolls a long menu down to its last rows; a menu showing whole has none.
	func scrollToEnd(in targetWindow: NSWindow) throws {
		let content = try #require(targetWindow.contentView)
		content.layoutSubtreeIfNeeded()
		if let scrollView = Self.firstScrollView(in: content) { try scrollToEnd(scrollView) }
	}

	private func scrollToEnd(_ scrollView: NSScrollView) throws {
		let clip = scrollView.contentView
		let documentHeight = scrollView.documentView?.frame.height ?? 0
		let end = clip.isFlipped ? max(0, documentHeight - clip.bounds.height) : 0
		clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: end))
		scrollView.reflectScrolledClipView(clip)
		view.layoutSubtreeIfNeeded()
	}

	/// Every scroll view in `view`, outer ones before those inside them.
	private static func scrollViews(in view: NSView) -> [NSScrollView] {
		((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollViews(in: $0) }
	}

	private static func firstScrollView(in view: NSView) -> NSScrollView? {
		if let scrollView = view as? NSScrollView { return scrollView }
		for subview in view.subviews {
			if let found = firstScrollView(in: subview) { return found }
		}
		return nil
	}

	/// Returns as soon as `condition` holds, or `false` after `testWaitLimit`.
	@discardableResult
	func waitUntil(_ condition: () throws -> Bool) async throws -> Bool {
		let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
		while true {
			view.layoutSubtreeIfNeeded()
			if try condition() { return true }
			guard ContinuousClock.now < deadline else { return false }
			try await Task.sleep(for: .milliseconds(5))
		}
	}

	/// Like `waitUntil`, but renders a frame before each check: SwiftUI delivers
	/// some event actions, such as a field's Esc, only on a display pass.
	@discardableResult
	func waitUntilRendered(_ condition: () throws -> Bool) async throws -> Bool {
		let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
		while true {
			_ = try snapshot(view)
			if try condition() { return true }
			guard ContinuousClock.now < deadline else { return false }
			try await Task.sleep(for: .milliseconds(10))
		}
	}

	/// What the window says right now, for assertions that text is absent or present.
	/// `footer` limits it to the bottom points of the window.
	func text(in targetWindow: NSWindow? = nil, footer: CGFloat? = nil) async throws -> AccessibleText {
		let window = targetWindow ?? self.window
		let target = try #require(targetWindow?.contentView ?? view)
		target.layoutSubtreeIfNeeded()
		return AccessibilityTree.text(in: target, root: window, area: footer.map { bottomBand(of: target, height: $0) })
	}

	/// Returns as soon as the window says `expected`, or `false` after
	/// `testWaitLimit`. `footer` limits the search to the bottom points of the window.
	/// `exactly` waits for an element saying all of `expected` and nothing
	/// else, such as a section's label, which a longer label holding the same
	/// words can't stand in for.
	func waitForText(_ expected: String, exactly: Bool = false, in targetWindow: NSWindow? = nil, footer: CGFloat? = nil)
		async throws -> Bool
	{
		let window = targetWindow ?? self.window
		let target = try #require(targetWindow?.contentView ?? view)
		let area = footer.map { bottomBand(of: target, height: $0) }
		let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
		while true {
			target.layoutSubtreeIfNeeded()
			let text = AccessibilityTree.text(in: target, root: window, area: area)
			if exactly ? AccessibilityTree.visibleElements(in: window, of: target, area: area).contains(where: {
				$0.says(expected, options: .caseInsensitive)
			}) : text.contains(expected) { return true }
			guard ContinuousClock.now < deadline else {
				print("waitForText did not find \"\(expected)\". The window says:\n\(text)")
				try? attachSnapshot(named: expected, of: target)
				return false
			}
			try await Task.sleep(for: .milliseconds(20))
		}
	}

	/// The context menu of the element saying `name`, as a right-click on it
	/// opens it. `region` narrows where to look, as `click`'s does.
	func contextMenu(of name: String, region: CGRect? = nil) async throws -> NSMenu {
		let element = try await waitForElement(saying: name, region: region)
		let point = AccessibilityTree.center(of: element, in: window)
		let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
			timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
			eventNumber: 0, clickCount: 1, pressure: 1))
		let target = try #require(view.hitTest(view.superview?.convert(point, from: nil) ?? point))
		return try #require(target.menu(for: event) ?? view.menu(for: event), "\(name) has a context menu")
	}

	/// Runs the action named `action` of the element saying `label`, as
	/// VoiceOver's Actions rotor does, such as an item of a More menu that
	/// offers its items as the button's own actions. Returns false when the
	/// element offers no such action now, as when the item is unavailable.
	@discardableResult
	func perform(_ action: String, on label: String) async throws -> Bool {
		try await waitForElement(saying: label).perform(action)
	}

	/// Chooses the item titled `title`, as clicking it does.
	func choose(_ title: String, in menu: NSMenu) throws {
		let index = try #require(menu.items.firstIndex { $0.title == title }, "Missing \(title)")
		menu.performActionForItem(at: index)
	}

	/// Returns as soon as `unexpected` is no longer said, or `false` after `testWaitLimit`.
	func waitForTextToDisappear(_ unexpected: String) async throws -> Bool {
		let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
		while true {
			if try await !text().contains(unexpected) { return true }
			guard ContinuousClock.now < deadline else { return false }
			try await Task.sleep(for: .milliseconds(20))
		}
	}

	/// Clicks the element saying `label` once it appears, within `region` of
	/// the view when given, in normalized coordinates from the bottom-left.
	/// A SwiftUI control that isn't an AppKit button is pressed as VoiceOver presses it.
	/// A workspace's sidebar below its title bar, in normalized coordinates, so a
	/// project's or an environment's row is found apart from the breadcrumb that names it too.
	var sidebarRegion: CGRect {
		CGRect(x: 0, y: 0, width: 0.26, height: 1 - VaultMetrics.titleBar / max(view.bounds.height, 1))
	}

	func click(_ label: String, in targetWindow: NSWindow? = nil, region: CGRect? = nil, caseInsensitive: Bool = false) async throws {
		try await clickLater(label, in: targetWindow, region: region, caseInsensitive: caseInsensitive)()
	}

	/// Clicks `label` once it can be pressed, for a button that a step before
	/// enables: `click` does nothing on a disabled one, as a person's wouldn't.
	func clickOnceEnabled(_ label: String, in targetWindow: NSWindow? = nil) async throws {
		let window = targetWindow ?? self.window
		let target = try #require(window.contentView)
		let isEnabled = try await waitUntil {
			Self.element(saying: label, in: window, of: target, region: nil, options: [])?.isEnabledNow == true
		}
		try #require(isEnabled, "\(label) never became enabled")
		try await click(label, in: targetWindow)
	}

	/// Finds the element as `click` does and returns the click, for a test
	/// whose next step can take the element away.
	func clickLater(_ label: String, in targetWindow: NSWindow? = nil, region: CGRect? = nil, caseInsensitive: Bool = false)
		async throws -> () throws -> Void
	{
		let window = targetWindow ?? self.window
		let target = try #require(window.contentView)
		let options: String.CompareOptions = caseInsensitive ? .caseInsensitive : []
		target.layoutSubtreeIfNeeded()
		window.displayIfNeeded()
		if let button = nativeButton(label, in: target, of: target, options: options) {
			return { NativeTestClick.send(to: button) }
		}
		let element = try await waitForElement(saying: label, in: window, of: target, region: region, options: options)
		let point = AccessibilityTree.center(of: element, in: window)
		return {
			// An AppKit button takes its action directly, as it always has; other
			// SwiftUI controls are pressed, and anything else gets mouse events.
			// A press is never followed by a click, so nothing can act twice.
			if NativeTestClick.button(in: window, at: point) == nil, element.isPressable {
				if element.isEnabledNow { element.press() }
				return
			}
			try NativeTestClick.send(to: window, at: point)
		}
	}

	/// The element saying `label` once it appears: an interactive one before
	/// static text, one saying exactly `label` before one that says more.
	func waitForElement(saying label: String, in targetWindow: NSWindow? = nil, region: CGRect? = nil,
		options: String.CompareOptions = []) async throws -> AccessibilityTree.Element
	{
		let window = targetWindow ?? self.window
		let target = try #require(targetWindow?.contentView ?? view)
		return try await waitForElement(saying: label, in: window, of: target, region: region, options: options)
	}

	private func waitForElement(saying label: String, in window: NSWindow, of target: NSView, region: CGRect?,
		options: String.CompareOptions) async throws -> AccessibilityTree.Element
	{
		let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
		while true {
			target.layoutSubtreeIfNeeded()
			if let element = Self.element(saying: label, in: window, of: target, region: region, options: options) { return element }
			guard ContinuousClock.now < deadline else {
				print("No element says \"\(label)\". The window says:\n\(AccessibilityTree.text(in: target, root: window))")
				try? attachSnapshot(named: label, of: target)
				return try #require(nil as AccessibilityTree.Element?, "Missing \(label)")
			}
			try await Task.sleep(for: .milliseconds(20))
		}
	}

	private static func element(saying label: String, in window: NSWindow, of target: NSView, region: CGRect?,
		options: String.CompareOptions) -> AccessibilityTree.Element?
	{
		let candidates = AccessibilityTree.visibleElements(in: window, of: target).filter { element in
			guard let region else { return true }
			let bounds = AccessibilityTree.normalizedBounds(of: element, in: target)
			return region.contains(CGPoint(x: bounds.midX, y: bounds.midY))
		}
		// An element saying exactly the label wins over one that begins with it,
		// and that over one that says it somewhere; letter case counts first,
		// then not: views draw some labels uppercased.
		for match in AccessibilityTree.Element.Match.allCases {
			for options in [options, options.union(.caseInsensitive)] {
				let matches = candidates.filter { $0.says(label, as: match, options: options) }
				let shortest = { (elements: [AccessibilityTree.Element]) in elements.min { $0.texts.joined().count < $1.texts.joined().count } }
				if let element = shortest(matches.filter(\.isInteractive)) ?? shortest(matches) { return element }
			}
		}
		return nil
	}

	/// An AppKit button titled `label` that's drawn in `content`. Views don't
	/// clip their subviews, so a button is visible only where it overlaps the
	/// window's content.
	private func nativeButton(_ label: String, in view: NSView, of content: NSView, options: String.CompareOptions) -> NSButton? {
		guard !view.isHiddenOrHasHiddenAncestor else { return nil }
		if let button = view as? NSButton, NativeTestClick.isMomentaryAction(button),
			button.title.compare(label, options: options) == .orderedSame,
			button.convert(button.bounds, to: content).intersects(content.bounds)
		{
			return button
		}
		return view.subviews.lazy.compactMap { self.nativeButton(label, in: $0, of: content, options: options) }.first
	}

	func enterKey(_ key: String) throws {
		try enter(key, secure: false)
	}

	/// Types into the plain text field at `index`, counting from the top.
	func enterText(_ text: String, at index: Int) throws {
		try enter(text, secure: false, index: index)
	}

	/// Types into the secure field at `index`, counting from the top.
	func enterValue(_ value: String, at index: Int = 0) throws {
		try enter(value, secure: true, index: index)
	}

	private func enter(_ text: String, secure: Bool, index: Int = 0) throws {
		let fields = textFields(in: view).filter { ($0 is NSSecureTextField) == secure }
		try #require(fields.indices.contains(index), "Missing text field \(index)")
		let field = fields[index]
		window.makeFirstResponder(field)
		let editor = try #require(field.currentEditor() as? NSTextView)
		editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
		field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
		window.makeFirstResponder(nil)
	}

	/// Types into the first plain text field and leaves it focused, as a person typing does.
	func typeInFirstField(_ text: String) throws {
		let field = try #require(textFields(in: view).first { !($0 is NSSecureTextField) }, "Missing text field")
		window.makeFirstResponder(field)
		let editor = try #require(field.currentEditor() as? NSTextView)
		editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
		field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
	}

	/// Sends a key to the field being edited, through this window, which need not be key.
	func pressWhileEditing(_ character: String, code: UInt16, in targetWindow: NSWindow? = nil) throws {
		let window = targetWindow ?? self.window
		try #require(window.firstResponder is NSTextView, "No field is being edited")
		let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
		window.sendEvent(event)
	}

	/// Presses Tab in this window, wherever focus is. AppKit offers AutoFill
	/// when focus arrives from the keyboard, not when it's set programmatically.
	func pressTab() throws {
		let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
		window.sendEvent(event)
	}

	/// The content type of each secure field, in reading order.
	var secureFieldContentTypes: [NSTextContentType?] {
		textFields(in: view).filter { $0 is NSSecureTextField }.map(\.contentType)
	}

	/// Whether a secure field is being edited.
	var isEditingSecureField: Bool {
		(window.firstResponder as? NSText)?.delegate is NSSecureTextField
	}

	/// Whether a window this test didn't open, such as AutoFill suggestions,
	/// appears attached below the secure field at `index` within `duration` after `action`.
	func opensWindowBelow(secureFieldAt index: Int, within duration: Duration = .milliseconds(1500),
		after action: () throws -> Void) async throws -> Bool {
		let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
		try action()
		let field = try field(at: index, secure: true)
		let frame = window.convertToScreen(field.convert(field.bounds, to: nil))
		let deadline = ContinuousClock.now.advanced(by: duration)
		while ContinuousClock.now < deadline {
			if NSApp.windows.contains(where: {
				$0.isVisible && !existing.contains(ObjectIdentifier($0)) && abs($0.frame.maxY - frame.minY) <= 12
					&& $0.frame.minX < frame.maxX && $0.frame.maxX > frame.minX
			}) { return true }
			try await Task.sleep(for: .milliseconds(20))
		}
		return false
	}

	func returnWhileEditing(_ target: String, modifiers: NSEvent.ModifierFlags = .shift) throws {
		let fields = textFields(in: view)
		let field = try #require(target == "key" ? fields.first { !($0 is NSSecureTextField) } : fields.last)
		window.makeFirstResponder(field)
		let editor = try #require(field.currentEditor())
		try #require(window.firstResponder === editor)
		let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
		window.sendEvent(event)
	}

	func key(_ character: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in targetWindow: NSWindow) throws {
		let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: targetWindow.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
		NSApplication.shared.sendEvent(event)
	}

	/// Starts editing the text field at `index` in reading order and presses Esc in it.
	func escapeWhileEditing(fieldAt index: Int, secure: Bool) throws {
		let field = try field(at: index, secure: secure)
		window.makeFirstResponder(field)
		try #require(field.currentEditor() != nil)
		try sendEscape()
	}

	/// Presses Esc in the window, wherever focus is, through the application so
	/// event monitors see it as they would a real key press.
	func sendEscape() throws {
		let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
		NSApplication.shared.sendEvent(event)
	}

	/// Whether the text field at `index` in reading order is being edited.
	func isEditing(fieldAt index: Int, secure: Bool) throws -> Bool {
		// SwiftUI keeps a field editor attached after editing ends, so check who has focus.
		guard let editor = try field(at: index, secure: secure).currentEditor() else { return false }
		return window.firstResponder === editor
	}

	private func field(at index: Int, secure: Bool) throws -> NSTextField {
		let fields = textFields(in: view).filter { ($0 is NSSecureTextField) == secure }
		try #require(fields.indices.contains(index), "Missing text field \(index)")
		return fields[index]
	}

	/// Clicks `offset` points after the trailing edge of the plain text field at `index`.
	func click(afterPlainFieldAt index: Int, offset: CGFloat) throws {
		let field = try field(at: index, secure: false)
		let frame = field.convert(field.bounds, to: nil)
		try NativeTestClick.send(to: window, at: NSPoint(x: frame.maxX + offset, y: frame.midY))
	}

	/// Types into the plain text field showing `placeholder`, replacing its text.
	func enterText(_ text: String, placeholder: String) throws {
		let field = try #require(textFields(in: view).first { $0.shownPlaceholder == placeholder }, "Missing field \(placeholder)")
		window.makeFirstResponder(field)
		let editor = try #require(field.currentEditor() as? NSTextView)
		editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
		field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
		window.makeFirstResponder(nil)
	}

	/// Types into the plain text field showing `placeholder`, in the host's
	/// window or `targetWindow`, such as a popover, and leaves it being edited.
	func typeText(_ text: String, placeholder: String, in targetWindow: NSWindow? = nil) throws {
		let window = targetWindow ?? self.window
		let root = try #require(window.contentView)
		let field = try #require(textFields(in: root).first { $0.shownPlaceholder == placeholder }, "Missing field \(placeholder)")
		window.makeFirstResponder(field)
		let editor = try #require(field.currentEditor() as? NSTextView)
		editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
		field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
	}

	/// Replaces the text of the field being edited with `text`, as more
	/// keystrokes do, without the focus moving, which `typeText` moves back.
	func keepTyping(_ text: String) throws {
		let editor = try #require(window.firstResponder as? NSTextView, "No field is being edited")
		let field = try #require(editor.delegate as? NSTextField, "The editor isn't a field's")
		editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
		field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
	}

	/// Types `text` into the field showing `placeholder` one character at a
	/// time, letting the view update after each, as a person typing does.
	func typeCharacters(_ text: String, placeholder: String) async throws {
		var typed = ""
		for character in text {
			typed.append(character)
			try typeText(typed, placeholder: placeholder)
			try await settle()
		}
	}

	/// Whether a plain text field shows `placeholder`.
	func hasField(placeholder: String) -> Bool {
		textFields(in: view).contains { $0.shownPlaceholder == placeholder }
	}

	/// The text of the field showing `placeholder`.
	func fieldText(placeholder: String) -> String? {
		textFields(in: view).first { $0.shownPlaceholder == placeholder }?.stringValue
	}

	/// Whether the field showing `placeholder` is being edited, in the host's window or `targetWindow`.
	func isEditing(placeholder: String, in targetWindow: NSWindow? = nil) -> Bool {
		let window = targetWindow ?? self.window
		guard let root = window.contentView, let field = textFields(in: root).first(where: { $0.shownPlaceholder == placeholder }),
			let editor = field.currentEditor()
		else { return false }
		return window.firstResponder === editor
	}

	/// The popover showing now, once one is.
	/// The popover showing, once one an earlier choice is closing has gone.
	func popoverWindow() async throws -> NSWindow {
		var found: NSWindow?
		_ = try await waitUntil {
			let showing = NSApp.windows.filter { $0 !== window && $0.isVisible && $0.className.contains("Popover") && !Self.isClosing($0) }
			found = showing.count == 1 ? showing.first : nil
			return found != nil
		}
		return try #require(found, "No popover is showing")
	}

	/// Sends a Command shortcut, such as ⌘Z, through the application, so event
	/// monitors see it as they would a real key press.
	func shortcut(_ character: String, code: UInt16, shift: Bool = false) throws {
		let flags: NSEvent.ModifierFlags = shift ? [.command, .shift] : [.command]
		let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
		NSApplication.shared.sendEvent(event)
	}

	/// Sends a key with no modifiers, such as an arrow, through the
	/// application, so event monitors see it as they would a real key press.
	func press(_ key: Key) throws {
		let flags: NSEvent.ModifierFlags = key == .escape || key == .return ? [] : [.numericPad, .function]
		let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: key.characters, charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: key.rawValue))
		NSApplication.shared.sendEvent(event)
	}

	enum Key: UInt16 {
		case escape = 53
		case up = 126
		case down = 125
		case `return` = 36

		var characters: String {
			switch self {
			case .escape: "\u{1b}"
			case .up: "\u{f700}"
			case .down: "\u{f701}"
			case .return: "\r"
			}
		}
	}

	/// Offers a Command shortcut to the window's key equivalents, as a menu
	/// shortcut or a button's keyboard shortcut sees it; returns whether one took it.
	func keyEquivalent(_ character: String, code: UInt16) throws -> Bool {
		let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
		return window.performKeyEquivalent(with: event)
	}

	func escape() throws -> Bool {
		let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
		return window.performKeyEquivalent(with: event)
	}

	var value: String { textFields(in: view).first { $0 is NSSecureTextField }?.stringValue ?? "" }

	var secureValues: [String] { textFields(in: view).compactMap { ($0 as? NSSecureTextField)?.stringValue } }

	var isKeyFieldEnabled: Bool { textFields(in: view).first { !($0 is NSSecureTextField) }?.isEnabled ?? false }

	/// Icon controls that follow a value field in the key inspector, by the
	/// distance from the field's trailing edge to the control's center.
	enum ValueFieldControl: CGFloat {
		case reveal = 13
		case copy = 39
	}

	/// Clicks an icon control of the secure value field at `index`, counting from
	/// the top, at its distance from the field's trailing edge.
	func click(_ control: ValueFieldControl, ofValueAt index: Int = 0) throws {
		view.layoutSubtreeIfNeeded()
		let fields = textFields(in: view).filter { $0 is NSSecureTextField }
		try #require(fields.indices.contains(index), "Missing value field \(index)")
		let frame = fields[index].convert(fields[index].bounds, to: nil)
		try NativeTestClick.send(to: window, at: NSPoint(x: frame.maxX + control.rawValue, y: frame.midY))
	}

	/// The line saying `label` within `rect` (view coordinates).
	func line(containing label: String, rect: NSRect) async throws -> String {
		let text = AccessibilityTree.text(in: view, root: window, area: rect)
		return try #require(text.lines.first { $0.contains(label) })
	}

	/// A popover that has started to close, which may still be fading out.
	static func isClosing(_ window: NSWindow) -> Bool {
		(window as? VaultPopoverPanel)?.isClosing == true
	}

	func generatorWindow() async throws -> NSWindow {
		let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
		while true {
			if let panel = try await visibleGeneratorWindow() {
				try await settle()
				return panel
			}
			guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
			try await Task.sleep(for: .milliseconds(10))
		}
	}

	func waitForGeneratorDismissal(_ panel: NSWindow) async throws -> Bool {
		try await waitUntil { !panel.isVisible }
	}

	/// The generator's popover, told from a menu's by its heading, leaving out
	/// popovers already closing.
	func visibleGeneratorWindow() async throws -> NSWindow? {
		let candidates = NSApp.windows.filter { $0 !== window && $0.isVisible && !($0.contentView?.bounds.isEmpty ?? true) && !Self.isClosing($0) }
		for candidate in candidates where !window.sheets.contains(candidate) {
			guard let content = candidate.contentView else { continue }
			if AccessibilityTree.text(in: content, root: candidate).contains("Generate value", options: .caseInsensitive) { return candidate }
		}
		return nil
	}

	/// The editable text field showing `placeholder`.
	func textField(placeholder: String) -> NSTextField? {
		textFields(in: view).first { $0.shownPlaceholder == placeholder }
	}

	/// Editable text fields in reading order: top to bottom, then left to right.
	/// Labels inside AppKit controls are text fields too, so they are skipped.
	private func textFields(in view: NSView) -> [NSTextField] {
		collectTextFields(in: view).filter(\.isEditable).sorted { first, second in
			let a = first.convert(first.bounds, to: nil), b = second.convert(second.bounds, to: nil)
			return a.maxY != b.maxY ? a.maxY > b.maxY : a.minX < b.minX
		}
	}

	private func collectTextFields(in view: NSView) -> [NSTextField] {
		if let field = view as? NSTextField { return [field] }
		return view.subviews.flatMap { collectTextFields(in: $0) }
	}

	/// Renders `rect` (view coordinates, whole view by default) at the backing scale.
	/// Renders at 2× whatever the display's scale. Recognition misreads small text
	/// at the 1× scale of CI runners, which have no Retina display.
	func snapshot(_ target: NSView, rect: NSRect? = nil) throws -> CGImage {
		target.layoutSubtreeIfNeeded()
		let area = rect ?? target.bounds
		let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((area.width * 2).rounded(.up)),
			pixelsHigh: Int((area.height * 2).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
			isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
		bitmap.size = area.size
		target.cacheDisplay(in: area, to: bitmap)
		return try #require(bitmap.cgImage)
	}

	/// The colors drawn at `points` of the host's view, from its bottom-left,
	/// as red, green and blue, read from one rendering of it.
	func colors(at points: [NSPoint]) throws -> [(Int, Int, Int)] {
		let image = try snapshot(view)
		let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
			bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
		context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
		let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
		let scale = CGFloat(image.width) / view.bounds.width
		return try points.map { point in
			let row = Int((view.bounds.height - point.y) * scale), column = Int(point.x * scale)
			try #require((0..<image.height).contains(row) && (0..<image.width).contains(column), "\(point) is outside the view")
			let offset = (row * image.width + column) * 4
			return (Int(pixels[offset]), Int(pixels[offset + 1]), Int(pixels[offset + 2]))
		}
	}

	/// Where the element saying `label` is once it appears, in the coordinates of
	/// the host's view or of `targetWindow`'s content, from the bottom-left.
	func labelFrame(_ label: String, region: CGRect? = nil, in targetWindow: NSWindow? = nil) async throws -> CGRect {
		let target = try #require(targetWindow?.contentView ?? view)
		let element = try await waitForElement(saying: label, in: targetWindow, region: region)
		let box = AccessibilityTree.normalizedBounds(of: element, in: target)
		return CGRect(x: box.minX * target.bounds.width, y: box.minY * target.bounds.height,
			width: box.width * target.bounds.width, height: box.height * target.bounds.height)
	}

	/// Moves the pointer to `point` of the host's view, from its bottom-left,
	/// as the view's tracking areas report it, which SwiftUI's hover follows.
	/// A mouse-moved event alone doesn't reach a hover a test window has.
	func hover(at point: NSPoint) throws {
		let local = view.isFlipped ? NSPoint(x: point.x, y: view.bounds.height - point.y) : point
		let location = view.convert(local, to: nil)
		let now = ProcessInfo.processInfo.systemUptime
		for area in view.trackingAreas where area.rect.contains(local) {
			let enter = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: location, modifierFlags: [], timestamp: now,
				windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: unsafeBitCast(area, to: Int.self), userData: nil))
			view.mouseEntered(with: enter)
		}
		let move = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [], timestamp: now,
			windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
		view.mouseMoved(with: move)
	}

	/// Clicks the sidebar row of an environment, such as ".env", found by its
	/// name, and returns the clicked point in window coordinates.
	@discardableResult
	func clickSidebarEnvironment(_ displayName: String) async throws -> NSPoint {
		let region = CGRect(x: 0, y: 0, width: min(1, (VaultMetrics.sidebar + 20) / view.bounds.width), height: 1)
		let element = try await waitForElement(saying: displayName, region: region)
		let point = AccessibilityTree.center(of: element, in: window)
		try NativeTestClick.send(to: window, at: point)
		return point
	}

	func rowIsHighlighted(inset: CGFloat, rowMidY: CGFloat) throws -> Bool {
		let image = try snapshot(view)
		let context = try #require(CGContext(data: nil, width: image.width, height: image.height,
			bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
		context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
		let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
		let scale = CGFloat(image.width) / view.bounds.width
		let row = Int((view.bounds.height - rowMidY) * scale)
		let inside = (row * image.width + Int(inset * scale)) * 4
		let outside = (row * image.width + Int(3 * scale)) * 4
		let difference = (0..<3).reduce(0) { $0 + abs(Int(pixels[inside + $1]) - Int(pixels[outside + $1])) }
		return difference > 24
	}

	/// The bottom `height` points of `target`, in its own coordinates.
	private func bottomBand(of target: NSView, height: CGFloat) -> NSRect {
		NSRect(x: 0, y: target.isFlipped ? target.bounds.height - height : 0, width: target.bounds.width, height: height)
	}
}

/// Notes that the UI suite is running, for an exit during it to be reported.
struct RunningUITest: SuiteTrait, TestScoping {
	func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
		UITestSuite.running.withLock { $0.isRunning = true }
		defer { UITestSuite.running.withLock { $0 = (false, nil) } }
		try await function()
	}
}

extension Trait where Self == RunningUITest {
	static var notesRunningTest: Self { RunningUITest() }
}

@Suite("Sheet interaction regressions", .serialized, .notesRunningTest)
@MainActor
struct SheetInteractionTests {
	private func makeStore(path: String = "", environments: [String: [String: String]] = ["default": [:]], preferences: UserDefaults = .standard) -> (VaultStore, MockKeychainService) {
		let keychain = MockKeychainService()
		keychain.envStorage["sheet-regression"] = (name: "Sheet regression", path: path, environments: environments)
		let store = VaultStore(keychainService: keychain, biometricService: MockBiometricService(), apiService: MockAPIService(), preferences: preferences)
		store.selectedProjectId = "sheet-regression"
		store.projects = [VaultProject(id: "sheet-regression", name: "Sheet regression", path: path, environments: environments)]
		store.isUnlocked = true
		return (store, keychain)
	}

	private func stored(_ keychain: MockKeychainService, _ environment: String, _ key: String) -> String? {
		keychain.envStorage["sheet-regression"]?.environments[environment]?[key]
	}

	@Test("foreground activation and Refresh reload secrets changed by the CLI", arguments: ["foreground", "button"])
	func foregroundReloadsCLIChanges(trigger: String) async throws {
		let (store, keychain) = makeStore(environments: ["default": ["TOKEN": "old"]])
		let host = SheetTestHost(ContentView(store: store).environment(UpdateChecker())
			.environment(VaultAppearanceSettings(defaults: UserDefaults(suiteName: "refresh-regression")!)),
			size: NSSize(width: 1100, height: 700), keepsRequestedSize: true)
		defer { host.window.close() }
		try await host.settle()
		keychain.envStorage["sheet-regression"]?.environments["default"]?["TOKEN"] = "cli-new"
		if trigger == "foreground" {
			NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
		} else {
			try await host.click("Refresh")
		}
		#expect(try await host.waitUntil { store.selectedProject?.value(for: "TOKEN", in: "default") == "cli-new" })
	}

	@Test("the lock screen's encryption note sits centered just under Unlock, on the card with it", arguments: [NSSize(width: 1040, height: 640), NSSize(width: 1400, height: 900)], [ColorScheme.light, .dark])
	func lockScreenNote(size: NSSize, scheme: ColorScheme) async throws {
		let (store, _) = makeStore()
		store.lock()
		let host = SheetTestHost(ContentView(store: store).environment(\.colorScheme, scheme), size: size, keepsRequestedSize: true)
		defer { host.window.close() }
		try await host.settle()
		#expect(host.view.bounds.size == size)
		let note = try await host.drawnFrame(saying: "Saved values stay encrypted in this Mac’s Keychain.")
		let button = try await host.drawnFrame(saying: "Unlock")
		#expect(abs(note.midX - host.view.bounds.width / 2) < 3, "The note is centered: \(note)")
		#expect(note.maxY < button.minY && button.minY - note.maxY < 60, "The note sits just under Unlock: \(note) \(button)")
		let center = host.view.bounds.insetBy(dx: host.view.bounds.width * 0.25, dy: host.view.bounds.height * 0.25)
		let unlock = try await host.line(containing: "Unlock", rect: center)
		#expect(unlock.range(of: #"Unlock\W+⌘L"#, options: .regularExpression) != nil, "The Unlock button says \(unlock)")
	}

	@Test("cancel is unavailable while an add transaction is committing")
	func cancelUnavailableDuringCommit() async throws {
		let (store, keychain) = makeStore()
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "COMMITTING"), size: NSSize(width: 560, height: 520))
		defer { host.window.close() }
		let entered = DispatchSemaphore(value: 0)
		let release = DispatchSemaphore(value: 0)
		keychain.beforeKeychainTransaction = { entered.signal(); release.wait() }
		defer { release.signal() }
		try await host.settle()
		try await host.click("Add to")
		let didEnter = await withCheckedContinuation { continuation in
			DispatchQueue.global().async { continuation.resume(returning: entered.wait(timeout: .now() + testWaitSeconds) == .success) }
		}
		try #require(didEnter)
		try await host.settle()
		try await host.click("Cancel")
		try await host.settle()
		#expect(try host.escape() == false)
		#expect(host.isKeyFieldEnabled == false)
		release.signal()
		try await host.waitUntil { stored(keychain, "default", "COMMITTING") == "" }
		#expect(stored(keychain, "default", "COMMITTING") == "")
	}

	@Test("privacy changes clear a draft even while a transaction is committing", arguments: [false, true])
	func privacyClearsCommittingDraft(changeProject: Bool) async throws {
		let (store, keychain) = makeStore()
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "PRIVATE"), size: NSSize(width: 560, height: 520))
		defer { host.window.close() }
		try await host.settle()
		try host.enterValue("synthetic-value")
		try await host.waitUntil { host.value == "synthetic-value" }
		try #require(host.value == "synthetic-value")
		let entered = DispatchSemaphore(value: 0)
		let release = DispatchSemaphore(value: 0)
		keychain.beforeKeychainTransaction = { entered.signal(); release.wait() }
		defer { release.signal() }
		try await host.click("Add to")
		let didEnter = await withCheckedContinuation { continuation in
			DispatchQueue.global().async { continuation.resume(returning: entered.wait(timeout: .now() + testWaitSeconds) == .success) }
		}
		try #require(didEnter)
		if changeProject { store.selectedProjectId = nil } else { store.lock() }
		try await host.waitUntil { host.value.isEmpty }
		#expect(host.value.isEmpty)
		release.signal()
		try await host.settle()
		#expect(host.value.isEmpty)
	}

	@Test("choosing a folder preserves its existing vault link until replacement is requested")
	func chosenFolderRequiresReplacement() async throws {
		let domain = "lpm-sheet-test-" + UUID().uuidString
		let defaults = try #require(UserDefaults(suiteName: domain))
		defer { defaults.removePersistentDomain(forName: domain) }
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let config = folder.appendingPathComponent("lpm.json")
		let original = Data(#"{"vault":"other-vault","custom":true}"#.utf8)
		try original.write(to: config)
		let (store, _) = makeStore(preferences: defaults)
		let host = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression", folderPicker: { folder }), size: NSSize(width: 600, height: 560))
		defer { host.window.close() }
		try await host.settle()
		try await host.click("Write File")
		try await host.click("Choose Folder")
		#expect(try await host.waitForText("Replace Vault ID"))
		try await host.settle()
		#expect(try Data(contentsOf: config) == original)
		let project = try #require(store.projects.first { $0.id == "sheet-regression" })
		#expect(store.projectFolder(for: project) == "", "Another vault's folder isn't the project's until lpm.json links it")
		try await host.click("Replace Vault ID")
		#expect(try await host.waitUntil { store.projectFolder(for: project) == ProjectCLILink.resolvedFolder(folder.path) })
		#expect(ProjectCLILink.status(vaultId: "sheet-regression", folder: folder.path) == .linked)
	}

	@Test("a folder another project uses, whose lpm.json names none, isn't taken: the sheet names that project and offers to open it, and a free folder is taken")
	func chosenFolderAnotherProjectUses() async throws {
		let domain = "lpm-sheet-test-" + UUID().uuidString
		let defaults = try #require(UserDefaults(suiteName: domain))
		defer { defaults.removePersistentDomain(forName: domain) }
		let shared = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		let free = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		for folder in [shared, free] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
		defer { for folder in [shared, free] { try? FileManager.default.removeItem(at: folder) } }
		let original = Data(#"{"envSchema":{"vars":{"DATABASE_URL":{"required":true}}}}"#.utf8)
		try original.write(to: shared.appendingPathComponent("lpm.json"))
		let (store, _) = makeStore(path: "/nonexistent/\(UUID().uuidString)", preferences: defaults)
		store.projects.append(VaultProject(id: "n2proj", name: "n2proj", path: "/nonexistent/n2/proj", environments: ["default": [:]]))
		ProjectCLILink.rememberFolder(shared.path, vaultId: "n2proj", defaults: defaults)
		let picked = OSAllocatedUnfairLock(initialState: shared)
		let host = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression", folderPicker: { picked.withLock { $0 } }),
			size: NSSize(width: 600, height: 600))
		defer { host.window.close() }
		try await host.settle()
		try await host.click("Choose Folder…")
		#expect(try await host.waitForText("n2proj uses \(shared.lastPathComponent), and a folder’s lpm.json links one project. Choose another folder, or open n2proj."))
		#expect(try await host.waitForText("No project folder on this Mac yet"), "The folder isn't this project's")
		let project = try #require(store.projects.first { $0.id == "sheet-regression" })
		#expect(store.projectFolder(for: project) != shared.path)
		#expect(try Data(contentsOf: shared.appendingPathComponent("lpm.json")) == original)

		picked.withLock { $0 = free }
		try await host.click("Choose Folder…")
		#expect(try await host.waitUntil { store.projectFolder(for: project) == ProjectCLILink.resolvedFolder(free.path) }, "At its real path, as the CLI keeps it")
		#expect(try await host.waitForTextToDisappear("lpm.json links one project"))
	}

	@Test("a project whose folder another project uses, with an lpm.json that links none, can't write lpm.json there, and the sheet says why")
	func sharedCurrentFolderIsNotWritten() async throws {
		let domain = "lpm-sheet-test-" + UUID().uuidString
		let defaults = try #require(UserDefaults(suiteName: domain))
		defer { defaults.removePersistentDomain(forName: domain) }
		let shared = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: shared) }
		let (store, _) = makeStore(path: shared.path, preferences: defaults)
		store.projects.append(VaultProject(id: "n2proj", name: "n2proj", path: "/nonexistent/n2/proj", environments: ["default": [:]]))
		ProjectCLILink.rememberFolder(shared.path, vaultId: "n2proj", defaults: defaults)
		let host = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression"), size: NSSize(width: 600, height: 600))
		defer { host.window.close() }
		try await host.settle()
		try await host.click("Write File")
		#expect(try await host.waitForText("n2proj uses \(shared.lastPathComponent), and a folder’s lpm.json links one project."))
		#expect(try await !host.waitForElement(saying: "Write lpm.json").isEnabledNow)
		#expect(await store.linkProjectFolder(vaultId: "sheet-regression", folder: shared.path) != nil, "The store refuses it too")
		#expect(!FileManager.default.fileExists(atPath: shared.appendingPathComponent("lpm.json").path), "Nothing was written")
	}

	@Test("a folder that links another vault on this Mac names it and offers to open it", arguments: [true, false])
	func chosenFolderLinkingAnotherVault(onThisMac: Bool) async throws {
		let domain = "lpm-sheet-test-" + UUID().uuidString
		let defaults = try #require(UserDefaults(suiteName: domain))
		defer { defaults.removePersistentDomain(forName: domain) }
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let config = folder.appendingPathComponent("lpm.json")
		let original = Data(#"{"vault":"billing-vault","custom":true}"#.utf8)
		try original.write(to: config)
		let (store, _) = makeStore(preferences: defaults)
		if onThisMac {
			store.projects.append(VaultProject(id: "billing-vault", name: "Billing API", path: "", environments: ["default": [:]]))
		}
		let host = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression", folderPicker: { folder }), size: NSSize(width: 600, height: 560))
		defer { host.window.close() }
		try await host.settle()
		try await host.click("Write File")
		try await host.click("Choose Folder")
		#expect(try await host.waitForText("Replace Vault ID"))
		if onThisMac {
			#expect(try await host.text().contains("lpm.json links Billing API"))
			try await host.click("Open Billing API")
			#expect(try await host.waitUntil { store.selectedProjectId == "billing-vault" })
		} else {
			#expect(try await host.text().contains("which is not on this Mac"))
			#expect(try await !host.text().contains("Open "))
		}
		#expect(try Data(contentsOf: config) == original)
	}

	@Test("choosing a folder inside a project links the project, as the LPM CLI acts on it")
	func chosenSubfolderLinksItsProject() async throws {
		let domain = "lpm-sheet-test-" + UUID().uuidString
		let defaults = try #require(UserDefaults(suiteName: domain))
		defer { defaults.removePersistentDomain(forName: domain) }
		let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		let source = project.appendingPathComponent("src")
		try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: project) }
		try Data("{}".utf8).write(to: project.appendingPathComponent("package.json"))
		let (store, _) = makeStore(preferences: defaults)
		let host = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression", folderPicker: { source }), size: NSSize(width: 600, height: 560))
		defer { host.window.close() }
		try await host.settle()
		try await host.click("Write File")
		try await host.click("Choose Folder")
		#expect(try await host.waitForText("Using the project folder around src, as the LPM CLI does."))
		// The "Write File" segment also says Write until the folder's status loads.
		try #require(try await host.waitForText("Write lpm.json"))
		try await host.click("Write lpm.json")
		try #require(try await host.waitForText("Linked in lpm.json"))
		#expect(FileManager.default.fileExists(atPath: project.appendingPathComponent("lpm.json").path))
		#expect(!FileManager.default.fileExists(atPath: source.appendingPathComponent("lpm.json").path))
	}

	/// A checkout whose lpm.json links the project, apart from the folder the
	/// project records, which the CLI would link on its own.
	private func checkoutOfAProjectWithValues(defaults: UserDefaults) throws -> (store: VaultStore, keychain: MockKeychainService, checkout: URL, cleanup: () -> Void) {
		let recorded = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		let checkout = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		for folder in [recorded, checkout] {
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		}
		try Data(#"{"vault":"sheet-regression"}"#.utf8).write(to: checkout.appendingPathComponent("lpm.json"))
		let (store, keychain) = makeStore(path: recorded.path, preferences: defaults)
		ProjectCLILink.rememberFolder(checkout.path, vaultId: "sheet-regression", defaults: defaults)
		return (store, keychain, checkout, {
			for folder in [recorded, checkout] { try? FileManager.default.removeItem(at: folder) }
		})
	}

	@Test("a checkout this Mac hasn't linked offers to link it, and says why a link failed")
	func checkoutNotLinkedOnThisMac() async throws {
		let domain = "lpm-sheet-test-" + UUID().uuidString
		let defaults = try #require(UserDefaults(suiteName: domain))
		defer { defaults.removePersistentDomain(forName: domain) }
		let (store, keychain, checkout, cleanup) = try checkoutOfAProjectWithValues(defaults: defaults)
		defer { cleanup() }
		let host = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression"), size: NSSize(width: 600, height: 640))
		defer { host.window.close() }
		try await host.settle()
		try #require(try await host.waitForText("Not linked on this Mac yet"))

		keychain.failFolderLinks = true
		try await host.click("Link Folder")
		#expect(try await host.waitForText("Try again, or run lpm env link in the folder."))
		keychain.failFolderLinks = false
		try await host.click("Link Folder")

		#expect(try await host.waitForText("Linked in lpm.json"))
		#expect(try keychain.cliFolderLinks.record(vaultId: "sheet-regression")?
			.contains(CLIFolderLinks.realPath(checkout.path)) == true)
	}

	@Test("a link this Mac can't check isn't shown as linked")
	func uncheckedLinkIsNotShownLinked() async throws {
		let domain = "lpm-sheet-test-" + UUID().uuidString
		let defaults = try #require(UserDefaults(suiteName: domain))
		defer { defaults.removePersistentDomain(forName: domain) }
		let (store, keychain, _, cleanup) = try checkoutOfAProjectWithValues(defaults: defaults)
		defer { cleanup() }
		keychain.failFolderLinks = true
		let host = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression"), size: NSSize(width: 600, height: 640))
		defer { host.window.close() }
		try await host.settle()

		try #require(try await host.waitForText("Couldn’t check this Mac’s link"))
		#expect(try await !host.text().contains("Linked in lpm.json"))
	}

	@Test("the folder whose .lpm is the LPM home can't be chosen")
	func homeFolderIsRefused() async throws {
		let domain = "lpm-sheet-test-" + UUID().uuidString
		let defaults = try #require(UserDefaults(suiteName: domain))
		defer { defaults.removePersistentDomain(forName: domain) }
		let user = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: user) }
		let (store, _) = makeStore(preferences: defaults)
		store.lpmHome = LPMHome(defaultIn: user)
		let host = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression", folderPicker: { user }), size: NSSize(width: 600, height: 560))
		defer { host.window.close() }
		try await host.settle()
		try await host.click("Write File")
		try await host.click("Choose Folder")
		#expect(try await host.waitForText("so it can’t hold a project"))
		#expect(try await !host.text().contains("Write lpm.json"))
		#expect(ProjectCLILink.folder(vaultId: "sheet-regression", projectPath: "", defaults: defaults) != user.path)
		#expect(try FileManager.default.contentsOfDirectory(atPath: user.path).isEmpty)
	}

	@Test("choosing another LPM home in Settings offers to move the current home's data there, then relaunches")
	func lpmHomeMoveFromSettings() async throws {
		let domain = "lpm-sheet-test-" + UUID().uuidString
		let defaults = try #require(UserDefaults(suiteName: domain))
		defer { defaults.removePersistentDomain(forName: domain) }
		let user = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: user) }
		let (store, _) = makeStore(preferences: defaults)
		store.lpmHome = LPMHome(defaultIn: user)
		let keychain = MemoryLPMHomeKeychain()
		keychain.store("{}", service: "dev.lpm.vault", account: VaultKeychainRecordContract.projectMetadataPrefix + "vault-a")
		keychain.store("token", service: "lpm-cli", account: "auth-token:abc")
		store.lpmHomeMove = { _ in LPMHomeMove(shared: keychain, app: keychain) }
		let placed = PoolObservation()
		store.lpmHomeResolver = { url, userHome in
			placed.record()
			return LPMHome.at(url, userHome: userHome)
		}
		var relaunched = false
		store.relaunch = { relaunched = true }
		let chosen = user.appendingPathComponent("tools/lpm", isDirectory: true)
		let host = SheetTestHost(VaultLPMHomeSettingsSection(store: store, folderPicker: { chosen }), size: NSSize(width: 600, height: 200))
		defer { host.window.close() }
		try await host.settle()
		#expect(try await host.waitForText("(default)"))

		try await host.click("Choose Folder…")
		#expect(try await host.waitUntil { host.window.sheets.first != nil })
		let sheet = try #require(host.window.sheets.first)
		#expect(try await host.waitForText("moves 1 env project and a login from", in: sheet))
		try await host.click("Move and Relaunch", in: sheet)

		#expect(try await host.waitUntil { relaunched })
		#expect(placed.stayedOffMainAndPool, "The chosen folder is placed off the main thread")
		let target = try #require(LPMHome.at(chosen, userHome: user))
		#expect(keychain.services == [target.service("dev.lpm.vault"), target.service("lpm-cli")].sorted())
		#expect(defaults.string(forKey: LPMHome.preferenceKey) == target.url.path)
	}

	@Test("the connect sheet names LPM CLI after checking its link status")
	func connectProductNames() async throws {
		let (store, _) = makeStore()
		let host = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression"), size: NSSize(width: 600, height: 560))
		defer { host.window.close() }
		#expect(try await host.waitForText("Install LPM CLI"))
		#expect(try await host.text().contains("Connect to the LPM CLI"))
	}

	@Test("a chosen local folder remains associated when the connect sheet is reopened")
	func chosenFolderSurvivesReopening() async throws {
		let domain = "lpm-sheet-test-" + UUID().uuidString
		let defaults = try #require(UserDefaults(suiteName: domain))
		defer { defaults.removePersistentDomain(forName: domain) }
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let (store, _) = makeStore(preferences: defaults)
		let first = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression", folderPicker: { folder }), size: NSSize(width: 600, height: 560))
		try await first.settle()
		try await first.click("Write File")
		try await first.click("Choose Folder")
		try #require(try await first.waitForText("Write lpm.json"))
		try await first.click("Write lpm.json")
		try #require(try await first.waitForText("Linked in lpm.json"))
		first.window.close()
		let second = SheetTestHost(ConnectCLISheet(store: store, projectId: "sheet-regression"), size: NSSize(width: 600, height: 560))
		defer { second.window.close() }
		#expect(try await second.waitForText("Linked in lpm.json"))
	}

	@Test("adding and keeping open preserves the success confirmation through UI updates")
	func keepOpenConfirmation() async throws {
		let (store, keychain) = makeStore()
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "TOKEN"), size: NSSize(width: 560, height: 520))
		defer { host.window.close() }
		try await host.settle()
		try host.returnWhileEditing("key")
		try await host.waitUntil { stored(keychain, "default", "TOKEN") == "" }
		#expect(stored(keychain, "default", "TOKEN") == "")
		#expect(try await host.waitForText("Added TOKEN", footer: 80))
		try host.enterKey("NEXT")
		try await host.settle()
		#expect(try await !host.text().contains("Added TOKEN"))
	}

	@Test("a key just added closes the sheet as it was submitted, never saying the key it added already exists")
	func addedKeyClosesAsSubmitted() async throws {
		let (store, keychain) = makeStore()
		// The host keeps the sheet showing after it asks to close, as each frame of its closing animation does.
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "DATABASE_URL"),
			size: NSSize(width: 560, height: 520))
		defer { host.window.close() }
		try await host.settle()
		try host.enterValue("postgres://fixture")
		try await host.waitUntil { host.value == "postgres://fixture" }
		try await host.click("Add to")
		try await host.waitUntil { store.projects.first?.environments["default"]?["DATABASE_URL"] == "postgres://fixture" }
		#expect(stored(keychain, "default", "DATABASE_URL") == "postgres://fixture")
		try await host.settle()
		#expect(try await !host.text().contains("Already exists"), "The key it just added isn't a conflict")
		#expect(host.value == "postgres://fixture", "The value stays as it was added while the sheet closes")
		let writes = OSAllocatedUnfairLock(initialState: 0)
		keychain.beforeKeychainTransaction = { writes.withLock { $0 += 1 } }
		try host.returnWhileEditing("secure value", modifiers: [])
		// Nothing says a second add didn't start, so the check waits as long as one would take to reach the Keychain.
		try await quietPeriod()
		#expect(writes.withLock { $0 } == 0, "Return while it closes doesn't add the key again")
		#expect(try await !host.text().contains("already exists"), "nor try to, which the key it added would refuse")
	}

	@Test("Cancel or Close discards a typed value at once, even one that's revealed, as the sheet closes", arguments: ["Cancel", "Close"])
	func discardedValueClearsAtOnce(control: String) async throws {
		let (store, keychain) = makeStore()
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "TOKEN", initialValueRevealed: true),
			size: NSSize(width: 560, height: 520))
		defer { host.window.close() }
		try await host.settle()
		let field = "Paste a value or generate one"
		try host.enterText("sk_discarded", placeholder: field)
		try await host.waitUntil { host.fieldText(placeholder: field) == "sk_discarded" }
		try await host.click(control)
		#expect(try await host.waitUntil { host.fieldText(placeholder: field) == "" }, "A value the person discards doesn't stay on screen")
		#expect(stored(keychain, "default", "TOKEN") == nil)
	}

	@Test("a typed value's hidden characters are said in words, a fix is the person's choice, and the value still adds as given")
	func addVariableHiddenCharacters() async throws {
		let (store, keychain) = makeStore()
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "TOKEN"), size: NSSize(width: 560, height: 640))
		defer { host.window.close() }
		try await host.settle()
		try host.enterValue("sk_\u{200B}fixture ")
		#expect(try await host.waitForText("Warning: the value has hidden characters: zero width space at character 4; space at the end."))
		for control in ["Remove hidden characters", "Trim the ends"] {
			#expect(try await host.waitForElement(saying: control).isEnabled, "\(control) is offered")
		}
		#expect(try await !host.text().contains("fixture"), "A hidden value stays out of the warning")
		try await host.click("Remove hidden characters")
		#expect(try await host.waitUntil { host.value == "sk_fixture " })
		#expect(try await host.waitForText("Warning: the value has hidden characters: space at the end."))
		try host.returnWhileEditing("secure value", modifiers: [])
		#expect(try await host.waitUntil { stored(keychain, "default", "TOKEN") == "sk_fixture " }, "Hidden characters never stop an add")
	}

	@Test("a typed value changed to characters Swift calls equal names the characters it holds now")
	func addVariableCanonicallyEqualValue() async throws {
		let (store, keychain) = makeStore()
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "TOKEN"), size: NSSize(width: 560, height: 640))
		defer { host.window.close() }
		try await host.settle()
		try host.enterValue("a\u{2000}b")
		#expect(try await host.waitForText("Warning: the value has hidden characters: en quad at character 2."))
		try host.enterValue("a\u{2002}b")
		#expect(try await host.waitForText("Warning: the value has hidden characters: en space at character 2."))
		try host.returnWhileEditing("secure value", modifiers: [])
		#expect(try await host.waitUntil { stored(keychain, "default", "TOKEN").map(ExactText.init) == ExactText("a\u{2002}b") },
			"the value is added with the characters typed last")
	}

	@Test("a pasted value keeps its line breaks, as a private key's must")
	func addVariableMultilineValue() async throws {
		let (store, keychain) = makeStore()
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "TOKEN"), size: NSSize(width: 560, height: 640))
		defer { host.window.close() }
		try await host.settle()
		let value = "-----BEGIN PRIVATE KEY-----\r\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n\n-----END PRIVATE KEY-----"
		try host.enterValue(value)
		try host.returnWhileEditing("secure value", modifiers: [])
		#expect(try await host.waitUntil { stored(keychain, "default", "TOKEN").map(ExactText.init) == ExactText(value) })
	}

	@Test("a revealed value shows where its hidden characters are, and VoiceOver hears that it's shown, not the value")
	func addVariableHiddenCharacterPreview() async throws {
		let (store, _) = makeStore()
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "TOKEN", initialValueRevealed: true), size: NSSize(width: 560, height: 640))
		defer { host.window.close() }
		try await host.settle()
		try host.enterText("ab\u{2066}cd", at: 1)
		#expect(try await host.waitForText("Warning: the value has hidden characters: left-to-right isolate at character 3."))
		#expect(try await host.waitForText("The value with its hidden characters shown, revealed visually"))
		#expect(try await host.waitForElement(saying: "Remove hidden characters").isEnabled)
		#expect(try await !host.text().contains("Trim the ends"), "Only the fixes that change the value are offered")
	}

	@Test("Shift Return keeps the sheet open from every focused field", arguments: ["key", "secure value", "revealed value"], [false, true])
	func focusedKeepOpen(target: String, capsLock: Bool) async throws {
		let (store, keychain) = makeStore()
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "FOCUSED", initialValueRevealed: target == "revealed value"), size: NSSize(width: 560, height: 520))
		defer { host.window.close() }
		try await host.settle()
		try host.returnWhileEditing(target, modifiers: capsLock ? [.shift, .capsLock] : .shift)
		#expect(try await host.waitForText("Added FOCUSED", footer: 80))
		#expect(stored(keychain, "default", "FOCUSED") != nil)
	}

	@Test("ordinary Return advances from the key and submits from the value")
	func ordinaryReturnPreservesFieldActions() async throws {
		let (store, keychain) = makeStore()
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: "ORDINARY"), size: NSSize(width: 560, height: 520))
		defer { host.window.close() }
		try await host.settle()
		try host.returnWhileEditing("key", modifiers: [])
		try await host.settle()
		#expect(stored(keychain, "default", "ORDINARY") == nil)
		try host.returnWhileEditing("secure value", modifiers: [])
		try await host.waitUntil { stored(keychain, "default", "ORDINARY") == "" }
		#expect(stored(keychain, "default", "ORDINARY") == "")
		try await host.settle()
		#expect(try await !host.text().contains("Added ORDINARY"))
	}

	@Test("Shift Return keeps a presented sheet open after focus leaves a text field", arguments: ["generator", "tab"], [false, true])
	func keepOpenAfterControlFocus(transition: String, capsLock: Bool) async throws {
		let (store, keychain) = makeStore()
		let host = SheetTestHost(AddVariablePresentedFixture(store: store), size: NSSize(width: 800, height: 650))
		defer {
			for sheet in host.window.sheets { host.window.endSheet(sheet); sheet.orderOut(nil) }
			host.window.close()
		}
		try await host.waitUntil { host.window.sheets.first != nil }
		let sheet = try #require(host.window.sheets.first)
		try await focusControl(transition, in: sheet, host: host)
		try host.key("\r", code: 36, modifiers: capsLock ? [.shift, .capsLock] : .shift, in: sheet)
		#expect(try await host.waitForText("Added CONTROL", in: sheet, footer: 80))
		#expect(stored(keychain, "default", "CONTROL") == "")
		#expect(host.window.sheets.count == 1)
	}

	@Test("many environments keep the variable fields and actions inside a bounded sheet")
	func manyEnvironmentsFit() async throws {
		let environments = Dictionary(uniqueKeysWithValues: (0..<90).map { (String(format: "env%03d", $0), [String: String]()) })
		let (store, _) = makeStore(environments: environments)
		let host = SheetTestHost(AddVariableSheet(store: store, projectId: "sheet-regression", environment: "env000"), size: NSSize(width: 560, height: 640))
		defer { host.window.close() }
		#expect(host.view.fittingSize.height <= 640)
		let rendered = try await host.text()
		#expect(rendered.contains("New Key"))
		#expect(rendered.contains("Cancel"))
	}

	@Test("ordinary Return closes the presented sheet after returning focus from controls", arguments: ["generator", "tab"], [0, 1, 2, 3])
	func ordinaryReturnAfterControlFocus(transition: String, sample: Int) async throws {
		let (store, keychain) = makeStore()
		let key = "CONTROL_\(sample)"
		let host = SheetTestHost(AddVariablePresentedFixture(store: store, key: key), size: NSSize(width: 800, height: 650))
		defer {
			for sheet in host.window.sheets { host.window.endSheet(sheet); sheet.orderOut(nil) }
			host.window.close()
		}
		try await host.waitUntil { host.window.sheets.first != nil }
		let sheet = try #require(host.window.sheets.first)
		try await focusControl(transition, in: sheet, host: host)
		// A focused button can suppress AppKit's default Return action.
		try #require(sheet.makeFirstResponder(nil))
		try #require(sheet.firstResponder === sheet)
		try host.key("\r", code: 36, in: sheet)
		try await host.waitUntil { host.window.sheets.isEmpty }
		#expect(stored(keychain, "default", key) == "")
		#expect(keychain.updateEnvironmentsCallCount == 1)
		#expect(host.window.sheets.isEmpty)
	}

	/// Moves focus off the sheet's text fields: through the generator popover, or by tabbing to a control.
	private func focusControl(_ transition: String, in sheet: NSWindow, host: SheetTestHost<AddVariablePresentedFixture>) async throws {
		if transition == "generator" {
			try await host.click("Generate", in: sheet)
			_ = try await host.generatorWindow()
			try await host.click("New Key", in: sheet)
		} else {
			for _ in 0..<2 { try host.key("\t", code: 48, in: sheet); try await host.settle() }
		}
		try await host.settle()
	}
}

private struct AddVariablePresentedFixture: View {
	let store: VaultStore
	var key = "CONTROL"
	@State private var shown = true

	var body: some View {
		Color.clear.frame(width: 800, height: 650)
			.sheet(isPresented: $shown) {
				AddVariableSheet(store: store, projectId: "sheet-regression", environment: "default", initialKey: key)
			}
	}
}

/// Feedback, such as a copy confirmation or an import's undo, that ends when
/// a test says, so assertions about it don't race a timer.
final class ManualFeedbackTimer: @unchecked Sendable {
	private final class Wait: @unchecked Sendable {
		var continuation: CheckedContinuation<Void, Error>?
		var isCancelled = false
	}

	private let lock = NSLock()
	private var waiting: [ObjectIdentifier: Wait] = [:]
	private var startedCount = 0

	/// How many confirmations have started waiting.
	var started: Int { lock.withLock { startedCount } }

	var timer: VaultFeedbackTimer {
		VaultFeedbackTimer { [self] in
			let wait = Wait()
			try await withTaskCancellationHandler {
				try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
					let cancelled = lock.withLock {
						startedCount += 1
						if wait.isCancelled { return true }
						wait.continuation = continuation
						waiting[ObjectIdentifier(wait)] = wait
						return false
					}
					if cancelled { continuation.resume(throwing: CancellationError()) }
				}
			} onCancel: {
				let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
					wait.isCancelled = true
					waiting.removeValue(forKey: ObjectIdentifier(wait))
					defer { wait.continuation = nil }
					return wait.continuation
				}
				continuation?.resume(throwing: CancellationError())
			}
		}
	}

	/// Ends every confirmation waiting now. A view starts its confirmation just
	/// after it shows Copied, so wait for `started` before ending it.
	func expire() {
		let continuations = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
			defer { waiting.removeAll() }
			return waiting.values.compactMap { wait in
				defer { wait.continuation = nil }
				return wait.continuation
			}
		}
		for continuation in continuations { continuation.resume() }
	}
}
