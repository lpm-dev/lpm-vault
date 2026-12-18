import Dispatch
import Foundation
import XPC

private struct SendableManageXPC: @unchecked Sendable {
	let raw: xpc_connection_t
}

enum VaultAgentPeerRequirements {
	static let teamID = "823S8YKMRW"
	static let agentBundleID = "dev.lpm.vault.agent"
	static let manageMachService = "dev.lpm.vault.agent.manage"
	static let protocolVersion: UInt16 = 1
	static let minAgentProtocol: UInt16 = 1

	#if DEBUG
		static let agentRequirement =
			"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"823S8YKMRW\" and identifier \"dev.lpm.vault.agent\""
	#else
		static let agentRequirement =
			"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"823S8YKMRW\" and identifier \"dev.lpm.vault.agent\" and notarized"
	#endif
}

enum AgentManageError: Error, Equatable, Sendable {
	case unavailable
	case impostor
	case incompatible(String)
	case timedOut
	case refused(code: String, message: String)
}

struct AgentApprovalWindowSummary: Codable, Equatable, Identifiable, Sendable {
	let windowId: String
	let vaultId: String
	let environmentClass: String
	let appLabel: String
	let agentQualifier: String?
	let approvedAtMs: UInt64
	let lastUsedAtMs: UInt64
	let idleExpiresAtMs: UInt64
	let hardExpiresAtMs: UInt64

	var id: String { windowId }
}

struct AgentActiveSessionSummary: Codable, Equatable, Identifiable, Sendable {
	let sessionId: String
	let vaultId: String
	let environment: String
	let environmentClass: String
	let appLabel: String
	let agentQualifier: String?
	let projectRoot: String?
	let commandLabel: String?
	let openedAtMs: UInt64
	let lastUsedAtMs: UInt64
	let expiresAtMs: UInt64
	let pgBindingCount: UInt32
	let httpBindingCount: UInt32
	let touchedDatabases: [String]
	let bindingUseCounts: [String: UInt64]

	var id: String { sessionId }
}

struct AgentSecurityAlert: Codable, Equatable, Identifiable, Sendable {
	let alertId: String
	let timestampMs: UInt64
	let vaultId: String
	let sessionId: String?
	let bindingId: String?
	let kind: String
	let summary: String
	let holdsBinding: Bool
	let acknowledged: Bool

	var id: String { alertId }
}

struct AgentManageSnapshot: Codable, Equatable, Sendable {
	let windows: [AgentApprovalWindowSummary]
	let sessions: [AgentActiveSessionSummary]
	let alerts: [AgentSecurityAlert]
	let observedHostsByVault: [String: [String]]
	let heldBindings: [String: [String]]
	let lockedCacheProjects: UInt32
	let lockedCacheBytes: UInt64
	let screenLocked: Bool
	let updateDraining: Bool
	let relayThrottled: Bool
	let usedPorts: UInt32
	let heldPorts: UInt32

	var hasOpenApprovalsOrSessions: Bool {
		!windows.isEmpty || !sessions.isEmpty
	}

	var unacknowledgedAlertCount: Int {
		alerts.count { !$0.acknowledged }
	}
}

struct AgentSessionLogEntry: Codable, Equatable, Sendable {
	let timestampMs: UInt64
	let sessionId: String
	let vaultId: String
	let kind: String
	let bindingKey: String?
	let host: String?
	let method: String?
	let pathPrefix: String?
	let statusClass: UInt16?
	let bytes: UInt64
	let durationMs: UInt64
	let outcome: String
}

struct AgentBrokerErrorBody: Codable, Equatable, Sendable {
	let code: String
	let message: String
}

struct AgentManageResponse: Codable, Equatable, Sendable {
	let ok: Bool
	let state: AgentManageSnapshot?
	let revokedSessionIds: [String]?
	let createdWindowId: String?
	let error: AgentBrokerErrorBody?
}

struct AgentHelloReply: Codable, Equatable, Sendable {
	let ok: Bool
	let protocolVersion: UInt16
	let agentVersion: String
	let minCliProtocol: UInt16
	let error: String?
	let detail: String?
}

struct AgentSessionLogReply: Codable, Equatable, Sendable {
	let ok: Bool
	let entries: [AgentSessionLogEntry]
	let error: AgentBrokerErrorBody?
}

