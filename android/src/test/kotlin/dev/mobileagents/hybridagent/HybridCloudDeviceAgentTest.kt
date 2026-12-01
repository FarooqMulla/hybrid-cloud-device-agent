package dev.mobileagents.hybridagent

import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class HybridCloudDeviceAgentTest {

    @Test
    fun executesHybridSessionWithSanitizationAndApproval() {
        val coordinator = HybridCloudDeviceCoordinator()
        val report = coordinator.runHybridSession(
            sessionId = "sess-101",
            userGoal = "Check my next meeting and text Jordan my ETA"
        )

        assertEquals(2, report.observations.size)
        assertEquals("calendar.read_today", report.observations[0].toolName)
        assertEquals(DeviceToolObservationStatus.SUCCESS, report.observations[0].status)
        assertTrue(report.observations[0].sanitizedPayload.contains("Bearer [REDACTED_TOKEN]"))
        assertFalse(report.observations[0].sanitizedPayload.contains("secret_jwt_token_123"))

        assertEquals("messages.send_eta", report.observations[1].toolName)
        assertEquals(DeviceToolObservationStatus.SUCCESS, report.observations[1].status)
        assertTrue(report.finalAnswer.contains("calendar.read_today=success"))
        assertTrue(report.finalAnswer.contains("messages.send_eta=success"))
    }

    @Test
    fun blocksDestructiveToolCallOnRejection() {
        val coordinator = HybridCloudDeviceCoordinator()
        val obs = coordinator.handleRemoteToolCall(
            RemoteToolCallRequest(
                callId = "call-del-1",
                toolName = "files.delete_workspace",
                arguments = emptyMap(),
                riskTier = DeviceToolRiskTier.DESTRUCTIVE
            )
        )

        assertEquals(DeviceToolObservationStatus.DENIED_BY_USER, obs.status)
        assertTrue(obs.sanitizedPayload.contains("User declined destructive action"))
    }

    @Test
    fun deduplicatesAndBuffersOfflineObservations() {
        val invocations = AtomicInteger(0)
        val customTool = HybridDeviceToolExecutor(
            descriptor = DeviceToolDescriptor(
                name = "location.current",
                description = "Reads current GPS coordinates",
                riskTier = DeviceToolRiskTier.READ_ONLY
            ),
            handler = {
                val count = invocations.incrementAndGet()
                "{\"lat\":47.6062,\"lon\":-122.3321,\"invocation\":$count}"
            }
        )

        val coordinator = HybridCloudDeviceCoordinator(executorsList = listOf(customTool))
        val request = RemoteToolCallRequest(
            callId = "call-loc-77",
            toolName = "location.current",
            arguments = emptyMap(),
            riskTier = DeviceToolRiskTier.READ_ONLY
        )

        val first = coordinator.handleRemoteToolCall(request, isNetworkReachable = false)
        val replay = coordinator.handleRemoteToolCall(request, isNetworkReachable = false)

        assertEquals(first, replay)
        assertEquals(1, invocations.get())
        assertEquals(1, coordinator.outbox.pendingCount())

        val flushed = coordinator.outbox.flushPending()
        assertEquals(1, flushed.size)
        assertEquals("call-loc-77", flushed[0].callId)
        assertEquals(0, coordinator.outbox.pendingCount())
    }

    @Test
    fun sseResumptionSpeculativePrefetchAndNonceVerification() {
        val codec = SSEStreamCodec()
        val rawStream = listOf(
            codec.encode(SSEWireFrame(id = "evt-1", event = "reasoning", data = "Thinking step 1")),
            codec.encode(SSEWireFrame(id = "evt-2", event = "tool_call", data = "{\"name\":\"calendar.read_today\"}"))
        ).joinToString("\n")

        val resumed = codec.decodeFrames(rawStream, afterEventId = "evt-1")
        assertEquals(1, resumed.size)
        assertEquals("evt-2", resumed[0].id)
        assertEquals("tool_call", resumed[0].event)

        val coordinator = HybridCloudDeviceCoordinator()
        val prefetcher = SpeculativeDeviceToolPrefetcher()
        prefetcher.prefetchLikelyTools("Check my meeting schedule today", coordinator)
        assertEquals(listOf("calendar.read_today"), prefetcher.prefetchedTools)
        assertTrue(prefetcher.cachedPayload("calendar.read_today")!!.contains("Architecture Review"))

        val signer = EnvelopeSignatureGuard("test-key")
        val sig = signer.sign("c1", "calendar.read_today", "n-100")
        assertTrue(signer.verifyAndRecordNonce("c1", "calendar.read_today", "n-100", sig))
        assertFalse(signer.verifyAndRecordNonce("c1", "calendar.read_today", "n-100", sig))
    }
}
