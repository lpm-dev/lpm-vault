import CryptoKit
import Darwin
import Dispatch
import Foundation
import UserNotifications
import XPC

private struct SendableXPCObject: @unchecked Sendable {
	let raw: xpc_object_t
}

private final class PeerConnectionState: @unchecked Sendable {
	let isManageChannel: Bool
	private let lock = NSLock()
	private var cachedIdentity: AgentPeerIdentity?
	private var verifiedHello = false
	private var closed = false
	private var activeWaiterIds: Set<String> = []

	init(isManageChannel: Bool) {
		self.isManageChannel = isManageChannel
	}

	func resolveIdentity(for peer: xpc_connection_t) -> AgentPeerIdentity {
		if let existing = lock.withLock({ cachedIdentity }) {
			return existing
		}
		let inspected = AgentPeerInspector.inspect(connection: peer)
		return lock.withLock {
			if let existing = cachedIdentity {
				return existing
			}
			cachedIdentity = inspected
			return inspected
		}
	}

	var helloVerified: Bool {
		get { lock.withLock { verifiedHello } }
		set { lock.withLock { verifiedHello = newValue } }
	}

	func registerWaiter(_ waiterId: String) -> Bool {
		lock.withLock {
			guard !closed else { return false }
			activeWaiterIds.insert(waiterId)
			return true
		}
	}

	func unregisterWaiter(_ waiterId: String) {
		_ = lock.withLock {
			activeWaiterIds.remove(waiterId)
		}
	}

	/// Marks the peer closed once and returns `(didClose, activeWaiters)` so
	/// callers decrement connection counts once and cancel any in-flight prompts.
	func markClosedAndDrainWaiters() -> (Bool, [String]) {
		lock.withLock {
			guard !closed else { return (false, []) }
			closed = true
			let waiters = Array(activeWaiterIds)
			activeWaiterIds.removeAll()
			return (true, waiters)
		}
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
	private static let maxWirePayloadBytes = 4 * 1024 * 1024
	private static let maxConcurrentWorkers = 16

	let core: AgentCoreEngine
	let keychain: any AgentKeychainAccessing
	let approvals: AgentApprovalCoordinator
	let listeners: AgentListenerManager
	private var relayClient: AgentRelayClient!
	private var systemMonitor: AgentSystemMonitor?

	private let cliEventQueue = DispatchQueue(label: "dev.lpm.vault.agent.cli.events", qos: .userInitiated)
	private let fastQueue = DispatchQueue(label: "dev.lpm.vault.agent.cli.fast", qos: .userInitiated, attributes: .concurrent)
	private let blockingWorkerOps: OperationQueue = {
		let q = OperationQueue()
		q.name = "dev.lpm.vault.agent.cli.workers"
		q.qualityOfService = .userInitiated
		q.maxConcurrentOperationCount = AgentService.maxConcurrentWorkers
		return q
	}()
	private let manageQueue = DispatchQueue(label: "dev.lpm.vault.agent.manage", qos: .userInitiated)
	private let maintenanceQueue = DispatchQueue(label: "dev.lpm.vault.agent.maintenance", qos: .utility)
	private let persistQueue = DispatchQueue(label: "dev.lpm.vault.agent.persist", qos: .utility)

	private var cliListener: xpc_connection_t?
	private var manageListener: xpc_connection_t?
	private var tickTimer: DispatchSourceTimer?

	enum CachedCompanionPresence: Equatable, Sendable {
		case unknown
		case absent
		case cached
	}

	private struct CachedProjectState {
		var metadata: ProjectMetadata
		var valuesRequireApproval: Bool
		var accessByAccount: [String: AgentKeychainAccessClass]
		var scopedAccounts: [(String, AgentKeychainAccessClass)]?
		var overridesPresence: CachedCompanionPresence = .unknown
	}

	private let stateLock = NSLock()
	private let nowMsProvider: @Sendable () -> UInt64
	private var activeConnectionCount = 0
	private var lastActivityAt = Date()
	private var transactionHeld = false
	private var seenAlertIds: Set<String> = []
	private var lastPersistedState: Data?
	private var stateMutationGeneration: UInt64 = 1
	private var lastPersistedGeneration: UInt64 = 0
	private var lastMaintenanceGeneration: UInt64 = 0
	private var lastSnapshotHadActiveState = false
	private var lastSnapshotCounts: (windows: Int, sessions: Int, lockedCacheProjects: Int, alerts: Int) = (0, 0, 0, 0)
	private var relayHasActiveSessions = false
	private var relayFinalDrainAttemptsRemaining = 0
	private var coreTickUntilMs: UInt64 = 0
	private static let relayFinalDrainAttempts = 3
	// Exceeds `LPMAgentCore`'s 120 s ended-session `scrub_secrets` wipe window.
	private static let sessionScrubTickWindowMs: UInt64 = 130_000
	// Exceeds `LPMAgentCore`'s 5-minute replay-cache expiry window.
	private static let replayTickWindowMs: UInt64 = 310_000
	private var maintenanceCoreTickCount = 0
	private var persistentStateExportCount = 0
	private var cachedProjects: [String: CachedProjectState] = [:]
	private struct CacheEpochToken: Equatable {
		let global: UInt64
		let vault: UInt64
	}
	private static let maxTrackedVaultEpochs = 512
	private var globalCacheEpoch: UInt64 = 0
	private var cacheEpochByVault: [String: UInt64] = [:]

	let agentVersion: String

	init(
		agentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3.1",
		keychain: any AgentKeychainAccessing = AgentKeychainAccess(),
		nowMsProvider: @escaping @Sendable () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }
	) throws(AgentCoreError) {
		self.agentVersion = agentVersion
		self.nowMsProvider = nowMsProvider
		self.core = try AgentCoreEngine()
		self.keychain = keychain
		self.listeners = AgentListenerManager()
		self.approvals = AgentApprovalCoordinator(core: core, nowProvider: nowMsProvider)
		self.relayClient = AgentRelayClient(
			onUnixDial: { [weak listeners] sessionId, bindingId, socketPath in
				listeners?.dialAllowlistedUnixSocket(sessionId: sessionId, bindingId: bindingId, socketPath: socketPath) ?? -1
			},
			onRelayRestarted: { [weak self] in
				self?.regrantSessionsAfterRelayRestart()
			},
			onLeaseDrained: { [weak self] in
				self?.handleRelayLeaseDrained()
			}
		)
		self.approvals.setOnCoreStateMutated { [weak self] extendMs in
			self?.markCoreStateMutated(extendCoreTickByMs: extendMs)
		}
		loadPersistentStateFromKeychain()
	}

	var maintenanceCoreTickCountForTesting: Int {
		stateLock.withLock { maintenanceCoreTickCount }
	}

	var persistentStateExportCountForTesting: Int {
		stateLock.withLock { persistentStateExportCount }
	}

	func flushPersistenceForTesting() {
		persistQueue.sync {}
	}

	private func currentNowMs() -> UInt64 {
		nowMsProvider()
	}

	private func handleRelayLeaseDrained() {
		let nowMs = currentNowMs()
		stateLock.withLock {
			relayFinalDrainAttemptsRemaining = max(relayFinalDrainAttemptsRemaining, Self.relayFinalDrainAttempts)
			extendCoreTickDeadlineUnlocked(nowMs: nowMs, byMs: Self.sessionScrubTickWindowMs)
			stateMutationGeneration &+= 1
		}
	}

	private func extendCoreTickDeadlineUnlocked(nowMs: UInt64, byMs: UInt64) {
		let target = nowMs &+ byMs
		if target > coreTickUntilMs {
			coreTickUntilMs = target
		}
	}

	private func markCoreStateMutatedUnlocked(
		relaySessionActive: Bool? = nil,
		scheduleRelayDrain: Bool = false,
		extendCoreTickByMs: UInt64? = nil,
		nowMs: UInt64
	) {
		stateMutationGeneration &+= 1
		if let relaySessionActive {
			if relayHasActiveSessions && !relaySessionActive {
				relayFinalDrainAttemptsRemaining = max(relayFinalDrainAttemptsRemaining, Self.relayFinalDrainAttempts)
				extendCoreTickDeadlineUnlocked(nowMs: nowMs, byMs: Self.sessionScrubTickWindowMs)
			}
			relayHasActiveSessions = relaySessionActive
			if relaySessionActive {
				relayFinalDrainAttemptsRemaining = max(relayFinalDrainAttemptsRemaining, Self.relayFinalDrainAttempts)
			}
		}
		if scheduleRelayDrain {
			relayFinalDrainAttemptsRemaining = max(relayFinalDrainAttemptsRemaining, Self.relayFinalDrainAttempts)
			extendCoreTickDeadlineUnlocked(nowMs: nowMs, byMs: Self.sessionScrubTickWindowMs)
		}
		if let extendCoreTickByMs {
			extendCoreTickDeadlineUnlocked(nowMs: nowMs, byMs: extendCoreTickByMs)
		}
	}

