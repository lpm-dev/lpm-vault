import Foundation
import LPMEnv

/// The bundled engine is the authority for declarations in every native path.
enum RustSchemaEngine {
	// The handle is immutable after initialization. Rust verification only reads it;
	// release runs after the last Swift owner completes all verification calls.
	final class Snapshot: @unchecked Sendable {
		private let owned: OwnedResult
		fileprivate init(owned: OwnedResult) { self.owned = owned }

		func verify() throws(ProjectEnvSchemaFile.FileError) {
			guard lpm_env_verify(owned.result.snapshot) == 0 else { throw .changed }
		}
	}

	struct Origin: Equatable, Sendable {
		let source: String
		let pointer: String
	}

	/// Why the engine rejected a schema: a stable code and, when the engine
	/// knows it, the declaring file and JSON pointer. Never contains values.
	struct Diagnostic: Equatable, Sendable {
		let code: String
		let source: String?
		let pointer: String?
		let message: String?
	}

	struct Dependency: Equatable, Sendable {
		let path: String
		let digest: Data
		let bytes: Int
	}

	/// The inherited rules one of lpm.json's key overrides replaces, in summary.
	struct ReplacedRules: Equatable, Sendable {
		/// More than one when the override settles a conflict between imports.
		let count: Int
		/// The file the first one comes from: what lpm.json's imports resolve,
		/// which is an import's own override when one sits between.
		let source: String
		/// Whether every one marks the key public.
		let client: Bool
		/// The file the first one that marks the key secret comes from; nil when none does.
		let secret: String?
	}

	/// The inherited groups one of lpm.json's group overrides replaces, in summary.
	struct ReplacedGroups: Equatable, Sendable {
		/// More than one when the override settles a conflict between imports.
		let count: Int
		/// The file the first one comes from, as for `ReplacedRules`.
		let source: String
	}

	/// What the engine says about a resolved schema, apart from the snapshot it retains.
	struct Resolved: Equatable, Sendable {
		let effective: LPMConfigJSON
		let origins: [String: Origin]
		let groupOrigins: [String: Origin]
		/// Where an overridden key was declared before the override replaced it.
		let declaringOrigins: [String: Origin]
		/// The file that declared an overridden group before the override replaced it.
		let groupDeclaringSources: [String: String]
		/// The file each client prefix is listed in: the first schema to list it,
		/// so a prefix lpm.json shares with an import names the import.
		let clientPrefixSources: [String: String]
		/// What each of lpm.json's key overrides replaces.
		let replacedRules: [String: ReplacedRules]
		/// What each of lpm.json's group overrides replaces.
		let replacedGroups: [String: ReplacedGroups]
		let dependencies: [Dependency]
	}

	@dynamicMemberLookup
	struct Resolution: Sendable {
		let resolved: Resolved
		let snapshot: Snapshot
		subscript<Value>(dynamicMember path: KeyPath<Resolved, Value>) -> Value { resolved[keyPath: path] }
		func verify() throws(ProjectEnvSchemaFile.FileError) { try snapshot.verify() }
	}

	fileprivate final class OwnedResult {
		var result: LPMEnvResult
		init(_ result: LPMEnvResult) { self.result = result }
		deinit { lpm_env_release(result) }

		func decode() throws(ProjectEnvSchemaFile.FileError) -> LPMConfigJSON {
			defer { lpm_env_clear_output(&result) }
			guard result.status == 0 else {
				throw result.status == 4 ? .tooLarge : .invalidSchema
			}
			guard result.length > 0, result.length <= RustSchemaEngine.maximumOutputBytes, let data = result.data else { throw .invalidSchema }
			do { return try LPMConfigJSON(parsing: Data(bytesNoCopy: data, count: result.length, deallocator: .none), rejectDuplicateKeys: true) }
			catch { throw .invalidSchema }
		}

		/// The diagnostic of a rejected schema; nil for any other outcome.
		func diagnostic() -> Diagnostic? {
			defer { lpm_env_clear_output(&result) }
			guard result.status == 1, result.length > 0, result.length <= 64 * 1024, let data = result.data,
				let output = try? LPMConfigJSON(parsing: Data(bytesNoCopy: data, count: result.length, deallocator: .none)),
				case .string(let code)? = output["code"]
			else { return nil }
			func text(_ field: String) -> String? {
				if case .string(let value)? = output[field], !value.isEmpty { value } else { nil }
			}
			return Diagnostic(code: code, source: text("source"), pointer: text("pointer"), message: text("message"))
		}
	}

