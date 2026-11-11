# Phase 16: Plan 01 Summary — Parakeet Streaming Session Race Fix

**Completed:** 2026-11-11  
**Status:** Complete  
**Requirements:** [STAB-01]

---

## 1. What Moved Into Actors

The streaming architecture was hardened with a two-tier actor structure: `ParakeetStreamingSession` (per active utterance session) and `ParakeetStreamingSessions` (container for active sessions):

### `ParakeetStreamingSession` (Per-Utterance Session Actor)
- **Lifecycle & In-Flight Operation Queue (`Review Points 1 & 2`):**
  - Encapsulates `StreamingEouAsrManager` and serializes `process`, `finish`, and `teardown` operations via a FIFO task chain (`inFlightOperation: Task<Void, Never>?`).
  - Uses explicit session state: `.active`, `.finishing`, `.finalized(String)`, and `.tornDown`.
  - Calling `finish()` transitions state to `.finishing`, creates `finishTask: Task<String, Error>?`, and enqueues `manager.finish()`. Concurrent `finish()` calls await `finishTask.value` directly to prevent racing on actor property assignment.
  - After `finishTask.value` returns, `state` is only updated to `.finalized` if it is still `.finishing` (preventing resurrection of `.tornDown` if `teardown()` executed concurrently). If `finishTask` throws, `state` transitions cleanly to `.tornDown`.
  - Calling `teardown()` marks state `.tornDown`, cancels partial token streaming, and awaits `inFlightOperation`. If `previousState` was `.finishing`, `manager.finish()` is not called a second time.
- **Strict FIFO Token Ordering via `AsyncStream` (`Review Point 3`):**
  - FluidAudio partial callbacks yield tokens into an `AsyncStream<String>`.
  - A single dedicated consumer task iterates over the stream sequentially, updating `latestText` and awaiting `MainActor.run { onToken(truncated) }` before processing subsequent tokens.
- **Dynamic EOU & State Isolation (`Review Point 5 & 6`):**
  - EOU callback dynamically accesses `model?.onEOU` on `@MainActor` only while `isActive` is true, ensuring stopping a meeting or clearing `onEOU` immediately silences late EOU events from lingering sessions.
- **Thread-Safety & Region Isolation:**
  - `process(samples: [Float])` takes `[Float]` (Sendable value type) and constructs `AVAudioPCMBuffer` locally inside the enqueue closure.
  - `_manager: AsrManager?` in `ParakeetVoiceToTextModel` is synchronized via `NSLock`.
  - `feedFragment` wraps `getOrStartSession` and `process` in `do-catch is CancellationError` to prevent detached start cancellations from bubbling up to the recording pipeline.

### `ParakeetStreamingSessions` (Session Container Actor)
- **Single-Flight Session Start & Atomic Store (`Review Points 2, 4 & 7`):**
  - Deduplicates concurrent `session(for:loader:)` invocations via an in-flight `starting` Task and generation UUID.
  - When the loader completes, `storeSession` executes within the actor, verifying generation match before storing `sessions[source]`. All concurrent joiners awaiting `task.value` receive the stored session simultaneously.
  - If `detach` occurs while a slow loader is executing, the generation mismatch triggers `Task { await orphan.teardown() }` and throws `CancellationError`.
- **Automatic Non-Active Session Refresh & Cache Cleansing (Grace Period Fix):**
  - When `session(for:loader:)` or `prepareForNewSession(source:)` encounters an existing session that is no longer active (`.finalized`, `.finishing`, or `.tornDown`), it removes and tears down the dead session, clears `lastFinalizedText[source] = nil`, and launches a fresh active session.
  - Incoming speech during grace periods (e.g. 800ms post-finalization) receives a fresh `.active` session without dropping audio or returning stale finalized text from prior segments.
- **Atomic Non-Blocking Detach:**
  - `detach(_ source:)` removes the active session and cancels any starting Task from the actor container in one non-blocking step, eliminating deadlocks and preventing callers from hanging on slow loaders.

---

## 2. Test & Verification Results

Updated [`Tests/ParakeetStreamingConcurrencyTests.swift`](file:///Users/oleksandrpalan/Development/alexpalyan/whisperclip/Tests/ParakeetStreamingConcurrencyTests.swift) with 9 comprehensive concurrency tests:
1. `testSingleFlightStartLoaderInvokedOnce`: 20 concurrent tasks racing on `session(for:loader:)` invoke the loader exactly once and receive the stored session.
2. `testSessionDetachAndReload`: verifies `detach` removes session and permits fresh initialization.
3. `testDetachDuringSlowLoaderThrowsCancellationAndLeavesNoOrphan`: verifies detaching during an in-flight loader awaits a non-cancelling continuation, verifies generation mismatch branch, catches `CancellationError`, and asserts orphan teardown.
4. `testLateTextFromOldSessionDoesNotCorruptNewSession`: verifies stale callbacks from a detached session cannot pollute a new session's text state.
5. `testStreamingSessionsTextIsolation`: exercises text accessors and containers.
6. `testConcurrentStreamingStress`: 200 concurrent iterations across `withThrowingTaskGroup` mixing `startStreamingSession`, `feedFragment(silence 160ms)`, `finalizeStreamingText`, and `stopStreamingSession` on `ParakeetVoiceToTextModel.shared`. Actor holds ≤ 1 session per source and no actor destruction crash occurs.
7. `testSpeechDuringGracePeriodAfterFinalizeStartsNewSessionAndProcessesAudio`: verifies that speech starting while an old session is finalized creates a new active session, does not throw `CancellationError` in `process`, and does not return stale finalized text.
8. `testTeardownDuringFinishDoesNotResurrectState`: verifies that calling `teardown()` during an in-flight `finish()` does not resurrect the state to `.finalized`.
9. `testParallelFinishCallsReturnSameResult`: verifies concurrent `finish()` calls on the same session return the identical transcript.

### Test Runs:
- **Standard test run:**
  `swift test --filter ParakeetStreamingConcurrencyTests`
  `Executed 9 tests, with 0 failures (0 unexpected) in 0.923 seconds`
- **Thread Sanitizer (TSan) run:**
  `swift test --sanitize=thread --filter ParakeetStreamingConcurrencyTests`
  `Executed 9 tests, with 0 failures (0 unexpected) in 2.996 seconds`
  Zero data race reports.
- **Full test suite:**
  `swift test --parallel`
  All 166 tests passed cleanly.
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
