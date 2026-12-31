# Ghostwriter 0.3.0

Ghostwriter offers inline text completions on Apple silicon Macs running macOS 14.4 or later. A local model, Gemma 4 E2B or Qwen3 0.6B, runs in an embedded XPC service. Typing needs no API key or subscription. Practice typing is verified. Live completion in other apps still needs a manual check.

## Use it on this Mac

1. Open `/Applications/Ghostwriter.app`. The first time, the window opens on **Overview**. Closing it leaves the ghost icon in the menu bar, where you can pause or quit. Once set up, Ghostwriter starts in the menu bar without a window. Open the app again to see the window.
2. Under **Try it here**, click **Try an Example**. This needs no permission.
3. Click **Turn On**, then switch on Ghostwriter under System Settings → Privacy & Security → Accessibility. The page updates by itself.
4. Open TextEdit, type a few words at the end of a blank document and pause. Pause other completion tools such as Cotypist first, because both would handle Tab.
5. Ghostwriter works in every app you type in. To switch it off in one app, open that app and choose **Disable in This App** from the ghost in the menu bar. **Apps & Privacy** lists the apps you switched off.

Keep one copy installed. A second copy with the same bundle ID shows the first one and quits. 

Choose the model under **Settings → Local model**. Gemma saved more keystrokes in [the benchmark](Reports/archive/0.1.0-benchmark.md) but uses about 3.4 GB of memory and answers more slowly. Qwen is the light option. If a file is missing, choose **Choose File…** and select `.local/models/gemma.gguf` or `.local/models/qwen.gguf`. Ghostwriter checks it against [its lock](Config) and stores it in `~/Library/Application Support/Ghostwriter/Models/`.

| Key | With a visible suggestion |
| --- | --- |
| Tab | Insert one word with its punctuation, or accept a spelling correction. |
| Physical key above Tab | Insert all visible text, up to seven words. |
| Escape | Dismiss and suppress briefly in this field. |
| Option + key above Tab | Fix spelling and grammar in the paragraph before the cursor. Works without a suggestion too. |
| Option + Tab | Bypass the default word shortcut and pass a regular Tab to the host editor. |
| Control + key above Tab | Start Ghostwriter in the text box you are in, when suggestions do not appear by themselves. Switches the app back on if you had switched it off, and is remembered for that app. |

A correction appears below a word right after you finish it. Escape leaves that word alone from then on. The macOS spell checker finds these typos, and only in English text. Fixing a whole paragraph uses the language model built into macOS 26 and later, on this Mac. Without it, only spelling is fixed.

When idle the global listener passes keys through. You can remap acceptance keys in **Settings → Shortcuts**. If suggestions are distracting, increase the delay or confidence threshold or reduce the word limit.

## What Ghostwriter can access

