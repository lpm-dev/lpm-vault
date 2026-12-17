import Darwin
import Dispatch
import Foundation

private final class AgentServiceHolder: @unchecked Sendable {
	nonisolated(unsafe) static var shared: AgentService?
}

@main
enum LPMVaultAgentMain {
	static func main() {
		Darwin.signal(SIGPIPE, SIG_IGN)
		do {
			let service = try AgentService()
			AgentServiceHolder.shared = service
			service.start()
		} catch {
			Darwin._exit(1)
		}
		dispatchMain()
	}
}
