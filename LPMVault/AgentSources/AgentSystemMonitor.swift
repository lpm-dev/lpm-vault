import CoreGraphics
import Darwin
import Dispatch
import Foundation
import IOKit
import IOKit.pwr_mgt

enum AgentSystemLifecycleEvent: String, Sendable {
	case screenLocked = "screen_locked"
	case screenUnlocked = "screen_unlocked"
	case systemWillSleep = "system_will_sleep"
	case systemDidWake = "system_did_wake"
	case fastUserSwitchedOut = "fast_user_switched_out"
	case sessionLoggingOut = "session_logging_out"
}

/// Observes screen lock/unlock, sleep/wake, Fast User Switching, and logout
/// using IOKit and DistributedNotificationCenter without linking AppKit.
final class AgentSystemMonitor: @unchecked Sendable {
	private let onEvent: @Sendable (AgentSystemLifecycleEvent) -> Void
	private let queue = DispatchQueue(label: "dev.lpm.vault.agent.system-monitor", qos: .utility)
	private var rootPort: io_connect_t = 0
	private var notifyPortRef: IONotificationPortRef?
	private var notifierObject: io_object_t = 0
	private var distributedObservers: [NSObjectProtocol] = []
	private var termSource: DispatchSourceSignal?

	private let lock = NSLock()
	private var started = false
	private var stopped = false

	init(onEvent: @escaping @Sendable (AgentSystemLifecycleEvent) -> Void) {
		self.onEvent = onEvent
	}

	deinit {
		stop()
	}

	func start() {
		let shouldStart = lock.withLock { () -> Bool in
			guard !started && !stopped else { return false }
			started = true
			return true
		}
		guard shouldStart else { return }
		queue.sync {
			registerPowerNotifications()
			registerScreenAndSessionNotifications()
			registerTerminationSignal()
			seedInitialScreenLockState()
		}
	}

	private func seedInitialScreenLockState() {
		guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
			let locked = session["CGSSessionScreenIsLocked"] as? Bool,
			locked
		else {
			return
		}
		onEvent(.screenLocked)
	}

	func stop() {
		let shouldStop = lock.withLock { () -> Bool in
			guard !stopped else { return false }
			stopped = true
			return true
		}
		guard shouldStop else { return }
		queue.sync {
			let center = DistributedNotificationCenter.default()
			for observer in distributedObservers {
				center.removeObserver(observer)
			}
			distributedObservers.removeAll()

			if notifierObject != 0 {
				IODeregisterForSystemPower(&notifierObject)
				notifierObject = 0
			}
			if let notifyPortRef {
				IONotificationPortDestroy(notifyPortRef)
				self.notifyPortRef = nil
			}
			if rootPort != 0 {
				IOServiceClose(rootPort)
				rootPort = 0
			}
			termSource?.cancel()
			termSource = nil
		}
	}

	private func registerPowerNotifications() {
		let refcon = Unmanaged.passUnretained(self).toOpaque()
		var portRef: IONotificationPortRef?
		var notifier: io_object_t = 0
		let root = IORegisterForSystemPower(refcon, &portRef, agentPowerCallback, &notifier)
		guard root != 0, let portRef else { return }
		self.rootPort = root
		self.notifyPortRef = portRef
		self.notifierObject = notifier
		IONotificationPortSetDispatchQueue(portRef, queue)
	}

	private func registerScreenAndSessionNotifications() {
		let center = DistributedNotificationCenter.default()
		let mapping: [(NSNotification.Name, AgentSystemLifecycleEvent)] = [
			(NSNotification.Name("com.apple.screenIsLocked"), .screenLocked),
			(NSNotification.Name("com.apple.screenIsUnlocked"), .screenUnlocked),
			(NSNotification.Name("com.apple.sessionDidResignActive"), .fastUserSwitchedOut),
		]
		for (name, event) in mapping {
			let token = center.addObserver(forName: name, object: nil, queue: nil) { [onEvent] _ in
				onEvent(event)
			}
			distributedObservers.append(token)
		}
	}

	private func registerTerminationSignal() {
		Darwin.signal(SIGTERM, SIG_IGN)
		let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
		source.setEventHandler { [onEvent] in
			onEvent(.sessionLoggingOut)
		}
		termSource = source
		source.resume()
	}

	fileprivate func handlePowerMessage(messageType: UInt32, messageArgument: UnsafeMutableRawPointer?) {
		let kIOMessageCanSystemSleepValue: UInt32 = 0xE000_0270
		let kIOMessageSystemWillSleepValue: UInt32 = 0xE000_0280
		let kIOMessageSystemHasPoweredOnValue: UInt32 = 0xE000_0300

		switch messageType {
		case kIOMessageCanSystemSleepValue:
			if rootPort != 0 {
				IOAllowPowerChange(rootPort, Int(bitPattern: messageArgument))
			}
		case kIOMessageSystemWillSleepValue:
			onEvent(.systemWillSleep)
			if rootPort != 0 {
				IOAllowPowerChange(rootPort, Int(bitPattern: messageArgument))
			}
		case kIOMessageSystemHasPoweredOnValue:
			onEvent(.systemDidWake)
		default:
			break
		}
	}
}

private func agentPowerCallback(
	refcon: UnsafeMutableRawPointer?,
	service: io_service_t,
	messageType: UInt32,
	messageArgument: UnsafeMutableRawPointer?
) {
	guard let refcon else { return }
	let monitor = Unmanaged<AgentSystemMonitor>.fromOpaque(refcon).takeUnretainedValue()
	monitor.handlePowerMessage(messageType: messageType, messageArgument: messageArgument)
}
