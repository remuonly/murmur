# Murmur Low-Latency & High-Efficiency Architecture (v5 — Final Consensus)

> Target Branch: `remuonly/feat/fast` (Baseline: `v0.1.13` / commit `794e568`, 42 tests in 5 suites: 41 executed passing, 1 live-fixture test skipped)
> Review Status: v5 revision closing the final two surgical corners (G3 & G7) from Codex (`gpt-6.2-astra`, High) v4 review (G1, G2, G4, G5, G6 already approved).

---

## 1. Engineering Scope, Honesty & Measurement Contract

Cloud ASR inference + WAN RTT (~250–360 ms server tail convergence on `gemini-3.5-transcribe-live` after `audioStreamEnd`) is bounded by WAN physics and provider compute. This architecture eliminates **local pipeline stalls, cold-connect serialization, tail-frame loss, redundant Mach IPC, and unnecessary CPU/render work** while enforcing strict correctness invariants on user text, focus ownership, clipboard integrity, and hotkey ordering.

### Single Monotonic Clock Telemetry (`System/LatencyMetrics.swift`)
Every dictation trace uses one `ContinuousClock` + monotonic `traceID` (via `OSSignposter` + bounded in-memory `LatencySnapshot` ring buffer; **zero default per-success disk I/O**; optional export only when `MURMUR_PERF_LOG=1`):
- `fnEdge`, `effectStart`, `networkStart`
- `audioStartDone`, `firstDeviceSample`, `firstPcmAccepted`
- `transportReady`, `firstFrameSendComplete`, loopback `serverFirstFrameReceived`
- `fnRelease`, `sealRequested`, `audioIOStopped`, `lastSampleSeq`, `eosInFlight`, `eosSent`, loopback `serverEosReceived`
- `firstTranscript`, `finalTranscript`, `completedEvent`
- `deliveryStarted`, `pasteDispatched`, `verifyComplete`, `clipboardRestored`

All performance numbers are reported from **release-build (`-c release`)** deterministic benchmarks (p50/p95/p99, sample count $N$) separating cold vs warm vs failover, native vs blind paste, and offscreen draw vs composite cost.

### Files in Scope
- **Existing**: `App/DictationEngine.swift`, `App/MurmurApp.swift`, `Audio/AudioCapture.swift`, `Config/ConfigStore.swift`, `Models/Models.swift`, `Providers/Transcriber.swift`, `Providers/GeminiTranscriber.swift`, `Providers/OpenAITranscriber.swift`, `System/HotkeyMonitor.swift`, `System/FocusTracker.swift`, `System/ClipboardVault.swift`, `System/SoundEffects.swift`, `System/MurmurLog.swift`, `UI/CapsuleHUD.swift`
- **New**: `Providers/AudioFrameEncoder.swift`, `Providers/SessionPrewarmer.swift`, `System/LatencyMetrics.swift`
- **Tests**: All 5 existing suites in `Tests/MurmurTests/` preserved + new deterministic fault-injection, visual pixel-diff, and `-c release` performance suites.

---

## 2. Hard Invariants (Release Gates)

1. **Admitted-Sample Continuity & Zero Frames After EOS**: Every PCM buffer delivered by the CoreAudio tap and admitted to the active cycle is transmitted contiguously, in strict FIFO order, exactly once, with **zero** frames admitted or transmitted after the cycle's `EOS` fence (`lastSampleSeq` invariant). Hardware-to-last-tap latency is measured separately.
2. **Single-Delivery Transaction & Clipboard Integrity**: Only one delivery transaction may execute per turn (`deliveryID`). Auto-insertion never double-inserts text; never overwrites a user's newer `Cmd+C`; never strands auto-written dictation text on the clipboard on cancel/shutdown/supersede; never silently persists transcripts to disk or `UserDefaults`.
3. **Pre-Edge Focus Ownership & Irreversible Invalidation**: Target focus ownership covers the `Fn` edge (or falls back conservatively to `.awaitingCopy`); any observed focus/window/app switch sets irreversible sticky invalidation (`focusInvalidated = true`) for that generation; `IsSecureEventInputEnabled()` is always checked live right before paste (explicitly acknowledging macOS has no global AX notification for all Secure Input toggles).
4. **Zero-History Gemini Isolation**: No used WebSocket is ever recycled; resuming `.finalizing` on Gemini always opens a fresh zero-history socket while preserving `prefix` locally; 55 s hands-free rotation preserves synchronous factory injection testability.
5. **macOS 14+ & Swift 6.2 Strict Concurrency**: Pure Apple frameworks (`OSAllocatedUnfairLock` allowed; macOS-15-only `Synchronization.Atomic` forbidden); zero data races.
6. **Zero-Text HUD & Pixel-Exact Visual Parity**: Exact 42 pt Plan B (`Harmonic Veil`) & Plan B-4 (`Tethered Silk`, `148×42 pt` canvas / `84+12+46 = 142 pt` pods+gap) geometry, live `.behindWindow` blur, Reduce Motion, and pixel-diff verified snapshot parity.

