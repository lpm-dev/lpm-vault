import Foundation
import Testing
@testable import LPMVaultRelay

@Suite("Relay core bridge and peer requirements")
struct RelayCoreTests {
	@Test func relayCoreInitializesReportsHealthDrainAndRevokesCleanly() throws {
		let engine = try RelayCoreEngine()
		let healthData = try engine.health()
		let health = try JSONDecoder().decode(RelayHealthSnapshot.self, from: healthData)
		#expect(health.activeSessions == 0)
		#expect(health.pgSessions == 0)
		#expect(health.httpSessions == 0)

		let drained = try engine.checkDrained(leaseId: "lease-test-1")
		#expect(drained.leaseId == "lease-test-1")
		#expect(drained.drained == true)
		#expect(drained.activeSessions == 0)

		let revokeData = try engine.revokeAll()
		let revokeObj = try #require(try JSONSerialization.jsonObject(with: revokeData) as? [String: Any])
		#expect(revokeObj["revokedCount"] as? Int == 0)
	}

	@Test func relayCoreInstallsAndClearsUnixDialCallbackAndRejectsMalformedGrant() throws {
		let engine = try RelayCoreEngine()
		try engine.setUnixDialHandler { _, _, _ in -1 }
		try engine.setUnixDialHandler(nil)

		#expect(throws: RelayCoreError.invalidInput("invalid_frame")) {
			_ = try engine.applyGrant(frame: Data("not-an-lpmf-frame".utf8), listenerFds: [])
		}
	}

	@Test func relayPeerRequirementTargetsExactTeamAndAgentIdentifier() {
		let req = RelayPeerRequirements.agentRequirement
		#expect(req.contains("823S8YKMRW"))
		#expect(req.contains("dev.lpm.vault.agent"))
		#if !DEBUG
			#expect(req.contains("and notarized"))
		#endif
	}
}
