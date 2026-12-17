import Darwin
import Dispatch
import Foundation
import UserNotifications
import XPC

private struct SendableXPCObject: @unchecked Sendable {
	let raw: xpc_object_t
}

private final class PeerConnectionState: @unchecked Sendable {
	let identity: AgentPeerIdentity
	let isManageChannel: Bool
	var helloVerified = false

	init(identity: AgentPeerIdentity, isManageChannel: Bool) {
		self.identity = identity
		self.isManageChannel = isManageChannel
	}
}

/// Top-level coordinator for `LPM Vault Agent.app`.
/// Hosts both Mach services (`dev.lpm.vault.agent` for CLI and
/// `dev.lpm.vault.agent.manage` for LPM Vault.app), runs the periodic tick and
/// Relay event poll, persists non-secret state/logs to the broker Keychain
/// group, and manages idle exit with `xpc_transaction_begin`/`end`.
final class AgentService: @unchecked Sendable {
	static let idleExitTimeoutSeconds: TimeInterval = 10 * 60
	private static let tickInterval: DispatchTimeInterval = .seconds(5)
	private static let payloadKey = "payload"

	let core: AgentCoreEngine
	let keychain: AgentKeychainAccess
	let approvals: AgentApprovalCoordinator
	let listeners: AgentListenerManager
	private var relayClient: AgentRelayClient!
	private var systemMonitor: AgentSystemMonitor?

	private let cliQueue = DispatchQueue(label: "dev.lpm.vault.agent.cli", qos: .userInitiated, attributes: .concurrent)
	private let manageQueue = DispatchQueue(label: "dev.lpm.vault.agent.manage", qos: .userInitiated)
	private let maintenanceQueue = DispatchQueue(label: "dev.lpm.vault.agent.maintenance", qos: .utility)

	private var cliListener: xpc_connection_t?
	private var manageListener: xpc_connection_t?
	private var tickTimer: DispatchSourceTimer?

	private let stateLock = NSLock()
	private var activeConnectionCount = 0
	private var lastActivityAt = Date()
	private var transactionHeld = false
	private var seenAlertIds: Set<String> = []
	private var lastPersistedState: Data?

	let agentVersion: String

	init(agentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3.1") throws(AgentCoreError) {
		self.agentVersion = agentVersion
		self.core = try AgentCoreEngine()
		self.keychain = AgentKeychainAccess()
		self.approvals = AgentApprovalCoordinator(core: core)
		self.listeners = AgentListenerManager()
		self.relayClient = AgentRelayClient(
			onUnixDial: { [weak listeners] sessionId, bindingId, socketPath in
				listeners?.dialAllowlistedUnixSocket(sessionId: sessionId, bindingId: bindingId, socketPath: socketPath) ?? -1
			},
			onRelayRestarted: { [weak self] in
				self?.regrantSessionsAfterRelayRestart()
			}
		)
		loadPersistentStateFromKeychain()
	}

	func start() {
		let monitor = AgentSystemMonitor { [weak self] event in
			self?.handleSystemLifecycleEvent(event)
		}
		monitor.start()
		self.systemMonitor = monitor

		startMachListener(
			serviceName: AgentPeerRequirements.cliMachService,
			requirement: AgentPeerRequirements.cliRequirement,
			queue: cliQueue,
			isManage: false
		)
		startMachListener(
			serviceName: AgentPeerRequirements.manageMachService,
			requirement: AgentPeerRequirements.vaultRequirement,
			queue: manageQueue,
			isManage: true
		)
		startMaintenanceTimer()
	}

