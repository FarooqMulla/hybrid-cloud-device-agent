import Foundation

// MARK: - Capability Manifest & Tool Risk Tiers

public enum DeviceToolRiskTier: String, Sendable, Codable, Equatable {
    case readOnly = "read_only"
    case mutating = "mutating"
    case destructive = "destructive"
}

public struct DeviceToolDescriptor: Sendable, Codable, Equatable {
    public let name: String
    public let description: String
    public let riskTier: DeviceToolRiskTier

    public init(name: String, description: String, riskTier: DeviceToolRiskTier) {
        self.name = name
        self.description = description
        self.riskTier = riskTier
    }
}

public struct DeviceCapabilityManifest: Sendable, Codable, Equatable {
    public let sessionId: String
    public let platform: String
    public let osVersion: String
    public let tools: [DeviceToolDescriptor]

    public init(
        sessionId: String,
        platform: String = "iOS",
        osVersion: String = "18.0",
        tools: [DeviceToolDescriptor]
    ) {
        self.sessionId = sessionId
        self.platform = platform
        self.osVersion = osVersion
        self.tools = tools
    }
}

// MARK: - JSON-RPC / SSE Cloud-to-Device Tool Envelopes

public struct RemoteToolCallRequest: Sendable, Codable, Equatable {
    public let callId: String
    public let toolName: String
    public let arguments: [String: String]
    public let riskTier: DeviceToolRiskTier

    public init(
        callId: String,
        toolName: String,
        arguments: [String: String],
        riskTier: DeviceToolRiskTier
    ) {
        self.callId = callId
        self.toolName = toolName
        self.arguments = arguments
        self.riskTier = riskTier
    }
}

public enum DeviceToolObservationStatus: String, Sendable, Codable, Equatable {
    case success
    case deniedByUser = "denied_by_user"
    case executionError = "execution_error"
}

public struct DeviceToolObservationEnvelope: Sendable, Codable, Equatable {
    public let callId: String
    public let toolName: String
    public let status: DeviceToolObservationStatus
    public let sanitizedPayload: String

    public init(
        callId: String,
        toolName: String,
        status: DeviceToolObservationStatus,
        sanitizedPayload: String
    ) {
        self.callId = callId
        self.toolName = toolName
        self.status = status
        self.sanitizedPayload = sanitizedPayload
    }
}

public enum CloudStreamEvent: Sendable, Equatable {
    case reasoningDelta(String)
    case remoteToolCall(RemoteToolCallRequest)
    case finalAnswer(String)
}

// MARK: - Approval Gate & Outbound Privacy Sanitizer

public enum ApprovalDecision: Sendable, Equatable {
    case approved(biometricVerified: Bool)
    case rejected(reason: String)
}

public protocol DeviceToolApprovalHandler: Sendable {
    func requestApproval(for request: RemoteToolCallRequest) async -> ApprovalDecision
}

public struct PolicyBasedApprovalHandler: DeviceToolApprovalHandler {
    private let decisionProvider: @Sendable (RemoteToolCallRequest) async -> ApprovalDecision

    public init(
        decisionProvider: @escaping @Sendable (RemoteToolCallRequest) async -> ApprovalDecision = { req in
            req.riskTier == .destructive
                ? .rejected(reason: "User declined destructive action")
                : .approved(biometricVerified: true)
        }
    ) {
        self.decisionProvider = decisionProvider
    }

    public func requestApproval(for request: RemoteToolCallRequest) async -> ApprovalDecision {
        await decisionProvider(request)
    }
}

public struct OutboundObservationSanitizer: Sendable {
    public init() {}

    public func sanitize(_ raw: String) -> String {
        var result = raw
        // Redact Bearer / OAuth tokens and SSN-like patterns before sending observations to the cloud planner
        let patterns: [(String, String)] = [
            ("Bearer\\s+[A-Za-z0-9\\-\\._~\\+/]+=*", "Bearer [REDACTED_TOKEN]"),
            ("\\b\\d{3}-\\d{2}-\\d{4}\\b", "[REDACTED_SSN]")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: replacement)
            }
        }
        return result
    }
}

// MARK: - Idempotent Offline Outbox & Hybrid Bridge

