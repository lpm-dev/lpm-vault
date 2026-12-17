import Darwin
import Dispatch
import Foundation
import XPC

enum RelayXPCKeys {
	static let op = "op"
	static let payload = "payload"
	static let frame = "frame"
	static let fds = "fds"
	static let status = "status"
	static let errorCode = "error_code"
	static let sessionId = "session_id"
	static let bindingId = "binding_id"
	static let socketPath = "socket_path"
	static let maxEvents = "max_events"
	static let fd = "fd"
}

private struct SendableXPC: @unchecked Sendable {
	let raw: xpc_object_t
}

private struct PendingLease: @unchecked Sendable {
	let leaseId: String
	let replyObject: xpc_object_t
	let connection: xpc_connection_t
}

/// Hosts the sandboxed XPC service (`dev.lpm.vault.relay`) for `LPM Vault Agent.app`.
final class RelayXPCService: @unchecked Sendable {
	static let idleExitDelay: DispatchTimeInterval = .seconds(60)
	private static let drainPollInterval: DispatchTimeInterval = .milliseconds(50)

	let engine: RelayCoreEngine
	private let queue = DispatchQueue(label: "dev.lpm.vault.relay.xpc", qos: .userInitiated)
	private let dialQueue = DispatchQueue(label: "dev.lpm.vault.relay.unix-dial", qos: .userInitiated)
	private let stateLock = NSLock()
	private var activeAgentConnection: xpc_connection_t?
	private var pendingLeases: [PendingLease] = []
	private var transactionHeld = false
	private var drainTimer: DispatchSourceTimer?
	private var idleTimer: DispatchSourceTimer?

	init() throws(RelayCoreError) {
		self.engine = try RelayCoreEngine()
		try self.engine.setUnixDialHandler { [weak self] sessionId, bindingId, socketPath in
			self?.requestUnixDialFromAgent(sessionId: sessionId, bindingId: bindingId, socketPath: socketPath) ?? -1
		}
	}

	func acceptPeer(_ connection: xpc_connection_t) {
		let requirement = RelayPeerRequirements.agentRequirement
		let rc = requirement.withCString { cReq in
			xpc_connection_set_peer_code_signing_requirement(connection, cReq)
		}
		guard rc == 0 else {
			xpc_connection_cancel(connection)
			return
		}

		let boxedConn = SendableXPC(raw: connection)
		xpc_connection_set_target_queue(connection, queue)
		xpc_connection_set_event_handler(connection) { [weak self] event in
			self?.handleEvent(event, on: boxedConn.raw)
		}
		xpc_connection_resume(connection)
	}

	private func handleEvent(_ event: xpc_object_t, on connection: xpc_connection_t) {
		let type = xpc_get_type(event)
		if type == XPC_TYPE_ERROR {
			xpc_connection_cancel(connection)
			handleAgentDisconnected(connection)
			return
		}
		guard type == XPC_TYPE_DICTIONARY else {
			xpc_connection_cancel(connection)
			return
		}

		stateLock.withLock {
			activeAgentConnection = connection
		}

		guard let opPtr = xpc_dictionary_get_string(event, RelayXPCKeys.op) else {
			sendErrorReply(to: event, on: connection, status: 2, code: "missing_op")
			return
		}
		let op = String(cString: opPtr)

		switch op {
		case "grant":
			handleGrant(event, on: connection)
		case "revoke":
			handleRevoke(event, on: connection)
		case "revoke_all":
			handleRevokeAll(event, on: connection)
		case "cancel_queries":
			handleCancelQueries(event, on: connection)
		case "health":
			handleHealth(event, on: connection)
		case "poll_events":
			handlePollEvents(event, on: connection)
		case "lease":
			handleLease(event, on: connection)
		default:
			sendErrorReply(to: event, on: connection, status: 2, code: "unknown_op")
		}
	}

	private func handleAgentDisconnected(_ connection: xpc_connection_t) {
		let shouldRevokeAll = stateLock.withLock { () -> Bool in
			let matched = activeAgentConnection.map { $0 === connection } ?? false
			if matched {
				activeAgentConnection = nil
			}
			pendingLeases.removeAll { $0.connection === connection }
			return matched
		}
		if shouldRevokeAll {
			_ = try? engine.revokeAll()
			updateTransactionAndTimers()
		}
	}