---

## 3. Seven-Workstream Architecture (All 7 v2 Review Gates Resolved)

### Workstream 1: Unified Synchronous `HotkeyReducer` + Zero-IPC Tap (Resolves Gate 7)
**Files**: `System/HotkeyMonitor.swift`, `App/DictationEngine.swift`

1. **Zero-Allocation, Zero-IPC C-Level Tap Filter**:
   - `CGEventTap` runs on `CFRunLoopGetMain()` (zero thread hop under `MainActor.assumeIsolated`).
   - Read `type`, `keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))`, and `flags = event.flags` directly in C.
   - **ZERO external IPC inside tap**: Tap callback NEVER touches `NSPasteboard`, `AXUIElement`, `AVAudioEngine`, `NSSound`, or `NSPanel`.
   - When `!reducer.isTrackingFnPress` and event is neither `Fn` (`63`), nor `Esc` (`53`) while `reducer.isEscCancellable`, nor `.tapDisabled*`: return `Unmanaged.passUnretained(event)` immediately with **zero `NSEvent` allocation** and zero dispatch.
   - `.systemDefined`: only inspect `NSEvent(cgEvent:)` when `reducer.isTrackingFnPress` is true (`subtype.rawValue == 8`).
2. **Synchronously Committed Logical State (`HotkeyReducer`, exact branch parity, macOS 14 safe)**:
   - Owns synchronous `logicalPhase` (`.idle`, `.pendingBegin(pressID)`, `.listening`, `.finalizing`, `.delivering`, `.awaitingCopy`, `.feedback`, `.empty`, `.notice`), `logicalHandsFree`, `fnPhysicallyDown`, `pressedAt` (raw `CGEvent` ns → s), `pressID`, `stopOnRelease`, `resumedClosingCount`, and monotonic `effectEpoch`.
   - **Exact branch fidelity on `Fn` down** (matching `DictationEngine.swift:346-374`):
     - If `fnDown && !unmodified` (any of `.command`, `.control`, `.shift`, `.option` held): ignore.
     - If `logicalPhase == .delivering` or `pressedAt != nil`: ignore.
     - If `logicalPhase == .listening && logicalHandsFree`: set `pressedAt` and `stopOnRelease = true` ONLY — do **NOT** enter `.pendingBegin` and do **NOT** emit `.begin` (preserving `Fn+Arrow` during hands-free, `HotkeyTests:80-98`!).
     - Only when `!stopOnRelease` (starting from `.idle`/`.notice`/`.feedback`/`.empty`/`.awaitingCopy`, or resuming from `.finalizing`): snapshot in-memory `PressFocusCredential(pid, focusEventSeq, observerFullySubscribed)` from `FrontmostFocusMonitor` (pure in-memory read, zero IPC!), synchronously advance `logicalPhase = .pendingBegin(pressID)` (which IS `isEscCancellable`), advance `effectEpoch`, and emit `.begin(epoch, resume, pressFocusCredential)`.
   - **Other synchronous transitions**:
     - `Esc` down while `isEscCancellable` (`.pendingBegin`, `.listening`, `.finalizing`, `.awaitingCopy`) → **synchronously** consumes `Esc` (`shouldConsume = true`), advances `effectEpoch` (invalidating any queued `.begin`!), resets `logicalPhase = .idle`, and emits `.cancel(epoch)`. A second `Esc` immediately sees `.idle` and passes through unconsumed.
     - `Fn+Arrow` / `Fn+Delete` / other key while `pressedAt != nil` → **synchronously** invalidates press, advances `effectEpoch`, restores `logicalPhase`, and emits `.invalidatePress(epoch, restoreClosingCount)` (when `stopOnRelease == true` in hands-free, simply clears `pressedAt`/`stopOnRelease` and keeps listening!).
     - `Fn` release ending speech (`stopOnRelease || timestamp > start + 0.30`) → **synchronously** advances `logicalPhase = .finalizing`, resets `logicalHandsFree = false`, and locks an in-memory `frozenReleaseBaseline: Int?` strictly from the **already-established** in-process clipboard baseline (ZERO `NSPasteboard` IPC inside tap!).
       - **Strict Baseline Lock Rule (No Post-Edge Refresh)**:
         - The in-process baseline is established *outside* the tap (e.g., when a non-resumed `begin()` starts listening).
         - If `frozenReleaseBaseline == nil` at the release edge (e.g., `begin` effect had not executed yet when `Fn` released), permanently mark this turn `clipboardBaselineUnavailable = true` (forcing conservative `.awaitingCopy`, never upgrading in late `begin` or `finish`).
         - On `resume`, preserve the existing frozen baseline — a late `begin(resume: true)` MUST NEVER overwrite a frozen baseline with a post-edge `NSPasteboard` read!
         - In the async `.finish` effect and pre-paste `deliver()` gate, verify live `clipboard.board.changeCount == frozenReleaseBaseline`; any mismatch (including a user `Cmd+C` occurring between release and delayed effect execution) routes conservatively to `.awaitingCopy` without ever touching the user's clipboard!
         - Direct non-tap `engine.finish()` calls (unit tests like `DeliveryTests:203-219`) continue reading `closingCount = clipboard.board.changeCount` directly when no tap-frozen baseline was supplied.
     - Non-hotkey engine transitions (`deliver`, `complete`, `cancel`, `handleSessionFailure`, admission failure → `.notice`) synchronously reconcile `reducer.syncFromEngine(phase:handsFree:)`.
   - **Dual Execution Mode**: Production `CGEventTap` schedules `[HotkeyEffect]` via injectable `EffectDispatcher` (default: `DispatchQueue.main.async` checking `effect.epoch`); direct `engine.handleKeyEvent(_ event: NSEvent)` runs the exact same reducer + executes effects **synchronously inline** (preserving `HotkeyTests:140-143, 174-180`).
   - **Acceptance Tests**: Blocking pasteboard test double proving **zero** `NSPasteboard` calls during tap callback; paused-dispatcher sequence tests covering `Fn → Esc`, `Fn+Arrow → up`, hands-free `Fn+Arrow` combo (preserving active dictation), `Fn` ignored during `.delivering`, double `Esc`, missing key → `.notice` rollback, `300 ms` vs `301 ms`, finalizing resume combo restoring `closingCount`, `systemDefined` subtype != 8, tap timeout recovery, and **paused-dispatcher finalizing-resume → hold >300 ms → release → user copies new text → execute `begin` & `finish`** asserting user's new clipboard is never temporarily overwritten and tap pasteboard calls == 0.

