import Darwin

/// Bytes the app owns and zeroes when it lets them go, for what holds many
/// secrets at once, such as a backup's payload. They're written once, as
/// they're made, and only lent out after, since a copy is one this can't zero.
final class SecretBytes: @unchecked Sendable {
	private let storage: UnsafeMutableRawBufferPointer

	var count: Int { storage.count }

	/// `count` bytes that `write` fills, all of them, before anything reads
	/// them; they start zeroed.
	init(count: Int, write: (UnsafeMutableRawBufferPointer) throws -> Void) rethrows {
		// Kept local until written: an initializer that throws once every
		// stored property is set still runs deinit, which would free it again.
		let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 1)
		storage.initializeMemory(as: UInt8.self, repeating: 0)
		do {
			try write(storage)
		} catch {
			Self.wipe(storage)
			storage.deallocate()
			throw error
		}
		self.storage = storage
	}

	/// A copy of `bytes`, for bytes that someone else is about to zero.
	convenience init(copying bytes: UnsafeRawBufferPointer) {
		self.init(count: bytes.count) { storage in
			storage.copyMemory(from: bytes)
		}
	}

	/// The UTF-8 bytes of `text`, written straight into this storage. A string bridged
	/// from Cocoa is transcoded byte by byte as it's read: making it contiguous first
	/// would copy the secret into memory this can't zero.
	convenience init(utf8 text: String) {
		let utf8 = text.utf8
		self.init(count: utf8.count) { storage in
			let copiedWhole = utf8.withContiguousStorageIfAvailable { source in
				if !source.isEmpty { storage.copyMemory(from: UnsafeRawBufferPointer(source)) }
				return true
			}
			if copiedWhole == nil {
				for (offset, byte) in utf8.enumerated() { storage[offset] = byte }
			}
		}
	}

	deinit {
		Self.wipe(storage)
		storage.deallocate()
	}

	func withUnsafeBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
		try body(UnsafeRawBufferPointer(storage))
	}

	private static func wipe(_ storage: UnsafeMutableRawBufferPointer) {
		guard let base = storage.baseAddress, !storage.isEmpty else { return }
		_ = memset_s(base, storage.count, 0, storage.count)
	}
}
