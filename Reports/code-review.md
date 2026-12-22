# Ghostwriter 0.1.0 code review for Neon

22 December 2026 | Working tree on main, no commits yet

**Hold the daily-use release.** Fix startup and control of text access first. Prove the keyboard and Accessibility paths with fixed suggestions before evaluating a model. Keep the existing app available during testing.

Paths below are relative to the repository. App/ and MacIntegration/ are under Ghostwriter/Ghostwriter/. InferenceService/ and GhostwriterTests/ are under Ghostwriter/. Core/ means Packages/CompletionCore/Sources/CompletionCore/. Line numbers refer to the reviewed snapshot.

## P0 / Global completion cannot start reliably

**MacIntegration/ShortcutTap.swift 108-128, 146-183 and App/GhostwriterController.swift 197-209.** The worker assigns createdOK only after setupAndRunTap returns. On success that function signals readiness and then enters CFRunLoopRun. While the loop is running, the caller reads the initial false, reports a permission failure and pauses the reducer. Rechecking can create additional taps because isStarted stayed false. This is a control-flow defect independent of the user’s permission settings.

**Fix and verify.** Publish the setup result and owned resources together before signaling. Separate creation from running the loop. Serialize start and stop, and join the original lifecycle before restarting. Inject a fake that holds the loop open. Assert that startup succeeds before the loop exits, two starts create one tap, one stop removes it, and denied creation leaves no observer behind.

## P1 / Pause and failed startup still permit text reads

**App/GhostwriterController.swift 172-177, 197-204, 212-221, 411-479 and MacIntegration/FocusObserver.swift 93-100, 338-366.** Pause disarms the tap and hides the panel but leaves the focus observer reading the field. The failed-start branch also leaves it attached. The reducer's paused check happens after the text read. Controller and dictation state retain context. The stop path schedules cleanup and then clears the run-loop reference before the callback necessarily uses it.

**Fix and verify.** Deny reads at the source before pausing. Invalidate pending callbacks and commits, clear the current context and dictation state, detach AX subscriptions and reset inference. Capture the original loop for teardown. Use one shutdown path for pause, denied access, lock and failed startup. With an instrumented reader, send focus/value events during each state and assert zero new reads, requests or writes. Exercise repeated pause and resume.

## P1 / Disable in This App and Resume can apply old values

**App/GhostwriterController.swift 92-129, 212-221 and App/SettingsStore.swift 32-69, 145-170.** Combine subscriptions read the store synchronously while @Published is delivering the incoming value. The computed policy still uses the old set. An isolated reproduction disabling TextEdit received a set containing TextEdit while the policy contained no disabled apps. When resuming, the callback received false but the store still read true. Shortcut and completion configuration have the same pattern.

**Fix and verify.** Build immutable configurations from the emitted values, or apply a single consistent post-change snapshot. Immediately invalidate any preview and unbind a newly disabled field. Verify the first toggle and first remap take effect without an app activation, a second change or a restart.

## P1 / Unverified fields are treated as chat composers

**MacIntegration/FieldPolicy.swift 106-115, 170-224 and MacIntegration/FieldReader.swift 102-143.** All priority chat apps are enabled by default, although Reports/compatibility.csv marks them untested. A generic editable AXTextField without an identifier or window title in com.openai.codex was classified as ChatGPTComposer in a policy probe. The switch assigns a name based on bundle ID. It verifies neither composer identity nor ancestry. Unknown enabled status defaults to true, and live marked-text state is hardcoded false. The keyword filter cannot establish that an arbitrary field is safe.

**Fix and verify.** Keep unverified surfaces off. Require positive, tested editor and window identification, safe input state and verified insertion capability. Fail closed on missing critical metadata. Drive the real reader through an AX test double and assert zero text queries for ambiguous fields, credentials, composition, search and settings. Keep each adapter disabled until its own live trial passes.

## P1 / A queued write can outlive its authorization

**MacIntegration/Committer.swift 92-118, 144-157 and MacIntegration/FocusObserver.swift 121-173.** Preflight and insertion are separate operations. The AX write rechecks a hash and writability but omits the reservation generation, selection, prefix and current frontmost app. Its 80 ms wait can time out without cancelling the queued block. A delayed write can still run after failure, or replace a new selection in the same element. The Unicode branch targets a process and cannot guarantee which field in it receives each chunk.

**Fix and verify.** Carry a cancellable reservation with an absolute deadline. Recheck the foreground process, actual element identity, generation, policy, caret and prefix on the owning thread immediately before writing. Reject expired jobs before dispatch. Distinguish unknown outcomes after dispatch from failed writes. Never retry automatically. Disable unproven Unicode adapters. Delay the queue past the deadline and change the selection, switch fields, pause and switch apps between preflight and write. Each invalidated job must perform zero writes.

## P1 / The first accepted word can cancel the rest