---

### Workstream 2: Parallel Cold Connect, Opt-In Single-Shot Warm Candidate & Pre-Send Retry (Resolves Gate 6)
**Files**: `Providers/SessionPrewarmer.swift`, `Providers/Transcriber.swift`, `Config/ConfigStore.swift`, `App/DictationEngine.swift`

1. **Primary Latency Win (Always On) — Parallel Cold Connect**:
   - After the 4 synchronous admission gates (`resume`, config error, API key, mic auth), `begin()` snapshots immutable `SessionConfigSnapshot(provider, model, endpoint, apiKey, credentialGeneration)` and immediately kicks off transport connection on the transport's background executor **before** Focus capture and Audio startup — running TLS/WebSocket handshake in parallel with local setup.
   - Same-generation cancel or capture failure immediately closes the in-flight connection.
   - Dedicated reusable `URLSession` (`urlCache = nil`, `waitsForConnectivity = false`, preserving system proxy, default cookies for cookie-auth proxies, auth headers, and injectable `WebSocketTransport`), with separate handshake timeout, active liveness, and observation deadlines.
   - Typed `TranscriberFailure` (`auth(Int)`, `rateLimited(retryAfter:)`, `quota`, `transient(String)`, `protocolError(String)`, `bufferOverflow`, `timeout`) with privacy-safe error summaries (no raw provider payload dumped to `privacy: .public` logs) and backoff/`Retry-After` gating.
2. **Strict Pre-Send Retry Boundary (`audioSendAttempted`)**:
   - Inside the single transport writer, permanently flip `audioSendAttempted = true` **BEFORE** calling `socket.send` on the first `.audio` frame!
   - Automatic one-shot transparent cold reconnect is permitted **ONLY** when:
     1. Failure is `.transient`,
     2. `audioSendAttempted == false` (provably zero audio bytes ever handed to the wire — zero duplicate upload/billing risk!),
     3. Zero transcript received on this socket,
     4. Not cancelled / not overflowed, and max 1 retry per session.
   - On failover, atomically extract un-attempted queued PCM frames, byte reservation, `nextSeq`, and `pendingSeal` from the failed transport's `IngressState` BEFORE `close()` clears it, transfer them FIFO into the replacement cold transport, and fence all late callbacks from the failed transport.
