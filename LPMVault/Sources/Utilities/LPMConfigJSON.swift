import Foundation

/// A JSON document that keeps object members in file order, parsed and rendered
/// the way the LPM CLI's serde_json does, so the app's edits to `lpm.json` read
/// like the CLI's own.
indirect enum LPMConfigJSON: Equatable, Sendable {
	case object([Member])
	case array([LPMConfigJSON])
	case string(String)
	/// The number exactly as written in the file.
	case number(String)
	case bool(Bool)
	case null

	struct Member: Equatable, Sendable {
		var key: String
		var value: LPMConfigJSON

		static func == (lhs: Self, rhs: Self) -> Bool {
			lhs.key.utf8.elementsEqual(rhs.key.utf8) && lhs.value == rhs.value
		}
	}

	static func == (lhs: Self, rhs: Self) -> Bool {
		switch (lhs, rhs) {
		case (.object(let a), .object(let b)): a == b
		case (.array(let a), .array(let b)): a == b
		case (.string(let a), .string(let b)): a.utf8.elementsEqual(b.utf8)
		case (.number(let a), .number(let b)): a == b
		case (.bool(let a), .bool(let b)): a == b
		case (.null, .null): true
		default: false
		}
	}

	enum ParseError: Error, Equatable, Sendable {
		case invalid(offset: Int)
		case duplicateKey
		/// Nesting beyond serde_json's recursion limit.
		case tooDeep
	}

	/// serde_json's default recursion limit.
	private static let maximumDepth = 128

	init(parsing data: Data, rejectDuplicateKeys: Bool = false) throws(ParseError) {
		let parsed: Result<LPMConfigJSON, ParseError> = data.withUnsafeBytes { raw in
			let bytes = raw.bindMemory(to: UInt8.self)
			var parser = Parser(bytes: bytes, rejectDuplicateKeys: rejectDuplicateKeys)
			do throws(ParseError) {
				return .success(try parser.document())
			} catch {
				return .failure(error)
			}
		}
		self = try parsed.get()
	}

	/// The document as `serde_json::to_string_pretty` renders it, without a trailing newline.
	func rendered() -> String {
		var output = Output(maximumBytes: .max)
		try! render(into: &output, level: 0)
		return String(decoding: output.bytes, as: UTF8.self)
	}

	enum RenderError: Error, Equatable { case tooLarge }

	/// UTF-8 JSON with a trailing newline, stopping before output exceeds the limit.
	func renderedData(maximumBytes: Int) throws(RenderError) -> Data {
		var output = Output(maximumBytes: maximumBytes)
		try render(into: &output, level: 0)
		try output.appendByte(UInt8(ascii: "\n"))
		return output.bytes
	}

	/// Compact JSON for the bounded Rust ABI, preserving exact numeric tokens.
	func compactData(maximumBytes: Int) throws(RenderError) -> Data {
		var output = Output(maximumBytes: maximumBytes, pretty: false)
		try render(into: &output, level: 0)
		return output.bytes
	}

	/// Changes one object member without rewriting unrelated source bytes.
	static func editingMember(in data: Data, path: [String], key: String, value: LPMConfigJSON?, maximumBytes: Int) throws -> Data {
		let object = try data.withUnsafeBytes { raw -> (start: Int, members: [Parser.MemberLocation]) in
			let bytes = raw.bindMemory(to: UInt8.self)
			var parser = Parser(bytes: bytes, rejectDuplicateKeys: true)
			_ = try parser.document()
			parser.index = bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF ? 3 : 0
			return try parser.memberLocations(at: path[...])
		}
		let replacement = try value?.compactData(maximumBytes: maximumBytes) ?? Data()
		var result = data
		if let position = object.members.firstIndex(where: { $0.key.utf8.elementsEqual(key.utf8) }) {
			let member = object.members[position]
			if value != nil { result.replaceSubrange(member.value, with: replacement) }
			else {
				let range: Range<Int>
				if position + 1 < object.members.count { range = member.start..<object.members[position + 1].start }
				else if position > 0 { range = object.members[position - 1].value.upperBound..<member.value.upperBound }
				else { range = member.start..<member.value.upperBound }
				result.removeSubrange(range)
			}
		} else if value != nil {
			var insertion = Data()
			let offset: Int
			if let last = object.members.last {
				offset = last.value.upperBound
				insertion.append(UInt8(ascii: ","))
				let prefix = data[object.start + 1..<object.members[0].start]
				insertion.append(contentsOf: prefix.isEmpty ? Data(" ".utf8) : Data(prefix))
			} else { offset = object.start + 1 }
			insertion.append(try LPMConfigJSON.string(key).compactData(maximumBytes: maximumBytes))
			insertion.append(contentsOf: Data(": ".utf8))
			insertion.append(replacement)
			result.insert(contentsOf: insertion, at: offset)
		}
		guard result.count <= maximumBytes else { throw RenderError.tooLarge }
		return result
	}

	private static let indentBuffer: [UInt8] = Array(repeating: UInt8(ascii: " "), count: 256)

	private struct Output {
		var bytes = Data()
		let maximumBytes: Int
		var pretty = true

		mutating func append(_ value: StaticString) throws(RenderError) {
			let count = value.utf8CodeUnitCount
			guard count <= maximumBytes, bytes.count <= maximumBytes - count else { throw .tooLarge }
			bytes.append(value.utf8Start, count: count)
		}

		mutating func appendString(_ value: String) throws(RenderError) {
			var copy = value
			let result: Result<Void, RenderError> = copy.withUTF8 { buffer in
				guard let base = buffer.baseAddress, buffer.count > 0 else { return .success(()) }
				do throws(RenderError) {
					try appendPointer(base, count: buffer.count)
					return .success(())
				} catch {
					return .failure(error)
				}
			}
			try result.get()
		}

		mutating func appendByte(_ byte: UInt8) throws(RenderError) {
			guard bytes.count < maximumBytes else { throw .tooLarge }
			bytes.append(byte)
		}

		mutating func appendPointer(_ pointer: UnsafePointer<UInt8>, count: Int) throws(RenderError) {
			guard count > 0 else { return }
			guard count <= maximumBytes, bytes.count <= maximumBytes - count else { throw .tooLarge }
			bytes.append(pointer, count: count)
		}

		mutating func appendSpaces(_ count: Int) throws(RenderError) {
			guard count > 0 else { return }
			guard count <= maximumBytes, bytes.count <= maximumBytes - count else { throw .tooLarge }
			var remaining = count
			LPMConfigJSON.indentBuffer.withUnsafeBufferPointer { buf in
				guard let base = buf.baseAddress else { return }
				while remaining > 0 {
					let chunk = min(remaining, buf.count)
					bytes.append(base, count: chunk)
					remaining -= chunk
				}
			}
		}
	}

	subscript(key: String) -> LPMConfigJSON? {
		guard case .object(let members) = self else { return nil }
		return members.first { $0.key.utf8.elementsEqual(key.utf8) }?.value
	}

	/// Sets a member of an object, in place when the key exists and last otherwise.
	mutating func set(_ value: LPMConfigJSON, forKey key: String) {
		guard case .object(var members) = self else { return }
		if let index = members.firstIndex(where: { $0.key.utf8.elementsEqual(key.utf8) }) {
			members[index].value = value
		} else {
			members.append(Member(key: key, value: value))
		}
		self = .object(members)
	}

	@discardableResult
	mutating func removeValue(forKey key: String) -> LPMConfigJSON? {
		guard case .object(var members) = self, let index = members.firstIndex(where: { $0.key.utf8.elementsEqual(key.utf8) }) else { return nil }
		let removed = members.remove(at: index).value
		self = .object(members)
		return removed
	}

	/// Renames an object member in place, keeping its position.
	mutating func renameKey(_ key: String, to newKey: String) {
		guard case .object(var members) = self, let index = members.firstIndex(where: { $0.key.utf8.elementsEqual(key.utf8) }) else { return }
		members[index].key = newKey
		self = .object(members)
	}

	var isEmptyObject: Bool {
		if case .object(let members) = self { return members.isEmpty }
		return false
	}

	// MARK: - Rendering

	private func render(into output: inout Output, level: Int) throws(RenderError) {
		switch self {
		case .object(let members):
			guard !members.isEmpty else {
				try output.append("{}")
				return
			}
			try output.append(output.pretty ? "{\n" : "{")
			for (index, member) in members.enumerated() {
				try Self.indent(&output, level + 1)
				try Self.appendQuoted(member.key, to: &output)
				try output.append(output.pretty ? ": " : ":")
				try member.value.render(into: &output, level: level + 1)
				try output.append(index == members.count - 1 ? (output.pretty ? "\n" : "") : (output.pretty ? ",\n" : ","))
			}
			try Self.indent(&output, level)
			try output.append("}")
		case .array(let elements):
			guard !elements.isEmpty else {
				try output.append("[]")
				return
			}
			try output.append(output.pretty ? "[\n" : "[")
			for (index, element) in elements.enumerated() {
				try Self.indent(&output, level + 1)
				try element.render(into: &output, level: level + 1)
				try output.append(index == elements.count - 1 ? (output.pretty ? "\n" : "") : (output.pretty ? ",\n" : ","))
			}
			try Self.indent(&output, level)
			try output.append("]")
		case .string(let value): try Self.appendQuoted(value, to: &output)
		case .number(let raw): try output.appendString(raw)
		case .bool(let value): try output.append(value ? "true" : "false")
		case .null: try output.append("null")
		}
	}

	private static func indent(_ output: inout Output, _ level: Int) throws(RenderError) {
		guard output.pretty, level > 0 else { return }
		try output.appendSpaces(level * 2)
	}

	private static let lowercaseHexDigits: [UInt8] = Array("0123456789abcdef".utf8)

	/// Escapes exactly what serde_json escapes: quotes, backslashes, and control characters.
	private static func appendQuoted(_ value: String, to output: inout Output) throws(RenderError) {
		try output.appendByte(UInt8(ascii: "\""))
		var copy = value
		let result: Result<Void, RenderError> = copy.withUTF8 { buffer in
			guard let base = buffer.baseAddress, buffer.count > 0 else { return .success(()) }
			do throws(RenderError) {
				var runStart = 0
				let count = buffer.count
				var idx = 0
				while idx < count {
					let byte = base[idx]
					if byte >= 0x20 && byte != 0x22 && byte != 0x5C {
						idx += 1
						continue
					}
					if idx > runStart {
						try output.appendPointer(base + runStart, count: idx - runStart)
					}
					switch byte {
					case 0x22: try output.append("\\\"")
					case 0x5C: try output.append("\\\\")
					case 0x08: try output.append("\\b")
					case 0x0C: try output.append("\\f")
					case 0x0A: try output.append("\\n")
					case 0x0D: try output.append("\\r")
					case 0x09: try output.append("\\t")
					default:
						try output.append("\\u00")
						try output.appendByte(Self.lowercaseHexDigits[Int(byte >> 4)])
						try output.appendByte(Self.lowercaseHexDigits[Int(byte & 0x0F)])
					}
					idx += 1
					runStart = idx
				}
				if runStart < count {
					try output.appendPointer(base + runStart, count: count - runStart)
				}
				return .success(())
			} catch {
				return .failure(error)
			}
		}
		try result.get()
		try output.appendByte(UInt8(ascii: "\""))
	}
	// MARK: - Parsing

	private struct Parser {
		let bytes: UnsafeBufferPointer<UInt8>
		let rejectDuplicateKeys: Bool
		var index = 0
		var depth = 0

		init(bytes: UnsafeBufferPointer<UInt8>, rejectDuplicateKeys: Bool) {
			self.bytes = bytes
			self.rejectDuplicateKeys = rejectDuplicateKeys
			if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF { index = 3 }
		}

		mutating func document() throws(ParseError) -> LPMConfigJSON {
			let value = try self.value()
			skipWhitespace()
			guard index == bytes.count else { throw .invalid(offset: index) }
			return value
		}

		struct MemberLocation {
			let key: String
			let start: Int
			let value: Range<Int>
		}

		mutating func memberLocations(at path: ArraySlice<String>) throws(ParseError) -> (start: Int, members: [MemberLocation]) {
			skipWhitespace()
			let start = index
			try expect(UInt8(ascii: "{"))
			var members: [MemberLocation] = []
			skipWhitespace()
			if peek(UInt8(ascii: "}")), path.isEmpty { return (start, members) }
			while index < bytes.count {
				skipWhitespace()
				let memberStart = index
				guard peek(UInt8(ascii: "\"")) else { throw .invalid(offset: index) }
				let key = try string()
				skipWhitespace(); try expect(UInt8(ascii: ":")); skipWhitespace()
				if let component = path.first, key.utf8.elementsEqual(component.utf8) { return try memberLocations(at: path.dropFirst()) }
				let valueStart = index
				_ = try value()
				members.append(MemberLocation(key: key, start: memberStart, value: valueStart..<index))
				skipWhitespace()
				if peek(UInt8(ascii: ",")) { index += 1; continue }
				try expect(UInt8(ascii: "}"))
				guard path.isEmpty else { throw .invalid(offset: index) }
				return (start, members)
			}
			throw .invalid(offset: index)
		}

		private mutating func value() throws(ParseError) -> LPMConfigJSON {
			skipWhitespace()
			guard index < bytes.count else { throw .invalid(offset: index) }
			switch bytes[index] {
			case UInt8(ascii: "{"): return try object()
			case UInt8(ascii: "["): return try array()
			case UInt8(ascii: "\""): return .string(try string())
			case UInt8(ascii: "t"): try literal("true"); return .bool(true)
			case UInt8(ascii: "f"): try literal("false"); return .bool(false)
			case UInt8(ascii: "n"): try literal("null"); return .null
			default: return .number(try number())
			}
		}

		private mutating func object() throws(ParseError) -> LPMConfigJSON {
			try enter()
			defer { depth -= 1 }
			index += 1
			var members: [Member] = []
			var positions: [ExactText: Int] = [:]
			skipWhitespace()
			if peek(UInt8(ascii: "}")) {
				index += 1
				return .object(members)
			}
			while true {
				skipWhitespace()
				guard peek(UInt8(ascii: "\"")) else { throw .invalid(offset: index) }
				let key = try string()
				skipWhitespace()
				try expect(UInt8(ascii: ":"))
				let value = try self.value()
				// Like serde_json's ordered map, a repeated key keeps its first position and its last value.
				let identity = ExactText(key)
				if let position = positions[identity] {
					if rejectDuplicateKeys { throw .duplicateKey }
					members[position].value = value
				} else {
					positions[identity] = members.count
					members.append(Member(key: key, value: value))
				}
				skipWhitespace()
				if peek(UInt8(ascii: ",")) {
					index += 1
					continue
				}
				try expect(UInt8(ascii: "}"))
				return .object(members)
			}
		}

		private mutating func array() throws(ParseError) -> LPMConfigJSON {
			try enter()
			defer { depth -= 1 }
			index += 1
			var elements: [LPMConfigJSON] = []
			skipWhitespace()
			if peek(UInt8(ascii: "]")) {
				index += 1
				return .array(elements)
			}
			while true {
				elements.append(try value())
				skipWhitespace()
				if peek(UInt8(ascii: ",")) {
					index += 1
					continue
				}
				try expect(UInt8(ascii: "]"))
				return .array(elements)
			}
		}

		private mutating func string() throws(ParseError) -> String {
			index += 1
			let start = index
			while index < bytes.count {
				let byte = bytes[index]
				if byte == UInt8(ascii: "\"") {
					let end = index
					index += 1
					if start == end { return "" }
					guard let plain = String(bytes: bytes[start..<end], encoding: .utf8) else {
						throw .invalid(offset: start)
					}
					return plain
				}
				if byte == UInt8(ascii: "\\") {
					// Keep `accumulated` uniquely referenced across escapes to avoid O(n^2) CoW copies.
					var accumulated = String.UnicodeScalarView()
					try append(start..<index, to: &accumulated)
					index += 1
					accumulated.append(try escape())
					var runStart = index
					while index < bytes.count {
						let next = bytes[index]
						if next == UInt8(ascii: "\"") {
							try append(runStart..<index, to: &accumulated)
							index += 1
							return String(accumulated)
						}
						if next == UInt8(ascii: "\\") {
							try append(runStart..<index, to: &accumulated)
							index += 1
							accumulated.append(try escape())
							runStart = index
						} else if next < 0x20 {
							throw .invalid(offset: index)
						} else {
							index += 1
						}
					}
					throw .invalid(offset: index)
				}
				if byte < 0x20 {
					throw .invalid(offset: index)
				}
				index += 1
			}
			throw .invalid(offset: index)
		}

		/// Appends unescaped string bytes, which must be valid UTF-8.
		private func append(_ range: Range<Int>, to result: inout String.UnicodeScalarView) throws(ParseError) {
			guard !range.isEmpty else { return }
			precondition(range.lowerBound >= 0 && range.upperBound <= bytes.count)
			guard let run = String(bytes: bytes[range], encoding: .utf8) else { throw .invalid(offset: range.lowerBound) }
			result.append(contentsOf: run.unicodeScalars)
		}

		private mutating func escape() throws(ParseError) -> Unicode.Scalar {
			guard index < bytes.count else { throw .invalid(offset: index) }
			let byte = bytes[index]
			index += 1
			switch byte {
			case UInt8(ascii: "\""): return "\""
			case UInt8(ascii: "\\"): return "\\"
			case UInt8(ascii: "/"): return "/"
			case UInt8(ascii: "b"): return "\u{08}"
			case UInt8(ascii: "f"): return "\u{0C}"
			case UInt8(ascii: "n"): return "\n"
			case UInt8(ascii: "r"): return "\r"
			case UInt8(ascii: "t"): return "\t"
			case UInt8(ascii: "u"):
				let unit = try hexUnit()
				switch unit {
				case 0xD800...0xDBFF:
					guard index + 1 < bytes.count,
						bytes[index] == UInt8(ascii: "\\"),
						bytes[index + 1] == UInt8(ascii: "u")
					else {
						throw .invalid(offset: index)
					}
					index += 2
					let low = try hexUnit()
					guard (0xDC00...0xDFFF).contains(low),
						let scalar = Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00))
					else { throw .invalid(offset: index) }
					return scalar
				case 0xDC00...0xDFFF:
					throw .invalid(offset: index)
				default:
					guard let scalar = Unicode.Scalar(unit) else { throw .invalid(offset: index) }
					return scalar
				}
			default:
				throw .invalid(offset: index - 1)
			}
		}

		private mutating func hexUnit() throws(ParseError) -> UInt32 {
			guard index + 4 <= bytes.count else { throw .invalid(offset: index) }
			var unit: UInt32 = 0
			for byte in bytes[index..<index + 4] {
				let digit: UInt8
				switch byte {
				case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = byte - UInt8(ascii: "0")
				case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = byte - UInt8(ascii: "a") + 10
				case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = byte - UInt8(ascii: "A") + 10
				default: throw .invalid(offset: index)
				}
				unit = unit << 4 | UInt32(digit)
			}
			index += 4
			return unit
		}

		private mutating func number() throws(ParseError) -> String {
			let start = index
			if peek(UInt8(ascii: "-")) { index += 1 }
			if peek(UInt8(ascii: "0")) {
				index += 1
			} else {
				guard digits() > 0 else { throw .invalid(offset: start) }
			}
			if peek(UInt8(ascii: ".")) {
				index += 1
				guard digits() > 0 else { throw .invalid(offset: index) }
			}
			if peek(UInt8(ascii: "e")) || peek(UInt8(ascii: "E")) {
				index += 1
				if peek(UInt8(ascii: "+")) || peek(UInt8(ascii: "-")) { index += 1 }
				guard digits() > 0 else { throw .invalid(offset: index) }
			}
			return String(decoding: bytes[start..<index], as: UTF8.self)
		}

		private mutating func digits() -> Int {
			let start = index
			while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) { index += 1 }
			return index - start
		}

		private mutating func literal(_ word: StaticString) throws(ParseError) {
			let length = word.utf8CodeUnitCount
			guard index + length <= bytes.count else { throw .invalid(offset: index) }
			let matched = word.withUTF8Buffer { expected in
				for i in 0..<length where bytes[index + i] != expected[i] { return false }
				return true
			}
			guard matched else { throw .invalid(offset: index) }
			index += length
		}

		private mutating func enter() throws(ParseError) {
			depth += 1
			guard depth <= LPMConfigJSON.maximumDepth else { throw .tooDeep }
		}

		private mutating func expect(_ byte: UInt8) throws(ParseError) {
			guard peek(byte) else { throw .invalid(offset: index) }
			index += 1
		}

		private func peek(_ byte: UInt8) -> Bool {
			index < bytes.count && bytes[index] == byte
		}

		private mutating func skipWhitespace() {
			while index < bytes.count {
				switch bytes[index] {
				case 0x20, 0x09, 0x0A, 0x0D: index += 1
				default: return
				}
			}
		}
	}
}
