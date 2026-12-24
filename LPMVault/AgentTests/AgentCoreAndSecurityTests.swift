import Darwin
import Foundation
import LocalAuthentication
import Security
import Testing
import XPC
@testable import LPMVaultAgent

@Suite("Agent core, peer security, projection, and listener ownership", .serialized)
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
			environmentClass: "production",
			environments: ["production"]
		)
		#expect(reason.contains("Claude Code in T3 Code"))
		#expect(reason.contains("PRODUCTION"))
		#expect(reason.contains("my-app"))
		#expect(reason.contains("up to 8 hours (until unused for 30 minutes)"))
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
		defer { for fd in fds { Darwin.close(fd) } }
		#expect(fds.count == 2)
		let reFds = manager.listenerFds(forSession: "sess-ok")
		defer { for fd in reFds { Darwin.close(fd) } }
		#expect(reFds.count == 2)

		// Second session shares the HTTP port cleanly without EADDRINUSE.
		let fds2 = try manager.bindForSession(sessionId: "sess-ok-2", pgPorts: [], httpPort: 23615)
		defer { for fd in fds2 { Darwin.close(fd) } }
		#expect(fds2.count == 1)

		manager.releaseSession("sess-ok")
		// Shared HTTP listener stays alive for sess-ok-2.
		let afterRelease = manager.listenerFds(forSession: "sess-ok-2")
		defer { for fd in afterRelease { Darwin.close(fd) } }
		#expect(afterRelease.count == 1)
		manager.releaseSession("sess-ok-2")
		#expect(manager.listenerFds(forSession: "sess-ok-2").isEmpty)

		// Unallowlisted Unix socket path is refused.
		#expect(manager.dialAllowlistedUnixSocket(sessionId: "sess-none", bindingId: "pg-1", socketPath: "/tmp/.s.PGSQL.5432") == -1)
	}

	@Test func validateBatchAcceptsEncodedExistingMarkerStatesAgainstRustCore() throws {
		let engine = try AgentCoreEngine()
		let nowMs: UInt64 = 1_800_000_000_000
		let homeDigest = String(repeating: "b", count: 64)
		let vaultId = "0123456789abcdef0123456789abcdef"

		func runValidation(existingMarker: [String: Any]) throws -> [String: Any] {
			let payload: [String: Any] = [
				"request": [
					"home": ["homeDigest": homeDigest],
					"vaultId": vaultId,
					"mode": "normal",
					"operations": [
						[
							"op": "read_data",
							"account": vaultId,
							"include_access": true,
							"environments": ["kind": "named", "names": ["default"]],
						]
					],
				],
				"scope": [
					"vaultId": vaultId,
					"valuesRequireApproval": false,
					"allowedStageAccounts": [],
					"existingMarker": existingMarker,
				],
			]
			let data = try JSONSerialization.data(withJSONObject: payload)
			let respData = try engine.validateBatch(json: data, nowMs: nowMs)
			return try #require(try JSONSerialization.jsonObject(with: respData) as? [String: Any])
		}

		let absentResp = try runValidation(existingMarker: AgentService.encodeExistingMarkerState(.success(nil)))
		#expect(absentResp["valid"] as? Bool == true)

		let presentBytes = AgentSecretBytes(copying: Data("{\"version\":1}".utf8))
		let presentResp = try runValidation(existingMarker: AgentService.encodeExistingMarkerState(.success(presentBytes)))
		#expect(presentResp["valid"] as? Bool == true)

		let unknownResp = try runValidation(existingMarker: AgentService.encodeExistingMarkerState(.failure(.macLocked)))
		#expect(unknownResp["valid"] as? Bool == true)
	}

	@Test func canonicalProjectBindingsOpenSessionSucceedsAgainstRustCore() throws {
		let engine = try AgentCoreEngine()
		let nowMs: UInt64 = 1_800_000_000_000
		let homeDigest = String(repeating: "c", count: 64)
		let vaultId = "0123456789abcdef0123456789abcdef"

		let canonicalBindings: [[String: Any]] = [
			[
				"id": "pg-primary",
				"generation": 1,
				"environment": "default",
				"key": "DATABASE_URL",
				"label": "Primary DB",
				"hiddenForm": "postgres://app@db.example.com:5432/app",
				"placeholderShape": "postgresql://lpm:***@127.0.0.1:0/app",
				"state": ["status": "active"],
				"policy": [
					"maxLifetimeSecs": 3600,
					"maxConnections": 16,
				],
				"spec": [
					"kind": "postgresql",
					"host": "db.example.com",
					"port": 5432,
					"database": "app",
					"user": "app",
					"provider": "generic",
					"mode": "direct",
					"urlSyntax": "uri",
					"keptParams": [:],
					"upstreamAuth": "scram",
					"requireChannelBinding": false,
					"plaintextLoopback": false,
					"allowLocalVmBridgePlaintext": false,
					"trust": ["kind": "bundled-roots"],
				],
			],
			[
				"id": "http-openai",
				"generation": 1,
				"environment": "default",
				"key": "OPENAI_API_KEY",
				"label": "OpenAI",
				"hiddenForm": "sk-...",
				"placeholderShape": "sk-lpm-***",
				"state": ["status": "active"],
				"policy": [
					"maxLifetimeSecs": 3600,
					"maxConnections": 32,
				],
				"spec": [
					"kind": "http",
					"presetId": "openai",
					"hosts": ["api.openai.com"],
					"placements": [["kind": "authorization-bearer"]],
					"pathPolicy": ["mode": "deny-list", "denied": [["methods": [], "pathPrefix": "/v1/organization/admin_api_keys", "exact": false]]],
					"placeholder": ["kind": "prefixed", "prefix": "sk-", "charset": "alphanumeric", "length": 32],
					"isAdminClass": false,
					"redactResponseFields": [],
				],
			],
		]

		let credRecordJSON = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 1,
			"vaultId": vaultId,
			"generation": 1,
			"credentials": [
				"pg-primary": Data("pg-secret-pw".utf8).base64EncodedString(),
				"http-openai": Data(("sk-" + "live_real_secret_123456").utf8).base64EncodedString(),
				"unrelated-binding": Data("unused-secret".utf8).base64EncodedString(),
			],
		])
		let needed = AgentService.activeBindingIds(in: canonicalBindings, environment: "default", requestedBindingIds: nil)
		let decodedCreds = try #require(
			AgentService.decodeBrokerCredentialsMap(
				AgentSecretBytes(copying: credRecordJSON),
				expectedVaultId: vaultId,
				onlyBindingIds: needed
			)
		)
		#expect(decodedCreds["unrelated-binding"] == nil)
		#expect(decodedCreds.count == 2)

		let built = try AgentService.buildCanonicalOpenSessionBindings(
			bindingsList: canonicalBindings,
			environment: "default",
			requestedBindingIds: nil,
			credSecrets: decodedCreds
		).get()
		#expect(built.pgInputs.count == 1)
		#expect(built.httpInputs.count == 1)
		#expect(built.blobs.count == 2)

		// Missing active credential must fail closed instead of opening a partial session.
		let partialCreds = decodedCreds.filter { $0.key == "pg-primary" }
		let missingResult = AgentService.buildCanonicalOpenSessionBindings(
			bindingsList: canonicalBindings,
			environment: "default",
			requestedBindingIds: nil,
			credSecrets: partialCreds
		)
		guard case .failure = missingResult else {
			Issue.record("Expected missing active credential to fail closed")
			return
		}

		let openInputJSON = try JSONSerialization.data(withJSONObject: [
			"request": [
				"home": ["homeDigest": homeDigest],
				"vaultId": vaultId,
				"environment": "default",
			],
			"metadata": [
				"desktopSessionId": "501-100001",
				"appLabel": "Terminal",
				"approvalMode": "approval_off",
				"bindingsGeneration": 1,
				"sensitiveEnvironments": [],
				"preloadEnabled": true,
			],
			"pgBindings": built.pgInputs,
			"httpBindings": built.httpInputs,
		])
		let frame = AgentLPMFFrame.encode(json: openInputJSON, blobs: built.blobs)
		let opened = try engine.openSession(frame: frame, nowMs: nowMs)
		let outObj = try #require(try JSONSerialization.jsonObject(with: opened.json) as? [String: Any])
		let openedSession = try #require(outObj["opened"] as? [String: Any])
		#expect((openedSession["pgGrants"] as? [[String: Any]])?.count == 1)
		#expect(openedSession["httpProxy"] != nil)
	}

	@Test func manageRequestSnakeCasePayloadsAreAcceptedByRustCore() throws {
		let engine = try AgentCoreEngine()
		let nowMs: UInt64 = 1_800_000_000_000
		let payloads: [[String: Any]] = [
			["action": "list_state"],
			["action": "revoke_window", "window_id": "win-1"],
			["action": "revoke_all_windows", "vault_id": "0123456789abcdef0123456789abcdef"],
			["action": "revoke_session", "session_id": "sess_1"],
			["action": "revoke_all_sessions", "vault_id": "0123456789abcdef0123456789abcdef"],
			["action": "invalidate_vault", "vault_id": "0123456789abcdef0123456789abcdef", "new_generation": 2],
			["action": "release_held_binding", "vault_id": "0123456789abcdef0123456789abcdef", "binding_id": "pg-1"],
			["action": "acknowledge_alert", "alert_id": "alert-1"],
			["action": "clear_locked_screen_cache", "vault_id": "0123456789abcdef0123456789abcdef"],
			["action": "begin_update_drain"],
		]
		for body in payloads {
			let data = try JSONSerialization.data(withJSONObject: body)
			let effData = try engine.handleManage(json: data, nowMs: nowMs)
			let eff = try #require(try JSONSerialization.jsonObject(with: effData) as? [String: Any])
			#expect(eff["response"] != nil)
		}
	}

	@Test func approvalCoordinatorCoalescesWaitersAndPrunesExpiredWindowContexts() throws {
		let engine = try AgentCoreEngine()
		let nowMs: UInt64 = 1_800_000_000_000
		let coordinator = AgentApprovalCoordinator(core: engine, nowProvider: { nowMs + 50 })
		let homeDigest = String(repeating: "d", count: 64)
		let vaultId = "0123456789abcdef0123456789abcdef"

		let promptStarted = DispatchSemaphore(value: 0)
		let releasePrompt = DispatchSemaphore(value: 0)
		let group = DispatchGroup()
		final class ResultBox: @unchecked Sendable {
			let lock = NSLock()
			var outcomes: [AgentApprovalOutcome] = []
		}
		let box = ResultBox()

		let evaluateBlock: @Sendable (Any, String, @escaping @Sendable (Bool, Error?) -> Void) -> Void = { _, _, reply in
			promptStarted.signal()
			Thread.detachNewThread {
				_ = releasePrompt.wait(timeout: .now() + .seconds(5))
				reply(true, nil)
			}
		}

		group.enter()
		Thread.detachNewThread {
			let out = coordinator.acquireWindow(
				homeDigest: homeDigest,
				credentialScope: nil,
				vaultId: vaultId,
				projectLabel: "my-app",
				desktopSessionId: "501-100001",
				environmentClass: "development",
				appLabel: "Terminal",
				agentQualifier: nil,
				currentGeneration: 1,
				nowMs: nowMs,
				evaluate: { ctx, reason, reply in evaluateBlock(ctx, reason, reply) }
			)
			box.lock.withLock { box.outcomes.append(out) }
			group.leave()
		}

		#expect(promptStarted.wait(timeout: .now() + .seconds(5)) == .success)

		group.enter()
		Thread.detachNewThread {
			let out = coordinator.acquireWindow(
				homeDigest: homeDigest,
				credentialScope: nil,
				vaultId: vaultId,
				projectLabel: "my-app",
				desktopSessionId: "501-100001",
				environmentClass: "development",
				appLabel: "Terminal",
				agentQualifier: nil,
				currentGeneration: 1,
				nowMs: nowMs + 10,
				evaluate: { ctx, reason, reply in evaluateBlock(ctx, reason, reply) }
			)
			box.lock.withLock { box.outcomes.append(out) }
			group.leave()
		}

		Thread.sleep(forTimeInterval: 0.05)
		releasePrompt.signal()
		#expect(group.wait(timeout: .now() + .seconds(5)) == .success)

		let outcomes = box.lock.withLock { box.outcomes }
		try #require(outcomes.count == 2)
		guard case .approved(let winA) = outcomes[0], case .approved(let winB) = outcomes[1] else {
			Issue.record("Expected both coalesced waiters to receive approved window, got \(outcomes)")
			return
		}
		#expect(winA == winB)
		#expect(coordinator.context(forWindowId: winA) != nil)
		coordinator.retainOnlyWindows([])
		#expect(coordinator.context(forWindowId: winA) == nil)
	}

	@Test func journalStageExtractionAndErrorEnvelopesEnforceProtocolContracts() throws {
		let vaultA = "0123456789abcdef0123456789abcdef"
		let vaultB = "fedcba9876543210fedcba9876543210"
		let stageAcct = "\(AgentKeychainGroup.transactionStagePrefix)tx1:0"

		let validJournal = try JSONSerialization.data(withJSONObject: [
			"operations": [
				["target_account": vaultA, "staged_account": stageAcct]
			]
		])
		let validStages = try AgentService.extractJournalStageAccounts(journalData: validJournal, vaultId: vaultA).get()
		#expect(validStages == [stageAcct])

		let foreignJournal = try JSONSerialization.data(withJSONObject: [
			"operations": [
				["target_account": vaultB, "staged_account": stageAcct]
			]
		])
		let foreignResult = AgentService.extractJournalStageAccounts(journalData: foreignJournal, vaultId: vaultA)
		guard case .failure(let err) = foreignResult else {
			Issue.record("Expected cross-vault journal to be rejected")
			return
		}
		#expect(err.code == "scope_denied")

		let closeErr = AgentService.makeErrorResponse(type: "close_session", code: "session_not_found", message: "missing")
		#expect(closeErr["existed"] as? Bool == false)
		let statusErr = AgentService.makeErrorResponse(type: "session_status", code: "session_not_found", message: "missing")
		#expect(statusErr["active"] as? Bool == false)
		let cancelErr = AgentService.makeErrorResponse(type: "cancel_session_queries", code: "relay_unavailable", message: "down")
		#expect(cancelErr["cancelledConnections"] as? Int == 0)
	}

	@Test func disconnectedWaiterNeverEvaluatesTouchIDAndSystemCancelDoesNotStartCooldown() throws {
		let engine = try AgentCoreEngine()
		let nowMs: UInt64 = 1_800_000_000_000
		let coordinator = AgentApprovalCoordinator(core: engine, nowProvider: { nowMs + 250 })
		let homeDigest = String(repeating: "e", count: 64)
		let vaultId = "0123456789abcdef0123456789abcdef"

		final class Flag: @unchecked Sendable {
			let lock = NSLock()
			var evaluated = false
		}
		let disconnectedFlag = Flag()
		let outcomeDisconnected = coordinator.acquireWindow(
			homeDigest: homeDigest,
			credentialScope: nil,
			vaultId: vaultId,
			projectLabel: "my-app",
			desktopSessionId: "501-100001",
			environmentClass: "development",
			appLabel: "Terminal",
			agentQualifier: nil,
			currentGeneration: 1,
			nowMs: nowMs,
			onWaiterRegistered: { _ in false },
			evaluate: { _, _, reply in
				disconnectedFlag.lock.withLock { disconnectedFlag.evaluated = true }
				reply(true, nil)
			}
		)
		#expect(outcomeDisconnected == .cancelled)
		#expect(disconnectedFlag.lock.withLock { disconnectedFlag.evaluated } == false)

		// System cancel must return .cancelled without triggering the 60s decline cooldown.
		let sysCancelOutcome = coordinator.acquireWindow(
			homeDigest: homeDigest,
			credentialScope: nil,
			vaultId: vaultId,
			projectLabel: "my-app",
			desktopSessionId: "501-100001",
			environmentClass: "development",
			appLabel: "Terminal",
			agentQualifier: nil,
			currentGeneration: 1,
			nowMs: nowMs + 100,
			evaluate: { _, _, reply in
				reply(false, NSError(domain: LAErrorDomain, code: LAError.systemCancel.rawValue))
			}
		)
		#expect(sysCancelOutcome == .cancelled)

		// A subsequent attempt immediately after systemCancel must NOT be blocked by cooldown.
		let retryOutcome = coordinator.acquireWindow(
			homeDigest: homeDigest,
			credentialScope: nil,
			vaultId: vaultId,
			projectLabel: "my-app",
			desktopSessionId: "501-100001",
			environmentClass: "development",
			appLabel: "Terminal",
			agentQualifier: nil,
			currentGeneration: 1,
			nowMs: nowMs + 200,
			evaluate: { _, _, reply in
				reply(true, nil)
			}
		)
		guard case .approved = retryOutcome else {
			Issue.record("Expected retry after systemCancel to succeed without cooldown, got \(retryOutcome)")
			return
		}
	}

	@Test func overridesProjectionComputesCrossClassTaintAndScopedAccountMatcherIncludesNumberedHistoryParts() throws {
		let vaultId = "0123456789abcdef0123456789abcdef"
		let valuesJSON = try JSONSerialization.data(withJSONObject: [
			"environments": [
				"production": ["PROD_SECRET": "very-secret-prod-token-9999"],
				"default": ["DEV_KEY": "plain"],
			]
		])
		let overridesJSON = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 2,
			"vaultId": vaultId,
			"environments": [
				"default": ["set": ["LEAKED_IN_OVERRIDE": "prefix-very-secret-prod-token-9999"], "unset": []],
				"production": ["set": ["PROD_OVERRIDE": "another-prod-secret-8888"], "unset": []],
			],
		])
		let projectedOverrides = try #require(
			AgentBlobProjector.projectOverridesRecord(
				expectedVaultId: vaultId,
				raw: AgentSecretBytes(copying: overridesJSON),
				companionValuesRaw: AgentSecretBytes(copying: valuesJSON),
				publicKeysByEnvironment: [:],
				sensitiveEnvironments: [],
				allowedClasses: ["development"]
			)
		)
		#expect(projectedOverrides.projected == true)
		#expect(projectedOverrides.crossClassTaintedKeys == [["default", "LEAKED_IN_OVERRIDE"]])

		// Scoped account matching includes numbered companion parts (3-hex-digit history parts) and rejects foreign vaults and malformed kinds/parts.
		let b64 = AgentKeychainGroup.base64UrlVaultId(vaultId)
		#expect(AgentService.isCanonicalVaultScopedAccount("\(AgentKeychainGroup.companionRecordPrefix)history:\(b64):000", vaultId: vaultId, allowedStageAccounts: []))
		#expect(AgentService.isCanonicalVaultScopedAccount("\(AgentKeychainGroup.companionRecordPrefix)history:\(b64):0a9", vaultId: vaultId, allowedStageAccounts: []))
		#expect(AgentService.isCanonicalVaultScopedAccount("\(AgentKeychainGroup.companionRecordPrefix)history-head:\(b64)", vaultId: vaultId, allowedStageAccounts: []))
		#expect(!AgentService.isCanonicalVaultScopedAccount("\(AgentKeychainGroup.companionRecordPrefix)history:\(b64):0", vaultId: vaultId, allowedStageAccounts: []))
		#expect(!AgentService.isCanonicalVaultScopedAccount("\(AgentKeychainGroup.companionRecordPrefix)history:\(b64):00g", vaultId: vaultId, allowedStageAccounts: []))
		#expect(!AgentService.isCanonicalVaultScopedAccount("\(AgentKeychainGroup.companionRecordPrefix)features:\(b64)", vaultId: vaultId, allowedStageAccounts: []))
		#expect(!AgentService.isCanonicalVaultScopedAccount("\(AgentKeychainGroup.companionRecordPrefix)BAD_KIND:\(b64)", vaultId: vaultId, allowedStageAccounts: []))
		#expect(!AgentService.isCanonicalVaultScopedAccount("\(AgentKeychainGroup.companionRecordPrefix)history:othervault:000", vaultId: vaultId, allowedStageAccounts: []))

		// Keychain access classification detects contradictory metadata fail-closed.
		let access = AgentKeychainAccess()
		#expect(access.classifyAccess(attributes: [kSecAttrGeneric as String: AgentKeychainGroup.approvalMarker]) == .contradictory)
		#expect(access.classifyAccess(attributes: [kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock as String]) == .contradictory)
		#expect(access.classifyAccess(attributes: [kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String]) == .automatic)

		// Collision-free 64-bit generation hashing never repeats on swaps or 32-bit wraparound.
		#expect(AgentService.combineGenerations(protection: 0, bindings: 0) == 0)
		#expect(AgentService.combineGenerations(protection: 1, bindings: 3) != AgentService.combineGenerations(protection: 4, bindings: 0))
		#expect(AgentService.combineGenerations(protection: 1, bindings: 0) != AgentService.combineGenerations(protection: 4_294_967_297, bindings: 0))
		#expect(AgentService.combineGenerations(protection: 1, bindings: 2) != AgentService.combineGenerations(protection: 2, bindings: 1))

		// Prompt phrasing includes "use and update" for writes and strips bidi/zero-width spoof characters.
		let reason = AgentApprovalCoordinator.promptReason(
			appLabel: "Terminal\u{202E}",
			agentQualifier: "Claude\u{200B}Code",
			projectLabel: "my\n\"app\"\u{2066}spoof",
			environmentClass: "production",
			environments: ["prod"],
			includesWrites: true
		)
		#expect(reason.contains("let ClaudeCode in Terminal use and update"))
		#expect(reason.contains("PRODUCTION secrets (prod)"))
		#expect(!reason.contains("\n"))
		#expect(!reason.contains("\u{202E}"))
		#expect(!reason.contains("\u{200B}"))
		#expect(!reason.contains("\u{2066}"))
	}

	@Test func blobProjectorFlagsPercentEncodedExcludedSecretsAcrossClasses() throws {
		let rawJSON = Data("""
		{
		  "environments": {
		    "development": {
		      "ENCODED_CONN": "https://user:sec%2Fret%2B99%3D%21@example.com/db",
		      "MIXED_STRAY_PERCENT": "100% ready: sec%2fret%2b99%3d%21",
		      "MIXED_CASE_MATCH": "100% North%2fWest",
		      "WRONG_LITERAL_CASE": "north%2Fwest",
		      "SAFE_VAR": "hello"
		    },
		    "production": {
		      "PROD_TOKEN": "sec/ret+99=!",
		      "CASE_TOKEN": "North/West"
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
		#expect(projected.crossClassTaintedKeys == [
			["development", "ENCODED_CONN"],
			["development", "MIXED_CASE_MATCH"],
			["development", "MIXED_STRAY_PERCENT"],
		])
	}

	@Test func keychainBatchInvalidatesCompanionPresenceOnReadFailureAndRefreshesTaintAcrossOverridesMutations() throws {
		final class FakeAgentKeychain: AgentKeychainAccessing, @unchecked Sendable {
			private let lock = NSLock()
			var items: [String: (data: Data, access: AgentKeychainAccessClass, mdat: String)] = [:]
			var failAccountReads: Set<String> = []

			private func key(group: String, service: String, account: String) -> String {
				"\(group)\0\(service)\0\(account)"
			}

			func put(group: String, service: String, account: String, data: Data, access: AgentKeychainAccessClass = .automatic, mdat: String = "2026-12-17T00:00:00.000Z") {
				lock.withLock {
					items[key(group: group, service: service, account: account)] = (data, access, mdat)
				}
			}

			var onReadHook: (@Sendable (String) -> Void)?

			func readItem(
				group: String,
				service: String,
				account: String,
				authContext: LAContext?,
				nonInteractive: Bool
			) throws(AgentKeychainError) -> (data: AgentSecretBytes, access: AgentKeychainAccessClass, mdat: String)? {
				let (shouldFail, entry, hook) = lock.withLock { () -> (Bool, (data: Data, access: AgentKeychainAccessClass, mdat: String)?, (@Sendable (String) -> Void)?) in
					let h = onReadHook
					if failAccountReads.contains(account) { return (true, nil, h) }
					return (false, items[key(group: group, service: service, account: account)], h)
				}
				if shouldFail {
					throw .accessDenied
				}
				hook?(account)
				guard let entry else {
					return nil
				}
				return (AgentSecretBytes(copying: entry.data), entry.access, entry.mdat)
			}

			func readAttributes(
				group: String,
				service: String,
				account: String,
				authContext: LAContext?
			) throws(AgentKeychainError) -> AgentKeychainAttributes? {
				guard let entry = lock.withLock({ items[key(group: group, service: service, account: account)] }) else {
					return nil
				}
				return AgentKeychainAttributes(access: entry.access, mdatFingerprint: entry.mdat)
			}

			func listAccounts(
				group: String,
				service: String,
				matchingAccounts: Set<String>?,
				authContext: LAContext?
			) throws(AgentKeychainError) -> [(String, AgentKeychainAccessClass)] {
				let prefix = "\(group)\0\(service)\0"
				return lock.withLock {
					items.compactMap { k, v in
						guard k.hasPrefix(prefix) else { return nil }
						let acct = String(k.dropFirst(prefix.count))
						if let matchingAccounts, !matchingAccounts.contains(acct) { return nil }
						return (acct, v.access)
					}
				}
			}

			var onWriteHook: (@Sendable (String) -> Void)?

			func writeItem(
				group: String,
				service: String,
				account: String,
				secret: AgentSecretBytes,
				accessIntent: AgentWriteAccessIntent,
				authContext: LAContext?,
				addOnly: Bool,
				updateOnly: Bool,
				defaultRequireApproval: Bool
			) throws(AgentKeychainError) -> Bool {
				let k = key(group: group, service: service, account: account)
				let (applied, hook) = lock.withLock { () -> (Bool, (@Sendable (String) -> Void)?) in
					let exists = items[k] != nil
					if addOnly && exists { return (false, nil) }
					if updateOnly && !exists { return (false, nil) }
					let access: AgentKeychainAccessClass = accessIntent == .requireApproval ? .requireApproval : .automatic
					items[k] = (secret.copiedData(), access, "2026-12-17T00:01:00.000Z")
					return (true, onWriteHook)
				}
				if applied { hook?(account) }
				return applied
			}

			func deleteItem(
				group: String,
				service: String,
				account: String,
				authContext: LAContext?
			) throws(AgentKeychainError) -> Bool {
				let k = key(group: group, service: service, account: account)
				return lock.withLock { items.removeValue(forKey: k) != nil }
			}
		}

		let fakeKeychain = FakeAgentKeychain()
		let vaultId = "0123456789abcdef0123456789abcdef"
		let homeDigest = String(repeating: "a", count: 64)
		let sharedService = AgentKeychainGroup.sharedService(credentialScope: nil)
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: nil)
		let overridesAccount = AgentKeychainGroup.sharedRecordAccount(kind: "overrides", vaultId: vaultId)

		let protectionJSON = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 1,
			"vaultId": vaultId,
			"generation": 1,
			"public": [:],
			"destinations": [],
		])
		fakeKeychain.put(
			group: AgentKeychainGroup.broker,
			service: brokerService,
			account: AgentKeychainGroup.protectionAccount(vaultId: vaultId),
			data: protectionJSON
		)

		let valuesJSON = try JSONSerialization.data(withJSONObject: [
			"environments": [
				"development": [
					"DEV_LEAK": "contains-mutated-prod-override-secret",
					"PORT": "3000",
				],
				"production": [
					"PROD_PLAIN": "safe-other",
				],
			]
		])
		fakeKeychain.put(group: AgentKeychainGroup.shared, service: sharedService, account: vaultId, data: valuesJSON)

		let service = try AgentService(agentVersion: "1.3.1", keychain: fakeKeychain)
		let identity = AgentPeerIdentity(
			pid: 1234,
			auditSessionId: 100001,
			desktopSessionId: "501-100001",
			isGraphicalDesktopSession: true,
			signedClientVersion: "0.91.0",
			appLabel: "Terminal",
			agentQualifier: "Claude Code"
		)

		let devReadOp: [String: Any] = [
			"op": "read_data",
			"account": vaultId,
			"include_access": true,
			"environments": ["kind": "named", "names": ["development"]],
		]

		// 1. Initial read warms cache with overrides absent -> succeeds with no taint,
		//    and locked-screen cache-only mode succeeds while companion presence is `.absent`.
		let initialResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp],
		], identity: identity)
		#expect(initialResp["ok"] as? Bool == true)
		let initialResults = try #require(initialResp["results"] as? [[String: Any]])
		#expect(initialResults.first?["cross_class_tainted_keys"] == nil)

		let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs)
		let lockedBeforeFailureResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devReadOp],
		], identity: identity)
		#expect(lockedBeforeFailureResp["ok"] as? Bool == true)
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 50)

		// 2. Subsequent batch fails reading overrides companion -> MUST invalidate cached `.absent`
		//    to `.unknown` so locked-screen batch fails closed with `mac_locked`.
		fakeKeychain.failAccountReads = [overridesAccount]
		let failedCompanionResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp],
		], identity: identity)
		#expect(failedCompanionResp["ok"] as? Bool == false)

		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 100)
		let lockedResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devReadOp],
		], identity: identity)
		#expect(lockedResp["ok"] as? Bool == false)
		#expect((lockedResp["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 150)
		fakeKeychain.failAccountReads = []

		// 3. Mixed batch: write overrides containing a production secret, then read values in development ->
		//    MUST use newly written overrides for taint projection!
		let newOverridesJSON = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 2,
			"vaultId": vaultId,
			"environments": [
				"production": ["set": ["PROD_OV": "mutated-prod-override-secret"], "unset": []],
			],
		])
		let writeThenReadResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [
				[
					"op": "add",
					"account": overridesAccount,
					"operation_id": "op-add-ov-1",
					"data": newOverridesJSON.base64EncodedString(),
					"access": "automatic",
					"environments": ["kind": "all_project_environments"],
				],
				devReadOp,
			],
		], identity: identity)
		#expect(writeThenReadResp["ok"] as? Bool == true)
		let wtrResults = try #require(writeThenReadResp["results"] as? [[String: Any]])
		let wtrTainted = wtrResults[1]["cross_class_tainted_keys"] as? [[String]]
		#expect(wtrTainted == [["development", "DEV_LEAK"]])

		// 4. Mixed batch: read overrides, delete overrides, then read values in development ->
		//    MUST clear `loadedOverridesBlobForTaint` so deleted secret no longer taints!
		let readDeleteReadResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [
				[
					"op": "read_data",
					"account": overridesAccount,
					"include_access": false,
					"environments": ["kind": "named", "names": ["development"]],
				],
				[
					"op": "delete",
					"account": overridesAccount,
					"operation_id": "op-del-ov-1",
					"environments": ["kind": "all_project_environments"],
				],
				devReadOp,
			],
		], identity: identity)
		#expect(readDeleteReadResp["ok"] as? Bool == true)
		let rdrResults = try #require(readDeleteReadResp["results"] as? [[String: Any]])
		#expect(rdrResults[2]["cross_class_tainted_keys"] == nil)

		let devOverridesReadOp: [String: Any] = [
			"op": "read_data",
			"account": overridesAccount,
			"include_access": false,
			"environments": ["kind": "named", "names": ["development"]],
		]

		// 5. After deleting overrides, a direct locked read of overrides MUST fail closed (`mac_locked`)
		//    instead of returning the previously cached payload.
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 200)
		let lockedDeletedOvResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devOverridesReadOp],
		], identity: identity)
		#expect(lockedDeletedOvResp["ok"] as? Bool == false)
		#expect((lockedDeletedOvResp["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 250)

		// 6. Partial batch failure after writing overrides: overrides write persists, subsequent values read fails ->
		//    stale `.absent` MUST be invalidated immediately so locked reads fail closed instead of dropping taint.
		fakeKeychain.failAccountReads = [vaultId]
		let partialAddFailResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [
				[
					"op": "add",
					"account": overridesAccount,
					"operation_id": "op-add-ov-partial-2",
					"data": newOverridesJSON.base64EncodedString(),
					"access": "automatic",
					"environments": ["kind": "all_project_environments"],
				],
				devReadOp,
			],
		], identity: identity)
		#expect(partialAddFailResp["ok"] as? Bool == false)
		fakeKeychain.failAccountReads = []

		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 300)
		let lockedAfterPartialAddResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devReadOp],
		], identity: identity)
		#expect(lockedAfterPartialAddResp["ok"] as? Bool == false)
		#expect((lockedAfterPartialAddResp["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		let lockedOvAfterPartialAddResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devOverridesReadOp],
		], identity: identity)
		#expect(lockedOvAfterPartialAddResp["ok"] as? Bool == false)
		#expect((lockedOvAfterPartialAddResp["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 350)

		// 7. Reverse companion direction: warm locked cache with values + dev override `DEV_OV`,
		//    verify failed direct overrides read fails closed on locked screen, then update `vaultId`
		//    so production now contains `DEV_OV`'s secret -> locked overrides read MUST fail closed
		//    instead of serving untainted overrides against stale values.
		let devOverridesJSON = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 2,
			"vaultId": vaultId,
			"environments": [
				"development": ["set": ["DEV_OV": "future-prod-secret-value"], "unset": []],
			],
		])
		let warmBothResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [
				[
					"op": "update",
					"account": overridesAccount,
					"operation_id": "op-upd-ov-dev-1",
					"data": devOverridesJSON.base64EncodedString(),
					"access": "automatic",
					"environments": ["kind": "all_project_environments"],
				],
				devReadOp,
				devOverridesReadOp,
			],
		], identity: identity)
		#expect(warmBothResp["ok"] as? Bool == true)

		// 7a. Failed overrides read invalidates direct locked overrides reads too.
		fakeKeychain.failAccountReads = [overridesAccount]
		let failedDirectOvResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devOverridesReadOp],
		], identity: identity)
		#expect(failedDirectOvResp["ok"] as? Bool == false)
		fakeKeychain.failAccountReads = []

		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 400)
		let lockedOvAfterFailedRefresh = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devOverridesReadOp],
		], identity: identity)
		#expect(lockedOvAfterFailedRefresh["ok"] as? Bool == false)
		#expect((lockedOvAfterFailedRefresh["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 450)

		// 7b. Re-warm both, then mutate `vaultId` to introduce `future-prod-secret-value` in production ->
		//     locked cache MUST be invalidated so locked overrides read cannot serve untainted stale state.
		let rewarmResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp, devOverridesReadOp],
		], identity: identity)
		#expect(rewarmResp["ok"] as? Bool == true)

		let updatedValuesJSON = try JSONSerialization.data(withJSONObject: [
			"environments": [
				"development": [
					"PORT": "3000",
				],
				"production": [
					"PROD_NEW": "future-prod-secret-value",
				],
			]
		])
		let mutateValuesResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [
				[
					"op": "update",
					"account": vaultId,
					"operation_id": "op-upd-val-1",
					"data": updatedValuesJSON.base64EncodedString(),
					"access": "automatic",
					"environments": ["kind": "all_project_environments"],
				],
				devOverridesReadOp,
			],
		], identity: identity)
		#expect(mutateValuesResp["ok"] as? Bool == true)
		let mvResults = try #require(mutateValuesResp["results"] as? [[String: Any]])
		#expect((mvResults[1]["cross_class_tainted_keys"] as? [[String]]) == [["development", "DEV_OV"]])

		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 500)
		let lockedOvAfterValuesMutation = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devOverridesReadOp],
		], identity: identity)
		#expect(lockedOvAfterValuesMutation["ok"] as? Bool == false)
		#expect((lockedOvAfterValuesMutation["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 550)

		// 8. Production-only overrides add after dev delete MUST NOT resurrect deleted dev overrides in locked cache.
		let rewarmDevOvResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp, devOverridesReadOp],
		], identity: identity)
		#expect(rewarmDevOvResp["ok"] as? Bool == true)
		let delDevOvResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [
				[
					"op": "delete",
					"account": overridesAccount,
					"operation_id": "op-del-ov-resurrect-1",
					"environments": ["kind": "all_project_environments"],
				],
			],
		], identity: identity)
		#expect(delDevOvResp["ok"] as? Bool == true)
		let addProdOnlyOvResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [
				[
					"op": "add",
					"account": overridesAccount,
					"operation_id": "op-add-ov-prodonly-1",
					"data": newOverridesJSON.base64EncodedString(),
					"access": "automatic",
					"environments": ["kind": "named", "names": ["production"]],
				],
			],
		], identity: identity)
		#expect(addProdOnlyOvResp["ok"] as? Bool == true)
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 600)
		let lockedDevAfterProdAdd = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devOverridesReadOp],
		], identity: identity)
		#expect(lockedDevAfterProdAdd["ok"] as? Bool == false)
		#expect((lockedDevAfterProdAdd["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 650)

		// 9. Interleaved mutation on unrelated vault B during vault A's partial overrides-add batch
		//    MUST NOT defeat vault A's locked-cache invalidation.
		let vaultB = "fedcba9876543210fedcba9876543210"
		let protB = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 1, "vaultId": vaultB, "generation": 1, "public": [:], "destinations": [],
		])
		let valsB = try JSONSerialization.data(withJSONObject: ["environments": ["default": ["B_KEY": "1"]]])
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: AgentKeychainGroup.protectionAccount(vaultId: vaultB), data: protB)
		fakeKeychain.put(group: AgentKeychainGroup.shared, service: sharedService, account: vaultB, data: valsB)
		// Clear vault A overrides and re-warm vault A with `.absent` overrides.
		_ = try fakeKeychain.deleteItem(group: AgentKeychainGroup.shared, service: sharedService, account: overridesAccount, authContext: nil)
		fakeKeychain.put(group: AgentKeychainGroup.shared, service: sharedService, account: vaultId, data: valuesJSON)
		let warmAResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp],
		], identity: identity)
		#expect(warmAResp["ok"] as? Bool == true)

		final class LockedBox<T: Sendable>: @unchecked Sendable {
			private let lock = NSLock()
			private var value: T
			init(_ value: T) { self.value = value }
			func set(_ next: T) { lock.withLock { value = next } }
			func get() -> T { lock.withLock { value } }
		}

		let valsB2 = try JSONSerialization.data(withJSONObject: ["environments": ["default": ["B_KEY": "2"]]])
		let bUpdateOk = LockedBox<Bool>(false)
		fakeKeychain.onWriteHook = { writtenAccount in
			guard writtenAccount == overridesAccount else { return }
			fakeKeychain.onWriteHook = nil
			let bResp = service.processKeychainBatchForTesting([
				"type": "keychain_batch",
				"home": ["homeDigest": homeDigest],
				"vaultId": vaultB,
				"mode": "normal",
				"operations": [
					[
						"op": "update",
						"account": vaultB,
						"operation_id": "op-upd-b-interleave-1",
						"data": valsB2.base64EncodedString(),
						"access": "automatic",
						"environments": ["kind": "all_project_environments"],
					],
				],
			], identity: identity)
			let applied = (bResp["results"] as? [[String: Any]])?.first?["applied"] as? Bool == true
			bUpdateOk.set(bResp["ok"] as? Bool == true && applied)
		}
		fakeKeychain.failAccountReads = [vaultId]
		let partialInterleavedResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [
				[
					"op": "add",
					"account": overridesAccount,
					"operation_id": "op-add-a-interleave-1",
					"data": newOverridesJSON.base64EncodedString(),
					"access": "automatic",
					"environments": ["kind": "all_project_environments"],
				],
				devReadOp,
			],
		], identity: identity)
		#expect(partialInterleavedResp["ok"] as? Bool == false)
		#expect(bUpdateOk.get() == true)
		fakeKeychain.failAccountReads = []
		fakeKeychain.onWriteHook = nil

		// Immediately verify that vault A's locked cache was invalidated by the interleaved partial failure.
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 660)
		let lockedAAfterInterleave = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devReadOp],
		], identity: identity)
		#expect(lockedAAfterInterleave["ok"] as? Bool == false)
		#expect((lockedAAfterInterleave["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 670)

		// 9b. Per-vault epoch independence: a successful in-flight read of vault A remains cacheable
		//     even when unrelated vault B mutates mid-read.
		_ = try fakeKeychain.deleteItem(group: AgentKeychainGroup.shared, service: sharedService, account: overridesAccount, authContext: nil)
		let valsB3 = try JSONSerialization.data(withJSONObject: ["environments": ["default": ["B_KEY": "3"]]])
		let bReadInterleaveOk = LockedBox<Bool>(false)
		fakeKeychain.onReadHook = { readAccount in
			guard readAccount == overridesAccount else { return }
			fakeKeychain.onReadHook = nil
			let bResp = service.processKeychainBatchForTesting([
				"type": "keychain_batch",
				"home": ["homeDigest": homeDigest],
				"vaultId": vaultB,
				"mode": "normal",
				"operations": [
					[
						"op": "update",
						"account": vaultB,
						"operation_id": "op-upd-b-indep-2",
						"data": valsB3.base64EncodedString(),
						"access": "automatic",
						"environments": ["kind": "all_project_environments"],
					],
				],
			], identity: identity)
			let applied = (bResp["results"] as? [[String: Any]])?.first?["applied"] as? Bool == true
			bReadInterleaveOk.set(bResp["ok"] as? Bool == true && applied)
		}
		let aIndepReadResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp],
		], identity: identity)
		#expect(aIndepReadResp["ok"] as? Bool == true)
		#expect(bReadInterleaveOk.get() == true)
		fakeKeychain.onReadHook = nil
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 700)
		let lockedAAfterBReadInterleave = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devReadOp],
		], identity: identity)
		#expect(lockedAAfterBReadInterleave["ok"] as? Bool == true)
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 750)

		// 10. Transient broker protection-read failure during a values update MUST still invalidate cached state.
		fakeKeychain.put(group: AgentKeychainGroup.shared, service: sharedService, account: overridesAccount, data: devOverridesJSON)
		let rewarmForProtFail = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp, devOverridesReadOp],
		], identity: identity)
		#expect(rewarmForProtFail["ok"] as? Bool == true)

		let protAccountA = AgentKeychainGroup.protectionAccount(vaultId: vaultId)
		fakeKeychain.failAccountReads = [protAccountA]
		let updateDuringProtFail = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [
				[
					"op": "update",
					"account": vaultId,
					"operation_id": "op-upd-val-protfail-1",
					"data": updatedValuesJSON.base64EncodedString(),
					"access": "automatic",
					"environments": ["kind": "all_project_environments"],
				],
			],
		], identity: identity)
		#expect(updateDuringProtFail["ok"] as? Bool == true)
		fakeKeychain.failAccountReads = []

		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 800)
		let lockedOvAfterProtFailUpdate = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devOverridesReadOp],
		], identity: identity)
		#expect(lockedOvAfterProtFailUpdate["ok"] as? Bool == false)
		#expect((lockedOvAfterProtFailUpdate["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 850)

		// 11. Interleaved read ordering: if a later overrides read fails while an older read is still in flight,
		//     bumping the per-vault epoch in `markOverridesPresenceUnknown` ensures the older read finishing last
		//     cannot overwrite `.unknown` back to `.absent`.
		_ = try fakeKeychain.deleteItem(group: AgentKeychainGroup.shared, service: sharedService, account: overridesAccount, authContext: nil)
		fakeKeychain.put(group: AgentKeychainGroup.shared, service: sharedService, account: vaultId, data: valuesJSON)
		let warmOrderResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp],
		], identity: identity)
		#expect(warmOrderResp["ok"] as? Bool == true)

		fakeKeychain.onReadHook = { readAccount in
			guard readAccount == overridesAccount else { return }
			fakeKeychain.onReadHook = nil
			fakeKeychain.failAccountReads = [overridesAccount]
			_ = service.processKeychainBatchForTesting([
				"type": "keychain_batch",
				"home": ["homeDigest": homeDigest],
				"vaultId": vaultId,
				"mode": "normal",
				"operations": [[
					"op": "read_data",
					"account": vaultId,
					"include_access": true,
					"environments": ["kind": "named", "names": ["development"]],
				]],
			], identity: identity)
			fakeKeychain.failAccountReads = []
		}
		let olderReadFinishedLastResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp],
		], identity: identity)
		#expect(olderReadFinishedLastResp["ok"] as? Bool == true)
		fakeKeychain.onReadHook = nil

		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 900)
		let lockedAfterOlderReadOvertookFailure = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devReadOp],
		], identity: identity)
		#expect(lockedAfterOlderReadOvertookFailure["ok"] as? Bool == false)
		#expect((lockedAfterOlderReadOvertookFailure["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 950)

		// 12. Passive `project_in_use` notice failing overrides read MUST advance the vault epoch
		//     so an older in-flight read finishing afterwards cannot overwrite `.unknown` back to `.absent`.
		let warmPassiveResp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp],
		], identity: identity)
		#expect(warmPassiveResp["ok"] as? Bool == true)

		fakeKeychain.onReadHook = { readAccount in
			guard readAccount == overridesAccount else { return }
			fakeKeychain.onReadHook = nil
			fakeKeychain.failAccountReads = [overridesAccount]
			service.processNoticeForTesting([
				"type": "notice",
				"notice": "project_in_use",
				"home": ["homeDigest": homeDigest],
				"vaultId": vaultId,
			], identity: identity)
			fakeKeychain.failAccountReads = []
		}
		let olderBatchOverPassiveFail = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [devReadOp],
		], identity: identity)
		#expect(olderBatchOverPassiveFail["ok"] as? Bool == true)
		fakeKeychain.onReadHook = nil

		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenLocked.rawValue, nowMs: nowMs + 1000)
		let lockedAfterPassiveFailInterleave = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "locked_screen_cache_only",
			"operations": [devReadOp],
		], identity: identity)
		#expect(lockedAfterPassiveFailInterleave["ok"] as? Bool == false)
		#expect((lockedAfterPassiveFailInterleave["error"] as? [String: Any])?["code"] as? String == "mac_locked")
		_ = try service.core.handleSystemEvent(event: AgentSystemLifecycleEvent.screenUnlocked.rawValue, nowMs: nowMs + 1050)
	}

	@Test func failedCompanionRefreshOverwritesStaleOverridesPresenceWithUnknown() throws {
		let service = try AgentService(agentVersion: "1.3.1")
		let vaultId = "0123456789abcdef0123456789abcdef"
		let sharedService = "dev.lpm.vault.test-companion-refresh"

		// Initial warming observes `.absent`; an unrelated update (`nil`) preserves `.absent`.
		#expect(service.applyCompanionPresenceUpdate(sharedService: sharedService, vaultId: vaultId, overridesPresence: .absent) == .absent)
		#expect(service.applyCompanionPresenceUpdate(sharedService: sharedService, vaultId: vaultId, overridesPresence: nil) == .absent)

		// A failed companion refresh passes explicit `.unknown` and MUST invalidate `.absent`.
		#expect(service.applyCompanionPresenceUpdate(sharedService: sharedService, vaultId: vaultId, overridesPresence: .unknown) == .unknown)

		// Same transition from `.cached` -> failed refresh -> `.unknown`.
		#expect(service.applyCompanionPresenceUpdate(sharedService: sharedService, vaultId: vaultId, overridesPresence: .cached) == .cached)
		#expect(service.applyCompanionPresenceUpdate(sharedService: sharedService, vaultId: vaultId, overridesPresence: .unknown) == .unknown)
	}

	@Test func cancellingLeaderBeforeEvaluateStillEvaluatesForSurvivingCoalescedFollower() throws {
		let engine = try AgentCoreEngine()
		let nowMs: UInt64 = 1_800_000_000_000
		let coordinator = AgentApprovalCoordinator(core: engine, nowProvider: { nowMs + 50 })
		let homeDigest = String(repeating: "f", count: 64)
		let vaultId = "0123456789abcdef0123456789abcdef"

		let leaderRegistered = DispatchSemaphore(value: 0)
		let allowLeaderCancel = DispatchSemaphore(value: 0)
		let followerStarted = DispatchSemaphore(value: 0)
		let group = DispatchGroup()

		final class Box: @unchecked Sendable {
			let lock = NSLock()
			var leaderOutcome: AgentApprovalOutcome?
			var followerOutcome: AgentApprovalOutcome?
			var evalCount = 0
		}
		let box = Box()

		group.enter()
		Thread.detachNewThread {
			let out = coordinator.acquireWindow(
				homeDigest: homeDigest,
				credentialScope: nil,
				vaultId: vaultId,
				projectLabel: "my-app",
				desktopSessionId: "501-100001",
				environmentClass: "development",
				appLabel: "Terminal",
				agentQualifier: nil,
				currentGeneration: 1,
				nowMs: nowMs,
				waiterId: "leader-1",
				onWaiterRegistered: { _ in
					leaderRegistered.signal()
					_ = allowLeaderCancel.wait(timeout: .now() + .seconds(5))
					// Leader disconnects before evaluate begins, after follower coalesced.
					return false
				},
				evaluate: { _, _, reply in
					box.lock.withLock { box.evalCount += 1 }
					Thread.detachNewThread {
						reply(true, nil)
					}
				}
			)
			box.lock.withLock { box.leaderOutcome = out }
			group.leave()
		}

		#expect(leaderRegistered.wait(timeout: .now() + .seconds(5)) == .success)

		group.enter()
		Thread.detachNewThread {
			let out = coordinator.acquireWindow(
				homeDigest: homeDigest,
				credentialScope: nil,
				vaultId: vaultId,
				projectLabel: "my-app",
				desktopSessionId: "501-100001",
				environmentClass: "development",
				appLabel: "Terminal",
				agentQualifier: nil,
				currentGeneration: 1,
				nowMs: nowMs + 10,
				waiterId: "follower-1",
				onWaiterRegistered: { _ in
					followerStarted.signal()
					return true
				},
				evaluate: { _, _, reply in
					reply(true, nil)
				}
			)
			box.lock.withLock { box.followerOutcome = out }
			group.leave()
		}

		#expect(followerStarted.wait(timeout: .now() + .seconds(5)) == .success)
		allowLeaderCancel.signal()
		#expect(group.wait(timeout: .now() + .seconds(5)) == .success)

		let result = box.lock.withLock { (box.leaderOutcome, box.followerOutcome, box.evalCount) }
		#expect(result.0 == .cancelled)
		#expect(result.2 == 1)
		guard case .approved = result.1 else {
			Issue.record("Expected surviving coalesced follower to be approved, got \(String(describing: result.1))")
			return
		}
	}

	@Test func leaderPromptTimeoutCancelsFollowerInCoreSoNextAcquirePromptsCleanly() throws {
		let engine = try AgentCoreEngine()
		let nowMs: UInt64 = 1_800_000_000_000
		let coordinator = AgentApprovalCoordinator(core: engine, nowProvider: { nowMs + 600 })
		let homeDigest = String(repeating: "1", count: 64)
		let vaultId = "0123456789abcdef0123456789abcdef"

		let evalEntered = DispatchSemaphore(value: 0)
		let followerJoined = DispatchSemaphore(value: 0)
		let group = DispatchGroup()

		final class Box: @unchecked Sendable {
			let lock = NSLock()
			var leaderOutcome: AgentApprovalOutcome?
			var followerOutcome: AgentApprovalOutcome?
		}
		let box = Box()

		group.enter()
		Thread.detachNewThread {
			let out = coordinator.acquireWindow(
				homeDigest: homeDigest,
				credentialScope: nil,
				vaultId: vaultId,
				projectLabel: "my-app",
				desktopSessionId: "501-100001",
				environmentClass: "development",
				appLabel: "Terminal",
				agentQualifier: nil,
				currentGeneration: 1,
				nowMs: nowMs,
				waiterId: "leader-timeout",
				promptTimeoutSeconds: 0.08,
				evaluate: { _, _, _ in
					// Gate timeout start until the follower has coalesced onto the prompt.
					evalEntered.signal()
					_ = followerJoined.wait(timeout: .now() + .seconds(5))
				}
			)
			box.lock.withLock { box.leaderOutcome = out }
			group.leave()
		}

		#expect(evalEntered.wait(timeout: .now() + .seconds(5)) == .success)

		group.enter()
		Thread.detachNewThread {
			let out = coordinator.acquireWindow(
				homeDigest: homeDigest,
				credentialScope: nil,
				vaultId: vaultId,
				projectLabel: "my-app",
				desktopSessionId: "501-100001",
				environmentClass: "development",
				appLabel: "Terminal",
				agentQualifier: nil,
				currentGeneration: 1,
				nowMs: nowMs + 10,
				waiterId: "follower-timeout",
				promptTimeoutSeconds: 5.0,
				onWaiterRegistered: { _ in
					followerJoined.signal()
					return true
				},
				evaluate: { _, _, reply in reply(true, nil) }
			)
			box.lock.withLock { box.followerOutcome = out }
			group.leave()
		}

		#expect(group.wait(timeout: .now() + .seconds(5)) == .success)

		let outcomes = box.lock.withLock { (box.leaderOutcome, box.followerOutcome) }
		#expect(outcomes.0 == .cancelled)
		#expect(outcomes.1 == .cancelled)

		// Next acquire must get a brand-new prompt (not a stale resolved prompt ID) and succeed cleanly.
		let retryOutcome = coordinator.acquireWindow(
			homeDigest: homeDigest,
			credentialScope: nil,
			vaultId: vaultId,
			projectLabel: "my-app",
			desktopSessionId: "501-100001",
			environmentClass: "development",
			appLabel: "Terminal",
			agentQualifier: nil,
			currentGeneration: 1,
			nowMs: nowMs + 500,
			waiterId: "retry-after-timeout",
			evaluate: { _, _, reply in reply(true, nil) }
		)
		guard case .approved = retryOutcome else {
			Issue.record("Expected retry after leader+follower timeout to prompt and succeed, got \(retryOutcome)")
			return
		}
	}

	@Test func authenticationFailedStartsDeclineCooldown() throws {
		let engine = try AgentCoreEngine()
		let nowMs: UInt64 = 1_800_000_000_000
		let coordinator = AgentApprovalCoordinator(core: engine, nowProvider: { nowMs + 10 })
		let homeDigest = String(repeating: "2", count: 64)
		let vaultId = "0123456789abcdef0123456789abcdef"

		let first = coordinator.acquireWindow(
			homeDigest: homeDigest,
			credentialScope: nil,
			vaultId: vaultId,
			projectLabel: "my-app",
			desktopSessionId: "501-100001",
			environmentClass: "development",
			appLabel: "Terminal",
			agentQualifier: nil,
			currentGeneration: 1,
			nowMs: nowMs,
			evaluate: { _, _, reply in
				reply(false, NSError(domain: LAError.errorDomain, code: LAError.authenticationFailed.rawValue))
			}
		)
		guard case .declined = first else {
			Issue.record("Expected authenticationFailed to decline with cooldown, got \(first)")
			return
		}

		let second = coordinator.acquireWindow(
			homeDigest: homeDigest,
			credentialScope: nil,
			vaultId: vaultId,
			projectLabel: "my-app",
			desktopSessionId: "501-100001",
			environmentClass: "development",
			appLabel: "Terminal",
			agentQualifier: nil,
			currentGeneration: 1,
			nowMs: nowMs + 100,
			evaluate: { _, _, reply in
				reply(true, nil)
			}
		)
		guard case .declined = second else {
			Issue.record("Expected immediate retry after authenticationFailed to hit cooldown, got \(second)")
			return
		}
	}

	private final class InspectFakeKeychain: AgentKeychainAccessing, @unchecked Sendable {
		private var items: [String: Data] = [:]
		var failReadsWith: AgentKeychainError?
		func put(group: String, service: String, account: String, data: Data) {
			items["\(group)|\(service)|\(account)"] = data
		}
		func readItem(
			group: String,
			service: String,
			account: String,
			authContext: LAContext?,
			nonInteractive: Bool
		) throws(AgentKeychainError) -> (data: AgentSecretBytes, access: AgentKeychainAccessClass, mdat: String)? {
			if let err = failReadsWith { throw err }
			guard let data = items["\(group)|\(service)|\(account)"] else { return nil }
			return (AgentSecretBytes(copying: data), .automatic, "2026-12-18T00:00:00.000Z")
		}
		func readAttributes(
			group: String,
			service: String,
			account: String,
			authContext: LAContext?
		) throws(AgentKeychainError) -> AgentKeychainAttributes? {
			guard items["\(group)|\(service)|\(account)"] != nil else { return nil }
			return AgentKeychainAttributes(access: .automatic, mdatFingerprint: "2026-12-18T00:00:00.000Z")
		}
		func listAccounts(
			group: String,
			service: String,
			matchingAccounts: Set<String>?,
			authContext: LAContext?
		) throws(AgentKeychainError) -> [(String, AgentKeychainAccessClass)] { [] }
		func writeItem(
			group: String,
			service: String,
			account: String,
			secret: AgentSecretBytes,
			accessIntent: AgentWriteAccessIntent,
			authContext: LAContext?,
			addOnly: Bool,
			updateOnly: Bool,
			defaultRequireApproval: Bool
		) throws(AgentKeychainError) -> Bool { false }
		func deleteItem(
			group: String,
			service: String,
			account: String,
			authContext: LAContext?
		) throws(AgentKeychainError) -> Bool {
			items.removeValue(forKey: "\(group)|\(service)|\(account)") != nil
		}
	}

	@Test("inspect_bindings returns sanitized allowlisted metadata, classifies environment Agent-side, and omits unread policy fields")
	func inspectBindingsReturnsAllowlistedSanitizedMetadataWithoutOpeningSession() throws {

		let fakeKeychain = InspectFakeKeychain()
		let service = try AgentService(agentVersion: "1.3.1", keychain: fakeKeychain)
		let homeDigest = String(repeating: "a", count: 64)
		let vaultId = "proj_cf_inspect_1"
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: nil)
		let bindingsAccount = AgentKeychainGroup.bindingsAccount(vaultId: vaultId)

		// Canonical persisted JSON shape matching Rust `ProjectBindingsRecord` / Swift `ProjectBindingsRecord`.
		let bindingsDoc: [String: Any] = [
			"schemaVersion": 1,
			"vaultId": vaultId,
			"generation": 4,
			"projectLabel": "cf-demo",
			"bindings": [
				[
					"id": "bind_cf_1",
					"generation": 4,
					"environment": "live",
					"key": "CLOUDFLARE_API_TOKEN",
					"label": "api.cloudflare.com\u{202E}spoof",
					"hiddenForm": "lpm_cf_••••",
					"placeholderShape": "alnum40",
					"state": ["status": "active"],
					"spec": [
						"kind": "http",
						"presetId": "cloudflare",
						"hosts": ["api.cloudflare.com"],
						"placements": [
							["kind": "authorization-bearer"],
							["kind": "query-param", "name": "api_key"],
							["kind": "authorization-scheme", "scheme": "Token"],
						],
						"pathPolicy": [
							"mode": "allow-list",
							"allowed": [
								["methods": ["GET"], "pathPrefix": "/client/v4/zones/zone_demo_01/dns_records", "exact": true]
							],
						],
						"isAdminClass": false,
					],
					// Unread policy fields that MUST be omitted from the projection.
					"policy": [
						"scripts": ["deploy"],
						"tools": true,
						"exec": true,
						"allowTunnel": false,
						"revokeOnScreenLock": true,
					],
				],
				[
					"id": "bind_held_1",
					"generation": 4,
					"environment": "live",
					"key": "HELD_TOKEN",
					"label": "api.stripe.com",
					"hiddenForm": "sk_live_••••",
					"placeholderShape": "alnum32",
					"state": ["status": "held", "reason": "upstream returned 401\u{001B}[31m"],
					"spec": [
						"kind": "http",
						"presetId": "stripe",
						"hosts": ["api.stripe.com"],
						"placements": [["kind": "raw-authorization"]],
						"pathPolicy": [
							"mode": "deny-list",
							"denied": [
								["methods": ["DELETE"], "pathPrefix": "/v1/customers", "exact": true]
							],
						],
						"isAdminClass": true,
					],
				],
				[
					"id": "bind_disabled_1",
					"generation": 4,
					"environment": "live",
					"key": "DISABLED_PG",
					"label": "db.internal:5432/app",
					"hiddenForm": "postgres://app:[hidden]@db.internal:5432/app",
					"placeholderShape": "pg",
					"state": ["status": "disabled"],
					"spec": [
						"kind": "postgresql",
						"host": "db.internal",
						"discreteKeys": [
							"hostKey": "PGHOST",
							"portKey": "PGPORT",
							"userKey": "PGUSER",
							"databaseKey": "PGDATABASE",
						],
					],
				],
				[
					"id": "bind_dev_1",
					"generation": 4,
					"environment": "development",
					"key": "DEV_TOKEN",
					"label": "api.stripe.com",
					"hiddenForm": "sk_test_••••",
					"placeholderShape": "alnum32",
					"state": ["status": "active"],
					"spec": [
						"kind": "http",
						"presetId": "stripe",
						"hosts": ["api.stripe.com"],
						"placements": [["kind": "authorization-bearer"]],
						"pathPolicy": ["mode": "deny-list", "denied": []],
						"isAdminClass": false,
					],
				],
			],
		]
		let encoded = try JSONSerialization.data(withJSONObject: bindingsDoc)
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: bindingsAccount, data: encoded)

		let resp = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"environment": "live",
		])
		#expect(resp["ok"] as? Bool == true)
		#expect(resp["environment"] as? String == "live")
		#expect(resp["environmentClass"] as? String == "production")
		let bindings = try #require(resp["bindings"] as? [[String: Any]])
		#expect(bindings.count == 3)

		let cf = try #require(bindings.first { ($0["key"] as? String) == "CLOUDFLARE_API_TOKEN" })
		#expect(cf["bindingId"] as? String == "bind_cf_1")
		#expect(cf["state"] as? String == "active")
		#expect(cf["presetId"] as? String == "cloudflare")
		#expect(cf["label"] as? String == "api.cloudflare.comspoof")
		#expect((cf["hosts"] as? [String]) == ["api.cloudflare.com"])
		#expect((cf["placementsSummary"] as? [String]) == [
			"Authorization: Bearer",
			"Query: api_key",
			"Authorization: Token",
		])
		#expect((cf["pathPolicySummary"] as? String) == "allow GET /client/v4/zones/zone_demo_01/dns_records (exact)")
		#expect(cf["policy"] == nil)
		#expect(cf["scripts"] == nil)
		#expect(cf["allowTunnel"] == nil)

		let held = try #require(bindings.first { ($0["key"] as? String) == "HELD_TOKEN" })
		#expect(held["state"] as? String == "held")
		#expect(held["heldReason"] as? String == "upstream returned 401[31m")
		#expect((held["placementsSummary"] as? [String]) == ["Authorization (raw)"])
		#expect((held["pathPolicySummary"] as? String) == "deny DELETE /v1/customers (exact)")

		let disabled = try #require(bindings.first { ($0["key"] as? String) == "DISABLED_PG" })
		#expect(disabled["state"] as? String == "disabled")

		// Filtering by each real PostgreSQL discrete key matches the parent binding.
		for companionKey in ["PGHOST", "PGPORT", "PGUSER", "PGDATABASE"] {
			let pgResp = service.handleInspectBindings([
				"type": "inspect_bindings",
				"home": ["homeDigest": homeDigest],
				"vaultId": vaultId,
				"environment": "live",
				"key": companionKey,
			])
			#expect((pgResp["bindings"] as? [[String: Any]])?.count == 1, "Expected match for \(companionKey)")
		}

		// Uppercase and leading-underscore environment names (e.g. QA, _preview, __qa) are valid per Rust contract.
		for validEnv in ["QA", "_preview", "__qa"] {
			let envResp = service.handleInspectBindings([
				"type": "inspect_bindings",
				"home": ["homeDigest": homeDigest],
				"vaultId": vaultId,
				"environment": validEnv,
			])
			#expect(envResp["ok"] as? Bool == true, "Expected \(validEnv) to be accepted")
		}

		// Reserved `__` vaultId, leading `~`, combining-mark bypasses, >128 UTF-8 byte vaultId,
		// and `__index__` / `dev..qa` env names are rejected.
		for badVaultId in [
			"__reserved",
			"__\u{0301}x",
			"~proj",
			"~\u{0301}x",
			"a..\u{0301}b",
			String(repeating: "é", count: 65),
		] {
			let reservedVault = service.handleInspectBindings([
				"type": "inspect_bindings",
				"home": ["homeDigest": homeDigest],
				"vaultId": badVaultId,
				"environment": "live",
			])
			#expect(reservedVault["ok"] as? Bool == false, "Expected vaultId \(badVaultId.prefix(12)) rejected")
		}
		for badEnv in ["__index__", "dev..qa", ".", ".."] {
			let reservedEnv = service.handleInspectBindings([
				"type": "inspect_bindings",
				"home": ["homeDigest": homeDigest],
				"vaultId": vaultId,
				"environment": badEnv,
			])
			#expect(reservedEnv["ok"] as? Bool == false, "Expected env \(badEnv) rejected")
		}

		// Malformed stored bindings records (wrong vaultId, legacy `version` without `schemaVersion`,
		// boolean/fractional `schemaVersion`, or foreign cached record during lock) fail closed with `session_refused`.
		let malformedBindingDocs: [[String: Any]] = [
			["schemaVersion": 1, "vaultId": "different-vault", "generation": 1, "projectLabel": "other", "bindings": []],
			["version": 1, "vaultId": vaultId, "generation": 1, "bindings": []],
			["schemaVersion": true, "vaultId": vaultId, "generation": 1, "bindings": []],
			["schemaVersion": 1.7, "vaultId": vaultId, "generation": 1, "bindings": []],
		]
		for badDoc in malformedBindingDocs {
			let badData = try JSONSerialization.data(withJSONObject: badDoc)
			fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: bindingsAccount, data: badData)
			let badRecordResp = service.handleInspectBindings([
				"type": "inspect_bindings",
				"home": ["homeDigest": homeDigest],
				"vaultId": vaultId,
				"environment": "live",
			])
			#expect(badRecordResp["ok"] as? Bool == false)
			#expect((badRecordResp["error"] as? [String: Any])?["code"] as? String == "session_refused")
		}
		// Malformed protection record (null vaultId or wrong schemaVersion) also fails closed.
		let protAccount = AgentKeychainGroup.protectionAccount(vaultId: vaultId)
		let badProt = try JSONSerialization.data(withJSONObject: ["schemaVersion": 99, "vaultId": NSNull()])
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: bindingsAccount, data: encoded)
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: protAccount, data: badProt)
		let badProtResp = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"environment": "live",
		])
		#expect(badProtResp["ok"] as? Bool == false)
		#expect((badProtResp["error"] as? [String: Any])?["code"] as? String == "session_refused")
		_ = try fakeKeychain.deleteItem(group: AgentKeychainGroup.broker, service: brokerService, account: protAccount, authContext: nil)

		// Malformed requests (non-hex digest, mismatched credentialScope, non-string key, bad env) are rejected.
		let badDigest = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": String(repeating: "z", count: 64)],
			"vaultId": vaultId,
			"environment": "live",
		])
		#expect(badDigest["ok"] as? Bool == false)

		let badScope = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": homeDigest, "credentialScope": "deadbeef12345678"],
			"vaultId": vaultId,
			"environment": "live",
		])
		#expect(badScope["ok"] as? Bool == false)

		let badKeyType = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"environment": "live",
			"key": 42,
		])
		#expect(badKeyType["ok"] as? Bool == false)

		// Keychain read errors fail closed when cache is cold.
		fakeKeychain.failReadsWith = .macLocked
		let lockedResp = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"environment": "live",
		])
		#expect(lockedResp["ok"] as? Bool == false)
		#expect((lockedResp["error"] as? [String: Any])?["code"] as? String == "mac_locked")

		// Warm-cache control: valid metadata warmed via `project_in_use` serves locked reads,
		// while a foreign bindings record warmed via `project_in_use` is rejected during lock.
		let identity = AgentPeerIdentity(
			pid: 1234,
			auditSessionId: 100001,
			desktopSessionId: "501-100001",
			isGraphicalDesktopSession: true,
			signedClientVersion: "0.91.0",
			appLabel: "Terminal",
			agentQualifier: "test"
		)
		fakeKeychain.failReadsWith = nil
		let sharedService = AgentKeychainGroup.sharedService(credentialScope: nil)
		let validProt = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 1,
			"vaultId": vaultId,
			"generation": 1,
			"public": [:],
			"destinations": [],
		])
		let validValues = try JSONSerialization.data(withJSONObject: [
			"environments": ["live": ["APP_NAME": "demo"]],
		])
		fakeKeychain.put(group: AgentKeychainGroup.shared, service: sharedService, account: vaultId, data: validValues)
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: protAccount, data: validProt)
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: bindingsAccount, data: encoded)
		service.processNoticeForTesting([
			"type": "notice",
			"notice": "project_in_use",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
		], identity: identity)
		fakeKeychain.failReadsWith = .macLocked
		let warmLockedOk = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"environment": "live",
		])
		#expect(warmLockedOk["ok"] as? Bool == true)

		// `project_changed` MUST evict the warmed cache entry so subsequent locked inspection returns `mac_locked`.
		service.processNoticeForTesting([
			"type": "notice",
			"notice": "project_changed",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
		], identity: identity)
		let evictedLockedResp = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"environment": "live",
		])
		#expect(evictedLockedResp["ok"] as? Bool == false)
		#expect((evictedLockedResp["error"] as? [String: Any])?["code"] as? String == "mac_locked")

		// Now store a foreign bindings document, re-warm via `project_in_use`, and verify locked read refuses it.
		fakeKeychain.failReadsWith = nil
		let foreignDoc = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 1,
			"vaultId": "foreign-vault",
			"generation": 1,
			"projectLabel": "foreign",
			"bindings": [
				[
					"id": "bind_foreign",
					"generation": 1,
					"environment": "live",
					"key": "FOREIGN_TOKEN",
					"label": "api.foreign.com",
					"hiddenForm": "lpm_••••",
					"placeholderShape": "alnum32",
					"state": ["status": "active"],
					"spec": [
						"kind": "http",
						"hosts": ["api.foreign.com"],
						"placements": [["kind": "authorization-bearer"]],
						"pathPolicy": ["mode": "deny-list", "denied": []],
						"isAdminClass": false,
					],
				]
			],
		])
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: bindingsAccount, data: foreignDoc)
		service.processNoticeForTesting([
			"type": "notice",
			"notice": "project_in_use",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
		], identity: identity)
		fakeKeychain.failReadsWith = .macLocked
		let lockedForeignResp = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"environment": "live",
		])
		#expect(lockedForeignResp["ok"] as? Bool == false)
		#expect((lockedForeignResp["error"] as? [String: Any])?["code"] as? String == "mac_locked")

		// Canonically equivalent Unicode vault IDs (NFC `é` vs NFD `e\u{0301}`) MUST NOT match ownership.
		fakeKeychain.failReadsWith = nil
		let nfcVaultId = "proj-caf\u{00E9}"
		let nfdVaultId = "proj-cafe\u{0301}"
		let nfcAccount = AgentKeychainGroup.bindingsAccount(vaultId: nfcVaultId)
		let nfdDoc = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 1,
			"vaultId": nfdVaultId,
			"generation": 1,
			"projectLabel": "nfd",
			"bindings": [],
		])
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: nfcAccount, data: nfdDoc)
		let unicodeMismatchResp = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": homeDigest],
			"vaultId": nfcVaultId,
			"environment": "live",
		])
		#expect(unicodeMismatchResp["ok"] as? Bool == false)
		#expect((unicodeMismatchResp["error"] as? [String: Any])?["code"] as? String == "session_refused")

		// Independent NFC vs NFD cache warming and `project_changed` eviction.
		let nfcProt = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 1, "vaultId": nfcVaultId, "generation": 1, "public": [:], "destinations": [],
		])
		let nfdProt = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 1, "vaultId": nfdVaultId, "generation": 1, "public": [:], "destinations": [],
		])
		let nfcBindings = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 1, "vaultId": nfcVaultId, "generation": 1, "projectLabel": "nfc", "bindings": [],
		])
		let nfdBindings = try JSONSerialization.data(withJSONObject: [
			"schemaVersion": 1, "vaultId": nfdVaultId, "generation": 1, "projectLabel": "nfd", "bindings": [],
		])
		fakeKeychain.put(group: AgentKeychainGroup.shared, service: sharedService, account: nfcVaultId, data: validValues)
		fakeKeychain.put(group: AgentKeychainGroup.shared, service: sharedService, account: nfdVaultId, data: validValues)
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: AgentKeychainGroup.protectionAccount(vaultId: nfcVaultId), data: nfcProt)
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: AgentKeychainGroup.protectionAccount(vaultId: nfdVaultId), data: nfdProt)
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: nfcAccount, data: nfcBindings)
		fakeKeychain.put(group: AgentKeychainGroup.broker, service: brokerService, account: AgentKeychainGroup.bindingsAccount(vaultId: nfdVaultId), data: nfdBindings)
		service.processNoticeForTesting(["type": "notice", "notice": "project_in_use", "home": ["homeDigest": homeDigest], "vaultId": nfcVaultId], identity: identity)
		service.processNoticeForTesting(["type": "notice", "notice": "project_in_use", "home": ["homeDigest": homeDigest], "vaultId": nfdVaultId], identity: identity)
		fakeKeychain.failReadsWith = .macLocked
		// Evicting NFC must NOT evict NFD.
		service.processNoticeForTesting(["type": "notice", "notice": "project_changed", "home": ["homeDigest": homeDigest], "vaultId": nfcVaultId], identity: identity)
		let nfcAfterEvict = service.handleInspectBindings(["type": "inspect_bindings", "home": ["homeDigest": homeDigest], "vaultId": nfcVaultId, "environment": "live"])
		let nfdStillWarm = service.handleInspectBindings(["type": "inspect_bindings", "home": ["homeDigest": homeDigest], "vaultId": nfdVaultId, "environment": "live"])
		#expect(nfcAfterEvict["ok"] as? Bool == false)
		#expect(nfdStillWarm["ok"] as? Bool == true)
	}

	@Test("inspect_bindings projects PostgreSQL database and role scope without leaking credentials")
	func inspectBindingsProjectsPostgresDatabaseAndRole() throws {
		let fakeKeychain = InspectFakeKeychain()
		let service = try AgentService(agentVersion: "1.3.1", keychain: fakeKeychain)
		let homeDigest = String(repeating: "c", count: 64)
		let vaultId = "vault-pg-inspect"
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: nil)

		let bindingsDoc: [String: Any] = [
			"schemaVersion": 1,
			"vaultId": vaultId,
			"generation": 1,
			"projectLabel": "Analytics App",
			"bindings": [
				[
					"id": "bind-pg-1",
					"generation": 1,
					"environment": "live",
					"key": "DATABASE_URL",
					"label": "db.example.com:5432",
					"hiddenForm": "postgresql://analytics_ro:[hidden]@db.example.com:5432/analytics?sslmode=require",
					"placeholderShape": "postgresql-stand-in",
					"state": ["status": "active"],
					"spec": [
						"kind": "postgresql",
						"host": "db.example.com",
						"port": 5432,
						"database": "analytics",
						"user": "analytics_ro",
					],
				]
			],
		]
		let bindingsData = try JSONSerialization.data(withJSONObject: bindingsDoc)
		fakeKeychain.put(
			group: AgentKeychainGroup.broker,
			service: brokerService,
			account: AgentKeychainGroup.bindingsAccount(vaultId: vaultId),
			data: bindingsData
		)

		let response = service.handleInspectBindings([
			"type": "inspect_bindings",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"environment": "live",
			"key": "DATABASE_URL",
		])
		#expect(response["ok"] as? Bool == true)
		let bindings = try #require(response["bindings"] as? [[String: Any]])
		#expect(bindings.count == 1)
		let pg = try #require(bindings.first)
		#expect(pg["kind"] as? String == "postgresql")
		#expect(pg["hosts"] as? [String] == ["db.example.com"])
		#expect(pg["pathPolicySummary"] as? String == "database analytics as analytics_ro (PostgreSQL proxy)")
	}

	@Test("idle maintenance ticks skip redundant core ticks and persistent state exports until state mutates")
	func idleMaintenanceTicksSkipRedundantWorkUntilStateMutates() throws {
		let fakeKeychain = InspectFakeKeychain()
		let service = try AgentService(agentVersion: "1.3.1", keychain: fakeKeychain)

		// Initial startup tick performs one maintenance pass and exports initial state.
		service.runMaintenanceTick()
		service.flushPersistenceForTesting()
		#expect(service.maintenanceCoreTickCountForTesting == 1)
		#expect(service.persistentStateExportCountForTesting == 1)

		// Subsequent idle ticks perform zero core ticks and zero persistent-state exports.
		for _ in 0..<50 {
			service.runMaintenanceTick()
		}
		service.flushPersistenceForTesting()
		#expect(service.maintenanceCoreTickCountForTesting == 1)
		#expect(service.persistentStateExportCountForTesting == 1)

		// A state-mutating notice marks state dirty so the next tick runs and exports once.
		let identity = AgentPeerIdentity(
			pid: 4242,
			auditSessionId: 100001,
			desktopSessionId: "501-100001",
			isGraphicalDesktopSession: true,
			signedClientVersion: "0.91.0",
			appLabel: "Terminal",
			agentQualifier: nil
		)
		service.processNoticeForTesting([
			"type": "notice",
			"notice": "project_changed",
			"home": ["homeDigest": String(repeating: "d", count: 64)],
			"vaultId": "vault-idle-test",
		], identity: identity)
		service.runMaintenanceTick()
		service.flushPersistenceForTesting()
		#expect(service.maintenanceCoreTickCountForTesting == 2)
		#expect(service.persistentStateExportCountForTesting == 2)

		// Once clean and idle again, further ticks short-circuit cleanly.
		for _ in 0..<10 {
			service.runMaintenanceTick()
		}
		service.flushPersistenceForTesting()
		#expect(service.maintenanceCoreTickCountForTesting == 2)
		#expect(service.persistentStateExportCountForTesting == 2)
	}

	@Test("CLI message classification routes fast-control RPCs and fails closed for blocking or oversized payloads")
	func cliMessageClassificationRoutesAndFailsClosed() throws {
		let service = try AgentService(agentVersion: "1.3.1", keychain: InspectFakeKeychain())

		func makeXPCMessage(data: Data) -> xpc_object_t {
			let msg = xpc_dictionary_create(nil, nil, 0)
			data.withUnsafeBytes { bytes in
				if let base = bytes.baseAddress, bytes.count > 0 {
					xpc_dictionary_set_data(msg, "payload", base, bytes.count)
				}
			}
			return msg
		}

		for fastType in ["hello", "renew_session", "close_session", "session_status", "cancel_session_queries", "session_log", "notice"] {
			let data = try JSONSerialization.data(withJSONObject: ["type": fastType])
			let result = service.classifyCLIMessageForTesting(makeXPCMessage(data: data))
			#expect(result?.type == fastType)
			#expect(result?.isFastControl == true)
		}

		for blockingType in ["keychain_batch", "open_session", "inspect_bindings"] {
			let data = try JSONSerialization.data(withJSONObject: ["type": blockingType])
			let result = service.classifyCLIMessageForTesting(makeXPCMessage(data: data))
			#expect(result?.type == blockingType)
			#expect(result?.isFastControl == false)
		}

		let oversized = Data(("{\"type\":\"hello\",\"pad\":\"" + String(repeating: "x", count: 4200) + "\"}").utf8)
		#expect(service.classifyCLIMessageForTesting(makeXPCMessage(data: oversized)) == nil)
		#expect(service.classifyCLIMessageForTesting(makeXPCMessage(data: Data("not-json".utf8))) == nil)
		#expect(service.classifyCLIMessageForTesting(makeXPCMessage(data: Data())) == nil)
		#expect(service.classifyCLIMessageForTesting(makeXPCMessage(data: Data("{\"type\":123}".utf8))) == nil)

		let duplicateType = Data("{\"type\":\"hello\",\"type\":\"keychain_batch\"}".utf8)
		let expectedDuplicateType = try #require((JSONSerialization.jsonObject(with: duplicateType) as? [String: Any])?["type"] as? String)
		let duplicateResult = service.classifyCLIMessageForTesting(makeXPCMessage(data: duplicateType))
		#expect(duplicateResult?.type == expectedDuplicateType)
		#expect(duplicateResult?.isFastControl == (expectedDuplicateType == "hello"))
	}

	@Test("failed keychain batch that populated locked cache still wakes maintenance ticks")
	func failedKeychainBatchAfterLockedCacheStillWakesMaintenance() throws {
		final class FailingOverridesKeychain: AgentKeychainAccessing, @unchecked Sendable {
			private let lock = NSLock()
			var items: [String: (data: Data, access: AgentKeychainAccessClass, mdat: String)] = [:]
			var failAccount: String?

			private func key(_ g: String, _ s: String, _ a: String) -> String { "\(g)\0\(s)\0\(a)" }
			func put(group: String, service: String, account: String, data: Data) {
				lock.withLock { items[key(group, service, account)] = (data, .automatic, "2026-12-22T00:00:00Z") }
			}
			func readItem(group: String, service: String, account: String, authContext: LAContext?, nonInteractive: Bool) throws(AgentKeychainError) -> (data: AgentSecretBytes, access: AgentKeychainAccessClass, mdat: String)? {
				if lock.withLock({ failAccount == account }) { throw .accessDenied }
				guard let entry = lock.withLock({ items[key(group, service, account)] }) else { return nil }
				return (AgentSecretBytes(copying: entry.data), entry.access, entry.mdat)
			}
			func readAttributes(group: String, service: String, account: String, authContext: LAContext?) throws(AgentKeychainError) -> AgentKeychainAttributes? {
				guard let entry = lock.withLock({ items[key(group, service, account)] }) else { return nil }
				return AgentKeychainAttributes(access: entry.access, mdatFingerprint: entry.mdat)
			}
			func listAccounts(group: String, service: String, matchingAccounts: Set<String>?, authContext: LAContext?) throws(AgentKeychainError) -> [(String, AgentKeychainAccessClass)] { [] }
			func writeItem(group: String, service: String, account: String, secret: AgentSecretBytes, accessIntent: AgentWriteAccessIntent, authContext: LAContext?, addOnly: Bool, updateOnly: Bool, defaultRequireApproval: Bool) throws(AgentKeychainError) -> Bool { true }
			func deleteItem(group: String, service: String, account: String, authContext: LAContext?) throws(AgentKeychainError) -> Bool { false }
		}

		let kc = FailingOverridesKeychain()
		let vaultId = "0123456789abcdef0123456789abcdef"
		let homeDigest = String(repeating: "e", count: 64)
		let sharedService = AgentKeychainGroup.sharedService(credentialScope: nil)
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: nil)
		let overridesAccount = AgentKeychainGroup.sharedRecordAccount(kind: "overrides", vaultId: vaultId)
		kc.put(
			group: AgentKeychainGroup.broker,
			service: brokerService,
			account: AgentKeychainGroup.protectionAccount(vaultId: vaultId),
			data: try JSONSerialization.data(withJSONObject: [
				"schemaVersion": 1, "vaultId": vaultId, "generation": 1, "public": [:], "destinations": [],
			])
		)
		kc.put(
			group: AgentKeychainGroup.shared,
			service: sharedService,
			account: vaultId,
			data: try JSONSerialization.data(withJSONObject: [
				"environments": ["development": ["A": "1"], "production": ["B": "2"]]
			])
		)
		kc.failAccount = overridesAccount

		let service = try AgentService(agentVersion: "1.3.1", keychain: kc)
		service.runMaintenanceTick()
		service.flushPersistenceForTesting()
		#expect(service.maintenanceCoreTickCountForTesting == 1)

		let identity = AgentPeerIdentity(
			pid: 5151,
			auditSessionId: 100001,
			desktopSessionId: "501-100001",
			isGraphicalDesktopSession: true,
			signedClientVersion: "0.91.0",
			appLabel: "Terminal",
			agentQualifier: nil
		)
		let resp = service.processKeychainBatchForTesting([
			"type": "keychain_batch",
			"home": ["homeDigest": homeDigest],
			"vaultId": vaultId,
			"mode": "normal",
			"operations": [[
				"op": "read_data",
				"account": vaultId,
				"environments": ["kind": "named", "names": ["development"]],
			]],
		], identity: identity)
		#expect(resp["ok"] as? Bool == false)

		// Even though the batch failed on the overrides read, values were cached into locked cache,
		// so maintenance ticks MUST keep running rather than short-circuiting.
		service.runMaintenanceTick()
		service.runMaintenanceTick()
		#expect(service.maintenanceCoreTickCountForTesting == 3)
	}

	@Test("closing a session schedules a maintenance tick past the 120s ended-session scrub deadline")
	func closedSessionTicksPastScrubDeadline() throws {
		final class ManualNowBox: @unchecked Sendable {
			private let lock = NSLock()
			private var value: UInt64 = 1_800_000_000_000
			var nowMs: UInt64 {
				get { lock.withLock { value } }
				set { lock.withLock { value = newValue } }
			}
		}

		let clock = ManualNowBox()
		let service = try AgentService(
			agentVersion: "1.3.1",
			keychain: InspectFakeKeychain(),
			nowMsProvider: { clock.nowMs }
		)
		service.runMaintenanceTick()
		service.flushPersistenceForTesting()
		#expect(service.maintenanceCoreTickCountForTesting == 1)

		// Close an unknown or ended session through handleCloseSession (which sets the scrub deadline).
		_ = service.processCloseSessionForTesting(["type": "close_session", "sessionId": "00000000-0000-0000-0000-000000000001"])
		// First tick processes the mutation and settles.
		service.runMaintenanceTick()
		service.flushPersistenceForTesting()
		let settledCount = service.maintenanceCoreTickCountForTesting
		#expect(settledCount == 2)

		// Before +130s, idle ticks do no redundant work.
		clock.nowMs += 60_000
		service.runMaintenanceTick()
		#expect(service.maintenanceCoreTickCountForTesting == settledCount)

		// Once past +130s (exceeding LPMAgentCore's 120s scrub_secrets window), maintenance ticks to reap secrets.
		clock.nowMs += 75_000
		service.runMaintenanceTick()
		#expect(service.maintenanceCoreTickCountForTesting == settledCount + 1)

		// Afterwards, deadline clears and ticks return to idle.
		clock.nowMs += 5_000
		service.runMaintenanceTick()
		#expect(service.maintenanceCoreTickCountForTesting == settledCount + 1)
	}
}
