import Darwin
import Foundation
import LPMRelayCore

enum RelayPeerRequirements {
	static let teamID = "823S8YKMRW"
	static let agentBundleID = "dev.lpm.vault.agent"

	#if DEBUG
		static let agentRequirement =
			"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"823S8YKMRW\" and identifier \"dev.lpm.vault.agent\""
	#else
		static let agentRequirement =
			"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"823S8YKMRW\" and identifier \"dev.lpm.vault.agent\" and notarized"
	#endif
}

enum RelayCoreError: Error, Equatable, Sendable {
	case abiMismatch(expected: UInt32, actual: UInt32)
	case initializationFailed
	case invalidInput(String)
	case serializationFailed(String)
	case internalFailure(String)
	case refused(Data)
}

struct RelayDrainedStatus: Codable, Equatable, Sendable {
	let leaseId: String
	let drained: Bool
	let activeSessions: UInt32
}

struct RelayHealthSnapshot: Codable, Equatable, Sendable {
	let activeSessions: UInt32
	let schedulingPriority: Int32?
	let relayThrottled: Bool
	let pgSessions: UInt32
	let httpSessions: UInt32
}

/// Thread-safe Swift owner around an opaque `LPMRelayHandle`.
final class RelayCoreEngine: @unchecked Sendable {
	private let handle: OpaquePointer
	private let dialCallbackBoxLock = NSLock()
	private var dialCallback: (@Sendable (String, String, String) -> Int32)?

	init() throws(RelayCoreError) {
		let abi = lpm_relay_abi_version()
		guard abi == LPM_RELAY_CORE_ABI_VERSION else {
			throw .abiMismatch(expected: LPM_RELAY_CORE_ABI_VERSION, actual: abi)
		}
		guard let raw = lpm_relay_create() else {
			throw .initializationFailed
		}
		self.handle = raw
	}

	deinit {
		let clearResult = lpm_relay_set_unix_dial_callback(handle, nil, nil)
		lpm_relay_release(clearResult)
		lpm_relay_destroy(handle)
	}

	func setUnixDialHandler(_ handler: (@Sendable (String, String, String) -> Int32)?) throws(RelayCoreError) {
		dialCallbackBoxLock.withLock {
			dialCallback = handler
		}
		let result: LPMRelayResult
		if handler != nil {
			let userData = Unmanaged.passUnretained(self).toOpaque()
			result = lpm_relay_set_unix_dial_callback(handle, relayUnixDialTrampoline, userData)
		} else {
			result = lpm_relay_set_unix_dial_callback(handle, nil, nil)
		}
		_ = try consumeResult(result)
	}

	fileprivate func invokeUnixDial(sessionId: String, bindingId: String, socketPath: String) -> Int32 {
		let handler = dialCallbackBoxLock.withLock { dialCallback }
		guard let handler else { return -1 }
		return handler(sessionId, bindingId, socketPath)
	}

	func applyGrant(frame: Data, listenerFds: [Int32]) throws(RelayCoreError) -> Data {
		let result: LPMRelayResult = frame.withUnsafeBytes { frameBytes in
			let framePtr = frameBytes.bindMemory(to: UInt8.self).baseAddress
			return listenerFds.withUnsafeBufferPointer { fdBuf in
				lpm_relay_apply_grant(handle, framePtr, frameBytes.count, fdBuf.baseAddress, fdBuf.count)
			}
		}
		return try consumeResult(result)
	}

	func applyGrant(frameBytes: UnsafeRawBufferPointer, listenerFds: [Int32]) throws(RelayCoreError) -> Data {
		let framePtr = frameBytes.bindMemory(to: UInt8.self).baseAddress
		let result: LPMRelayResult = listenerFds.withUnsafeBufferPointer { fdBuf in
			lpm_relay_apply_grant(handle, framePtr, frameBytes.count, fdBuf.baseAddress, fdBuf.count)
		}
		return try consumeResult(result)
	}

	func revokeSession(requestJSON: Data) throws(RelayCoreError) -> Data {
		let result: LPMRelayResult = requestJSON.withUnsafeBytes { bytes in
			lpm_relay_revoke_session(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
		}
		return try consumeResult(result)
	}

	func revokeAll() throws(RelayCoreError) -> Data {
		try consumeResult(lpm_relay_revoke_all(handle))
	}

	func cancelQueries(requestJSON: Data) throws(RelayCoreError) -> Data {
		let result: LPMRelayResult = requestJSON.withUnsafeBytes { bytes in
			lpm_relay_cancel_queries(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
		}
		return try consumeResult(result)
	}

	func health() throws(RelayCoreError) -> Data {
		try consumeResult(lpm_relay_health(handle))
	}

	func pollEvents(maxEvents: UInt32 = 256) throws(RelayCoreError) -> Data {
		try consumeResult(lpm_relay_poll_events(handle, maxEvents))
	}

	func checkDrained(leaseId: String) throws(RelayCoreError) -> RelayDrainedStatus {
		let payload: Data
		do {
			payload = try JSONEncoder().encode(["leaseId": leaseId])
		} catch {
			throw .serializationFailed("encode_lease_request_failed")
		}
		let responseData = try checkDrainedRaw(requestJSON: payload)
		do {
			return try JSONDecoder().decode(RelayDrainedStatus.self, from: responseData)
		} catch {
			throw .serializationFailed("decode_lease_response_failed")
		}
	}

	func checkDrainedRaw(requestJSON: Data) throws(RelayCoreError) -> Data {
		let result: LPMRelayResult = requestJSON.withUnsafeBytes { bytes in
			lpm_relay_check_drained(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
		}
		return try consumeResult(result)
	}

	private func consumeResult(_ result: LPMRelayResult) throws(RelayCoreError) -> Data {
		defer { lpm_relay_release(result) }
		let payload: Data
		if let ptr = result.data, result.data_len > 0 {
			payload = Data(bytes: ptr, count: result.data_len)
		} else {
			payload = Data()
		}
		let code = result.error_code.map { String(cString: $0) } ?? "unknown_error"
		switch result.status {
		case 0:
			return payload
		case 2:
			throw .invalidInput(code)
		case 3:
			throw .serializationFailed(code)
		case 5:
			throw .refused(payload)
		default:
			throw .internalFailure(code)
		}
	}
}

private func relayUnixDialTrampoline(
	userData: UnsafeMutableRawPointer?,
	sessionId: UnsafePointer<CChar>?,
	bindingId: UnsafePointer<CChar>?,
	socketPath: UnsafePointer<CChar>?
) -> Int32 {
	guard let userData, let sessionId, let bindingId, let socketPath else {
		return -1
	}
	let engine = Unmanaged<RelayCoreEngine>.fromOpaque(userData).takeUnretainedValue()
	return engine.invokeUnixDial(
		sessionId: String(cString: sessionId),
		bindingId: String(cString: bindingId),
		socketPath: String(cString: socketPath)
	)
}