protocol AgentManaging: Sendable {
	func listState() throws(AgentManageError) -> AgentManageSnapshot
	func revokeWindow(_ windowId: String) throws(AgentManageError) -> AgentManageResponse
	func revokeAllWindows(vaultId: String?) throws(AgentManageError) -> AgentManageResponse
	func revokeSession(_ sessionId: String) throws(AgentManageError) -> AgentManageResponse
	func revokeAllSessions(vaultId: String?) throws(AgentManageError) -> AgentManageResponse
	func invalidateVault(vaultId: String, newGeneration: UInt64) throws(AgentManageError) -> AgentManageResponse
	func releaseHeldBinding(vaultId: String, bindingId: String) throws(AgentManageError) -> AgentManageResponse
	func acknowledgeAlert(_ alertId: String) throws(AgentManageError) -> AgentManageResponse
	func clearLockedScreenCache(vaultId: String?) throws(AgentManageError) -> AgentManageResponse
	func beginUpdateDrain() throws(AgentManageError) -> AgentManageResponse
	func querySessionLog(homeDigest: String, vaultId: String?, sessionId: String?, limit: UInt32?) throws(AgentManageError) -> [AgentSessionLogEntry]
}

/// Raw-`libxpc` management client talking to `LPM Vault Agent.app` over
/// `dev.lpm.vault.agent.manage`. Enforces the notarized Agent peer requirement
/// in Release builds and always sends a secret-free `hello` first.
final class AgentManageClient: AgentManaging, @unchecked Sendable {
	static let shared = AgentManageClient()

	private static let payloadKey = "payload"
	private static let helloTimeout: DispatchTimeInterval = .seconds(2)
	private static let requestTimeout: DispatchTimeInterval = .seconds(5)

	private let queue = DispatchQueue(label: "dev.lpm.vault.agent-manage-client", qos: .userInitiated)
	private let lock = NSLock()
	private let helloLock = NSLock()
	private var connection: xpc_connection_t?
	private var helloVerified = false
	private let clientVersion: String

	init(clientVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3.1") {
		self.clientVersion = clientVersion
	}

	deinit {
		resetConnection()
	}

	func resetConnection() {
		let conn: xpc_connection_t? = lock.withLock {
			let old = connection
			connection = nil
			helloVerified = false
			return old
		}
		if let conn {
			xpc_connection_cancel(conn)
		}
	}

	static func listStateBody() -> [String: Any] {
		["action": "list_state"]
	}

	static func revokeWindowBody(_ windowId: String) -> [String: Any] {
		["action": "revoke_window", "window_id": windowId]
	}

	static func revokeAllWindowsBody(vaultId: String?) -> [String: Any] {
		var body: [String: Any] = ["action": "revoke_all_windows"]
		if let vaultId { body["vault_id"] = vaultId }
		return body
	}

	static func revokeSessionBody(_ sessionId: String) -> [String: Any] {
		["action": "revoke_session", "session_id": sessionId]
	}

	static func revokeAllSessionsBody(vaultId: String?) -> [String: Any] {
		var body: [String: Any] = ["action": "revoke_all_sessions"]
		if let vaultId { body["vault_id"] = vaultId }
		return body
	}

	static func invalidateVaultBody(vaultId: String, newGeneration: UInt64) -> [String: Any] {
		[
			"action": "invalidate_vault",
			"vault_id": vaultId,
			"new_generation": newGeneration,
		]
	}

	static func releaseHeldBindingBody(vaultId: String, bindingId: String) -> [String: Any] {
		[
			"action": "release_held_binding",
			"vault_id": vaultId,
			"binding_id": bindingId,
		]
	}

	static func acknowledgeAlertBody(_ alertId: String) -> [String: Any] {
		["action": "acknowledge_alert", "alert_id": alertId]
	}

	static func clearLockedScreenCacheBody(vaultId: String?) -> [String: Any] {
		var body: [String: Any] = ["action": "clear_locked_screen_cache"]
		if let vaultId { body["vault_id"] = vaultId }
		return body
	}

	static func beginUpdateDrainBody() -> [String: Any] {
		["action": "begin_update_drain"]
	}

	func listState() throws(AgentManageError) -> AgentManageSnapshot {
		let response = try sendManage(Self.listStateBody())
		guard let state = response.state else {
			throw .incompatible("Missing state snapshot from LPM Vault Agent.")
		}
		return state
	}

	func revokeWindow(_ windowId: String) throws(AgentManageError) -> AgentManageResponse {
		try sendManage(Self.revokeWindowBody(windowId))
	}

	func revokeAllWindows(vaultId: String? = nil) throws(AgentManageError) -> AgentManageResponse {
		try sendManage(Self.revokeAllWindowsBody(vaultId: vaultId))
	}

	func revokeSession(_ sessionId: String) throws(AgentManageError) -> AgentManageResponse {
		try sendManage(Self.revokeSessionBody(sessionId))
	}

