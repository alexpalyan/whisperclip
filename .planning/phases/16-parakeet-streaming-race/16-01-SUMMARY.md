# Phase 16: Plan 01 Summary — Parakeet Streaming Session Race Fix

**Completed:** 2026-11-11  
**Status:** Complete  
**Requirements:** [STAB-01]

---

## 1. Architecture & Concurrency Model

The streaming architecture uses a hardened two-tier actor structure: `ParakeetStreamingSession` (per active utterance session) and `ParakeetStreamingSessions` (container for active and retiring sessions):

### `ParakeetStreamingSession` (Per-Utterance Session Actor)
- **Lifecycle & In-Flight Operation Queue:**
  - Encapsulates `StreamingEouAsrManager` and serializes `process`, `finish`, and `teardown` operations via a FIFO task chain (`inFlightOperation: Task<Void, Never>?`).
  - Uses explicit session state: `.active`, `.finishing`, `.finalized(String)`, and `.tornDown`.
  - Calling `finish()` transitions state to `.finishing`, creates `finishTask: Task<String, Error>?`, and enqueues `manager.finish()`. Concurrent `finish()` calls await `finishTask.value` directly to prevent racing on actor property assignment.
  - When `finishTask.value` completes, `self.finalizedText = transcript` is recorded and returned directly. Even if `teardown()` executed concurrently while decode was awaiting, the computed final transcript is returned, not discarded or replaced by partial `latestText`.
  - After `finishTask.value` returns, `state` is only updated to `.finalized` if it is still `.finishing` (preventing resurrection of `.tornDown`).
  - Calling `teardown()` marks state `.tornDown`, cancels partial token streaming, and awaits `inFlightOperation`. If `previousState` was `.finishing`, `manager.finish()` is not called a second time.
- **Strict FIFO Token Ordering via `AsyncStream`:**
  - FluidAudio partial callbacks yield tokens into an `AsyncStream<String>`.
  - A single dedicated consumer task iterates over the stream sequentially, updating `latestText` and awaiting `MainActor.run { onToken(truncated) }` before processing subsequent tokens.
- **Dynamic EOU & State Isolation:**
  - EOU callback dynamically accesses `model?.onEOU` on `@MainActor` only while `isActive` is true, ensuring stopping a meeting or clearing `onEOU` immediately silences late EOU events from lingering sessions.
- **Thread-Safety & Region Isolation:**
  - `process(samples: [Float])` takes `[Float]` (Sendable value type) and constructs `AVAudioPCMBuffer` locally inside the enqueue closure.
  - `_manager: AsrManager?` in `ParakeetVoiceToTextModel` is synchronized via `NSLock`.
  - `feedFragment` wraps `getOrStartSession` and `process` in `do-catch is CancellationError` to prevent detached start cancellations from bubbling up to the recording pipeline.

### `ParakeetStreamingSessions` (Session Container Actor)
- **Session-Bound Text Isolation (No Container Mutation):**
  - Removed container-level `lastFinalizedText` and `setFinalized(...)`. Transcripts and partial texts belong strictly to `ParakeetStreamingSession` instances, eliminating cross-session transcript pollution between speech segments.
- **Support for Retiring Sessions Across Utterances (`retiringSessions`):**
  - When speech B begins (`startNewSession`), any existing session for the audio source is synchronously detached from `sessions[source]`.
  - If the previous session is already finalized, it is torn down. If it is still active/finishing (e.g. while `MeetingRecorder`'s finalize task is waiting for queue flush), it is stored in `retiringSessions[source]`.
  - When the finalize task for speech A runs, `finalizeStreamingText(source:)` pops the retiring session from `popRetiringSession(for: source)` and finalizes speech A, leaving speech B's active session completely undisturbed.
  - Audio fed to speech B immediately routes to speech B's fresh `.active` session without throwing `CancellationError`.
- **Single-Flight Session Start & Atomic Store:**
  - Deduplicates concurrent `session(for:loader:)` invocations via an in-flight `starting` Task and generation UUID.
  - When the loader completes, generation match is verified before storing `sessions[source]`. All concurrent joiners awaiting `task.value` receive the stored session simultaneously.
  - If `detach` occurs while a slow loader is executing, the generation mismatch triggers `Task { await orphan.teardown() }` and throws `CancellationError`.
- **Reentrancy Protection on Session Invalidation:**
  - When cleaning up non-active sessions across suspension points, `sessions[source] === existing` identity is verified before deletion, preventing newer sessions from being erroneously evicted.
- **Atomic Non-Blocking Detach (`detachAll`):**
  - `detachAll(_ source:)` removes and cancels all active and retiring sessions without blocking the caller on slow loaders.

---

## 2. Test & Verification Results

[`Tests/ParakeetStreamingConcurrencyTests.swift`](file:///Users/oleksandrpalan/Development/alexpalyan/whisperclip/Tests/ParakeetStreamingConcurrencyTests.swift) has 11 comprehensive concurrency tests exercising real CoreML model execution:
1. `testSingleFlightStartLoaderInvokedOnce`: 20 concurrent tasks racing on `session(for:loader:)` invoke the loader exactly once and receive the stored session.
2. `testSessionDetachAndReload`: verifies `detach` removes session and permits fresh initialization.
3. `testDetachDuringSlowLoaderThrowsCancellationAndLeavesNoOrphan`: verifies detaching during an in-flight loader awaits a non-cancelling continuation, verifies generation mismatch branch, catches `CancellationError`, and asserts orphan teardown.
4. `testLateTextFromOldSessionDoesNotCorruptNewSession`: verifies stale callbacks from a detached session cannot pollute a new session's text state.
5. `testStreamingSessionsTextIsolation`: verifies multi-source isolation between microphone and system audio, container cleanup, and session text preservation.
6. `testConcurrentStreamingStress`: 200 concurrent iterations across `withThrowingTaskGroup` mixing `startStreamingSession`, `feedFragment(silence 160ms)`, `finalizeStreamingText`, and `stopStreamingSession` on `ParakeetVoiceToTextModel.shared`. Actor holds ≤ 1 session per source and no actor destruction crash occurs.
7. `testSpeechDuringGracePeriodAfterFinalizeStartsNewSessionAndProcessesAudio`: verifies that speech starting while an old session is finalized creates a new active session, feeds audio without throwing `CancellationError`, and remains completely distinct from the prior session.
8. `testSpeechBStartsWhileSpeechAIsStillActive`: verifies that when speech B starts before speech A has finalized, session A transitions to retiring sessions, speech B receives its own active session and audio, and both sessions finalize independently.
9. `testOfflineFallbackDoesNotMutateNewActiveSessionB`: verifies that offline fallback transcription running for segment A does not overwrite active session B into `.finalized`.
10. `testTeardownDuringFinishDoesNotResurrectState`: verifies that calling `teardown()` during an in-flight `finish()` does not resurrect the state to `.finalized` and correctly returns the computed transcript.
11. `testParallelFinishCallsReturnSameResult`: verifies concurrent `finish()` calls on an active session awaiting CoreML decode return the identical transcript.

### Test Runs:
- **Standard test run:**
  `swift test --filter ParakeetStreamingConcurrencyTests`
  `Executed 11 tests, with 0 failures (0 unexpected) in 18.636 seconds`
- **Thread Sanitizer (TSan) run:**
  `swift test --sanitize=thread --filter ParakeetStreamingConcurrencyTests`
  `Executed 11 tests, with 0 failures (0 unexpected) in 8.661 seconds`
  Zero data race reports.
- **Full test suite:**
  `swift test --parallel`
  All 168 tests passed cleanly.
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
