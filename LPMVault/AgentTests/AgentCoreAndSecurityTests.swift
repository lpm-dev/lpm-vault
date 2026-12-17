import Darwin
import Foundation
import Testing
@testable import LPMVaultAgent

@Suite("Agent core, peer security, projection, and listener ownership")
struct AgentCoreAndSecurityTests {
	@Test func agentCoreCreatesAndServesStateSnapshotAndLpmfFraming() throws {
		let engine = try AgentCoreEngine()
		let nowMs: UInt64 = 1_800_000_000_000
		let snapData = try engine.stateSnapshot(nowMs: nowMs)
		let snap = try #require(try JSONSerialization.jsonObject(with: snapData) as? [String: Any])
		#expect((snap["windows"] as? [Any])?.isEmpty == true)
		#expect((snap["sessions"] as? [Any])?.isEmpty == true)
		#expect(snap["screenLocked"] as? Bool == false)

		let secret = AgentSecretBytes(copying: Data("super-secret-value-123".utf8))
		let header = try JSONSerialization.data(withJSONObject: ["blobIndex": 1])
		let encoded = AgentLPMFFrame.encode(json: header, blobs: [secret])
		let decoded = try #require(encoded.withUnsafeBytes { AgentLPMFFrame.decode($0) })
		#expect(decoded.blobs.count == 1)
		#expect(decoded.blob(at: 1)?.copiedData() == Data("super-secret-value-123".utf8))
	}

	@Test func agentCoreTracksApprovalWindowAndWindowCopyCacheAndClearsOnSleep() throws {
		let engine = try AgentCoreEngine()
		let nowMs: UInt64 = 1_800_000_000_000
		let homeDigest = String(repeating: "a", count: 64)
		let vaultId = "0123456789abcdef0123456789abcdef"

		let reqObj: [String: Any] = [
			"key": [
				"home": ["homeDigest": homeDigest],
				"vaultId": vaultId,
				"desktopSessionId": "501-100001",
				"environmentClass": "development",
				"appLabel": "Terminal",
				"agentQualifier": "Claude Code",
			],
			"waiterId": "waiter-1",
			"currentGeneration": 1,
		]
		let reqData = try JSONSerialization.data(withJSONObject: reqObj)
		let firstDecisionData = try engine.requestWindow(json: reqData, nowMs: nowMs)
		let firstDecision = try #require(try JSONSerialization.jsonObject(with: firstDecisionData) as? [String: Any])
		let decisionObj = try #require(firstDecision["decision"] as? [String: Any])
		#expect(decisionObj["decision"] as? String == "needs_prompt")
		let promptId = try #require((decisionObj["prompt_id"] as? String) ?? (decisionObj["promptId"] as? String))

		let resolveData = try engine.resolvePrompt(promptId: promptId, approved: true, nowMs: nowMs + 500)
		let resolveObj = try #require(try JSONSerialization.jsonObject(with: resolveData) as? [String: Any])
		let resolved = try #require(resolveObj["resolved"] as? [String: Any])
		let windowId = try #require(resolved["windowId"] as? String)

		// Put and retrieve a window copy matching mdat.
		let putHeader = try JSONSerialization.data(withJSONObject: [
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"desktopSessionId": "501-100001",
			"environmentClass": "development",
			"appLabel": "Terminal",
			"agentQualifier": "Claude Code",
			"generation": 1,
			"windowId": windowId,
			"account": vaultId,
			"mdatFingerprint": "2026-12-16T00:00:00.000Z",
			"payloadBlob": 1,
		])
		let putFrame = AgentLPMFFrame.encode(json: putHeader, blobs: [AgentSecretBytes(copying: Data("{\"environments\":{}}".utf8))])
		let putResp = try engine.windowCopyPut(frame: putFrame, nowMs: nowMs + 600)
		let putObj = try #require(try JSONSerialization.jsonObject(with: putResp) as? [String: Any])
		#expect(putObj["stored"] as? Bool == true)

		let getReq = try JSONSerialization.data(withJSONObject: [
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"desktopSessionId": "501-100001",
			"environmentClass": "development",
			"appLabel": "Terminal",
			"agentQualifier": "Claude Code",
			"generation": 1,
			"windowId": windowId,
			"account": vaultId,
			"mdatFingerprint": "2026-12-16T00:00:00.000Z",
		])
		let getFrame = try engine.windowCopyGet(json: getReq, nowMs: nowMs + 700)
		let getObj = try #require(try JSONSerialization.jsonObject(with: getFrame.json) as? [String: Any])
		#expect(getObj["hit"] as? Bool == true)
		#expect(getFrame.blobs.first?.copiedData() == Data("{\"environments\":{}}".utf8))

		// Sleep clears all approval windows.
		_ = try engine.handleSystemEvent(event: AgentSystemLifecycleEvent.systemWillSleep.rawValue, nowMs: nowMs + 1_000)
		let snapAfterSleepData = try engine.stateSnapshot(nowMs: nowMs + 1_500)
		let snapAfterSleep = try #require(try JSONSerialization.jsonObject(with: snapAfterSleepData) as? [String: Any])
		#expect((snapAfterSleep["windows"] as? [Any])?.isEmpty == true)
	}

