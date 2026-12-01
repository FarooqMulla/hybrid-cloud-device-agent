package dev.mobileagents.hybridagent

enum class DeviceToolRiskTier(val wireName: String) {
    READ_ONLY("read_only"),
    MUTATING("mutating"),
    DESTRUCTIVE("destructive")
}

data class DeviceToolDescriptor(
    val name: String,
    val description: String,
    val riskTier: DeviceToolRiskTier
)

data class DeviceCapabilityManifest(
    val sessionId: String,
    val platform: String = "Android",
    val osVersion: String = "16",
    val tools: List<DeviceToolDescriptor>
)

data class RemoteToolCallRequest(
    val callId: String,
    val toolName: String,
    val arguments: Map<String, String>,
    val riskTier: DeviceToolRiskTier
)

enum class DeviceToolObservationStatus(val wireName: String) {
    SUCCESS("success"),
    DENIED_BY_USER("denied_by_user"),
    EXECUTION_ERROR("execution_error")
}

data class DeviceToolObservationEnvelope(
    val callId: String,
    val toolName: String,
    val status: DeviceToolObservationStatus,
    val sanitizedPayload: String
)

sealed class CloudStreamEvent {
    data class ReasoningDelta(val text: String) : CloudStreamEvent()
    data class RemoteToolCall(val request: RemoteToolCallRequest) : CloudStreamEvent()
    data class FinalAnswer(val answer: String) : CloudStreamEvent()
}

sealed class ApprovalDecision {
    data class Approved(val biometricVerified: Boolean) : ApprovalDecision()
    data class Rejected(val reason: String) : ApprovalDecision()
}

fun interface DeviceToolApprovalHandler {
    fun requestApproval(request: RemoteToolCallRequest): ApprovalDecision
}

class PolicyBasedApprovalHandler : DeviceToolApprovalHandler {
    override fun requestApproval(request: RemoteToolCallRequest): ApprovalDecision {
        return if (request.riskTier == DeviceToolRiskTier.DESTRUCTIVE) {
            ApprovalDecision.Rejected("User declined destructive action")
        } else {
            ApprovalDecision.Approved(biometricVerified = true)
        }
    }
}

class OutboundObservationSanitizer {
    private val bearerRegex = Regex("Bearer\\s+[A-Za-z0-9\\-._~+/]+=*")
    private val ssnRegex = Regex("\\b\\d{3}-\\d{2}-\\d{4}\\b")

    fun sanitize(raw: String): String {
        return raw
            .replace(bearerRegex, "Bearer [REDACTED_TOKEN]")
            .replace(ssnRegex, "[REDACTED_SSN]")
    }
}

class OfflineObservationOutbox {
    private val pendingByCallId = linkedMapOf<String, DeviceToolObservationEnvelope>()
    private val deliveredCache = mutableMapOf<String, DeviceToolObservationEnvelope>()

    @Synchronized
    fun record(envelope: DeviceToolObservationEnvelope, isNetworkReachable: Boolean) {
        deliveredCache[envelope.callId] = envelope
        if (!isNetworkReachable) {
            pendingByCallId[envelope.callId] = envelope
        }
    }

    @Synchronized
    fun cachedObservation(callId: String): DeviceToolObservationEnvelope? = deliveredCache[callId]

    @Synchronized
    fun pendingCount(): Int = pendingByCallId.size

    @Synchronized
    fun flushPending(): List<DeviceToolObservationEnvelope> {
        val list = pendingByCallId.values.toList()
        pendingByCallId.clear()
        return list
    }
}

sealed class HybridAgentException(message: String) : RuntimeException(message) {
    class UnregisteredDeviceTool(val toolName: String) :
        HybridAgentException("Unregistered device tool: $toolName")
    class MaxCloudRoundTripsExceeded(val maxRoundTrips: Int) :
        HybridAgentException("Exceeded max cloud round-trips: $maxRoundTrips")
}

data class HybridDeviceToolExecutor(
    val descriptor: DeviceToolDescriptor,
    val handler: (Map<String, String>) -> String
)

interface CloudPlannerTransport {
    fun nextEvent(
        userGoal: String,
        manifest: DeviceCapabilityManifest,
        observations: List<DeviceToolObservationEnvelope>
    ): CloudStreamEvent
}

class MockCloudPlannerTransport : CloudPlannerTransport {
    override fun nextEvent(
        userGoal: String,
        manifest: DeviceCapabilityManifest,
        observations: List<DeviceToolObservationEnvelope>
    ): CloudStreamEvent {
        if (observations.isEmpty()) {
            return CloudStreamEvent.RemoteToolCall(
                RemoteToolCallRequest(
                    callId = "call-1",
                    toolName = "calendar.read_today",
                    arguments = mapOf("date" to "2026-12-01"),
                    riskTier = DeviceToolRiskTier.READ_ONLY
                )
            )
        }
        if (observations.size == 1) {
            return CloudStreamEvent.RemoteToolCall(
                RemoteToolCallRequest(
                    callId = "call-2",
                    toolName = "messages.send_eta",
                    arguments = mapOf("recipient" to "Jordan", "etaMinutes" to "15"),
                    riskTier = DeviceToolRiskTier.MUTATING
                )
            )
        }
        val summary = observations.joinToString("; ") {
            "${it.toolName}=${it.status.wireName}(${it.sanitizedPayload})"
        }
        return CloudStreamEvent.FinalAnswer("Hybrid plan finished for '$userGoal': $summary")
    }
}

