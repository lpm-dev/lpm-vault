import Darwin
import Dispatch
import Foundation
import XPC

private struct SendableXPCConn: @unchecked Sendable {
	let raw: xpc_connection_t
}

enum AgentRelayClientError: Error, Equatable, Sendable {
	case unavailable(String)
	case refused(Data)
	case timedOut
}

/// Manages the Agent's raw-`libxpc` connection to `LPM Vault Relay.xpc`,
/// enforcing the `dev.lpm.vault.relay` peer code-signing requirement, holding
/// the unanswered priority-31 session lease, serving reverse `unix_dial`
/// requests, and re-granting active sessions transparently after a Relay crash.
final class AgentRelayClient: @unchecked Sendable {
	private let queue = DispatchQueue(label: "dev.lpm.vault.agent.relay-client", qos: .userInitiated)
	private let replyQueue = DispatchQueue(label: "dev.lpm.vault.agent.relay-replies", qos: .userInitiated, attributes: .concurrent)
	private let recoveryQueue = DispatchQueue(label: "dev.lpm.vault.agent.relay-recovery", qos: .userInitiated)
	private let dialQueue = DispatchQueue(label: "dev.lpm.vault.agent.relay-dial", qos: .userInitiated, attributes: .concurrent)
	private let lock = NSLock()
	private var connection: xpc_connection_t?
	private var leaseActive = false
	private let onUnixDial: @Sendable (String, String, String) -> Int32
	private let onRelayRestarted: @Sendable () -> Void

	init(
		onUnixDial: @escaping @Sendable (String, String, String) -> Int32,
		onRelayRestarted: @escaping @Sendable () -> Void
	) {
		self.onUnixDial = onUnixDial
		self.onRelayRestarted = onRelayRestarted
	}

	deinit {
		disconnect()
	}

	func disconnect() {
		let conn: xpc_connection_t? = lock.withLock {
			let existing = connection
			connection = nil
			leaseActive = false
			return existing
		}
		if let conn {
			xpc_connection_cancel(conn)
		}
	}

	func applyGrant(frame: AgentSecretBytes, listenerFds: [Int32]) throws(AgentRelayClientError) -> Data {
		let conn = try ensureConnection()
		let message = xpc_dictionary_create(nil, nil, 0)
		xpc_dictionary_set_string(message, "op", "grant")
		frame.withUnsafeBytes { bytes in
			if let base = bytes.baseAddress, bytes.count > 0 {
				xpc_dictionary_set_data(message, "frame", base, bytes.count)
			}
		}
		if !listenerFds.isEmpty {
			let fdsArray = xpc_array_create(nil, 0)
			for fd in listenerFds {
				guard let wrapped = xpc_fd_create(fd) else {
					throw .unavailable("Failed to wrap listener fd \(fd) for Relay.")
				}
				xpc_array_append_value(fdsArray, wrapped)
			}
			xpc_dictionary_set_value(message, "fds", fdsArray)
		}
		let reply = try sendSync(message, on: conn, timeout: .seconds(10))
		ensureSessionLeaseHeld()
		return reply
	}