	static func validate(_ schema: LPMConfigJSON) throws(ProjectEnvSchemaFile.FileError) -> LPMConfigJSON {
		let schema = schema == .null ? .object([]) : schema
		guard EnvEngineABI.matches, case .object = schema else { throw .invalidSchema }
		let input: Data
		do { input = try schema.compactData(maximumBytes: 2 * 1024 * 1024) } catch { throw .tooLarge }
		let owned = input.withUnsafeBytes { bytes in
			OwnedResult(lpm_env_validate(bytes.bindMemory(to: UInt8.self).baseAddress, input.count))
		}
		return try owned.decode()
	}

	static func resolve(_ schema: LPMConfigJSON, inFolder folder: String) throws(ProjectEnvSchemaFile.FileError) -> Resolution {
		try resolved(try resolution(of: schema, inFolder: folder))
	}

	/// `resolve`, or why the engine rejects `schema`, from one resolution.
	static func resolveOrDiagnose(_ schema: LPMConfigJSON, inFolder folder: String) throws(ProjectEnvSchemaFile.FileError) -> Result<Resolution, RejectedSchema> {
		let owned = try resolution(of: schema, inFolder: folder)
		guard owned.result.status != 1 else { return .failure(RejectedSchema(diagnostic: owned.diagnostic())) }
		return .success(try resolved(owned))
	}

	/// The engine rejected a schema; the diagnostic is nil when it gave none.
	struct RejectedSchema: Error, Sendable {
		let diagnostic: Diagnostic?
	}

	private static func resolved(_ owned: OwnedResult) throws(ProjectEnvSchemaFile.FileError) -> Resolution {
		let output = try owned.decode()
		guard owned.result.snapshot != nil else { throw .invalidSchema }
		return Resolution(resolved: try resolved(from: output), snapshot: Snapshot(owned: owned))
	}

	/// The engine's output budget, with the allowance on top of it that a
	/// resolution's provenance has, which the engine bounds.
	static let maximumOutputBytes = (8 + 2) * 1024 * 1024