	private func handleGrant(_ event: xpc_object_t, on connection: xpc_connection_t) {
		var frameLength = 0
		guard let framePtr = xpc_dictionary_get_data(event, RelayXPCKeys.frame, &frameLength), frameLength > 0 else {
			sendErrorReply(to: event, on: connection, status: 2, code: "missing_frame")
			return
		}
		let frameBuffer = UnsafeRawBufferPointer(start: framePtr, count: frameLength)

		var duplicatedFds: [Int32] = []
		defer {
			for fd in duplicatedFds where fd >= 0 {
				Darwin.close(fd)
			}
		}
		if let fdsArray = xpc_dictionary_get_array(event, RelayXPCKeys.fds) {
			let count = xpc_array_get_count(fdsArray)
			duplicatedFds.reserveCapacity(count)
			for idx in 0..<count {
				let fd = xpc_array_dup_fd(fdsArray, idx)
				if fd < 0 {
					sendErrorReply(to: event, on: connection, status: 2, code: "invalid_passed_fd")
					return
				}
				duplicatedFds.append(fd)
			}
		}

		beginTransactionIfNeeded()
		cancelIdleTimer()

		do {
			let response = try engine.applyGrant(frameBytes: frameBuffer, listenerFds: duplicatedFds)
			sendSuccessReply(to: event, on: connection, payload: response)
		} catch {
			sendCoreErrorReply(to: event, on: connection, error: error)
		}
		updateTransactionAndTimers()
	}

	private func handleRevoke(_ event: xpc_object_t, on connection: xpc_connection_t) {
		guard let payload = extractPayload(from: event) else {
			sendErrorReply(to: event, on: connection, status: 2, code: "missing_payload")
			return
		}
		do {
			let response = try engine.revokeSession(requestJSON: payload)
			sendSuccessReply(to: event, on: connection, payload: response)
		} catch {
			sendCoreErrorReply(to: event, on: connection, error: error)
		}
		updateTransactionAndTimers()
	}

	private func handleRevokeAll(_ event: xpc_object_t, on connection: xpc_connection_t) {
		do {
			let response = try engine.revokeAll()
			sendSuccessReply(to: event, on: connection, payload: response)
		} catch {
			sendCoreErrorReply(to: event, on: connection, error: error)
		}
		updateTransactionAndTimers()
	}

	private func handleCancelQueries(_ event: xpc_object_t, on connection: xpc_connection_t) {
		guard let payload = extractPayload(from: event) else {
			sendErrorReply(to: event, on: connection, status: 2, code: "missing_payload")
			return
		}
		do {
			let response = try engine.cancelQueries(requestJSON: payload)
			sendSuccessReply(to: event, on: connection, payload: response)
		} catch {
			sendCoreErrorReply(to: event, on: connection, error: error)
		}
	}

	private func handleHealth(_ event: xpc_object_t, on connection: xpc_connection_t) {
		do {
			let response = try engine.health()
			sendSuccessReply(to: event, on: connection, payload: response)
		} catch {
			sendCoreErrorReply(to: event, on: connection, error: error)
		}
	}

	private func handlePollEvents(_ event: xpc_object_t, on connection: xpc_connection_t) {
		let requested = xpc_dictionary_get_uint64(event, RelayXPCKeys.maxEvents)
		let maxEvents: UInt32 = requested > 0 && requested <= UInt64(UInt32.max) ? UInt32(requested) : 256
		do {
			let response = try engine.pollEvents(maxEvents: maxEvents)
			sendSuccessReply(to: event, on: connection, payload: response)
		} catch {
			sendCoreErrorReply(to: event, on: connection, error: error)
		}
	}

	private func handleLease(_ event: xpc_object_t, on connection: xpc_connection_t) {
		guard let payload = extractPayload(from: event),
			let parsed = try? JSONDecoder().decode([String: String].self, from: payload),
			let leaseId = parsed["leaseId"],
			!leaseId.isEmpty
		else {
			sendErrorReply(to: event, on: connection, status: 2, code: "invalid_lease")
			return
		}
		guard let reply = xpc_dictionary_create_reply(event) else {
			return
		}

		if let status = try? engine.checkDrained(leaseId: leaseId), status.drained {
			finishLeaseReply(reply, on: connection, status: status)
			updateTransactionAndTimers()
			return
		}

		beginTransactionIfNeeded()
		cancelIdleTimer()
		stateLock.withLock {
			pendingLeases.append(PendingLease(leaseId: leaseId, replyObject: reply, connection: connection))
		}
	}

