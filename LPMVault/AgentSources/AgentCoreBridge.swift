import Darwin
import Foundation
import LPMAgentCore

/// Locked-memory (`mlock`), zero-on-deinit secret byte container for Agent internals.
final class AgentSecretBytes: @unchecked Sendable {
	private var storage: UnsafeMutableRawBufferPointer
	private var locked: Bool

	var count: Int { storage.count }
	var isEmpty: Bool { storage.isEmpty }

	init(_ bytes: UnsafeRawBufferPointer) {
		if bytes.isEmpty {
			self.storage = UnsafeMutableRawBufferPointer(start: nil, count: 0)
			self.locked = false
			return
		}
		let raw = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 1)
		raw.copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
		self.storage = UnsafeMutableRawBufferPointer(start: raw, count: bytes.count)
		self.locked = (Darwin.mlock(raw, bytes.count) == 0)
	}

	convenience init(copying data: Data) {
		let bytes = data.withUnsafeBytes { AgentSecretBytes($0) }
		self.init(bytes)
	}

	private init(_ other: AgentSecretBytes) {
		if other.storage.isEmpty {
			self.storage = UnsafeMutableRawBufferPointer(start: nil, count: 0)
			self.locked = false
			return
		}
		let count = other.storage.count
		let raw = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 1)
		raw.copyMemory(from: other.storage.baseAddress!, byteCount: count)
		self.storage = UnsafeMutableRawBufferPointer(start: raw, count: count)
		self.locked = (Darwin.mlock(raw, count) == 0)
	}

	deinit {
		if let base = storage.baseAddress, storage.count > 0 {
			_ = memset_s(base, storage.count, 0, storage.count)
			if locked {
				_ = Darwin.munlock(base, storage.count)
			}
			base.deallocate()
		}
	}

	func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
		try body(UnsafeRawBufferPointer(storage))
	}

	func copiedData() -> Data {
		withUnsafeBytes { buf in
			guard let base = buf.baseAddress, buf.count > 0 else { return Data() }
			return Data(bytes: base, count: buf.count)
		}
	}
}

/// Binary `"LPMF"` v1 frame encoder and decoder keeping secret blobs out of JSON.
enum AgentLPMFFrame {
	static let magic: [UInt8] = [0x4C, 0x50, 0x4D, 0x46]
	static let version: UInt8 = 1
	static let maxBlobs = 256

	struct Decoded: @unchecked Sendable {
		let json: Data
		let blobs: [AgentSecretBytes]

		/// Looks up a 1-based blob index as encoded by `"LPMF"` v1 frames.
		func blob(at oneBasedIndex: Int) -> AgentSecretBytes? {
			guard oneBasedIndex >= 1, oneBasedIndex <= blobs.count else { return nil }
			return blobs[oneBasedIndex - 1]
		}
	}

	static func encode(json: Data, blobs: [AgentSecretBytes]) -> AgentSecretBytes {
		// LPMF v1: "LPMF" || u8 version=1 || u32be (1 + blobs.count) || u32be jsonLen || json || (u32be len || bytes)*
		var total = 4 + 1 + 4 + 4 + json.count
		for blob in blobs {
			total += 4 + blob.count
		}
		var buffer = [UInt8](repeating: 0, count: total)
		defer {
			buffer.withUnsafeMutableBytes { raw in
				if let base = raw.baseAddress, raw.count > 0 {
					_ = memset_s(base, raw.count, 0, raw.count)
				}
			}
		}
		var offset = 0
		func appendBytes(_ src: UnsafeRawBufferPointer) {
			guard !src.isEmpty, let base = src.baseAddress else { return }
			buffer.withUnsafeMutableBytes { dst in
				dst.baseAddress!.advanced(by: offset).copyMemory(from: base, byteCount: src.count)
			}
			offset += src.count
		}
		func appendU32(_ value: UInt32) {
			var be = value.bigEndian
			withUnsafeBytes(of: &be) { appendBytes($0) }
		}

		magic.withUnsafeBytes { appendBytes($0) }
		var ver = version
		withUnsafeBytes(of: &ver) { appendBytes($0) }
		appendU32(UInt32(1 + blobs.count))
		appendU32(UInt32(json.count))
		json.withUnsafeBytes { appendBytes($0) }
		for blob in blobs {
			appendU32(UInt32(blob.count))
			blob.withUnsafeBytes { appendBytes($0) }
		}

		return buffer.withUnsafeBytes { AgentSecretBytes($0) }
	}

