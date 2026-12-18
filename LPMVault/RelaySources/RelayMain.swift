import Darwin
import Foundation
import XPC

private final class RelayServiceHolder: @unchecked Sendable {
	nonisolated(unsafe) static var shared: RelayXPCService?
}

private func handleIncomingRelayPeer(_ peer: xpc_connection_t) {
	RelayServiceHolder.shared?.acceptPeer(peer)
}

@main
enum LPMVaultRelayMain {
	static func main() {
		Darwin.signal(SIGPIPE, SIG_IGN)
		do {
			RelayServiceHolder.shared = try RelayXPCService()
		} catch {
			Darwin._exit(1)
		}
		// XPC delivers peer connections on a background queue; keep the C callback
		// nonisolated so Swift 6 does not insert a MainActor queue assertion.
		xpc_main { @Sendable peer in
			handleIncomingRelayPeer(peer)
		}
	}
}
