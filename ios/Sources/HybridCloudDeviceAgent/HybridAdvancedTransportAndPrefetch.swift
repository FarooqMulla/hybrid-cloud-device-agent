import Foundation

// MARK: - 1. Bidirectional SSE Stream Codec with Last-Event-ID Resumption

public struct SSEWireFrame: Sendable, Equatable {
    public let id: String?
    public let event: String
    public let data: String
    public let retryMilliseconds: Int?

    public init(id: String? = nil, event: String = "message", data: String, retryMilliseconds: Int? = nil) {
        self.id = id
        self.event = event
        self.data = data
        self.retryMilliseconds = retryMilliseconds
    }
}

public struct SSEStreamCodec: Sendable {
    public init() {}

    public func encode(_ frame: SSEWireFrame) -> String {
        var lines: [String] = []
        if let id = frame.id { lines.append("id: \(id)") }
        lines.append("event: \(frame.event)")
        if let retry = frame.retryMilliseconds { lines.append("retry: \(retry)") }
        for line in frame.data.split(separator: "\n", omittingEmptySubsequences: false) {
            lines.append("data: \(line)")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    public func decodeFrames(from rawStream: String, afterEventId: String? = nil) -> [SSEWireFrame] {
        let blocks = rawStream.components(separatedBy: "\n\n")
        var frames: [SSEWireFrame] = []
        var passedCursor = (afterEventId == nil)

        for block in blocks {
            let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            var id: String?
            var event = "message"
            var retry: Int?
            var dataLines: [String] = []

            for line in trimmed.components(separatedBy: "\n") {
                if line.hasPrefix("id:") {
                    id = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("event:") {
                    event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("retry:") {
                    retry = Int(line.dropFirst(6).trimmingCharacters(in: .whitespaces))
                } else if line.hasPrefix("data:") {
                    dataLines.append(line.dropFirst(5).trimmingCharacters(in: .whitespaces))
                }
            }

            let frame = SSEWireFrame(
                id: id,
                event: event,
                data: dataLines.joined(separator: "\n"),
                retryMilliseconds: retry
            )
            if !passedCursor {
                if id == afterEventId {
                    passedCursor = true
                }
                continue
            }
            frames.append(frame)
        }
        return frames
    }
}

// MARK: - 2. Speculative Read-Only Device Tool Prefetcher

public actor SpeculativeDeviceToolPrefetcher {
    private var cache: [String: String] = [:]
    public private(set) var prefetchedTools: [String] = []

    public init() {}

    public func prefetchLikelyTools(
        forUserGoal userGoal: String,
        coordinator: HybridCloudDeviceCoordinator
    ) async throws {
        let lower = userGoal.lowercased()
        if lower.contains("meeting") || lower.contains("calendar") || lower.contains("schedule") {
            let obs = try await coordinator.handleRemoteToolCall(
                RemoteToolCallRequest(
                    callId: "prefetch-cal-1",
                    toolName: "calendar.read_today",
                    arguments: ["date": "2026-12-01"],
                    riskTier: .readOnly
                )
            )
            cache["calendar.read_today"] = obs.sanitizedPayload
            prefetchedTools.append("calendar.read_today")
        }
    }

    public func cachedPayload(forTool toolName: String) -> String? {
        cache[toolName]
    }
}

// MARK: - 3. Cryptographic Envelope Signer & Replay Nonce Guard

public actor EnvelopeSignatureGuard {
    private let sharedSecret: String
    private var seenNonces: Set<String> = []

    public init(sharedSecret: String = "mobile-hybrid-default-secret") {
        self.sharedSecret = sharedSecret
    }

    public nonisolated func sign(callId: String, toolName: String, nonce: String) -> String {
        let payload = "\(callId)|\(toolName)|\(nonce)|\(sharedSecret)"
        var hash: UInt64 = 14695981039346656037
        for byte in payload.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llx", hash)
    }

    public func verifyAndRecordNonce(
        callId: String,
        toolName: String,
        nonce: String,
        signature: String
    ) -> Bool {
        guard !seenNonces.contains(nonce) else { return false }
        let expected = sign(callId: callId, toolName: toolName, nonce: nonce)
        guard expected == signature else { return false }
        seenNonces.insert(nonce)
        return true
    }
}