	static func decode(_ bytes: UnsafeRawBufferPointer) -> Decoded? {
		guard bytes.count >= 13 else { return nil }
		for i in 0..<4 where bytes[i] != magic[i] {
			return nil
		}
		guard bytes[4] == version else { return nil }
		func readU32(at idx: Int) -> UInt32 {
			(UInt32(bytes[idx]) << 24)
				| (UInt32(bytes[idx + 1]) << 16)
				| (UInt32(bytes[idx + 2]) << 8)
				| UInt32(bytes[idx + 3])
		}
		let fieldCount = Int(readU32(at: 5))
		guard fieldCount >= 1, (fieldCount - 1) <= maxBlobs else { return nil }
		var cursor = 9
		guard cursor + 4 <= bytes.count else { return nil }
		let jsonLen = Int(readU32(at: cursor))
		cursor += 4
		guard cursor + jsonLen <= bytes.count else { return nil }
		let jsonData = Data(bytes: bytes.baseAddress!.advanced(by: cursor), count: jsonLen)
		cursor += jsonLen
		let blobCount = fieldCount - 1
		var blobs: [AgentSecretBytes] = []
		blobs.reserveCapacity(blobCount)
		for _ in 0..<blobCount {
			guard cursor + 4 <= bytes.count else { return nil }
			let len = Int(readU32(at: cursor))
			cursor += 4
			guard cursor + len <= bytes.count else { return nil }
			let slice = UnsafeRawBufferPointer(
				start: bytes.baseAddress!.advanced(by: cursor),
				count: len
			)
			blobs.append(AgentSecretBytes(slice))
			cursor += len
		}
		guard cursor == bytes.count else { return nil }
		return Decoded(json: jsonData, blobs: blobs)
	}
}

enum AgentCoreError: Error, Equatable, Sendable {
	case abiMismatch(expected: UInt32, actual: UInt32)
	case initializationFailed
	case invalidInput(String)
	case serializationFailed(String)
	case internalFailure(String)
	case refused(Data)
}

/// Thread-safe Swift owner around an opaque `LPMAgentHandle`.
final class AgentCoreEngine: @unchecked Sendable {
	private let handle: OpaquePointer

	init() throws(AgentCoreError) {
		let abi = lpm_agent_abi_version()
		guard abi == LPM_AGENT_CORE_ABI_VERSION else {
			throw .abiMismatch(expected: LPM_AGENT_CORE_ABI_VERSION, actual: abi)
		}
		guard let raw = lpm_agent_create() else {
			throw .initializationFailed
		}
		self.handle = raw
	}

	deinit {
		lpm_agent_destroy(handle)
	}

	func tick(nowMs: UInt64) throws(AgentCoreError) -> Data {
		try consumeJSONResult(lpm_agent_tick(handle, nowMs))
	}

	func stateSnapshot(nowMs: UInt64) throws(AgentCoreError) -> Data {
		try consumeJSONResult(lpm_agent_state_snapshot(handle, nowMs))
	}

	func exportPersistentState() throws(AgentCoreError) -> Data {
		try consumeJSONResult(lpm_agent_export_persistent_state(handle))
	}