	/// The engine's resolve output, checked field by field: provenance has to
	/// name what the effective schema declares, so a malformed output is
	/// rejected rather than shown.
	static func resolved(from output: LPMConfigJSON) throws(ProjectEnvSchemaFile.FileError) -> Resolved {
		guard output["abiVersion"] == EnvEngineABI.answerVersion, let effective = output["effective"],
			case .array(let rawDependencies)? = output["dependencies"], case .object(let rawReplaced)? = output["replacedVars"],
			case .object(let rawReplacedGroups)? = output["replacedGroups"], case .array(let rawSources)? = output["sources"]
		else { throw .invalidSchema }
		func origin(_ value: LPMConfigJSON?) throws(ProjectEnvSchemaFile.FileError) -> Origin {
			guard case .string(let source)? = value?["source"], case .string(let pointer)? = value?["pointer"] else { throw .invalidSchema }
			return Origin(source: source, pointer: pointer)
		}
		func origins(_ field: String) throws(ProjectEnvSchemaFile.FileError) -> [String: Origin] {
			guard case .object(let members)? = output[field] else { throw .invalidSchema }
			var origins = Dictionary<String, Origin>(minimumCapacity: members.count)
			for member in members { origins[member.key] = try origin(member.value) }
			return origins
		}
		// Provenance names each file once in `sources`, and by its index elsewhere.
		var sources: [String] = []
		sources.reserveCapacity(rawSources.count)
		for value in rawSources {
			guard case .string(let source) = value else { throw .invalidSchema }
			sources.append(source)
		}
		func source(_ value: LPMConfigJSON?) throws(ProjectEnvSchemaFile.FileError) -> String {
			guard case .number(let raw)? = value, let index = Int(raw), sources.indices.contains(index) else { throw .invalidSchema }
			return sources[index]
		}
		func sourcesByName(_ field: String) throws(ProjectEnvSchemaFile.FileError) -> [String: String] {
			guard case .object(let members)? = output[field] else { throw .invalidSchema }
			var named = Dictionary<String, String>(minimumCapacity: members.count)
			for member in members { named[member.key] = try source(member.value) }
			return named
		}
		let keyOrigins = try origins("origins")
		let groupOrigins = try origins("groupOrigins")
		let groupDeclaringSources = try sourcesByName("groupDeclaringOrigins")
		let clientPrefixSources = try sourcesByName("clientPrefixOrigins")
		guard groupDeclaringSources.keys.allSatisfy({ groupOrigins[$0] != nil }) else { throw .invalidSchema }
		var prefixes: Set<String> = []
		if case .array(let values)? = effective["clientPrefixes"] {
			for value in values {
				guard case .string(let prefix) = value else { throw .invalidSchema }
				prefixes.insert(prefix)
			}
		}
		guard Set(clientPrefixSources.keys) == prefixes else { throw .invalidSchema }
		var replacedRules = Dictionary<String, ReplacedRules>(minimumCapacity: rawReplaced.count)
		for member in rawReplaced {
			// Only lpm.json's own overrides replace anything it shows.
			guard let override = keyOrigins[member.key], override.source == "lpm.json", override.pointer.hasPrefix("/envSchema/overrides/"),
				case .number(let rawCount)? = member.value["count"], let count = Int(rawCount), count >= 1,
				case .bool(let client)? = member.value["client"]
			else { throw .invalidSchema }
			let secret: String? = if let value = member.value["secret"] { try source(value) } else { nil }
			replacedRules[member.key] = ReplacedRules(count: count, source: try source(member.value["origin"]), client: client, secret: secret)
		}
		var replacedGroups = Dictionary<String, ReplacedGroups>(minimumCapacity: rawReplacedGroups.count)
		for member in rawReplacedGroups {
			guard let override = groupOrigins[member.key], override.source == "lpm.json", override.pointer.hasPrefix("/envSchema/groupOverrides/"),
				case .number(let rawCount)? = member.value["count"], let count = Int(rawCount), count >= 1
			else { throw .invalidSchema }
			replacedGroups[member.key] = ReplacedGroups(count: count, source: try source(member.value["origin"]))
		}
		var dependencies: [Dependency] = []
		dependencies.reserveCapacity(rawDependencies.count)
		for dependency in rawDependencies {
			guard case .string(let path)? = dependency["path"] else { throw .invalidSchema }
			guard case .number(let count)? = dependency["bytes"], let bytes = Int(count), bytes >= 0 else { throw .invalidSchema }
			let digest = try byteArray(dependency["digest"])
			guard digest.count == 32 else { throw .invalidSchema }
			dependencies.append(Dependency(path: path, digest: digest, bytes: bytes))
		}
		return Resolved(effective: effective, origins: keyOrigins, groupOrigins: groupOrigins, declaringOrigins: try origins("declaringOrigins"),
			groupDeclaringSources: groupDeclaringSources, clientPrefixSources: clientPrefixSources, replacedRules: replacedRules,
			replacedGroups: replacedGroups, dependencies: dependencies)
	}