	private func requestUnixDialFromAgent(sessionId: String, bindingId: String, socketPath: String) -> Int32 {
		guard let connection = stateLock.withLock({ activeAgentConnection }) else {
			return -1
		}
		let message = xpc_dictionary_create(nil, nil, 0)
		xpc_dictionary_set_string(message, RelayXPCKeys.op, "unix_dial")
		xpc_dictionary_set_string(message, RelayXPCKeys.sessionId, sessionId)
		xpc_dictionary_set_string(message, RelayXPCKeys.bindingId, bindingId)
		xpc_dictionary_set_string(message, RelayXPCKeys.socketPath, socketPath)

		let semaphore = DispatchSemaphore(value: 0)
		final class FdBox: @unchecked Sendable {
			let lock = NSLock()
			var fd: Int32 = -1
			var timedOut = false
		}
		let resultBox = FdBox()
		xpc_connection_send_message_with_reply(connection, message, dialQueue) { reply in
			var dupFd: Int32 = -1
			if xpc_get_type(reply) == XPC_TYPE_DICTIONARY {
				dupFd = xpc_dictionary_dup_fd(reply, RelayXPCKeys.fd)
			}
			let shouldCloseLateFd: Bool = resultBox.lock.withLock {
				if resultBox.timedOut {
					return dupFd >= 0
				}
				resultBox.fd = dupFd
				return false
			}
			if shouldCloseLateFd {
				Darwin.close(dupFd)
			}
			semaphore.signal()
		}
		let waited = semaphore.wait(timeout: .now() + .seconds(5))
		if waited != .success {
			let lateFd: Int32 = resultBox.lock.withLock {
				resultBox.timedOut = true
				let existing = resultBox.fd
				resultBox.fd = -1
				return existing
			}
			if lateFd >= 0 {
				Darwin.close(lateFd)
			}
			return -1
		}
		return resultBox.lock.withLock { resultBox.fd }
	}

	private func startDrainPollingIfNeeded() {
		let shouldStart = stateLock.withLock { () -> Bool in
			guard drainTimer == nil else { return false }
			let timer = DispatchSource.makeTimerSource(queue: queue)
			timer.schedule(deadline: .now() + Self.drainPollInterval, repeating: Self.drainPollInterval)
			timer.setEventHandler { [weak self] in
				self?.pollPendingLeases()
			}
			drainTimer = timer
			timer.resume()
			return true
		}
		_ = shouldStart
	}

	private func pollPendingLeases() {
		guard let status = try? engine.checkDrained(leaseId: "poll") else { return }
		if status.drained {
			let leasesToComplete = stateLock.withLock { () -> [PendingLease] in
				let items = pendingLeases
				pendingLeases.removeAll()
				drainTimer?.cancel()
				drainTimer = nil
				return items
			}
			for lease in leasesToComplete {
				let leaseStatus = RelayDrainedStatus(
					leaseId: lease.leaseId,
					drained: true,
					activeSessions: status.activeSessions
				)
				finishLeaseReply(lease.replyObject, on: lease.connection, status: leaseStatus)
			}
			updateTransactionAndTimers()
		} else if status.activeSessions > 0 {
			stateLock.withLock {
				drainTimer?.cancel()
				drainTimer = nil
			}
		}
	}

	private func updateTransactionAndTimers() {
		let status = (try? engine.checkDrained(leaseId: "check"))
			?? RelayDrainedStatus(leaseId: "check", drained: true, activeSessions: 0)
		if status.drained {
			let leasesToComplete = stateLock.withLock { () -> [PendingLease] in
				let items = pendingLeases
				pendingLeases.removeAll()
				drainTimer?.cancel()
				drainTimer = nil
				return items
			}
			for lease in leasesToComplete {
				let leaseStatus = RelayDrainedStatus(leaseId: lease.leaseId, drained: true, activeSessions: 0)
				finishLeaseReply(lease.replyObject, on: lease.connection, status: leaseStatus)
			}
			endTransactionIfNeeded()
			scheduleIdleExitTimer()
		} else {
			beginTransactionIfNeeded()
			cancelIdleTimer()
			// Poll for drain completion ONLY when zero active sessions remain
			// and detached teardown tasks are still finishing; never spin while
			// sessions are active, and never skip polling when pendingLeases is empty.
			if status.activeSessions == 0 {
				startDrainPollingIfNeeded()
			} else {
				stateLock.withLock {
					drainTimer?.cancel()
					drainTimer = nil
				}
			}
		}
	}