**App/GhostwriterController.swift 438-462, 675-699, MacIntegration/DictationGuard.swift 93-105 and Core/Reducer.swift 373-379.** A host may notify AXValueChanged before commitLive returns. The controller classifies the inserted word before recording it as an accepted commit. A change of three or more units can be labeled dictation, which invalidates the committing state. The later commitVerified call then returns no effects. The reducer’s guard in handleEdit is too late. The Debug editor also calls didChangeText during insertText, which can invalidate the reservation through the non-deliberate branch.

**Fix and verify.** Track the expected edit before dispatch. Route its matching echo to verification before dictation classification, and cancel on unrelated edits. Test both callback orders, duplicated notifications, and a Tab, Tab, full sequence with a first insertion longer than two letters. Verify document text, caret and displayed tail after each step.

## P1 / Suggestions stop in longer drafts

**MacIntegration/FieldReader.swift 183-194 and MacIntegration/DictationGuard.swift 69-90, 109-120.** The reader keeps a moving 512-unit window. The guard expects the new prefix to contain the entire old prefix at the beginning. Appending one character normally drops one from the left. A probe using 512 a characters followed by b yielded settlingAfterDictation despite a recent key event. The controller consequently skips prediction.

**Fix and verify.** Compare the expected overlap using the absolute length change and Unicode-safe boundaries. Seed the initial observation from the focused field. Exercise 511, 512, 513 and 2,000 units with ordinary typing, emoji, combining marks, deletion and paste. Keep the read bounded.

## P1 / Import can replace the working model with an invalid file

**App/SettingsView.swift 142-158, InferenceService/ModelVerifier.swift 57-77 and InferenceService/InferenceServiceDelegate.swift 97-108.** The importer displays a digest but never compares it to the lock before deleting the installed model. File naming determines the destination. A subsequent cold start can fail while the UI reported success. Conversely, the worker cache uses only the path and expected digest, so a replacement at the same path can skip revalidation on reload.

**Fix and verify.** Stage privately, compare staged bytes with the allowed lock, atomically replace only on success and preserve the prior version for rollback. Verify each new load, including after idle unload. Show the specific missing or rejected model state in the menu. Test invalid, renamed and interrupted imports with a temporary model directory.

## P2 / The stream drops a completed first word

**InferenceService/GWEngine.mm 584-605, 622-641 and Core/Segmenter.swift 169-174, 209-216, 258-275.** The engine strips trailing spaces before sending a word-boundary frame. The sanitizer treats a nonfinal frame ending in a letter as incomplete and drops its final word. A probe with the intermediate suffix “ the” after “send” returned nil. In the other direction, a timeout or token cap can flush an unfinished word as final.

**Fix and verify.** Convey a stable text boundary independently of end-of-stream. Preserve the first completed word and discard incomplete tails on timeout. Test the engine-to-reducer path, including whitespace, punctuation, cut-off words and split UTF-8. Measure the first rendered result.

## P1 / The release scorecard overstates test coverage

**Scripts/bench_engine.mm 128, 146-166, 199-215, Debug/ReplayRunner.swift 146-218, GhostwriterTests/CommitterTests.swift 94-123 and Reports/release.md 15-19.** The benchmark writes zeros for wrong-field, duplicate, secure-read and stolen-key counts. It hardcodes 70 WPM and waits for generation. The Swift runner discards its pacing delay. The 1,000-attempt unit test uses CountingFakeAdapter, and the debug reliability runner inserts text directly into NSTextView. Neither exercises global shortcut capture and live AX insertion together. The 40 negative JSONL fixtures are not consumed by the test suites. The real Qwen test returns early without weights and asserts 1,500 ms despite a 500 ms title (GhostwriterTests/WorkerTests.swift 139-165).

The benchmark counts manual text in UTF-16 units but advances simulated typing by composed characters. For held-out b13, Qwen had zero accepts yet received credit for three saved keys. Recounting the 40 manual targets with Swift Character gives 567 instead of 570. Holding the recorded assisted counts fixed yields 84/567 (14.81%) for Qwen and 110/567 (19.40%) for Gemma. These are arithmetic corrections to the simulation only. Neither figure measures savings against Cotypist.

**Fix and verify.** Mark unobserved metrics unmeasured. Execute all negative cases, use a consistent counting unit and ensure no-accept replays save zero. Run the production pipeline against an isolated host with a paced clock, real event dispositions and observed read/write counters. Report missing model prerequisites as skipped. Rerun the two-composer trial and the matched Cotypist comparison after the correctness fixes.

## Review evidence and limits

- All 20 CompletionCore tests passed. Twelve additional app tests passed using a temporary SwiftPM harness with the existing source and test files. The harness excluded the two live XPC tests.
- Temporary probes reproduced stale settings, loss of the rolling context and stripped first-word frames. A policy probe accepted an unidentified field. The other findings follow from source inspection and should be verified with the event-order tests above.
- The installed bundle passed codesign verification. The staged Qwen file matched Config/model.json. Xcode test execution was blocked while resolving the package because the session denied nested sandbox setup. No live typing, permission changes, model replacement or billing changes were performed.
