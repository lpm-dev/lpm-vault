import Darwin
import Foundation
import Security
import XPC

enum AgentPeerRequirements {
	static let teamID = "823S8YKMRW"
	static let cliBundleID = "dev.lpm.cli"
	static let vaultBundleID = "dev.lpm.vault"
	static let agentBundleID = "dev.lpm.vault.agent"
	static let relayBundleID = "dev.lpm.vault.relay"

	static let cliMachService = "dev.lpm.vault.agent"
	static let manageMachService = "dev.lpm.vault.agent.manage"
	static let relayXPCService = "dev.lpm.vault.relay"

	static let protocolVersion: UInt16 = 1
	static let minSupportedCliProtocol: UInt16 = 1
	static let minSupportedCliSemver = SemanticVersion(major: 0, minor: 91, patch: 0)

	#if DEBUG
		static let cliRequirement =
			"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"823S8YKMRW\" and identifier \"dev.lpm.cli\""
		static let vaultRequirement =
			"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"823S8YKMRW\" and identifier \"dev.lpm.vault\""
		static let relayRequirement =
			"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"823S8YKMRW\" and identifier \"dev.lpm.vault.relay\""
	#else
		static let cliRequirement =
			"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"823S8YKMRW\" and identifier \"dev.lpm.cli\" and notarized"
		static let vaultRequirement =
			"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"823S8YKMRW\" and identifier \"dev.lpm.vault\" and notarized"
		static let relayRequirement =
			"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"823S8YKMRW\" and identifier \"dev.lpm.vault.relay\" and notarized"
	#endif
}

struct SemanticVersion: Comparable, Equatable, Sendable {
	let major: Int
	let minor: Int
	let patch: Int

	init(major: Int, minor: Int, patch: Int) {
		self.major = major
		self.minor = minor
		self.patch = patch
	}

	init?(parsing raw: String) {
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		let core = trimmed.split(separator: "-", maxSplits: 1).first.map(String.init) ?? trimmed
		let parts = core.split(separator: ".")
		guard parts.count >= 2, parts.count <= 3 else { return nil }
		guard let major = Int(parts[0]), let minor = Int(parts[1]), major >= 0, minor >= 0 else {
			return nil
		}
		let patch: Int
		if parts.count == 3 {
			guard let parsed = Int(parts[2]), parsed >= 0 else { return nil }
			patch = parsed
		} else {
			patch = 0
		}
		self.major = major
		self.minor = minor
		self.patch = patch
	}

	static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
		if lhs.major != rhs.major { return lhs.major < rhs.major }
		if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
		return lhs.patch < rhs.patch
	}
}

struct AgentPeerIdentity: Equatable, Sendable {
	let pid: pid_t
	let auditSessionId: au_asid_t
	let desktopSessionId: String
	let isGraphicalDesktopSession: Bool
	let signedClientVersion: String?
	let appLabel: String
	let agentQualifier: String?
}

enum AgentPeerInspector {
	private typealias GetAuditTokenFn = @convention(c) (xpc_connection_t, UnsafeMutablePointer<audit_token_t>) -> Void

