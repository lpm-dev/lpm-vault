import Foundation
import LPMEnv

/// Personal overrides planned and read by the bundled LPM engine through the
/// `LPMF` binary frame protocol so secret override values never enter JSON.
enum OverridesEngine {
	struct Failure: Error, Equatable, Sendable {
		let code: String
		let message: String
	}

	/// `LPM_ENV_OVERRIDES_INPUT_LIMIT` from `lpm_env.h`.
	static let inputLimit = 16 * 1024 * 1024
	static let maximumBlobs = 1_026
	static let outputLimit = 16 * 1024 * 1024

	private static let magic: [UInt8] = Array("LPMF".utf8)
	private static let frameVersion: UInt8 = 1

	struct Blobs: Sendable {
		private(set) var items: [SecretBytes] = []

		@discardableResult
		mutating func add(_ bytes: SecretBytes) -> Int {
			items.append(bytes)
			return items.count
		}

		subscript(index: Int) -> SecretBytes? {
			index >= 1 && index <= items.count ? items[index - 1] : nil
		}
	}

	struct ReadEnvironment: Decodable, Equatable, Sendable {
		struct SetEntry: Decodable, Equatable, Sendable {
			let key: String
			let passed: Bool
			let value: Int?
		}

		struct UnsetEntry: Decodable, Equatable, Sendable {
			let key: String
			let passed: Bool
		}

		let environment: String
		let set: [SetEntry]
		let unset: [UnsetEntry]
	}

	struct ReadOutput: Sendable {
		let environments: [ReadEnvironment]
		let blobs: Blobs
	}

	struct RecordWrite: Sendable {
		let account: String
		let bytes: SecretBytes
	}

	enum Edit: Sendable {
		case set(environment: String, key: String, value: SecretBytes)
		case unset(environment: String, key: String)
		case remove(environment: String, key: String)
		case clearEnvironment(String)
		case clearAll
		case purge(environments: [String], keys: [String], values: [SecretBytes], tokens: [SecretBytes])
	}

	struct PurgedKey: Decodable, Equatable, Sendable {
		let environment: String
		let key: String
	}

	enum PlanResult: Sendable {
		case needsNames(needs: String)
		case unchanged
		case planned(writes: [RecordWrite], deletes: [String], purged: [PurgedKey])
	}

	/// Reads every environment's personal overrides from `marker` and `record`.
	static func read(
		vaultId: String,
		marker: Data?,
		record: Data?,
		hasValues: Bool,
		includeValues: Bool = false
	) throws(Failure) -> ReadOutput {
		struct Request: Encodable {
			let vaultId: String
			let marker: Int?
			let record: Int?
			let hasValues: Bool
			let values: Bool?
		}
		struct Response: Decodable {
			let environments: [ReadEnvironment]
		}
		var blobs = Blobs()
		let markerIndex = marker.map { data in blobs.add(data.withUnsafeBytes { SecretBytes(copying: $0) }) }
		let recordIndex = record.map { data in blobs.add(data.withUnsafeBytes { SecretBytes(copying: $0) }) }
		let request = Request(
			vaultId: vaultId,
			marker: markerIndex,
			record: recordIndex,
			hasValues: hasValues,
			values: includeValues ? true : nil
		)
		let (response, answerBlobs): (Response, Blobs) = try call(lpm_env_overrides_read, request, blobs: blobs)
		return ReadOutput(environments: response.environments, blobs: answerBlobs)
	}