	func revokeAllSessions(vaultId: String? = nil) throws(AgentManageError) -> AgentManageResponse {
		try sendManage(Self.revokeAllSessionsBody(vaultId: vaultId))
	}

	func invalidateVault(vaultId: String, newGeneration: UInt64) throws(AgentManageError) -> AgentManageResponse {
		try sendManage(Self.invalidateVaultBody(vaultId: vaultId, newGeneration: newGeneration))
	}

	func releaseHeldBinding(vaultId: String, bindingId: String) throws(AgentManageError) -> AgentManageResponse {
		try sendManage(Self.releaseHeldBindingBody(vaultId: vaultId, bindingId: bindingId))
	}

	func acknowledgeAlert(_ alertId: String) throws(AgentManageError) -> AgentManageResponse {
		try sendManage(Self.acknowledgeAlertBody(alertId))
	}

	func clearLockedScreenCache(vaultId: String? = nil) throws(AgentManageError) -> AgentManageResponse {
		try sendManage(Self.clearLockedScreenCacheBody(vaultId: vaultId))
	}

	func beginUpdateDrain() throws(AgentManageError) -> AgentManageResponse {
		try sendManage(Self.beginUpdateDrainBody())
	}

	func querySessionLog(
		homeDigest: String,
		vaultId: String? = nil,
		sessionId: String? = nil,
		limit: UInt32? = nil
	) throws(AgentManageError) -> [AgentSessionLogEntry] {
		try ensureHelloVerified()
		var body: [String: Any] = [
			"type": "session_log",
			"homeDigest": homeDigest,
		]
		if let vaultId { body["vaultId"] = vaultId }
		if let sessionId { body["sessionId"] = sessionId }
		if let limit { body["limit"] = limit }
		let payload: Data
		do {
			payload = try JSONSerialization.data(withJSONObject: body)
		} catch {
			throw .incompatible("Failed to encode session log query.")
		}
		let replyData = try roundTrip(payload: payload, timeout: Self.requestTimeout)
		let decoded: AgentSessionLogReply
		do {
			decoded = try JSONDecoder().decode(AgentSessionLogReply.self, from: replyData)
		} catch {
			throw .incompatible("Malformed session log reply from LPM Vault Agent.")
		}
		guard decoded.ok else {
			throw .refused(
				code: decoded.error?.code ?? "scope_denied",
				message: decoded.error?.message ?? "Session log query refused."
			)
		}
		return decoded.entries
	}

	/// Revokes every active approval window, Level-3 session, and locked-screen
	/// cache entry before moving the LPM home. Succeeds when the Agent is not
	/// registered/running (nothing to revoke); propagates errors otherwise so
	/// the move never proceeds with live brokered sessions.
	func revokeAllWindowsAndSessionsForHomeMove(
		registrationStatus: AgentRegistrationStatus = AgentRegistrationService.shared.status
	) throws(AgentManageError) {
		do {
			_ = try revokeAllWindows(vaultId: nil)
			_ = try revokeAllSessions(vaultId: nil)
			_ = try clearLockedScreenCache(vaultId: nil)
		} catch .unavailable {
			if registrationStatus == .enabled {
				throw .unavailable
			}
		}
	}

	private func sendManage(_ body: [String: Any]) throws(AgentManageError) -> AgentManageResponse {
		try ensureHelloVerified()
		let payload: Data
		do {
			payload = try JSONSerialization.data(withJSONObject: body)
		} catch {
			throw .incompatible("Failed to encode manage request.")
		}
		let replyData = try roundTrip(payload: payload, timeout: Self.requestTimeout)
		let decoded: AgentManageResponse
		do {
			decoded = try JSONDecoder().decode(AgentManageResponse.self, from: replyData)
		} catch {
			throw .incompatible("Malformed manage reply from LPM Vault Agent.")
		}
		guard decoded.ok else {
			throw .refused(
				code: decoded.error?.code ?? "operation_forbidden",
				message: decoded.error?.message ?? "Manage operation refused."
			)
		}
		return decoded
	}

	private func ensureHelloVerified() throws(AgentManageError) {
		if lock.withLock({ helloVerified && connection != nil }) {
			return
		}
		helloLock.lock()
		defer { helloLock.unlock() }
		if lock.withLock({ helloVerified && connection != nil }) {
			return
		}

		let helloBody: [String: Any] = [
			"type": "hello",
			"protocolVersion": Int(VaultAgentPeerRequirements.protocolVersion),
			"clientVersion": clientVersion,
			"minAgentProtocol": Int(VaultAgentPeerRequirements.minAgentProtocol),
		]
		let payload: Data
		do {
			payload = try JSONSerialization.data(withJSONObject: helloBody)
		} catch {
			throw .incompatible("Failed to encode hello payload.")
		}
		let replyData = try roundTrip(payload: payload, timeout: Self.helloTimeout)
		let reply: AgentHelloReply
		do {
			reply = try JSONDecoder().decode(AgentHelloReply.self, from: replyData)
		} catch {
			resetConnection()
			throw .incompatible("Malformed hello reply from LPM Vault Agent.")
		}
		guard reply.ok, reply.protocolVersion >= VaultAgentPeerRequirements.minAgentProtocol else {
			resetConnection()
			throw .incompatible(reply.detail ?? "LPM Vault Agent protocol is incompatible.")
		}
		lock.withLock {
			if connection != nil {
				helloVerified = true
			}
		}
	}