data class HybridSessionReport(
    val finalAnswer: String,
    val observations: List<DeviceToolObservationEnvelope>,
    val reasoningTrace: List<String>
)

class HybridCloudDeviceCoordinator(
    executorsList: List<HybridDeviceToolExecutor> = defaultExecutors(),
    private val approvalHandler: DeviceToolApprovalHandler = PolicyBasedApprovalHandler(),
    private val sanitizer: OutboundObservationSanitizer = OutboundObservationSanitizer(),
    val outbox: OfflineObservationOutbox = OfflineObservationOutbox()
) {
    private val executors = executorsList.associateBy { it.descriptor.name }

    fun buildManifest(sessionId: String): DeviceCapabilityManifest {
        return DeviceCapabilityManifest(
            sessionId = sessionId,
            tools = executors.values.map { it.descriptor }.sortedBy { it.name }
        )
    }

    fun handleRemoteToolCall(
        request: RemoteToolCallRequest,
        isNetworkReachable: Boolean = true
    ): DeviceToolObservationEnvelope {
        outbox.cachedObservation(request.callId)?.let { return it }
        val executor = executors[request.toolName]
            ?: throw HybridAgentException.UnregisteredDeviceTool(request.toolName)

        if (executor.descriptor.riskTier != DeviceToolRiskTier.READ_ONLY ||
            request.riskTier != DeviceToolRiskTier.READ_ONLY
        ) {
            when (val decision = approvalHandler.requestApproval(request)) {
                is ApprovalDecision.Rejected -> {
                    val denied = DeviceToolObservationEnvelope(
                        callId = request.callId,
                        toolName = request.toolName,
                        status = DeviceToolObservationStatus.DENIED_BY_USER,
                        sanitizedPayload = sanitizer.sanitize(decision.reason)
                    )
                    outbox.record(denied, isNetworkReachable)
                    return denied
                }
                is ApprovalDecision.Approved -> Unit
            }
        }

        val rawOutput = executor.handler(request.arguments)
        val envelope = DeviceToolObservationEnvelope(
            callId = request.callId,
            toolName = request.toolName,
            status = DeviceToolObservationStatus.SUCCESS,
            sanitizedPayload = sanitizer.sanitize(rawOutput)
        )
        outbox.record(envelope, isNetworkReachable)
        return envelope
    }

    fun runHybridSession(
        sessionId: String,
        userGoal: String,
        planner: CloudPlannerTransport = MockCloudPlannerTransport(),
        maxRoundTrips: Int = 8
    ): HybridSessionReport {
        val manifest = buildManifest(sessionId)
        val observations = mutableListOf<DeviceToolObservationEnvelope>()
        val reasoningTrace = mutableListOf<String>()

        repeat(maxRoundTrips) {
            when (val event = planner.nextEvent(userGoal, manifest, observations)) {
                is CloudStreamEvent.ReasoningDelta -> reasoningTrace.add(event.text)
                is CloudStreamEvent.RemoteToolCall -> observations.add(handleRemoteToolCall(event.request))
                is CloudStreamEvent.FinalAnswer -> return HybridSessionReport(
                    finalAnswer = event.answer,
                    observations = observations,
                    reasoningTrace = reasoningTrace
                )
            }
        }
        throw HybridAgentException.MaxCloudRoundTripsExceeded(maxRoundTrips)
    }

    companion object {
        fun defaultExecutors(): List<HybridDeviceToolExecutor> = listOf(
            HybridDeviceToolExecutor(
                descriptor = DeviceToolDescriptor(
                    name = "calendar.read_today",
                    description = "Reads today's meetings from on-device calendar.",
                    riskTier = DeviceToolRiskTier.READ_ONLY
                ),
                handler = { args ->
                    val date = args["date"] ?: "today"
                    "{\"date\":\"$date\",\"nextMeeting\":\"Architecture Review\",\"auth\":\"Bearer secret_jwt_token_123\"}"
                }
            ),
            HybridDeviceToolExecutor(
                descriptor = DeviceToolDescriptor(
                    name = "messages.send_eta",
                    description = "Sends an SMS ETA update after user approval.",
                    riskTier = DeviceToolRiskTier.MUTATING
                ),
                handler = { args ->
                    val recipient = args["recipient"] ?: "Unknown"
                    val eta = args["etaMinutes"] ?: "10"
                    "{\"sentTo\":\"$recipient\",\"etaMinutes\":$eta}"
                }
            ),
            HybridDeviceToolExecutor(
                descriptor = DeviceToolDescriptor(
                    name = "files.delete_workspace",
                    description = "Deletes local workspace files.",
                    riskTier = DeviceToolRiskTier.DESTRUCTIVE
                ),
                handler = { "{\"deleted\":true}" }
            )
        )
    }
}
