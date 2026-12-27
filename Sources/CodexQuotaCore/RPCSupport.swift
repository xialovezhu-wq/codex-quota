import Foundation

public struct JSONLineBuffer: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ data: Data) -> [Data] {
        // The saved prefix has no LF. Search only the new bytes, even when
        // a response spans many pipe reads, and never shift a coalesced tail.
        var lines: [Data] = []
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            var start = 0
            while start < bytes.count,
                  let lf = memchr(base + start, 0x0A, bytes.count - start) {
                let end = base.distance(to: lf)
                buffer.append(contentsOf: bytes[start..<end])
                if !buffer.isEmpty {
                    lines.append(buffer)
                    buffer = Data()
                }
                start = end + 1
            }
            buffer.append(contentsOf: bytes[start...])
        }
        return lines
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }
}

public enum RPCRequestFactory {
    public static let allowedOutboundMethods: Set<String> = [
        "initialize",
        "initialized",
        "account/rateLimits/read"
    ]

    public static func initialize(id: Int) throws -> Data {
        try encode([
            "method": "initialize",
            "id": id,
            "params": [
                "clientInfo": [
                    "name": "codex_quota_companion",
                    "title": "Codex 余量",
                    "version": "1.0.0"
                ]
            ]
        ])
    }

    public static func initialized() throws -> Data {
        try encode([
            "method": "initialized",
            "params": [String: String]()
        ])
    }

    public static func readRateLimits(id: Int) throws -> Data {
        try encode([
            "method": "account/rateLimits/read",
            "id": id
        ])
    }

    private static func encode(_ object: [String: Any]) throws -> Data {
        guard
            let method = object["method"] as? String,
            allowedOutboundMethods.contains(method)
        else {
            throw RPCRequestError.disallowedMethod
        }
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A)
        return data
    }
}

public enum RPCRequestError: Error {
    case disallowedMethod
}

public struct BackoffSchedule: Sendable, Equatable {
    private let delays: [TimeInterval]
    private var index = 0

    public init(delays: [TimeInterval] = [5, 15, 30, 60]) {
        self.delays = delays.isEmpty ? [60] : delays
    }

    public mutating func next() -> TimeInterval {
        let value = delays[min(index, delays.count - 1)]
        index = min(index + 1, delays.count - 1)
        return value
    }

    public mutating func reset() {
        index = 0
    }
}
