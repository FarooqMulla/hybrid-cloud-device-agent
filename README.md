# Hybrid Cloud Planner + On-Device Tool Executor (`hybrid-cloud-device-agent`)

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE) ![Swift 6](https://img.shields.io/badge/Swift-6-orange.svg) ![Kotlin 2.0](https://img.shields.io/badge/Kotlin-2.0-purple.svg) ![Platforms](https://img.shields.io/badge/platforms-iOS%20%7C%20Android-lightgrey.svg)

> **Hybrid Cloud-to-Device Mobile AI Agent Runtime for iOS (Swift 6) & Android (Kotlin):**  
> A cross-platform reference implementation where a frontier Cloud LLM performs deep multi-step planning over resumable SSE while the iOS/Android device acts as a secure, capability-scoped **Remote Tool Executor** with speculative local prefetching, cryptographic nonce verification, risk-tiered human approval gates, outbound PII/token scrubbing, and idempotent offline outbox replay.

> **Status: reference implementation (v0.1.0).** The core logic is plain Swift (Foundation) and plain Kotlin (JVM) with unit tests. Platform integrations such as the cloud LLM, the SSE transport and the device tool APIs are modeled as types and simulated in the tests; your app connects them to the real system APIs.
>
> **Free and open source:** released under the [MIT License](LICENSE), so you can use it in personal and commercial apps.

---

## Why the Hybrid Architecture Dominates Production Mobile Apps

On-device SLMs (3B–4B parameters) excel at single-turn intent routing and local privacy, but struggle with 10+ step reasoning chains, complex tool orchestration, and large document synthesis. Conversely, cloud orchestrators cannot directly access the user's on-device `EventKit`/`CalendarContract`, `Contacts`, `HealthKit`/`Health Connect`, `CoreLocation`, or local app database.

`hybrid-cloud-device-agent` bridges that gap cleanly:

1. **Dynamic Capability Handshake (`DeviceCapabilityManifest`):** On session start, the mobile app advertises the exact set of local tools available on this device, OS version, and risk tier (`read_only`, `mutating`, `destructive`).
2. **Risk-Tiered Approval Gate (`DeviceToolApprovalHandler`):** `read_only` tools execute immediately in-process; `mutating` and `destructive` tool calls pause the stream and request explicit user/biometric confirmation before running.
3. **Outbound Observation Sanitizer (`OutboundObservationSanitizer`):** Scrubs sensitive tokens (`Bearer ...`) and PII patterns (`SSN`, secrets) from local tool outputs *before* transmitting observations back to the cloud LLM.
4. **Idempotent Offline Outbox (`OfflineObservationOutbox`):** Mobile connections drop inside elevators and subways. Every `callId` execution is cached for idempotency so retried cloud requests never double-execute a mutating tool (like sending an SMS twice), and pending observations are queued until connectivity returns.

---

## How & Why This Is Useful for Mobile (iOS & Android)

| Mobile Constraint / Challenge | Why Pure Cloud or Pure Local Falls Short | How `hybrid-cloud-device-agent` Solves It on Mobile |
| :--- | :--- | :--- |
| **Deep Multi-Step Reasoning + Local Device Data** | Cloud LLMs can plan 15-step workflows but cannot read on-device `EventKit`, `Contacts`, `HealthKit`, or `CoreLocation`. | Cloud acts as the **Planner** over SSE while the phone acts as a secure **Remote Tool Executor** via `DeviceCapabilityManifest`. |
| **Subway / Elevator Cellular Dropouts** | Mid-stream SSE disconnects lose tool execution results or cause the cloud to re-send a mutating tool call (e.g., sending an SMS twice). | `SSEStreamCodec` resumes from the exact `Last-Event-ID` cursor, and `OfflineObservationOutbox` deduplicates by `callId`. |
| **Cloud Round-Trip Latency on Mobile Networks** | Waiting 400–800ms over 5G for the cloud's first tool call makes mobile UI feel sluggish. | `SpeculativeDeviceToolPrefetcher` predicts likely `read_only` local tools (calendar/location) from the user's prompt and warms the cache while the cloud handshake is in flight. |
| **Untrusted or Replayed Remote Tool Calls** | A compromised proxy or replayed packet could trigger unauthorized local device actions. | `EnvelopeSignatureGuard` verifies FNV-1a/HMAC signatures with one-time nonces, and `OutboundObservationSanitizer` strips `Bearer` tokens and SSNs before results leave the phone. |

### Real-World Mobile Use Cases
- **Travel & Commute Coordinator:** Cloud LLM reasons over live flight delays and multi-leg itineraries while calling back into the phone's `CoreLocation`/`FusedLocation`, `EventKit`/`CalendarContract`, and SMS composer.
- **Enterprise Field Service Copilot:** Cloud orchestrator analyzes service manuals and schematics while reading local Bluetooth/NFC sensor tools and offline-queuing inspection updates when the technician enters a basement.

---

## 1. End-to-End Flow Diagram

```mermaid
%%{init: {'flowchart': {'curve': 'basis', 'nodeSpacing': 38, 'rankSpacing': 46}, 'theme': 'base', 'themeVariables': {'fontFamily': 'system-ui, -apple-system, sans-serif', 'lineColor': '#64748b'}}}%%
flowchart TD
    classDef entry fill:#0f172a,stroke:#38bdf8,stroke-width:2.5px,color:#f8fafc,rx:20,ry:20;
    classDef process fill:#1e293b,stroke:#818cf8,stroke-width:2px,color:#f8fafc,rx:14,ry:14;
    classDef guard fill:#1e1b4b,stroke:#f59e0b,stroke-width:2px,color:#fef3c7,rx:14,ry:14;
    classDef error fill:#3f1d2e,stroke:#f43f5e,stroke-width:2px,color:#ffe4e6,rx:14,ry:14;
    classDef success fill:#064e3b,stroke:#10b981,stroke-width:2.5px,color:#ecfdf5,rx:20,ry:20;

    Goal(["📱 User Goal on Mobile"]):::entry ==> Prefetch("⚡ SpeculativeDeviceToolPrefetcher<br/>Pre-Run Likely READ_ONLY Local Tools"):::process
    Goal ==> Handshake("📋 DeviceCapabilityManifest<br/>Advertise OS Version + Tool Schemas + Risk Tiers"):::process
    Handshake ==> SSE("📡 SSEStreamCodec<br/>Open / Resume Stream (afterEventId Cursor)"):::process

    SSE ==> Frame("📩 Receive RemoteToolCallEnvelope<br/>(callId, toolName, args, riskTier, nonce, sig)"):::process
    Frame ==> SigGuard{"🔐 EnvelopeSignatureGuard<br/>Valid Signature & Fresh Nonce?"}:::guard
    SigGuard -.->|"Invalid or Replayed Nonce"| RejectSig(["🛑 Drop Tampered Frame"]):::error
    SigGuard ==>|"Verified"| Dedup{"♻️ callId Already in<br/>Idempotency Cache?"}:::guard

    Dedup ==>|"Yes (Network Retry)"| ReplayCache("📦 Return Cached Sanitized Observation<br/>(Zero Double-Execution)"):::process
    Dedup ==>|"No (First Execution)"| TierCheck{"🛡️ Tool Risk Tier?"}:::guard

    TierCheck ==>|"READ_ONLY"| CheckPrefetch{"In Speculative<br/>Prefetch Cache?"}:::guard
    CheckPrefetch ==>|"Cache Hit (0 ms)"| Sanitize("🧹 OutboundObservationSanitizer<br/>Scrub Bearer Tokens, Keys & SSNs"):::guard
    CheckPrefetch ==>|"Cache Miss"| ExecLocal("🛠️ Execute Native iOS / Android Tool"):::process

    TierCheck ==>|"MUTATING / DESTRUCTIVE"| ApprovalGate{"👤 DeviceToolApprovalHandler<br/>User Confirmed?"}:::guard
    ApprovalGate -.->|"Denied by User"| DeniedObs("🚫 Emit status = denied_by_user"):::error
    ApprovalGate ==>|"Approved"| ExecLocal

    ExecLocal ==> Sanitize
    Sanitize ==> NetCheck{"📶 Device Online?"}:::guard
    NetCheck -.->|"Offline (Subway / Tunnel)"| Outbox("📥 OfflineObservationOutbox<br/>Buffer Until Reconnect & Flush"):::guard
    NetCheck ==>|"Online"| SendCloud("☁️ Stream Observation to Cloud Planner"):::process
    Outbox -.->|"Reconnected"| SendCloud
    ReplayCache ==> SendCloud
    DeniedObs -.-> SendCloud
    SendCloud ==> Final(["✅ HybridSessionReport + Final Answer"]):::success
```

---

## 2. Chronological Sequence Diagram

```mermaid
sequenceDiagram
    autonumber
    actor User as Mobile User
    participant Prefetch as SpeculativePrefetcher
    participant Coord as HybridCloudDeviceCoordinator
    participant Guard as SignatureGuard + Sanitizer
    participant Outbox as OfflineObservationOutbox
    participant Cloud as Cloud Frontier Planner (SSE)

    User->>Coord: runHybridSession("Check my meeting today and text Jordan my ETA")
    par Speculative Local Warmup
        Coord->>Prefetch: prefetchLikelyTools(userGoal)
        Prefetch->>Coord: Pre-execute READ_ONLY "calendar.read_today" (<10ms)
    and Cloud Session Handshake
        Coord->>Cloud: POST /session (DeviceCapabilityManifest)
    end

    Cloud-->>Coord: SSE Event id=evt-1: RemoteToolCall(callId="c1", tool="calendar.read_today", READ_ONLY)
    Coord->>Guard: verifyAndRecordNonce(callId="c1", nonce, sig)
    Guard-->>Coord: Valid
    Coord->>Prefetch: cachedPayload("calendar.read_today") -> Cache Hit!
    Coord->>Guard: sanitize(rawObservation) -> Scrubs "Bearer secret_jwt..."
    Guard-->>Cloud: Sanitized Observation(callId="c1")

    Cloud-->>Coord: SSE Event id=evt-2: RemoteToolCall(callId="c2", tool="messages.send_eta", MUTATING)
    Coord->>User: Request Inline Approval ("Send ETA 5:15 PM to Jordan?")
    User-->>Coord: Approved
    Coord->>Coord: Execute messages.send_eta (Idempotent by callId="c2")

    alt Network Drops Mid-Turn
        Coord->>Outbox: Enqueue Observation(callId="c2")
        Note over Coord,Cloud: Phone reconnects -> SSEStreamCodec resumes with afterEventId="evt-2"
        Outbox->>Cloud: flushPending() -> Delivers Observation(callId="c2")
    else Network Online
        Coord->>Cloud: Deliver Observation(callId="c2")
    end

    Cloud-->>Coord: Final Synthesized Answer
    Coord-->>User: HybridSessionReport
```

---

## 3. Video Walkthrough & Visualization Explanation

![Hybrid Cloud-Device Agent Animated Walkthrough](assets/walkthrough.gif)

> 🎬 **Full HD Video Format:** [▶️ Watch / Download `assets/walkthrough.mp4` (1280×720 H.264 Video)](assets/walkthrough.mp4)

### Stage-by-Stage Video Walkthrough
1. **Stage 1 — Handshake & Speculative Prefetch (`DeviceCapabilityManifest` + `SpeculativeDeviceToolPrefetcher`):** While the initial cloud SSE handshake is in flight over cellular radio, the phone predicts and pre-executes safe `read_only` tools (`calendar.read_today`) in `8 ms`.
2. **Stage 2 — Nonce & Signature Verification (`EnvelopeSignatureGuard`):** Verifies the incoming SSE tool call's signature and one-time nonce to prevent replay attacks, then serves the prefetched calendar event immediately.
3. **Stage 3 — Outbound PII & Secret Scrubbing (`OutboundObservationSanitizer`):** Redacts `Bearer secret_jwt_token_123` and SSN patterns into `[REDACTED_TOKEN]` before the observation leaves the phone.
4. **Stage 4 — Mutating Tool Approval & Call-ID Idempotency (`DeviceToolApprovalHandler`):** Pauses `messages.send_eta` for explicit user confirmation and caches the result by `callId` so network retries never double-send an SMS.
5. **Stage 5 — Resumable SSE & Offline Outbox Flush (`SSEStreamCodec` + `OfflineObservationOutbox`):** If connectivity drops in a subway tunnel, observations are queued locally and flushed once the stream resumes from `Last-Event-ID: evt-2`.

---

## Repository Structure

```text
hybrid-cloud-device-agent/
├── README.md
├── Package.swift                                    # Swift Package Manager manifest (sources live in ios/)
├── .gitignore
├── validate.sh                                         # Runs both iOS & Android test suites
├── ios/
│   ├── Package.swift                                   # Swift 6.0 Package (iOS 17+ / macOS 14+)
│   ├── Sources/HybridCloudDeviceAgent/
│   │   ├── HybridCloudDeviceAgent.swift                # Core Cloud-to-Device Coordinator & Offline Outbox
│   │   └── HybridAdvancedTransportAndPrefetch.swift    # SSE Last-Event-ID codec, Speculative Prefetcher, Nonce/HMAC Guard
│   └── Tests/HybridCloudDeviceAgentTests/
│       └── HybridCloudDeviceAgentTests.swift           # Swift Testing (@Test) suite
└── android/
    ├── settings.gradle.kts
    ├── build.gradle.kts                                # Kotlin 2.0.21 + JUnit 5
    ├── gradlew
    ├── src/main/kotlin/dev/mobileagents/hybridagent/
    │   ├── HybridCloudDeviceAgent.kt                   # Core Cloud-to-Device Coordinator & Offline Outbox
    │   └── HybridAdvancedTransportAndPrefetch.kt       # SSE Last-Event-ID codec, Speculative Prefetcher, Nonce/HMAC Guard
    └── src/test/kotlin/dev/mobileagents/hybridagent/
        └── HybridCloudDeviceAgentTest.kt               # Kotlin unit test suite
```

---

## Installation

### iOS (Swift Package Manager)

In Xcode, choose **File > Add Package Dependencies** and enter `https://github.com/FarooqMulla/hybrid-cloud-device-agent.git`, or add it to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/FarooqMulla/hybrid-cloud-device-agent.git", branch: "main")
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "HybridCloudDeviceAgent", package: "hybrid-cloud-device-agent")
    ])
]
```

### Android (Gradle)

The Kotlin module is a plain JVM library, so any Android or Kotlin project can use it. Until it is published to a Maven repository, clone this repo next to your project and include it as a composite build:

```kotlin
// settings.gradle.kts
includeBuild("../hybrid-cloud-device-agent/android")

