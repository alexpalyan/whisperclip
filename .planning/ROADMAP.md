# Roadmap: WhisperClip

## Milestones

- ✅ **v1.0 SettingsView Refactoring** — Phases 1-5 (shipped 2026-03-22)
- ✅ **v1.1 Speaker Diarization** — Phases 6-9 (shipped 2026-03-23)
- 🚧 **v1.2 Live Enrichment & Diarization Fix** — Phases 10-13 (in progress)

## Phases

<details>
<summary>✅ v1.0 SettingsView Refactoring (Phases 1-5) — SHIPPED 2026-03-22</summary>

### Phase 1: UI Decomposition

**Goal**: SettingsView split into focused per-tab sub-views
**Requirements**: UI-01, UI-02, UI-03, UI-04, UI-05, UI-06
**Plans**: 3/3 complete

Plans:

- [x] 01-01-PLAN.md — Extract GeneralSettingsView and tab scaffolding
- [x] 01-02-PLAN.md — Extract HotkeySettingsView and LLMSettingsView
- [x] 01-03-PLAN.md — Extract PromptSettingsView and wire all tabs

### Phase 2: ViewModel Extraction

**Goal**: HotkeySettingsViewModel, LLMModelViewModel, PromptManagementViewModel extracted and wired
**Requirements**: VM-01, VM-02, VM-03, VM-04
**Plans**: 4/4 complete

Plans:

- [x] 02-01-PLAN.md — HotkeySettingsViewModel
- [x] 02-02-PLAN.md — LLMModelViewModel
- [x] 02-03-PLAN.md — PromptManagementViewModel
- [x] 02-04-PLAN.md — Wire ViewModels into sub-views

### Phase 3: SwiftData Migration

**Goal**: Prompt model migrated to SwiftData @Model, UserDefaults removed for prompts
**Requirements**: SD-01, SD-02, SD-03
**Plans**: 2/2 complete

Plans:

- [x] 03-01-PLAN.md — SwiftData Prompt @Model and container setup
- [x] 03-02-PLAN.md — Migrate PromptManagementViewModel to SwiftData

### Phase 4: Test Coverage

**Goal**: 18 XCTests covering all ViewModels and SwiftData operations
**Requirements**: TEST-01, TEST-02, TEST-03, TEST-04
**Plans**: 3/3 complete

Plans:

- [x] 04-01-PLAN.md — HotkeySettingsViewModelTests
- [x] 04-02-PLAN.md — LLMModelViewModelTests and PromptManagementViewModelTests
- [x] 04-03-PLAN.md — SwiftData integration tests

### Phase 5: Hotkey Fix

**Goal**: Fix global hotkey registration — replace broken CGEventTap with KeyboardShortcuts, wire launch-time registration in AppDelegate, add Combine subscriptions for live settings propagation
**Requirements**: HF-01, HF-02, HF-03, HF-04, HF-05
**Plans**: 2/2 complete

Plans:

- [x] 05-01-PLAN.md — Add KeyboardShortcuts dependency and rewrite HotkeyManager internals
- [x] 05-02-PLAN.md — Wire AppDelegate launch registration, Combine subscriptions, remove dead code

</details>

---

<details>
<summary>✅ v1.1 Speaker Diarization (Phases 6-9) — SHIPPED 2026-03-23</summary>

**Milestone Goal:** Foundation pipeline — dual-channel audio capture, SpeakerBufferManager, per-speaker waveform color with real-time feedback. Battle-tested in live meeting 2026-03-23.

**Shipped:**
- Dual-channel audio capture (mic always "Me", system via diarizer)
- SpeakerBufferManager actor with stable speaker IDs
- Canvas waveform with per-bar speaker color history and -50dB noise floor
- Hex palette + `speakerPaletteColor()` as single source of truth
- `activeSpeakerLabel` correctly published for mic path

**Not shipped (moved to v1.2):** Chat Bubble UI — deferred to build on mutable data model.

#### Phase 6: SpeakerBufferManager Actor

**Goal**: A standalone, unit-testable Swift actor that accumulates per-speaker audio buffers, detects speaker changes via diarization polling, enforces the 30-second cap and 0.5s minimum floor, resolves stable speaker labels, and dispatches closed buffers through TranscriptionQueue — with all concurrency constraints baked in
**Depends on**: Phase 5 (v1.0 complete)
**Requirements**: PIPE-01, PIPE-02, PIPE-03, PIPE-04, PIPE-06, SPKR-01, SPKR-02, SPKR-03
**Plans**: 3/3 complete