- **Nothing leaves this Mac.** Ghostwriter runs in the macOS sandbox without network access, so it cannot connect to the internet at all. Nothing you type is sent to us or anyone else, and none of it is used to train any model.
- **It suggests everywhere and learns only where you choose.** Saving what you write is limited to the apps you tick under **Your Writing**, unless you choose **Everywhere I write**.
- Everything it saves sits in one folder, `~/Library/Containers/local.keraliss.Ghostwriter/Data/Library/Application Support/Ghostwriter/`. Moving the app to the Bin leaves that folder behind, as with any Mac app. **Apps & Privacy → Delete Everything** removes your saved writing, statistics, phrases, notes about you and ignored words. The model file stays, because it holds nothing personal.
- The global listener starts after setup and permission checks. It passes timing and shortcut decisions to the app. It does not save a keystroke transcript. Pausing detaches the listener and field observer, cancels work and requests a model context reset.
- Every app is on by default, browsers included, until you switch it off. Any plain multi-line text area qualifies. Single-line fields, password fields, and fields or windows named after passwords, sign-in, payments, card numbers, verification codes, API keys or search are skipped. Terminals, code editors, password managers and System Settings are excluded entirely. Private browsing windows are skipped only when the window title says so.
- Electron and Chromium apps such as ChatGPT, Slack, Discord and Chrome hide their text boxes from Accessibility. Ghostwriter asks each one to show them the first time you switch to it. In Chrome and the ChatGPT app this uses the same switch VoiceOver uses, which can make some window managers move windows less smoothly.
- At a collapsed caret at the end of a permitted field, the reader requests at most 512 preceding UTF-16 units. It checks secure input, role, window metadata and direct keyboard layout. Marked text is checked where the host exposes it. Secret detection is heuristic. Avoid using completion in sensitive documents. Fixing a paragraph reads up to 3,000 units, only when you press its shortcut.
- Pasted or dictated bursts suppress live suggestions until the settling period passes and manual typing resumes. Personal phrases are explicitly saved, app-specific, unencrypted local JSON under `~/Library/Application Support/Ghostwriter/vocabulary.json`. Avoid putting secrets there. 
- **Your Writing** is on by default, but learns from no app until you tick one, at setup or on that page. You can also add the frontmost app from the menu bar with **Learn From This App**. When you send or leave a draft in a ticked app, what you typed is saved to `writing.json` in the same folder, readable only by your account and not encrypted. It keeps the newest 400 examples of up to 400 characters. Jumps of more than 24 characters, such as pastes and dictation, are left out, and so is anything the secret filter flags. Shorter pastes can get through. Spelling, grammar and swear words are cleaned up in the saved copy, because the model repeats what it reads. The model reads your notes and your newest examples, about 1,900 characters in total, before each suggestion. You can switch it off or delete examples on that page.
- **Text on screen** is on by default. In an app where Ghostwriter is on, it reads the text above the box, such as the message you are answering, through Accessibility. It takes no screenshot, skips text boxes and buttons, keeps at most 900 characters of ordinary sentences, and saves none of it.
- **Clipboard** is off by default. When on, text copied in the last ten minutes is used the same way, at most 400 characters. Entries that password managers mark as secret are skipped. Both switches are under **Apps & Privacy → Context**.
- **Statistics** counts suggestions and words per day in `usage.json` in the same folder. It holds numbers only, never text. Everything can be deleted on that page. The number beside the menu bar icon counts today's accepted suggestions, and **Settings → Menu bar** hides it.
- Live insertion uses the focused element’s selected-text attribute in native apps. Web text boxes get key events sent only to the verified app. It never retries a dispatched insertion automatically. If the echo cannot be confirmed, check your draft before recovering the suspended editor from the menu.

## Rebuild and test

Use Xcode with Swift 6, XcodeGen, CMake, Git, and Python 3.11+ for fetching weights. Run from the repository root. Only initial dependency and model downloads need network access.

```sh
zsh Scripts/runtime.zsh
python3 Scripts/fetch_models.py
zsh Scripts/test_offline.zsh
zsh Scripts/build.zsh Debug test
zsh Scripts/build.zsh Release build
```

To build and install the app:

```sh
zsh Scripts/install.zsh
```

The script signs with a self-signed identity kept in `.local/signing`, so macOS keeps the Accessibility permission across updates. Deleting that folder means granting it again.

`build.zsh` regenerates the Xcode project from `Ghostwriter/project.yml` and places builds under `.local/build/dd/Build/Products`. CompletionCore is compiled from the same source directory in Xcode and SwiftPM. The standalone script excludes the tests that need the Xcode app host. Set `TEST_RUNNER_GW_SNAPSHOTS` to a folder to save an image of every page. Debug offers a fixed provider. Fetch the Gemma weights with `python3 Scripts/fetch_models.py --include-gemma`.

Read the [release checks](Reports/release.md), [paced benchmark](Reports/benchmark.md), [app matrix](Reports/compatibility.csv) and [original code review](Reports/code-review.md) before retiring another completion tool.

If an app shows no suggestions, see why with the command below. It lists field types and reasons, never text.

```sh
log show --last 5m --style compact --predicate 'subsystem == "local.keraliss.Ghostwriter"'
```