	private func markCoreStateMutated(
		relaySessionActive: Bool? = nil,
		scheduleRelayDrain: Bool = false,
		extendCoreTickByMs: UInt64? = nil
	) {
		let nowMs = currentNowMs()
		stateLock.withLock {
			markCoreStateMutatedUnlocked(
				relaySessionActive: relaySessionActive,
				scheduleRelayDrain: scheduleRelayDrain,
				extendCoreTickByMs: extendCoreTickByMs,
				nowMs: nowMs
			)
		}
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
			queue: cliEventQueue,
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

		let peerState = PeerConnectionState(isManageChannel: isManage)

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
				if xpc_equal(event, XPC_ERROR_TERMINATION_IMMINENT) {
					return
				}
				xpc_connection_cancel(boxedPeer.raw)
				let (didClose, waiters) = peerState.markClosedAndDrainWaiters()
				if didClose {
					self.stateLock.withLock {
						self.activeConnectionCount = max(0, self.activeConnectionCount - 1)
						self.lastActivityAt = Date()
					}
					for waiterId in waiters {
						self.approvals.cancelWaiter(waiterId)
					}
				}
				return
			}
			guard type == XPC_TYPE_DICTIONARY else {
				xpc_connection_cancel(boxedPeer.raw)
				return
			}
			self.recordActivity()
			if isManage {
				self.handlePeerMessage(event, on: boxedPeer.raw, state: peerState)
			} else {
				// Route potentially-prompting requests (`keychain_batch`, `open_session`)
				// to a bounded OperationQueue (preventing GCD thread explosion) and fast
				// control RPCs (`hello`, `renew_session`, `close_session`, `session_status`,
				// `cancel_session_queries`, `session_log`, `notice`) to `fastQueue` so
				// they are never starved behind 115s Touch ID prompts.
				let boxedEvent = SendableXPCObject(raw: event)
				if let fastControlRoot = self.classifyFastControlCLIMessage(event) {
					self.fastQueue.async {
						self.handlePeerMessage(boxedEvent.raw, on: boxedPeer.raw, state: peerState, predecodedRoot: fastControlRoot)
					}
				} else {
					self.blockingWorkerOps.addOperation {
						self.handlePeerMessage(boxedEvent.raw, on: boxedPeer.raw, state: peerState)
					}
				}
			}
		}
		xpc_connection_resume(peer)
	}

	private static let fastControlMessageTypes: Set<String> = [
		"hello",
		"renew_session",
		"close_session",
		"session_status",
		"cancel_session_queries",
		"session_log",
		"notice",
	]

	/// Fails closed toward `blockingWorkerOps`: only small, explicitly verified
	/// non-blocking control RPCs run on `fastQueue`, so sorted-key or large
	/// `keychain_batch` / `open_session` messages can never bypass the bounded worker queue.
	/// Returns the decoded JSON dictionary ONLY for fast-control RPCs so blocking
	/// secret-bearing payloads are not retained in `blockingWorkerOps` closures.
	private func classifyFastControlCLIMessage(_ message: xpc_object_t) -> [String: Any]? {
		var length = 0
		guard let ptr = xpc_dictionary_get_data(message, Self.payloadKey, &length),
			length > 0,
			length <= 4096
		else {
			return nil
		}
		let payload = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: length, deallocator: .none)
		guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
			let reqType = obj["type"] as? String,
			Self.fastControlMessageTypes.contains(reqType)
		else {
			return nil
		}
		return obj
	}

	func classifyCLIMessageForTesting(_ message: xpc_object_t) -> (type: String, isFastControl: Bool)? {
		if let fast = classifyFastControlCLIMessage(message),
			let reqType = fast["type"] as? String
		{
			return (reqType, true)
		}
		var length = 0
		guard let ptr = xpc_dictionary_get_data(message, Self.payloadKey, &length),
			length > 0,
			length <= 4096
		else {
			return nil
		}
		let payload = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: length, deallocator: .none)
		guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
			let reqType = obj["type"] as? String
		else {
			return nil
		}
		return (reqType, false)
	}

	private func handlePeerMessage(
		_ message: xpc_object_t,
		on peer: xpc_connection_t,
		state: PeerConnectionState,
		predecodedRoot: [String: Any]? = nil
	) {
		let root: [String: Any]
		if !state.isManageChannel, let predecodedRoot {
			root = predecodedRoot
		} else {
			var length = 0
			guard let ptr = xpc_dictionary_get_data(message, Self.payloadKey, &length),
				length > 0,
				length <= Self.maxWirePayloadBytes
			else {
				sendReply(to: message, on: peer, json: makeHelloErrorResponse(code: "helper_incompatible", message: "Empty or oversized broker payload."))
				return
			}
			let payload = Data(bytes: ptr, count: length)
			guard let parsed = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
				sendReply(to: message, on: peer, json: makeHelloErrorResponse(code: "helper_incompatible", message: "Malformed JSON payload."))
				return
			}
			if state.isManageChannel {
				handleManageChannelMessage(parsed, rawPayload: payload, message: message, on: peer, state: state)
				return
			}
			root = parsed
		}

		let identity = state.resolveIdentity(for: peer)

		guard let requestType = root["type"] as? String else {
			sendReply(to: message, on: peer, json: makeHelloErrorResponse(code: "helper_incompatible", message: "Missing request type."))
			return
		}

		if requestType == "hello" {
			let reply = handleHello(root, state: state, identity: identity)
			sendReply(to: message, on: peer, json: reply)
			return
		}

		guard state.helloVerified else {
			sendReply(to: message, on: peer, json: Self.makeErrorResponse(type: requestType, code: "helper_incompatible", message: "hello must succeed before sending any request."))
			return
		}

		guard identity.isGraphicalDesktopSession else {
			sendReply(to: message, on: peer, json: Self.makeErrorResponse(type: requestType, code: "session_refused", message: "LPM Vault's helper refused this session because it is not an interactive desktop login."))
			return
		}

		switch requestType {
		case "keychain_batch":
			let reply = handleKeychainBatch(root, state: state, identity: identity)
			sendReply(to: message, on: peer, json: reply)
		case "notice":
			handleNotice(root, identity: identity)
			// sendReply creates the XPC reply dictionary once and safely no-ops
			// if the message has no reply context.
			sendReply(to: message, on: peer, json: ["type": "notice_ack"])
		case "open_session":
			let reply = handleOpenSession(root, state: state, identity: identity)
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
		case "inspect_bindings":
			let reply = handleInspectBindings(root)
			sendReply(to: message, on: peer, json: reply)
		default:
			sendReply(to: message, on: peer, json: Self.makeErrorResponse(type: requestType, code: "helper_incompatible", message: "Unsupported broker request type: \(requestType)"))
		}
	}

	private func makeHelloErrorResponse(code: String, message: String) -> [String: Any] {
		[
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
			"error": code,
			"detail": message,
		]
	}

	private func handleHello(_ root: [String: Any], state: PeerConnectionState, identity: AgentPeerIdentity?) -> [String: Any] {
		if !state.isManageChannel, let identity, !identity.isGraphicalDesktopSession {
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

		if !state.isManageChannel, let identity {
			let check = AgentPeerInspector.validateCliVersion(
				claimedVersion: clientVersion,
				signedVersion: identity.signedClientVersion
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
				sendReply(to: message, on: peer, json: handleHello(root, state: state, identity: nil))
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

		if let action = root["action"] as? String,
			(action == "invalidate_vault" || action == "clear_locked_screen_cache")
		{
			if let vaultId = (root["vault_id"] as? String) ?? (root["vaultId"] as? String) {
				invalidateCachedProject(vaultId: vaultId)
			} else if action == "clear_locked_screen_cache" {
				invalidateAllCachedProjects()
			}
		}

		let action = root["action"] as? String
		let isReadOnlyManageAction = (action == "list_state")
		let nowMs = currentNowMs()
		do {
			let effData = try core.handleManage(json: rawPayload, nowMs: nowMs)
			if !isReadOnlyManageAction {
				markCoreStateMutated()
			}
			if let eff = try? JSONSerialization.jsonObject(with: effData) as? [String: Any] {
				let acted = applyCoreEffects(eff)
				if acted { markCoreStateMutated() }
				if !isReadOnlyManageAction || acted {
					pruneStaleApprovalContexts(nowMs: nowMs)
				}
				if let responseObj = eff["response"] as? [String: Any] {
					sendReply(to: message, on: peer, json: responseObj)
					if !isReadOnlyManageAction || acted {
						persistStateIfChanged()
						updateIdleTransaction(nowMs: nowMs)
					}
					return
				}
			}
			sendReply(to: message, on: peer, json: ["ok": true])
		} catch {
			sendReply(to: message, on: peer, json: ["ok": false, "error": ["code": "operation_forbidden", "message": "Manage request rejected."]])
		}
		if !isReadOnlyManageAction {
			persistStateIfChanged()
			updateIdleTransaction(nowMs: nowMs)
		}
	}

	// MARK: - Typed Keychain Batch Proxy

	private func handleKeychainBatch(
		_ root: [String: Any],
		state: PeerConnectionState,
		identity: AgentPeerIdentity
	) -> [String: Any] {
		guard let homeObj = root["home"] as? [String: Any],
			let homeDigest = homeObj["homeDigest"] as? String,
			let vaultId = root["vaultId"] as? String,
			let operations = root["operations"] as? [[String: Any]]
		else {
			return Self.makeErrorResponse(type: "keychain_batch", code: "scope_denied", message: "Malformed keychain batch request.")
		}
		let credentialScope = homeObj["credentialScope"] as? String
		let mode = (root["mode"] as? String) ?? "normal"
		let sharedService = AgentKeychainGroup.sharedService(credentialScope: credentialScope)
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: credentialScope)
		let cacheKey = Self.projectCacheKey(sharedService: sharedService, vaultId: vaultId)
		let capturedCacheEpoch = currentCacheEpoch(vaultId: vaultId)

		// Locked-screen cache-only mode MUST dispatch BEFORE touching the live
		// Keychain, because a locked keybag returns -25308 on all item reads.
		if mode == "locked_screen_cache_only" {
			return executeLockedScreenBatch(
				root: root,
				homeObj: homeObj,
				homeDigest: homeDigest,
				sharedService: sharedService,
				vaultId: vaultId,
				operations: operations,
				identity: identity,
				nowMs: currentNowMs()
			)
		}

		// Probe approval requirement from the values item's attributes without
		// raising a system prompt. If an open item (feature marker / protection)
		// also returns -25308, the keybag itself is locked and we fail with
		// `mac_locked` without attempting Touch ID.
		var valuesAttrs: AgentKeychainAttributes?
		var probedNeedsApproval = false
		do {
			valuesAttrs = try keychain.readAttributes(
				group: AgentKeychainGroup.shared,
				service: sharedService,
				account: vaultId,
				authContext: nil
			)
		} catch .macLocked {
			if isKeybagLockedNonInteractive(sharedService: sharedService, vaultId: vaultId) {
				return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
			}
			probedNeedsApproval = true
		} catch {
			return mapKeychainError(type: "keychain_batch", error: error)
		}
		if valuesAttrs?.access == .contradictory {
			return Self.makeErrorResponse(
				type: "keychain_batch",
				code: "operation_forbidden",
				message: "Values item has contradictory approval metadata; repair in LPM Vault."
			)
		}
		var valuesRequireApproval = probedNeedsApproval || (valuesAttrs?.access == .requireApproval)

		// Derive allowed stage accounts authoritatively from the stored transaction journal.
		let allowedStageAccounts: [String]
		switch deriveAllowedStageAccounts(sharedService: sharedService, vaultId: vaultId, operations: operations) {
		case .allowed(let accounts):
			allowedStageAccounts = accounts
		case .error(let errResponse):
			return errResponse
		}

		// Read authoritative protection record & bindings metadata for generation and prompt label.
		let projectMeta = loadProjectMetadata(brokerService: brokerService, sharedService: sharedService, vaultId: vaultId)
		let sensitiveEnvs = projectMeta.sensitiveEnvironments
		let generation = projectMeta.effectiveGeneration

		// Build AccountScopeContext and run LPMAgentCore policy + replay check.
		let existingMarker: [String: Any] = loadExistingMarkerContext(sharedService: sharedService, vaultId: vaultId)
		var batchWithoutType = root
		batchWithoutType.removeValue(forKey: "type")

		var nowMs = currentNowMs()
		guard let valResp = validateBatchWithCore(
			batchWithoutType: batchWithoutType,
			vaultId: vaultId,
			valuesRequireApproval: valuesRequireApproval,
			allowedStageAccounts: allowedStageAccounts,
			existingMarker: existingMarker,
			nowMs: nowMs
		) else {
			return Self.makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: "Failed to validate batch policy.")
		}
		guard (valResp["valid"] as? Bool) == true else {
			let violation = (valResp["violation"] as? String) ?? "Keychain batch denied by policy."
			return Self.makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: violation)
		}
		let cachedReplays = (valResp["cachedReplays"] as? [String: [String: Any]]) ?? [:]

		// Determine required environment classes and explicit environment names across all operations.
		var requiredClasses = Set<String>()
		var namedEnvironments = Set<String>()
		var hasMutatingOp = false
		for op in operations {
			if let opKind = op["op"] as? String, opKind == "update" || opKind == "add" || opKind == "delete" {
				hasMutatingOp = true
			}
			if let envsObj = op["environments"] as? [String: Any],
				let kind = envsObj["kind"] as? String
			{
				if kind == "all_project_environments" {
					requiredClasses.insert("development")
					requiredClasses.insert("production")
				} else if kind == "named", let names = envsObj["names"] as? [String] {
					for name in names {
						namedEnvironments.insert(name)
						requiredClasses.insert(AgentBlobProjector.classifyEnvironment(name, sensitiveEnvironments: sensitiveEnvs))
					}
				}
			}
		}
		if requiredClasses.isEmpty {
			requiredClasses.insert("development")
		}

		// Acquire approval windows for each required class when approval is On.
		var windowIdsByClass: [String: String] = [:]
		var promptedForApproval = false
		if valuesRequireApproval {
			for envClass in requiredClasses.sorted() {
				let waiterId = UUID().uuidString
				var registeredWaiter = false
				let envList = namedEnvironments
					.filter { AgentBlobProjector.classifyEnvironment($0, sensitiveEnvironments: sensitiveEnvs) == envClass }
					.sorted()
				let outcome = approvals.acquireWindow(
					homeDigest: homeDigest,
					credentialScope: credentialScope,
					vaultId: vaultId,
					projectLabel: projectMeta.projectLabel,
					desktopSessionId: identity.desktopSessionId,
					environmentClass: envClass,
					environments: envList,
					includesWrites: hasMutatingOp,
					appLabel: identity.appLabel,
					agentQualifier: identity.agentQualifier,
					currentGeneration: generation,
					nowMs: currentNowMs(),
					waiterId: waiterId,
					onWaiterRegistered: { id in
						promptedForApproval = true
						if state.registerWaiter(id) {
							registeredWaiter = true
							return true
						}
						return false
					}
				)
				if registeredWaiter {
					state.unregisterWaiter(waiterId)
				}
				switch outcome {
				case .approved(let windowId):
					if probedNeedsApproval, approvals.context(forWindowId: windowId) == nil {
						revokeWindowInCore(windowId: windowId, nowMs: currentNowMs())
						let retryWaiterId = UUID().uuidString
						var retryRegistered = false
						let retryOutcome = approvals.acquireWindow(
							homeDigest: homeDigest,
							credentialScope: credentialScope,
							vaultId: vaultId,
							projectLabel: projectMeta.projectLabel,
							desktopSessionId: identity.desktopSessionId,
							environmentClass: envClass,
							environments: envList,
							includesWrites: hasMutatingOp,
							appLabel: identity.appLabel,
							agentQualifier: identity.agentQualifier,
							currentGeneration: generation,
							nowMs: currentNowMs(),
							waiterId: retryWaiterId,
							onWaiterRegistered: { id in
								promptedForApproval = true
								if state.registerWaiter(id) {
									retryRegistered = true
									return true
								}
								return false
							}
						)
						if retryRegistered {
							state.unregisterWaiter(retryWaiterId)
						}
						guard case .approved(let freshWindowId) = retryOutcome else {
							return mapApprovalFailure(type: "keychain_batch", outcome: retryOutcome)
						}
						windowIdsByClass[envClass] = freshWindowId
					} else {
						windowIdsByClass[envClass] = windowId
					}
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
					return Self.makeErrorResponse(type: "keychain_batch", code: "approval_cancelled", message: "Env access approval was cancelled; no secrets were released.")
				case .macLocked:
					return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
				case .unavailable(let detail):
					return Self.makeErrorResponse(type: "keychain_batch", code: "approval_unavailable", message: detail)
				}
			}

			// Refresh clock after potentially blocking up to 115s on Touch ID.
			nowMs = currentNowMs()

			let postPrimaryWindowId = windowIdsByClass["production"] ?? windowIdsByClass["development"]
			let postAuthContext = postPrimaryWindowId.flatMap { approvals.context(forWindowId: $0) }

			// Re-verify values attributes with the evaluated window context whenever
			// pre-flight hit -25308 or a mutating batch waited on Touch ID.
			if probedNeedsApproval || (promptedForApproval && hasMutatingOp) {
				let refreshedAttrs: AgentKeychainAttributes?
				do {
					refreshedAttrs = try keychain.readAttributes(
						group: AgentKeychainGroup.shared,
						service: sharedService,
						account: vaultId,
						authContext: postAuthContext
					)
				} catch {
					return mapKeychainError(type: "keychain_batch", error: error)
				}
				if refreshedAttrs?.access == .contradictory
					|| (probedNeedsApproval && refreshedAttrs?.access == .automatic)
				{
					return Self.makeErrorResponse(
						type: "keychain_batch",
						code: "operation_forbidden",
						message: "Values item has contradictory approval metadata; repair in LPM Vault."
					)
				}
				valuesAttrs = refreshedAttrs
				valuesRequireApproval = (refreshedAttrs?.access == .requireApproval)
				if promptedForApproval && hasMutatingOp {
					let refreshedMarker = loadExistingMarkerContext(sharedService: sharedService, vaultId: vaultId)
					let refreshedStageAccounts: [String]
					switch deriveAllowedStageAccounts(sharedService: sharedService, vaultId: vaultId, operations: operations) {
					case .allowed(let accounts):
						refreshedStageAccounts = accounts
					case .error(let errResponse):
						return errResponse
					}
					guard let reval = validateBatchWithCore(
						batchWithoutType: batchWithoutType,
						vaultId: vaultId,
						valuesRequireApproval: valuesRequireApproval,
						allowedStageAccounts: refreshedStageAccounts,
						existingMarker: refreshedMarker,
						nowMs: nowMs
					), (reval["valid"] as? Bool) == true else {
						return Self.makeErrorResponse(
							type: "keychain_batch",
							code: "operation_forbidden",
							message: "Project protection state changed while awaiting approval."
						)
					}
				}
			}
		}

		let primaryWindowId = windowIdsByClass["production"] ?? windowIdsByClass["development"]
		let authContext = primaryWindowId.flatMap { approvals.context(forWindowId: $0) }
		let overridesAccount = AgentKeychainGroup.sharedRecordAccount(kind: "overrides", vaultId: vaultId)

		var observedAccessByAccount: [String: AgentKeychainAccessClass] = [:]
		if let valuesAccess = valuesAttrs?.access {
			observedAccessByAccount[vaultId] = valuesAccess
		}
		var observedScopedAccounts: [(String, AgentKeychainAccessClass)]?
		var loadedValuesBlobForTaint: AgentSecretBytes?
		var loadedOverridesBlobForTaint: AgentSecretBytes?
		var observedOverridesPresence: CachedCompanionPresence? = nil

		var results: [[String: Any]] = []
		results.reserveCapacity(operations.count)

		for (idx, op) in operations.enumerated() {
			if let replayed = cachedReplays[String(idx)] {
				results.append(replayed)
				continue
			}
			guard let opKind = op["op"] as? String else {
				return Self.makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: "Missing op kind.")
			}

			do throws(AgentKeychainError) {
				switch opKind {
				case "read_data":
					guard let account = op["account"] as? String else {
						return Self.makeErrorResponse(type: "keychain_batch", code: "scope_denied", message: "Missing account.")
					}
					let includeAccess = (op["include_access"] as? Bool) ?? (op["includeAccess"] as? Bool) ?? false
					let opAllowedClasses = allowedClassesForOperation(op, sensitiveEnvs: sensitiveEnvs, approvedClasses: requiredClasses)

					// Fast path: check mdat and serve from window copy when unchanged.
					var itemSecret: AgentSecretBytes?
					var itemAccess: AgentKeychainAccessClass?

					if let winId = primaryWindowId {
						let attrs: AgentKeychainAttributes?
						if account == vaultId {
							attrs = valuesAttrs
						} else {
							attrs = try keychain.readAttributes(
								group: AgentKeychainGroup.shared,
								service: sharedService,
								account: account,
								authContext: authContext
							)
						}
						if let attrs {
							itemAccess = attrs.access
							if let cached = tryWindowCopyGet(
								homeObj: homeObj,
								vaultId: vaultId,
								envClass: windowIdsByClass["production"] != nil ? "production" : "development",
								generation: generation,
								windowId: winId,
								account: account,
								mdat: attrs.mdatFingerprint,
								identity: identity,
								nowMs: nowMs
							) {
								itemSecret = cached
							}
						}
					}

					if itemSecret == nil {
						if let read = try keychain.readItem(
							group: AgentKeychainGroup.shared,
							service: sharedService,
							account: account,
							authContext: authContext,
							nonInteractive: !valuesRequireApproval || authContext == nil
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
									identity: identity,
									nowMs: nowMs
								)
							}
							if projectMeta.isProtected {
								for cls in requiredClasses.sorted() {
									putLockedCacheIfEpochMatches(
										expectedEpoch: capturedCacheEpoch,
										homeObj: homeObj,
										vaultId: vaultId,
										envClass: cls,
										generation: generation,
										account: account,
										windowId: windowIdsByClass[cls],
										approvalMode: valuesRequireApproval ? "require_window" : "approval_off",
										payload: read.data,
										identity: identity,
										nowMs: nowMs
									)
								}
							}
						}
					}

					if let itemAccess {
						observedAccessByAccount[account] = itemAccess
					}
					if account == vaultId {
						loadedValuesBlobForTaint = itemSecret
					} else if account == overridesAccount {
						loadedOverridesBlobForTaint = itemSecret
						observedOverridesPresence = itemSecret == nil ? .absent : .cached
					}

					var resultEntry: [String: Any] = ["kind": "data"]
					if includeAccess, let access = itemAccess {
						resultEntry["access"] = access.rawValue
					}
					if let secret = itemSecret {
						var companionValues: AgentSecretBytes? = loadedValuesBlobForTaint
						var companionOverrides: AgentSecretBytes? = loadedOverridesBlobForTaint
						if opAllowedClasses.count < 2 {
							if account == vaultId && (observedOverridesPresence == nil || observedOverridesPresence == .unknown) {
								let ovRead: (data: AgentSecretBytes, access: AgentKeychainAccessClass, mdat: String)?
								do throws(AgentKeychainError) {
									ovRead = try keychain.readItem(
										group: AgentKeychainGroup.shared,
										service: sharedService,
										account: overridesAccount,
										authContext: authContext,
										nonInteractive: !valuesRequireApproval || authContext == nil
									)
								} catch {
									markOverridesPresenceUnknown(key: cacheKey, vaultId: vaultId)
									throw error
								}
								companionOverrides = ovRead?.data
								loadedOverridesBlobForTaint = companionOverrides
								if let ovRead {
									observedAccessByAccount[overridesAccount] = ovRead.access
									observedOverridesPresence = .cached
									if projectMeta.isProtected {
										for cls in requiredClasses.sorted() {
											putLockedCacheIfEpochMatches(
												expectedEpoch: capturedCacheEpoch,
												homeObj: homeObj,
												vaultId: vaultId,
												envClass: cls,
												generation: generation,
												account: overridesAccount,
												windowId: windowIdsByClass[cls],
												approvalMode: valuesRequireApproval ? "require_window" : "approval_off",
												payload: ovRead.data,
												identity: identity,
												nowMs: nowMs
											)
										}
									}
								} else {
									observedOverridesPresence = .absent
								}
							} else if account == overridesAccount && companionValues == nil {
								let valRead = try keychain.readItem(
									group: AgentKeychainGroup.shared,
									service: sharedService,
									account: vaultId,
									authContext: authContext,
									nonInteractive: !valuesRequireApproval || authContext == nil
								)
								companionValues = valRead?.data
								loadedValuesBlobForTaint = companionValues
								if let valRead, projectMeta.isProtected {
									for cls in requiredClasses.sorted() {
										putLockedCacheIfEpochMatches(
											expectedEpoch: capturedCacheEpoch,
											homeObj: homeObj,
											vaultId: vaultId,
											envClass: cls,
											generation: generation,
											account: vaultId,
											windowId: windowIdsByClass[cls],
											approvalMode: valuesRequireApproval ? "require_window" : "approval_off",
											payload: valRead.data,
											identity: identity,
											nowMs: nowMs
										)
									}
								}
							}
						}
						guard let projectedResult = Self.projectReadDataIfNeeded(
							account: account,
							vaultId: vaultId,
							secret: secret,
							companionValuesRaw: companionValues,
							companionOverridesRaw: companionOverrides,
							publicKeysByEnvironment: projectMeta.publicKeysByEnvironment,
							sensitiveEnvs: sensitiveEnvs,
							opAllowedClasses: opAllowedClasses
						) else {
							return Self.makeErrorResponse(
								type: "keychain_batch",
								code: "operation_forbidden",
								message: "Failed to project cross-environment secrets."
							)
						}
						var copied = projectedResult.payload.copiedData()
						defer { Self.wipeData(&copied) }
						resultEntry["data"] = copied.base64EncodedString()
						if projectedResult.projected {
							resultEntry["projected"] = true
						}
						if !projectedResult.tainted.isEmpty {
							resultEntry["cross_class_tainted_keys"] = projectedResult.tainted
						}
					}
					results.append(resultEntry)

				case "read_attributes":
					guard let account = op["account"] as? String else {
						return Self.makeErrorResponse(type: "keychain_batch", code: "scope_denied", message: "Missing account.")
					}
					let attrs = try keychain.readAttributes(
						group: AgentKeychainGroup.shared,
						service: sharedService,
						account: account,
						authContext: authContext
					)
					var entry: [String: Any] = ["kind": "attributes"]
					if let access = attrs?.access {
						observedAccessByAccount[account] = access
						entry["access"] = access.rawValue
					}
					results.append(entry)

				case "scoped_list":
					let allListed = try keychain.listAccounts(
						group: AgentKeychainGroup.shared,
						service: sharedService,
						matchingAccounts: nil,
						authContext: authContext
					)
					let listed = allListed.filter { account, _ in
						Self.isCanonicalVaultScopedAccount(account, vaultId: vaultId, allowedStageAccounts: allowedStageAccounts)
					}
					observedScopedAccounts = listed
					for (acct, access) in listed {
						observedAccessByAccount[acct] = access
					}
					let pairs: [[String]] = listed.map { [$0.0, $0.1.rawValue] }
					results.append(["kind": "accounts", "accounts": pairs])

				case "update", "add":
					guard let account = op["account"] as? String,
						let operationId = (op["operation_id"] as? String) ?? (op["operationId"] as? String),
						let base64Data = op["data"] as? String,
						var rawBytes = Data(base64Encoded: base64Data),
						let accessStr = op["access"] as? String,
						let accessIntent = AgentWriteAccessIntent(rawValue: accessStr)
					else {
						return Self.makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: "Malformed write operation.")
					}
					defer { Self.wipeData(&rawBytes) }
					let secret = AgentSecretBytes(copying: rawBytes)
					let applied = try keychain.writeItem(
						group: AgentKeychainGroup.shared,
						service: sharedService,
						account: account,
						secret: secret,
						accessIntent: accessIntent,
						authContext: authContext,
						addOnly: opKind == "add",
						updateOnly: opKind == "update",
						defaultRequireApproval: valuesRequireApproval
					)
					if account == overridesAccount {
						clearLockedCacheForVault(vaultId: vaultId, nowMs: nowMs)
						if applied {
							loadedOverridesBlobForTaint = secret
							observedOverridesPresence = .cached
						} else {
							loadedOverridesBlobForTaint = nil
							observedOverridesPresence = .unknown
						}
					} else if account == vaultId {
						loadedValuesBlobForTaint = applied ? secret : nil
						clearLockedCacheForVault(vaultId: vaultId, nowMs: nowMs)
					}
					let entry: [String: Any] = ["kind": "written", "applied": applied]
					recordReplayOutcome(homeDigest: homeDigest, vaultId: vaultId, operationId: operationId, result: entry, nowMs: nowMs)
					results.append(entry)

				case "delete":
					guard let account = op["account"] as? String,
						let operationId = (op["operation_id"] as? String) ?? (op["operationId"] as? String)
					else {
						return Self.makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: "Malformed delete operation.")
					}
					let existed = try keychain.deleteItem(
						group: AgentKeychainGroup.shared,
						service: sharedService,
						account: account,
						authContext: authContext
					)
					if account == overridesAccount {
						loadedOverridesBlobForTaint = nil
						observedOverridesPresence = .absent
						clearLockedCacheForVault(vaultId: vaultId, nowMs: nowMs)
					} else if account == vaultId {
						loadedValuesBlobForTaint = nil
						clearLockedCacheForVault(vaultId: vaultId, nowMs: nowMs)
					}
					let entry: [String: Any] = ["kind": "deleted", "existed": existed]
					recordReplayOutcome(homeDigest: homeDigest, vaultId: vaultId, operationId: operationId, result: entry, nowMs: nowMs)
					results.append(entry)

				default:
					return Self.makeErrorResponse(type: "keychain_batch", code: "operation_forbidden", message: "Unsupported operation: \(opKind)")
				}
			} catch {
				if (op["account"] as? String) == overridesAccount {
					markOverridesPresenceUnknown(key: cacheKey, vaultId: vaultId)
				}
				updateIdleTransaction(nowMs: currentNowMs())
				return mapKeychainError(type: "keychain_batch", error: error)
			}
		}

		if projectMeta.isProtected {
			updateCachedProject(
				key: cacheKey,
				vaultId: vaultId,
				expectedEpoch: capturedCacheEpoch,
				metadata: projectMeta,
				valuesRequireApproval: valuesRequireApproval,
				accessByAccount: observedAccessByAccount,
				scopedAccounts: observedScopedAccounts,
				overridesPresence: observedOverridesPresence
			)
		}

		updateIdleTransaction(nowMs: nowMs)
		return [
			"type": "keychain_batch",
			"ok": true,
			"results": results,
		]
	}

	private func executeLockedScreenBatch(
		root: [String: Any],
		homeObj: [String: Any],
		homeDigest: String,
		sharedService: String,
		vaultId: String,
		operations: [[String: Any]],
		identity: AgentPeerIdentity,
		nowMs: UInt64
	) -> [String: Any] {
		let cacheKey = Self.projectCacheKey(sharedService: sharedService, vaultId: vaultId)
		guard let cached = stateLock.withLock({ cachedProjects[cacheKey] }),
			cached.metadata.isProtected
		else {
			return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
		}

		let sensitiveEnvs = cached.metadata.sensitiveEnvironments
		let generation = cached.metadata.effectiveGeneration
		let valuesRequireApproval = cached.valuesRequireApproval

		// Validate policy with LPMAgentCore before serving (blocks all mutating ops & invalid scopes).
		var batchWithoutType = root
		batchWithoutType.removeValue(forKey: "type")
		guard let valResp = validateBatchWithCore(
			batchWithoutType: batchWithoutType,
			vaultId: vaultId,
			valuesRequireApproval: valuesRequireApproval,
			allowedStageAccounts: [],
			existingMarker: ["state": "unknown"],
			nowMs: nowMs
		), (valResp["valid"] as? Bool) == true else {
			return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
		}

		// Compute every environment class touched by the batch and require a live
		// matching window for EACH required class when approval is On so cached
		// reads never cross into an unapproved environment class.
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

		// Verify EVERY required environment class through Rust's full-scope
		// locked-cache verification (checking homeDigest, desktopSessionId,
		// generation, and screen-locked state) across candidate windows.
		var liveWindowByClass: [String: String] = [:]
		for cls in requiredClasses.sorted() {
			if valuesRequireApproval {
				let candidates = findCandidateLiveWindowIds(
					homeDigest: homeDigest,
					vaultId: vaultId,
					envClass: cls,
					identity: identity,
					nowMs: nowMs
				)
				var verifiedWid: String?
				for candidateWid in candidates {
					if tryLockedCacheGet(
						homeObj: homeObj,
						vaultId: vaultId,
						envClass: cls,
						generation: generation,
						account: vaultId,
						windowId: candidateWid,
						identity: identity,
						nowMs: nowMs
					) != nil {
						verifiedWid = candidateWid
						break
					}
				}
				guard let verifiedWid else {
					return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
				}
				liveWindowByClass[cls] = verifiedWid
			} else {
				guard tryLockedCacheGet(
					homeObj: homeObj,
					vaultId: vaultId,
					envClass: cls,
					generation: generation,
					account: vaultId,
					windowId: nil,
					identity: identity,
					nowMs: nowMs
				) != nil else {
					return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
				}
			}
		}

		let lookupClass = requiredClasses.contains("production") ? "production" : "development"
		let overridesAccount = AgentKeychainGroup.sharedRecordAccount(kind: "overrides", vaultId: vaultId)
		var results: [[String: Any]] = []
		results.reserveCapacity(operations.count)

		for op in operations {
			guard let opKind = op["op"] as? String else {
				return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
			}

			switch opKind {
			case "read_data":
				guard let account = op["account"] as? String else {
					return Self.makeErrorResponse(type: "keychain_batch", code: "scope_denied", message: "Missing account.")
				}
				let includeAccess = (op["include_access"] as? Bool) ?? (op["includeAccess"] as? Bool) ?? false
				let opAllowedClasses = allowedClassesForOperation(op, sensitiveEnvs: sensitiveEnvs, approvedClasses: requiredClasses)
				let opLookupClass = opAllowedClasses.contains("production") ? "production" : (opAllowedClasses.first ?? lookupClass)
				let opWindowId = valuesRequireApproval ? liveWindowByClass[opLookupClass] : nil
				if valuesRequireApproval && opWindowId == nil {
					return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
				}
				if account == overridesAccount && cached.overridesPresence != .cached {
					return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
				}
				guard let cachedBlob = tryLockedCacheGet(
					homeObj: homeObj,
					vaultId: vaultId,
					envClass: opLookupClass,
					generation: generation,
					account: account,
					windowId: opWindowId,
					identity: identity,
					nowMs: nowMs
				) else {
					return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
				}
				var companionValues: AgentSecretBytes?
				var companionOverrides: AgentSecretBytes?
				if opAllowedClasses.count < 2 {
					if account == vaultId {
						switch cached.overridesPresence {
						case .absent:
							companionOverrides = nil
						case .cached:
							guard let ov = tryLockedCacheGet(
								homeObj: homeObj, vaultId: vaultId, envClass: opLookupClass,
								generation: generation, account: overridesAccount,
								windowId: opWindowId, identity: identity, nowMs: nowMs
							) else {
								return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
							}
							companionOverrides = ov
						case .unknown:
							return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
						}
					} else if account == overridesAccount {
						guard let val = tryLockedCacheGet(
							homeObj: homeObj, vaultId: vaultId, envClass: opLookupClass,
							generation: generation, account: vaultId,
							windowId: opWindowId, identity: identity, nowMs: nowMs
						) else {
							return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
						}
						companionValues = val
					}
				}
				guard let projectedResult = Self.projectReadDataIfNeeded(
					account: account,
					vaultId: vaultId,
					secret: cachedBlob,
					companionValuesRaw: companionValues,
					companionOverridesRaw: companionOverrides,
					publicKeysByEnvironment: cached.metadata.publicKeysByEnvironment,
					sensitiveEnvs: sensitiveEnvs,
					opAllowedClasses: opAllowedClasses
				) else {
					return Self.makeErrorResponse(
						type: "keychain_batch",
						code: "operation_forbidden",
						message: "Failed to project cross-environment secrets."
					)
				}
				var copied = projectedResult.payload.copiedData()
				defer { Self.wipeData(&copied) }
				var entry: [String: Any] = [
					"kind": "data",
					"data": copied.base64EncodedString(),
				]
				if includeAccess {
					if let access = cached.accessByAccount[account] {
						entry["access"] = access.rawValue
					} else if account == vaultId {
						entry["access"] = (valuesRequireApproval ? AgentKeychainAccessClass.requireApproval : .automatic).rawValue
					}
				}
				if projectedResult.projected {
					entry["projected"] = true
				}
				if !projectedResult.tainted.isEmpty {
					entry["cross_class_tainted_keys"] = projectedResult.tainted
				}
				results.append(entry)

			case "read_attributes":
				guard let account = op["account"] as? String else {
					return Self.makeErrorResponse(type: "keychain_batch", code: "scope_denied", message: "Missing account.")
				}
				let knownAccess: AgentKeychainAccessClass? = cached.accessByAccount[account]
					?? (account == vaultId ? (valuesRequireApproval ? .requireApproval : .automatic) : nil)
				guard let knownAccess else {
					// Never fabricate an absent attribute reply for an account the cache has never observed.
					return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
				}
				results.append(["kind": "attributes", "access": knownAccess.rawValue])

			case "scoped_list":
				guard let scoped = cached.scopedAccounts else {
					return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
				}
				let pairs: [[String]] = scoped.map { [$0.0, $0.1.rawValue] }
				results.append(["kind": "accounts", "accounts": pairs])

			default:
				return Self.makeErrorResponse(type: "keychain_batch", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
			}
		}
		return ["type": "keychain_batch", "ok": true, "results": results]
	}

	// MARK: - Fire-and-forget Notices

	private func handleNotice(_ root: [String: Any], identity: AgentPeerIdentity) {
		guard let noticeKind = root["notice"] as? String,
			let homeObj = root["home"] as? [String: Any],
			let vaultId = (root["vault_id"] as? String) ?? (root["vaultId"] as? String)
		else {
			return
		}
		let credentialScope = homeObj["credentialScope"] as? String
		let sharedService = AgentKeychainGroup.sharedService(credentialScope: credentialScope)
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: credentialScope)
		let cacheKey = Self.projectCacheKey(sharedService: sharedService, vaultId: vaultId)
		let nowMs = currentNowMs()

		if noticeKind == "project_changed" {
			invalidateCachedProject(vaultId: vaultId)
			let clearReq: [String: Any] = ["action": "clear_locked_screen_cache", "vault_id": vaultId]
			if let data = try? JSONSerialization.data(withJSONObject: clearReq) {
				_ = try? core.handleManage(json: data, nowMs: nowMs)
				markCoreStateMutated()
			}
			return
		}

		if noticeKind == "project_in_use" {
			let capturedCacheEpoch = currentCacheEpoch(vaultId: vaultId)
			let projectMeta = loadProjectMetadata(brokerService: brokerService, sharedService: sharedService, vaultId: vaultId)
			guard projectMeta.isProtected else { return }
			// Only warm approval-Off items passively (approval-On items require a live window).
			let valuesAttrs = try? keychain.readAttributes(
				group: AgentKeychainGroup.shared,
				service: sharedService,
				account: vaultId,
				authContext: nil
			)
			guard valuesAttrs?.access == .automatic else { return }
			var accessMap: [String: AgentKeychainAccessClass] = [vaultId: .automatic]
			let overridesAccount = AgentKeychainGroup.sharedRecordAccount(kind: "overrides", vaultId: vaultId)
			var overridesPresence: CachedCompanionPresence = .unknown
			for account in [
				vaultId,
				AgentKeychainGroup.sharedMarkerAccount(vaultId: vaultId),
				AgentKeychainGroup.sharedRecordAccount(kind: "protection", vaultId: vaultId),
				AgentKeychainGroup.sharedRecordAccount(kind: "brokered", vaultId: vaultId),
				overridesAccount,
			] {
				do {
					if let read = try keychain.readItem(
						group: AgentKeychainGroup.shared,
						service: sharedService,
						account: account,
						authContext: nil,
						nonInteractive: true
					) {
						accessMap[account] = read.access
						if account == overridesAccount { overridesPresence = .cached }
						for envClass in ["development", "production"] {
							putLockedCacheIfEpochMatches(
								expectedEpoch: capturedCacheEpoch,
								homeObj: homeObj,
								vaultId: vaultId,
								envClass: envClass,
								generation: projectMeta.effectiveGeneration,
								account: account,
								windowId: nil,
								approvalMode: "approval_off",
								payload: read.data,
								identity: identity,
								nowMs: nowMs
							)
						}
					} else if account == overridesAccount {
						overridesPresence = .absent
					}
				} catch {
					if account == overridesAccount {
						overridesPresence = .unknown
						markOverridesPresenceUnknown(key: cacheKey, vaultId: vaultId)
					}
				}
			}
			let credentialsAccount = AgentKeychainGroup.credentialsAccount(vaultId: vaultId)
			if projectMeta.bindingsDocument != nil,
				let credRead = try? keychain.readItem(
					group: AgentKeychainGroup.broker,
					service: brokerService,
					account: credentialsAccount,
					authContext: nil,
					nonInteractive: true
				)
			{
				for envClass in ["development", "production"] {
					putLockedCacheIfEpochMatches(
						expectedEpoch: capturedCacheEpoch,
						homeObj: homeObj,
						vaultId: vaultId,
						envClass: envClass,
						generation: projectMeta.effectiveGeneration,
						account: credentialsAccount,
						windowId: nil,
						approvalMode: "approval_off",
						payload: credRead.data,
						identity: identity,
						nowMs: nowMs
					)
				}
			}
			let scoped = (try? keychain.listAccounts(
				group: AgentKeychainGroup.shared,
				service: sharedService,
				matchingAccounts: nil,
				authContext: nil
			))?.filter { acct, _ in
				Self.isCanonicalVaultScopedAccount(acct, vaultId: vaultId, allowedStageAccounts: [])
			}
			updateCachedProject(
				key: cacheKey,
				vaultId: vaultId,
				expectedEpoch: capturedCacheEpoch,
				metadata: projectMeta,
				valuesRequireApproval: false,
				accessByAccount: accessMap,
				scopedAccounts: scoped,
				overridesPresence: overridesPresence
			)
			markCoreStateMutated()
			updateIdleTransaction(nowMs: nowMs)
		}
	}

	// MARK: - Level-3 Sessions

	private static let inspectBindingsAllowedKeys: Set<String> = [
		"type",
		"home",
		"vaultId",
		"environment",
		"key",
	]
	private static let homeScopeAllowedKeys: Set<String> = [
		"homeDigest",
		"credentialScope",
	]
	private static let maxInspectBindingsReturned = 256
	private static let maxInspectHostsPerBinding = 64
	private static let maxInspectPlacementsPerBinding = 32
	private static let maxInspectPathRulesPerBinding = 64
	private static let maxInspectFieldLength = 512
	private static let maxInspectReplyBytes = 256 * 1024

	private static func isLowercaseHex(_ value: String) -> Bool {
		!value.isEmpty && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
	}

	private static func containsAsciiDoubleDot(_ value: String) -> Bool {
		var sawDot = false
		for byte in value.utf8 {
			if byte == 0x2E {
				if sawDot { return true }
				sawDot = true
			} else {
				sawDot = false
			}
		}
		return false
	}

	private static func isValidInspectVaultId(_ value: String) -> Bool {
		guard !value.isEmpty,
			value.utf8.count <= 128,
			value != ".",
			!value.utf8.starts(with: "__".utf8),
			!value.utf8.starts(with: "~".utf8),
			!containsAsciiDoubleDot(value)
		else { return false }
		return value.unicodeScalars.allSatisfy { scalar in
			guard scalar.properties.generalCategory != .control else { return false }
			return scalar != "/" && scalar != "\\" && scalar != ":"
		}
	}

	private static func isValidInspectEnvironmentName(_ value: String) -> Bool {
		guard !value.isEmpty,
			value.utf8.count <= 64,
			value != ".",
			value != "..",
			value != "__index__",
			!containsAsciiDoubleDot(value)
		else { return false }
		return value.utf8.allSatisfy { b in
			(b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57)
				|| b == 45 || b == 95 || b == 46
		}
	}

	private static func validateProtectionDocument(_ obj: [String: Any], expectedVaultId: String) -> Bool {
		guard let recordVaultId = obj["vaultId"] as? String,
			recordVaultId.utf8.elementsEqual(expectedVaultId.utf8),
			Self.strictJSONUInt64(obj["schemaVersion"]) == 1
		else {
			return false
		}
		return true
	}

	private static func validateBindingsDocument(_ parsed: [String: Any], expectedVaultId: String) -> Bool {
		guard let recordVaultId = parsed["vaultId"] as? String,
			recordVaultId.utf8.elementsEqual(expectedVaultId.utf8),
			Self.strictJSONUInt64(parsed["schemaVersion"]) == 1,
			parsed["bindings"] is [[String: Any]]
		else {
			return false
		}
		return true
	}

	private static func isValidInspectEnvVarName(_ value: String) -> Bool {
		guard !value.isEmpty, value.count <= 256 else { return false }
		guard let first = value.utf8.first,
			(first >= 65 && first <= 90) || (first >= 97 && first <= 122) || first == 95
		else {
			return false
		}
		return value.utf8.allSatisfy { b in
			(b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 95
		}
	}

	/// Read-only metadata-only projection of `ProjectBindingsRecord` for one
	/// environment. Never opens a credential session, never reads raw secret
	/// credentials, computes canonical environment/class Agent-side, sanitizes
	/// free-text fields, and returns only the allowlisted safe fields.
	func handleInspectBindings(_ root: [String: Any]) -> [String: Any] {
		guard Set(root.keys).isSubset(of: Self.inspectBindingsAllowedKeys),
			let homeObj = root["home"] as? [String: Any],
			Set(homeObj.keys).isSubset(of: Self.homeScopeAllowedKeys),
			let homeDigest = homeObj["homeDigest"] as? String,
			homeDigest.count == 64,
			Self.isLowercaseHex(homeDigest),
			let vaultId = root["vaultId"] as? String,
			Self.isValidInspectVaultId(vaultId),
			let environment = root["environment"] as? String,
			Self.isValidInspectEnvironmentName(environment)
		else {
			return Self.makeErrorResponse(type: "inspect_bindings", code: "scope_denied", message: "Malformed InspectBindingsRequest.")
		}

		let credentialScope: String?
		if let rawScope = homeObj["credentialScope"], !(rawScope is NSNull) {
			guard let scopeStr = rawScope as? String,
				scopeStr == String(homeDigest.prefix(16))
			else {
				return Self.makeErrorResponse(type: "inspect_bindings", code: "scope_denied", message: "Invalid credentialScope in InspectBindingsRequest.")
			}
			credentialScope = scopeStr
		} else {
			credentialScope = nil
		}

		let filterKey: String?
		if let rawKey = root["key"], !(rawKey is NSNull) {
			guard let keyStr = rawKey as? String,
				Self.isValidInspectEnvVarName(keyStr)
			else {
				return Self.makeErrorResponse(type: "inspect_bindings", code: "scope_denied", message: "Invalid key filter in InspectBindingsRequest.")
			}
			filterKey = keyStr
		} else {
			filterKey = nil
		}

		let sharedService = AgentKeychainGroup.sharedService(credentialScope: credentialScope)
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: credentialScope)
		let cacheKey = Self.projectCacheKey(sharedService: sharedService, vaultId: vaultId)
		let projectMeta: ProjectMetadata
		switch loadProjectMetadataForInspect(brokerService: brokerService, sharedService: sharedService, vaultId: vaultId) {
		case .success(let loaded):
			projectMeta = loaded
		case .failure(let loadErr):
			if loadErr.code == "mac_locked",
				let cached = stateLock.withLock({ cachedProjects[cacheKey]?.metadata }),
				let cachedBindings = cached.bindingsDocument,
				Self.validateBindingsDocument(cachedBindings, expectedVaultId: vaultId),
				cached.protectionDocument.map({ Self.validateProtectionDocument($0, expectedVaultId: vaultId) }) ?? !cached.isProtected
			{
				projectMeta = cached
			} else {
				return Self.makeErrorResponse(
					type: "inspect_bindings",
					code: loadErr.code,
					message: loadErr.message
				)
			}
		}

		let envClass = AgentBlobProjector.classifyEnvironment(environment, sensitiveEnvironments: projectMeta.sensitiveEnvironments)
		let rawBindings = (projectMeta.bindingsDocument?["bindings"] as? [[String: Any]]) ?? []
		let recordGeneration = Self.strictJSONUInt64(projectMeta.bindingsDocument?["generation"]) ?? 0

		var projected: [[String: Any]] = []
		for binding in rawBindings {
			guard projected.count < Self.maxInspectBindingsReturned else { break }
			guard let bindingEnv = binding["environment"] as? String,
				bindingEnv == environment,
				let key = binding["key"] as? String
			else { continue }
			if let filterKey, !Self.bindingMatchesFilterKey(binding, primaryKey: key, filterKey: filterKey) {
				continue
			}
			projected.append(Self.projectBindingMetadata(binding, fallbackGeneration: recordGeneration))
		}

		let response: [String: Any] = [
			"type": "inspect_bindings",
			"ok": true,
			"environment": environment,
			"environmentClass": envClass,
			"bindings": projected,
		]
		if let encoded = try? JSONSerialization.data(withJSONObject: response),
			encoded.count > Self.maxInspectReplyBytes
		{
			return Self.makeErrorResponse(
				type: "inspect_bindings",
				code: "session_refused",
				message: "Binding metadata response exceeds wire size limit."
			)
		}
		return response
	}

	private static func bindingMatchesFilterKey(
		_ binding: [String: Any],
		primaryKey: String,
		filterKey: String
	) -> Bool {
		if primaryKey == filterKey { return true }
		if let spec = binding["spec"] as? [String: Any] {
			let pg = (spec["postgresql"] as? [String: Any])
				?? ((spec["kind"] as? String) == "postgresql" ? spec : nil)
			if let discrete = pg?["discreteKeys"] as? [String: Any] {
				for field in ["hostKey", "portKey", "userKey", "databaseKey"] {
					if let discreteKey = discrete[field] as? String, discreteKey == filterKey {
						return true
					}
				}
			}
		}
		return false
	}

	private static func projectBindingMetadata(
		_ binding: [String: Any],
		fallbackGeneration: UInt64
	) -> [String: Any] {
		let bindingId = clampText(sanitizeFreeText((binding["bindingId"] as? String) ?? (binding["id"] as? String) ?? ""))
		let generation = Self.jsonUInt64(binding["generation"]) ?? fallbackGeneration
		let environment = clampText(sanitizeFreeText((binding["environment"] as? String) ?? ""))
		let key = clampText(sanitizeFreeText((binding["key"] as? String) ?? ""))
		let label = clampText(sanitizeFreeText((binding["label"] as? String) ?? ""))
		let hiddenForm = clampText(sanitizeFreeText((binding["hiddenForm"] as? String) ?? ""))
		let placeholderShape = clampText(sanitizeFreeText((binding["placeholderShape"] as? String) ?? ""))

		let (stateName, heldReason): (String, String?) = Self.decodeBindingState(binding["state"])

		var kind = "unknown"
		var presetId: String?
		var hosts: [String] = []
		var placementsSummary: [String] = []
		var pathPolicySummary = "unknown policy"
		var isAdminClass = false

		if let spec = binding["spec"] as? [String: Any] {
			if let http = (spec["http"] as? [String: Any]) ?? ((spec["kind"] as? String) == "http" ? spec : nil) {
				kind = "http"
				presetId = (http["presetId"] as? String).map { clampText(sanitizeFreeText($0)) }
				hosts = Array(((http["hosts"] as? [String]) ?? []).prefix(Self.maxInspectHostsPerBinding))
					.map { clampText(sanitizeFreeText($0)) }
				isAdminClass = (http["isAdminClass"] as? Bool) ?? false
				if let placements = http["placements"] as? [[String: Any]] {
					placementsSummary = Array(placements.prefix(Self.maxInspectPlacementsPerBinding))
						.map { clampText(Self.summarizePlacement($0)) }
				}
				if let policy = http["pathPolicy"] as? [String: Any] {
					pathPolicySummary = clampText(Self.summarizePathPolicy(policy))
				} else {
					pathPolicySummary = "preset default"
				}
			} else if let pg = (spec["postgresql"] as? [String: Any]) ?? ((spec["kind"] as? String) == "postgresql" ? spec : nil) {
				kind = "postgresql"
				presetId = "postgresql"
				if let host = pg["host"] as? String {
					hosts = [clampText(sanitizeFreeText(host))]
				}
				placementsSummary = ["PostgreSQL wire protocol"]
				let db = (pg["database"] as? String).map(sanitizeFreeText) ?? ""
				let role = (pg["user"] as? String).map(sanitizeFreeText) ?? ""
				if !db.isEmpty && !role.isEmpty {
					pathPolicySummary = clampText("database \(db) as \(role) (PostgreSQL proxy)")
				} else if !db.isEmpty {
					pathPolicySummary = clampText("database \(db) (PostgreSQL proxy)")
				} else {
					pathPolicySummary = "PostgreSQL proxy"
				}
			}
		}

		var out: [String: Any] = [
			"bindingId": bindingId,
			"generation": generation,
			"environment": environment,
			"key": key,
			"kind": kind,
			"label": label,
			"hiddenForm": hiddenForm,
			"placeholderShape": placeholderShape,
			"state": stateName,
			"hosts": hosts,
			"placementsSummary": placementsSummary,
			"pathPolicySummary": pathPolicySummary,
			"isAdminClass": isAdminClass,
		]
		if let presetId, !presetId.isEmpty { out["presetId"] = presetId }
		if let heldReason, !heldReason.isEmpty { out["heldReason"] = heldReason }
		return out
	}

	private static func decodeBindingState(_ raw: Any?) -> (String, String?) {
		guard let stateDict = raw as? [String: Any],
			let status = stateDict["status"] as? String
		else {
			return ("unknown", nil)
		}
		switch status {
		case "active":
			return ("active", nil)
		case "disabled":
			return ("disabled", nil)
		case "held":
			let reason = (stateDict["reason"] as? String).map { clampText(sanitizeFreeText($0)) }
			return ("held", reason)
		default:
			return ("unknown", nil)
		}
	}

	private static func summarizePlacement(_ placement: [String: Any]) -> String {
		if let kind = placement["kind"] as? String {
			switch kind {
			case "authorization-bearer", "authorization_bearer":
				return "Authorization: Bearer"
			case "raw-authorization", "raw_authorization":
				return "Authorization (raw)"
			case "authorization-scheme", "authorization_scheme":
				let scheme = sanitizeFreeText((placement["scheme"] as? String) ?? "")
				return scheme.isEmpty ? "Authorization (scheme)" : "Authorization: \(scheme)"
			case "basic-username", "basic_username":
				return "HTTP Basic (username)"
			case "basic-password", "basic_password":
				return "HTTP Basic (password)"
			case "header":
				let name = sanitizeFreeText((placement["name"] as? String) ?? "")
				return name.isEmpty ? "Header" : "Header: \(name)"
			case "query-param", "query_param":
				let name = sanitizeFreeText((placement["name"] as? String) ?? "")
				return name.isEmpty ? "Query parameter" : "Query: \(name)"
			case "websocket-json-field", "websocket_json_field":
				let path = ((placement["fieldPath"] as? [String]) ?? []).map(sanitizeFreeText).joined(separator: ".")
				return path.isEmpty ? "WebSocket JSON field" : "WebSocket field: \(path)"
			default:
				return sanitizeFreeText(kind)
			}
		}
		if placement["authorizationBearer"] != nil { return "Authorization: Bearer" }
		if placement["rawAuthorization"] != nil { return "Authorization (raw)" }
		if placement["basicUsername"] != nil { return "HTTP Basic (username)" }
		if placement["basicPassword"] != nil { return "HTTP Basic (password)" }
		if let header = placement["header"] as? [String: Any], let name = header["name"] as? String {
			return "Header: \(sanitizeFreeText(name))"
		}
		if let query = placement["queryParam"] as? [String: Any], let name = query["name"] as? String {
			return "Query: \(sanitizeFreeText(name))"
		}
		return "Custom placement"
	}

	private static func formatPathRule(_ rule: [String: Any]) -> String {
		let methods = ((rule["methods"] as? [String]) ?? []).map(sanitizeFreeText).filter { !$0.isEmpty }
		let prefix = sanitizeFreeText((rule["pathPrefix"] as? String) ?? "/")
		let exact = (rule["exact"] as? Bool) ?? false
		let pathPart = exact ? "\(prefix) (exact)" : prefix
		if methods.isEmpty { return pathPart }
		return "\(methods.joined(separator: ",")) \(pathPart)"
	}

	private static func summarizePathPolicy(_ policy: [String: Any]) -> String {
		let mode = policy["mode"] as? String
		if mode == "allow-list" || mode == "allowList" || (mode == nil && (policy["allowed"] != nil || policy["allowList"] != nil)) {
			let allowed = (policy["allowed"] as? [[String: Any]])
				?? ((policy["allowList"] as? [String: Any])?["allowed"] as? [[String: Any]])
				?? []
			let shown = allowed.prefix(Self.maxInspectPathRulesPerBinding).map(Self.formatPathRule)
			guard !shown.isEmpty else { return "allow (empty)" }
			let extra = allowed.count - shown.count
			let suffix = extra > 0 ? " (+\(extra) more)" : ""
			return "allow " + shown.joined(separator: "; ") + suffix
		}
		if mode == "deny-list" || mode == "denyList" || (mode == nil && (policy["denied"] != nil || policy["denyList"] != nil)) {
			let denied = (policy["denied"] as? [[String: Any]])
				?? ((policy["denyList"] as? [String: Any])?["denied"] as? [[String: Any]])
				?? []
			if denied.isEmpty { return "preset default (no extra denied paths)" }
			let shown = denied.prefix(Self.maxInspectPathRulesPerBinding).map(Self.formatPathRule)
			let extra = denied.count - shown.count
			let suffix = extra > 0 ? " (+\(extra) more)" : ""
			return "deny " + shown.joined(separator: "; ") + suffix
		}
		return "unknown policy"
	}

	private static func clampText(_ text: String) -> String {
		guard text.count > Self.maxInspectFieldLength else { return text }
		let suffix = "… (truncated)"
		let keep = max(0, Self.maxInspectFieldLength - suffix.count)
		return String(text.prefix(keep)) + suffix
	}

	private static func sanitizeFreeText(_ text: String) -> String {
		String(text.unicodeScalars.filter { scalar in
			let v = scalar.value
			if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) { return false }
			if v == 0x00AD || v == 0x061C || (v >= 0x200B && v <= 0x200F)
				|| (v >= 0x2028 && v <= 0x202E) || (v >= 0x2060 && v <= 0x2069)
				|| v == 0xFEFF || (v >= 0xE0000 && v <= 0xE007F)
			{
				return false
			}
			return true
		})
	}

	private func handleOpenSession(
		_ root: [String: Any],
		state: PeerConnectionState,
		identity: AgentPeerIdentity
	) -> [String: Any] {
		guard let homeObj = root["home"] as? [String: Any],
			let homeDigest = homeObj["homeDigest"] as? String,
			let vaultId = root["vaultId"] as? String,
			let environment = root["environment"] as? String
		else {
			return Self.makeErrorResponse(type: "open_session", code: "scope_denied", message: "Malformed OpenSessionRequest.")
		}
		let credentialScope = homeObj["credentialScope"] as? String
		let mode = (root["mode"] as? String) ?? "normal"
		let sharedService = AgentKeychainGroup.sharedService(credentialScope: credentialScope)
		let brokerService = AgentKeychainGroup.brokerService(credentialScope: credentialScope)
		let cacheKey = Self.projectCacheKey(sharedService: sharedService, vaultId: vaultId)
		let capturedCacheEpoch = currentCacheEpoch(vaultId: vaultId)
		let credentialsAccount = AgentKeychainGroup.credentialsAccount(vaultId: vaultId)
		let requestedBindingIds: Set<String>? = (root["bindingIds"] as? [String]).map(Set.init)

		let projectMeta: ProjectMetadata
		let valuesRequireApproval: Bool
		var windowId: String?
		let credentialsSecret: AgentSecretBytes
		var nowMs = currentNowMs()

		if mode == "locked_screen_cache_only" {
			guard let cached = stateLock.withLock({ cachedProjects[cacheKey] }),
				cached.metadata.isProtected,
				cached.metadata.bindingsDocument != nil
			else {
				return Self.makeErrorResponse(type: "open_session", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
			}
			projectMeta = cached.metadata
			valuesRequireApproval = cached.valuesRequireApproval
			let envClass = AgentBlobProjector.classifyEnvironment(environment, sensitiveEnvironments: projectMeta.sensitiveEnvironments)
			var matchedCreds: AgentSecretBytes?
			if valuesRequireApproval {
				let candidates = findCandidateLiveWindowIds(
					homeDigest: homeDigest,
					vaultId: vaultId,
					envClass: envClass,
					identity: identity,
					nowMs: nowMs
				)
				for candidateWid in candidates {
					if let creds = tryLockedCacheGet(
						homeObj: homeObj,
						vaultId: vaultId,
						envClass: envClass,
						generation: projectMeta.effectiveGeneration,
						account: credentialsAccount,
						windowId: candidateWid,
						identity: identity,
						nowMs: nowMs
					) {
						windowId = candidateWid
						matchedCreds = creds
						break
					}
				}
			} else {
				matchedCreds = tryLockedCacheGet(
					homeObj: homeObj,
					vaultId: vaultId,
					envClass: envClass,
					generation: projectMeta.effectiveGeneration,
					account: credentialsAccount,
					windowId: nil,
					identity: identity,
					nowMs: nowMs
				)
			}
			guard let cachedCreds = matchedCreds else {
				return Self.makeErrorResponse(type: "open_session", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
			}
			credentialsSecret = cachedCreds
		} else {
			// Read authoritative protection & bindings metadata up front (non-interactive)
			// so both approval window and session open use the exact same effective generation.
			projectMeta = loadProjectMetadata(brokerService: brokerService, sharedService: sharedService, vaultId: vaultId)
			let envClass = AgentBlobProjector.classifyEnvironment(environment, sensitiveEnvironments: projectMeta.sensitiveEnvironments)

			guard projectMeta.bindingsDocument?["bindings"] is [[String: Any]] else {
				return Self.makeErrorResponse(type: "open_session", code: "credential_held", message: "No brokered bindings found for this project.")
			}

			// Probe approval requirement from the values item's attributes.
			// If an open item also returns -25308, the keybag itself is locked and
			// we return `mac_locked` without prompting.
			var valuesAttrs: AgentKeychainAttributes?
			var probedNeedsApproval = false
			do {
				valuesAttrs = try keychain.readAttributes(
					group: AgentKeychainGroup.shared,
					service: sharedService,
					account: vaultId,
					authContext: nil
				)
			} catch .macLocked {
				if isKeybagLockedNonInteractive(sharedService: sharedService, vaultId: vaultId) {
					return Self.makeErrorResponse(type: "open_session", code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
				}
				probedNeedsApproval = true
			} catch {
				return mapKeychainError(type: "open_session", error: error)
			}
			if valuesAttrs?.access == .contradictory {
				return Self.makeErrorResponse(
					type: "open_session",
					code: "operation_forbidden",
					message: "Values item has contradictory approval metadata; repair in LPM Vault."
				)
			}
			var requireApproval = probedNeedsApproval || (valuesAttrs?.access == .requireApproval)

			if requireApproval {
				let waiterId = UUID().uuidString
				var registeredWaiter = false
				let outcome = approvals.acquireWindow(
					homeDigest: homeDigest,
					credentialScope: credentialScope,
					vaultId: vaultId,
					projectLabel: projectMeta.projectLabel,
					desktopSessionId: identity.desktopSessionId,
					environmentClass: envClass,
					environments: [environment],
					includesWrites: false,
					appLabel: identity.appLabel,
					agentQualifier: identity.agentQualifier,
					currentGeneration: projectMeta.effectiveGeneration,
					nowMs: nowMs,
					waiterId: waiterId,
					onWaiterRegistered: { id in
						if state.registerWaiter(id) {
							registeredWaiter = true
							return true
						}
						return false
					}
				)
				if registeredWaiter {
					state.unregisterWaiter(waiterId)
				}
				switch outcome {
				case .approved(let wid):
					if probedNeedsApproval, approvals.context(forWindowId: wid) == nil {
						revokeWindowInCore(windowId: wid, nowMs: currentNowMs())
						let retryWaiterId = UUID().uuidString
						var retryRegistered = false
						let retryOutcome = approvals.acquireWindow(
							homeDigest: homeDigest,
							credentialScope: credentialScope,
							vaultId: vaultId,
							projectLabel: projectMeta.projectLabel,
							desktopSessionId: identity.desktopSessionId,
							environmentClass: envClass,
							environments: [environment],
							includesWrites: false,
							appLabel: identity.appLabel,
							agentQualifier: identity.agentQualifier,
							currentGeneration: projectMeta.effectiveGeneration,
							nowMs: currentNowMs(),
							waiterId: retryWaiterId,
							onWaiterRegistered: { id in
								if state.registerWaiter(id) {
									retryRegistered = true
									return true
								}
								return false
							}
						)
						if retryRegistered {
							state.unregisterWaiter(retryWaiterId)
						}
						guard case .approved(let freshWid) = retryOutcome else {
							return mapApprovalFailure(type: "open_session", outcome: retryOutcome)
						}
						windowId = freshWid
					} else {
						windowId = wid
					}
				case .declined, .cancelled, .macLocked, .unavailable:
					return mapApprovalFailure(type: "open_session", outcome: outcome)
				}
				// Refresh clock after potentially blocking on Touch ID so session lease TTL is full.
				nowMs = currentNowMs()
			}

			let authContext = windowId.flatMap { approvals.context(forWindowId: $0) }
			if probedNeedsApproval {
				let verifiedAttrs: AgentKeychainAttributes?
				do {
					verifiedAttrs = try keychain.readAttributes(
						group: AgentKeychainGroup.shared,
						service: sharedService,
						account: vaultId,
						authContext: authContext
					)
				} catch {
					return mapKeychainError(type: "open_session", error: error)
				}
				if verifiedAttrs?.access == .contradictory || verifiedAttrs?.access == .automatic {
					return Self.makeErrorResponse(
						type: "open_session",
						code: "operation_forbidden",
						message: "Values item has contradictory approval metadata; repair in LPM Vault."
					)
				}
				valuesAttrs = verifiedAttrs
				requireApproval = (verifiedAttrs?.access == .requireApproval)
			}
			valuesRequireApproval = requireApproval

			let credentialsRead: (data: AgentSecretBytes, access: AgentKeychainAccessClass, mdat: String)?
			do {
				credentialsRead = try keychain.readItem(
					group: AgentKeychainGroup.broker,
					service: brokerService,
					account: credentialsAccount,
					authContext: authContext,
					nonInteractive: !valuesRequireApproval || authContext == nil
				)
			} catch {
				return mapKeychainError(type: "open_session", error: error)
			}
			guard let credentialsRead else {
				return Self.makeErrorResponse(type: "open_session", code: "credential_held", message: "Brokered credentials for this project are missing or unreadable.")
			}
			credentialsSecret = credentialsRead.data

			if projectMeta.isProtected {
				putLockedCacheIfEpochMatches(
					expectedEpoch: capturedCacheEpoch,
					homeObj: homeObj,
					vaultId: vaultId,
					envClass: envClass,
					generation: projectMeta.effectiveGeneration,
					account: credentialsAccount,
					windowId: windowId,
					approvalMode: valuesRequireApproval ? "require_window" : "approval_off",
					payload: credentialsSecret,
					identity: identity,
					nowMs: nowMs
				)
				var accessMap: [String: AgentKeychainAccessClass] = [:]
				if let va = valuesAttrs?.access { accessMap[vaultId] = va }
				updateCachedProject(
					key: cacheKey,
					vaultId: vaultId,
					expectedEpoch: capturedCacheEpoch,
					metadata: projectMeta,
					valuesRequireApproval: valuesRequireApproval,
					accessByAccount: accessMap,
					scopedAccounts: nil,
					overridesPresence: nil
				)
				updateIdleTransaction(nowMs: nowMs)
			}
		}

		guard let bindingsDoc = projectMeta.bindingsDocument,
			let bindingsList = bindingsDoc["bindings"] as? [[String: Any]]
		else {
			return Self.makeErrorResponse(type: "open_session", code: "credential_held", message: "No brokered bindings found for this project.")
		}
		let preloadEnabled = (bindingsDoc["preloadEnabled"] as? Bool) ?? true

		let neededBindingIds = Self.activeBindingIds(
			in: bindingsList,
			environment: environment,
			requestedBindingIds: requestedBindingIds
		)
		guard let credSecrets = Self.decodeBrokerCredentialsMap(
			credentialsSecret,
			expectedVaultId: vaultId,
			onlyBindingIds: neededBindingIds
		) else {
			return Self.makeErrorResponse(type: "open_session", code: "credential_held", message: "Brokered credentials for this project are missing or unreadable.")
		}

		let built: CanonicalSessionBindings
		switch Self.buildCanonicalOpenSessionBindings(
			bindingsList: bindingsList,
			environment: environment,
			requestedBindingIds: requestedBindingIds,
			credSecrets: credSecrets
		) {
		case .success(let canonical):
			built = canonical
		case .failure(let err):
			return Self.makeErrorResponse(type: "open_session", code: "credential_held", message: err.message)
		}

		var requestWithoutType = root
		requestWithoutType.removeValue(forKey: "type")
		var metadataObj: [String: Any] = [
			"desktopSessionId": identity.desktopSessionId,
			"appLabel": identity.appLabel,
			"approvalMode": valuesRequireApproval ? "require_window" : "approval_off",
			"bindingsGeneration": projectMeta.effectiveGeneration,
			"sensitiveEnvironments": Array(projectMeta.sensitiveEnvironments).sorted(),
			"preloadEnabled": preloadEnabled,
		]
		if let qualifier = identity.agentQualifier {
			metadataObj["agentQualifier"] = qualifier
		}
		if let windowId {
			metadataObj["windowId"] = windowId
		}

		let openInputObj: [String: Any] = [
			"request": requestWithoutType,
			"metadata": metadataObj,
			"pgBindings": built.pgInputs,
			"httpBindings": built.httpInputs,
		]
		guard let openInputJSON = try? JSONSerialization.data(withJSONObject: openInputObj) else {
			return Self.makeErrorResponse(type: "open_session", code: "helper_incompatible", message: "Failed to encode OpenSession frame.")
		}
		let inputFrame = AgentLPMFFrame.encode(json: openInputJSON, blobs: built.blobs)

		let decodedOutput: AgentLPMFFrame.Decoded
		do {
			decodedOutput = try core.openSession(frame: inputFrame, nowMs: nowMs)
		} catch .refused(let errData) {
			if let errObj = try? JSONSerialization.jsonObject(with: errData) as? [String: Any] {
				return ["type": "open_session", "ok": false, "error": errObj]
			}
			return Self.makeErrorResponse(type: "open_session", code: "scope_denied", message: "Session open refused.")
		} catch {
			return Self.makeErrorResponse(type: "open_session", code: "relay_unavailable", message: "Agent core failed to prepare session.")
		}

		guard let outJSON = try? JSONSerialization.jsonObject(with: decodedOutput.json) as? [String: Any],
			let openedFramed = outJSON["opened"] as? [String: Any],
			let sessionId = openedFramed["sessionId"] as? String,
			let relayFrameBlobIdx = outJSON["relayGrantFrameBlob"] as? Int,
			let relayGrantFrame = decodedOutput.blob(at: relayFrameBlobIdx)
		else {
			return Self.makeErrorResponse(type: "open_session", code: "relay_unavailable", message: "Malformed OpenSession output from Agent core.")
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
				unixSocketBindings: built.unixSocketBindings
			)
		} catch {
			_ = try? core.abortFailedOpen(sessionId: sessionId)
			markCoreStateMutated()
			updateIdleTransaction(nowMs: currentNowMs())
			return Self.makeErrorResponse(type: "open_session", code: "ports_exhausted", message: "Failed to bind local broker listener port.")
		}
		defer {
			for fd in listenerFds where fd >= 0 {
				Darwin.close(fd)
			}
		}

		// Push verbatim LPMF grant + duplicated listener FDs to the sandboxed Relay.
		do {
			_ = try relayClient.applyGrant(frame: relayGrantFrame, listenerFds: listenerFds)
		} catch .refused(let errData) {
			listeners.releaseSession(sessionId)
			_ = try? core.abortFailedOpen(sessionId: sessionId)
			markCoreStateMutated()
			updateIdleTransaction(nowMs: currentNowMs())
			if let errObj = try? JSONSerialization.jsonObject(with: errData) as? [String: Any] {
				return ["type": "open_session", "ok": false, "error": errObj]
			}
			return Self.makeErrorResponse(type: "open_session", code: "relay_unavailable", message: "Relay refused session grant.")
		} catch {
			listeners.releaseSession(sessionId)
			_ = try? core.abortFailedOpen(sessionId: sessionId)
			markCoreStateMutated()
			updateIdleTransaction(nowMs: currentNowMs())
			return Self.makeErrorResponse(type: "open_session", code: "relay_unavailable", message: "LPM Vault Relay is unavailable; retry or open LPM Vault.")
		}

		// Materialize CLI OpenedSession JSON by resolving 1-based blob indices.
		guard let materializedSession = materializeOpenedSession(openedFramed, decoded: decodedOutput) else {
			listeners.releaseSession(sessionId)
			_ = try? relayClient.revokeSession(requestJSON: Data("{\"sessionId\":\"\(sessionId)\",\"runEndChecks\":false,\"cancelQueries\":false}".utf8))
			_ = try? core.abortFailedOpen(sessionId: sessionId)
			markCoreStateMutated(scheduleRelayDrain: true)
			updateIdleTransaction(nowMs: currentNowMs())
			return Self.makeErrorResponse(type: "open_session", code: "relay_unavailable", message: "Failed to assemble opened session response.")
		}

		markCoreStateMutated(relaySessionActive: true)
		persistStateIfChanged()
		updateIdleTransaction(nowMs: nowMs)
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
			let respData = try? core.renewSession(json: data, nowMs: currentNowMs()),
			var resp = try? JSONSerialization.jsonObject(with: respData) as? [String: Any]
		else {
			return Self.makeErrorResponse(type: "renew_session", code: "session_not_found", message: "Failed to renew session.")
		}
		markCoreStateMutated()
		resp["type"] = "renew_session"
		return resp
	}

	private func handleCloseSession(_ root: [String: Any]) -> [String: Any] {
		var body = root
		body.removeValue(forKey: "type")
		let nowMs = currentNowMs()
		guard let data = try? JSONSerialization.data(withJSONObject: body),
			let respData = try? core.closeSession(json: data, nowMs: nowMs),
			let parsed = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
			var resp = parsed["response"] as? [String: Any]
		else {
			return Self.makeErrorResponse(type: "close_session", code: "session_not_found", message: "Failed to close session.")
		}
		if let relayRevoke = parsed["relayRevoke"] as? [String: Any],
			let sid = relayRevoke["sessionId"] as? String
		{
			if let revokeJSON = try? JSONSerialization.data(withJSONObject: relayRevoke) {
				_ = try? relayClient.revokeSession(requestJSON: revokeJSON)
			}
			listeners.releaseSession(sid)
		}
		markCoreStateMutated(scheduleRelayDrain: true)
		persistStateIfChanged()
		updateIdleTransaction(nowMs: nowMs)
		resp["type"] = "close_session"
		return resp
	}

	private func handleSessionStatus(_ root: [String: Any]) -> [String: Any] {
		var body = root
		body.removeValue(forKey: "type")
		guard let data = try? JSONSerialization.data(withJSONObject: body),
			let respData = try? core.sessionStatus(json: data, nowMs: currentNowMs()),
			var resp = try? JSONSerialization.jsonObject(with: respData) as? [String: Any]
		else {
			return Self.makeErrorResponse(type: "session_status", code: "session_not_found", message: "Failed to query session status.")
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
			return Self.makeErrorResponse(type: "cancel_session_queries", code: "relay_unavailable", message: "Relay unavailable for query cancellation.")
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
			return Self.makeErrorResponse(type: "session_log", code: "scope_denied", message: "Invalid session log query (homeDigest is required).")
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
		let nowMs = currentNowMs()
		let tickState = stateLock.withLock {
			(
				needsFullMaintenance: lastMaintenanceGeneration != stateMutationGeneration
					|| lastSnapshotHadActiveState
					|| transactionHeld
					|| lastPersistedState == nil
					|| lastPersistedGeneration != stateMutationGeneration,
				deadlineDue: coreTickUntilMs > 0 && nowMs >= coreTickUntilMs,
				shouldPollRelay: relayHasActiveSessions || relayFinalDrainAttemptsRemaining > 0,
				capturedGeneration: stateMutationGeneration,
				connections: activeConnectionCount,
				idleSeconds: Date().timeIntervalSince(lastActivityAt)
			)
		}
		let relayLeaseActive = relayClient.isConnected && relayClient.isLeaseActive
		let hasApprovalState = approvals.hasActiveState
		let idleExitDue = tickState.connections == 0 && tickState.idleSeconds >= Self.idleExitTimeoutSeconds

		guard tickState.needsFullMaintenance
			|| tickState.deadlineDue
			|| tickState.shouldPollRelay
			|| relayLeaseActive
			|| hasApprovalState
			|| idleExitDue
		else {
			return
		}

		stateLock.withLock { maintenanceCoreTickCount += 1 }

		var tickHadEffects = false
		if let tickData = try? core.tick(nowMs: nowMs),
			let tickObj = try? JSONSerialization.jsonObject(with: tickData) as? [String: Any]
		{
			tickHadEffects = applyCoreEffects(tickObj)
		}
		if tickHadEffects {
			markCoreStateMutated()
		}

		let recordedRelayEvents = pollRelayEvents(nowMs: nowMs)
		if recordedRelayEvents {
			markCoreStateMutated()
		}

		let preSnapshotGeneration = stateLock.withLock { stateMutationGeneration }
		let snapshot = fetchStateSnapshot(nowMs: nowMs)
		if let snapshot {
			let snapshotCounts = Self.snapshotSummaryCounts(snapshot)
			let hasActiveState = snapshotCounts.windows > 0 || snapshotCounts.sessions > 0 || snapshotCounts.lockedCacheProjects > 0
			stateLock.withLock {
				guard stateMutationGeneration == preSnapshotGeneration else { return }
				let changed = snapshotCounts != lastSnapshotCounts
				lastSnapshotCounts = snapshotCounts
				let hadRelaySessions = relayHasActiveSessions
				relayHasActiveSessions = snapshotCounts.sessions > 0
				if hadRelaySessions && !relayHasActiveSessions {
					relayFinalDrainAttemptsRemaining = max(relayFinalDrainAttemptsRemaining, Self.relayFinalDrainAttempts)
					extendCoreTickDeadlineUnlocked(nowMs: nowMs, byMs: Self.sessionScrubTickWindowMs)
				}
				lastSnapshotHadActiveState = hasActiveState
				if coreTickUntilMs > 0 && nowMs >= coreTickUntilMs && !hasActiveState {
					coreTickUntilMs = 0
				}
				if changed {
					stateMutationGeneration &+= 1
				} else if stateMutationGeneration == tickState.capturedGeneration && !tickHadEffects && !recordedRelayEvents {
					lastMaintenanceGeneration = tickState.capturedGeneration
				}
			}
			pruneStaleApprovalContexts(snapshot: snapshot)
			checkSecurityAlertsForNotifications(snapshot: snapshot)
			updateIdleTransaction(snapshot: snapshot, expectedGeneration: preSnapshotGeneration)
			checkIdleExit(snapshot: snapshot, nowMs: nowMs)
		}

		persistStateIfChanged()
	}

	private func handleSystemLifecycleEvent(_ event: AgentSystemLifecycleEvent) {
		let nowMs = currentNowMs()
		if let effData = try? core.handleSystemEvent(event: event.rawValue, nowMs: nowMs),
			let effObj = try? JSONSerialization.jsonObject(with: effData) as? [String: Any]
		{
			if event == .sessionLoggingOut {
				if let dismissed = effObj["dismissedPromptIds"] as? [String], !dismissed.isEmpty {
					approvals.dismissPrompts(dismissed, outcome: .cancelled)
				}
			} else {
				_ = applyCoreEffects(effObj)
			}
		}
		markCoreStateMutated()
		if event == .systemWillSleep || event == .fastUserSwitchedOut || event == .sessionLoggingOut {
			approvals.invalidateAllWindows()
			invalidateAllCachedProjects()
		} else {
			pruneStaleApprovalContexts(nowMs: nowMs)
		}
		if event == .sessionLoggingOut {
			_ = try? relayClient.revokeAll()
			listeners.closeAll()
			persistStateIfChanged(sync: true, force: true)
			Darwin._exit(0)
		}
		persistStateIfChanged()
		updateIdleTransaction(nowMs: nowMs)
	}

	private func regrantSessionsAfterRelayRestart() {
		let nowMs = currentNowMs()
		guard let decoded = try? core.synthesizeRelayRegrants(nowMs: nowMs),
			let json = try? JSONSerialization.jsonObject(with: decoded.json) as? [String: Any],
			let grants = json["grants"] as? [[String: Any]],
			!grants.isEmpty
		else {
			return
		}
		var appliedAny = false
		for item in grants {
			guard let sessionId = item["sessionId"] as? String,
				let blobIdx = item["relayGrantFrameBlob"] as? Int,
				let frame = decoded.blob(at: blobIdx)
			else {
				continue
			}
			let fds = listeners.listenerFds(forSession: sessionId)
			defer {
				for fd in fds where fd >= 0 {
					Darwin.close(fd)
				}
			}
			if (try? relayClient.applyGrant(frame: frame, listenerFds: fds)) != nil {
				appliedAny = true
			}
		}
		if appliedAny {
			markCoreStateMutated(relaySessionActive: true)
		}
	}

	@discardableResult
	private func applyCoreEffects(_ obj: [String: Any]) -> Bool {
		var didAct = false
		if let dismissed = obj["dismissedPromptIds"] as? [String], !dismissed.isEmpty {
			didAct = true
			approvals.dismissPrompts(dismissed, outcome: .cancelled)
		}
		if let revokes = obj["relayRevokes"] as? [[String: Any]], !revokes.isEmpty {
			didAct = true
			for revoke in revokes {
				if let data = try? JSONSerialization.data(withJSONObject: revoke) {
					_ = try? relayClient.revokeSession(requestJSON: data)
				}
				if let sid = revoke["sessionId"] as? String {
					listeners.releaseSession(sid)
				}
			}
			markCoreStateMutated(scheduleRelayDrain: true)
		}
		return didAct
	}

	private func pollRelayEvents(nowMs: UInt64, force: Bool = false) -> Bool {
		guard relayClient.isConnected else {
			stateLock.withLock {
				relayHasActiveSessions = false
				relayFinalDrainAttemptsRemaining = 0
			}
			return false
		}
		let leaseActive = relayClient.isLeaseActive
		let shouldPoll = force || leaseActive || stateLock.withLock {
			relayHasActiveSessions || relayFinalDrainAttemptsRemaining > 0
		}
		guard shouldPoll else { return false }
		guard let data = try? relayClient.pollEvents(maxEvents: 256),
			let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			let events = obj["events"] as? [[String: Any]]
		else {
			stateLock.withLock {
				if !relayHasActiveSessions && !relayClient.isLeaseActive && relayFinalDrainAttemptsRemaining > 0 {
					relayFinalDrainAttemptsRemaining -= 1
				}
			}
			return false
		}
		guard !events.isEmpty else {
			stateLock.withLock {
				if !relayHasActiveSessions && !relayClient.isLeaseActive {
					relayFinalDrainAttemptsRemaining = 0
				}
			}
			return false
		}
		for event in events {
			if let eventData = try? JSONSerialization.data(withJSONObject: event) {
				_ = try? core.recordRelayEvent(json: eventData, nowMs: nowMs)
			}
		}
		stateLock.withLock {
			if !relayHasActiveSessions && !relayClient.isLeaseActive {
				relayFinalDrainAttemptsRemaining = max(relayFinalDrainAttemptsRemaining, 2)
			}
		}
		return true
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
			if (try? core.importPersistentState(json: data)) != nil {
				stateLock.withLock {
					lastPersistedState = data
				}
			}
		}
	}

	private func persistStateIfChanged(sync: Bool = false, force: Bool = false) {
		let shouldDispatch = stateLock.withLock {
			force || lastPersistedState == nil || lastPersistedGeneration != stateMutationGeneration
		}
		guard shouldDispatch else { return }

		let work: @Sendable () -> Void = { [weak self] in
			guard let self else { return }
			let capturedGeneration: UInt64? = self.stateLock.withLock {
				guard force || self.lastPersistedState == nil || self.lastPersistedGeneration != self.stateMutationGeneration else {
					return nil
				}
				self.persistentStateExportCount += 1
				return self.stateMutationGeneration
			}
			guard let capturedGeneration else { return }
			guard let exported = try? self.core.exportPersistentState() else { return }
			let alreadyPersisted = self.stateLock.withLock { () -> Bool in
				if self.lastPersistedState == exported {
					self.lastPersistedGeneration = capturedGeneration
					return true
				}
				return false
			}
			guard !alreadyPersisted else { return }
			let secret = AgentSecretBytes(copying: exported)
			do {
				_ = try self.keychain.writeItem(
					group: AgentKeychainGroup.broker,
					service: AgentKeychainGroup.brokerBaseService,
					account: AgentKeychainGroup.persistentStateAccount,
					secret: secret,
					accessIntent: .automatic,
					authContext: nil,
					addOnly: false,
					updateOnly: false,
					defaultRequireApproval: false
				)
				self.stateLock.withLock {
					self.lastPersistedState = exported
					self.lastPersistedGeneration = capturedGeneration
				}
			} catch {
				// Leave `lastPersistedState` and `lastPersistedGeneration` untouched so the next tick retries.
			}
		}
		if sync {
			persistQueue.sync(execute: work)
		} else {
			persistQueue.async(execute: work)
		}
	}

	private func fetchStateSnapshot(nowMs: UInt64) -> [String: Any]? {
		guard let snapData = try? core.stateSnapshot(nowMs: nowMs) else { return nil }
		return try? JSONSerialization.jsonObject(with: snapData) as? [String: Any]
	}

	private func pruneStaleApprovalContexts(nowMs: UInt64) {
		pruneStaleApprovalContexts(snapshot: fetchStateSnapshot(nowMs: nowMs))
	}

	private func pruneStaleApprovalContexts(snapshot: [String: Any]?) {
		guard let snapshot else { return }
		let windows = (snapshot["windows"] as? [[String: Any]]) ?? []
		let liveIds = Set(windows.compactMap { $0["windowId"] as? String })
		approvals.retainOnlyWindows(liveIds)
	}

	private func findCandidateLiveWindowIds(
		homeDigest: String,
		vaultId: String,
		envClass: String,
		identity: AgentPeerIdentity,
		nowMs: UInt64
	) -> [String] {
		guard let snap = fetchStateSnapshot(nowMs: nowMs),
			let windows = snap["windows"] as? [[String: Any]]
		else {
			return []
		}
		var result: [String] = []
		for win in windows {
			if let winHome = win["homeDigest"] as? String, winHome != homeDigest {
				continue
			}
			if let winDesktop = win["desktopSessionId"] as? String, winDesktop != identity.desktopSessionId {
				continue
			}
			guard (win["vaultId"] as? String) == vaultId,
				(win["environmentClass"] as? String) == envClass,
				(win["appLabel"] as? String) == identity.appLabel,
				(win["agentQualifier"] as? String) == identity.agentQualifier,
				let wid = win["windowId"] as? String
			else {
				continue
			}
			result.append(wid)
		}
		return result
	}

	private func isKeybagLockedNonInteractive(sharedService: String, vaultId: String) -> Bool {
		for openAccount in [
			AgentKeychainGroup.sharedMarkerAccount(vaultId: vaultId),
			"__vault_project_index_marker__",
		] {
			do {
				_ = try keychain.readAttributes(
					group: AgentKeychainGroup.shared,
					service: sharedService,
					account: openAccount,
					authContext: nil
				)
				return false
			} catch .macLocked {
				return true
			} catch {
				continue
			}
		}
		return false
	}

	private func revokeWindowInCore(windowId: String, nowMs: UInt64) {
		approvals.invalidateWindows([windowId])
		let req: [String: Any] = ["action": "revoke_window", "window_id": windowId]
		if let data = try? JSONSerialization.data(withJSONObject: req),
			let effData = try? core.handleManage(json: data, nowMs: nowMs),
			let effObj = try? JSONSerialization.jsonObject(with: effData) as? [String: Any]
		{
			_ = applyCoreEffects(effObj)
			markCoreStateMutated()
			persistStateIfChanged()
		}
	}

	private func mapApprovalFailure(type: String, outcome: AgentApprovalOutcome) -> [String: Any] {
		switch outcome {
		case .approved:
			return Self.makeErrorResponse(type: type, code: "approval_cancelled", message: "Env access approval was cancelled; no secrets were released.")
		case .declined(let retrySecs):
			var base: [String: Any] = [
				"type": type,
				"ok": false,
				"error": [
					"code": "approval_declined",
					"message": "Env access approval was declined; wait before retrying or approve in LPM Vault.",
					"retryAfterSecs": retrySecs,
				],
			]
			if type == "keychain_batch" {
				base["results"] = []
			}
			return base
		case .cancelled:
			return Self.makeErrorResponse(type: type, code: "approval_cancelled", message: "Env access approval was cancelled; no secrets were released.")
		case .macLocked:
			return Self.makeErrorResponse(type: type, code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
		case .unavailable(let detail):
			return Self.makeErrorResponse(type: type, code: "approval_unavailable", message: detail)
		}
	}

	private func checkSecurityAlertsForNotifications(snapshot: [String: Any]?) {
		guard Bundle.main.bundleURL.pathExtension == "app",
			let alerts = snapshot?["alerts"] as? [[String: Any]],
			!alerts.isEmpty
		else {
			return
		}
		var pending: [(String, String)] = []
		for alert in alerts {
			guard let alertId = alert["alertId"] as? String,
				let acknowledged = alert["acknowledged"] as? Bool,
				!acknowledged,
				let summary = alert["summary"] as? String
			else {
				continue
			}
			let isNew = stateLock.withLock { seenAlertIds.insert(alertId).inserted }
			if isNew {
				pending.append((alertId, summary))
			}
		}
		guard !pending.isEmpty else { return }
		let notifications = pending
		UNUserNotificationCenter.current().getNotificationSettings { settings in
			guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
				return
			}
			let center = UNUserNotificationCenter.current()
			for (alertId, summary) in notifications {
				let content = UNMutableNotificationContent()
				content.title = "LPM Vault Agent Security Alert"
				content.body = summary
				content.sound = .default
				let request = UNNotificationRequest(identifier: "lpm-alert-\(alertId)", content: content, trigger: nil)
				center.add(request)
			}
		}
	}

	private func updateIdleTransaction(nowMs: UInt64) {
		let preGeneration = stateLock.withLock { stateMutationGeneration }
		guard let snapshot = fetchStateSnapshot(nowMs: nowMs) else { return }
		updateIdleTransaction(snapshot: snapshot, expectedGeneration: preGeneration)
	}

	private func updateIdleTransaction(snapshot: [String: Any], expectedGeneration: UInt64) {
		let counts = Self.snapshotSummaryCounts(snapshot)
		let keepAlive = counts.windows > 0 || counts.sessions > 0 || counts.lockedCacheProjects > 0
		let nowMs = currentNowMs()
		let action: Int = stateLock.withLock {
			guard stateMutationGeneration == expectedGeneration else { return 0 }
			let hadRelaySessions = relayHasActiveSessions
			relayHasActiveSessions = counts.sessions > 0
			if hadRelaySessions && !relayHasActiveSessions {
				relayFinalDrainAttemptsRemaining = max(relayFinalDrainAttemptsRemaining, Self.relayFinalDrainAttempts)
				extendCoreTickDeadlineUnlocked(nowMs: nowMs, byMs: Self.sessionScrubTickWindowMs)
			}
			lastSnapshotHadActiveState = keepAlive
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

	private func checkIdleExit(snapshot: [String: Any], nowMs: UInt64) {
		let (connections, idleSeconds, pendingDeadline) = stateLock.withLock {
			(activeConnectionCount, Date().timeIntervalSince(lastActivityAt), coreTickUntilMs > 0 && nowMs < coreTickUntilMs)
		}
		guard connections == 0,
			idleSeconds >= Self.idleExitTimeoutSeconds,
			!pendingDeadline,
			!Self.hasActiveState(snapshot: snapshot)
		else {
			return
		}
		if relayClient.isConnected, pollRelayEvents(nowMs: nowMs, force: true) {
			markCoreStateMutated()
		}
		persistStateIfChanged(sync: true, force: true)
		Darwin._exit(0)
	}

	private static func snapshotSummaryCounts(_ snapshot: [String: Any]?) -> (windows: Int, sessions: Int, lockedCacheProjects: Int, alerts: Int) {
		guard let snap = snapshot else { return (0, 0, 0, 0) }
		let windows = (snap["windows"] as? [Any])?.count ?? 0
		let sessions = (snap["sessions"] as? [Any])?.count ?? 0
		let lockedCacheProjects = (snap["lockedCacheProjects"] as? Int) ?? 0
		let alerts = (snap["alerts"] as? [Any])?.count ?? 0
		return (windows, sessions, lockedCacheProjects, alerts)
	}

	private static func hasActiveState(snapshot: [String: Any]?) -> Bool {
		let counts = snapshotSummaryCounts(snapshot)
		return counts.windows > 0 || counts.sessions > 0 || counts.lockedCacheProjects > 0
	}

	private func recordActivity() {
		stateLock.withLock {
			lastActivityAt = Date()
		}
	}

	// MARK: - Helpers

	private struct ProjectMetadata {
		let isProtected: Bool
		let protectionGeneration: UInt64
		let bindingsGeneration: UInt64
		let effectiveGeneration: UInt64
		let projectLabel: String
		let sensitiveEnvironments: Set<String>
		let publicKeysByEnvironment: [String: Set<String>]
		let protectionDocument: [String: Any]?
		let bindingsDocument: [String: Any]?
	}

	/// Hashes full 64-bit protection and bindings generations into a single
	/// 64-bit token so no truncation or sum collision can occur across the
	/// entire `UInt64 x UInt64` domain.
	static func combineGenerations(protection: UInt64, bindings: UInt64) -> UInt64 {
		if protection == 0 && bindings == 0 { return 0 }
		var bytes = Data(capacity: 16)
		var p = protection.littleEndian
		var b = bindings.littleEndian
		withUnsafeBytes(of: &p) { bytes.append(contentsOf: $0) }
		withUnsafeBytes(of: &b) { bytes.append(contentsOf: $0) }
		let digest = SHA256.hash(data: bytes)
		var value: UInt64 = 0
		for byte in digest.prefix(8) {
			value = (value << 8) | UInt64(byte)
		}
		return value == 0 ? 1 : value
	}

	private static func encodedVaultIdKey(_ vaultId: String) -> String {
		Data(vaultId.utf8).base64EncodedString()
	}

	private static func projectCacheKey(sharedService: String, vaultId: String) -> String {
		// Base64-encode raw UTF-8 bytes so canonically equivalent Unicode forms
		// (e.g. NFC vs NFD) never share a cache entry across distinct Keychain accounts.
		"\(Data(sharedService.utf8).base64EncodedString()):\(Self.encodedVaultIdKey(vaultId))"
	}

	private func currentCacheEpoch(vaultId: String) -> CacheEpochToken {
		let epochKey = Self.encodedVaultIdKey(vaultId)
		return stateLock.withLock {
			CacheEpochToken(global: globalCacheEpoch, vault: cacheEpochByVault[epochKey] ?? 0)
		}
	}

	private func epochMatchesUnlocked(vaultId: String, expected: CacheEpochToken) -> Bool {
		let epochKey = Self.encodedVaultIdKey(vaultId)
		return globalCacheEpoch == expected.global && (cacheEpochByVault[epochKey] ?? 0) == expected.vault
	}

	private func putLockedCacheIfEpochMatches(
		expectedEpoch: CacheEpochToken,
		homeObj: [String: Any],
		vaultId: String,
		envClass: String,
		generation: UInt64,
		account: String,
		windowId: String?,
		approvalMode: String,
		payload: AgentSecretBytes,
		identity: AgentPeerIdentity,
		nowMs: UInt64
	) {
		stateLock.withLock {
			guard epochMatchesUnlocked(vaultId: vaultId, expected: expectedEpoch) else { return }
			putLockedCache(
				homeObj: homeObj,
				vaultId: vaultId,
				envClass: envClass,
				generation: generation,
				account: account,
				windowId: windowId,
				approvalMode: approvalMode,
				payload: payload,
				identity: identity,
				nowMs: nowMs
			)
			markCoreStateMutatedUnlocked(nowMs: nowMs)
		}
	}

	private func updateCachedProject(
		key: String,
		vaultId: String,
		expectedEpoch: CacheEpochToken,
		metadata: ProjectMetadata,
		valuesRequireApproval: Bool,
		accessByAccount: [String: AgentKeychainAccessClass],
		scopedAccounts: [(String, AgentKeychainAccessClass)]?,
		overridesPresence: CachedCompanionPresence?
	) {
		stateLock.withLock {
			guard epochMatchesUnlocked(vaultId: vaultId, expected: expectedEpoch) else {
				return
			}
			var existing = cachedProjects[key] ?? CachedProjectState(
				metadata: metadata,
				valuesRequireApproval: valuesRequireApproval,
				accessByAccount: [:],
				scopedAccounts: nil,
				overridesPresence: .unknown
			)
			existing.metadata = metadata
			existing.valuesRequireApproval = valuesRequireApproval
			for (acct, access) in accessByAccount {
				existing.accessByAccount[acct] = access
			}
			if let scopedAccounts {
				existing.scopedAccounts = scopedAccounts
			}
			// Explicit `.some(.unknown)` invalidates stale observations after a failed refresh;
			// `nil` means the caller did not inspect overrides and preserves prior state.
			if let overridesPresence {
				existing.overridesPresence = overridesPresence
			}
			cachedProjects[key] = existing
		}
	}

	private func markOverridesPresenceUnknown(key: String, vaultId: String) {
		stateLock.withLock {
			bumpVaultCacheEpochUnlocked(vaultId)
			guard var existing = cachedProjects[key] else {
				return
			}
			existing.overridesPresence = .unknown
			cachedProjects[key] = existing
		}
	}

	func processKeychainBatchForTesting(
		_ root: [String: Any],
		identity: AgentPeerIdentity
	) -> [String: Any] {
		handleKeychainBatch(root, state: PeerConnectionState(isManageChannel: false), identity: identity)
	}

	func processNoticeForTesting(
		_ root: [String: Any],
		identity: AgentPeerIdentity
	) {
		handleNotice(root, identity: identity)
	}

	func processCloseSessionForTesting(_ root: [String: Any]) -> [String: Any] {
		handleCloseSession(root)
	}

	func applyCompanionPresenceUpdate(
		sharedService: String,
		vaultId: String,
		overridesPresence: CachedCompanionPresence?
	) -> CachedCompanionPresence {
		let key = Self.projectCacheKey(sharedService: sharedService, vaultId: vaultId)
		let epoch = currentCacheEpoch(vaultId: vaultId)
		let meta = ProjectMetadata(
			isProtected: true,
			protectionGeneration: 1,
			bindingsGeneration: 0,
			effectiveGeneration: Self.combineGenerations(protection: 1, bindings: 0),
			projectLabel: vaultId,
			sensitiveEnvironments: [],
			publicKeysByEnvironment: [:],
			protectionDocument: nil,
			bindingsDocument: nil
		)
		updateCachedProject(
			key: key,
			vaultId: vaultId,
			expectedEpoch: epoch,
			metadata: meta,
			valuesRequireApproval: false,
			accessByAccount: [:],
			scopedAccounts: nil,
			overridesPresence: overridesPresence
		)
		return stateLock.withLock { cachedProjects[key]?.overridesPresence ?? .unknown }
	}

	private func clearLockedCacheForVault(vaultId: String, nowMs: UInt64) {
		invalidateCachedProject(vaultId: vaultId)
		let clearReq: [String: Any] = ["action": "clear_locked_screen_cache", "vault_id": vaultId]
		if let data = try? JSONSerialization.data(withJSONObject: clearReq) {
			_ = try? core.handleManage(json: data, nowMs: nowMs)
			markCoreStateMutated()
		}
	}

	private func bumpVaultCacheEpochUnlocked(_ vaultId: String) {
		let epochKey = Self.encodedVaultIdKey(vaultId)
		if cacheEpochByVault[epochKey] == nil && cacheEpochByVault.count >= Self.maxTrackedVaultEpochs {
			globalCacheEpoch &+= 1
			cacheEpochByVault.removeAll(keepingCapacity: true)
		} else {
			cacheEpochByVault[epochKey, default: 0] &+= 1
		}
	}

	private func invalidateCachedProject(vaultId: String) {
		let suffix = ":\(Self.encodedVaultIdKey(vaultId))"
		stateLock.withLock {
			bumpVaultCacheEpochUnlocked(vaultId)
			cachedProjects = cachedProjects.filter { !$0.key.hasSuffix(suffix) }
		}
	}

	private func invalidateAllCachedProjects() {
		stateLock.withLock {
			globalCacheEpoch &+= 1
			cacheEpochByVault.removeAll(keepingCapacity: false)
			cachedProjects.removeAll()
		}
	}

	private struct InspectMetadataLoadError: Error {
		let code: String
		let message: String
	}

	private func loadProjectMetadataForInspect(
		brokerService: String,
		sharedService: String,
		vaultId: String
	) -> Result<ProjectMetadata, InspectMetadataLoadError> {
		func readStrict(group: String, service: String, account: String) -> Result<Data?, InspectMetadataLoadError> {
			do {
				let item = try keychain.readItem(
					group: group,
					service: service,
					account: account,
					authContext: nil,
					nonInteractive: true
				)
				return .success(item?.data.copiedData())
			} catch .itemNotFound {
				return .success(nil)
			} catch .macLocked {
				return .failure(InspectMetadataLoadError(
					code: "mac_locked",
					message: "Your Mac is locked; unlock it to inspect binding metadata."
				))
			} catch {
				return .failure(InspectMetadataLoadError(
					code: "session_refused",
					message: "Could not read project metadata from Keychain."
				))
			}
		}

		let protData: Data?
		switch readStrict(
			group: AgentKeychainGroup.broker,
			service: brokerService,
			account: AgentKeychainGroup.protectionAccount(vaultId: vaultId)
		) {
		case .success(let brokerProtData?):
			protData = brokerProtData
		case .success(nil):
			switch readStrict(
				group: AgentKeychainGroup.shared,
				service: sharedService,
				account: AgentKeychainGroup.sharedRecordAccount(kind: "protection", vaultId: vaultId)
			) {
			case .success(let sharedProtData):
				protData = sharedProtData
			case .failure(let err):
				return .failure(err)
			}
		case .failure(let err):
			return .failure(err)
		}

		var isProtected = false
		var protGen: UInt64 = 0
		var sensitive = Set<String>()
		var publicByEnv: [String: Set<String>] = [:]
		var protectionDoc: [String: Any]?
		if let protData {
			guard let obj = (try? JSONSerialization.jsonObject(with: protData)) as? [String: Any],
				Self.validateProtectionDocument(obj, expectedVaultId: vaultId)
			else {
				return .failure(InspectMetadataLoadError(
					code: "session_refused",
					message: "Stored protection metadata is unreadable."
				))
			}
			protectionDoc = obj
			isProtected = true
			protGen = Self.strictJSONUInt64(obj["generation"]) ?? 0
			sensitive = Set((obj["sensitiveEnvironments"] as? [String]) ?? [])
			if let pubMap = obj["public"] as? [String: [String]] {
				for (env, keys) in pubMap {
					publicByEnv[env] = Set(keys)
				}
			}
		}

		let bindingsData: Data?
		switch readStrict(
			group: AgentKeychainGroup.broker,
			service: brokerService,
			account: AgentKeychainGroup.bindingsAccount(vaultId: vaultId)
		) {
		case .success(let data):
			bindingsData = data
		case .failure(let err):
			return .failure(err)
		}

		var bindingsDoc: [String: Any]?
		var bindingsGen: UInt64 = 0
		var projectLabel = vaultId
		if let bindingsData {
			guard let parsed = (try? JSONSerialization.jsonObject(with: bindingsData)) as? [String: Any],
				Self.validateBindingsDocument(parsed, expectedVaultId: vaultId)
			else {
				return .failure(InspectMetadataLoadError(
					code: "session_refused",
					message: "Stored broker bindings metadata is unreadable."
				))
			}
			bindingsDoc = parsed
			bindingsGen = Self.strictJSONUInt64(parsed["generation"]) ?? 1
			if let label = parsed["projectLabel"] as? String, !label.isEmpty {
				projectLabel = label
			}
		}

		let effective = Self.combineGenerations(protection: protGen, bindings: bindingsGen)
		return .success(ProjectMetadata(
			isProtected: isProtected,
			protectionGeneration: protGen,
			bindingsGeneration: bindingsGen,
			effectiveGeneration: effective,
			projectLabel: projectLabel,
			sensitiveEnvironments: sensitive,
			publicKeysByEnvironment: publicByEnv,
			protectionDocument: protectionDoc,
			bindingsDocument: bindingsDoc
		))
	}

	private func loadProjectMetadata(
		brokerService: String,
		sharedService: String,
		vaultId: String
	) -> ProjectMetadata {
		let brokerProt = try? keychain.readItem(
			group: AgentKeychainGroup.broker,
			service: brokerService,
			account: AgentKeychainGroup.protectionAccount(vaultId: vaultId),
			authContext: nil,
			nonInteractive: true
		)
		let protRead = brokerProt ?? (try? keychain.readItem(
			group: AgentKeychainGroup.shared,
			service: sharedService,
			account: AgentKeychainGroup.sharedRecordAccount(kind: "protection", vaultId: vaultId),
			authContext: nil,
			nonInteractive: true
		))
		var isProtected = false
		var protGen: UInt64 = 0
		var sensitive = Set<String>()
		var publicByEnv: [String: Set<String>] = [:]
		var protectionDoc: [String: Any]?
		if let data = protRead?.data.copiedData(),
			let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			Self.validateProtectionDocument(obj, expectedVaultId: vaultId)
		{
			isProtected = true
			protGen = Self.strictJSONUInt64(obj["generation"]) ?? 0
			sensitive = Set((obj["sensitiveEnvironments"] as? [String]) ?? [])
			if let pubMap = obj["public"] as? [String: [String]] {
				for (env, keys) in pubMap {
					publicByEnv[env] = Set(keys)
				}
			}
			protectionDoc = obj
		}

		var bindingsDoc: [String: Any]?
		var bindingsGen: UInt64 = 0
		var projectLabel = vaultId
		if let bindingsRead = try? keychain.readItem(
			group: AgentKeychainGroup.broker,
			service: brokerService,
			account: AgentKeychainGroup.bindingsAccount(vaultId: vaultId),
			authContext: nil,
			nonInteractive: true
		),
			let parsed = try? JSONSerialization.jsonObject(with: bindingsRead.data.copiedData()) as? [String: Any],
			Self.validateBindingsDocument(parsed, expectedVaultId: vaultId)
		{
			bindingsDoc = parsed
			bindingsGen = Self.strictJSONUInt64(parsed["generation"]) ?? 1
			if let label = parsed["projectLabel"] as? String, !label.isEmpty {
				projectLabel = label
			}
		}

		let effective = Self.combineGenerations(protection: protGen, bindings: bindingsGen)
		return ProjectMetadata(
			isProtected: isProtected,
			protectionGeneration: protGen,
			bindingsGeneration: bindingsGen,
			effectiveGeneration: effective,
			projectLabel: projectLabel,
			sensitiveEnvironments: sensitive,
			publicKeysByEnvironment: publicByEnv,
			protectionDocument: protectionDoc,
			bindingsDocument: bindingsDoc
		)
	}

	private static func strictJSONUInt64(_ raw: Any?) -> UInt64? {
		guard let raw else { return nil }
		// Check NSNumber + CFBoolean BEFORE `is Bool`/`as? Int` because Foundation
		// bridges `NSNumber(1)` to `Bool` and `NSNumber(true)` to `Int`.
		if let n = raw as? NSNumber {
			if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
			switch Character(UnicodeScalar(UInt8(bitPattern: n.objCType.pointee))) {
			case "c", "i", "s", "l", "q":
				let signed = n.int64Value
				return signed >= 0 ? UInt64(signed) : nil
			case "C", "I", "S", "L", "Q":
				return n.uint64Value
			default:
				return nil
			}
		}
		if let u = raw as? UInt64 { return u }
		if let i = raw as? Int, i >= 0 { return UInt64(i) }
		return nil
	}

	private static func jsonUInt64(_ raw: Any?) -> UInt64? {
		strictJSONUInt64(raw)
	}

	private func validateBatchWithCore(
		batchWithoutType: [String: Any],
		vaultId: String,
		valuesRequireApproval: Bool,
		allowedStageAccounts: [String],
		existingMarker: [String: Any],
		nowMs: UInt64
	) -> [String: Any]? {
		let scopeCtx: [String: Any] = [
			"vaultId": vaultId,
			"valuesRequireApproval": valuesRequireApproval,
			"allowedStageAccounts": allowedStageAccounts,
			"existingMarker": existingMarker,
		]
		let validateObj: [String: Any] = ["request": batchWithoutType, "scope": scopeCtx]
		guard let validateData = try? JSONSerialization.data(withJSONObject: validateObj),
			validateData.count <= Self.maxWirePayloadBytes,
			let valRespData = try? core.validateBatch(json: validateData, nowMs: nowMs),
			let valResp = try? JSONSerialization.jsonObject(with: valRespData) as? [String: Any]
		else {
			return nil
		}
		return valResp
	}

	static func encodeExistingMarkerState(_ result: Result<AgentSecretBytes?, AgentKeychainError>) -> [String: Any] {
		switch result {
		case .success(let secret):
			guard let secret else {
				return ["state": "absent"]
			}
			let data = secret.copiedData()
			return ["state": "present", "bytes": [UInt8](data)]
		case .failure:
			return ["state": "unknown"]
		}
	}

	private func loadExistingMarkerContext(sharedService: String, vaultId: String) -> [String: Any] {
		let markerAccount = AgentKeychainGroup.sharedMarkerAccount(vaultId: vaultId)
		do {
			let read = try keychain.readItem(
				group: AgentKeychainGroup.shared,
				service: sharedService,
				account: markerAccount,
				authContext: nil,
				nonInteractive: true
			)
			return Self.encodeExistingMarkerState(.success(read?.data))
		} catch {
			return Self.encodeExistingMarkerState(.failure(error))
		}
	}

	private enum StageAccountResolution {
		case allowed([String])
		case error([String: Any])
	}

	private func deriveAllowedStageAccounts(
		sharedService: String,
		vaultId: String,
		operations: [[String: Any]]
	) -> StageAccountResolution {
		let touchesTx = operations.contains { op in
			guard let acct = op["account"] as? String else { return false }
			return acct == AgentKeychainGroup.transactionMarkerAccount
				|| acct.hasPrefix(AgentKeychainGroup.transactionStagePrefix)
		}

		let storedJournal: AgentSecretBytes?
		do {
			storedJournal = try keychain.readItem(
				group: AgentKeychainGroup.shared,
				service: sharedService,
				account: AgentKeychainGroup.transactionMarkerAccount,
				authContext: nil,
				nonInteractive: true
			)?.data
		} catch {
			if touchesTx {
				return .error(mapKeychainError(type: "keychain_batch", error: error))
			}
			return .allowed([])
		}

		if let storedJournal {
			switch Self.extractJournalStageAccounts(journalData: storedJournal.copiedData(), vaultId: vaultId) {
			case .success(let stages):
				return .allowed(stages)
			case .failure(let err):
				if touchesTx {
					return .error(Self.makeErrorResponse(type: "keychain_batch", code: err.code, message: err.message))
				}
				return .allowed([])
			}
		}

		// When no journal exists yet, allow stage accounts declared by a journal
		// being written in the same batch after verifying every target belongs to this vault.
		var stages: [String] = []
		for op in operations {
			guard let opKind = op["op"] as? String,
				(opKind == "add" || opKind == "update"),
				(op["account"] as? String) == AgentKeychainGroup.transactionMarkerAccount,
				let b64 = op["data"] as? String,
				let data = Data(base64Encoded: b64)
			else {
				continue
			}
			switch Self.extractJournalStageAccounts(journalData: data, vaultId: vaultId) {
			case .success(let declared):
				stages.append(contentsOf: declared)
			case .failure(let err):
				return .error(Self.makeErrorResponse(type: "keychain_batch", code: err.code, message: err.message))
			}
		}
		return .allowed(stages)
	}

	struct JournalValidationError: Error, Equatable {
		let code: String
		let message: String
	}

	static func extractJournalStageAccounts(
		journalData: Data,
		vaultId: String
	) -> Result<[String], JournalValidationError> {
		guard let obj = try? JSONSerialization.jsonObject(with: journalData) as? [String: Any],
			let ops = obj["operations"] as? [[String: Any]]
		else {
			return .failure(JournalValidationError(code: "operation_forbidden", message: "Stored transaction journal is unreadable."))
		}
		let expectedMarker = AgentKeychainGroup.sharedMarkerAccount(vaultId: vaultId)
		let b64Vault = AgentKeychainGroup.base64UrlVaultId(vaultId)
		var stages: [String] = []
		for op in ops {
			let target = (op["target_account"] as? String) ?? (op["targetAccount"] as? String) ?? ""
			let belongsToVault: Bool = {
				if target == vaultId || target == expectedMarker { return true }
				if target.hasPrefix(AgentKeychainGroup.companionRecordPrefix) {
					let rest = target.dropFirst(AgentKeychainGroup.companionRecordPrefix.count)
					let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
					return parts.count >= 2 && String(parts[1]) == b64Vault
				}
				return false
			}()
			guard belongsToVault else {
				return .failure(JournalValidationError(code: "scope_denied", message: "Open transaction journal belongs to a different vault."))
			}
			if let staged = (op["staged_account"] as? String) ?? (op["stagedAccount"] as? String), !staged.isEmpty {
				stages.append(staged)
			}
		}
		return .success(stages)
	}

	private struct ProjectedReadData {
		let payload: AgentSecretBytes
		let projected: Bool
		let tainted: [[String]]
	}

	private static func projectReadDataIfNeeded(
		account: String,
		vaultId: String,
		secret: AgentSecretBytes,
		companionValuesRaw: AgentSecretBytes? = nil,
		companionOverridesRaw: AgentSecretBytes? = nil,
		publicKeysByEnvironment: [String: Set<String>] = [:],
		sensitiveEnvs: Set<String>,
		opAllowedClasses: Set<String>
	) -> ProjectedReadData? {
		if account == vaultId, opAllowedClasses.count < 2 {
			guard let proj = AgentBlobProjector.projectValuesBlob(
				raw: secret,
				companionOverridesRaw: companionOverridesRaw,
				publicKeysByEnvironment: publicKeysByEnvironment,
				sensitiveEnvironments: sensitiveEnvs,
				allowedClasses: opAllowedClasses
			) else {
				return nil
			}
			return ProjectedReadData(payload: proj.data, projected: proj.projected, tainted: proj.crossClassTaintedKeys)
		}
		if account == AgentKeychainGroup.sharedRecordAccount(kind: "overrides", vaultId: vaultId),
			opAllowedClasses.count < 2
		{
			guard let proj = AgentBlobProjector.projectOverridesRecord(
				expectedVaultId: vaultId,
				raw: secret,
				companionValuesRaw: companionValuesRaw,
				publicKeysByEnvironment: publicKeysByEnvironment,
				sensitiveEnvironments: sensitiveEnvs,
				allowedClasses: opAllowedClasses
			) else {
				return nil
			}
			return ProjectedReadData(payload: proj.data, projected: proj.projected, tainted: proj.crossClassTaintedKeys)
		}
		return ProjectedReadData(payload: secret, projected: false, tainted: [])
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

	/// Matches every canonical shared-group account belonging to `vaultId`,
	/// including the values item, feature marker, ALL companion record kinds
	/// (and numbered parts such as local history), transaction marker, and
	/// journal-authorized stage accounts.
	static func isCanonicalVaultScopedAccount(
		_ account: String,
		vaultId: String,
		allowedStageAccounts: [String]
	) -> Bool {
		if account == vaultId
			|| account == AgentKeychainGroup.transactionMarkerAccount
			|| account == AgentKeychainGroup.sharedMarkerAccount(vaultId: vaultId)
			|| allowedStageAccounts.contains(account)
		{
			return true
		}
		if account.hasPrefix(AgentKeychainGroup.companionRecordPrefix) {
			let b64Vault = AgentKeychainGroup.base64UrlVaultId(vaultId)
			let rest = account.dropFirst(AgentKeychainGroup.companionRecordPrefix.count)
			let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
			// Canonical companion formats: `<kind>:<b64url>` or `<kind>:<b64url>:<3-hex-part>`
			guard (parts.count == 2 || parts.count == 3),
				isValidCompanionKind(parts[0]),
				String(parts[1]) == b64Vault
			else {
				return false
			}
			if parts.count == 3 {
				let part = parts[2]
				return part.count == 3 && part.utf8.allSatisfy { b in
					(b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
				}
			}
			return true
		}
		return false
	}

	private static func isValidCompanionKind(_ kind: Substring) -> Bool {
		let bytes = Array(kind.utf8)
		guard !bytes.isEmpty, bytes.count <= 32, kind != "features" else { return false }
		guard bytes[0] >= 0x61 && bytes[0] <= 0x7A else { return false }
		return bytes.dropFirst().allSatisfy { b in
			(b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D
		}
	}

	static func activeBindingIds(
		in bindingsList: [[String: Any]],
		environment: String,
		requestedBindingIds: Set<String>?
	) -> Set<String> {
		var needed = Set<String>()
		for entry in bindingsList {
			guard let envName = entry["environment"] as? String,
				envName == environment,
				let stateObj = entry["state"] as? [String: Any],
				(stateObj["status"] as? String) == "active",
				let bindingId = entry["id"] as? String
			else {
				continue
			}
			if let requestedBindingIds, !requestedBindingIds.contains(bindingId) {
				continue
			}
			needed.insert(bindingId)
		}
		return needed
	}

	struct CanonicalSessionBindings {
		let blobs: [AgentSecretBytes]
		let pgInputs: [[String: Any]]
		let httpInputs: [[String: Any]]
		let unixSocketBindings: [String: String]
	}

	struct CanonicalSessionBuildError: Error, Equatable {
		let message: String
	}

	/// Maps canonical `ProjectBindingsRecord.bindings` entries (`id`, `key`,
	/// `state: {status: "active"}`, `policy: {maxConnections, maxLifetimeSecs}`,
	/// `spec: {kind: "postgresql"|"http", ...}`) into the `OpenSessionFrameInput`
	/// arrays expected by `LPMAgentCore`. Fails closed if ANY selected active
	/// binding is missing its credential or carries an unsupported kind.
	static func buildCanonicalOpenSessionBindings(
		bindingsList: [[String: Any]],
		environment: String,
		requestedBindingIds: Set<String>?,
		credSecrets: [String: AgentSecretBytes]
	) -> Result<CanonicalSessionBindings, CanonicalSessionBuildError> {
		var blobs: [AgentSecretBytes] = []
		var pgInputs: [[String: Any]] = []
		var httpInputs: [[String: Any]] = []
		var unixSocketBindings: [String: String] = [:]

		for entry in bindingsList {
			guard let envName = entry["environment"] as? String,
				envName == environment,
				let stateObj = entry["state"] as? [String: Any],
				(stateObj["status"] as? String) == "active",
				let bindingId = entry["id"] as? String
			else {
				continue
			}
			if let requestedBindingIds, !requestedBindingIds.contains(bindingId) {
				continue
			}
			guard let envKey = entry["key"] as? String,
				var spec = entry["spec"] as? [String: Any],
				let kind = spec.removeValue(forKey: "kind") as? String
			else {
				return .failure(CanonicalSessionBuildError(message: "Active broker binding \(bindingId) is malformed."))
			}
			guard let secret = credSecrets[bindingId] else {
				return .failure(CanonicalSessionBuildError(message: "Broker credential for active binding \(bindingId) is missing."))
			}
			guard kind == "postgresql" || kind == "http" else {
				return .failure(CanonicalSessionBuildError(message: "Active broker binding \(bindingId) has unsupported kind \(kind)."))
			}

			blobs.append(secret)
			let blobIdx = blobs.count
			let policy = entry["policy"] as? [String: Any]

			if kind == "postgresql" {
				if let socketPath = spec["unixSocketPath"] as? String, !socketPath.isEmpty {
					unixSocketBindings[bindingId] = socketPath
				}
				var item: [String: Any] = [
					"bindingId": bindingId,
					"envKey": envKey,
					"binding": spec,
					"passwordBlob": blobIdx,
				]
				if let maxConn = policy?["maxConnections"] { item["maxConnections"] = maxConn }
				if let lifetime = policy?["maxLifetimeSecs"] { item["lifetimeSecs"] = lifetime }
				pgInputs.append(item)
			} else {
				var item: [String: Any] = [
					"bindingId": bindingId,
					"envKey": envKey,
					"binding": spec,
					"secretBlob": blobIdx,
				]
				if let lifetime = policy?["maxLifetimeSecs"] { item["lifetimeSecs"] = lifetime }
				httpInputs.append(item)
			}
		}

		return .success(CanonicalSessionBindings(
			blobs: blobs,
			pgInputs: pgInputs,
			httpInputs: httpInputs,
			unixSocketBindings: unixSocketBindings
		))
	}

	static func decodeBrokerCredentialsMap(
		_ raw: AgentSecretBytes,
		expectedVaultId: String? = nil,
		onlyBindingIds: Set<String>? = nil
	) -> [String: AgentSecretBytes]? {
		var data = raw.copiedData()
		defer { Self.wipeData(&data) }
		guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			return nil
		}
		if let expectedVaultId, let recordVaultId = obj["vaultId"] as? String, recordVaultId != expectedVaultId {
			return nil
		}
		let map = (obj["credentials"] as? [String: String]) ?? (obj as? [String: String])
		guard let map else { return nil }
		var result: [String: AgentSecretBytes] = [:]
		for (bindingId, b64) in map {
			if let onlyBindingIds, !onlyBindingIds.contains(bindingId) {
				continue
			}
			guard var bytes = Data(base64Encoded: b64) else { return nil }
			defer { Self.wipeData(&bytes) }
			result[bindingId] = AgentSecretBytes(copying: bytes)
		}
		return result
	}

	private static func wipeData(_ data: inout Data) {
		guard !data.isEmpty else { return }
		data.resetBytes(in: 0..<data.count)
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
					let envBlobMap = pg["standinEnvBlobs"] as? [String: Int]
				else {
					return nil
				}
				var tokData = tokBlob.copiedData()
				defer { Self.wipeData(&tokData) }
				guard let token = String(data: tokData, encoding: .utf8) else { return nil }
				var envMap: [String: String] = [:]
				for (k, idx) in envBlobMap {
					guard let blob = decoded.blob(at: idx) else { return nil }
					var valData = blob.copiedData()
					defer { Self.wipeData(&valData) }
					guard let val = String(data: valData, encoding: .utf8) else { return nil }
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
				let tokBlob = decoded.blob(at: tokIdx)
			else {
				return nil
			}
			var urlData = urlBlob.copiedData()
			var tokData = tokBlob.copiedData()
			defer {
				Self.wipeData(&urlData)
				Self.wipeData(&tokData)
			}
			guard let proxyUrl = String(data: urlData, encoding: .utf8),
				let proxyToken = String(data: tokData, encoding: .utf8)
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
		identity: AgentPeerIdentity,
		nowMs: UInt64
	) -> AgentSecretBytes? {
		var req: [String: Any] = [
			"home": homeObj,
			"vaultId": vaultId,
			"desktopSessionId": identity.desktopSessionId,
			"environmentClass": envClass,
			"appLabel": identity.appLabel,
			"generation": generation,
			"windowId": windowId,
			"account": account,
			"mdatFingerprint": mdat,
		]
		if let q = identity.agentQualifier { req["agentQualifier"] = q }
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
		identity: AgentPeerIdentity,
		nowMs: UInt64
	) {
		var req: [String: Any] = [
			"home": homeObj,
			"vaultId": vaultId,
			"desktopSessionId": identity.desktopSessionId,
			"environmentClass": envClass,
			"appLabel": identity.appLabel,
			"generation": generation,
			"windowId": windowId,
			"account": account,
			"mdatFingerprint": mdat,
			"payloadBlob": 1,
		]
		if let q = identity.agentQualifier { req["agentQualifier"] = q }
		guard let json = try? JSONSerialization.data(withJSONObject: req) else { return }
		let frame = AgentLPMFFrame.encode(json: json, blobs: [payload])
		if (try? core.windowCopyPut(frame: frame, nowMs: nowMs)) != nil {
			markCoreStateMutated()
		}
	}

	private func tryLockedCacheGet(
		homeObj: [String: Any],
		vaultId: String,
		envClass: String,
		generation: UInt64,
		account: String,
		windowId: String?,
		identity: AgentPeerIdentity,
		nowMs: UInt64
	) -> AgentSecretBytes? {
		var req: [String: Any] = [
			"home": homeObj,
			"vaultId": vaultId,
			"desktopSessionId": identity.desktopSessionId,
			"environmentClass": envClass,
			"appLabel": identity.appLabel,
			"generation": generation,
			"account": account,
		]
		if let q = identity.agentQualifier { req["agentQualifier"] = q }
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
		identity: AgentPeerIdentity,
		nowMs: UInt64
	) {
		var req: [String: Any] = [
			"home": homeObj,
			"vaultId": vaultId,
			"desktopSessionId": identity.desktopSessionId,
			"environmentClass": envClass,
			"appLabel": identity.appLabel,
			"generation": generation,
			"account": account,
			"approvalMode": approvalMode,
			"payloadBlob": 1,
		]
		if let q = identity.agentQualifier { req["agentQualifier"] = q }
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
			if (try? core.recordReplay(json: data, nowMs: nowMs)) != nil {
				markCoreStateMutated(extendCoreTickByMs: Self.replayTickWindowMs)
			}
		}
	}

	private func mapKeychainError(type: String, error: AgentKeychainError) -> [String: Any] {
		switch error {
		case .macLocked:
			return Self.makeErrorResponse(type: type, code: "mac_locked", message: "Your Mac is locked; unlock it to continue.")
		case .authFailed:
			return Self.makeErrorResponse(type: type, code: "approval_declined", message: "Env access approval was declined.")
		case .accessDenied:
			return Self.makeErrorResponse(type: type, code: "scope_denied", message: "Keychain access group entitlement denied.")
		case .itemNotFound:
			return Self.makeErrorResponse(type: type, code: "credential_held", message: "Requested Keychain item does not exist.")
		case .osStatus(let status):
			return Self.makeErrorResponse(type: type, code: "approval_unavailable", message: "Keychain error (OSStatus \(status)).")
		case .invalidPayload(let detail):
			return Self.makeErrorResponse(type: type, code: "helper_incompatible", message: detail)
		}
	}

	static func makeErrorResponse(type: String, code: String, message: String) -> [String: Any] {
		var dict: [String: Any] = [
			"type": type,
			"ok": false,
			"error": [
				"code": code,
				"message": message,
			],
		]
		switch type {
		case "keychain_batch":
			dict["results"] = []
		case "close_session":
			dict["existed"] = false
		case "session_status":
			dict["active"] = false
		case "cancel_session_queries":
			dict["cancelledConnections"] = 0
		case "session_log":
			dict["entries"] = []
		case "inspect_bindings":
			dict["bindings"] = []
		default:
			break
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
}
