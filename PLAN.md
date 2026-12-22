# Ghostwriter

**Implementation handoff for Neon** | macOS | 22 December 2026 | Revision 2

> Build a two-day prototype to answer one question first. Can a suggestion appear at the caret in the apps you use, accept exactly one word and leave ordinary typing untouched? Use fixed suggestions until that works.

You dictate about 90% of the time. For the remaining 10%, the best outcome is a quiet Mac utility that is ready when you type, stays out of dictation and costs nothing per completion. Your current shortcuts should feel familiar on day one.

## What is worth building

| Outcome | Confidence | What would prove it |
|---|---|---|
| Familiar keyboard behavior | High in standard fields | Repeated Tab walks a suggestion. The physical key above Tab finishes it. Both work normally when idle. |
| Comparable useful completions | Plausible, unproven | At least 95% of Cotypist's net keystroke savings on matched tasks, with similar speed and correction rates. |
| Better for your workflow | Possible | Faster short completions, fewer interruptions after speech, or a measured improvement in saved keys on your frequent tasks. |
| Support for every Mac app | Low | Custom editors expose different information. Publish a tested list and disable unsafe fields. |

## The investment decision

At your estimate of $8 a month, the direct saving is about **$96 a year** if you fully replace the subscription. An entirely local build can run without an API bill. Development, updates, battery use and disk space still cost something. At 20 days of work, first-year savings alone amount to $4.80 per development day.

