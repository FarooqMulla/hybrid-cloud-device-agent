package dev.mobileagents.hybridagent

data class SSEWireFrame(
    val id: String? = null,
    val event: String = "message",
    val data: String,
    val retryMilliseconds: Int? = null
)

class SSEStreamCodec {
    fun encode(frame: SSEWireFrame): String {
        val lines = mutableListOf<String>()
        if (frame.id != null) lines.add("id: ${frame.id}")
        lines.add("event: ${frame.event}")
        if (frame.retryMilliseconds != null) lines.add("retry: ${frame.retryMilliseconds}")
        for (line in frame.data.split("\n")) {
            lines.add("data: $line")
        }
        lines.add("")
        return lines.joinToString("\n")
    }

    fun decodeFrames(rawStream: String, afterEventId: String? = null): List<SSEWireFrame> {
        val blocks = rawStream.split("\n\n")
        val frames = mutableListOf<SSEWireFrame>()
        var passedCursor = (afterEventId == null)

        for (block in blocks) {
            val trimmed = block.trim()
            if (trimmed.isEmpty()) continue

            var id: String? = null
            var event = "message"
            var retry: Int? = null
            val dataLines = mutableListOf<String>()

            for (line in trimmed.split("\n")) {
                when {
                    line.startsWith("id:") -> id = line.substring(3).trim()
                    line.startsWith("event:") -> event = line.substring(6).trim()
                    line.startsWith("retry:") -> retry = line.substring(6).trim().toIntOrNull()
                    line.startsWith("data:") -> dataLines.add(line.substring(5).trim())
                }
            }

            if (!passedCursor) {
                if (id == afterEventId) passedCursor = true
                continue
            }
            frames.add(SSEWireFrame(id, event, dataLines.joinToString("\n"), retry))
        }
        return frames
    }
}

class SpeculativeDeviceToolPrefetcher {
    private val cache = mutableMapOf<String, String>()
    val prefetchedTools = mutableListOf<String>()

    @Synchronized
    fun prefetchLikelyTools(userGoal: String, coordinator: HybridCloudDeviceCoordinator) {
        val lower = userGoal.lowercase()
        if ("meeting" in lower || "calendar" in lower || "schedule" in lower) {
            val obs = coordinator.handleRemoteToolCall(
                RemoteToolCallRequest(
                    callId = "prefetch-cal-1",
                    toolName = "calendar.read_today",
                    arguments = mapOf("date" to "2026-12-01"),
                    riskTier = DeviceToolRiskTier.READ_ONLY
                )
            )
            cache["calendar.read_today"] = obs.sanitizedPayload
            prefetchedTools.add("calendar.read_today")
        }
    }

    @Synchronized
    fun cachedPayload(toolName: String): String? = cache[toolName]
}

class EnvelopeSignatureGuard(
    private val sharedSecret: String = "mobile-hybrid-default-secret"
) {
    private val seenNonces = mutableSetOf<String>()

    fun sign(callId: String, toolName: String, nonce: String): String {
        val payload = "$callId|$toolName|$nonce|$sharedSecret"
        var hash = -3750763034362895579L
        for (b in payload.encodeToByteArray()) {
            hash = hash xor (b.toLong() and 0xffL)
            hash *= 1099511628211L
        }
        return java.lang.Long.toUnsignedString(hash, 16).padStart(16, '0')
    }

    @Synchronized
    fun verifyAndRecordNonce(
        callId: String,
        toolName: String,
        nonce: String,
        signature: String
    ): Boolean {
        if (seenNonces.contains(nonce)) return false
        if (sign(callId, toolName, nonce) != signature) return false
        seenNonces.add(nonce)
        return true
    }
}