Plans:

- [x] 06-01-PLAN.md — Strict concurrency flag, DiarizationProvider protocol, ClosedSpeakerBuffer, test stubs
- [x] 06-02-PLAN.md — SpeakerBufferManager actor implementation and 10 passing unit tests
- [x] 06-03-PLAN.md — TranscriptionQueue promotion and strict concurrency warning cleanup

#### Phase 7: DualChannelAudioCapture Streaming Callback

**Goal**: System audio flows into SpeakerBufferManager continuously via a streaming callback that replaces the 5-second chunk timer; mic path is completely untouched
**Depends on**: Phase 6
**Requirements**: PIPE-05
**Plans**: 1/1 complete

Plans:

- [x] 07-01-PLAN.md — Streaming onSystemBatch callback, format validation, MeetingRecorder wiring

#### Phase 8: MeetingRecorder Pipeline Rewire

**Goal**: The full end-to-end pipeline is connected — SpeakerBufferManager dispatches ASR through TranscriptionQueue, MeetingRecorder receives completed segments with correct per-speaker attribution, and `activeSpeakerLabel` is published before each ASR result arrives
**Depends on**: Phase 7
**Requirements**: (integration phase — all Phase 6+7 requirements exercised end-to-end)
**Plans**: 2/2 complete

Plans:

- [x] 08-01-PLAN.md — Wire buffer consumer loop, TranscriptionQueue overload, activeSpeakerLabel, dead code removal
- [x] 08-02-PLAN.md — Gap closure: system audio fallback when diarizer unavailable

#### Phase 9: Waveform Color Per Speaker

**Goal**: The waveform in the recording bar reflects the active speaker's palette color in real time, using the same color identity as chat bubbles
**Depends on**: Phase 8
**Requirements**: RT-01, RT-02, RT-03
**Plans**: 5/5 complete ✅ Battle-tested 2026-03-23

Plans:

- [x] 09-00-PLAN.md — Wave 0 test stubs (SharedViewsTests, WaveformHistoryTests, SpeakerResolutionTests)
- [x] 09-01-PLAN.md — Color+Hex extension, hex palette update, Speaker(displayName:) init
- [x] 09-02-PLAN.md — Canvas waveform rewrite with per-bar speaker color history and -50dB noise floor scaling
- [x] 09-03-PLAN.md — Gap closure: fix Me-channel hardcoded color, dB noise floor scaling, strengthen tests
- [x] 09-04-PLAN.md — Gap closure: set activeSpeakerLabel to Me in microphone onAudioChunk path

</details>

---

### 🚧 v1.2 Live Enrichment & Diarization Fix (In Progress)