3. **Opt-In Single-Shot Post-Dictation Warm Candidate (Default `false`)**:
   - Config key `"prewarm": false` (default **`false`** — zero background connects on unverified proxies/providers/quotas; opt-in via `config.json` `"prewarm": true`).
   - When opted in (`prewarm == true`), eligible ONLY for dedicated transcribe models (`isTranscribeModel` / OpenAI transcription).
   - **Trigger Discipline**: Keyed per `dictationID` (monotonic per session), triggered at most **once** on a **genuinely succeeded dictation** (NEVER from `handleSessionFailure`, NEVER from `confirmPendingCopy` re-trigger, NEVER from `teardown`/`cancel`/`shutdown`/app-launch/config-change/wake, and NEVER dialing live network in unit tests unless using injected transport!).
   - Single-owner state machine (`warming → ready → leased → closed`) with monotonic `candidateID`, 45 s TTL, **zero refill on expiry**, no ping loop, exact config key `(provider, model, fullEndpoint.absoluteString, credentialGeneration)` (ignoring unrelated settings like `sound_effects`).
   - 48 s hands-free Gemini rotation warm-ahead is a separate single-shot handoff strictly during an active ≥ 48 s hands-free session; actual swap at ≥ 55 s only switches when ready (preserving synchronous injected-factory rotation tests in `StreamingTests:251-295`).
   - **Acceptance Tests**: Zero retry when first audio frame is in-flight & server drops after receiving it; exact single PCM + EOS delivery when setup fails before first audio send after `Fn` release; single warm trigger per succeeded `dictationID` (zero on failure / manual copy / cancel / teardown).

---

### Workstream 3: Unified Audio Boundary, Lossless Seal-Then-EOS & Thread-Safe `AudioCapture` (Resolves Gate 3)
**Files**: `Audio/AudioCapture.swift`, `System/SoundEffects.swift`, `App/DictationEngine.swift`

1. **`AVAudioEngine` Sole Production Backend + `captureControlQueue` + `AudioStreamRouter`**:
   - Retain `AVAudioEngine` (preserving AirPods/USB/Voice Isolation and `AudioCapture.engine` / `DeliveryTests:275-292` compatibility).
   - Protect `AudioCapture` route metadata (`captureID`, `state`, `tapFormat`, `assignedDevice`) with `OSAllocatedUnfairLock` so `routeIsIntact(devices:)` is 100% race-free and route-change callbacks carry `captureID` (ignoring stale capture notifications).
   - `AudioCapture` outputs PCM through an `OSAllocatedUnfairLock`-guarded **`AudioStreamRouter`** holding the current active target `(sink, sessionID, cycleID)` — decoupling tap lifetime from a single hardcoded client pointer!
   - Tap callback:
     - Computes channel-0 RMS via `Accelerate.vDSP_rmsqv` (preserving exact `0.012` threshold parity & monotonic voice timestamp forwarded to MainActor independent of HUD throttling).
     - Reuses a pre-allocated `AVAudioPCMBuffer` scratch buffer (reallocated only if CoreAudio delivers a larger frame count, bounded against pathological sizes with deterministic failure — never silent drop), then copies converted Int16 bytes into an **exclusive owned `Data`** once at handoff (zero scratch-buffer aliasing!).
     - Requests low-latency `max(512, inputRate * 0.02)` (~20 ms nominal) tap buffer and logs actual delivered frame sizes in `LatencyMetrics`.
2. **Exact Lossless Seal-Then-EOS Sequence (`sealAndStop`)**:
   - **Headless `finish()` (`capture == nil`, e.g., `StreamingTests:123-135, 369-379`)**: directly enqueues `.seal(cycle)` on the client's command stream.
   - **Active capture `finish()`**:
     1. Synchronously freezes new lifecycle mutations for this capture on `captureControlQueue` (fenced by `captureID`). Any tap callback ALREADY entered completes normally and submits to the current cycle; new tap invocations arriving after `sealing` begins exit immediately.
     2. On `captureControlQueue`: calls `engine.stop()` and `inputNode.removeTap(onBus: 0)` and waits on `callbacks.wait()` (off MainActor!).
     3. Loop-drains `AVAudioConverter` with `.endOfStream` until `.endOfStream` or `frameLength == 0`, submitting each residual PCM chunk to the same `(sessionID, cycleID)` sink with contiguous `seq`.
     4. Enqueues `.seal(cycle: cycleID, lastSeq: lastSampleSeq)` into the **EXACT SAME** outbound FIFO right after the last residual chunk, then releases hardware resources.
   - **On `cancel()`**: sets `discard = true` (skipping drain & EOS), stops `engine` on `captureControlQueue`, closes client immediately.