	/// Plans a batch of personal-override edits, including `purge` during
	/// Level-3 conversion.
	static func plan(
		vaultId: String,
		marker: Data?,
		record: Data?,
		hasValues: Bool,
		names: [String]? = nil,
		edits: [Edit]
	) throws(Failure) -> PlanResult {
		struct EncodedEdit: Encodable {
			let action: String
			let environment: String?
			let key: String?
			let value: Int?
			let environments: [String]?
			let keys: [String]?
			let values: [Int]?
			let tokens: [Int]?
		}
		struct Request: Encodable {
			let vaultId: String
			let marker: Int?
			let record: Int?
			let hasValues: Bool
			let names: [String]?
			let edits: [EncodedEdit]
		}
		struct ResponseWrite: Decodable {
			let account: String
			let blob: Int
		}
		struct ResponseEffect: Decodable {
			let kind: String
			let removed: [PurgedKey]?

			private enum CodingKeys: String, CodingKey {
				case kind, removed
			}

			init(from decoder: any Decoder) throws {
				let container = try decoder.container(keyedBy: CodingKeys.self)
				kind = try container.decode(String.self, forKey: .kind)
				if kind == "purged" {
					removed = try container.decodeIfPresent([PurgedKey].self, forKey: .removed)
				} else {
					removed = nil
				}
			}
		}
		struct Response: Decodable {
			let result: String
			let needs: String?
			let writes: [ResponseWrite]?
			let deletes: [String]?
			let effects: [ResponseEffect]?
		}

		var blobs = Blobs()
		let markerIndex = marker.map { data in blobs.add(data.withUnsafeBytes { SecretBytes(copying: $0) }) }
		let recordIndex = record.map { data in blobs.add(data.withUnsafeBytes { SecretBytes(copying: $0) }) }
		let encodedEdits: [EncodedEdit] = edits.map { edit in
			switch edit {
			case .set(let environment, let key, let value):
				EncodedEdit(
					action: "set", environment: environment, key: key, value: blobs.add(value),
					environments: nil, keys: nil, values: nil, tokens: nil)
			case .unset(let environment, let key):
				EncodedEdit(
					action: "unset", environment: environment, key: key, value: nil,
					environments: nil, keys: nil, values: nil, tokens: nil)
			case .remove(let environment, let key):
				EncodedEdit(
					action: "remove", environment: environment, key: key, value: nil,
					environments: nil, keys: nil, values: nil, tokens: nil)
			case .clearEnvironment(let environment):
				EncodedEdit(
					action: "clearEnvironment", environment: environment, key: nil, value: nil,
					environments: nil, keys: nil, values: nil, tokens: nil)
			case .clearAll:
				EncodedEdit(
					action: "clearAll", environment: nil, key: nil, value: nil,
					environments: nil, keys: nil, values: nil, tokens: nil)
			case .purge(let environments, let keys, let values, let tokens):
				EncodedEdit(
					action: "purge",
					environment: nil,
					key: nil,
					value: nil,
					environments: environments.isEmpty ? nil : environments,
					keys: keys.isEmpty ? nil : keys,
					values: values.isEmpty ? nil : values.map { blobs.add($0) },
					tokens: tokens.isEmpty ? nil : tokens.map { blobs.add($0) }
				)
			}
		}
		let request = Request(
			vaultId: vaultId,
			marker: markerIndex,
			record: recordIndex,
			hasValues: hasValues,
			names: names,
			edits: encodedEdits
		)
		let (response, answerBlobs): (Response, Blobs) = try call(lpm_env_overrides_plan, request, blobs: blobs)
		switch response.result {
		case "needsNames":
			guard let needs = response.needs else { throw unreadable }
			return .needsNames(needs: needs)
		case "unchanged":
			return .unchanged
		case "planned":
			var recordWrites: [RecordWrite] = []
			for write in response.writes ?? [] {
				guard let blob = answerBlobs[write.blob] else { throw unreadable }
				recordWrites.append(RecordWrite(account: write.account, bytes: blob))
			}
			let purged = (response.effects ?? []).flatMap { $0.removed ?? [] }
			return .planned(writes: recordWrites, deletes: response.deletes ?? [], purged: purged)
		default:
			throw unreadable
		}
	}