// app/build.gradle.kts
dependencies {
    implementation("dev.mobileagents:hybrid-cloud-device-agent:0.1.0")
}
```

---

## Quick Start

### iOS (Swift)

```swift
import HybridCloudDeviceAgent

let coordinator = HybridCloudDeviceCoordinator()
let report = try await coordinator.runHybridSession(
    sessionId: "sess-101",
    userGoal: "Check my next meeting and text Jordan my ETA"
)

print(report.finalAnswer)
// Hybrid plan finished for 'Check my next meeting and text Jordan my ETA': ...
```

### Android (Kotlin)

```kotlin
import dev.mobileagents.hybridagent.*

val coordinator = HybridCloudDeviceCoordinator()
val report = coordinator.runHybridSession(
    sessionId = "sess-101",
    userGoal = "Check my next meeting and text Jordan my ETA"
)

println(report.finalAnswer)
```

---

## Validation

Run the unified validation script from the repository root:

```bash
./validate.sh
```

Or run per-platform tests:

- **iOS:** `cd ios && xcrun swift test`
- **Android:** `cd android && ./gradlew test`

### What the Validation Suite Verifies
1. **Multi-Turn Cloud-to-Device Orchestration:** Verifies handshake manifest generation, automatic `read_only` tool execution, approved `mutating` tool execution, and final answer synthesis.
2. **Outbound Token/PII Redaction:** Verifies that `Bearer secret_jwt_token_123` inside local tool output is scrubbed to `Bearer [REDACTED_TOKEN]` before leaving the device.
3. **Destructive Action Rejection:** Verifies that `destructive` tool calls rejected by the user return `denied_by_user` observations without executing the underlying handler.
4. **Idempotent Replay & Offline Buffering:** Verifies that duplicate `callId` deliveries execute the underlying device tool exactly once and queue observations in `OfflineObservationOutbox` while offline.

---

## License

This project is free and open source under the [MIT License](LICENSE). You may use, copy, modify, merge, publish, distribute, sublicense and sell copies of the software, including in commercial apps, as long as the copyright notice and license text are kept. The software is provided "as is", without warranty of any kind.

## Contributing

Issues and pull requests are welcome. Please run `./validate.sh` before opening a pull request so both the Swift and Kotlin test suites pass.