3. **Decoupled Stream Switch vs Bounded Old-Stream Closure (Zero Lost Tail Text or Queued `.seal`)**:
   - Define `isUntouchedEmpty` atomically on `IngressState`: **`!hasEverAdmittedAudio && !hasPendingCommands && !hasInFlightSend`** (explicitly counting 0-byte queued `.seal` commands in `hasPendingCommands` so a queued `.seal` is never dropped!).
   - **Decouple "switch capture to new stream" from "close old stream"**:
     - **55 s Hands-Free Gemini Rotation**: Keep existing natural silence / confirmation gate; check & switch `AudioStreamRouter` to `freshClient` atomically in one synchronous operation so the new stream starts in parallel immediately.
     - **Old-Stream Retirement (Both 55 s Rotation & Gemini Resume)**:
       - If `oldClient.isUntouchedEmpty == true` (never admitted audio, zero pending commands including `.seal`, zero in-flight send — e.g., empty mock clients in `StreamingTests:251-295`): **close synchronously immediately!**
       - Otherwise (`oldClient` admitted any audio or has a pending `.seal`/send): move `oldClient` into an ordered `drainingSegments` tracker (indexed by source segment order `segIdx`), ensure its converter drain + queued PCM + `.seal` all complete on the wire, and keep observing its receive loop through the existing bounded tail-convergence window (`180 / 220 / 1500 ms` after its `onEndSent`) so late tail text arriving 30 ms+ after EOS is NEVER cut off! Merge confirmed text deterministically in strict source-segment order (`seg₀ + seg₁ + ... + currentSessionText`) once before closing each retired segment; if `deliver()` runs while an older segment is still finishing its bounded tail window, await its convergence (within the bounded deadline) so final delivery happens **once** with complete ordered text! Only explicit user `cancel()` discards & closes all `drainingSegments` immediately.
     - **OpenAI Resume During Drain**: New capture start is serialized behind the previous `sealAndStop` on the same serial `captureControlQueue` with `newCycleID = cycle + 1`, guaranteeing the old cycle's converter drain + `.seal(oldCycle)` completes in strict FIFO order before any `newCycleID` frame is emitted.
4. **Lazy Non-Blocking `SoundEffects.swift`**:
   - Synthesize WAV data lazily ONLY on first play when `enabled == true` (zero work when `sound_effects: false`).
   - Prepare reusable playback objects on a background utility queue (never touching input devices), and invoke `.stop` cue **after** `sealAndStop` / EOS dispatch.
   - **Acceptance Tests**: Delayed `stop` with last tap callback in-flight (zero lost tail frames, zero frames after EOS); immediate send success + 30 ms delayed tail text during both Gemini resume and 55 s rotation (asserting complete ordered text delivered once); 0-byte `.seal` queued in FIFO waiting for writer during rotation/resume (asserting `.seal` is delivered to peer); blocked converter drain during both Gemini & OpenAI resume; late route-change notification with stale `captureID`.

---

### Workstream 4: Single-Ingress Atomic Accounting, Single Writer & Cross-Turn Completion Safety (Resolves Gates 4 & 5)
**Files**: `Providers/GeminiTranscriber.swift`, `Providers/OpenAITranscriber.swift`, `Providers/AudioFrameEncoder.swift`, `Providers/Transcriber.swift`

1. **Single Lock-Guarded `TranscriberIngress` (`OSAllocatedUnfairLock`) + Single Background Writer**:
   - ALL producers (tap thread, MainActor facade `appendAudio`/`finish`/`resumeAudio`/`close`, and `captureControlQueue` drain/seal) go through ONE atomic `IngressState`:
     - Holds `closed`, `ending`, `cycle`, `epoch`, `nextSeq`, `queuedBytes`, `maxBytes` (`256,000` Gemini / `384,000` OpenAI), `audioSendAttempted`, `eosState`, and an **`$O(1)$` head-index ring deque** (nil-ing popped slots immediately to release `Data`).
   - **Strict Reservation & Reclamation**:
     - `appendAudio` / `enqueueAudio` atomically validates `!ending && !closed` and `data.count <= maxBytes - queuedBytes`; on overflow sets `closed = true`, clears queue, and returns `.overflow` so MainActor facade immediately sets `closed == true` and emits **exactly one** error (`StreamingTests:192-204, 430-439`).
     - Every `.audio` command's `byteCount` is reclaimed by the writer upon send completion guarded ONLY by `commandEpoch == currentEpoch && !closed` — **NEVER skipped when `cycle` changes on `resumeAudio()`** (preventing quota leak across resumed cycles!), while late completions after `close()` see `closed == true` and never touch a new connection!
     - Only EOS publication (`endSent = true`, `onEndSent()`) checks `commandCycle == currentCycle`, preserving synchronous reentrancy in `StreamingTests:166-187`.
   - **Default 1:1 Per-Chunk Framing + `AudioFrameEncoder`**:
     - Single in-flight send, strict FIFO 1:1 per chunk (no hidden coalescing threshold hacks).
     - `AudioFrameEncoder` builds Gemini & OpenAI audio WebSocket text frames via static UTF-8 prefix/suffix + Base64 (no `Dictionary` / Obj-C bridging / `JSONSerialization` / `\/` escaping), plus static EOS text frames.