[Cotypist's free plan](https://cotypist.app/pricing) gives full suggestions for the first 100 completed words each day, then reduces them gradually. Your usage suggests that limit could matter. Try the free level at a convenient renewal if saving money is the only goal. Build if control, privacy and the familiar shortcuts also matter.

## Recommended scope

Start with a Swift menu bar app, verified editable fields, a small independent local model and optional personal vocabulary. Budget **15-24 focused developer days** for a daily-use candidate, then two weeks of comparison. Reconsider after the first two days. Keep Cotypist available until the comparison passes.

**Neon, start on page 10.** Pages 2-9 define behavior and release targets. Pages 10-22 give the build order, commands, interface contracts, test cases and handoff checklist.

---

# What Cotypist does on this Mac

**Evidence** | Local inspection and published behavior

The installed build is **Cotypist 2026.5.3 (85)**. This MacBook Air has an M5, 16 GB of unified memory, macOS 27.3 and Xcode 27.3. The app bundle is about 43 MB. Two separate model files occupy about 6 GB combined. The selected model identifier is `gemma-4-E2B-Q4_C`. File size alone cannot establish memory use or speed.

## What the usage counters tell us

From 22 November through 21 December 2026, the local daily statistics file contains 27 dated records. The table sums those records. Missing days are unknown. No document contents, completion history text or personal instructions appear here.

| Local counter | Observation | Implication |
|---|---|---|
| Completion events | 4,878 total, 4,776 short and 102 long | 97.9% fall in the short category. Optimize time to a useful first word. |
| Completed words | 5,005 total, median 182 per recorded day | 20 of 27 recorded days exceed 100 by this measure. |
| Words above an internal length threshold | 2,948 total, 14 days over 100 | The precise quota counter is unknown. Neither count proves how much free use would be lost. |
| Completed characters | 16,557 total, 15,462 short | About 3.4 characters per event overall. Every extra acceptance key matters. |

These are application counters. They cannot establish which key was pressed, how often a prediction was rejected or how many corrected characters actually saved time. Treat the short category as a prioritization signal.

## What to match and what to investigate

- **Verified settings.** Unmodified key codes 48 and 50 accept part and all. Maximum length is set to 7. Both trailing space and trailing punctuation are off for one-word acceptance. Personalization strength is 50. Custom instructions, local writing collection and clipboard context are configured.
- **Published behavior.** [Typing tips](https://cotypist.app/help/tips) and [shortcuts](https://cotypist.app/help/shortcuts) describe live refinement, repeated Tab, dismissal and bypass. The [privacy guide](https://cotypist.app/help/privacy) describes optional screen and clipboard context. The [compatibility list](https://cotypist.app/compatibility) documents exceptions and alternate placement.
- **Still unknown.** Desktop access to Cotypist was denied. No live timing or visual inspection was possible. The model prompt, training, ranking and insertion internals are unverified. The design below is independent. It uses no Cotypist assets, prompt text, caches, database or weights.

---

# The typing contract

**Interaction design** | Keep the next action predictable

> Type “I will sen” and see a faint “d the draft tomorrow.” Tab inserts “d”. A second Tab inserts “ the”. The key above Tab now inserts “ draft tomorrow.” Nothing after the caret enters the document until accepted.

## Keys and text boundaries

| Input | While a valid suggestion is visible | Otherwise |
|---|---|---|
| Tab, code 48 | Insert the next word or the missing end of the current word. Keep any preceding separator. | Pass through immediately. |
| Key above Tab, code 50 | Insert exactly the visible remainder, including visible punctuation. Bind by physical key and allow remapping. | Type its usual character. |
| Escape | Dismiss and pause this field until the next deliberate edit after a short cooldown. | Pass through. |
| Option + Tab | Dismiss and deliver one ordinary Tab where supported. | Preserve native shortcut. |
| Typing, deletion or navigation | Consume a matching typed prefix visually. On divergence, clear and recompute. Never eat the typed character. | No interference. |

Start with a seven-word display cap to match the observed setting, then verify its unit in the live comparison. Preserve leading spaces exactly once. Leave trailing space and punctuation out of a one-word commit. Discard a leftover punctuation-only hint. For “draft, then”, the second Tab may insert “, then” only if that exact text remains visible.

## Details that make this usable

- Freeze the displayed words while accepting them. Continue decoding only beyond a stable boundary. When the whole-suggestion key is pressed, discard any undisplayed tail. Ignore held-key repeats for consumed shortcuts.
- Treat contractions and internal hyphens as one word. Use Unicode word boundaries with explicit policy for apostrophes, emoji clusters and combining marks. Never split a grapheme or convert a UTF-16 offset directly into a Swift character index.
- Start at the end of a field with a collapsed selection. Defer mid-line editing, autocorrection, alternatives and synonyms. Leave Shift + grave, Shift + Tab and other modified shortcuts alone except the configured bypass.
- Hide on paste, selection, focus change, dictation bursts, scrolling or composition. Resume after a stable caret and a deliberate typed edit. Always expose pause and per-app disable from the menu bar.


---

# From a keystroke to an edit

**macOS implementation** | Swift, AppKit and a separate inference worker

Use a signed, user-launched menu bar app with a stable bundle ID. Keep the interface on the main actor, slow accessibility calls on a bounded serial queue and inference in an XPC service. Allow one active request and at most one replacement. Every focus or edit change advances a revision number.

## 1. Detect the right field

Use workspace activation and AXObserver focus, selection and value notifications. Reattach when windows or processes change. Probe capabilities via Apple's [Accessibility attributes](https://developer.apple.com/documentation/applicationservices/1458783-axuielementcopyattributenames) and [range queries](https://developer.apple.com/documentation/applicationservices/1461203-axuielementcopyparameterizedattr). Apply the safety checks on page 6 before requesting text. Limit retries on unresponsive apps.

Read the caret range, text length, at most 512 preceding UTF-16 units and caret bounds. Trim invalid boundaries. Prefer AXStringForRange. Skip unbounded documents when range reads fail. Track process, window, AX element, selection, revision, input source and a transient context fingerprint. Never use that fingerprint across fields.

## 2. Show a stable preview

Try AXBoundsForRange with a zero-length selection. A neighboring glyph is usable only when its trailing edge is unambiguous. Convert screen coordinates per display. Draw a transparent, mouse-ignoring, nonactivating NSPanel at the caret, clipped to available space. Match font metrics when available. Test zoom, dark mode, scaled displays and Spaces.

When placement is imprecise, use a compact panel beside a verified field. If even that anchor is uncertain, hide. A move, scroll, resize or lost focus invalidates the old panel before calculating another position.

## 3. Accept once and verify

Use a [session event tap](https://developer.apple.com/documentation/coregraphics/cgevent) on its own run loop. Its callback checks only a freshness-limited snapshot, key, flags and generation. No AX calls, inference or waiting. Pass through on uncertainty. Reserve one visible completion atomically, pair consumed key-down and key-up, then recheck focus, safety, revision and prefix immediately before writing. Drop stale work. Never replay into a different field.

Probe AXSelectedText for actual writability. The SDK marks it read-only, so expect to need a tested alternative. Evaluate tagged Unicode keyboard events in simple verified fields only. Ignore self-generated events. Require an exact text and range echo before exposing the next word. On mismatch, stop without retrying. Cross-app edits cannot be atomic. Disable any adapter that fails rapid focus-switch or Undo tests.

---

# Choosing the prediction engine

**Model strategy** | Optimize the first useful word

> Run a direct contest between a small, fast base model and a model from the family selected in Cotypist. A matching family name gives us a useful starting point. Only measured typing results can establish parity.

## Candidates on the M5

| Candidate | Reason to test | Decision rule |
|---|---|---|
| [Qwen3 0.6B Base](https://huggingface.co/Qwen/Qwen3-0.6B-Base) | Small baseline for raw continuation. Start with a pinned 4-bit conversion. | Keep if it passes quality and latency. Measure multilingual output separately. |
| [Gemma 4 E2B](https://huggingface.co/google/gemma-4-E2B) | Independent pretrained weights, closest family match. Quantize separately and verify tokenizer support. | Prefer if extra useful words justify its memory, energy and delay. |
| Apple Foundation Models | No extra model installer if usable. Test in a signed app. | Availability returned “available”, but both streaming and ordinary synthetic requests failed with ModelManager error 1008 here. Cause unknown. |
| Personal phrase lookup | Fast, predictable fallback for approved names and repeated expressions. | Start with manual entries. Require a strong prefix and no cross-app leakage. |

The installed llama.cpp tools include llama-bench and llama-completion. Use [llama.cpp](https://github.com/ggml-org/llama.cpp/blob/master/examples/simple/simple.cpp) on synthetic fixtures first. Pin a tested revision, source, license, digest, quantization and tokenizer. Verify the conversion against reference outputs. Embed the runtime in the local worker for real typing. No listening port is needed in daily use.

## Per-edit algorithm

1. After a 25-45 ms adaptive pause, look for a matching visible tail or approved phrase. In parallel, prepare a short left context. Skip trivial fields and low-value one-character hints unless finishing an already visible word.
2. Feed a base model plain text. For an unfinished word, regenerate from its preceding boundary and keep only a continuation matching the exact typed prefix. Strip only the overlap. Test constrained prefix decoding if too many good candidates are lost.
3. Reuse cached tokens up to the true common token prefix. Re-tokenize the edited tail. Cancel superseded decoding. Start greedy with a 24-token ceiling, stopping at a newline, sentence end or seven words. Drop incomplete tails, repeated context, assistant replies, invented links and control characters.
4. Show the first complete word once its boundary and confidence are clear. Tune confidence on the tuning split using prefix match, token scores, length and immediate reversals. Prefer silence when uncertain. Discard late revisions even if cancellation failed.

---

# Privacy, speech and running cost

**Operating rules** | The core path works offline

## Minimize what reaches the model

- Ask for Accessibility with a test field and explain why. Check event tap creation and event posting separately. Request Input Monitoring only if the chosen implementation needs it on this macOS version. On denial, revocation, sleep or disabled tap, hide and pass keys through. Revalidate on resume.
- Check application identity, field role, secure subrole, editable state and secure input before reading text. Exclude password managers, login and payment flows, private browsing, terminals, code panes and unknown surfaces by default. If the adapter cannot distinguish sensitive contexts, restrict it to explicitly verified safe surfaces or keep it disabled.
- Avoid screen capture, clipboard reads, clipboard writes and background key histories. A normal field can still contain a secret. Suppress suspicious content such as tokens and one-time codes locally before inference. Treat this filter as imperfect. Provide a global pause shortcut.
- Keep only bounded transient context and clear it, cached tokens and suggestions on focus changes, lock or pause. Exclude content from logs, crash annotations and metrics. Make aggregate timing and acceptance counters resettable. Test with synthetic secrets and network disabled.

## Fit a voice-first workflow

Treat large multi-character edits without corresponding typing as possible dictation or paste. Invalidate the hint immediately. Wait for the insertion to settle and for the first intentional typed character before resuming. Test Wispr Flow, native dictation and slow IME composition separately. Never take Tab during candidate selection. Disable the input source if composition state cannot be established.

Begin with no passive learning. Add a local, editable phrase list scoped by app. Later, offer opt-in counts for explicitly approved phrases, expiry and one-click deletion. Keep learned content out of other apps. Only add more context if blind comparisons show a gain.

## Existing subscriptions

[ChatGPT and API billing](https://help.openai.com/en/articles/9039756-managing-billing-for-chatgpt-and-the-api-platform) are separate. [Claude API billing](https://support.claude.com/en/articles/9876003-why-is-claude-api-usage-billed-separately-from-my-paid-claude-plan) is separate too, though some plans include credits. [Gemini API tiers](https://ai.google.dev/gemini-api/docs/billing) depend on the project. No account entitlements were checked.

Use existing chat tools for synthetic evaluation ideas if useful. Leave remote inference out of continuous typing. A future explicit “finish this thought” command could preview the exact outbound text, require a configured provider, enforce a spending limit and never send automatically. The physical full-accept key remains local.


---

# Where it has to work

**Compatibility** | Validate each individual field

Seven recent Cotypist overlay records include Levity on six days, Muse on five, Chrome and Gemini on four each, and Claude, ChatGPT and VS Code on three each. These are appearances in daily records. They do not measure usage share, successful insertions or priority. Start here and adjust using actual manual typing sessions.

| Test surface | What to investigate | Fallback or exclusion |
|---|---|---|
| Local AppKit test window and TextEdit | Plain and rich text, Undo, line wrapping, empty final line, font changes | Reference fixtures for deterministic regressions. |
| Levity and Muse | Actual composer focus, range reads, overlay location, multiline and app shortcuts | If pilot access is unavailable, record as untested and gate release on a live check. |
| Chrome and Safari | Local textarea, contenteditable, embedded frames, zoom, navigation, private and credential fields | If AX is insufficient, evaluate a site-limited extension with native messaging. Keep unknown contexts off. |
| Gemini, Claude and ChatGPT | Draft-only composer, autoformatting, streaming UI changes, conversation switch, Tab binding | Enable each tested field separately. Never press Send or Return to commit. |
| VS Code and terminal apps | Prompt pane versus editor, snippets, Tab navigation, shell completion | Disable by default. Consider opt-in chat panes only after reliable role detection. |

## First two days

**Day 1.** In a disposable draft, use Cotypist alone. Run common English phrases, partial words, repeated Tab, full accept, matching and conflicting typing, Escape, punctuation, focus switches and a dictated paragraph. Check what “7” means, including wrapping. Record observed text transitions and timing on synthetic material only. Quit or pause the reference before testing Ghostwriter.

**Day 2.** With a fixed suggestion, log only capability flags and timings for each accessible test field. Run 50 cycles per field in the reference editor and two frequent composers. Repeat ten times each for partial, full, cancel, focus change and idle Tab. Include a forced focus change between key-down and commit. Verify the caret, one-step Undo, preserved clipboard and normal Tab with no suggestion.

> Continue if two real, frequent surfaces can read, position and commit safely. If only browser fields work, estimate a narrow browser extension before investing in model tuning. If an important app cannot be tested, leave its status open.

---

# How to judge the replacement

**Evaluation** | Proposed release thresholds

## Use the same work on each side

Create 120 synthetic or explicitly volunteered examples. Include 40 natural messages, 30 AI prompts, 20 edits after dictation, 15 partial names or contractions and 15 Bengali, transliterated or mixed-language cases. Test mixed-language typing independently from the assistant's English response preference. Add 40 separate negative tests for secure fields, shortcuts, focus changes and composition.

Split by whole task into 80 tuning and 40 held-out examples. Keep related phrases in the same split. Replay identical prefixes for local engines. For Cotypist, manually type the matched tasks in the same app with only one assistant enabled at a time. Use 30 and 70 words per minute, a cold start and a warm run. Count failures and missing suggestions. Record short synthetic runs at a known frame rate if permission is available.

| Measure | Proposed release threshold |
|---|---|
| Useful speed | Warm last keystroke to first complete visible word at most 120 ms median and 250 ms p95. Report cold starts separately. Compare the same fields with Cotypist. |
| Budget for 120 ms | Start with 35 ms pause, 15 ms context read, 55 ms inference and 15 ms drawing. Measure end to end. Avoid waiting for the full phrase. |
| Net typing saved | At least 95% of reference net savings summed over all matched tasks if reference savings are positive. Report by app and language. |
| Reliability | At least 99.5% exact insertions in 1,000 scripted attempts. Zero wrong-field edits, duplicated text, secure-field reads or stolen idle shortcuts. Any such event blocks release. |
| Resource cost | Target under 4 GB combined active memory and under 1% idle CPU. Compare power use over matched 30-minute runs. Unload on memory pressure and test a five-minute idle timeout. |

## Compare the full experience

Measure saved keys as the unaided keystrokes for the same final text minus all assisted keystrokes including acceptance, dismissal, deletion and repair. Keep dictation identical and exclude spoken characters. Track offers, accepted words, timeouts, immediate undos and accidental Tab separately. Never infer savings from acceptance rate alone.

Alternate tools across comparable work blocks for two weeks. Require at least 100 accepts per tool and coverage of the main apps. Extend if sparse. Claim an improvement only after a repeatable 10% gain in net savings or lower delay at similar savings with no extra corrections. Report ties and uncertainty honestly.

---

# Build sequence and stop rules

**Delivery** | One developer, one Mac, no distribution work assumed

Estimates are planning ranges. Each stage produces something testable. Stop early if the next investment cannot fix the main failure.

| Stage | Effort | Deliverable and exit condition |
|---|---|---|
| 0. Feasibility | 2 days | Reference observations, field capability matrix, fixed preview and commit. Pass the two-composer test on page 7. |
| 1. Reliable editing | 3-5 days | Signed menu bar utility, permission checks, safe event handling, overlay, cancellation, Unicode boundaries, Undo and failure tests. |
| 2. Model selection | 3-5 days | Reproducible local evaluation, streaming worker, prefix reuse and memory limits. Select on tuning results. Reserve held-out cases for the final comparison. |
| 3. Daily workflows | 4-7 days | Tune priority app adapters, speech handoff, shortcuts, language checks, pause controls and optional vocabulary. Document disabled fields. |
| 4. Stabilization | 3-5 days | Soak tests, energy report, fault injection, clean upgrade and rollback. Start the two-week comparison only after safety tests pass. |

## Suggested repository layout

- **GhostwriterApp** owns onboarding, settings, status, pause and launch at login. **MacIntegration** owns focus, range access, geometry, shortcut interception and verified insertion.
- **CompletionCore** is a pure Swift package for segmentation, state transitions, scoring and deterministic replay. **InferenceService** owns the runtime, model manifest, cache and cancellation. The worker receives opaque request IDs, bounded text and numeric limits.
- **Fixtures and Benchmarks** contain synthetic documents, replay events, timing reports and a compatibility matrix indexed by app version and field. Keep personal material and downloaded models outside Git.

## If the first design falls short

If hints arrive late, shrink context, reuse more of the prefix or choose the smaller model. If the first word is poor, compare raw continuation with a tightly constrained instruction model and opt-in vocabulary. If an app drops edits, turn off its adapter until reproduced. If power cost dominates, unload sooner or offer manual activation.

> Keep the incumbent available but paused during Ghostwriter tests. Disable Ghostwriter and resume Cotypist immediately on safety failures. Consider replacing the paid plan only after the comparison meets the agreed thresholds in everyday use. No billing changes are part of this plan.

---

# Neon’s execution order

**01 / Start here** | Run from the repository root in macOS zsh

The repository started with planning documents only. You are building the app, tests, fixture runner and scripts described below. Commands are staged recipes. Create each target or file in its numbered step before running dependent commands. No app build, permission grant, model benchmark or live parity test has been completed.

## Check the host

```zsh
cd "$HOME/projects/apps/Ghostwriter"
git status --short
uname -m
sw_vers -productVersion
xcode-select -p
xcodebuild -version
xcrun --sdk macosx --show-sdk-version
swift --version
command -v git python3 brew llama-bench llama-completion
df -h .
```

On another machine, use its checkout path. The first milestone needs only Xcode and Git. Python 3.11+, CMake and the llama tools enter at M1. The reference machine reports arm64, macOS and SDK 27.3, Xcode 27.3 and Swift 6.4.4. Use full Xcode with an installed macOS SDK. Run Xcode once to finish component setup. Use Swift 6 mode, macOS 14.4 deployment target and arm64. Verify on the target Mac before claiming broader support.

## Create the skeleton once

```zsh
mkdir -p Packages/CompletionCore Fixtures Reports Scripts Config
mkdir -p .local/{build,models,results,src}
( cd Packages/CompletionCore && swift package init --type library \
    --name CompletionCore --enable-swift-testing )
swift test --package-path Packages/CompletionCore
```

Merge `.local/`, `.build/`, `DerivedData/`, `xcuserdata/`, `*.gguf`, `.DS_Store` and `*.xcresult` into the root .gitignore. Keep the shared Xcode scheme, project, Swift package, model lock, synthetic fixtures, sanitized summaries and scripts in version control. Preserve existing files. On a resumed checkout, skip package initialization.

## Milestones and dependencies

- **M0, pages 11-14.** Build the signed app and fixed suggestion first. Run the page 7 trial. A model cannot compensate for unsafe insertion.
- **M1, pages 15-18.** Prove XPC with a fake stream, then add separately verified weights and the embedded runtime. Run only synthetic prompts until privacy checks pass.
- **M2, pages 19-22.** Add settings, run regression and performance suites, then deliver the signed candidate and evidence. Keep unsupported fields disabled.

---

# Create the macOS project

**02 / Build graph** | Stock Xcode templates and one local Swift package

1. In Xcode choose File > New > Project > macOS > App. Name it Ghostwriter, organization identifier `local.keraliss`, Swift, SwiftUI, no persistence, include unit tests. Save inside the checkout without creating another Git repository. Put the project at `Ghostwriter/Ghostwriter.xcodeproj`.
2. Set the app bundle ID to `local.keraliss.Ghostwriter`, product name Ghostwriter and generated Info.plist key `LSUIElement` to YES. Enable Hardened Runtime. For this personal Accessibility utility use a non-sandboxed main target. Keep permissions explicit. No network, microphone or screen capture feature is needed.
3. Under Signing & Capabilities choose an available local development team and automatic signing. Keep the same identity and install path across interactive trials. If no identity is available, run isolated tests and mark signed permission tests pending. Never check in certificates or account credentials.
4. Add Packages/CompletionCore as a local package dependency. Link its library product to the app and tests. Keep AppKit files in `Ghostwriter/Ghostwriter/MacIntegration/` in the app target. Add the XPC target on page 15. Use the shared Ghostwriter scheme and include GhostwriterTests in Test.
5. Use a SwiftUI App with NSApplicationDelegateAdaptor, Settings and MenuBarExtra. Expose status, Open Test Window, Pause, Settings and Quit. Create a separate debug-only NSWindow with NSTextView, a second text field, NSSecureTextField and an Undo manager. Never enable a test bypass for secure fields.

## Build and test after each change

Save as `Scripts/build.zsh`. Invoke with `zsh Scripts/build.zsh` from the checkout. Use `zsh Scripts/build.zsh Release build` for the final build.

```zsh
set -euo pipefail
swift test --package-path Packages/CompletionCore
xcodebuild -project Ghostwriter/Ghostwriter.xcodeproj \
  -scheme Ghostwriter -configuration "${1:-Debug}" \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$PWD/.local/build/dd" "${2:-test}"
```

Run `zsh Scripts/build.zsh Debug build` first. Verify the Debug product under `.local/build/dd/Build/Products/Debug/`. Check that Quit removes the panel and tap. A missing scheme means the scheme was not shared or the project path differs. Inspect `xcodebuild -list -project Ghostwriter/Ghostwriter.xcodeproj`.

---

# Implement the completion core

**03 / Pure Swift** | Place these files in Packages/CompletionCore/Sources/CompletionCore

## Define the types before the UI

```swift
public struct Ticket: Sendable, Equatable {
    public let field: UInt64
    public let revision: UInt64
    public let request: UInt64
}
public enum Action: Sendable { case word, all, dismiss, bypass }
public struct Offer: Sendable, Equatable {
    public let ticket: Ticket
    public let visible: String
    public let frame: UInt64
}
```

In Types.swift add public initializers. Increment field on focus change, revision on edits and request on inference. Increment frame after each painted preview. Keep AX objects in the adapter. In Provider.swift expose `stream(prefix:ticket:)` returning AsyncThrowingStream of cumulative candidate strings and `cancel(ticket:)`. Start with a fake provider returning “d the draft tomorrow.” for an exact “I will sen” suffix. Inject time and provider in tests.

## Write Reducer.swift as a state machine

| State and event | Required transition |
|---|---|
| Disabled or paused | Disarm, hide, cancel and purge. Resume into idle only after permission and safety checks. |
| Idle + eligible edit | Invalidate previous ticket, debounce for 35 ms, read a fresh snapshot and request one stream. |
| Predicting + candidate | Validate ticket, boundary and bounds. Paint a stable prefix. Arm only the painted frame. Ignore old frames. |
| Visible + matching edit | Disarm on key-down. Confirm the actual AX delta, trim that exact prefix and republish a new ticket. Divergence restarts prediction. |
| Visible + acceptance | Reserve the current frame once. Freeze, cancel decoding, enter committing. Revalidate and execute page 14. |
| Any + invalidation | Hide and cancel. Retire the ticket. Never show an old result after a focus switch, failure or pause. |

## Implement Segmenter.swift

Return a range in the original string. Consume separators through the next word, stopping before trailing separators. Walk Swift Character clusters. Join a hyphen or apostrophe only between word characters. Reject control characters. Count a visible emoji cluster as one unit. Keep original whitespace. Return nil if no word exists. Use page 20 cases as tests before connecting real input.

---

# Observe focus and draw text

**04 / MacIntegration** | Implement one adapter for each verified editor type

## PermissionController.swift and FocusObserver.swift

1. Check AXIsProcessTrusted at startup. On explicit Enable use AXIsProcessTrustedWithOptions with the prompt flag. Direct the owner to System Settings > Privacy & Security > Accessibility. Recheck on activation. Use CGPreflightListenEventAccess and CGPreflightPostEventAccess where applicable. Show which operation failed. A denied check leaves the menu functional and acceptance off.
2. Subscribe to NSWorkspace frontmost-app changes, sleep, wake and session changes. For each eligible PID create AXObserver, install its run loop source and observe focused window and focused UI element changes. Observe value and selected-text changes on the new element. Remove old registrations on detach. Use a dedicated AX thread with a running CFRunLoop. Confine AX references to that thread.
3. Set a short [AX messaging timeout](https://developer.apple.com/documentation/applicationservices/1459345-axuielementsetmessagingtimeout) on queried elements. Start at 25 ms per call with a 60 ms total deadline. When notifications are missing, schedule one coalesced read after a typing signal. Never poll the entire desktop. Skip on timeout, unsupported attributes or changing focus.

## FieldReader.swift

Run safety checks in order. Check the allowlist, app version, window and editor identity, secure input, role and subrole, editability, input source, composition state, then collapsed selection at the field end. Accept only a verified plain editor. A bundle ID alone never authorizes a read. Use IsSecureEventInputEnabled where supported. Deny ambiguous forms and complex input sources until verified.

Read AXNumberOfCharacters and AXSelectedTextRange. Request AXStringForRange over the last min(512, caret) UTF-16 units. On a split scalar or malformed range, shrink inward or skip. Use NSRange and Range(_:in:) against the matching string with the local offset subtracted. Re-read selection and identity after capture. Never request AXValue for a whole document as a fallback.

Use direct NSTextView APIs for the Debug fixture and check hasMarkedText(). For third-party editors, enable only tested direct-input keyboard layouts. Observe input-source changes. A source switch, dead key or unresolved marked-text state disarms Tab until the adapter can establish a committed edit.

## PreviewPanel.swift

Create a borderless nonactivating NSPanel with ignoresMouseEvents, no shadow and no key-window eligibility. For global AX coordinates, flip Y using the primary display top minus AX rect maxY. Retain global X and negative origins. Intersect with the correct NSScreen visibleFrame. Measure using Core Text. Render only complete fitting words. If clipped, acceptance uses exactly what fits. Hide immediately on uncertainty. Verify the host stays key and the panel never changes selection.


---

# Handle shortcuts and commit safely

**05 / First working slice** | Keep models out of this step

## ShortcutTap.swift

Create a CGEvent session tap on a separate run loop with defaultTap, listening for key-down and key-up. Watch pointer and scroll changes only to invalidate. Inactive means pass through. Use an immutable, expiring reservation record protected by a try-lock. The callback must never wait for AX, UI, disk or XPC. Record no typed key sequences.

1. Pass tagged self-events untouched. On tap timeout or user disable, clear reservations, hide and suspend. Recheck trust before one recovery attempt. On repeated failure show a paused status.
2. Check non-repeat key-down, key code, exact relevant modifiers, current epoch and visible frame. Start with a 500 ms validity window. Renew only after revalidation while visible. Hide on expiry. A failed try-lock passes through and invalidates pending work.
3. Atomically reserve one frame and enqueue its action. Suppress only that down, its repeats and paired up. A second distinct Tab during commit must never act on an unverified tail. Pass it through and invalidate pending state. Test fast taps. For Option + Tab clear Option on a tested down/up pair, otherwise leave native behavior and disable the bypass.
4. Escape cancels and suppresses new offers in this field for 750 ms, then waits for a deliberate edit. Propagate unrecognized keys. Disarm before an ordinary key reaches the editor.

## Committer.swift

Immediately re-read focus, PID, window, AX identity, security state, caret and bounded prefix. Compare to the reserved frame. If anything differs, drop the reservation. Do not repost an already consumed shortcut into an uncertain target. Count this as a failed action.

Choose one proven method per adapter before accepting. Test AXUIElementIsAttributeSettable for AXSelectedText at a collapsed caret. Otherwise test a PID-directed [Unicode key event](https://developer.apple.com/documentation/coregraphics/cgevent) pair marked with eventSourceUserData. Keep the entire insertion within the tested payload limit. Never fall back to a second method after a write. Never overwrite AXValue, use paste or send Return.

Wait up to 150 ms for an exact suffix, caret advance by inserted UTF-16 count and unchanged focus. Ignore intermediate notifications while committing. On success, paint only the verified remainder under a fresh ticket. On failure hide, suspend that adapter and offer manual recovery. Never issue automatic Undo.

> Exit M0 only after the fixed example, both shortcuts, Undo, native Tab and the two-composer trial pass. Record denied or unavailable surfaces explicitly.

---

# Isolate inference behind XPC

**06 / Runtime boundary** | Test both sides before adding llama.cpp

## Create and embed the service

In the Xcode project choose File > New > Target > macOS > XPC Service, Swift. Name it InferenceService. Set bundle ID `local.keraliss.Ghostwriter.InferenceService`. Match deployment target, architecture and signing team. Add a target dependency and one Copy Files phase with destination XPC Services if the template did not add it. Verify exactly one copy under Contents/XPCServices. Keep default library validation and disable App Sandbox for this personal service if using the shared file path below. XPC isolates crashes. This configuration does not enforce a security sandbox.

Keep the service protocol in a shared group outside the app-only folder. In Debug only, allow a model ID of qwen or gemma on start. Reject all other IDs.

## Shared/InferenceProtocol.swift

Compile the same file in both targets. Use Foundation and stable Objective-C protocols. Use NSData carrying bounded JSON via Codable. Send a single reply for completion or error. Deliver intermediate frames via the reverse connection.

```swift
import Foundation
@objc(GWWorker) protocol GWWorker {
    func start(_ payload: NSData, reply: @escaping (Int) -> Void)
    func cancel(_ id: Int64)
    func reset(_ reply: @escaping () -> Void)
}
@objc(GWFrames) protocol GWFrames {
    func show(_ payload: NSData)
}
```

Request fields are version 1, positive Int64 id, prefix, maxTokens and maxWords. Frame fields are version, id, sequence and cumulative suffix. Cap envelopes at 8 KiB, prefix at 512 UTF-16 units, output at 24 tokens and seven words. Reject invalid ranges, versions and unknown IDs. Reply codes are 0 done, 1 cancelled, 2 unavailable, 3 invalid and 4 runtime failure. No host identifiers, paths or AX objects cross the connection.

## Wire the two endpoints

Use [NSXPCConnection(serviceName:)](https://developer.apple.com/documentation/foundation/nsxpcconnection) in the app with worker as remote and frames as exported. In the service use NSXPCListener.service(), a retained delegate and reversed interfaces. Set exported objects and handlers before resume. Route callbacks to the main actor. Keep one serial decoder and one replaceable queued request. Cancellation sets a flag outside that queue.

Send two fake frames and cancel between them. Reject late, reordered or shortened frames. On disconnect hide and invalidate. Reset must cancel, drain and clear caches before reuse. Retry once on the next eligible edit. After two failures require explicit resume.

---

# Acquire and verify model files

**07 / Development only** | Do this on a network-enabled build machine

Use independent community Q4_K_M conversions of the two base models. Inspect the [Qwen file](https://huggingface.co/ss-lab/Qwen3-0.6B-Base-GGUF/blob/main/Qwen3-0.6B-Base-Q4_K_M.gguf), [Gemma conversion](https://huggingface.co/Jessylg27/gemma-4-E2B-GGUF?local-app=llama.cpp) and upstream cards on page 5. Confirm source, permitted use, model type and tokenizer before accepting either. A checksum checks file integrity only. Do not execute repository code. If metadata or provenance fails, stop that candidate and record why.

## Save as Scripts/fetch_models.py

Run `python3 Scripts/fetch_models.py` at the root. First run resolves a revision and digest using [Hub metadata](https://huggingface.co/docs/huggingface_hub/en/package_reference/hf_api). Review and commit the lock for subsequent runs. The script uses only Python 3.11+ standard libraries. Download each weight once.

```python
import hashlib, json, pathlib, shutil, urllib.request as net
P = pathlib.Path
root = "https://huggingface.co"
for key, repo, base in [
    ("qwen", "ss-lab/Qwen3-0.6B-Base-GGUF", "Qwen3-0.6B-Base"),
    ("gemma", "Jessylg27/gemma-4-E2B-GGUF", "gemma-4-E2B")]:
    lock = P(f"Config/{key}.lock.json")
    name = base + "-Q4_K_M.gguf"
    if lock.exists():
        spec = json.loads(lock.read_text())
    else:
        url = f"{root}/api/models/{repo}?blobs=true"
        with net.urlopen(url, timeout=60) as r:
            info = json.load(r)
        item = next(x for x in info["siblings"] if x["rfilename"] == name)
        spec = dict(repo=repo, file=name, revision=info["sha"],
                    sha256=item["lfs"]["sha256"])
    if (spec["repo"], spec["file"]) != (repo, name):
        raise ValueError("unexpected model source")
    dest = P(f".local/models/{key}.gguf")
    tmp = dest if dest.exists() else dest.with_suffix(".part")
    if tmp != dest:
        url = f"{root}/{repo}/resolve/{spec['revision']}/{name}"
        with net.urlopen(url, timeout=180) as r, tmp.open("wb") as f:
            shutil.copyfileobj(r, f)
    with tmp.open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != spec["sha256"]:
            raise ValueError(f"unverified file {tmp}")
    if tmp != dest:
        tmp.replace(dest)
    if not lock.exists():
        lock.write_text(json.dumps(spec, indent=2, sort_keys=True) + "\n")
```

---

# Build the pinned Metal runtime

**08 / Native dependency** | Keep Homebrew dynamic libraries out of the release

Install CMake on the build machine if missing with `brew install cmake`. Use the installed llama.cpp v0.7.0 source revision below as the baseline. If unavailable, record a reviewed release and pin its full commit before changing the build. Follow the [build guide](https://github.com/ggml-org/llama.cpp/blob/master/docs/build.md). Save as `Scripts/runtime.zsh`. Run `zsh Scripts/runtime.zsh` from the root.

```zsh
set -euo pipefail
src="$PWD/.local/src/llama.cpp"
out="$PWD/.local/build/llama"
rev=620d2225cc436ab0b001e3200e590e3b286ef9ab
if [[ ! -d "$src/.git" ]]; then
  git clone --branch v0.7.0 --depth 1 \
    https://github.com/ggml-org/llama.cpp.git "$src"
fi
[[ "$(git -C "$src" rev-parse HEAD)" == "$rev" ]] || exit 1
[[ -z "$(git -C "$src" status --porcelain)" ]] || exit 1
cmake -S "$src" -B "$out" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.4 \
  -DBUILD_SHARED_LIBS=OFF -DGGML_BACKEND_DL=OFF -DGGML_NATIVE=OFF \
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_BLAS=ON \
  -DGGML_OPENMP=OFF -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=OFF
cmake --build "$out" --target llama --parallel 4
libs=("$out"/**/libllama.a "$out"/**/libggml*.a)
printf '%s\n' "${libs[@]}"
xcrun libtool -static -o "$out/libGWInference.a" "${libs[@]}"
xcrun lipo -info "$out/libGWInference.a"
```

## Link only the service

Set `GW_ROOT = $(SRCROOT)/..` in service build settings. Add $(GW_ROOT)/.local/src/llama.cpp/include and its sibling ggml/include to Header Search Paths. Add $(GW_ROOT)/.local/build/llama to Library Search Paths. Append `$(inherited) -lGWInference -lc++ -ObjC` to Other Linker Flags. Link Foundation, Accelerate, Metal and MetalKit. Set C++17. Check for one arm64 archive including ggml base, CPU, BLAS and Metal. Resolve missing symbols against the pinned build graph. Never silence linker errors or disable library validation.

## Verify the dependency

Inspect the CMake summary for Metal support. Check the archive before adding the wrapper. An empty result means the runtime build needs investigation before writing Swift bindings.

```zsh
xcrun nm -gU "$out/libGWInference.a" | grep -E \
  '_(llama_decode|llama_model_load_from_file|ggml_backend_metal_init)$'
```


---

# Decode, truncate and cancel

**09 / InferenceService** | Use the C API from a narrow Objective-C++ wrapper

## Smoke-test the weights

Use Homebrew llama.cpp v0.7.0 for these synthetic checks. Verify its version against the pin. If missing, build the two tools from the same checkout in a separate CMake directory with common and tools enabled. Record any version mismatch and rerun end-to-end measurements on the embedded build.

```zsh
set -euo pipefail
llama-bench --version
for id in qwen gemma; do
  model=".local/models/$id.gguf"
  llama-bench -m "$model" -p 128 -n 24 -r 5 -ngl 99 -o json \
    > ".local/results/$id-bench.json"
  llama-completion -m "$model" --no-conversation --no-display-prompt \
    -c 1024 -n 24 --temp 0 -ngl 99 -p "Please let me know if you"
done
```

Before replay, repeat the page 22 staging commands through the model move for each candidate. Bundle both reviewed locks in Debug only. Add a Debug model selector that resets the worker before switching between the two verified IDs. Release accepts only the bundled winner.

## Implement GWEngine.h and GWEngine.mm

Expose load, generate, cancel, reset and unload to Swift through the service bridging header. Use an atomic cancellation flag per job. Confine context and sampler mutation to one serial queue. Follow the [minimal inference example](https://github.com/ggml-org/llama.cpp/blob/master/examples/simple/simple.cpp) and the pinned include/llama.h signatures.

1. Call llama_backend_init once. Load one verified GGUF with llama_model_load_from_file, GPU layers 99. Set n_ctx 1024, n_batch 512 and one sequence with llama_init_from_model. Check every return. Warm with a synthetic prefix, then clear it.
2. Use llama_model_get_vocab and llama_tokenize with model special-token policy enabled and parsing of special strings disabled. Retain at most 512 prompt tokens. Trim at a word boundary and re-tokenize. Feed batches via llama_batch_get_one and llama_decode. Start with no reuse.
3. Sample greedily, check llama_vocab_is_eog, decode bytes with llama_token_to_piece and buffer incomplete UTF-8. Never publish partial words. Re-feed each new token. Stop at page 5 limits, cancellation, or a 500 ms deadline. On timeout return only complete visible words.
4. After cold correctness, compare token IDs, remove stale suffix via llama_memory_seq_rm and re-evaluate at least the last prompt token for logits. If removal fails, clear memory and rebuild. Purge on field changes. Free sampler, context and model on unload. Log only timings and numeric status.

---

# Finish the daily workflow

**10 / Preferences and adapters** | Ship conservative defaults

## Implement SettingsStore.swift

Use versioned UserDefaults for toggles, allowlist, mappings and model ID. Default to paused until onboarding, no launch at login, no learning and no per-app overrides. Allow one-word and full acceptance to be remapped separately. Reject duplicates and reserved system shortcuts. Support Restore Defaults, Pause Until Resumed, Disable in This App, Clear Statistics and Forget Vocabulary. Use [SMAppService.mainApp](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp) only after explicit opt-in. Show registration errors.

Use Application Support/Ghostwriter under the current user. Place approved phrases in a separate owner-only file with atomic writes. Match at least three typed characters, exact case and an unambiguous app-scoped prefix. Rank a unique manual match first. Never merge generated text into this list automatically. Deletion clears the in-memory index and persisted entries.

## Validate one adapter at a time

| Starting point | Validation sequence |
|---|---|
| TextEdit and Debug fixtures | Establish the baseline with plain text, rich text and a second field. Confirm no double preview with system inline predictions. Never change system settings silently. |
| Levity and Muse | Verify dev.levity.desktop and com.meta.endo at runtime. Identify the composer by role, ancestry and stable identifier. Reject search, settings and unrelated windows. |
| Chrome and Safari | Start with an offline form. Check textarea, editable div, password, disabled input, iframe and navigation. Leave browser-wide support off when safe origin and private status are unknown. |
| Gemini, Claude and ChatGPT | Check com.google.GeminiMacOS, com.anthropic.claudefordesktop and com.openai.codex against installed metadata. Verify draft-only input, changing chats and streaming responses. |

## Distinguish typing from dictation

Correlate an eligible non-command key event with a single new grapheme in the same field. Do not store the raw key. Treat larger or unattributed replacements as external edits. Cancel, hide and require a stable 300 ms interval plus fresh typing. Treat accepted writes separately. Test repeated dictation chunks, delayed normalization and correcting a dictated sentence. If uncertain, stay quiet.

For each adapter write one row in Reports/compatibility.csv with app version, OS, field class, eligible read, anchor type, write method, Undo, dictation, privacy result, failures and status. Mark pass, blocked or untested. Recheck after major upgrades.

---

# Make regressions reproducible

**11 / Tests** | A passing fake provider is required before real inference

## Seed the regression suite

Create `Fixtures/cases.jsonl`. Each synthetic row has id, group, split, prefix, candidate, action and expected inserted text. For a pass-through or suppression set insert to null and assert event disposition independently. Preserve literal spaces. The first example is ready to copy.

```json
{"id":"p01","group":"send","split":"tune","prefix":"I will sen",
 "candidate":"d the draft tomorrow.","action":"word","insert":"d"}
```

Join the example onto one line for JSONL. Test entire action sequences and intermediate visible tails. In this table the symbol [space] denotes one literal space.

| Starting condition | Event | Required result |
|---|---|---|
| I will sen + d the draft tomorrow. | Tab, Tab, full | Insert d, [space]the, [space]draft tomorrow. Confirm three verified commits. |
| I will + [space]send, then | Tab twice | Insert [space]send followed by ,[space]then. No duplicated space. |
| Visible “ready” | Type r, then x | Show “eady” after the verified r. Drop the old offer after x. Never insert automatically. |
| Suggestion ends with punctuation | Tab | Insert just the lexical unit. Drop a punctuation-only remainder. |
| Combining mark, emoji, apostrophe or hyphen | Tab | Preserve the complete cluster or compound. Verify UTF-16 advance. |
| Expired frame or no offer | Tab, grave, Escape | Preserve host behavior. Shift + Tab and Shift + grave also pass. |
| Old request after focus change | Late result or write | Ignore result. Assert zero writes to the new field. |

## Required test groups

Add SegmenterTests, ReducerTests and CancellationTests to the package. Use a controlled clock and a provider that deliberately sends stale callbacks. Add FieldPolicyTests, CommitterTests and WorkerTests to GhostwriterTests. A fake AX adapter must count every text read and write. Assert zero reads on denied fields.

Create 40 negative cases split evenly among sensitive contexts, composition or speech, focus races and shortcut conflicts. In Debug add a deterministic replay button that runs 1,000 eligible insertions in the isolated test editor. Run negative cases separately. Simulate AX timeout, worker crash, tap disable, lock, wake and memory pressure. Do not inject automated events into real conversations.

---

# Measure and pick the winner

**12 / Benchmark protocol** | Separate decoder throughput from perceived speed

## Build a Debug-only replay runner

1. Implement ReplayRunner.swift in the app using the production provider and the isolated AppKit window. Add a Debug menu for model, split, pace, warm or cold, and Run. Load synthetic JSONL via an open panel. Exclude fixtures and the runner from Release.
2. Extend each positive case with the target final text and a fixed manual starting point. Split the 120 examples on page 8 by group before tuning. The runner types only the missing target portion at 400 or 171 ms per character, approximating 30 or 70 WPM. Use one common schedule and five characters per word. Mark pasted or dictated prefixes as pre-existing.
3. For deterministic replay, take a visible full suffix when it exactly matches the next intended text and saves keys. Otherwise take a matching next unit if it saves keys. Otherwise type the next character. Use the same rule in the manual reference run. Track accidental accepts and corrections separately in real use.
4. Run each model on the 80 tuning items at both paces. Sweep debounce 25, 35, 45 ms and confidence thresholds of 0, 0.25 and 0.5. Score the first word by the geometric mean of the selected tokens’ softmax probabilities from raw logits, excluding a trailing boundary token. Freeze model and settings before scoring the remaining 40 items. Compare with Cotypist in the same fields. Avoid changing the split after viewing outcomes.

## Evidence format and arithmetic

Write aggregate counters only for real sessions. For synthetic runs export the following CSV header on one line to .local/results. Use ContinuousClock or monotonic signposts from edit to the first rendered complete word. Cross-check display timing with a permitted synthetic screen recording. Keep cold load times separate.

```text
case_id,engine,split,pace,warm,offered,first_ms,manual_keys,actual_keys,
accepts,repairs,exact,wrong_field,duplicate,secure_read,stolen_idle
```

Record each case and repeat with unique run IDs in separate files. Leave first_ms empty on a miss. Report coverage and misses alongside median and nearest-rank p95 of warm displayed offers. Count latency per eligible edit in a separate timing file. A case total alone cannot give per-edit latency.

Sum manual_keys minus actual_keys over all matched cases for each engine. Divide Ghostwriter’s sum by Cotypist’s only if the latter is positive. Saving 380 versus 400 keys yields 95%. Include rejections and repairs. Use Activity Monitor and Instruments to compare app plus worker CPU, memory and energy on identical 30-minute sessions. Record OS, model digest and settings in Reports/benchmark.md.

---

# Package, verify and hand over

**13 / Release** | One personal Mac, local installation

## Stage the selected model

After page 21, choose qwen or gemma. Bundle the reviewed lock as model.json in the worker resources. Load only the matching ID from the fixed directory below. Verify SHA-256 against the bundled lock before loading a new file. If absent or corrupt, disable inference and offer a local file picker. No automatic download. The example assumes Qwen won. Change id if Gemma won.

```zsh
set -euo pipefail
id=qwen
dir="$HOME/Library/Application Support/Ghostwriter/Models"
mkdir -p "$dir"
install -m 600 ".local/models/$id.gguf" "$dir/$id.gguf.new"
shasum -a 256 "$dir/$id.gguf.new"
```

Compare with the reviewed lock before promoting the file. Keep a prior version and its matching app for rollback. Use the same shell for both blocks. Stop the old worker first. For development benchmarks use the same verified staging process for both models with Debug-only locks. Never use the reference app’s files.

```zsh
mv -n "$dir/$id.gguf.new" "$dir/$id.gguf"
zsh Scripts/build.zsh
zsh Scripts/build.zsh Release build
app="$PWD/.local/build/dd/Build/Products/Release/Ghostwriter.app"
svc="$app/Contents/XPCServices/InferenceService.xpc"
test -d "$svc"
codesign --verify --strict --verbose=2 "$svc"
codesign --verify --deep --strict --verbose=2 "$app"
otool -L "$svc/Contents/MacOS/InferenceService"
```

If the destination exists, mv -n leaves it in place. Verify the installed digest and resolve version conflicts before launching. Reject Homebrew or build-directory dependencies. Copy the signed product to a stable location such as ~/Applications/Ghostwriter.app after preserving any previous build. Launch the installed copy. Test permissions, login, offline startup, idle keys, both shortcuts and rollback with Cotypist paused.

## What Neon delivers

- Source, shared scheme, build scripts, test fixtures, dependency revisions, model lock, licenses and installation instructions. Exclude private text, weights and signing material.
- Reports/compatibility.csv, Reports/benchmark.md and Reports/release.md documenting page 8 thresholds, actual results, failures, untested fields and rollback. Any safety failure blocks release. Mark unmeasured parity pending.
- To roll back, disable the login item, pause and quit Ghostwriter, verify native shortcuts and restore the prior app and matching model or resume Cotypist. Leave billing and distribution decisions to the owner.