	/// The engine's evaluation of stored values against a flat schema, such as
	/// a resolution's `effective` schema; nil when it rejects either input.
	static func check(schema: Data, values: Data) -> LPMConfigJSON? {
		guard EnvEngineABI.matches, !schema.isEmpty, !values.isEmpty else { return nil }
		let owned = schema.withUnsafeBytes { schema in
			values.withUnsafeBytes { values in
				OwnedResult(lpm_env_check(
					schema.bindMemory(to: UInt8.self).baseAddress, schema.count,
					values.bindMemory(to: UInt8.self).baseAddress, values.count
				))
			}
		}
		guard let output = try? owned.decode(), output["abiVersion"] == EnvEngineABI.answerVersion else { return nil }
		return output
	}

	struct WriteEdit: Equatable, Sendable {
		let key: String
		let value: String?

		static func set(_ key: String, _ value: String) -> Self { Self(key: key, value: value) }
		static func remove(_ key: String) -> Self { Self(key: key, value: nil) }
	}

	struct WritePreviewProblem: Equatable, Sendable {
		let key: String
		let code: String
		let message: String
		let format: String?
		let constraint: String?
		let group: String?
		let mode: String?
		let personalOverride: Bool

		/// Short, key-free phrasing for inline field diagnostics matching `VaultValueCheckPresentation`.
		var inlineReason: String {
			switch code {
			case "env.required":
				"Required"
			case "env.empty":
				"Empty values aren’t allowed"
			case "env.unusable_value":
				"Contains a character a process can’t receive"
			case "env.invalid_format":
				switch format {
				case "url": "Not a valid URL"
				case "port": "Not a valid port"
				case "email": "Not a valid email address"
				case "hostname": "Not a valid hostname"
				case "ip": "Not a valid IP address"
				case "boolean": "Not true or false"
				case "integer": "Not a whole number"
				case let other?: "Not a valid \(other)"
				case nil: "Doesn’t match its format"
				}
			case "env.constraint":
				switch constraint {
				case "min": "Below the minimum"
				case "max": "Above the maximum"
				case "minLength": "Too short"
				case "maxLength": "Too long"
				case "protocols": "Uses a protocol the rule doesn’t allow"
				default: "Outside the rule’s bounds"
				}
			case "env.pattern_mismatch":
				"Doesn’t match the pattern"
			case "env.invalid_enum":
				"Not one of the allowed values"
			default:
				message
			}
		}
	}

	struct WritePreviewResult: Equatable, Sendable {
		let environment: String
		let readsDefaultEnvironmentBefore: Bool
		let readsDefaultEnvironmentAfter: Bool
		let fallbackDroppedKeys: [String]
		let blocking: [WritePreviewProblem]
		let unrelated: [WritePreviewProblem]
		let ignored: [String]
		let shadowedBrokered: [String]

		var isBlocked: Bool { !blocking.isEmpty || !shadowedBrokered.isEmpty }
	}