2. **Causal EOS & Protocol-Grounded Cross-Turn Completion Attribution (Gate 5)**:
   - Explicit per-cycle EOS state: `.open → .eosInFlight(cycle) → .eosSent(cycle)`.
   - Distinguish correlated vs uncorrelated completion via `TranscriberEvent.completed(correlated: Bool)` (pattern `case .completed:` remains source-compatible with existing tests).
   - Before `await socket.send(eosFrame)`: set `.eosInFlight(cycle)`.
   - If a server completion arrives while `.eosInFlight(cycle)`: **stash it as `pendingCompletion(cycle, correlated)`** rather than dropping it or firing before `endSent == true`. Once `socket.send(eosFrame)` succeeds, transition to `.eosSent(cycle)`, publish `endSent = true` + `onEndSent()` on MainActor FIRST; then **re-verify `session` and `cycle == currentCycle`** (in case `onEndSent` reentrantly called `resumeAudio()`!) before publishing `pendingCompletion`! If `socket.send(eosFrame)` throws, discard `pendingCompletion` and route to failure.
   - **Strict Completion Authority (Zero Tail Truncation)**:
     - **OpenAI Realtime with `input_audio_buffer.committed` correlation**: Parse `input_audio_buffer.committed` (`item_id`, `previous_item_id`) on the background receive loop. Use `previous_item_id` chain when available and arrival order strictly for **text concatenation** (`StreamingTests:389-426`), never for claiming completion. Emit `.completed(correlated: true)` ONLY when `conversation.item.input_audio_transcription.completed` matches `committedItemIDForCycle[currentCycle]` after `.eosSent(currentCycle)` → `DictationEngine` delivers immediately (0 ms fast path!).
     - **Gemini boolean `generationComplete`/`turnComplete` & uncorrelated OpenAI `completed` (no `committed` mapping)**: Emit `.completed(correlated: false)` ONLY after `.eosInFlight(currentCycle)` (satisfying direct client tests like `StreamingTests:242-245`). Inside **`DictationEngine`**, `.completed(correlated: false)` NEVER immediately closes or delivers — it is treated strictly as observation progress, preserving the proven **`180 ms` (`tailConfirmed`) / `220 ms` (post-transcript settle) / `1500 ms` (observation deadline)** convergence rules so neither a stale Gemini `generationComplete` before late `"后半句"` nor an uncorrelated OpenAI `item₁` before `item₂` can ever truncate tail text!
   - **Acceptance Tests**: Concurrent `append + seal`, blocked `send` during scratch reuse, cross-cycle resume reaching exact 8 s cap, `onEndSent` reentrant `resumeAudio()` discarding stale stashed completion, engine-level stale Gemini `generationComplete` followed 30 ms later by `"后半句"` delivering full combined text once, fast correlated `completed` arriving before `socket.send(eos)` continuation resumes, and engine-level single-commit multi-item OpenAI (`item₁` + `item₂`) delivering both items together in a single delivery!

---

### Workstream 5: Pre-Edge Focus Ownership, Single-Transaction Delivery & Safe Restore (Resolves Gates 1 & 2)
**Files**: `System/FocusTracker.swift`, `System/ClipboardVault.swift`, `App/DictationEngine.swift`