	func importPersistentState(json: Data) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_import_persistent_state(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
		}
		return try consumeJSONResult(result)
	}

	func handleManage(json: Data, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_handle_manage(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func handleSystemEvent(event: String, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let json: Data
		do {
			json = try JSONEncoder().encode(["event": event])
		} catch {
			throw .serializationFailed("encode_system_event_failed")
		}
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_handle_system_event(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func requestWindow(json: Data, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_request_window(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func resolvePrompt(promptId: String, approved: Bool, nowMs: UInt64) throws(AgentCoreError) -> Data {
		struct Input: Encodable {
			let promptId: String
			let approved: Bool
		}
		let json: Data
		do {
			json = try JSONEncoder().encode(Input(promptId: promptId, approved: approved))
		} catch {
			throw .serializationFailed("encode_resolve_prompt_failed")
		}
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_resolve_prompt(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func cancelWaiter(waiterId: String) throws(AgentCoreError) -> Data {
		let json: Data
		do {
			json = try JSONEncoder().encode(["waiterId": waiterId])
		} catch {
			throw .serializationFailed("encode_cancel_waiter_failed")
		}
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_cancel_waiter(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
		}
		return try consumeJSONResult(result)
	}

	func renewSession(json: Data, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_renew_session(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func closeSession(json: Data, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_close_session(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func sessionStatus(json: Data, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_session_status(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func querySessionLog(json: Data) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_query_session_log(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
		}
		return try consumeJSONResult(result)
	}

	func recordRelayEvent(json: Data, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_record_relay_event(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func abortFailedOpen(sessionId: String) throws(AgentCoreError) -> Data {
		let json: Data
		do {
			json = try JSONEncoder().encode(["sessionId": sessionId])
		} catch {
			throw .serializationFailed("encode_abort_failed")
		}
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_abort_failed_open(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
		}
		return try consumeJSONResult(result)
	}

	func validateBatch(json: Data, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_validate_batch(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func recordReplay(json: Data, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_record_replay(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func openSession(frame: AgentSecretBytes, nowMs: UInt64) throws(AgentCoreError) -> AgentLPMFFrame.Decoded {
		let result: LPMAgentResult = frame.withUnsafeBytes { bytes in
			lpm_agent_open_session(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeFrameResult(result)
	}

	func synthesizeRelayRegrants(nowMs: UInt64) throws(AgentCoreError) -> AgentLPMFFrame.Decoded {
		try consumeFrameResult(lpm_agent_synthesize_relay_regrants(handle, nowMs))
	}

	func lockedCachePut(frame: AgentSecretBytes, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = frame.withUnsafeBytes { bytes in
			lpm_agent_locked_cache_put(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func lockedCacheGet(json: Data, nowMs: UInt64) throws(AgentCoreError) -> AgentLPMFFrame.Decoded {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_locked_cache_get(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeFrameResult(result)
	}

	func windowCopyPut(frame: AgentSecretBytes, nowMs: UInt64) throws(AgentCoreError) -> Data {
		let result: LPMAgentResult = frame.withUnsafeBytes { bytes in
			lpm_agent_window_copy_put(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeJSONResult(result)
	}

	func windowCopyGet(json: Data, nowMs: UInt64) throws(AgentCoreError) -> AgentLPMFFrame.Decoded {
		let result: LPMAgentResult = json.withUnsafeBytes { bytes in
			lpm_agent_window_copy_get(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nowMs)
		}
		return try consumeFrameResult(result)
	}

	private func consumeJSONResult(_ result: LPMAgentResult) throws(AgentCoreError) -> Data {
		defer { lpm_agent_release(result) }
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

	private func consumeFrameResult(_ result: LPMAgentResult) throws(AgentCoreError) -> AgentLPMFFrame.Decoded {
		defer { lpm_agent_release(result) }
		let code = result.error_code.map { String(cString: $0) } ?? "unknown_error"
		switch result.status {
		case 0:
			guard let ptr = result.data, result.data_len > 0 else {
				throw .internalFailure("empty_frame_result")
			}
			let raw = UnsafeRawBufferPointer(start: ptr, count: result.data_len)
			guard let decoded = AgentLPMFFrame.decode(raw) else {
				throw .internalFailure("invalid_frame_result")
			}
			return decoded
		case 2:
			throw .invalidInput(code)
		case 3:
			throw .serializationFailed(code)
		case 5:
			let payload = (result.data != nil && result.data_len > 0)
				? Data(bytes: result.data!, count: result.data_len)
				: Data()
			throw .refused(payload)
		default:
			throw .internalFailure(code)
		}
	}
}
