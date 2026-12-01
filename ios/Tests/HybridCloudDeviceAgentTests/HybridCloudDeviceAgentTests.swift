import Testing
@testable import HybridCloudDeviceAgent

@Suite("HybridCloudDeviceAgent Tests")
struct HybridCloudDeviceAgentTests {

    @Test("Executes multi-step cloud planner session with automatic read-only and approved mutating device tools")
    func executesHybridSessionWithSanitizationAndApproval() async throws {
        let coordinator = HybridCloudDeviceCoordinator()
        let report = try await coordinator.runHybridSession(
            sessionId: "sess-101",
            userGoal: "Check my next meeting and text Jordan my ETA"
        )

        #expect(report.observations.count == 2)
        #expect(report.observations[0].toolName == "calendar.read_today")
        #expect(report.observations[0].status == .success)
        // Verify outbound sanitizer stripped the Bearer token before sending to cloud
        #expect(report.observations[0].sanitizedPayload.contains("Bearer [REDACTED_TOKEN]"))
        #expect(!report.observations[0].sanitizedPayload.contains("secret_jwt_token_123"))

        #expect(report.observations[1].toolName == "messages.send_eta")
        #expect(report.observations[1].status == .success)
        #expect(report.finalAnswer.contains("calendar.read_today=success"))
        #expect(report.finalAnswer.contains("messages.send_eta=success"))
    }

    @Test("Blocks destructive remote tool calls when user rejects approval gate")
    func blocksDestructiveToolCallOnRejection() async throws {
        let coordinator = HybridCloudDeviceCoordinator()
        let obs = try await coordinator.handleRemoteToolCall(
            RemoteToolCallRequest(
                callId: "call-del-1",
                toolName: "files.delete_workspace",
                arguments: [:],
                riskTier: .destructive
            )
        )

        #expect(obs.status == .deniedByUser)
        #expect(obs.sanitizedPayload.contains("User declined destructive action"))
    }

    @Test("Deduplicates replayed callIds and buffers offline observations until reconnect")
    func deduplicatesAndBuffersOfflineObservations() async throws {
        let counter = CounterBox()
        let customTool = HybridDeviceToolExecutor(
            descriptor: DeviceToolDescriptor(
                name: "location.current",
                description: "Reads current GPS coordinates",
                riskTier: .readOnly
            ),
            handler: { _ in
                let count = await counter.increment()
                return "{\"lat\":47.6062,\"lon\":-122.3321,\"invocation\":\(count)}"
            }
        )

        let coordinator = HybridCloudDeviceCoordinator(executors: [customTool])
        let request = RemoteToolCallRequest(
            callId: "call-loc-77",
            toolName: "location.current",
            arguments: [:],
            riskTier: .readOnly
        )

        let first = try await coordinator.handleRemoteToolCall(request, isNetworkReachable: false)
        let replay = try await coordinator.handleRemoteToolCall(request, isNetworkReachable: false)

        #expect(first == replay)
        #expect(await counter.value() == 1)
        #expect(await coordinator.outbox.pendingCount() == 1)

        let flushed = await coordinator.outbox.flushPending()
        #expect(flushed.count == 1)
        #expect(flushed[0].callId == "call-loc-77")
        #expect(await coordinator.outbox.pendingCount() == 0)
    }

    @Test("Decodes SSE stream with Last-Event-ID cursor, prefetches likely tools, and verifies HMAC nonces")
    func sseResumptionSpeculativePrefetchAndNonceVerification() async throws {
        let codec = SSEStreamCodec()
        let rawStream = [
            codec.encode(SSEWireFrame(id: "evt-1", event: "reasoning", data: "Thinking step 1")),
            codec.encode(SSEWireFrame(id: "evt-2", event: "tool_call", data: "{\"name\":\"calendar.read_today\"}"))
        ].joined(separator: "\n")

        let resumed = codec.decodeFrames(from: rawStream, afterEventId: "evt-1")
        #expect(resumed.count == 1)
        #expect(resumed[0].id == "evt-2")
        #expect(resumed[0].event == "tool_call")

        let coordinator = HybridCloudDeviceCoordinator()
        let prefetcher = SpeculativeDeviceToolPrefetcher()
        try await prefetcher.prefetchLikelyTools(
            forUserGoal: "Check my meeting schedule today",
            coordinator: coordinator
        )
        #expect(await prefetcher.prefetchedTools == ["calendar.read_today"])
        #expect(await prefetcher.cachedPayload(forTool: "calendar.read_today")?.contains("Architecture Review") == true)

        let signer = EnvelopeSignatureGuard(sharedSecret: "test-key")
        let sig = signer.sign(callId: "c1", toolName: "calendar.read_today", nonce: "n-100")
        let firstVerify = await signer.verifyAndRecordNonce(callId: "c1", toolName: "calendar.read_today", nonce: "n-100", signature: sig)
        let replayVerify = await signer.verifyAndRecordNonce(callId: "c1", toolName: "calendar.read_today", nonce: "n-100", signature: sig)
        #expect(firstVerify == true)
        #expect(replayVerify == false)
    }
}

actor CounterBox {
    private var count = 0
    func increment() -> Int {
        count += 1
        return count
    }
    func value() -> Int { count }
}