	private static let getAuditTokenFn: GetAuditTokenFn? = {
		guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "xpc_connection_get_audit_token") else {
			return nil
		}
		return unsafeBitCast(sym, to: GetAuditTokenFn.self)
	}()

	static func inspect(connection: xpc_connection_t) -> AgentPeerIdentity {
		let pid = xpc_connection_get_pid(connection)
		var auditToken = audit_token_t()
		var hasAuditToken = false
		if let fn = getAuditTokenFn {
			fn(connection, &auditToken)
			hasAuditToken = true
		}

		let asid: au_asid_t = xpc_connection_get_asid(connection)

		let graphical = isGraphicalSession(asid: asid)
		let signedVersion = hasAuditToken ? signedShortVersion(auditToken: auditToken) : nil
		let (appLabel, qualifier) = resolveAppAndAgentLabels(startingAt: pid)
		let uid = getuid()
		let desktopSessionId = "\(uid)-\(asid)"

		return AgentPeerIdentity(
			pid: pid,
			auditSessionId: asid,
			desktopSessionId: desktopSessionId,
			isGraphicalDesktopSession: graphical,
			signedClientVersion: signedVersion,
			appLabel: appLabel,
			agentQualifier: qualifier
		)
	}

	static func isGraphicalSession(asid: au_asid_t) -> Bool {
		guard asid > 0 else { return false }
		var sessionId = SecuritySessionId(asid)
		var attrs = SessionAttributeBits()
		let status = SessionGetInfo(sessionId, &sessionId, &attrs)
		guard status == errSessionSuccess else { return false }
		let hasGraphic = attrs.contains(.sessionHasGraphicAccess)
		let isRemote = attrs.contains(.sessionIsRemote)
		return hasGraphic && !isRemote
	}

	static func signedShortVersion(auditToken: audit_token_t) -> String? {
		var token = auditToken
		let tokenData = withUnsafeBytes(of: &token) { Data($0) }
		let attributes: [CFString: Any] = [kSecGuestAttributeAudit: tokenData]
		var secCode: SecCode?
		guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &secCode) == errSecSuccess,
			let secCode,
			SecCodeCheckValidity(secCode, [], nil) == errSecSuccess
		else {
			return nil
		}
		var staticCode: SecStaticCode?
		guard SecCodeCopyStaticCode(secCode, [], &staticCode) == errSecSuccess,
			let staticCode
		else {
			return nil
		}
		var infoRef: CFDictionary?
		let flags = SecCSFlags()
		guard SecCodeCopySigningInformation(staticCode, flags, &infoRef) == errSecSuccess,
			let info = infoRef as? [String: Any],
			let plist = info[kSecCodeInfoPList as String] as? [String: Any]
		else {
			return nil
		}
		if let shortVersion = plist["CFBundleShortVersionString"] as? String, !shortVersion.isEmpty {
			return shortVersion
		}
		if let bundleVersion = plist["CFBundleVersion"] as? String, !bundleVersion.isEmpty {
			return bundleVersion
		}
		return nil
	}

	static func validateCliVersion(
		claimedVersion: String,
		signedVersion: String?
	) -> (ok: Bool, detail: String?) {
		if let signedVersion {
			guard let parsedSigned = SemanticVersion(parsing: signedVersion) else {
				return (false, "Signed LPM CLI version '\(signedVersion)' is invalid; update with `lpm self-update`.")
			}
			if parsedSigned < AgentPeerRequirements.minSupportedCliSemver {
				return (
					false,
					"Signed LPM CLI version \(signedVersion) is older than required \(AgentPeerRequirements.minSupportedCliSemver.major).\(AgentPeerRequirements.minSupportedCliSemver.minor).\(AgentPeerRequirements.minSupportedCliSemver.patch); update with `lpm self-update`."
				)
			}
			if let parsedClaimed = SemanticVersion(parsing: claimedVersion), parsedClaimed != parsedSigned {
				return (
					false,
					"LPM CLI hello version \(claimedVersion) does not match signed Info.plist version \(signedVersion)."
				)
			}
		} else {
			#if !DEBUG
				return (false, "Unable to read signed version from LPM CLI Info.plist.")
			#endif
		}
		return (true, nil)
	}

	/// Walks the process ancestry using `libproc` (no AppKit) to determine a
	/// human-readable desktop app label and optional AI agent qualifier.
	static func resolveAppAndAgentLabels(startingAt pid: pid_t) -> (appLabel: String, agentQualifier: String?) {
		var current = pid
		var visited = Set<pid_t>()
		var detectedApp: String?
		var detectedAgent: String?
		var stableFallback: String?

		for _ in 0..<24 {
			guard current > 1, visited.insert(current).inserted else { break }
			let path = executablePath(for: current)
			if let path {
				let name = URL(fileURLWithPath: path).lastPathComponent
				if detectedAgent == nil, let agent = classifyAgentQualifier(path: path, name: name) {
					detectedAgent = agent
				}
				if let appBundle = enclosingAppDisplayName(forExecutablePath: path) {
					detectedApp = appBundle
					break
				}
				if stableFallback == nil, !isGenericShellOrWrapper(name) {
					stableFallback = sanitizeLabel(name)
				}
			}
			guard let parent = parentPid(of: current), parent > 1 else { break }
			current = parent
		}

		let appLabel = detectedApp ?? stableFallback ?? "Process (pid \(pid))"
		return (appLabel, detectedAgent)
	}

	private static func executablePath(for pid: pid_t) -> String? {
		var buffer = [CChar](repeating: 0, count: 4096)
		let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
		guard count > 0 else { return nil }
		return buffer.withUnsafeBufferPointer { ptr in
			guard let base = ptr.baseAddress else { return nil }
			return String(cString: base)
		}
	}

	private static func parentPid(of pid: pid_t) -> pid_t? {
		// Use sysctl(KERN_PROC_PID) rather than proc_pidinfo so root-owned
		// intermediaries like /usr/bin/login remain traversable.
		var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
		var kp = kinfo_proc()
		var size = MemoryLayout<kinfo_proc>.stride
		let rc = mib.withUnsafeMutableBufferPointer { buf in
			sysctl(buf.baseAddress, UInt32(buf.count), &kp, &size, nil, 0)
		}
		guard rc == 0, size >= MemoryLayout<kinfo_proc>.stride else { return nil }
		return kp.kp_eproc.e_ppid
	}

	private static func enclosingAppDisplayName(forExecutablePath path: String) -> String? {
		let components = URL(fileURLWithPath: path).pathComponents
		guard let appIndex = components.firstIndex(where: { $0.hasSuffix(".app") }) else {
			return nil
		}
		let appURL = URL(fileURLWithPath: NSString.path(withComponents: Array(components[...appIndex])))
		let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
		if let data = readBoundedRegularFile(at: infoURL.path, maxBytes: 1_048_576),
			let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
		{
			if let display = plist["CFBundleDisplayName"] as? String, !display.isEmpty {
				return sanitizeLabel(display)
			}
			if let name = plist["CFBundleName"] as? String, !name.isEmpty {
				return sanitizeLabel(name)
			}
		}
		let raw = components[appIndex]
		return sanitizeLabel(String(raw.dropLast(4)))
	}

	private static func readBoundedRegularFile(at path: String, maxBytes: Int) -> Data? {
		let fd = path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) }
		guard fd >= 0 else { return nil }
		defer { _ = Darwin.close(fd) }
		var st = stat()
		guard Darwin.fstat(fd, &st) == 0,
			(st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
			st.st_size > 0,
			st.st_size <= off_t(maxBytes)
		else {
			return nil
		}
		var data = Data()
		data.reserveCapacity(Int(st.st_size))
		var chunk = [UInt8](repeating: 0, count: 16_384)
		while data.count <= maxBytes {
			let n = chunk.withUnsafeMutableBytes { buf in
				Darwin.read(fd, buf.baseAddress, buf.count)
			}
			if n == 0 { break }
			if n < 0 {
				if errno == EINTR { continue }
				return nil
			}
			if data.count + n > maxBytes { return nil }
			data.append(chunk, count: n)
		}
		return data
	}

	private static func classifyAgentQualifier(path: String, name: String) -> String? {
		let lowerPath = path.lowercased()
		let lowerName = name.lowercased()
		if lowerName == "claude" || lowerPath.contains("/claude-code/") || lowerPath.contains("/@anthropic-ai/claude-code") {
			return "Claude Code"
		}
		if lowerName == "codex" || lowerPath.contains("/@openai/codex") {
			return "Codex"
		}
		if lowerName == "opencode" {
			return "OpenCode"
		}
		if lowerName == "aider" {
			return "Aider"
		}
		return nil
	}

	private static func isGenericShellOrWrapper(_ name: String) -> Bool {
		let lower = name.lowercased()
		return ["sh", "bash", "zsh", "fish", "dash", "env", "lpm", "node", "python", "python3", "tmux", "screen"].contains(lower)
	}

	static func sanitizeLabel(_ raw: String) -> String {
		let filtered = raw.unicodeScalars.filter { scalar in
			let v = scalar.value
			if v < 0x20 || v == 0x7F { return false }
			if v == 0x00AD || v == 0x061C || v == 0xFEFF { return false }
			if (0x200B...0x200F).contains(v) || (0x2028...0x202E).contains(v) { return false }
			if (0x2060...0x2069).contains(v) || (0xE0000...0xE007F).contains(v) { return false }
			return true
		}
		let result = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
		return result.isEmpty ? "Unknown App" : String(result.prefix(128))
	}
}
