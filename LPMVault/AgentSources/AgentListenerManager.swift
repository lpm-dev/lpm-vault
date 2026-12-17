import Darwin
import Foundation

enum AgentListenerError: Error, Equatable, Sendable {
	case portOutOfRange(UInt16)
	case bindFailed(port: UInt16, errno: Int32)
	case listenFailed(port: UInt16, errno: Int32)
	case portAlreadyInUse(UInt16)
}

/// Owns loopback TCP listeners bound by the Agent in `23552..=23615` so Relay
/// restarts receive the exact same descriptors via `xpc_fd_create` without
/// losing ports or hitting `EADDRINUSE`. Also dials allowlisted local
/// Unix-domain PostgreSQL sockets on behalf of the sandboxed Relay.
final class AgentListenerManager: @unchecked Sendable {
	static let portBlockStart: UInt16 = 23552
	static let portBlockEnd: UInt16 = 23615

	private struct SharedHttpListener {
		let fd: Int32
		var sessionIds: Set<String>
	}

	private let lock = NSLock()
	private var pgListenersBySession: [String: [UInt16: Int32]] = [:]
	private var sharedHttpListenersByPort: [UInt16: SharedHttpListener] = [:]
	private var httpPortBySession: [String: UInt16] = [:]
	private var allowedUnixSocketsBySession: [String: [String: String]] = [:]

	deinit {
		closeAll()
	}

	static func isInPortBlock(_ port: UInt16) -> Bool {
		port >= portBlockStart && port <= portBlockEnd
	}

	/// Ensures all listening sockets for `sessionId` are bound and owned by the
	/// Agent, returning caller-owned `F_DUPFD_CLOEXEC` duplicate descriptors
	/// created under the lock so concurrent `releaseSession`/`closeAll` cannot
	/// cause an FD use-after-close or reuse race before `xpc_fd_create`.
	/// Callers MUST close every returned descriptor after wrapping it.
	func bindForSession(
		sessionId: String,
		pgPorts: [UInt16],
		httpPort: UInt16?,
		allowResumeReusePorts: Set<UInt16> = [],
		unixSocketBindings: [String: String] = [:]
	) throws(AgentListenerError) -> [Int32] {
		for port in pgPorts where !Self.isInPortBlock(port) {
			throw .portOutOfRange(port)
		}
		if let httpPort, !Self.isInPortBlock(httpPort) {
			throw .portOutOfRange(httpPort)
		}

		// Probe resume-reuse ports outside the lock so live Unix-socket dialing
		// never waits behind a loopback connect/poll timeout.
		for port in pgPorts where allowResumeReusePorts.contains(port) {
			let alreadyOwned: Bool = lock.withLock { pgListenersBySession[sessionId]?[port] != nil }
			if !alreadyOwned && Self.isLoopbackPortListening(port: port) {
				throw .portAlreadyInUse(port)
			}
		}

		lock.lock()
		defer { lock.unlock() }

		var newlyBoundPg: [UInt16: Int32] = [:]
		var newlyBoundHttp: (port: UInt16, fd: Int32)?

		do {
			for port in pgPorts {
				if let existing = pgListenersBySession[sessionId]?[port] {
					newlyBoundPg[port] = existing
				} else {
					let allowReuse = allowResumeReusePorts.contains(port)
					let fd = try Self.createLoopbackListener(port: port, allowReuse: allowReuse)
					newlyBoundPg[port] = fd
				}
			}

			var ownedFds = pgPorts.compactMap { newlyBoundPg[$0] }

			if let httpPort {
				if var shared = sharedHttpListenersByPort[httpPort] {
					shared.sessionIds.insert(sessionId)
					sharedHttpListenersByPort[httpPort] = shared
					httpPortBySession[sessionId] = httpPort
					ownedFds.append(shared.fd)
				} else {
					let fd = try Self.createLoopbackListener(port: httpPort, allowReuse: false)
					newlyBoundHttp = (httpPort, fd)
					sharedHttpListenersByPort[httpPort] = SharedHttpListener(fd: fd, sessionIds: [sessionId])
					httpPortBySession[sessionId] = httpPort
					ownedFds.append(fd)
				}
			}

			var dupFds: [Int32] = []
			dupFds.reserveCapacity(ownedFds.count)
			for fd in ownedFds {
				let dup = fcntl(fd, F_DUPFD_CLOEXEC, 0)
				guard dup >= 0 else {
					let err = errno
					for d in dupFds { Darwin.close(d) }
					throw AgentListenerError.bindFailed(port: httpPort ?? pgPorts.first ?? 0, errno: err)
				}
				dupFds.append(dup)
			}

			pgListenersBySession[sessionId] = newlyBoundPg
			if !unixSocketBindings.isEmpty {
				allowedUnixSocketsBySession[sessionId] = unixSocketBindings
			}
			return dupFds
		} catch let error as AgentListenerError {
			let priorPg = pgListenersBySession[sessionId] ?? [:]
			for (port, fd) in newlyBoundPg where priorPg[port] != fd {
				Darwin.close(fd)
			}
			if let newlyBoundHttp {
				sharedHttpListenersByPort.removeValue(forKey: newlyBoundHttp.port)
				httpPortBySession.removeValue(forKey: sessionId)
				Darwin.close(newlyBoundHttp.fd)
			}
			throw error
		} catch {
			let priorPg = pgListenersBySession[sessionId] ?? [:]
			for (port, fd) in newlyBoundPg where priorPg[port] != fd {
				Darwin.close(fd)
			}
			if let newlyBoundHttp {
				sharedHttpListenersByPort.removeValue(forKey: newlyBoundHttp.port)
				httpPortBySession.removeValue(forKey: sessionId)
				Darwin.close(newlyBoundHttp.fd)
			}
			throw .bindFailed(port: httpPort ?? pgPorts.first ?? 0, errno: EIO)
		}
	}

