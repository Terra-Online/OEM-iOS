import Metal
import os

enum MetalShaders {
    private static let libraries = MetalPipelineCache<ObjectIdentifier, MTLLibrary>()

    static func library(for device: MTLDevice) throws -> MTLLibrary {
        try libraries.value(for: ObjectIdentifier(device)) {
            try device.makeDefaultLibrary(bundle: .main)
        }
    }
}

/// Shares immutable Metal resources between renderer instances. A failed creation can be retried.
final class MetalPipelineCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private let values = OSAllocatedUnfairLock(initialState: [Key: Value]())
    private let creationLock = NSLock()

    func cachedValue(for key: Key) -> Value? {
        values.withLock { $0[key] }
    }

    func value(for key: Key, create: () throws -> Value) rethrows -> Value {
        if let cached = cachedValue(for: key) { return cached }
        return try creationLock.withLock {
            if let cached = cachedValue(for: key) { return cached }
            let result = try create()
            values.withLock { $0[key] = result }
            return result
        }
    }
}
