import Foundation

/// Sleeps that end when a test moves `clock` past them and calls `advance`, for the
/// store's timers: locking automatically, and masking shown values again.
actor ManualTimer {
	let clock: LockedTime
	private(set) var requests: [Duration] = []
	private var pending: [(TimeInterval, CheckedContinuation<Void, any Error>)] = []
	private var closed = false

	init(clock: LockedTime) { self.clock = clock }

	func sleep(_ duration: Duration) async throws {
		guard !closed, !Task.isCancelled else { throw CancellationError() }
		requests.append(duration)
		let components = duration.components
		let deadline = clock.value + Double(components.seconds) + Double(components.attoseconds) / 1e18
		try await withCheckedThrowingContinuation { continuation in pending.append((deadline, continuation)) }
	}

	func advance() {
		let ready = pending.filter { $0.0 <= clock.value }
		pending.removeAll { $0.0 <= clock.value }
		for (_, continuation) in ready { continuation.resume() }
	}

	func finish() {
		closed = true
		let old = pending
		pending.removeAll()
		for (_, continuation) in old { continuation.resume(throwing: CancellationError()) }
	}
}
