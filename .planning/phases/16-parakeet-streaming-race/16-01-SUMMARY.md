# Phase 16: Plan 01 Summary — Parakeet Streaming Session Race Fix

**Completed:** 2026-11-09  
**Status:** Complete  
**Requirements:** [STAB-01]

---

## 1. What Moved Into Actors

The streaming architecture was hardened with a two-tier actor structure: `ParakeetStreamingSession` (per active utterance session) and `ParakeetStreamingSessions` (container for active sessions):

### `ParakeetStreamingSession` (Per-Utterance Session Actor)
- **Lifecycle & In-Flight Synchronization (`Review Point 1`):**
  - Encapsulates `StreamingEouAsrManager` and tracks active operations via `inFlightProcessingCount` and `idleWaiters: [CheckedContinuation<Void, Never>]`.
  - When `teardown()` or `finish()` is invoked, `await waitUntilIdle()` waits for any running `manager.process(audioBuffer:)` chunk to complete before `manager.reset()` or `manager.finish()` is touched.
  - While tearing down, subsequent `process()` calls immediately throw `CancellationError`, preventing new chunks from entering a tearing-down session.
- **Per-Session Text Isolation (`Review Point 3`):**
  - Text state (`latestText`, `finalizedText`) is stored directly on `ParakeetStreamingSession`.
  - Partial callbacks update `session.latestText` locally. Late callbacks from an old session cannot overwrite or corrupt a new session's transcript because each session instance is completely independent.
- **Callback Wiring:**
  - `manager.setPartialCallback` and `manager.setEouCallback` are established once during session initialization, eliminating repetitive re-wiring on every 160ms audio buffer.
  - Per-fragment `onToken` handlers are registered directly on the active session via `setTokenCallback`.
- **Region-Isolation & Zero Concurrency Warnings (`Review Point 4`):**
  - `process(samples: [Float])` accepts `[Float]` (a Sendable value type) and constructs the non-Sendable `AVAudioPCMBuffer` locally within the actor method, avoiding region-crossing `sending 'buffer'` warnings.

### `ParakeetStreamingSessions` (Session Container Actor)
- **Single-Flight Session Start (`D-02`, `Review Point 2`):**
  - Deduplicates concurrent `session(for:loader:)` invocations via an in-flight `starting` Task and generation UUID.
  - If `detach` occurs while a slow loader is executing, the generation mismatch triggers `Task { await session.teardown() }` and throws `CancellationError`, ensuring an orphaned session is never leaked or returned to the caller.
- **Atomic Detach & Teardown (`D-03`, `Review Point 5`):**
  - `detach(_ source:)` removes the active session and cancels any starting Task from the actor container in one atomic step, eliminating TOCTOU races between checking finalization and tearing down.
  - `stopStreamingSession` simply calls `await detached.teardown()`, which awaits in-flight work and cleans up.

---

## 2. Test & Verification Results

Updated [`Tests/ParakeetStreamingConcurrencyTests.swift`](file:///Users/oleksandrpalan/Development/alexpalyan/whisperclip/Tests/ParakeetStreamingConcurrencyTests.swift) with 6 comprehensive concurrency tests:
1. `testSingleFlightStartLoaderInvokedOnce`: 20 concurrent tasks racing on `session(for:loader:)` invoke the loader exactly once and store 1 session.
2. `testSessionDetachAndReload`: verifies `detach` removes session and permits fresh initialization.
3. `testDetachDuringSlowLoaderThrowsCancellationAndLeavesNoOrphan`: verifies detaching during an in-flight loader cancels and cleans up without leaving an orphaned session.
4. `testLateTextFromOldSessionDoesNotCorruptNewSession`: verifies stale callbacks from a detached session cannot pollute a new session's text state.
5. `testStreamingSessionsTextIsolation`: exercises text accessors and containers.
6. `testConcurrentStreamingStress`: 200 concurrent iterations across `withThrowingTaskGroup` mixing `startStreamingSession`, `feedFragment(silence 160ms)`, `finalizeStreamingText`, and `stopStreamingSession` on `ParakeetVoiceToTextModel.shared`. Actor holds ≤ 1 session per source and no actor destruction crash occurs.

### Test Runs:
- **Standard test run:**
  `swift test --filter ParakeetStreamingConcurrencyTests`
  `Executed 6 tests, with 0 failures (0 unexpected) in 2.746 seconds`
- **Thread Sanitizer (TSan) run:**
  `swift test --sanitize=thread --filter ParakeetStreamingConcurrencyTests`
  `Executed 6 tests, with 0 failures (0 unexpected) in 6.664 seconds`
  Zero data race reports.
- **Full test suite:**
  `swift test --parallel`
  All 163 tests passed cleanly.
- **Debug build:**
  `./local_build.sh Debug`
  `** BUILD SUCCEEDED **` (0 compiler warnings on `ParakeetVoiceToTextModel`).

---

## 3. WhisperKit Twin Audit (D-05)

Audited [`Sources/VoiceToTextModel.swift`](file:///Users/oleksandrpalan/Development/alexpalyan/whisperclip/Sources/VoiceToTextModel.swift):
- `VoiceToTextModel` is declared `@MainActor class VoiceToTextModel: VoiceToTextProtocol`.
- All properties (`pipe`, `slidingBuffers`, `lastTranscriptions`, `committedPrefixes`, `previewTexts`) and methods are isolated to `@MainActor`, meaning all state access is already serialized on the main dispatch queue / MainActor.
- Model loading already uses single-flight deduplication via `loadingTask: Task<Void, Error>?`.
- WhisperKit uses a long-lived `pipe: WhisperKit` instance with sliding buffers rather than ephemeral per-utterance session actors (`StreamingEouAsrManager`).
- **Conclusion:** `VoiceToTextModel` is not susceptible to the cross-thread session actor destruction race. No changes required.