	@Test func peerSecurityValidatesCliVersionFloorAndSanitizesLabels() {
		#expect(AgentPeerInspector.validateCliVersion(claimedVersion: "0.91.0", signedVersion: "0.91.0").ok)
		#expect(!AgentPeerInspector.validateCliVersion(claimedVersion: "0.90.0", signedVersion: "0.90.0").ok)
		#expect(!AgentPeerInspector.validateCliVersion(claimedVersion: "0.91.0", signedVersion: "0.90.0").ok)
		#expect(!AgentPeerInspector.validateCliVersion(claimedVersion: "0.92.0", signedVersion: "0.91.0").ok)

		#expect(AgentPeerInspector.sanitizeLabel("Cursor\u{202E}evil\n") == "Cursorevil")
		let reason = AgentApprovalCoordinator.promptReason(
			appLabel: "T3 Code",
			agentQualifier: "Claude Code",
			projectLabel: "my-app",
			environmentClass: "production"
		)
		#expect(reason.contains("Claude Code in T3 Code"))
		#expect(reason.contains("use and update"))
		#expect(reason.contains("production"))
	}

	@Test func blobProjectorStripsUnapprovedEnvironmentClassesAndComputesCrossClassTaint() throws {
		let rawJSON = Data("""
		{
		  "environments": {
		    "development": {
		      "PUBLIC_NOTE": "contains super_prod_secret_999 inside",
		      "PORT": "3000"
		    },
		    "production": {
		      "STRIPE_SECRET_KEY": "super_prod_secret_999",
		      "LOG_LEVEL": "info"
		    }
		  }
		}
		""".utf8)
		let projected = try #require(
			AgentBlobProjector.projectValuesBlob(
				raw: AgentSecretBytes(copying: rawJSON),
				sensitiveEnvironments: [],
				allowedClasses: ["development"]
			)
		)
		#expect(projected.projected == true)
		let obj = try #require(try JSONSerialization.jsonObject(with: projected.data.copiedData()) as? [String: Any])
		let envs = try #require(obj["environments"] as? [String: Any])
		#expect(envs["development"] != nil)
		#expect(envs["production"] == nil)
		#expect(projected.crossClassTaintedKeys == [["development", "PUBLIC_NOTE"]])
	}

	@Test func listenerManagerEnforcesPortBlockAndOwnsAndReleasesLoopbackSockets() throws {
		let manager = AgentListenerManager()
		defer { manager.closeAll() }

		#expect(throws: AgentListenerError.portOutOfRange(5432)) {
			_ = try manager.bindForSession(sessionId: "sess-bad", pgPorts: [5432], httpPort: nil)
		}

		let fds = try manager.bindForSession(sessionId: "sess-ok", pgPorts: [23614], httpPort: 23615)
		#expect(fds.count == 2)
		#expect(manager.listenerFds(forSession: "sess-ok") == fds)

		// Second session shares the HTTP port cleanly without EADDRINUSE.
		let fds2 = try manager.bindForSession(sessionId: "sess-ok-2", pgPorts: [], httpPort: 23615)
		#expect(fds2 == [fds[1]])

		manager.releaseSession("sess-ok")
		// Shared HTTP listener stays alive for sess-ok-2.
		#expect(manager.listenerFds(forSession: "sess-ok-2") == [fds[1]])
		manager.releaseSession("sess-ok-2")
		#expect(manager.listenerFds(forSession: "sess-ok-2").isEmpty)

		// Unallowlisted Unix socket path is refused.
		#expect(manager.dialAllowlistedUnixSocket(sessionId: "sess-none", bindingId: "pg-1", socketPath: "/tmp/.s.PGSQL.5432") == -1)
	}
}
