import Foundation
import ServiceManagement

enum AgentRegistrationStatus: String, Equatable, Sendable {
	case enabled
	case requiresApproval
	case notRegistered
	case notFound

	init(smStatus: SMAppService.Status) {
		switch smStatus {
		case .enabled:
			self = .enabled
		case .requiresApproval:
			self = .requiresApproval
		case .notRegistered:
			self = .notRegistered
		case .notFound:
			self = .notFound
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

	private var service: SMAppService {
		SMAppService.agent(plistName: Self.launchAgentPlistName)
	}

	var status: AgentRegistrationStatus {
		AgentRegistrationStatus(smStatus: service.status)
	}

	func register() throws {
		try service.register()
	}

	func unregister() throws {
		try service.unregister()
	}

	func openLoginItemsSettings() {
		SMAppService.openSystemSettingsLoginItems()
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
	/// windows or Level-3 sessions are active. If anything is open, signals
	/// `begin_update_drain` and marks re-registration deferred until open
	/// approvals end.
	func reregisterAfterUpdateIfIdle(
		manageClient: any AgentManaging = AgentManageClient.shared
	) throws -> AgentUpdateReregistrationOutcome {
		guard controller.status == .enabled || controller.status == .requiresApproval else {
			lock.withLock { pendingUpdateReregistration = false }
			return .notNeeded
		}
		if let snapshot = try? manageClient.listState(), snapshot.hasOpenApprovalsOrSessions {
			_ = try? manageClient.beginUpdateDrain()
			lock.withLock { pendingUpdateReregistration = true }
			return .deferredUntilApprovalsEnd
		}
		try controller.register()
		lock.withLock { pendingUpdateReregistration = false }
		return .reregistered
	}
}