	private func startMachListener(
		serviceName: String,
		requirement: String,
		queue: DispatchQueue,
		isManage: Bool
	) {
		let listener = serviceName.withCString { cName in
			xpc_connection_create_mach_service(cName, queue, UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER))
		}
		let boxedListener = SendableXPCObject(raw: listener)
		xpc_connection_set_event_handler(listener) { [weak self] event in
			guard let self else { return }
			let type = xpc_get_type(event)
			if type == XPC_TYPE_ERROR {
				xpc_connection_cancel(boxedListener.raw)
				return
			}
			guard type == XPC_TYPE_CONNECTION else { return }
			self.acceptIncomingPeer(event, requirement: requirement, queue: queue, isManage: isManage)
		}
		xpc_connection_resume(listener)
		if isManage {
			manageListener = listener
		} else {
			cliListener = listener
		}
	}

	private func acceptIncomingPeer(
		_ peer: xpc_connection_t,
		requirement: String,
		queue: DispatchQueue,
		isManage: Bool
	) {
		let rc = requirement.withCString { cReq in
			xpc_connection_set_peer_code_signing_requirement(peer, cReq)
		}
		guard rc == 0 else {
			xpc_connection_cancel(peer)
			return
		}

		let identity = AgentPeerInspector.inspect(connection: peer)
		let peerState = PeerConnectionState(identity: identity, isManageChannel: isManage)

		stateLock.withLock {
			activeConnectionCount += 1
			lastActivityAt = Date()
		}

		let boxedPeer = SendableXPCObject(raw: peer)
		xpc_connection_set_target_queue(peer, queue)
		xpc_connection_set_event_handler(peer) { [weak self] event in
			guard let self else { return }
			let type = xpc_get_type(event)
			if type == XPC_TYPE_ERROR {
				xpc_connection_cancel(boxedPeer.raw)
				self.stateLock.withLock {
					self.activeConnectionCount = max(0, self.activeConnectionCount - 1)
					self.lastActivityAt = Date()
				}
				return
			}
			guard type == XPC_TYPE_DICTIONARY else {
				xpc_connection_cancel(boxedPeer.raw)
				return
			}
			self.recordActivity()
			self.handlePeerMessage(event, on: boxedPeer.raw, state: peerState)
		}
		xpc_connection_resume(peer)
	}

	private func handlePeerMessage(
		_ message: xpc_object_t,
		on peer: xpc_connection_t,
		state: PeerConnectionState
	) {
		var length = 0
		guard let ptr = xpc_dictionary_get_data(message, Self.payloadKey, &length),
			length > 0,
			length <= 4 * 1024 * 1024
		else {
			sendReply(to: message, on: peer, json: makeErrorResponse(type: "hello", code: "helper_incompatible", message: "Empty or oversized broker payload."))
			return
		}
		let payload = Data(bytes: ptr, count: length)
		guard let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
			sendReply(to: message, on: peer, json: makeErrorResponse(type: "hello", code: "helper_incompatible", message: "Malformed JSON payload."))
			return
		}

		if state.isManageChannel {
			handleManageChannelMessage(root, rawPayload: payload, message: message, on: peer, state: state)
			return
		}

		guard let requestType = root["type"] as? String else {
			sendReply(to: message, on: peer, json: makeErrorResponse(type: "hello", code: "helper_incompatible", message: "Missing request type."))
			return
		}

		if requestType == "hello" {
			let reply = handleHello(root, state: state)
			sendReply(to: message, on: peer, json: reply)
			return
		}

		guard state.helloVerified else {
			sendReply(to: message, on: peer, json: makeErrorResponse(type: requestType, code: "helper_incompatible", message: "hello must succeed before sending any request."))
			return
		}

		guard state.identity.isGraphicalDesktopSession else {
			sendReply(to: message, on: peer, json: makeErrorResponse(type: requestType, code: "session_refused", message: "LPM Vault's helper refused this session because it is not an interactive desktop login."))
			return
		}

		switch requestType {
		case "keychain_batch":
			let reply = handleKeychainBatch(root, rawPayload: payload, state: state)
			sendReply(to: message, on: peer, json: reply)
		case "notice":
			handleNotice(root, state: state)
			if xpc_dictionary_create_reply(message) != nil {
				sendReply(to: message, on: peer, json: ["type": "notice_ack"])
			}
		case "open_session":
			let reply = handleOpenSession(root, state: state)
			sendReply(to: message, on: peer, json: reply)
		case "renew_session":
			let reply = handleRenewSession(root)
			sendReply(to: message, on: peer, json: reply)
		case "close_session":
			let reply = handleCloseSession(root)
			sendReply(to: message, on: peer, json: reply)
		case "session_status":
			let reply = handleSessionStatus(root)
			sendReply(to: message, on: peer, json: reply)
		case "cancel_session_queries":
			let reply = handleCancelSessionQueries(root)
			sendReply(to: message, on: peer, json: reply)
		case "session_log":
			let reply = handleSessionLog(root)
			sendReply(to: message, on: peer, json: reply)
		default:
			sendReply(to: message, on: peer, json: makeErrorResponse(type: requestType, code: "helper_incompatible", message: "Unsupported broker request type: \(requestType)"))
		}
	}

	private func handleHello(_ root: [String: Any], state: PeerConnectionState) -> [String: Any] {
		if !state.isManageChannel && !state.identity.isGraphicalDesktopSession {
			return [
				"type": "hello",
				"ok": false,
				"protocolVersion": Int(AgentPeerRequirements.protocolVersion),
				"agentVersion": agentVersion,
				"minCliProtocol": Int(AgentPeerRequirements.minSupportedCliProtocol),
				"capabilities": [
					"keychainProxy": true,
					"lockedScreenCache": true,
					"level3Sessions": true,
				],
				"error": "session_refused",
				"detail": "LPM Vault's helper refused this session because it is not an interactive desktop login (for example, an SSH session or a tmux/screen server started over SSH).",
			]
		}

		let protocolVersion = (root["protocolVersion"] as? Int) ?? 0
		let minAgentProtocol = (root["minAgentProtocol"] as? Int) ?? 1
		let clientVersion = (root["clientVersion"] as? String) ?? ""

		if protocolVersion < Int(AgentPeerRequirements.minSupportedCliProtocol) {
			return [
				"type": "hello",
				"ok": false,
				"protocolVersion": Int(AgentPeerRequirements.protocolVersion),
				"agentVersion": agentVersion,
				"minCliProtocol": Int(AgentPeerRequirements.minSupportedCliProtocol),
				"error": "client_unsupported",
				"detail": "LPM CLI protocol v\(protocolVersion) is older than LPM Vault Agent's minimum v\(AgentPeerRequirements.minSupportedCliProtocol).",
			]
		}

		if Int(AgentPeerRequirements.protocolVersion) < minAgentProtocol {
			return [
				"type": "hello",
				"ok": false,
				"protocolVersion": Int(AgentPeerRequirements.protocolVersion),
				"agentVersion": agentVersion,
				"minCliProtocol": Int(AgentPeerRequirements.minSupportedCliProtocol),
				"error": "helper_incompatible",
				"detail": "LPM Vault Agent protocol v\(AgentPeerRequirements.protocolVersion) is older than required v\(minAgentProtocol).",
			]
		}

		if !state.isManageChannel {
			let check = AgentPeerInspector.validateCliVersion(
				claimedVersion: clientVersion,
				signedVersion: state.identity.signedClientVersion
			)
			if !check.ok {
				return [
					"type": "hello",
					"ok": false,
					"protocolVersion": Int(AgentPeerRequirements.protocolVersion),
					"agentVersion": agentVersion,
					"minCliProtocol": Int(AgentPeerRequirements.minSupportedCliProtocol),
					"error": "client_unsupported",
					"detail": check.detail ?? "Unsupported CLI version.",
				]
			}
		}

		state.helloVerified = true
		return [
			"type": "hello",
			"ok": true,
			"protocolVersion": Int(AgentPeerRequirements.protocolVersion),
			"agentVersion": agentVersion,
			"minCliProtocol": Int(AgentPeerRequirements.minSupportedCliProtocol),
			"capabilities": [
				"keychainProxy": true,
				"lockedScreenCache": true,
				"level3Sessions": true,
			],
		]
	}

	// MARK: - Manage channel (`dev.lpm.vault.agent.manage`)

	private func handleManageChannelMessage(
		_ root: [String: Any],
		rawPayload: Data,
		message: xpc_object_t,
		on peer: xpc_connection_t,
		state: PeerConnectionState
	) {
		if let type = root["type"] as? String {
			if type == "hello" {
				sendReply(to: message, on: peer, json: handleHello(root, state: state))
				return
			}
			guard state.helloVerified else {
				sendReply(to: message, on: peer, json: ["ok": false, "error": ["code": "helper_incompatible", "message": "hello required first"]])
				return
			}
			if type == "session_log" {
				sendReply(to: message, on: peer, json: handleSessionLog(root))
				return
			}
		}

		guard state.helloVerified else {
			sendReply(to: message, on: peer, json: ["ok": false, "error": ["code": "helper_incompatible", "message": "hello required first"]])
			return
		}

		let nowMs = Self.nowMs()
		do {
			let effData = try core.handleManage(json: rawPayload, nowMs: nowMs)
			if let eff = try? JSONSerialization.jsonObject(with: effData) as? [String: Any] {
				applyCoreEffects(eff)
				if let responseObj = eff["response"] as? [String: Any] {
					sendReply(to: message, on: peer, json: responseObj)
					persistStateIfChanged()
					updateIdleTransaction()
					return
				}
			}
			sendReply(to: message, on: peer, json: ["ok": true])
		} catch {
			sendReply(to: message, on: peer, json: ["ok": false, "error": ["code": "operation_forbidden", "message": "Manage request rejected."]])
		}
		persistStateIfChanged()
		updateIdleTransaction()
	}

	// MARK: - Typed Keychain Batch Proxy

	private func handleKeychainBatch(
		_ root: [String: Any],
		rawPayload: Data,
		state: PeerConnectionState
	) -> [String: Any] {
		guard let homeObj = root["home"] as? [String: Any],
			let homeDigest = homeObj["homeDigest"] as? String,
			let vaultId = root["vaultId"] as? String,
			let operations = root["operations"] as? [[String: Any]]
		else {
			return makeErrorResponse(type: "keychain_batch", code: "scope_denied", message: "Malformed keychain batch request.")
		}
		let credentialScope = homeObj["credentialScope"] as? String
		let mode = (root["mode"] as? String) ?? "normal"
		let allowedStageAccounts = (root["allowedStageAccounts"] as? [String]) ?? []

		let sharedService = AgentKeychainGroup.sharedService(credentialScope: credentialScope)
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: credentialScope)

		// Determine approval requirement directly from the values item's attributes (never trusting client claims).
		let valuesAttrs = try? keychain.readAttributes(
			group: AgentKeychainGroup.shared,
			service: sharedService,
			account: vaultId
		)
		let valuesRequireApproval = (valuesAttrs?.access == .requireApproval)

		// Read authoritative protection record & marker state.
		let protectionMeta = loadProtectionMetadata(brokerService: brokerService, sharedService: sharedService, vaultId: vaultId)
		let sensitiveEnvs = protectionMeta.sensitiveEnvironments
		let generation = protectionMeta.generation

		// Build AccountScopeContext and run LPMAgentCore policy + replay check.
		let existingMarker: [String: Any] = loadExistingMarkerContext(sharedService: sharedService, vaultId: vaultId)
		let scopeCtx: [String: Any] = [
			"vaultId": vaultId,
			"valuesRequireApproval": valuesRequireApproval,
			"allowedStageAccounts": allowedStageAccounts,
			"existingMarker": existingMarker,
		]
		var batchWithoutType = root
		batchWithoutType.removeValue(forKey: "type")

		let nowMs = Self.nowMs()
		let validateObj: [String: Any] = ["request": batchWithoutType, "scope": scopeCtx]
		guard let validateData = try? JSONSerialization.data(withJSONObject: validateObj),
			let valRespData = try? core.validateBatch(json: validateData, nowMs: nowMs),
			let valResp = try? JSONSerialization.jsonObject(with: valRespData) as? [String: Any]
		else {
			return makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: "Failed to validate batch policy.")
		}
		guard (valResp["valid"] as? Bool) == true else {
			let violation = (valResp["violation"] as? String) ?? "Keychain batch denied by policy."
			return makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: violation)
		}
		let cachedReplays = (valResp["cachedReplays"] as? [String: [String: Any]]) ?? [:]

		// Determine required environment classes across all operations.
		var requiredClasses = Set<String>()
		for op in operations {
			if let envsObj = op["environments"] as? [String: Any],
				let kind = envsObj["kind"] as? String
			{
				if kind == "all_project_environments" {
					requiredClasses.insert("development")
					requiredClasses.insert("production")
				} else if kind == "named", let names = envsObj["names"] as? [String] {
					for name in names {
						requiredClasses.insert(AgentBlobProjector.classifyEnvironment(name, sensitiveEnvironments: sensitiveEnvs))
					}
				}
			}
		}
		if requiredClasses.isEmpty {
			requiredClasses.insert("development")
		}

		// Locked-screen cache-only serving (§6.3): never prompts, fails fast on writes.
		if mode == "locked_screen_cache_only" {
			return executeLockedScreenBatch(
				homeObj: homeObj,
				vaultId: vaultId,
				operations: operations,
				sensitiveEnvs: sensitiveEnvs,
				requiredClasses: requiredClasses,
				generation: generation,
				state: state,
				nowMs: nowMs
			)
		}

		// Acquire approval windows for each required class when approval is On.
		var windowIdsByClass: [String: String] = [:]
		if valuesRequireApproval {
			for envClass in requiredClasses.sorted() {
				let outcome = approvals.acquireWindow(
					homeDigest: homeDigest,
					credentialScope: credentialScope,
					vaultId: vaultId,
					projectLabel: vaultId,
					desktopSessionId: state.identity.desktopSessionId,
					environmentClass: envClass,
					appLabel: state.identity.appLabel,
					agentQualifier: state.identity.agentQualifier,
					currentGeneration: generation,
					nowMs: nowMs
				)
				switch outcome {
				case .approved(let windowId):
					windowIdsByClass[envClass] = windowId
				case .declined(let retrySecs):
					return [
						"type": "keychain_batch",
						"ok": false,
						"results": [],
						"error": [
							"code": "approval_declined",
							"message": "Env access approval was declined; wait before retrying or approve in LPM Vault.",
							"retryAfterSecs": retrySecs,
						],
					]
				case .cancelled:
					return makeErrorResponse(type: "keychain_batch", code: "approval_cancelled", message: "Env access approval was cancelled; no secrets were released.")
				case .macLocked:
					return makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
				case .unavailable(let detail):
					return makeErrorResponse(type: "keychain_batch", code: "approval_unavailable", message: detail)
				}
			}
		}

		let primaryWindowId = windowIdsByClass["production"] ?? windowIdsByClass["development"]
		let authContext = primaryWindowId.flatMap { approvals.context(forWindowId: $0) }
		let projectScopedAccounts = buildProjectScopedAccountSet(vaultId: vaultId, allowedStageAccounts: allowedStageAccounts)

		var results: [[String: Any]] = []
		results.reserveCapacity(operations.count)

		for (idx, op) in operations.enumerated() {
			if let replayed = cachedReplays[String(idx)] {
				results.append(replayed)
				continue
			}
			guard let opKind = op["op"] as? String else {
				return makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: "Missing op kind.")
			}

			do {
				switch opKind {
				case "read_data":
					guard let account = op["account"] as? String else {
						return makeErrorResponse(type: "keychain_batch", code: "scope_denied", message: "Missing account.")
					}
					let includeAccess = (op["include_access"] as? Bool) ?? (op["includeAccess"] as? Bool) ?? false
					let opAllowedClasses = allowedClassesForOperation(op, sensitiveEnvs: sensitiveEnvs, approvedClasses: requiredClasses)

					// Fast path: check mdat and serve from window copy when unchanged (§14).
					var itemSecret: AgentSecretBytes?
					var itemAccess: AgentKeychainAccessClass?

					if let winId = primaryWindowId,
						let attrs = try keychain.readAttributes(group: AgentKeychainGroup.shared, service: sharedService, account: account)
					{
						itemAccess = attrs.access
						if let cached = tryWindowCopyGet(
							homeObj: homeObj,
							vaultId: vaultId,
							envClass: windowIdsByClass["production"] != nil ? "production" : "development",
							generation: generation,
							windowId: winId,
							account: account,
							mdat: attrs.mdatFingerprint,
							state: state,
							nowMs: nowMs
						) {
							itemSecret = cached
						}
					}

					if itemSecret == nil {
						if let read = try keychain.readItem(
							group: AgentKeychainGroup.shared,
							service: sharedService,
							account: account,
							authContext: authContext,
							nonInteractive: !valuesRequireApproval
						) {
							itemSecret = read.data
							itemAccess = read.access
							if let winId = primaryWindowId {
								putWindowCopy(
									homeObj: homeObj,
									vaultId: vaultId,
									envClass: windowIdsByClass["production"] != nil ? "production" : "development",
									generation: generation,
									windowId: winId,
									account: account,
									mdat: read.mdat,
									payload: read.data,
									state: state,
									nowMs: nowMs
								)
							}
							// Maintain §6.3 locked-screen copy for protected projects.
							if protectionMeta.isProtected {
								putLockedCache(
									homeObj: homeObj,
									vaultId: vaultId,
									envClass: requiredClasses.contains("production") ? "production" : "development",
									generation: generation,
									account: account,
									windowId: primaryWindowId,
									approvalMode: valuesRequireApproval ? "require_window" : "approval_off",
									payload: read.data,
									state: state,
									nowMs: nowMs
								)
							}
						}
					}

					var resultEntry: [String: Any] = ["kind": "data"]
					if includeAccess, let access = itemAccess {
						resultEntry["access"] = access.rawValue
					}
					if let secret = itemSecret {
						let finalPayload: AgentSecretBytes
						var projected = false
						var tainted: [[String]] = []
						if account == vaultId, opAllowedClasses.count < 2,
							let proj = AgentBlobProjector.projectValuesBlob(
								raw: secret,
								sensitiveEnvironments: sensitiveEnvs,
								allowedClasses: opAllowedClasses
							)
						{
							finalPayload = proj.data
							projected = proj.projected
							tainted = proj.crossClassTaintedKeys
						} else if account == AgentKeychainGroup.sharedRecordAccount(kind: "overrides", vaultId: vaultId),
							opAllowedClasses.count < 2,
							let proj = AgentBlobProjector.projectOverridesRecord(
								expectedVaultId: vaultId,
								raw: secret,
								sensitiveEnvironments: sensitiveEnvs,
								allowedClasses: opAllowedClasses
							)
						{
							finalPayload = proj.data
							projected = proj.projected
						} else {
							finalPayload = secret
						}
						resultEntry["data"] = finalPayload.copiedData().base64EncodedString()
						if projected {
							resultEntry["projected"] = true
						}
						if !tainted.isEmpty {
							resultEntry["cross_class_tainted_keys"] = tainted
						}
					}
					results.append(resultEntry)

				case "read_attributes":
					guard let account = op["account"] as? String else {
						return makeErrorResponse(type: "keychain_batch", code: "scope_denied", message: "Missing account.")
					}
					let attrs = try keychain.readAttributes(group: AgentKeychainGroup.shared, service: sharedService, account: account)
					var entry: [String: Any] = ["kind": "attributes"]
					if let access = attrs?.access {
						entry["access"] = access.rawValue
					}
					results.append(entry)

				case "scoped_list":
					let listed = try keychain.listAccounts(
						group: AgentKeychainGroup.shared,
						service: sharedService,
						matchingAccounts: projectScopedAccounts
					)
					let pairs: [[String]] = listed.map { [$0.0, $0.1.rawValue] }
					results.append(["kind": "accounts", "accounts": pairs])

				case "update", "add":
					guard let account = op["account"] as? String,
						let operationId = (op["operation_id"] as? String) ?? (op["operationId"] as? String),
						let base64Data = op["data"] as? String,
						let rawBytes = Data(base64Encoded: base64Data),
						let accessStr = op["access"] as? String,
						let accessIntent = AgentWriteAccessIntent(rawValue: accessStr)
					else {
						return makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: "Malformed write operation.")
					}
					let secret = AgentSecretBytes(copying: rawBytes)
					let applied = try keychain.writeItem(
						group: AgentKeychainGroup.shared,
						service: sharedService,
						account: account,
						secret: secret,
						accessIntent: accessIntent,
						authContext: authContext,
						addOnly: opKind == "add"
					)
					let entry: [String: Any] = ["kind": "written", "applied": applied]
					recordReplayOutcome(homeDigest: homeDigest, vaultId: vaultId, operationId: operationId, result: entry, nowMs: nowMs)
					results.append(entry)

				case "delete":
					guard let account = op["account"] as? String,
						let operationId = (op["operation_id"] as? String) ?? (op["operationId"] as? String)
					else {
						return makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: "Malformed delete operation.")
					}
					let existed = try keychain.deleteItem(
						group: AgentKeychainGroup.shared,
						service: sharedService,
						account: account,
						authContext: authContext
					)
					let entry: [String: Any] = ["kind": "deleted", "existed": existed]
					recordReplayOutcome(homeDigest: homeDigest, vaultId: vaultId, operationId: operationId, result: entry, nowMs: nowMs)
					results.append(entry)

				default:
					return makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: "Unsupported operation: \(opKind)")
				}
			} catch {
				return mapKeychainError(type: "keychain_batch", error: error)
			}
		}

		updateIdleTransaction()
		return [
			"type": "keychain_batch",
			"ok": true,
			"results": results,
		]
	}

	private func executeLockedScreenBatch(
		homeObj: [String: Any],
		vaultId: String,
		operations: [[String: Any]],
		sensitiveEnvs: Set<String>,
		requiredClasses: Set<String>,
		generation: UInt64,
		state: PeerConnectionState,
		nowMs: UInt64
	) -> [String: Any] {
		var results: [[String: Any]] = []
		let envClass = requiredClasses.contains("production") ? "production" : "development"
		for op in operations {
			guard let opKind = op["op"] as? String else {
				return makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
			}
			guard opKind == "read_data", let account = op["account"] as? String else {
				return makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
			}
			guard let cached = tryLockedCacheGet(
				homeObj: homeObj,
				vaultId: vaultId,
				envClass: envClass,
				generation: generation,
				account: account,
				windowId: nil,
				state: state,
				nowMs: nowMs
			) else {
				return makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
			}
			results.append([
				"kind": "data",
				"data": cached.copiedData().base64EncodedString(),
			])
		}
		return ["type": "keychain_batch", "ok": true, "results": results]
	}

	// MARK: - Fire-and-forget Notices (§6.3)

	private func handleNotice(_ root: [String: Any], state: PeerConnectionState) {
		guard let noticeKind = root["notice"] as? String,
			let homeObj = root["home"] as? [String: Any],
			let vaultId = root["vaultId"] as? String
		else {
			return
		}
		let credentialScope = homeObj["credentialScope"] as? String
		let sharedService = AgentKeychainGroup.sharedService(credentialScope: credentialScope)
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: credentialScope)
		let nowMs = Self.nowMs()

		if noticeKind == "project_changed" {
			let clearReq: [String: Any] = ["action": "clear_locked_screen_cache", "vaultId": vaultId]
			if let data = try? JSONSerialization.data(withJSONObject: clearReq) {
				_ = try? core.handleManage(json: data, nowMs: nowMs)
			}
			return
		}

		if noticeKind == "project_in_use" {
			let protectionMeta = loadProtectionMetadata(brokerService: brokerService, sharedService: sharedService, vaultId: vaultId)
			guard protectionMeta.isProtected else { return }
			// Only warm approval-Off items passively (approval-On items require a live window).
			let valuesAttrs = try? keychain.readAttributes(group: AgentKeychainGroup.shared, service: sharedService, account: vaultId)
			guard valuesAttrs?.access == .automatic else { return }
			for account in [
				vaultId,
				AgentKeychainGroup.sharedMarkerAccount(vaultId: vaultId),
				AgentKeychainGroup.sharedRecordAccount(kind: "protection", vaultId: vaultId),
				AgentKeychainGroup.sharedRecordAccount(kind: "brokered", vaultId: vaultId),
				AgentKeychainGroup.sharedRecordAccount(kind: "overrides", vaultId: vaultId),
			] {
				if let read = try? keychain.readItem(
					group: AgentKeychainGroup.shared,
					service: sharedService,
					account: account,
					authContext: nil,
					nonInteractive: true
				) {
					putLockedCache(
						homeObj: homeObj,
						vaultId: vaultId,
						envClass: "development",
						generation: protectionMeta.generation,
						account: account,
						windowId: nil,
						approvalMode: "approval_off",
						payload: read.data,
						state: state,
						nowMs: nowMs
					)
				}
			}
			updateIdleTransaction()
		}
	}

	// MARK: - Level-3 Sessions

	private func handleOpenSession(_ root: [String: Any], state: PeerConnectionState) -> [String: Any] {
		guard let homeObj = root["home"] as? [String: Any],
			let homeDigest = homeObj["homeDigest"] as? String,
			let vaultId = root["vaultId"] as? String,
			let environment = root["environment"] as? String
		else {
			return makeErrorResponse(type: "open_session", code: "scope_denied", message: "Malformed OpenSessionRequest.")
		}
		let credentialScope = homeObj["credentialScope"] as? String
		let sharedService = AgentKeychainGroup.sharedService(credentialScope: credentialScope)
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: credentialScope)

		let protectionMeta = loadProtectionMetadata(brokerService: brokerService, sharedService: sharedService, vaultId: vaultId)
		let envClass = AgentBlobProjector.classifyEnvironment(environment, sensitiveEnvironments: protectionMeta.sensitiveEnvironments)

		// Decide approval requirement from the values item's attributes (never trusting credentials ACL alone).
		let valuesAttrs = try? keychain.readAttributes(group: AgentKeychainGroup.shared, service: sharedService, account: vaultId)
		let valuesRequireApproval = (valuesAttrs?.access == .requireApproval)

		let nowMs = Self.nowMs()
		var windowId: String?
		if valuesRequireApproval {
			let outcome = approvals.acquireWindow(
				homeDigest: homeDigest,
				credentialScope: credentialScope,
				vaultId: vaultId,
				projectLabel: vaultId,
				desktopSessionId: state.identity.desktopSessionId,
				environmentClass: envClass,
				appLabel: state.identity.appLabel,
				agentQualifier: state.identity.agentQualifier,
				currentGeneration: protectionMeta.generation,
				nowMs: nowMs
			)
			switch outcome {
			case .approved(let wid):
				windowId = wid
			case .declined(let retrySecs):
				return [
					"type": "open_session",
					"ok": false,
					"error": [
						"code": "approval_declined",
						"message": "Env access approval was declined; wait before retrying or approve in LPM Vault.",
						"retryAfterSecs": retrySecs,
					],
				]
			case .cancelled:
				return makeErrorResponse(type: "open_session", code: "approval_cancelled", message: "Env access approval was cancelled; no secrets were released.")
			case .macLocked:
				return makeErrorResponse(type: "open_session", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
			case .unavailable(let detail):
				return makeErrorResponse(type: "open_session", code: "approval_unavailable", message: detail)
			}
		}

		let authContext = windowId.flatMap { approvals.context(forWindowId: $0) }

		// Read broker bindings and credentials from `.broker` group.
		let bindingsAccount = AgentKeychainGroup.bindingsAccount(vaultId: vaultId)
		let credentialsAccount = AgentKeychainGroup.credentialsAccount(vaultId: vaultId)
		guard let bindingsRead = try? keychain.readItem(
			group: AgentKeychainGroup.broker,
			service: brokerService,
			account: bindingsAccount,
			authContext: nil,
			nonInteractive: true
		),
			let bindingsDoc = try? JSONSerialization.jsonObject(with: bindingsRead.data.copiedData()) as? [String: Any],
			let bindingsList = bindingsDoc["bindings"] as? [[String: Any]]
		else {
			return makeErrorResponse(type: "open_session", code: "credential_held", message: "No brokered bindings found for this project.")
		}
		let bindingsGeneration = (bindingsDoc["generation"] as? UInt64) ?? UInt64((bindingsDoc["generation"] as? Int) ?? 1)
		let preloadEnabled = (bindingsDoc["preloadEnabled"] as? Bool) ?? true

		let credentialsRead: (data: AgentSecretBytes, access: AgentKeychainAccessClass, mdat: String)?
		do {
			credentialsRead = try keychain.readItem(
				group: AgentKeychainGroup.broker,
				service: brokerService,
				account: credentialsAccount,
				authContext: authContext,
				nonInteractive: !valuesRequireApproval
			)
		} catch {
			return mapKeychainError(type: "open_session", error: error)
		}
		guard let credentialsRead,
			let credSecrets = decodeBrokerCredentialsMap(credentialsRead.data)
		else {
			return makeErrorResponse(type: "open_session", code: "credential_held", message: "Brokered credentials for this project are missing or unreadable.")
		}

		let requestedBindingIds: Set<String>? = (root["bindingIds"] as? [String]).map(Set.init)
		var blobs: [AgentSecretBytes] = []
		var pgInputs: [[String: Any]] = []
		var httpInputs: [[String: Any]] = []
		var unixSocketBindings: [String: String] = [:]

		for entry in bindingsList {
			guard let envName = entry["environment"] as? String,
				envName == environment,
				let enabled = entry["enabled"] as? Bool,
				enabled,
				let bindingId = entry["bindingId"] as? String,
				let envKey = entry["envKey"] as? String,
				let kind = entry["kind"] as? String,
				let secret = credSecrets[bindingId]
			else {
				continue
			}
			if let requestedBindingIds, !requestedBindingIds.contains(bindingId) {
				continue
			}
			blobs.append(secret)
			let blobIdx = blobs.count

			if kind == "postgresql", let pgConfig = entry["postgresql"] as? [String: Any] {
				if let socketPath = pgConfig["unixSocketPath"] as? String, !socketPath.isEmpty {
					unixSocketBindings[bindingId] = socketPath
				}
				var item: [String: Any] = [
					"bindingId": bindingId,
					"envKey": envKey,
					"binding": pgConfig,
					"passwordBlob": blobIdx,
				]
				if let maxConn = entry["maxConnections"] { item["maxConnections"] = maxConn }
				if let lifetime = entry["lifetimeSecs"] { item["lifetimeSecs"] = lifetime }
				pgInputs.append(item)
			} else if kind == "http", let httpConfig = entry["http"] as? [String: Any] {
				var item: [String: Any] = [
					"bindingId": bindingId,
					"envKey": envKey,
					"binding": httpConfig,
					"secretBlob": blobIdx,
				]
				if let lifetime = entry["lifetimeSecs"] { item["lifetimeSecs"] = lifetime }
				httpInputs.append(item)
			}
		}

		var requestWithoutType = root
		requestWithoutType.removeValue(forKey: "type")
		var metadataObj: [String: Any] = [
			"desktopSessionId": state.identity.desktopSessionId,
			"appLabel": state.identity.appLabel,
			"approvalMode": valuesRequireApproval ? "require_window" : "approval_off",
			"bindingsGeneration": bindingsGeneration,
			"sensitiveEnvironments": Array(protectionMeta.sensitiveEnvironments).sorted(),
			"preloadEnabled": preloadEnabled,
		]
		if let qualifier = state.identity.agentQualifier {
			metadataObj["agentQualifier"] = qualifier
		}
		if let windowId {
			metadataObj["windowId"] = windowId
		}

		let openInputObj: [String: Any] = [
			"request": requestWithoutType,
			"metadata": metadataObj,
			"pgBindings": pgInputs,
			"httpBindings": httpInputs,
		]
		guard let openInputJSON = try? JSONSerialization.data(withJSONObject: openInputObj) else {
			return makeErrorResponse(type: "open_session", code: "helper_incompatible", message: "Failed to encode OpenSession frame.")
		}
		let inputFrame = AgentLPMFFrame.encode(json: openInputJSON, blobs: blobs)

		let decodedOutput: AgentLPMFFrame.Decoded
		do {
			decodedOutput = try core.openSession(frame: inputFrame, nowMs: nowMs)
		} catch .refused(let errData) {
			if let errObj = try? JSONSerialization.jsonObject(with: errData) as? [String: Any] {
				return ["type": "open_session", "ok": false, "error": errObj]
			}
			return makeErrorResponse(type: "open_session", code: "scope_denied", message: "Session open refused.")
		} catch {
			return makeErrorResponse(type: "open_session", code: "relay_unavailable", message: "Agent core failed to prepare session.")
		}

		guard let outJSON = try? JSONSerialization.jsonObject(with: decodedOutput.json) as? [String: Any],
			let openedFramed = outJSON["opened"] as? [String: Any],
			let sessionId = openedFramed["sessionId"] as? String,
			let relayFrameBlobIdx = outJSON["relayGrantFrameBlob"] as? Int,
			let relayGrantFrame = decodedOutput.blob(at: relayFrameBlobIdx)
		else {
			return makeErrorResponse(type: "open_session", code: "relay_unavailable", message: "Malformed OpenSession output from Agent core.")
		}

		// Extract ports to bind Agent-owned loopback listeners before pushing grant to Relay.
		let pgFramed = (openedFramed["pgGrants"] as? [[String: Any]]) ?? []
		let pgPorts: [UInt16] = pgFramed.compactMap { ($0["localPort"] as? Int).flatMap(UInt16.init(exactly:)) }
		let httpPort: UInt16? = (openedFramed["httpProxy"] as? [String: Any])
			.flatMap { $0["localPort"] as? Int }
			.flatMap(UInt16.init(exactly:))
		let resumePortsSet: Set<UInt16> = {
			guard let resumeMap = root["resumePorts"] as? [String: Int] else { return [] }
			return Set(resumeMap.values.compactMap(UInt16.init(exactly:)))
		}()

		let listenerFds: [Int32]
		do {
			listenerFds = try listeners.bindForSession(
				sessionId: sessionId,
				pgPorts: pgPorts,
				httpPort: httpPort,
				allowResumeReusePorts: resumePortsSet,
				unixSocketBindings: unixSocketBindings
			)
		} catch {
			_ = try? core.abortFailedOpen(sessionId: sessionId)
			return makeErrorResponse(type: "open_session", code: "ports_exhausted", message: "Failed to bind local broker listener port.")
		}

		// Push verbatim LPMF grant + Agent-owned listener FDs to the sandboxed Relay.
		do {
			_ = try relayClient.applyGrant(frame: relayGrantFrame, listenerFds: listenerFds)
		} catch .refused(let errData) {
			listeners.releaseSession(sessionId)
			_ = try? core.abortFailedOpen(sessionId: sessionId)
			if let errObj = try? JSONSerialization.jsonObject(with: errData) as? [String: Any] {
				return ["type": "open_session", "ok": false, "error": errObj]
			}
			return makeErrorResponse(type: "open_session", code: "relay_unavailable", message: "Relay refused session grant.")
		} catch {
			listeners.releaseSession(sessionId)
			_ = try? core.abortFailedOpen(sessionId: sessionId)
			return makeErrorResponse(type: "open_session", code: "relay_unavailable", message: "LPM Vault Relay is unavailable; retry or open LPM Vault.")
		}

		// Materialize CLI OpenedSession JSON by resolving 1-based blob indices.
		guard let materializedSession = materializeOpenedSession(openedFramed, decoded: decodedOutput) else {
			listeners.releaseSession(sessionId)
			_ = try? relayClient.revokeSession(requestJSON: Data("{\"sessionId\":\"\(sessionId)\",\"runEndChecks\":false,\"cancelQueries\":false}".utf8))
			_ = try? core.abortFailedOpen(sessionId: sessionId)
			return makeErrorResponse(type: "open_session", code: "relay_unavailable", message: "Failed to assemble opened session response.")
		}

		persistStateIfChanged()
		updateIdleTransaction()
		return [
			"type": "open_session",
			"ok": true,
			"session": materializedSession,
		]
	}

	private func handleRenewSession(_ root: [String: Any]) -> [String: Any] {
		var body = root
		body.removeValue(forKey: "type")
		guard let data = try? JSONSerialization.data(withJSONObject: body),
			let respData = try? core.renewSession(json: data, nowMs: Self.nowMs()),
			var resp = try? JSONSerialization.jsonObject(with: respData) as? [String: Any]
		else {
			return makeErrorResponse(type: "renew_session", code: "session_not_found", message: "Failed to renew session.")
		}
		resp["type"] = "renew_session"
		return resp
	}

	private func handleCloseSession(_ root: [String: Any]) -> [String: Any] {
		var body = root
		body.removeValue(forKey: "type")
		guard let data = try? JSONSerialization.data(withJSONObject: body),
			let respData = try? core.closeSession(json: data, nowMs: Self.nowMs()),
			let parsed = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
			var resp = parsed["response"] as? [String: Any]
		else {
			return makeErrorResponse(type: "close_session", code: "session_not_found", message: "Failed to close session.")
		}
		if let relayRevoke = parsed["relayRevoke"] as? [String: Any],
			let sid = relayRevoke["sessionId"] as? String
		{
			if let revokeJSON = try? JSONSerialization.data(withJSONObject: relayRevoke) {
				_ = try? relayClient.revokeSession(requestJSON: revokeJSON)
			}
			listeners.releaseSession(sid)
		}
		persistStateIfChanged()
		updateIdleTransaction()
		resp["type"] = "close_session"
		return resp
	}

	private func handleSessionStatus(_ root: [String: Any]) -> [String: Any] {
		var body = root
		body.removeValue(forKey: "type")
		guard let data = try? JSONSerialization.data(withJSONObject: body),
			let respData = try? core.sessionStatus(json: data, nowMs: Self.nowMs()),
			var resp = try? JSONSerialization.jsonObject(with: respData) as? [String: Any]
		else {
			return makeErrorResponse(type: "session_status", code: "session_not_found", message: "Failed to query session status.")
		}
		resp["type"] = "session_status"
		return resp
	}

	private func handleCancelSessionQueries(_ root: [String: Any]) -> [String: Any] {
		var body = root
		body.removeValue(forKey: "type")
		guard let data = try? JSONSerialization.data(withJSONObject: body),
			let respData = try? relayClient.cancelQueries(requestJSON: data),
			var resp = try? JSONSerialization.jsonObject(with: respData) as? [String: Any]
		else {
			return makeErrorResponse(type: "cancel_session_queries", code: "relay_unavailable", message: "Relay unavailable for query cancellation.")
		}
		resp.removeValue(forKey: "abiVersion")
		resp["type"] = "cancel_session_queries"
		return resp
	}

	private func handleSessionLog(_ root: [String: Any]) -> [String: Any] {
		var body = root
		body.removeValue(forKey: "type")
		guard let data = try? JSONSerialization.data(withJSONObject: body),
			let respData = try? core.querySessionLog(json: data),
			var resp = try? JSONSerialization.jsonObject(with: respData) as? [String: Any]
		else {
			return makeErrorResponse(type: "session_log", code: "scope_denied", message: "Invalid session log query (homeDigest is required).")
		}
		resp["type"] = "session_log"
		return resp
	}

	// MARK: - Maintenance, Relay Re-grant, System Events & Idle Exit

	private func startMaintenanceTimer() {
		let timer = DispatchSource.makeTimerSource(queue: maintenanceQueue)
		timer.schedule(deadline: .now() + Self.tickInterval, repeating: Self.tickInterval)
		timer.setEventHandler { [weak self] in
			self?.runMaintenanceTick()
		}
		tickTimer = timer
		timer.resume()
	}

	func runMaintenanceTick() {
		let nowMs = Self.nowMs()
		if let tickData = try? core.tick(nowMs: nowMs),
			let tickObj = try? JSONSerialization.jsonObject(with: tickData) as? [String: Any]
		{
			applyCoreEffects(tickObj)
		}
		pollRelayEvents(nowMs: nowMs)
		persistStateIfChanged()
		checkSecurityAlertsForNotifications(nowMs: nowMs)
		updateIdleTransaction()
		checkIdleExit(nowMs: nowMs)
	}

	private func handleSystemLifecycleEvent(_ event: AgentSystemLifecycleEvent) {
		let nowMs = Self.nowMs()
		if let effData = try? core.handleSystemEvent(event: event.rawValue, nowMs: nowMs),
			let effObj = try? JSONSerialization.jsonObject(with: effData) as? [String: Any]
		{
			applyCoreEffects(effObj)
		}
		if event == .systemWillSleep || event == .fastUserSwitchedOut || event == .sessionLoggingOut {
			approvals.invalidateAllWindows()
		}
		if event == .sessionLoggingOut {
			_ = try? relayClient.revokeAll()
			listeners.closeAll()
			persistStateIfChanged()
			Darwin._exit(0)
		}
		persistStateIfChanged()
		updateIdleTransaction()
	}

	private func regrantSessionsAfterRelayRestart() {
		let nowMs = Self.nowMs()
		guard let decoded = try? core.synthesizeRelayRegrants(nowMs: nowMs),
			let json = try? JSONSerialization.jsonObject(with: decoded.json) as? [String: Any],
			let grants = json["grants"] as? [[String: Any]],
			!grants.isEmpty
		else {
			return
		}
		for item in grants {
			guard let sessionId = item["sessionId"] as? String,
				let blobIdx = item["relayGrantFrameBlob"] as? Int,
				let frame = decoded.blob(at: blobIdx)
			else {
				continue
			}
			let fds = listeners.listenerFds(forSession: sessionId)
			_ = try? relayClient.applyGrant(frame: frame, listenerFds: fds)
		}
	}

	private func applyCoreEffects(_ obj: [String: Any]) {
		if let dismissed = obj["dismissedPromptIds"] as? [String], !dismissed.isEmpty {
			approvals.dismissPrompts(dismissed, outcome: .cancelled)
		}
		if let revokes = obj["relayRevokes"] as? [[String: Any]], !revokes.isEmpty {
			for revoke in revokes {
				if let data = try? JSONSerialization.data(withJSONObject: revoke) {
					_ = try? relayClient.revokeSession(requestJSON: data)
				}
				if let sid = revoke["sessionId"] as? String {
					listeners.releaseSession(sid)
				}
			}
		}
	}

	private func pollRelayEvents(nowMs: UInt64) {
		guard let data = try? relayClient.pollEvents(maxEvents: 256),
			let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			let events = obj["events"] as? [[String: Any]],
			!events.isEmpty
		else {
			return
		}
		for event in events {
			if let eventData = try? JSONSerialization.data(withJSONObject: event) {
				_ = try? core.recordRelayEvent(json: eventData, nowMs: nowMs)
			}
		}
	}

	private func loadPersistentStateFromKeychain() {
		if let read = try? keychain.readItem(
			group: AgentKeychainGroup.broker,
			service: AgentKeychainGroup.brokerBaseService,
			account: AgentKeychainGroup.persistentStateAccount,
			authContext: nil,
			nonInteractive: true
		) {
			let data = read.data.copiedData()
			_ = try? core.importPersistentState(json: data)
			stateLock.withLock {
				lastPersistedState = data
			}
		}
	}

	private func persistStateIfChanged() {
		guard let exported = try? core.exportPersistentState() else { return }
		let changed = stateLock.withLock { () -> Bool in
			if lastPersistedState == exported { return false }
			lastPersistedState = exported
			return true
		}
		guard changed else { return }
		let secret = AgentSecretBytes(copying: exported)
		_ = try? keychain.writeItem(
			group: AgentKeychainGroup.broker,
			service: AgentKeychainGroup.brokerBaseService,
			account: AgentKeychainGroup.persistentStateAccount,
			secret: secret,
			accessIntent: .automatic,
			authContext: nil,
			addOnly: false
		)
	}

	private func checkSecurityAlertsForNotifications(nowMs: UInt64) {
		guard Bundle.main.bundleURL.pathExtension == "app",
			let snapData = try? core.stateSnapshot(nowMs: nowMs),
			let snap = try? JSONSerialization.jsonObject(with: snapData) as? [String: Any],
			let alerts = snap["alerts"] as? [[String: Any]]
		else {
			return
		}
		for alert in alerts {
			guard let alertId = alert["alertId"] as? String,
				let acknowledged = alert["acknowledged"] as? Bool,
				!acknowledged,
				let summary = alert["summary"] as? String
			else {
				continue
			}
			let isNew = stateLock.withLock { seenAlertIds.insert(alertId).inserted }
			guard isNew else { continue }
			let content = UNMutableNotificationContent()
			content.title = "LPM Vault Agent Security Alert"
			content.body = summary
			content.sound = .default
			let request = UNNotificationRequest(identifier: "lpm-alert-\(alertId)", content: content, trigger: nil)
			UNUserNotificationCenter.current().add(request)
		}
	}

	private func updateIdleTransaction() {
		let nowMs = Self.nowMs()
		let keepAlive = hasActiveState(nowMs: nowMs)
		let action: Int = stateLock.withLock {
			if keepAlive && !transactionHeld {
				transactionHeld = true
				return 1
			} else if !keepAlive && transactionHeld {
				transactionHeld = false
				return -1
			}
			return 0
		}
		if action == 1 {
			xpc_transaction_begin()
		} else if action == -1 {
			xpc_transaction_end()
		}
	}

	private func checkIdleExit(nowMs: UInt64) {
		let (connections, idleSeconds) = stateLock.withLock {
			(activeConnectionCount, Date().timeIntervalSince(lastActivityAt))
		}
		guard connections == 0,
			idleSeconds >= Self.idleExitTimeoutSeconds,
			!hasActiveState(nowMs: nowMs)
		else {
			return
		}
		persistStateIfChanged()
		Darwin._exit(0)
	}

	private func hasActiveState(nowMs: UInt64) -> Bool {
		guard let data = try? core.stateSnapshot(nowMs: nowMs),
			let snap = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
		else {
			return false
		}
		let windows = (snap["windows"] as? [Any])?.count ?? 0
		let sessions = (snap["sessions"] as? [Any])?.count ?? 0
		let lockedCacheProjects = (snap["lockedCacheProjects"] as? Int) ?? 0
		return windows > 0 || sessions > 0 || lockedCacheProjects > 0
	}

	private func recordActivity() {
		stateLock.withLock {
			lastActivityAt = Date()
		}
	}

	// MARK: - Helpers

	private struct ProtectionMetadata {
		let isProtected: Bool
		let generation: UInt64
		let sensitiveEnvironments: Set<String>
	}

	private func loadProtectionMetadata(
		brokerService: String,
		sharedService: String,
		vaultId: String
	) -> ProtectionMetadata {
		let brokerRead = try? keychain.readItem(
			group: AgentKeychainGroup.broker,
			service: brokerService,
			account: AgentKeychainGroup.protectionAccount(vaultId: vaultId),
			authContext: nil,
			nonInteractive: true
		)
		let sharedRead = brokerRead ?? (try? keychain.readItem(
			group: AgentKeychainGroup.shared,
			service: sharedService,
			account: AgentKeychainGroup.sharedRecordAccount(kind: "protection", vaultId: vaultId),
			authContext: nil,
			nonInteractive: true
		))
		guard let data = sharedRead?.data.copiedData(),
			let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
		else {
			return ProtectionMetadata(isProtected: false, generation: 0, sensitiveEnvironments: [])
		}
		let gen = (obj["generation"] as? UInt64) ?? UInt64((obj["generation"] as? Int) ?? 0)
		let sensitive = Set((obj["sensitiveEnvironments"] as? [String]) ?? [])
		return ProtectionMetadata(isProtected: true, generation: gen, sensitiveEnvironments: sensitive)
	}

	private func loadExistingMarkerContext(sharedService: String, vaultId: String) -> [String: Any] {
		let markerAccount = AgentKeychainGroup.sharedMarkerAccount(vaultId: vaultId)
		guard let read = try? keychain.readItem(
			group: AgentKeychainGroup.shared,
			service: sharedService,
			account: markerAccount,
			authContext: nil,
			nonInteractive: true
		) else {
			return ["status": "absent"]
		}
		guard let obj = try? JSONSerialization.jsonObject(with: read.data.copiedData()) as? [String: Any],
			let features = obj["features"] as? [String: [String: Any]]
		else {
			return ["status": "corrupted"]
		}
		let hasProtected = features["protected"] != nil
		let hasBrokered = features["brokered"] != nil
		return [
			"status": "parsed",
			"hasProtected": hasProtected,
			"hasBrokered": hasBrokered,
		]
	}

	private func allowedClassesForOperation(
		_ op: [String: Any],
		sensitiveEnvs: Set<String>,
		approvedClasses: Set<String>
	) -> Set<String> {
		guard let envsObj = op["environments"] as? [String: Any],
			let kind = envsObj["kind"] as? String
		else {
			return approvedClasses
		}
		if kind == "named", let names = envsObj["names"] as? [String] {
			var requested = Set<String>()
			for name in names {
				requested.insert(AgentBlobProjector.classifyEnvironment(name, sensitiveEnvironments: sensitiveEnvs))
			}
			return requested.intersection(approvedClasses)
		}
		return approvedClasses
	}

	private func buildProjectScopedAccountSet(vaultId: String, allowedStageAccounts: [String]) -> Set<String> {
		var set: Set<String> = [
			vaultId,
			AgentKeychainGroup.transactionMarkerAccount,
			AgentKeychainGroup.sharedMarkerAccount(vaultId: vaultId),
			AgentKeychainGroup.sharedRecordAccount(kind: "protection", vaultId: vaultId),
			AgentKeychainGroup.sharedRecordAccount(kind: "brokered", vaultId: vaultId),
			AgentKeychainGroup.sharedRecordAccount(kind: "overrides", vaultId: vaultId),
		]
		for stage in allowedStageAccounts {
			set.insert(stage)
		}
		return set
	}

	private func decodeBrokerCredentialsMap(_ raw: AgentSecretBytes) -> [String: AgentSecretBytes]? {
		let data = raw.copiedData()
		guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			return nil
		}
		let map = (obj["credentials"] as? [String: String]) ?? (obj as? [String: String])
		guard let map else { return nil }
		var result: [String: AgentSecretBytes] = [:]
		for (bindingId, b64) in map {
			guard let bytes = Data(base64Encoded: b64) else { return nil }
			result[bindingId] = AgentSecretBytes(copying: bytes)
		}
		return result
	}

	private func materializeOpenedSession(
		_ framed: [String: Any],
		decoded: AgentLPMFFrame.Decoded
	) -> [String: Any]? {
		var session = framed
		if let pgFramed = framed["pgGrants"] as? [[String: Any]] {
			var pgOut: [[String: Any]] = []
			for pg in pgFramed {
				guard let tokIdx = pg["sessionTokenBlob"] as? Int,
					let tokBlob = decoded.blob(at: tokIdx),
					let token = String(data: tokBlob.copiedData(), encoding: .utf8),
					let envBlobMap = pg["standinEnvBlobs"] as? [String: Int]
				else {
					return nil
				}
				var envMap: [String: String] = [:]
				for (k, idx) in envBlobMap {
					guard let blob = decoded.blob(at: idx),
						let val = String(data: blob.copiedData(), encoding: .utf8)
					else {
						return nil
					}
					envMap[k] = val
				}
				var item = pg
				item.removeValue(forKey: "sessionTokenBlob")
				item.removeValue(forKey: "standinEnvBlobs")
				item["sessionToken"] = token
				item["standinEnv"] = envMap
				pgOut.append(item)
			}
			session["pgGrants"] = pgOut
		}
		if let httpFramed = framed["httpProxy"] as? [String: Any] {
			guard let urlIdx = httpFramed["proxyUrlBlob"] as? Int,
				let tokIdx = httpFramed["proxyTokenBlob"] as? Int,
				let urlBlob = decoded.blob(at: urlIdx),
				let tokBlob = decoded.blob(at: tokIdx),
				let proxyUrl = String(data: urlBlob.copiedData(), encoding: .utf8),
				let proxyToken = String(data: tokBlob.copiedData(), encoding: .utf8)
			else {
				return nil
			}
			var httpOut = httpFramed
			httpOut.removeValue(forKey: "proxyUrlBlob")
			httpOut.removeValue(forKey: "proxyTokenBlob")
			httpOut["proxyUrl"] = proxyUrl
			httpOut["proxyToken"] = proxyToken
			session["httpProxy"] = httpOut
		}
		return session
	}

	private func tryWindowCopyGet(
		homeObj: [String: Any],
		vaultId: String,
		envClass: String,
		generation: UInt64,
		windowId: String,
		account: String,
		mdat: String,
		state: PeerConnectionState,
		nowMs: UInt64
	) -> AgentSecretBytes? {
		var req: [String: Any] = [
			"home": homeObj,
			"vaultId": vaultId,
			"desktopSessionId": state.identity.desktopSessionId,
			"environmentClass": envClass,
			"appLabel": state.identity.appLabel,
			"generation": generation,
			"windowId": windowId,
			"account": account,
			"mdatFingerprint": mdat,
		]
		if let q = state.identity.agentQualifier { req["agentQualifier"] = q }
		guard let data = try? JSONSerialization.data(withJSONObject: req),
			let decoded = try? core.windowCopyGet(json: data, nowMs: nowMs),
			let obj = try? JSONSerialization.jsonObject(with: decoded.json) as? [String: Any],
			(obj["hit"] as? Bool) == true,
			let idx = obj["payloadBlob"] as? Int,
			let blob = decoded.blob(at: idx)
		else {
			return nil
		}
		return blob
	}

	private func putWindowCopy(
		homeObj: [String: Any],
		vaultId: String,
		envClass: String,
		generation: UInt64,
		windowId: String,
		account: String,
		mdat: String,
		payload: AgentSecretBytes,
		state: PeerConnectionState,
		nowMs: UInt64
	) {
		var req: [String: Any] = [
			"home": homeObj,
			"vaultId": vaultId,
			"desktopSessionId": state.identity.desktopSessionId,
			"environmentClass": envClass,
			"appLabel": state.identity.appLabel,
			"generation": generation,
			"windowId": windowId,
			"account": account,
			"mdatFingerprint": mdat,
			"payloadBlob": 1,
		]
		if let q = state.identity.agentQualifier { req["agentQualifier"] = q }
		guard let json = try? JSONSerialization.data(withJSONObject: req) else { return }
		let frame = AgentLPMFFrame.encode(json: json, blobs: [payload])
		_ = try? core.windowCopyPut(frame: frame, nowMs: nowMs)
	}

	private func tryLockedCacheGet(
		homeObj: [String: Any],
		vaultId: String,
		envClass: String,
		generation: UInt64,
		account: String,
		windowId: String?,
		state: PeerConnectionState,
		nowMs: UInt64
	) -> AgentSecretBytes? {
		var req: [String: Any] = [
			"home": homeObj,
			"vaultId": vaultId,
			"desktopSessionId": state.identity.desktopSessionId,
			"environmentClass": envClass,
			"appLabel": state.identity.appLabel,
			"generation": generation,
			"account": account,
		]
		if let q = state.identity.agentQualifier { req["agentQualifier"] = q }
		if let windowId { req["windowId"] = windowId }
		guard let data = try? JSONSerialization.data(withJSONObject: req),
			let decoded = try? core.lockedCacheGet(json: data, nowMs: nowMs),
			let obj = try? JSONSerialization.jsonObject(with: decoded.json) as? [String: Any],
			(obj["hit"] as? Bool) == true,
			let idx = obj["payloadBlob"] as? Int,
			let blob = decoded.blob(at: idx)
		else {
			return nil
		}
		return blob
	}

	private func putLockedCache(
		homeObj: [String: Any],
		vaultId: String,
		envClass: String,
		generation: UInt64,
		account: String,
		windowId: String?,
		approvalMode: String,
		payload: AgentSecretBytes,
		state: PeerConnectionState,
		nowMs: UInt64
	) {
		var req: [String: Any] = [
			"home": homeObj,
			"vaultId": vaultId,
			"desktopSessionId": state.identity.desktopSessionId,
			"environmentClass": envClass,
			"appLabel": state.identity.appLabel,
			"generation": generation,
			"account": account,
			"approvalMode": approvalMode,
			"payloadBlob": 1,
		]
		if let q = state.identity.agentQualifier { req["agentQualifier"] = q }
		if let windowId { req["windowId"] = windowId }
		guard let json = try? JSONSerialization.data(withJSONObject: req) else { return }
		let frame = AgentLPMFFrame.encode(json: json, blobs: [payload])
		_ = try? core.lockedCachePut(frame: frame, nowMs: nowMs)
	}

	private func recordReplayOutcome(
		homeDigest: String,
		vaultId: String,
		operationId: String,
		result: [String: Any],
		nowMs: UInt64
	) {
		let obj: [String: Any] = [
			"homeDigest": homeDigest,
			"vaultId": vaultId,
			"operationId": operationId,
			"result": result,
		]
		if let data = try? JSONSerialization.data(withJSONObject: obj) {
			_ = try? core.recordReplay(json: data, nowMs: nowMs)
		}
	}

	private func mapKeychainError(type: String, error: AgentKeychainError) -> [String: Any] {
		switch error {
		case .macLocked:
			return makeErrorResponse(type: type, code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
		case .authFailed:
			return makeErrorResponse(type: type, code: "approval_declined", message: "Env access approval was declined.")
		case .accessDenied:
			return makeErrorResponse(type: type, code: "scope_denied", message: "Keychain access group entitlement denied.")
		case .itemNotFound:
			return makeErrorResponse(type: type, code: "credential_held", message: "Requested Keychain item does not exist.")
		case .osStatus(let status):
			return makeErrorResponse(type: type, code: "approval_unavailable", message: "Keychain error (OSStatus \(status)).")
		case .invalidPayload(let detail):
			return makeErrorResponse(type: type, code: "helper_incompatible", message: detail)
		}
	}

	private func makeErrorResponse(type: String, code: String, message: String) -> [String: Any] {
		var dict: [String: Any] = [
			"type": type,
			"ok": false,
			"error": [
				"code": code,
				"message": message,
			],
		]
		if type == "keychain_batch" {
			dict["results"] = []
		}
		return dict
	}

	private func sendReply(to message: xpc_object_t, on peer: xpc_connection_t, json: [String: Any]) {
		guard let reply = xpc_dictionary_create_reply(message),
			let encoded = try? JSONSerialization.data(withJSONObject: json)
		else {
			return
		}
		encoded.withUnsafeBytes { bytes in
			if let base = bytes.baseAddress, bytes.count > 0 {
				xpc_dictionary_set_data(reply, Self.payloadKey, base, bytes.count)
			}
		}
		xpc_connection_send_message(peer, reply)
	}

	private static func nowMs() -> UInt64 {
		UInt64(Date().timeIntervalSince1970 * 1000)
	}
}