public actor OfflineObservationOutbox {
    private var pendingByCallId: [String: DeviceToolObservationEnvelope] = [:]
    private var orderedIds: [String] = []
    private var deliveredCache: [String: DeviceToolObservationEnvelope] = [:]

    public init() {}

    public func record(_ envelope: DeviceToolObservationEnvelope, isNetworkReachable: Bool) {
        deliveredCache[envelope.callId] = envelope
        if !isNetworkReachable {
            if pendingByCallId[envelope.callId] == nil {
                orderedIds.append(envelope.callId)
            }
            pendingByCallId[envelope.callId] = envelope
        }
    }

    public func cachedObservation(forCallId callId: String) -> DeviceToolObservationEnvelope? {
        deliveredCache[callId]
    }

    public func pendingCount() -> Int {
        pendingByCallId.count
    }

    public func flushPending() -> [DeviceToolObservationEnvelope] {
        let flushed = orderedIds.compactMap { pendingByCallId[$0] }
        pendingByCallId.removeAll()
        orderedIds.removeAll()
        return flushed
    }
}

public enum HybridAgentError: Error, Sendable, Equatable {
    case unregisteredDeviceTool(String)
    case maxCloudRoundTripsExceeded(Int)
}

public struct HybridDeviceToolExecutor: Sendable {
    public let descriptor: DeviceToolDescriptor
    private let handler: @Sendable ([String: String]) async throws -> String

    public init(
        descriptor: DeviceToolDescriptor,
        handler: @escaping @Sendable ([String: String]) async throws -> String
    ) {
        self.descriptor = descriptor
        self.handler = handler
    }

    public func execute(arguments: [String: String]) async throws -> String {
        try await handler(arguments)
    }
}

public protocol CloudPlannerTransport: Sendable {
    func nextEvent(
        userGoal: String,
        manifest: DeviceCapabilityManifest,
        observations: [DeviceToolObservationEnvelope]
    ) async throws -> CloudStreamEvent
}

public struct MockCloudPlannerTransport: CloudPlannerTransport {
    public init() {}

    public func nextEvent(
        userGoal: String,
        manifest: DeviceCapabilityManifest,
        observations: [DeviceToolObservationEnvelope]
    ) async throws -> CloudStreamEvent {
        if observations.isEmpty {
            return .remoteToolCall(
                RemoteToolCallRequest(
                    callId: "call-1",
                    toolName: "calendar.read_today",
                    arguments: ["date": "2026-12-01"],
                    riskTier: .readOnly
                )
            )
        }
        if observations.count == 1 {
            return .remoteToolCall(
                RemoteToolCallRequest(
                    callId: "call-2",
                    toolName: "messages.send_eta",
                    arguments: ["recipient": "Jordan", "etaMinutes": "15"],
                    riskTier: .mutating
                )
            )
        }
        let summary = observations.map { "\($0.toolName)=\($0.status.rawValue)(\($0.sanitizedPayload))" }.joined(separator: "; ")
        return .finalAnswer("Hybrid plan finished for '\(userGoal)': \(summary)")
    }
}

public struct HybridSessionReport: Sendable, Equatable {
    public let finalAnswer: String
    public let observations: [DeviceToolObservationEnvelope]
    public let reasoningTrace: [String]

    public init(
        finalAnswer: String,
        observations: [DeviceToolObservationEnvelope],
        reasoningTrace: [String]
    ) {
        self.finalAnswer = finalAnswer
        self.observations = observations
        self.reasoningTrace = reasoningTrace
    }
}