1. **Pre-Edge Focus Ownership (`FrontmostFocusMonitor`, Gate 1)**:
   - Maintain a lightweight `AXObserver` attached to the current frontmost external app on `NSWorkspace.didActivateApplicationNotification` (re-evaluated on activation/permission grant/wake), tracking in-memory `(observedPid, focusEventSeq: UInt64, bothNotificationsSubscribed: Bool)` (checking return codes of BOTH `AXObserverAddNotification` calls for `kAXFocusedWindowChangedNotification` and `kAXFocusedUIElementChangedNotification`).
   - **Unconditional Sequence Increment (No `A → B → A` or App-Root Masking)**: Every delivered `kAXFocusedUIElementChangedNotification` or `kAXFocusedWindowChangedNotification` (even if macOS passes the app root element repeatedly!) unconditionally increments `focusEventSeq` and sets irreversible **`focusInvalidated = true`** on an active session — NEVER swallowing an event based on `CFEqual` or `matches()`!
   - **Strict Press-Edge Credential Rule (Zero Unobserved Auto-Paste)**:
     - Inside `CGEventTap` at the exact `Fn` press edge (pure in-memory read, zero IPC!), lock `PressFocusCredential(pid, focusEventSeq, observerFullySubscribed)` from `FrontmostFocusMonitor`.
     - **If `observerFullySubscribed == false` (missing, partial, or no valid press-edge credential)**: do **NOT** run a post-press AX query to grant auto-paste! Immediately route the session conservatively to `.awaitingCopy` (`focus = nil`, `clipboardRoute = true`, `focusInvalidated = true`), and never upgrade it later!
     - **If `observerFullySubscribed == true` for `pressPid`**: run the batched single-element AX query (`AXUIElementCopyMultipleAttributeValues`, explicit `CFNull`/`AXValue(.axError)` fail-closed checks, bundle/DOM short-circuit before `hasWebAreaAncestor`, skipping `AXValue` for `.blindPaste`) on dedicated serial `axWorkerQueue`. Accept the returned `FocusSnapshot` ONLY if `transportGeneration == current && !focusInvalidated && monitor.observedPid == pressPid && monitor.focusEventSeq == pressFocusSeq && currentFrontmostPid == pressPid && !IsSecureEventInputEnabled()`; otherwise discard and stay conservatively `.awaitingCopy`.
     - `resume`: keeps existing `focus` and `focusInvalidated`; NEVER re-captures focus once invalidated.
     - Explicit invariant note: macOS does not notify on all Secure Input toggles, so `IsSecureEventInputEnabled()` is always verified live right before paste.
2. **Single-Owner Delivery Transaction & Decoupled Clipboard Lifecycle (Gate 2)**:
   - **No default AX direct write** (`kAXSelectedTextAttribute` disabled by default).
   - **Separate `transportGeneration` vs `activeDeliveryID`**:
     - `teardown()` closes capture/socket and increments `transportGeneration` ONLY — **normal `teardown()` during `deliver()` NEVER revokes `activeDeliveryID` and NEVER restores `pendingPasteGeneration`!**
     - First entry into `deliver()` guards `activeDeliveryID == nil`, cancels `settleWorkItem` & observation deadline timers, allocates `deliveryID += 1`, and sets `activeDeliveryID = deliveryID` exclusively before any async step.
   - **Three-Stage Delivery**:
     1. **Consolidated Pre-Paste Read**: ONE focus safety check + single batched `(AXValue, AXSelectedTextRange)` read (zero `AXValue` read for `.blindPaste`).
     2. **Separated Clipboard Snapshot + Post-Snapshot Re-Verify**:
        - `ClipboardVault.prepareSnapshot(ifUnchangedSince: closingCount)` reads multi-type pasteboard items WITHOUT mutating pasteboard yet.
        - Immediately after snapshot (which may have paused on slow promised data!), **re-verify** `activeDeliveryID == deliveryID`, `!focusInvalidated`, `focus.matches()`, `!IsSecureEventInputEnabled()`, and `board.changeCount == closingCount`. If anything changed → abort cleanly without mutating pasteboard (enter `.awaitingCopy` ONLY if `activeDeliveryID == deliveryID`, never mutating a newer/cancelled session!).
        - `ClipboardVault.commitWrite(text, snapshot:, expectedChangeCount:)` writes clipboard, validates strict `+1` `changeCount` continuity (`newGeneration == expected + 1`) and post-write stability, and binds `pendingPasteGeneration` to `deliveryID` as the sole restore owner.
        - **Explicit macOS `NSPasteboard` Platform Boundary**: AppKit `NSPasteboard` provides no cross-process atomic compare-and-swap clear primitive (`clearContentsIfChangeCountEquals`). `ClipboardVault.restore(ifOwnedBy:)` minimizes the window to the single check → `clearContents()` boundary and skips clearing whenever `board.changeCount != ownedGeneration` before clearing. If a concurrent external copy lands strictly between the ownership check and `clearContents()`, `clearContents()` has already cleared that concurrent write (and `writeObjects(savedItems)` may write back the older snapshot before `restore` returns); `restore` deterministically detects the `> +1` sequence jump (`restoredGeneration != previousOwner + 1`) and returns `nil` so Murmur never mints a trusted self-restore retry baseline, after which subsequent fallback routes conservatively to `.awaitingCopy` without touching the clipboard again.
     3. **Paste & Strong Early-Restore Proof**:
        - **`.blindPaste`**: Keep **`200 ms`** restore delay (documented compatibility heuristic) held safely across normal `teardown()`.
        - **`.axVerified`**: Progressive read-only verification (`25 → 60 → 110 → 160 ms`, absolute deadline `t0 + 160 ms`, per-probe AX timeout capped to remaining budget).
          - **Early restore is permitted ONLY when**: `normalize(previousValue) != normalize(expected)` **AND** `normalize(current) == normalize(expected)` (exact edit match!).
          - Same-text replacement (`"你好" → "你好"`), placeholder disappearance, and `contains` fallback MUST wait the full `160 ms` window before running full `insertionMatches`!
     4. **Sole-Owner Cleanup**: `restorePendingPasteIfOwned()` runs **ONLY** on explicit `cancel()`, `shutdown()`, or when a new delivery supersedes `activeDeliveryID` (NEVER on normal `teardown()`!). Any late async callback seeing `deliveryID != activeDeliveryID` exits silently without calling `enterAwaitingCopy` or modifying state. Whenever `board.changeCount != ownedGeneration`, `ClipboardVault` drops `savedItems` immediately without overwriting the newer clipboard.
   - **Acceptance Tests**: Paused `begin` dispatcher switching same-PID `A → B` under BOTH full observer registration and partial/missing observer registration; `A → B → A` & repeated app-root notifications; switch mid-async-snapshot; stale observer callback; two concurrent completion triggers; `Esc` mid-AX-query; switch during slow promised-data snapshot; delayed-reading target app across normal `teardown()` (verifying dictation text is pasted intact!), followed by explicit cancel / shutdown / newer user `Cmd+C`; same-text replacement (`"你好" → "你好"`) with delayed paste read.

