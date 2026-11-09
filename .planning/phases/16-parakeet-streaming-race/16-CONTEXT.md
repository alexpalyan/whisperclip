# Phase 16: Parakeet Streaming Session Race — Context

**Gathered:** 2026-11-06
**Status:** Ready for planning/execution
**Depends on:** none (bug fix on 1.1.0; independent of 14 calibration and 15)

<domain>
## Phase Boundary

WhisperClip 1.1.0 crashed three times on 2026-11-06 during meetings. One crash report was saved (16:13, uptime ~3 h).
The crashing thread:

```
Thread 10 Crashed (com.apple.root.default-qos.cooperative)
  swift_Concurrency_fatalError
  swift_defaultActor_destroy.cold.1
  StreamingEouAsrManager.deinit
  ParakeetVoiceToTextModel.startStreamingSession(source:)
  closure #1 in MeetingRecorder.handleMicLevelUpdate(db:)
```

The Swift runtime aborted because the FluidAudio actor `StreamingEouAsrManager` was destroyed while it was still
running or had queued jobs. This happens when its reference count is corrupted by a data race.

In scope: making the Parakeet streaming session state (`streamingSessionMic/System`, `latestStreamingText`,
`finalizedStreamingText`) safe under concurrent start/feed/finalize/stop calls, and a regression test.

Out of scope: the CoreML/Metal assert crashes from the morning of 2026-11-06 (`MPSGraphTensorData initWithMTLBuffer`
on `com.apple.coreml.DefaultAsyncPredictionQueue`). Those reports are from **1.0.50**, not 1.1.0, and are a different
failure. Revisit only if they reappear on 1.1.0.
</domain>

<diagnosis>
## Root Cause

`ParakeetVoiceToTextModel` is a plain `class` singleton (`ParakeetVoiceToTextModel.shared`) with no isolation. Its
`async` methods are nonisolated, so they run on the cooperative pool, **in parallel on different threads**. Several
tasks from `MeetingRecorder` (`@MainActor`) reach the mic session at the same time:

- `.startSpeech` in `handleMicLevelUpdate` → `Task { startStreamingSession(.microphone) }` (`MeetingRecorder.swift:1049`)
- `enqueueMicFragment` → `feedFragment(...)` (`:721`), which itself calls `startStreamingSession` first
- `.endSpeech` → `finalizeStreamingText(...)` (`:1103`) and `stopStreamingSession(.microphone)` (`:1152`)
- recording stop → `stopStreamingSession` for both sources (`:449-450`)

`startStreamingSession` is check-then-act across a suspension point:

```swift
guard session(for: source) == nil else { return }   // two tasks both see nil
let session = StreamingEouAsrManager(chunkSize: .ms160)
try await session.loadModels(...)                    // suspension
setSession(session, for: source)                     // both write the same stored property
```

Two concurrent unsynchronised writes to a strong reference property can both release the old value (double
release) → the actor deinitialises while `feedFragment` is still inside `session.process(...)` → fatal error.

Related races in the same type:
- `stopStreamingSession` calls `finish()`/`reset()` and `setSession(nil)` while `feedFragment` may still be using
  the session, and `startStreamingSession` may be creating a new one.
- The partial callback writes `self.latestStreamingText[source]` from the FluidAudio actor's context, while
  `bestStreamingText`/`finalize*` read and write the same dictionaries from other threads.
- A lost race also leaks a fully loaded EOU model (two `loadModels` for one source).

Trigger in practice: start of mic speech during a meeting, especially when one utterance ends and the next starts
quickly (endSpeech finalize/stop overlapping the next startSpeech + first fragment). Hence rare, a few times a day.

Why strict concurrency did not catch it: the package builds in Swift 5 language mode
(`swiftLanguageVersions: [.v5]`) with `-strict-concurrency=complete`, where these are warnings, and the type is
reached through the non-`Sendable` existential `VoiceToTextProtocol`.
</diagnosis>

<decisions>
## Implementation Decisions (proposed 2026-11-06, owner to confirm at execution)

- **D-01 Isolate only the streaming state.** Move sessions and the two text dictionaries into a dedicated
  `actor ParakeetStreamingSessions` owned by `ParakeetVoiceToTextModel`. `process(filepath:)`, offline paths and the
  protocol surface stay as they are. Making the whole class an actor is the alternative; rejected as more invasive
  (protocol conformance, `onEOU` setter from `@MainActor`, `shared` access patterns).
- **D-02 Single-flight start.** Keep an in-flight `Task<StreamingEouAsrManager, Error>` per source. A concurrent
  `startStreamingSession`/`feedFragment` awaits the same task instead of creating a second session. On failure the
  entry is cleared so the next call retries.
- **D-03 Detach before tearing down.** `stopStreamingSession` first removes the session from the actor state
  (so new `feedFragment` calls start a fresh session), then calls `finish()`/`reset()` on the detached instance.
- **D-04 Partial callback writes go through the actor.** The partial callback hops into the state actor
  (`Task { await state.setLatest(...) }`) instead of mutating a dictionary on the model object.
- **D-05 Check the WhisperKit twin.** `VoiceToTextModel` has the same streaming API (`bestStreamingText`, finalize);
  audit it for the same pattern and fix in the same phase if it has it.
</decisions>

<verification>
## How we will know it is fixed

- Unit/stress test: many concurrent `startStreamingSession` / `feedFragment` / `stopStreamingSession` calls for
  `.microphone` in a `withTaskGroup` do not crash and leave at most one session. Runs only when the EOU model is
  already on disk (no downloads in tests), same gating as `ParakeetDiagnosticsTests`.
- Run the stress test once with Thread Sanitizer (`swift test --sanitize=thread --filter ...`) — no reports on
  `ParakeetVoiceToTextModel`.
- Manual: a ≥ 1 h meeting with frequent short mic phrases, no crash; live mic bubbles still fill in.
</verification>