	/// Previews a proposed write to `environment` against a flat effective `schema`
	/// via the bundled Rust engine without mutating stored values or echoing secrets.
	/// Returns `nil` if the engine rejects the input or ABI does not match.
	static func previewWrite(
		schema: Data,
		environment: String,
		environments: [String: [String: String]],
		edits: [WriteEdit],
		brokeredKeys: [String: Set<String>] = [:],
		stage: String = "runtime",
		service: String? = nil
	) -> WritePreviewResult? {
		guard EnvEngineABI.matches, !schema.isEmpty else { return nil }
		// Only serialize `environment` and `"default"` (when present); lpm_env_preview_write
		// never reads other environments, so avoid copying unrelated secrets across FFI.
		var relevantEnvs = [environment]
		if environment != "default" {
			relevantEnvs.append("default")
		}
		let sortedEnvs: [(String, [(key: String, value: String)])] = relevantEnvs.sorted().compactMap { envName in
			guard let values = environments[envName] else { return nil }
			return (envName, values.sorted(by: { $0.key < $1.key }))
		}
		let sortedBrokered = (brokeredKeys[environment] ?? []).sorted()
		let sortedDefaultBrokered = (brokeredKeys["default"] ?? []).sorted()

		func jsonStringByteLength(_ value: String) -> Int {
			var length = 2
			for byte in value.utf8 {
				switch byte {
				case 0x22, 0x5C, 0x08, 0x0C, 0x0A, 0x0D, 0x09:
					length += 2
				case 0x00...0x1F:
					length += 6
				default:
					length += 1
				}
			}
			return length
		}

		// Compute the exact serialized UTF-8 byte size first so `requestData`
		// is allocated once with zero reallocations that could leave unzeroed
		// secret slabs on the heap, and oversized inputs fail before copying.
		var totalBytes = 15 // {"environment":
			+ jsonStringByteLength(environment)
			+ 17 // ,"environments":{
		for (envIdx, (envName, pairs)) in sortedEnvs.enumerated() {
			if envIdx > 0 { totalBytes += 1 }
			totalBytes += jsonStringByteLength(envName) + 2 // :{
			for (pairIdx, pair) in pairs.enumerated() {
				if pairIdx > 0 { totalBytes += 1 }
				totalBytes += jsonStringByteLength(pair.key) + 1 + jsonStringByteLength(pair.value)
				if totalBytes > inputLimit { return nil }
			}
			totalBytes += 1 // }
		}
		totalBytes += 11 // },"edits":[
		for (editIdx, edit) in edits.enumerated() {
			if editIdx > 0 { totalBytes += 1 }
			totalBytes += 7 + jsonStringByteLength(edit.key) // {"key":
			if let value = edit.value {
				totalBytes += 20 + jsonStringByteLength(value) // ,"op":"set","value":
			} else {
				totalBytes += 14 // ,"op":"remove"
			}
			totalBytes += 1 // }
			if totalBytes > inputLimit { return nil }
		}
		totalBytes += 18 // ],"brokeredKeys":[
		for (idx, k) in sortedBrokered.enumerated() {
			if idx > 0 { totalBytes += 1 }
			totalBytes += jsonStringByteLength(k)
			if totalBytes > inputLimit { return nil }
		}
		totalBytes += 25 // ],"defaultBrokeredKeys":[
		for (idx, k) in sortedDefaultBrokered.enumerated() {
			if idx > 0 { totalBytes += 1 }
			totalBytes += jsonStringByteLength(k)
			if totalBytes > inputLimit { return nil }
		}
		totalBytes += 10 + jsonStringByteLength(stage) // ],"stage":
		if let service {
			totalBytes += 11 + jsonStringByteLength(service) // ,"service":
		}
		totalBytes += 1 // }
		guard totalBytes <= inputLimit else { return nil }

		var requestData = Data()
		requestData.reserveCapacity(totalBytes)
		defer {
			if !requestData.isEmpty {
				requestData.resetBytes(in: 0..<requestData.count)
			}
		}
		func appendBytes(_ s: StaticString) {
			s.withUTF8Buffer { requestData.append($0) }
		}
		func appendJSONString(_ value: String) {
			requestData.append(0x22)
			for byte in value.utf8 {
				switch byte {
				case 0x22: requestData.append(contentsOf: [0x5C, 0x22])
				case 0x5C: requestData.append(contentsOf: [0x5C, 0x5C])
				case 0x08: requestData.append(contentsOf: [0x5C, 0x62])
				case 0x0C: requestData.append(contentsOf: [0x5C, 0x66])
				case 0x0A: requestData.append(contentsOf: [0x5C, 0x6E])
				case 0x0D: requestData.append(contentsOf: [0x5C, 0x72])
				case 0x09: requestData.append(contentsOf: [0x5C, 0x74])
				case 0x00...0x1F:
					let hex: [UInt8] = [48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 97, 98, 99, 100, 101, 102]
					requestData.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]])
				default:
					requestData.append(byte)
				}
			}
			requestData.append(0x22)
		}

		appendBytes("{\"environment\":")
		appendJSONString(environment)
		appendBytes(",\"environments\":{")
		for (envIdx, (envName, pairs)) in sortedEnvs.enumerated() {
			if envIdx > 0 { requestData.append(0x2C) }
			appendJSONString(envName)
			appendBytes(":{")
			for (pairIdx, pair) in pairs.enumerated() {
				if pairIdx > 0 { requestData.append(0x2C) }
				appendJSONString(pair.key)
				requestData.append(0x3A)
				appendJSONString(pair.value)
			}
			requestData.append(0x7D)
		}
		appendBytes("},\"edits\":[")
		for (editIdx, edit) in edits.enumerated() {
			if editIdx > 0 { requestData.append(0x2C) }
			appendBytes("{\"key\":")
			appendJSONString(edit.key)
			if let value = edit.value {
				appendBytes(",\"op\":\"set\",\"value\":")
				appendJSONString(value)
			} else {
				appendBytes(",\"op\":\"remove\"")
			}
			requestData.append(0x7D)
		}
		appendBytes("],\"brokeredKeys\":[")
		for (idx, k) in sortedBrokered.enumerated() {
			if idx > 0 { requestData.append(0x2C) }
			appendJSONString(k)
		}
		appendBytes("],\"defaultBrokeredKeys\":[")
		for (idx, k) in sortedDefaultBrokered.enumerated() {
			if idx > 0 { requestData.append(0x2C) }
			appendJSONString(k)
		}
		appendBytes("],\"stage\":")
		appendJSONString(stage)
		if let service {
			appendBytes(",\"service\":")
			appendJSONString(service)
		}
		requestData.append(0x7D)
		assert(requestData.count == totalBytes, "previewWrite byte-count pre-pass mismatch")
		guard requestData.count <= inputLimit else { return nil }
		let owned = schema.withUnsafeBytes { schemaBytes in
			requestData.withUnsafeBytes { requestBytes in
				OwnedResult(lpm_env_preview_write(
					schemaBytes.bindMemory(to: UInt8.self).baseAddress, schemaBytes.count,
					requestBytes.bindMemory(to: UInt8.self).baseAddress, requestBytes.count
				))
			}
		}
		guard let output = try? owned.decode(), output["abiVersion"] == EnvEngineABI.answerVersion else { return nil }
		return decodeWritePreview(output)
	}

	/// Computes `default` keys (stored values and brokered bindings) that stop
	/// being inherited when a first write makes a previously empty named
	/// environment non-empty, even without an `envSchema`.
	static func fallbackDroppedKeys(
		environment: String,
		environments: [String: [String: String]],
		edits: [WriteEdit],
		brokeredKeys: Set<String> = [],
		defaultBrokeredKeys: Set<String> = []
	) -> [String] {
		guard environment != "default" else { return [] }
		let ownBefore = environments[environment] ?? [:]
		let hasOwnBefore = !ownBefore.isEmpty || !brokeredKeys.isEmpty
		guard !hasOwnBefore else { return [] }
		var afterKeys = Set(ownBefore.keys)
		for edit in edits {
			if edit.value != nil { afterKeys.insert(edit.key) } else { afterKeys.remove(edit.key) }
		}
		guard !afterKeys.isEmpty || !brokeredKeys.isEmpty else { return [] }
		var defaultKeys = Set(environments["default"]?.keys ?? Dictionary<String, String>().keys)
		defaultKeys.formUnion(defaultBrokeredKeys)
		return defaultKeys.filter { !afterKeys.contains($0) && !brokeredKeys.contains($0) }.sorted()
	}

	private static func decodeWritePreview(_ output: LPMConfigJSON) -> WritePreviewResult? {
		guard case .string(let environment)? = output["environment"],
			case .bool(let readsBefore)? = output["readsDefaultEnvironmentBefore"],
			case .bool(let readsAfter)? = output["readsDefaultEnvironmentAfter"]
		else { return nil }
		func stringList(_ field: String) -> [String] {
			guard case .array(let items)? = output[field] else { return [] }
			return items.compactMap { if case .string(let s) = $0 { s } else { nil } }
		}
		func problemList(_ field: String) -> [WritePreviewProblem] {
			guard case .array(let items)? = output[field] else { return [] }
			return items.compactMap { item in
				guard case .string(let key)? = item["key"],
					case .string(let code)? = item["code"]
				else { return nil }
				func optText(_ name: String) -> String? {
					if case .string(let v)? = item[name], !v.isEmpty { v } else { nil }
				}
				let format = optText("format")
				let constraint = optText("constraint")
				let group = optText("group")
				let mode = optText("mode")
				let personalOverride: Bool = if case .bool(let b)? = item["personalOverride"] { b } else { false }
				let message = optText("message") ?? formatProblemMessage(
					key: key, code: code, format: format, constraint: constraint, group: group, mode: mode
				)
				return WritePreviewProblem(
					key: key,
					code: code,
					message: message,
					format: format,
					constraint: constraint,
					group: group,
					mode: mode,
					personalOverride: personalOverride
				)
			}
		}
		return WritePreviewResult(
			environment: environment,
			readsDefaultEnvironmentBefore: readsBefore,
			readsDefaultEnvironmentAfter: readsAfter,
			fallbackDroppedKeys: stringList("fallbackDroppedKeys"),
			blocking: problemList("blocking"),
			unrelated: problemList("unrelated"),
			ignored: stringList("ignored"),
			shadowedBrokered: stringList("shadowedBrokered")
		)
	}

	private static func formatProblemMessage(
		key: String,
		code: String,
		format: String?,
		constraint: String?,
		group: String?,
		mode: String?
	) -> String {
		switch code {
		case "env.required":
			return "\(key) is required by lpm.json."
		case "env.empty":
			return "\(key) cannot be empty."
		case "env.unusable_value":
			return "\(key) contains a character a process cannot receive."
		case "env.invalid_format":
			if let format { return "\(key) must be a valid \(format)." }
			return "\(key) does not match its required format."
		case "env.pattern_mismatch":
			return "\(key) does not match its required pattern."
		case "env.invalid_enum":
			return "\(key) is not one of the allowed values."
		case "env.constraint":
			if let constraint { return "\(key) violates the \(constraint) constraint." }
			return "\(key) violates a schema constraint."
		case "env.group_violation":
			if let group, let mode { return "\(key) violates group '\(group)' (\(mode))." }
			if let group { return "\(key) violates group '\(group)'." }
			return "\(key) violates a variable group rule."
		default:
			return "\(key) failed validation (\(code))."
		}
	}

	/// The characters in each environment's values that are hard to see, by
	/// the rule the LPM CLI uses. It needs no schema. Nil when the engine
	/// refuses the input, such as a key that isn't a valid name.
	static func checkCharacters(_ environments: [String: [String: String]]) -> ValueCharacterCheck? {
		guard EnvEngineABI.matches else { return nil }
		guard !environments.isEmpty else { return ValueCharacterCheck() }
		var members: [LPMConfigJSON.Member] = []
		members.reserveCapacity(environments.count)
		for (environment, values) in environments {
			members.append(.init(key: environment, value: .object(values.map { .init(key: $0.key, value: .string($0.value)) })))
		}
		let input: Data
		do { input = try LPMConfigJSON.object([.init(key: "environments", value: .object(members))]).compactData(maximumBytes: inputLimit) }
		catch { return nil }
		let owned = input.withUnsafeBytes { bytes in
			OwnedResult(lpm_env_check_characters(bytes.bindMemory(to: UInt8.self).baseAddress, input.count))
		}
		guard let output = try? owned.decode() else { return nil }
		return ValueCharacterCheck(output: output)
	}

	/// `value` with each character that's hard to see written as its escape,
	/// for showing someone who sees the value; nil when the engine can't.
	static func showCharacters(in value: String) -> ShownValueCharacters? {
		guard EnvEngineABI.matches else { return nil }
		var value = value
		let owned = value.withUTF8 { bytes in OwnedResult(lpm_env_show_characters(bytes.baseAddress, bytes.count)) }
		guard let output = try? owned.decode(), output["abiVersion"] == EnvEngineABI.answerVersion,
			case .string(let text)? = output["text"], case .array(let rawMarks)? = output["marks"]
		else { return nil }
		let length = text.utf16.count
		var marks: [NSRange] = []
		marks.reserveCapacity(rawMarks.count)
		for mark in rawMarks {
			guard case .array(let bounds) = mark, bounds.count == 2,
				case .number(let rawStart) = bounds[0], let start = Int(rawStart),
				case .number(let rawLength) = bounds[1], let markLength = Int(rawLength),
				start >= 0, markLength > 0, start + markLength <= length
			else { return nil }
			marks.append(NSRange(location: start, length: markLength))
		}
		return ShownValueCharacters(text: text, marks: marks)
	}

	/// A fix a person chooses for a value's characters that are hard to see.
	enum CharacterFix: UInt32, Sendable {
		/// Removes each one other than whitespace at an end; makes a space other
		/// than U+0020 or a tab a plain space, a line break other than `\n` a
		/// `\n`, and drops the carriage return of each `\r\n`.
		case removeHiddenCharacters = 1
		/// Removes the whitespace at either end, keeping a multiline value's
		/// single final line break.
		case trimEnds = 2
	}

	/// `value` fixed as `fix` says; nil when the engine can't.
	static func fixCharacters(in value: String, _ fix: CharacterFix) -> String? {
		guard EnvEngineABI.matches else { return nil }
		var value = value
		let owned = value.withUTF8 { bytes in OwnedResult(lpm_env_fix_characters(bytes.baseAddress, bytes.count, fix.rawValue)) }
		defer { lpm_env_clear_output(&owned.result) }
		guard owned.result.status == 0, owned.result.length <= inputLimit else { return nil }
		guard owned.result.length > 0 else { return "" }
		guard let data = owned.result.data else { return nil }
		return String(decoding: UnsafeBufferPointer(start: data, count: owned.result.length), as: UTF8.self)
	}

	/// The most one engine call reads, `LPM_ENV_INPUT_LIMIT`.
	private static let inputLimit = 2 * 1024 * 1024

	/// Why `resolve` rejects `schema`, for showing the problem; nil when the
	/// schema resolves or fails for another reason.
	static func diagnostic(for schema: LPMConfigJSON, inFolder folder: String) -> Diagnostic? {
		(try? resolution(of: schema, inFolder: folder))?.diagnostic()
	}

	private static func resolution(of schema: LPMConfigJSON, inFolder folder: String) throws(ProjectEnvSchemaFile.FileError) -> OwnedResult {
		let schema = schema == .null ? .object([]) : schema
		guard EnvEngineABI.matches, case .object = schema else { throw .invalidSchema }
		let input: Data
		do { input = try schema.compactData(maximumBytes: 2 * 1024 * 1024) } catch { throw .tooLarge }
		let path = Data(folder.utf8)
		return input.withUnsafeBytes { bytes in
			path.withUnsafeBytes { directory in
				OwnedResult(lpm_env_resolve(bytes.bindMemory(to: UInt8.self).baseAddress, input.count, directory.bindMemory(to: UInt8.self).baseAddress, path.count))
			}
		}
	}
	private static func byteArray(_ value: LPMConfigJSON?) throws(ProjectEnvSchemaFile.FileError) -> Data {
		guard case .array(let values)? = value else { throw .invalidSchema }
		var bytes = Data(); bytes.reserveCapacity(values.count)
		for value in values {
			guard case .number(let raw) = value, let byte = UInt8(raw) else { throw .invalidSchema }
			bytes.append(byte)
		}
		return bytes
	}

}