**Milestone Goal:** Transcription is immediate (tokens render as they're decoded), diarization is async and precise (5-10s micro-windows instead of 30s batches), and speaker attribution is retroactively enriched in the UI via a Reconciler. Chat Bubble UI is built on this new reactive foundation.

**Architecture:** Immediate Render + Async Enrichment — text appears instantly under `[Me]`/`[Pending]`, diarizer metadata arrives later and patches speaker labels without blocking the transcript stream.

**Execution order (revised 2026-10-13):** 11.3 → 11.4 → 13 → 12 → 14. Phases 11.3 and 11.4 were inserted when work resumed after a six-month pause, to bring in the models proven in the sibling `../stt-diarization` (Radnyk) project: Nemotron 3 Diarization and Gemma 4 E4B. The Reconciler (13) now runs before Chat Bubble UI (12) because it is built directly on Nemotron 3 output.

#### Phase 10: Mutable Data Model + Diarizer Micro-Windows

**Goal**: `MeetingSegment` becomes a reactive mutable model that supports retroactive speaker updates; diarizer is restored with 5-10s micro-windows (replacing the disabled 30s batch mode), eliminating speaker blending
**Depends on**: Phase 9
**Requirements**: MUT-01, MUT-02, MUT-03, DIAR-01, DIAR-02
**Success Criteria** (what must be TRUE):

1. `MeetingSegment` exposes `@Published var speakerLabel: String` — updating it from any context propagates to the transcript UI without a full view reload
2. Diarizer micro-window size is configurable (default 7s); the 30s cap remains as a hard ceiling
3. Speaker blending (two speakers sharing one segment due to a late flush) is eliminated — speaker changes trigger a segment boundary within the 7s window
4. Existing `MeetingSession`, `MeetingStorage`, and `MeetingDetailView` compile and round-trip without modification
5. `swift test` passes with no regressions to existing test suite
**Plans**: 2/2 complete

Plans:
- [x] 10-01-PLAN.md — @Observable MeetingSegment migration with manual Codable and pending-state API
- [x] 10-02-PLAN.md — SpeakerBufferManager micro-windows (7s default) and diarizer re-enable with pre-ASR split
#### Phase 11: Live Transcription Stream

**Goal**: ASR output is decoupled from the diarizer batch — text tokens render in the UI as they are decoded, attributed to `[Me]` (mic) or `[Pending]` (system) while diarizer catches up in the background
**Depends on**: Phase 10
**Requirements**: LIVE-01, LIVE-02, LIVE-03
**Success Criteria** (what must be TRUE):

1. Mic transcription renders in the live session view within 1 chunk (~0.5s) of ASR decode — no waiting for diarizer confirmation
2. System audio transcription renders immediately under `[Pending]` speaker label; label is replaced by the resolved speaker name when diarizer confirms
3. No audio samples are dropped or duplicated between the fast ASR path and the diarizer micro-window path
4. `swift build` produces zero warnings; no regressions to mic or system audio transcription
**Plans**: 4/4 complete

Plans:
- [x] 11-01-PLAN.md — Wave 0: StreamingTests test scaffold (LIVE-01, LIVE-02, LIVE-03)
- [x] 11-02-PLAN.md — VoiceToTextProtocol.processStream + VoiceToTextModel WhisperKit streaming (LIVE-01)
- [x] 11-03-PLAN.md — Speaker.pending case + displayText/displaySpeaker fixes (LIVE-02)
- [x] 11-04-PLAN.md — MeetingRecorder VoiceToTextFactory wiring + TranscriptSegmentRow fix (LIVE-01, LIVE-02, LIVE-03)

#### Phase 11.1: Audio-Active Pending State (INSERTED)

**Goal**: Implement a multi-stage pending state triggered by voice activity (VAD/energy gate) to provide immediate visual feedback even before ASR tokens arrive
**Depends on**: Phase 11
**Requirements**: PENDING-01, PENDING-02, PENDING-03, VAD-01, VAD-02
**Success Criteria**:
1. Pending segment row appears immediately upon stable voice activity (200-400ms)
2. Segments transition from "audio-active" (no text) to "asr-partial" (streaming tokens) to "final" (confirmed text)
3. Consistent behavior across all STT engines (Parakeet/WhisperKit)
**Plans**: 4/4 complete ✅ Accepted via manual validation 2026-04-19

Plans:
- [x] 11.1-01-PLAN.md — Wave 0: VADStateMachineTests stubs (VAD-01, VAD-02)
- [x] 11.1-02-PLAN.md — VADStateMachine actor + DualChannelAudioCapture.onMicrophoneLevel + SpeakerBufferManager.onSpeechDetected (PENDING-01, VAD-01)
- [x] 11.1-03-PLAN.md — MeetingRecorder VAD wiring, reconciliation, ghost cleanup + MeetingSession.removeSegment (PENDING-01, PENDING-02, PENDING-03, VAD-02)
- [x] 11.1-04-PLAN.md — TranscriptSegmentRow dashed border + TypingIndicator (PENDING-02, PENDING-03)

#### Phase 11.2: True Streaming ASR (INSERTED)

**Goal**: Enable true word-by-word streaming ASR for WhisperKit and Parakeet, bypassing 5-10s batches where possible to provide immediate feedback
**Depends on**: Phase 11.1
**Requirements**: LIVE-04, LIVE-05, LIVE-06
**Success Criteria**:
1. WhisperKit `TranscriptionProgress.text` is used to update the `pending` segment row in real-time
2. Parakeet engine is extended to support similar streaming tokens if possible
3. Latency between speech and first token appearance is < 1s
**Plans**: 4 plans

Plans:
- [x] 11.2-01-PLAN.md — Wave 0 test scaffold: LCP, last-word truncation, backpressure (LIVE-04, LIVE-05)
- [x] 11.2-02-PLAN.md — VoiceToTextProtocol session API + WhisperKit sliding-window + LCP adapter (LIVE-04, LIVE-06)
- [x] 11.2-03-PLAN.md — Parakeet StreamingEouAsrManager sessions + TranscriptionQueue priority lanes (LIVE-05, LIVE-06)
- [x] 11.2-04-PLAN.md — MeetingRecorder fragment wiring + DualChannelAudioCapture timer removal (LIVE-04, LIVE-05, LIVE-06)

#### Phase 11.3: Dependency Upgrade (FluidAudio, MLX) + Gemma 4 E4B (INSERTED)

**Goal**: The project builds and tests pass locally on the current toolchain (Swift 6.3.x), the LLM stack is migrated from `mlx-swift` 0.21.2 + `mlx-swift-examples` to `mlx-swift-lm` 3.32.x + `mlx-swift` 0.32.x, and Gemma 4 E4B is selectable as a local LLM
**Depends on**: Phase 11.2
**Requirements**: DEP-01, DEP-02, DEP-03, DEP-04, GEMMA-01, GEMMA-02
**Scope notes**:
- Baseline result (2026-10-13): the untouched branch does not build on Swift 6.3.3 — FluidAudio 0.10.0 fails in its own sources (data-race errors in `StreamingAsrManager.swift`). The FluidAudio upgrade to 0.17.x is therefore the first step of this phase, not part of 11.4; expect API changes in Parakeet (`StreamingEouAsrManager`) and `DiarizerManager` call sites
- With no working baseline, regressions cannot be attributed by comparison: Parakeet streaming, file transcription and the meeting pipeline are re-verified manually after the upgrade
- Keep `project.yml` package pins in sync with `Package.swift`
- `Package.swift`: swift-tools 5.10 → 6.2 (required by `mlx-swift-lm`); keep `swiftLanguageVersions: [.v5]` and `-strict-concurrency=complete`
- Replace `MLXLLM` / `MLXLMCommon` products from `mlx-swift-examples` with the same products from `mlx-swift-lm`; adapt `LocalLLM.swift` to the current `LLMRegistry` / `ModelContainer` / generate API
- Add `gemma-4-e4b-it-4bit` (`LLMRegistry.gemma4_e4b_it_4bit`) to `Const.swift`, `LocalLLM.swift`, `LLM.swift`, `ModelStorage.swift`
- `build.sh` / `build_dev.sh` embed `mlx-swift_Cmlx.bundle` by name — verify the bundle name after the upgrade
- WhisperKit 0.15.0 → 1.1.1 (decision revised 2026-10-13): 1.x vendors Hub/Tokenizers and drops the `swift-transformers` dependency, removing the version coupling with `mlx-swift-lm`. Done as its own plan after the build is green, before manual verification
- CI is explicitly out of scope: local build only; the GitHub Actions workflow is fixed later
**Success Criteria** (what must be TRUE):

1. `./local_build.sh Debug` and `swift test --parallel` succeed locally on the upgraded dependency set (FluidAudio 0.17.x, `mlx-swift-lm` 3.32.x, WhisperKit 1.1.x); Parakeet streaming, WhisperKit dictation and file transcription work in the running app
2. Every LLM already in `TextLLMModelNames` still loads and generates (no model silently dropped by the registry change)
3. Gemma 4 E4B downloads, loads, and produces a meeting summary and a prompt-enrichment result in the running app
4. Gemma 4 chat template renders correctly — no leaked control tokens in output (Radnyk needed a template patch on the Python side; verify whether the Swift path needs one)
**Plans**: 5 plans (execution order 01 → 02 → 03 → 05 → 04 manual checkpoint)

Plans:
- [x] 11.3-01-PLAN.md — Dependency graph: swift-tools 6.2, FluidAudio 0.17.x, mlx-swift-lm 3.32.x, tokenizer/Hub packages, project.yml sync (DEP-02, DEP-03)
- [x] 11.3-02-PLAN.md — FluidAudio call-site migration: Parakeet batch + streaming, diarizer, tests (DEP-03)
- [x] 11.3-03-PLAN.md — MLX LLM migration: LocalLLM load/generate, ModelDownloader, green build and tests (DEP-02, GEMMA-02)
- [x] 11.3-04-PLAN.md — Gemma 4 E4B, release-script bundle name, manual verification (GEMMA-01, GEMMA-02) — UAT 6/8 PASS; steps 5-6 (existing LLMs) not run, closed by owner decision
- [x] 11.3-05-PLAN.md — WhisperKit 0.15.0 → 1.1.1, runs before the manual checkpoint of 11.3-04 (DEP-04)

#### Phase 11.4: Nemotron 3 Diarizer (INSERTED)

**Goal**: System-audio diarization runs on NVIDIA Nemotron 3 Diarization (CoreML, via FluidAudio `Nemotron3Diarizer`) with stable arrival-order speaker slots for up to 8 speakers, exposed as a speaker timeline; the old `DiarizerManager` clustering path is removed
**Depends on**: Phase 11.3
**Requirements**: NEMO-01, NEMO-02, NEMO-03, NEMO-04
**Scope notes**:
- **Hugging Face token dropped from this phase (2026-10-13).** The roadmap assumed the model repo was gated. Checked: `FluidInference/nemotron-3-diarization-coreml` is public (`gated: false`, anonymous download works). TOKEN-01..03 moved to `IDEAS.md`
- Nemotron 3 is frame-level (10 ms) with fixed speaker slots, so the chunk contract `DiarizationProvider.diarize(samples) -> DiarizationResult` is replaced by a streaming provider (`append` / `process` / `finish`) feeding a `SpeakerTimeline`
- Default preset `fast32` (2.88 s latency); `fast` (1.04 s) and `fast128` (10.56 s) selectable, ~199 MB each, only the selected one downloaded
- The old `DiarizerManager` path is retired, not kept as a fallback: per the owner (2026-10-13) it never produced usable attribution in practice
- Without the model the app uses the existing source-based path: mic → "Me", system audio → one unattributed remote speaker. The UI states that speaker separation is off and offers the download
- Known cost: system-audio rows appear ~3 s after speech starts on `fast32` (today ~1 s with an unreliable label). Phase 13 restores immediate pending rows
- Mic channel stays "Me" with no diarizer (decision of 2026-03-23 unchanged)
**Success Criteria** (what must be TRUE):

1. `./local_build.sh Debug` and `swift test --parallel` succeed; `DiarizerManager` is not referenced in `Sources/` or `Tests/`; tests tied to the removed path are deleted or rewritten, not left skipped
2. The selected preset downloads from Settings/Onboarding with progress; without it the app records normally and says speaker separation is off
3. In a live meeting with 3+ remote speakers, each speaker keeps one stable label for the whole session
4. Speaker labels for system audio arrive within ~2 x preset latency of the audio being captured
5. Live transcription is not visibly slowed and memory does not grow steadily during a long recording
**Plans**: 4 plans (01 and 02 can run in parallel)

Plans:
- [x] 11.4-01-PLAN.md — SpeakerTimeline + streaming provider protocol + Nemotron 3 implementation, TDD, no wiring (NEMO-01, NEMO-02)
- [x] 11.4-02-PLAN.md — Model download / exists / delete, preset setting, Settings and Onboarding UI (NEMO-03, NEMO-04)
- [x] 11.4-03-PLAN.md — SpeakerBufferManager rewrite, MeetingRecorder wiring, removal of DiarizerManager (NEMO-01, NEMO-02, NEMO-04)
- [x] 11.4-04-PLAN.md — Manual verification with 3+ speakers (NEMO-01..04) — UAT PASS 2026-10-14; first live run found the model never loaded (fixed `478e5e2`)

#### Phase 12: Chat Bubble UI

**Goal**: MeetingDetailView displays the meeting transcript as iMessage-style grouped chat bubbles — consecutive segments from the same speaker form a single visual group, and speaker labels update in-place when diarizer resolves `[Pending]` attributions
**Depends on**: Phase 10, Phase 13 (executed after the Reconciler — see execution order above)
**Requirements**: CHAT-01, CHAT-02, CHAT-03, CHAT-04
**Success Criteria** (what must be TRUE):

1. Consecutive segments from the same speaker are visually grouped — no repeated name or avatar between bubbles within the group
2. Each group shows the speaker name (or "Me") once at the top and a single timestamp at the bottom of the group
3. "Me" segments are right-aligned; all other speaker segments are left-aligned — matching iMessage visual convention
4. `[Pending]` label resolves visually in-place when Reconciler assigns a speaker — no layout jump or full-list reload
5. The existing flat-list transcript view is fully replaced by the bubble layout; no regression to MeetingDetailView navigation or meeting storage
**Scope notes (2026-10-15)**:
- Owner decisions: bubbles in both the live transcript (`MeetingNotesView`) and the saved meeting (`MeetingDetailView`); one bubble per speaker turn with continuous text, not a stack of per-row bubbles
- Pending system phrases join the current remote speaker's bubble (muted) and move out only if resolved to someone else
- Includes a fix for unstable speaker colours (`Speaker.colorIndex` used per-process `String.hashValue`)
**Plans**: 3 plans

Plans:
- [x] 12-01-PLAN.md — `TranscriptGrouping` pure model + stable speaker colour index, TDD (CHAT-01..04)
- [x] 12-02-PLAN.md — Shared `ChatTranscriptView`, wired into live and saved transcripts; old rows removed (CHAT-01..04)
- [x] 12-03-PLAN.md — Manual verification (CHAT-01..04) — UAT 8/8 PASS

#### Phase 13: Reconciler — Async Speaker Enrichment

**Goal**: A background Reconciler actor listens for diarizer metadata packets and retroactively patches `[Pending]` transcript segments with resolved speaker IDs; segments spanning a speaker boundary are split into two
**Depends on**: Phase 11, Phase 11.4
**Requirements**: REC-01, REC-02, REC-03
**Scope notes (2026-10-14)**:
- Owner decisions: text first, label later — system audio is transcribed immediately and shown under "Pending"; Parakeet rows are split by word timings, WhisperKit rows are never split (majority speaker)
- System audio is cut at pauses (≥ 400 ms, 1-8 s) instead of fixed 5 s; a system energy VAD creates the pending row at onset
- `SpeakerBufferManager` becomes a timeline producer only; the turn-cutting buffer path from 11.4 is removed
- Rows stay pending until resolved, so splits happen before the first storage write
**Design note (2026-10-13)**: built on the Nemotron 3 frame timeline from Phase 11.4 — for each segment (or word, where the ASR backend provides word timings) the Reconciler picks the speaker slot with the most activity over that time span. This replaces dominant-speaker-per-chunk resolution, the root cause of minority-speaker loss found in the 2026-03-22 debug session. With no diarizer available (model not downloaded) the Reconciler is idle and system-audio segments keep their source-based label.
**Success Criteria** (what must be TRUE):

1. Every `[Pending]` segment in the live session receives a resolved speaker label within 2 diarizer windows of the audio being captured (~6 s on `fast32`)
2. A segment whose timestamp range spans a speaker-change boundary is split into two segments at the boundary; no text is lost
3. The Reconciler is a standalone actor with a unit-testable interface — speaker enrichment can be tested without live audio
4. The existing flat transcript list updates correctly after a split or label resolution — no stale rows or duplicate entries (bubble-group behaviour is verified in Phase 12)
**Plans**: 5 plans (01, 02, 03 can run in parallel)

Plans:
- [x] 13-01-PLAN.md — Timed transcription: word timings from Parakeet, `words = nil` for WhisperKit (REC-02)
- [x] 13-02-PLAN.md — `SpeakerReconciler` actor: resolution rules, coverage, deadline, TDD (REC-01..03)
- [x] 13-03-PLAN.md — Timeline window queries on `SpeakerBufferManager` + pause-based `SystemAudioChunker`, TDD (REC-01)
- [x] 13-04-PLAN.md — Wiring: one system ASR path, pending-until-resolved, split API in `MeetingSession`, stop order, old buffer path removed (REC-01..03)
- [x] 13-05-PLAN.md — Manual verification (REC-01..03) — UAT 8/9 PASS; step 9 skipped by owner decision

#### Phase 14: Voice Profiles — Named Speakers Across Meetings

**Goal**: A speaker named once is recognised in later meetings — port of Radnyk's voice-profile matching (per-speaker embeddings, cosine similarity, multiple samples per person) into the app
**Depends on**: Phase 13, Phase 12
**Requirements**: VOICE-01, VOICE-02, VOICE-03, VOICE-04 (supersedes v2 NAME-01..03)
**Scope notes**:
- Open question to resolve in research: which embedder. Radnyk uses SpeechBrain ECAPA (PyTorch) — not portable as-is. If FluidAudio's speaker-embedding model is used instead, existing `~/.radnyk/voice_profiles.json` vectors are incompatible and profiles are re-enrolled
- Carry over from Radnyk: embedding built from clean 1.2-5 s segments, up to 15 s per speaker; similarity threshold (0.63 for ECAPA — must be re-tuned for a different embedder); speakers with < 5 s total speech are not offered for naming
- Voice profiles are biometric data: stored locally only, deletable per person
**Success Criteria** (what must be TRUE):

1. Renaming "Speaker N" in a meeting applies to all of that speaker's segments and offers to save a voice profile
2. In a later meeting the same person is labelled by name automatically, with no false match between two enrolled people in a 3+ speaker test
3. Profiles can be listed, merged, and deleted in Settings
4. No voice-profile data leaves the device
**Planning notes (2026-10-15)**:
- Embedder resolved: FluidAudio CAM++ (`CampPlusEmbedder`, 192-d, public repo, 16.6 MB, beta). Nemotron 3 has no identity embeddings; Radnyk ECAPA profiles are not compatible and are not imported
- Owner decisions: naming both live and in saved meetings; every rename saves the voice automatically (no prompt)
- Embeddings are computed live (meeting audio is not saved) and stored per meeting; matching threshold calibrated on real recordings in Plan 06
**Plans**: 7 plans

Plans:
- [x] 14-01-PLAN.md — `SpeakerEmbedder` + CAM++ adapter, `VoiceSampleCollector`, `VoiceMatcher`, TDD (VOICE-02, VOICE-03)
- [x] 14-02-PLAN.md — `VoiceProfileStore` + `MeetingNote.voices`, TDD (VOICE-02, VOICE-04)
- [x] 14-03-PLAN.md — Live `VoiceIdentityTracker`, slot → name mapping, recorder wiring (VOICE-03)
- [x] 14-04-PLAN.md — Rename popover in bubble headers, rename/merge semantics, auto-save voice (VOICE-01, VOICE-02)
- [x] 14-05-PLAN.md — Voices tab in Settings: list, rename, merge, delete (VOICE-04)
- [ ] 14-06-PLAN.md — Threshold calibration + manual verification (VOICE-01..04)
- [ ] 14-07-PLAN.md — Short replies no longer fall into "Other": lower/relative Reconciler threshold, single-speaker rows always attributed (REC-04; owner report 2026-11-06)

#### Phase 15: Shared Model Storage

**Goal**: Models are downloaded once per Mac, not once per macOS user — one shared folder that every user can read, update and delete without admin rights
**Depends on**: none (independent of Phase 14)
**Requirements**: MODELS-01, MODELS-02, MODELS-03, MODELS-04
**Scope notes (2026-10-15)**:
- Measured ≈ 6.3 GB of models per user today (Gemma 4 E4B alone 4.8 GB); multi-account use without re-downloading is why Radnyk was started
- Location `/Users/Shared/WhisperClip/Models` with an inherited `group:staff` ACL (no admin prompt); `/Library/Application Support` rejected — needs admin to create, same ACL work anyway
- Per-user data (meetings, voice profiles, settings, tokenizers, diagnostics) stays per user. Reusing LM Studio / HF-cache copies is a separate idea
**Success Criteria** (what must be TRUE):

1. All models live in the shared folder; none remain in per-user folders after migration
2. A second macOS user uses every model with no download
3. Any user can update or delete a model downloaded by another user, without admin rights
4. Already-downloaded models are moved, not re-downloaded; per-user data stays per user
**Plans**: 4 plans

Plans:
- [ ] 15-01-PLAN.md — `SharedModelStore`: root + inherited ACL, permission repair, cross-user lock, TDD (MODELS-01, MODELS-02)
- [ ] 15-02-PLAN.md — All model download/load paths on the shared root; tokenizers etc. stay per user (MODELS-01, MODELS-02)
- [ ] 15-03-PLAN.md — Migration of existing per-user models by move; Settings/onboarding text (MODELS-03, MODELS-04)
- [ ] 15-04-PLAN.md — Manual verification with two macOS accounts (MODELS-01..04)

---

#### Phase 16: Parakeet Streaming Session Race (crash fix)

**Goal**: 1.1.0 no longer crashes in `StreamingEouAsrManager.deinit` during meetings
**Depends on**: none (bug fix; independent of 14 and 15)
**Requirements**: STAB-01
**Scope notes (2026-11-06)**:
- Three crashes on 1.1.0 on 2026-11-06; saved report: `swift_defaultActor_destroy` fatal error from `ParakeetVoiceToTextModel.startStreamingSession` ← `MeetingRecorder.handleMicLevelUpdate`
- Root cause: unsynchronised `streamingSessionMic` and text dictionaries on a plain-class singleton, touched in parallel by start/feed/finalize/stop tasks; see `16-CONTEXT.md`
- Morning CoreML/Metal assert crashes were on 1.0.50 — out of scope
**Success Criteria** (what must be TRUE):

1. Concurrent start/feed/finalize/stop of a streaming session cannot crash and never creates two sessions per source
2. Stress test passes, including a Thread Sanitizer run
3. A ≥ 1 h real meeting with quick mic turn-taking and a few days of normal use pass without a crash
**Plans**: 2 plans

Plans:
- [x] 16-01-PLAN.md — `ParakeetStreamingSessions` actor, single-flight start, detach-before-teardown, stress test, WhisperKit audit (STAB-01)
- [ ] 16-02-PLAN.md — Manual verification in real meetings (STAB-01)

---

#### Phase 17: Voice Consistency Check

**Goal**: When the diarizer puts a new voice into an existing speaker slot, the app notices and keeps names, renames and saved voices correct
**Depends on**: Phase 14
**Requirements**: VOICE-05, VOICE-06
**Scope notes (2026-11-06)**:
- Owner report: meeting with 5+ people, a new voice labelled as Speaker 1; renaming it renamed the earlier rows too. Nemotron 3 has 8 slots — this is a streaming merge, not a hard limit
- Root cause on our side: slot = person everywhere (Reconciler label, rename, identity lock, voice samples); see `17-CONTEXT.md`
- Approach accepted in principle: per-turn CAM++ check against the slot's voice → virtual speaker; manual "rename from here"; no auto-save of a mixed voice
**Success Criteria** (what must be TRUE):

1. A different voice inside one Nemotron slot gets its own speaker label in a 5+ speaker meeting
2. Renaming one speaker does not rename rows of a different voice that shared its slot
3. A slot with mixed voices does not produce a saved voice profile
**Plans**: TBD (research first: CAM++ thresholds on short call-audio turns, CPU cost)

---

## Ideas

Unscheduled ideas live in `.planning/IDEAS.md` (currently: Parakeet model folders after the FluidAudio upgrade, Hugging Face token, community fork review).

## Progress

| Phase                                | Milestone | Plans Complete | Status      | Completed  |
| ------------------------------------ | --------- | -------------- | ----------- | ---------- |
| 1. UI Decomposition                  | v1.0      | 3/3            | Complete    | 2026-03-22 |
| 2. ViewModel Extraction              | v1.0      | 4/4            | Complete    | 2026-03-22 |
| 3. SwiftData Migration               | v1.0      | 2/2            | Complete    | 2026-03-22 |
| 4. Test Coverage                     | v1.0      | 3/3            | Complete    | 2026-03-22 |
| 5. Hotkey Fix                        | v1.0      | 2/2            | Complete    | 2026-03-22 |
| 6. SpeakerBufferManager Actor        | v1.1      | 3/3            | Complete    | 2026-03-22 |
| 7. DualChannelAudioCapture Streaming | v1.1      | 1/1            | Complete    | 2026-03-22 |
| 8. MeetingRecorder Pipeline Rewire   | v1.1      | 2/2            | Complete    | 2026-03-22 |
| 9. Waveform Color Per Speaker        | v1.1      | 5/5            | Complete    | 2026-03-23 |
| 10. Mutable Data Model + Diarizer    | v1.2      | 2/2            | Complete    | 2026-04-18 |
| 11. Live Transcription Stream        | v1.2      | 4/4            | Complete    | 2026-04-18 |
| 11.1 Audio-Active Pending State      | v1.2      | 4/4            | Complete    | 2026-04-19 |
| 11.2 True Streaming ASR              | v1.2      | 4/4            | Complete    | 2026-04-19 |
| 11.3 Deps upgrade + Gemma 4 E4B      | v1.2      | 5/5            | Complete    | 2026-10-13 |
| 11.4 Nemotron 3 Diarizer             | v1.2      | 4/4            | Complete    | 2026-10-14 |
| 13. Reconciler — Async Enrichment    | v1.2      | 5/5            | Complete    | 2026-10-15 |
| 12. Chat Bubble UI                   | v1.2      | 3/3            | Complete    | 2026-10-15 |
| 14. Voice Profiles                   | v1.2      | 5/7            | Calibration/UAT pending | -          |
| 15. Shared Model Storage             | v1.2      | 0/4            | Planned     | -          |
| 16. Parakeet Streaming Race (crash)  | v1.2      | 1/2            | In progress | -          |
| 17. Voice Consistency Check          | v1.2      | 0/?            | Context     | -          |

\* Code complete and focused verification green; warning-clean build remains open carry-over work.

---

_Roadmap created: 2026-03-21_
_v1.1 section added: 2026-03-22 — Speaker Diarization milestone (Phases 6-10)_
_v1.2 revised: 2026-10-13 — inserted Phases 11.3, 11.4; added Phase 14; execution order 11.3 → 11.4 → 13 → 12 → 14_
_Phase 16 added: 2026-11-06 — crash fix for Parakeet streaming session race on 1.1.0_
_Plan 14-07 and Phase 17 added: 2026-11-06 — short replies in "Other"; new voice merged into an existing slot_
