import Foundation
import ServiceManagement

enum AgentRegistrationStatus: String, Equatable, Sendable {
	case enabled
	case requiresApproval
	case notRegistered
	case notFound

	init(smStatus: SMAppService.Status, hasBundledHelper: Bool = false) {
		switch smStatus {
		case .enabled:
			self = .enabled
		case .requiresApproval:
			self = .requiresApproval
		case .notRegistered:
			self = .notRegistered
		case .notFound:
			// ServiceManagement reports `.notFound` on accounts where the LaunchAgent
			// has never been registered yet even when the plist and helper are bundled.
			self = hasBundledHelper ? .notRegistered : .notFound
		@unknown default:
			self = .notFound
		}
	}

	var statusLabel: String {
		switch self {
		case .enabled:
			"Enabled"
		case .requiresApproval:
			"Needs approval in System Settings"
		case .notRegistered:
			"Not registered"
		case .notFound:
			"Not available in this build"
		}
	}
}

enum AgentUpdateReregistrationOutcome: Equatable, Sendable {
	case reregistered
	case deferredUntilApprovalsEnd
	case notNeeded
}

protocol AgentServiceControlling: Sendable {
	var status: AgentRegistrationStatus { get }
	func register() throws
	func unregister() throws
	func openLoginItemsSettings()
}

struct LiveSMAppServiceController: AgentServiceControlling {
	static let launchAgentPlistName = "dev.lpm.vault.agent.plist"
	static let launchAgentRelativePath = "Contents/Library/LaunchAgents/\(launchAgentPlistName)"
	static let bundledAgentExecutableRelativePath =
		"Contents/Library/LoginItems/LPM Vault Agent.app/Contents/MacOS/LPM Vault Agent"

	private let bundleURL: URL
	private let statusProvider: @Sendable () -> SMAppService.Status
	private let registerHandler: @Sendable () throws -> Void
	private let unregisterHandler: @Sendable () throws -> Void
	private let openLoginItemsHandler: @Sendable () -> Void

	init(
		bundleURL: URL = Bundle.main.bundleURL,
		statusProvider: (@Sendable () -> SMAppService.Status)? = nil,
		registerHandler: (@Sendable () throws -> Void)? = nil,
		unregisterHandler: (@Sendable () throws -> Void)? = nil,
		openLoginItemsHandler: (@Sendable () -> Void)? = nil
	) {
		self.bundleURL = bundleURL
		self.statusProvider = statusProvider ?? {
			SMAppService.agent(plistName: Self.launchAgentPlistName).status
		}
		self.registerHandler = registerHandler ?? {
			try SMAppService.agent(plistName: Self.launchAgentPlistName).register()
		}
		self.unregisterHandler = unregisterHandler ?? {
			try SMAppService.agent(plistName: Self.launchAgentPlistName).unregister()
		}
		self.openLoginItemsHandler = openLoginItemsHandler ?? {
			SMAppService.openSystemSettingsLoginItems()
		}
	}

	static func hasBundledLaunchAgent(in bundleURL: URL) -> Bool {
		let fileManager = FileManager.default
		let plistURL = bundleURL.appendingPathComponent(launchAgentRelativePath)
		let executableURL = bundleURL.appendingPathComponent(bundledAgentExecutableRelativePath)
		var plistIsDirectory: ObjCBool = false
		guard fileManager.fileExists(atPath: plistURL.path, isDirectory: &plistIsDirectory),
			!plistIsDirectory.boolValue
		else {
			return false
		}
		var executableIsDirectory: ObjCBool = false
		guard fileManager.fileExists(atPath: executableURL.path, isDirectory: &executableIsDirectory),
			!executableIsDirectory.boolValue,
			fileManager.isExecutableFile(atPath: executableURL.path)
		else {
			return false
		}
		return true
	}

	var status: AgentRegistrationStatus {
		let smStatus = statusProvider()
		let bundled = smStatus == .notFound ? Self.hasBundledLaunchAgent(in: bundleURL) : false
		return AgentRegistrationStatus(smStatus: smStatus, hasBundledHelper: bundled)
	}

	func register() throws {
		try registerHandler()
	}

	func unregister() throws {
		try unregisterHandler()
	}

	func openLoginItemsSettings() {
		openLoginItemsHandler()
	}
}

/// Manages `SMAppService` registration for `LPM Vault Agent.app`, including
/// deferring re-registration after an app update while approval windows or
/// Level-3 sessions are still open.
final class AgentRegistrationService: @unchecked Sendable {
	static let shared = AgentRegistrationService()

	private let controller: any AgentServiceControlling
	private let lock = NSLock()
	private var pendingUpdateReregistration = false

	init(controller: any AgentServiceControlling = LiveSMAppServiceController()) {
		self.controller = controller
	}

	var status: AgentRegistrationStatus {
		controller.status
	}

	var isUpdateReregistrationDeferred: Bool {
		lock.withLock { pendingUpdateReregistration }
	}

	func registerIfNeeded() throws -> AgentRegistrationStatus {
		let current = controller.status
		if current == .notRegistered {
			try controller.register()
		}
		return controller.status
	}

	func unregister() throws {
		try controller.unregister()
		lock.withLock {
			pendingUpdateReregistration = false
		}
	}

	func openLoginItemsSettings() {
		controller.openLoginItemsSettings()
	}

	/// Re-registers the LaunchAgent after an app update only once no approval
	/// windows or Level-3 sessions are active. If anything is open—or the live
	/// Agent state cannot be confirmed—defers re-registration instead of
	/// disrupting active broker sessions.
	func reregisterAfterUpdateIfIdle(
		manageClient: any AgentManaging = AgentManageClient.shared
	) throws -> AgentUpdateReregistrationOutcome {
		guard controller.status == .enabled || controller.status == .requiresApproval else {
			lock.withLock { pendingUpdateReregistration = false }
			return .notNeeded
		}
		do {
			let snapshot = try manageClient.listState()
			if snapshot.hasOpenApprovalsOrSessions {
				_ = try? manageClient.beginUpdateDrain()
				lock.withLock { pendingUpdateReregistration = true }
				return .deferredUntilApprovalsEnd
			}
		} catch .unavailable {
			// Agent is not running, so it holds no live approval windows or sessions.
		} catch .incompatible {
			// Running Agent speaks an older protocol version; re-register to upgrade.
		} catch {
			// Fail closed when Agent state is uncertain (timeout, refusal, mismatch).
			lock.withLock { pendingUpdateReregistration = true }
			return .deferredUntilApprovalsEnd
		}
		_ = try? controller.unregister()
		try controller.register()
		lock.withLock { pendingUpdateReregistration = false }
		return .reregistered
	}
}