public actor HybridCloudDeviceCoordinator {
    private var executors: [String: HybridDeviceToolExecutor] = [:]
    private let approvalHandler: any DeviceToolApprovalHandler
    private let sanitizer: OutboundObservationSanitizer
    public let outbox: OfflineObservationOutbox

    public init(
        executors: [HybridDeviceToolExecutor] = HybridCloudDeviceCoordinator.defaultExecutors(),
        approvalHandler: any DeviceToolApprovalHandler = PolicyBasedApprovalHandler(),
        sanitizer: OutboundObservationSanitizer = OutboundObservationSanitizer(),
        outbox: OfflineObservationOutbox = OfflineObservationOutbox()
    ) {
        for exec in executors {
            self.executors[exec.descriptor.name] = exec
        }
        self.approvalHandler = approvalHandler
        self.sanitizer = sanitizer
        self.outbox = outbox
    }

    public func buildManifest(sessionId: String) -> DeviceCapabilityManifest {
        let descriptors = executors.values.map(\.descriptor).sorted { $0.name < $1.name }
        return DeviceCapabilityManifest(sessionId: sessionId, tools: descriptors)
    }

    public func handleRemoteToolCall(
        _ request: RemoteToolCallRequest,
        isNetworkReachable: Bool = true
    ) async throws -> DeviceToolObservationEnvelope {
        if let existing = await outbox.cachedObservation(forCallId: request.callId) {
            return existing
        }
        guard let executor = executors[request.toolName] else {
            throw HybridAgentError.unregisteredDeviceTool(request.toolName)
        }

        if executor.descriptor.riskTier != .readOnly || request.riskTier != .readOnly {
            let decision = await approvalHandler.requestApproval(for: request)
            if case .rejected(let reason) = decision {
                let denied = DeviceToolObservationEnvelope(
                    callId: request.callId,
                    toolName: request.toolName,
                    status: .deniedByUser,
                    sanitizedPayload: sanitizer.sanitize(reason)
                )
                await outbox.record(denied, isNetworkReachable: isNetworkReachable)
                return denied
            }
        }

        let rawOutput = try await executor.execute(arguments: request.arguments)
        let envelope = DeviceToolObservationEnvelope(
            callId: request.callId,
            toolName: request.toolName,
            status: .success,
            sanitizedPayload: sanitizer.sanitize(rawOutput)
        )
        await outbox.record(envelope, isNetworkReachable: isNetworkReachable)
        return envelope
    }

    public func runHybridSession(
        sessionId: String,
        userGoal: String,
        planner: any CloudPlannerTransport = MockCloudPlannerTransport(),
        maxRoundTrips: Int = 8
    ) async throws -> HybridSessionReport {
        let manifest = buildManifest(sessionId: sessionId)
        var observations: [DeviceToolObservationEnvelope] = []
        var reasoningTrace: [String] = []

        for _ in 0..<maxRoundTrips {
            let event = try await planner.nextEvent(
                userGoal: userGoal,
                manifest: manifest,
                observations: observations
            )
            switch event {
            case .reasoningDelta(let delta):
                reasoningTrace.append(delta)
            case .remoteToolCall(let call):
                let obs = try await handleRemoteToolCall(call)
                observations.append(obs)
            case .finalAnswer(let answer):
                return HybridSessionReport(
                    finalAnswer: answer,
                    observations: observations,
                    reasoningTrace: reasoningTrace
                )
            }
        }
        throw HybridAgentError.maxCloudRoundTripsExceeded(maxRoundTrips)
    }

    public static func defaultExecutors() -> [HybridDeviceToolExecutor] {
        [
            HybridDeviceToolExecutor(
                descriptor: DeviceToolDescriptor(
                    name: "calendar.read_today",
                    description: "Reads today's meetings from on-device calendar.",
                    riskTier: .readOnly
                ),
                handler: { args in
                    let date = args["date"] ?? "today"
                    return "{\"date\":\"\(date)\",\"nextMeeting\":\"Architecture Review\",\"auth\":\"Bearer secret_jwt_token_123\"}"
                }
            ),
            HybridDeviceToolExecutor(
                descriptor: DeviceToolDescriptor(
                    name: "messages.send_eta",
                    description: "Sends an SMS/iMessage ETA update after user approval.",
                    riskTier: .mutating
                ),
                handler: { args in
                    let recipient = args["recipient"] ?? "Unknown"
                    let eta = args["etaMinutes"] ?? "10"
                    return "{\"sentTo\":\"\(recipient)\",\"etaMinutes\":\(eta)}"
                }
            ),
            HybridDeviceToolExecutor(
                descriptor: DeviceToolDescriptor(
                    name: "files.delete_workspace",
                    description: "Deletes local workspace files.",
                    riskTier: .destructive
                ),
                handler: { _ in
                    return "{\"deleted\":true}"
                }
            )
        ]
    }
}
