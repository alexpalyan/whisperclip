# Phase 16: Plan 01 Summary — Parakeet Streaming Session Race Fix

**Completed:** 2026-11-09  
**Status:** Complete  
**Requirements:** [STAB-01]

---

## 1. What Moved Into the Actor

Created `actor ParakeetStreamingSessions` in `Sources/ParakeetVoiceToTextModel.swift` to completely isolate the mutable streaming state from concurrent caller threads:
- **State moved to actor:**
  - `sessions: [AudioSource: StreamingEouAsrManager]`
  - `starting: [AudioSource: Task<StreamingEouAsrManager, Error>]`
  - `startGenerations: [AudioSource: UUID]`
  - `latestText: [AudioSource: String]`
  - `finalizedText: [AudioSource: String]`
- **Single-flight session start (`D-02`):**
  - `session(for:loader:)` returns an existing session or awaits an in-flight start `Task`. If neither exists, creates a `Task`, stores it in `starting[source]` with a generation UUID, awaits completion, stores the manager in `sessions[source]`, and clears `starting[source]`.
  - On error, clears `starting[source]` so subsequent calls retry.
- **Detach before teardown (`D-03`):**
  - `detach(_ source:) async -> StreamingEouAsrManager?` removes the session and cancels/removes any in-flight start Task from the actor's state immediately, clearing text state.
  - `stopStreamingSession` in `ParakeetVoiceToTextModel` detaches the session first. Subsequent calls to `feedFragment` or `startStreamingSession` receive or create a new session, completely decoupled from the detached instance being finished and reset.
- **Partial callback hopping (`D-04`):**
  - Partial callbacks hop into the actor via `Task { await streaming.setLatest(text, for: source) }`, eliminating data races against `bestStreamingText` or `finalizeStreamingText`.
- **Text accessors:**
  - `setLatest(_:for:)`, `setFinalized(_:for:)`, `best(source:)`, `finalized(source:)`, and `reset(source:)` ensure all text reads/writes are synchronized.

---

## 2. Test & Verification Results

Added `Tests/ParakeetStreamingConcurrencyTests.swift`:
1. `testSingleFlightStartLoaderInvokedOnce`: 20 concurrent tasks racing on `session(for:loader:)` invoke the loader exactly once and store 1 session.
2. `testSessionDetachAndReload`: verifies `detach` removes session and permits fresh initialization.
3. `testStreamingSessionsTextIsolation`: unit tests text isolation for latest and finalized transcripts.
4. `testConcurrentStreamingStress`: 200 concurrent iterations across `withThrowingTaskGroup` mixing `startStreamingSession`, `feedFragment(silence 160ms)`, `finalizeStreamingText`, and `stopStreamingSession` on `ParakeetVoiceToTextModel.shared`. Actor holds ≤ 1 session per source and no actor destruction crash occurs.

### Test Runs:
- **Standard test run:**
  `swift test --filter ParakeetStreamingConcurrencyTests`
  `Executed 4 tests, with 0 failures (0 unexpected) in 5.341 seconds`
- **Thread Sanitizer (TSan) run:**
  `swift test --sanitize=thread --filter ParakeetStreamingConcurrencyTests`
  `Executed 4 tests, with 0 failures (0 unexpected) in 6.801 seconds`
  Zero data race reports.
- **Full test suite:**
  `swift test --parallel`
  All 161 tests passed cleanly.
- **Debug build:**
  `./local_build.sh Debug`
  `** BUILD SUCCEEDED **`

---

## 3. WhisperKit Twin Audit (D-05)

Audited `Sources/VoiceToTextModel.swift`:
- `VoiceToTextModel` is declared `@MainActor class VoiceToTextModel: VoiceToTextProtocol`.
- All properties (`pipe`, `slidingBuffers`, `lastTranscriptions`, `committedPrefixes`, `previewTexts`) and methods are isolated to `@MainActor`, meaning all state access is already serialized on the main dispatch queue / MainActor.
- Model loading already uses single-flight deduplication via `loadingTask: Task<Void, Error>?`.
- WhisperKit uses a long-lived `pipe: WhisperKit` instance with sliding buffers rather than ephemeral per-utterance session actors (`StreamingEouAsrManager`).
- **Conclusion:** `VoiceToTextModel` is not susceptible to the cross-thread session actor destruction race. No changes required.
