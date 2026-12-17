import Darwin
import Foundation
import XPC

private final class RelayServiceHolder: @unchecked Sendable {
	nonisolated(unsafe) static var shared: RelayXPCService?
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
		xpc_main { peer in
			RelayServiceHolder.shared?.acceptPeer(peer)
		}
	}
}