	private func beginTransactionIfNeeded() {
		let needsBegin = stateLock.withLock { () -> Bool in
			guard !transactionHeld else { return false }
			transactionHeld = true
			return true
		}
		if needsBegin {
			xpc_transaction_begin()
		}
	}

	private func endTransactionIfNeeded() {
		let needsEnd = stateLock.withLock { () -> Bool in
			guard transactionHeld else { return false }
			transactionHeld = false
			return true
		}
		if needsEnd {
			xpc_transaction_end()
		}
	}

	private func scheduleIdleExitTimer() {
		stateLock.withLock {
			idleTimer?.cancel()
			let timer = DispatchSource.makeTimerSource(queue: queue)
			timer.schedule(deadline: .now() + Self.idleExitDelay)
			timer.setEventHandler { [weak self] in
				guard let self else { return }
				let isDrained = (try? self.engine.checkDrained(leaseId: "idle").drained) ?? false
				let hasPending = self.stateLock.withLock { !self.pendingLeases.isEmpty }
				if isDrained && !hasPending {
					self.endTransactionIfNeeded()
					Darwin._exit(0)
				}
			}
			idleTimer = timer
			timer.resume()
		}
	}

	private func cancelIdleTimer() {
		stateLock.withLock {
			idleTimer?.cancel()
			idleTimer = nil
		}
	}

	private func extractPayload(from event: xpc_object_t) -> Data? {
		var length = 0
		guard let ptr = xpc_dictionary_get_data(event, RelayXPCKeys.payload, &length), length > 0 else {
			return nil
		}
		return Data(bytes: ptr, count: length)
	}

	private func finishLeaseReply(
		_ reply: xpc_object_t,
		on connection: xpc_connection_t,
		status: RelayDrainedStatus
	) {
		xpc_dictionary_set_uint64(reply, RelayXPCKeys.status, 0)
		if let encoded = try? JSONEncoder().encode(status) {
			encoded.withUnsafeBytes { bytes in
				if let base = bytes.baseAddress {
					xpc_dictionary_set_data(reply, RelayXPCKeys.payload, base, bytes.count)
				}
			}
		}
		xpc_connection_send_message(connection, reply)
	}

	private func sendSuccessReply(to event: xpc_object_t, on connection: xpc_connection_t, payload: Data) {
		guard let reply = xpc_dictionary_create_reply(event) else { return }
		xpc_dictionary_set_uint64(reply, RelayXPCKeys.status, 0)
		payload.withUnsafeBytes { bytes in
			if let base = bytes.baseAddress {
				xpc_dictionary_set_data(reply, RelayXPCKeys.payload, base, bytes.count)
			}
		}
		xpc_connection_send_message(connection, reply)
	}

	private func sendCoreErrorReply(to event: xpc_object_t, on connection: xpc_connection_t, error: RelayCoreError) {
		switch error {
		case .refused(let data):
			guard let reply = xpc_dictionary_create_reply(event) else { return }
			xpc_dictionary_set_uint64(reply, RelayXPCKeys.status, 5)
			data.withUnsafeBytes { bytes in
				if let base = bytes.baseAddress {
					xpc_dictionary_set_data(reply, RelayXPCKeys.payload, base, bytes.count)
				}
			}
			xpc_connection_send_message(connection, reply)
		case .invalidInput(let code):
			sendErrorReply(to: event, on: connection, status: 2, code: code)
		case .serializationFailed(let code):
			sendErrorReply(to: event, on: connection, status: 3, code: code)
		case .internalFailure(let code):
			sendErrorReply(to: event, on: connection, status: 1, code: code)
		case .abiMismatch, .initializationFailed:
			sendErrorReply(to: event, on: connection, status: 1, code: "relay_init_failed")
		}
	}

	private func sendErrorReply(to event: xpc_object_t, on connection: xpc_connection_t, status: UInt64, code: String) {
		guard let reply = xpc_dictionary_create_reply(event) else { return }
		xpc_dictionary_set_uint64(reply, RelayXPCKeys.status, status)
		xpc_dictionary_set_string(reply, RelayXPCKeys.errorCode, code)
		xpc_connection_send_message(connection, reply)
	}
}