	/// Returns caller-owned `F_DUPFD_CLOEXEC` duplicate descriptors for an active
	/// session created under the lock so a restarted Relay can be re-granted the
	/// exact same listening sockets without FD use-after-close races.
	/// Callers MUST close every returned descriptor after wrapping it.
	func listenerFds(forSession sessionId: String) -> [Int32] {
		lock.withLock {
			var ownedFds: [Int32] = []
			if let pg = pgListenersBySession[sessionId] {
				for port in pg.keys.sorted() {
					if let fd = pg[port] {
						ownedFds.append(fd)
					}
				}
			}
			if let httpPort = httpPortBySession[sessionId],
				let shared = sharedHttpListenersByPort[httpPort]
			{
				ownedFds.append(shared.fd)
			}
			var dupFds: [Int32] = []
			dupFds.reserveCapacity(ownedFds.count)
			for fd in ownedFds {
				let dup = fcntl(fd, F_DUPFD_CLOEXEC, 0)
				guard dup >= 0 else {
					for d in dupFds { Darwin.close(d) }
					return []
				}
				dupFds.append(dup)
			}
			return dupFds
		}
	}

	func releaseSession(_ sessionId: String) {
		lock.withLock {
			if let pg = pgListenersBySession.removeValue(forKey: sessionId) {
				for fd in pg.values {
					Darwin.close(fd)
				}
			}
			if let httpPort = httpPortBySession.removeValue(forKey: sessionId),
				var shared = sharedHttpListenersByPort[httpPort]
			{
				shared.sessionIds.remove(sessionId)
				if shared.sessionIds.isEmpty {
					sharedHttpListenersByPort.removeValue(forKey: httpPort)
					Darwin.close(shared.fd)
				} else {
					sharedHttpListenersByPort[httpPort] = shared
				}
			}
			allowedUnixSocketsBySession.removeValue(forKey: sessionId)
		}
	}

	func closeAll() {
		lock.withLock {
			for pg in pgListenersBySession.values {
				for fd in pg.values {
					Darwin.close(fd)
				}
			}
			pgListenersBySession.removeAll()
			for shared in sharedHttpListenersByPort.values {
				Darwin.close(shared.fd)
			}
			sharedHttpListenersByPort.removeAll()
			httpPortBySession.removeAll()
			allowedUnixSocketsBySession.removeAll()
		}
	}