	private static func call<Request: Encodable, Response: Decodable>(
		_ function: (UnsafePointer<UInt8>?, Int) -> LPMEnvResult,
		_ request: Request,
		blobs: Blobs
	) throws(Failure) -> (Response, Blobs) {
		guard EnvEngineABI.matches else {
			throw Failure(code: "env.abi_mismatch", message: "The bundled LPM engine is not the version this app expects.")
		}
		let json: Data
		do { json = try JSONEncoder().encode(request) } catch {
			throw Failure(code: "overrides.invalid_input", message: "The request couldn’t be encoded.")
		}
		let input = try encodeFrame(json: json, blobs: blobs.items)
		var result = input.withUnsafeBytes { bytes in
			function(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
		}
		defer { lpm_env_release(result) }
		guard let data = result.data, result.length > 0, result.length <= outputLimit else { throw unreadable }
		let output = UnsafeRawBufferPointer(start: data, count: result.length)
		guard result.status == 0 else { throw refusal(output) }
		let (answerJSON, answerBlobs) = try decodeFrame(output)
		lpm_env_clear_output(&result)
		do {
			return (try JSONDecoder().decode(Response.self, from: answerJSON), answerBlobs)
		} catch {
			throw unreadable
		}
	}

	private static func encodeFrame(json: Data, blobs: [SecretBytes]) throws(Failure) -> SecretBytes {
		guard blobs.count <= maximumBlobs else { throw tooLarge }
		let total = blobs.reduce(magic.count + 1 + 4 + 4 + json.count) { $0 + 4 + $1.count }
		guard total <= inputLimit else { throw tooLarge }
		return SecretBytes(count: total) { storage in
			var offset = 0
			func put(_ bytes: UnsafeRawBufferPointer) {
				guard let source = bytes.baseAddress, !bytes.isEmpty else { return }
				storage.baseAddress!.advanced(by: offset).copyMemory(from: source, byteCount: bytes.count)
				offset += bytes.count
			}
			func putLength(_ length: Int) {
				withUnsafeBytes(of: UInt32(length).bigEndian) { put($0) }
			}
			magic.withUnsafeBytes { put($0) }
			withUnsafeBytes(of: frameVersion) { put($0) }
			putLength(1 + blobs.count)
			putLength(json.count)
			json.withUnsafeBytes { put($0) }
			for blob in blobs {
				putLength(blob.count)
				blob.withUnsafeBytes { put($0) }
			}
		}
	}

	private static func decodeFrame(_ bytes: UnsafeRawBufferPointer) throws(Failure) -> (Data, Blobs) {
		var offset = 0
		func take(_ count: Int) throws(Failure) -> UnsafeRawBufferPointer {
			guard count <= bytes.count - offset else { throw unreadable }
			defer { offset += count }
			return UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + count])
		}
		func length() throws(Failure) -> Int {
			let field = try take(4)
			return Int(field.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
		}
		guard try Array(take(magic.count)) == magic, try take(1)[0] == frameVersion else { throw unreadable }
		let count = try length()
		guard count >= 1 else { throw unreadable }
		let json = Data(try take(try length()))
		var blobs = Blobs()
		for _ in 1..<count {
			blobs.add(SecretBytes(copying: try take(try length())))
		}
		guard offset == bytes.count else { throw unreadable }
		return (json, blobs)
	}

	private struct Refusal: Decodable {
		let code: String
		let message: String?
	}

	private static func refusal(_ output: UnsafeRawBufferPointer) -> Failure {
		guard let refusal = try? JSONDecoder().decode(Refusal.self, from: Data(output)) else { return unreadable }
		return Failure(code: refusal.code, message: refusal.message ?? "The LPM engine refused (\(refusal.code)).")
	}

	private static let unreadable = Failure(code: "env.engine_internal", message: "The LPM engine returned an unreadable answer.")
	private static let tooLarge = Failure(code: "overrides.too_large", message: "The personal overrides request is too large.")
}