	private func ensureConnection() throws(AgentManageError) -> xpc_connection_t {
		if let existing = lock.withLock({ connection }) {
			return existing
		}
		let conn = VaultAgentPeerRequirements.manageMachService.withCString { service in
			xpc_connection_create_mach_service(service, queue, 0)
		}
		let rc = VaultAgentPeerRequirements.agentRequirement.withCString { req in
			xpc_connection_set_peer_code_signing_requirement(conn, req)
		}
		guard rc == 0 else {
			Self.cancelUnresumedConnection(conn)
			throw .incompatible("Failed to install Agent peer code-signing requirement (code \(rc)).")
		}
		let boxedConn = SendableManageXPC(raw: conn)
		xpc_connection_set_event_handler(conn) { [weak self] event in
			if xpc_get_type(event) == XPC_TYPE_ERROR {
				xpc_connection_cancel(boxedConn.raw)
				self?.lock.withLock {
					if self?.connection === boxedConn.raw {
						self?.connection = nil
						self?.helloVerified = false
					}
				}
			}
		}
		let winner: xpc_connection_t? = lock.withLock {
			if let existing = connection {
				return existing
			}
			xpc_connection_resume(conn)
			connection = conn
			helloVerified = false
			return nil
		}
		if let winner {
			Self.cancelUnresumedConnection(conn)
			return winner
		}
		return conn
	}

	/// Releases an outgoing XPC connection that was never resumed without hitting
	/// libxpc's SIGTRAP abort on deallocating a cancelled-while-suspended peer.
	private static func cancelUnresumedConnection(_ conn: xpc_connection_t) {
		xpc_connection_set_event_handler(conn) { _ in }
		xpc_connection_cancel(conn)
		xpc_connection_resume(conn)
	}

	private func roundTrip(payload: Data, timeout: DispatchTimeInterval) throws(AgentManageError) -> Data {
		let conn = try ensureConnection()
		let message = xpc_dictionary_create(nil, nil, 0)
		payload.withUnsafeBytes { bytes in
			if let base = bytes.baseAddress, bytes.count > 0 {
				xpc_dictionary_set_data(message, Self.payloadKey, base, bytes.count)
			}
		}

		final class Box: @unchecked Sendable {
			private let lock = NSLock()
			private var stored: Result<Data, AgentManageError> = .failure(.timedOut)

			func set(_ result: Result<Data, AgentManageError>) {
				lock.withLock { stored = result }
			}

			func get() -> Result<Data, AgentManageError> {
				lock.withLock { stored }
			}
		}
		let box = Box()
		let sem = DispatchSemaphore(value: 0)

		xpc_connection_send_message_with_reply(conn, message, queue) { reply in
			let type = xpc_get_type(reply)
			if type == XPC_TYPE_ERROR {
				let descPtr = xpc_dictionary_get_string(reply, XPC_ERROR_KEY_DESCRIPTION)
				let desc = descPtr.map { String(cString: $0) } ?? ""
				if desc.contains("Code Signing Requirement") || desc.contains("Peer Forbidden") || desc.contains("-67050") {
					box.set(.failure(.impostor))
				} else {
					box.set(.failure(.unavailable))
				}
			} else if type == XPC_TYPE_DICTIONARY {
				var len = 0
				if let ptr = xpc_dictionary_get_data(reply, Self.payloadKey, &len), len > 0 {
					box.set(.success(Data(bytes: ptr, count: len)))
				} else {
					box.set(.failure(.incompatible("Empty reply from LPM Vault Agent.")))
				}
			} else {
				box.set(.failure(.incompatible("Unexpected XPC reply type.")))
			}
			sem.signal()
		}

		guard sem.wait(timeout: .now() + timeout) == .success else {
			resetConnection()
			throw .timedOut
		}
		switch box.get() {
		case .success(let data):
			return data
		case .failure(let error):
			if error == .unavailable || error == .impostor {
				resetConnection()
			}
			throw error
		}
	}
}