---

### Workstream 6: Pixel-Faithful Cached HUD & Coalesced State Updates
**Files**: `UI/CapsuleHUD.swift`, `App/DictationEngine.swift`, `App/MurmurApp.swift`
- Coalesce multi-property mutations in `DictationEngine` into a single `notifyState()` per transition; cache `NSImage` by symbol name in `MurmurAppDelegate` and skip unchanged `toolTip` updates.
- `CapsuleHUD.swift`:
  - Direct main-runloop `Timer` (`MainActor.assumeIsolated`, zero `Task` allocation per tick).
  - Adaptive FPS: `60 fps` active transitions & `.listening`/`.finalizing`/`.notice`; `24 fps` settled `.awaitingCopy` (`elapsed >= 0.65 s`); `0 fps` settled `.empty` (`>= 0.28 s`) & `.feedback(.cursor)` (`>= 0.36 s`); immediate redraw & timer re-arm on phase/hover/press change; Reduce Motion (no timer) & `fixedTime` snapshot paths preserved.
  - Shared static `CGColorSpaceCreateDeviceRGB()`, cached static `CGGradient`s (no unbounded caching of dynamic per-frame colors), cached static even-odd outer drop shadow `CGImage` keyed by `(bounds, pillRect, backingScale)` (never rasterizing `NSVisualEffectView`, never covering glass with filled shadowPath), skipping `OuterAmbientLiftView.needsDisplay` on ticks where outer halo is static.
  - Precomputed `listeningWindowLUT` (69 entries) & `finalizingWindowLUT` (55 entries) + reusable `[CGPoint]` scratch buffers.
  - Dirty-checked `syncSplitBlurFrames()` keyed by `(leftRect, rightRect, cornerRadius, isHidden, hasLiveBackdropBlur, windowAttached)` with `CATransaction.setDisableActions(true)`.
  - **Acceptance Tests**: Capture baseline PNGs before HUD changes and assert pixel-level equivalence (including alpha channel / transparent regions) across all 16 `CapsuleVisualTests` states at fixed timestamps, plus Reduce Motion, hover/press, and live/offscreen paths.

---

### Workstream 7: Idle-Zero Maintenance, Privacy-Safe Async Logging & Telemetry
**Files**: `App/DictationEngine.swift`, `Config/ConfigStore.swift`, `System/MurmurLog.swift`, `System/LatencyMetrics.swift`
- Stop `maintenanceTimer` in healthy `.idle` state (re-evaluating on `install`, `didBecomeActive`, `menuNeedsUpdate`, `didWakeNotification`, permission changes); `2.0 s` (`tolerance = 0.5`) when permissions missing; active-only timer during `.listening`/`.finalizing`.
- `ConfigStore`: `3.0 s` (`tolerance = 0.5`) safety-net poll alongside `DispatchSource` dir+file watchers (100 ms debounce + `begin()` instant stat check preserved).
- `MurmurLog`: Bounded serial utility queue owning one reused `ISO8601DateFormatter`, clean flush on `applicationWillTerminate`, test-skip preserved, and privacy-redacted/enumerated error summaries (never logging audio, transcript, `AXValue`, API keys, full custom URLs, or unredacted provider payloads to `privacy: .public` or disk).
- Retain proven `180 / 220 / 1500 / 12000 ms` settle/deadline windows.