	/// Dials a local Unix-domain PostgreSQL upstream socket ONLY if
	/// `(sessionId, bindingId, socketPath)` exactly matches an active binding.
	func dialAllowlistedUnixSocket(sessionId: String, bindingId: String, socketPath: String) -> Int32 {
		let allowed: Bool = lock.withLock {
			allowedUnixSocketsBySession[sessionId]?[bindingId] == socketPath
		}
		guard allowed, socketPath.hasPrefix("/"), !socketPath.contains("\0") else {
			return -1
		}
		return Self.connectUnixSocket(path: socketPath)
	}

	private static func createLoopbackListener(port: UInt16, allowReuse: Bool) throws(AgentListenerError) -> Int32 {
		let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
		guard fd >= 0 else {
			throw .bindFailed(port: port, errno: errno)
		}
		_ = fcntl(fd, F_SETFD, FD_CLOEXEC)

		if allowReuse {
			var one: Int32 = 1
			_ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
		}

		var addr = sockaddr_in()
		addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
		addr.sin_family = sa_family_t(AF_INET)
		addr.sin_port = port.bigEndian
		addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

		let bindRc = withUnsafePointer(to: &addr) { ptr in
			ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
				Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
			}
		}
		guard bindRc == 0 else {
			let err = errno
			Darwin.close(fd)
			throw .bindFailed(port: port, errno: err)
		}

		guard Darwin.listen(fd, 128) == 0 else {
			let err = errno
			Darwin.close(fd)
			throw .listenFailed(port: port, errno: err)
		}
		return fd
	}

	private static func isLoopbackPortListening(port: UInt16) -> Bool {
		let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
		guard fd >= 0 else { return true }
		defer { Darwin.close(fd) }
		_ = fcntl(fd, F_SETFD, FD_CLOEXEC)
		let flags = fcntl(fd, F_GETFL, 0)
		if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

		var addr = sockaddr_in()
		addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
		addr.sin_family = sa_family_t(AF_INET)
		addr.sin_port = port.bigEndian
		addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

		let rc = withUnsafePointer(to: &addr) { ptr in
			ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
				Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
			}
		}
		if rc == 0 { return true }
		guard errno == EINPROGRESS else { return false }
		var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
		let pollRc = Self.pollWithRetry(&pfd, timeoutMs: 100)
		guard pollRc > 0 else { return false }
		var soError: Int32 = 0
		var soLen = socklen_t(MemoryLayout<Int32>.size)
		guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen) == 0 else { return false }
		return soError == 0
	}

	private static func connectUnixSocket(path: String) -> Int32 {
		let utf8 = Array(path.utf8)
		var addr = sockaddr_un()
		let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
		guard utf8.count < maxLen else { return -1 }

		let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
		guard fd >= 0 else { return -1 }
		_ = fcntl(fd, F_SETFD, FD_CLOEXEC)
		let flags = fcntl(fd, F_GETFL, 0)
		if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

		addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
		addr.sun_family = sa_family_t(AF_UNIX)
		withUnsafeMutableBytes(of: &addr.sun_path) { raw in
			raw.initializeMemory(as: UInt8.self, repeating: 0)
			for (idx, byte) in utf8.enumerated() {
				raw[idx] = byte
			}
		}

		let rc = withUnsafePointer(to: &addr) { ptr in
			ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
				Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
			}
		}
		if rc != 0 {
			if errno != EINPROGRESS {
				Darwin.close(fd)
				return -1
			}
			var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
			let pollRc = Self.pollWithRetry(&pfd, timeoutMs: 2_000)
			var soError: Int32 = 0
			var soLen = socklen_t(MemoryLayout<Int32>.size)
			guard pollRc > 0,
				getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen) == 0,
				soError == 0
			else {
				Darwin.close(fd)
				return -1
			}
		}
		if flags >= 0 { _ = fcntl(fd, F_SETFL, flags) }
		return fd
	}

	private static func pollWithRetry(_ pfd: inout pollfd, timeoutMs: Int32) -> Int32 {
		let deadline = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0, timeoutMs)) * 1_000_000
		while true {
			let now = DispatchTime.now().uptimeNanoseconds
			let remainingMs: Int32 = now >= deadline ? 0 : Int32(min(UInt64(Int32.max), (deadline - now) / 1_000_000))
			let rc = Darwin.poll(&pfd, 1, remainingMs)
			if rc < 0 && errno == EINTR && remainingMs > 0 {
				continue
			}
			return rc
		}
	}
}