	func revokeSession(requestJSON: Data) throws(AgentRelayClientError) -> Data {
		guard let conn = lock.withLock({ connection }) else {
			return Data(#"{"ok":true,"existed":false,"drainMs":0}"#.utf8)
		}
		let message = makePayloadMessage(op: "revoke", payload: requestJSON)
		return try sendSync(message, on: conn, timeout: .seconds(5))
	}

	func revokeAll() throws(AgentRelayClientError) -> Data {
		guard let conn = lock.withLock({ connection }) else {
			return Data(#"{"abiVersion":1,"revokedCount":0,"drainMs":0}"#.utf8)
		}
		let message = xpc_dictionary_create(nil, nil, 0)
		xpc_dictionary_set_string(message, "op", "revoke_all")
		return try sendSync(message, on: conn, timeout: .seconds(5))
	}

	func cancelQueries(requestJSON: Data) throws(AgentRelayClientError) -> Data {
		guard let conn = lock.withLock({ connection }) else {
			return Data(#"{"abiVersion":1,"ok":true,"cancelledConnections":0}"#.utf8)
		}
		let message = makePayloadMessage(op: "cancel_queries", payload: requestJSON)
		return try sendSync(message, on: conn, timeout: .seconds(5))
	}

	func pollEvents(maxEvents: UInt32 = 256) throws(AgentRelayClientError) -> Data {
		guard let conn = lock.withLock({ connection }) else {
			return Data(#"{"abiVersion":1,"events":[]}"#.utf8)
		}
		let message = xpc_dictionary_create(nil, nil, 0)
		xpc_dictionary_set_string(message, "op", "poll_events")
		xpc_dictionary_set_uint64(message, "max_events", UInt64(maxEvents))
		return try sendSync(message, on: conn, timeout: .seconds(3))
	}

	func health() throws(AgentRelayClientError) -> Data {
		guard let conn = lock.withLock({ connection }) else {
			return Data(#"{"activeSessions":0,"relayThrottled":false,"pgSessions":0,"httpSessions":0}"#.utf8)
		}
		let message = xpc_dictionary_create(nil, nil, 0)
		xpc_dictionary_set_string(message, "op", "health")
		return try sendSync(message, on: conn, timeout: .seconds(3))
	}

	/// Keeps one unanswered `lease` request in flight while any session is open
	/// so launchd keeps Relay at normal scheduling priority (31).
	func ensureSessionLeaseHeld() {
		let shouldSend: (Bool, xpc_connection_t?) = lock.withLock {
			guard let conn = connection, !leaseActive else { return (false, nil) }
			leaseActive = true
			return (true, conn)
		}
		guard shouldSend.0, let conn = shouldSend.1 else { return }
		let leaseId = UUID().uuidString
		guard let payload = try? JSONEncoder().encode(["leaseId": leaseId]) else {
			lock.withLock { leaseActive = false }
			return
		}
		let message = makePayloadMessage(op: "lease", payload: payload)
		xpc_connection_send_message_with_reply(conn, message, replyQueue) { [weak self] _ in
			self?.lock.withLock {
				self?.leaseActive = false
			}
		}
	}

	private func ensureConnection() throws(AgentRelayClientError) -> xpc_connection_t {
		if let existing = lock.withLock({ connection }) {
			return existing
		}
		let conn = AgentPeerRequirements.relayXPCService.withCString { serviceName in
			xpc_connection_create(serviceName, queue)
		}
		let rc = AgentPeerRequirements.relayRequirement.withCString { req in
			xpc_connection_set_peer_code_signing_requirement(conn, req)
		}
		guard rc == 0 else {
			xpc_connection_cancel(conn)
			throw .unavailable("Failed to install Relay peer requirement (code \(rc)).")
		}
		let boxedConn = SendableXPCConn(raw: conn)
		xpc_connection_set_event_handler(conn) { [weak self] event in
			self?.handleIncomingEvent(event, on: boxedConn.raw)
		}
		xpc_connection_resume(conn)
		lock.withLock {
			connection = conn
			leaseActive = false
		}
		return conn
	}

	private func handleIncomingEvent(_ event: xpc_object_t, on conn: xpc_connection_t) {
		let type = xpc_get_type(event)
		if type == XPC_TYPE_ERROR {
			let wasCurrent: Bool = lock.withLock {
				let matches = connection.map { $0 === conn } ?? false
				if matches {
					connection = nil
					leaseActive = false
				}
				return matches
			}
			xpc_connection_cancel(conn)
			if wasCurrent {
				recoveryQueue.async { [onRelayRestarted] in
					onRelayRestarted()
				}
			}
			return
		}
		guard type == XPC_TYPE_DICTIONARY,
			let opPtr = xpc_dictionary_get_string(event, "op"),
			String(cString: opPtr) == "unix_dial",
			let reply = xpc_dictionary_create_reply(event)
		else {
			return
		}
		let sid = xpc_dictionary_get_string(event, "session_id").map { String(cString: $0) } ?? ""
		let bid = xpc_dictionary_get_string(event, "binding_id").map { String(cString: $0) } ?? ""
		let path = xpc_dictionary_get_string(event, "socket_path").map { String(cString: $0) } ?? ""
		let boxedConn = SendableXPCConn(raw: conn)
		let boxedReply = SendableXPCConn(raw: reply)
		dialQueue.async { [onUnixDial] in
			let fd = onUnixDial(sid, bid, path)
			if fd >= 0 {
				defer { Darwin.close(fd) }
				if let wrapped = xpc_fd_create(fd) {
					xpc_dictionary_set_value(boxedReply.raw, "fd", wrapped)
				}
			}
			xpc_connection_send_message(boxedConn.raw, boxedReply.raw)
		}
	}

	private func makePayloadMessage(op: String, payload: Data) -> xpc_object_t {
		let message = xpc_dictionary_create(nil, nil, 0)
		xpc_dictionary_set_string(message, "op", op)
		payload.withUnsafeBytes { bytes in
			if let base = bytes.baseAddress, bytes.count > 0 {
				xpc_dictionary_set_data(message, "payload", base, bytes.count)
			}
		}
		return message
	}

	private func sendSync(
		_ message: xpc_object_t,
		on conn: xpc_connection_t,
		timeout: DispatchTimeInterval
	) throws(AgentRelayClientError) -> Data {
		final class ReplyBox: @unchecked Sendable {
			var result: Result<Data, AgentRelayClientError> = .failure(.timedOut)
		}
		let box = ReplyBox()
		let sem = DispatchSemaphore(value: 0)
		xpc_connection_send_message_with_reply(conn, message, replyQueue) { reply in
			if xpc_get_type(reply) == XPC_TYPE_ERROR {
				box.result = .failure(.unavailable("Relay XPC connection error"))
			} else if xpc_get_type(reply) == XPC_TYPE_DICTIONARY {
				let status = xpc_dictionary_get_uint64(reply, "status")
				var len = 0
				let dataPtr = xpc_dictionary_get_data(reply, "payload", &len)
				let data = (dataPtr != nil && len > 0) ? Data(bytes: dataPtr!, count: len) : Data()
				if status == 0 {
					box.result = .success(data)
				} else if status == 5 {
					box.result = .failure(.refused(data))
				} else {
					let code = xpc_dictionary_get_string(reply, "error_code").map { String(cString: $0) } ?? "relay_error"
					box.result = .failure(.unavailable(code))
				}
			} else {
				box.result = .failure(.unavailable("Non-dictionary reply from Relay"))
			}
			sem.signal()
		}
		guard sem.wait(timeout: .now() + timeout) == .success else {
			throw .timedOut
		}
		switch box.result {
		case .success(let data):
			return data
		case .failure(let error):
			throw error
		}
	}
}
