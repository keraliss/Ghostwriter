# Ghostwriter 0.3.0

22 December 2026 · macOS 14.4+ · arm64 · build 3 · signed with a local identity

[Setup](../README.md) · [Previous release](archive/0.2.0-release.md) · [Replay](benchmark.md)

## Changes

- TextEdit was always rejected in 0.1.0 and 0.2.0. AppKit text areas do not expose `AXEnabled`, and the reader treated the missing attribute as disabled. A missing attribute now counts as enabled. An explicit false or a failed query still blocks the field.
- Marked text is read from `AXTextInputMarkedRange`, the attribute AppKit exposes, before `AXMarkedTextRange`.
- The app opens a window with setup steps, a practice editor and all settings. The practice editor says why a suggestion is missing. Granting Accessibility is noticed without a manual recheck.
- A second copy hands over to the running one and quits.
- Choice of Gemma 4 E2B or Qwen3 0.6B in Settings.
- Web text boxes, such as the one in Levity, are supported. Text is inserted with key events sent to the verified app.
- `Scripts/install.zsh` signs with a stable local identity, so the Accessibility permission survives updates.
- Suggestions use the font size the app reports. The width of the text on screen corrects it for page zoom, or supplies the size if none is reported. Before, the size was guessed from the caret height, which drew 15.6 points beside 13.5 point text in Levity.
- **Your Writing** saves finished drafts on this Mac and places the newest ones before the draft as examples. It also holds a short note about the writer, which can be copied from Cotypist.
- A space at the end of the draft no longer confuses the model. The space was sent as its own token, which these models rarely see, and they answered with `<code>` or a number. It now belongs to the next word.
- Code and markup characters are not suggested unless the draft already contains them.
- Tab inserts the punctuation attached to a word. A single closing mark can be suggested on its own.
- Misspelled words get a correction below the word. Option plus the key above Tab proofreads the paragraph.
- Saved examples are proofread first and start at a sentence. Before, long ones were cut in the middle of a word.
- The text above the box, such as the message being answered, is placed before the draft. It is read through Accessibility, without screenshots. Recently copied text can be added too and is off by default.
- **Statistics** shows words and suggestions per day, counted by Ghostwriter only.
- After setup the app starts in the menu bar without a window or Dock icon. The ghost is faded while suggestions are off.
- Redesigned window: serif headlines, colours from the app icon, a drawing of the shortcut keys, model cards that show memory use, and one switch for suggestions on every page.
- The menu bar icon shows how many suggestions were accepted today.
- New app and menu bar icon, drawn by `Scripts/DrawIcon.swift`.

## Verification

| Check | Result |
| --- | --- |
| CompletionCore via SwiftPM | 35 tests passed |
| Standalone app integration suite | 27 tests passed |
| Hosted Debug suite, including both models over XPC | 42 tests passed |
| Practice suggestion and Tab insertion with Qwen, Debug and Release | Passed. The Release test build had the hardened runtime off so the test bundle could load |
| Accessibility reader on a real `NSTextView` | Passed. Fails with `notEditable` when the fix is reverted |
| Second copy hands over | Passed |
| Live suggestions in Levity | Shown. Accepting one there is not confirmed |
| Replacing text in Levity (corrections) | Not confirmed. Typing over a selection works in a test web view |
| Text above the box in Levity and Muse | Read in 11 to 27 ms, 690 to 890 characters kept |
| Live completion in TextEdit and other chat apps | Not tested |

## Space fix and opening text

36 invented chat messages in `Fixtures/chat_36.jsonl`, typing saved.

| Version | Gemma | Qwen |
| --- | --- | --- |
| Before the space fix | 28.6% | 26.7% |
| Space fix, same background text | 50.4% | 45.9% |
| Space fix, new opening, notes, starters and corrected samples | 51.5% | 47.6% |

## Does the text on screen help?

20 invented replies in `Fixtures/context_20.jsonl`, typing saved. "Unrelated" gives each reply the message of another case. With so few cases, differences of a few points mean little.

| Text on screen | Gemma | Qwen |
| --- | --- | --- |
| Not used | 37.1% | 32.5% |
| After the writing samples (installed) | 60.7% | 59.1% |
| Same place, unrelated | 39.0% | 33.0% |
| With the labels "Message received" and "Reply" | 64.0% | 58.1% |
| Before the writing samples | 55.5% | 51.4% |

The labels are not used, because they would be wrong in a document.

## Would a better prompt help?

Eight layouts were compared on the 56 older cases with Qwen. They ranged from 56.6% to 59.1% on replies and from 43.7% to 46.1% on plain messages. The best one, detailed instructions, labelled examples, then "Message received" and "Reply", was checked on 30 new replies and 16 new plain messages in `Fixtures/reply_46.jsonl`. Typing saved:

| Layout | Qwen, replies | Qwen, plain | Gemma, replies | Gemma, plain |
| --- | --- | --- | --- | --- |
| Installed | 55.9% | 47.3% | 59.8% | 53.1% |
| Instructions and labels | 56.5% | 46.0% | 61.7% | 51.6% |

The layout stays as it is. The Gemma rows use the wider word search below.

For a half-typed word, the engine now looks through the whole vocabulary for a token that fits. Before, it stopped at the 192 likeliest. Qwen needed 2,328 keys instead of 2,352 over all 102 cases, and no set got worse.

## Does background text help?

Measured before the space fix.

40 held-out cases per run. The samples share no groups with them. The cases are synthetic, so this shows that the method works, not how well it fits one person.

| Text before the draft | Gemma, typing saved | Gemma, coverage | Qwen, typing saved | Qwen, coverage |
| --- | --- | --- | --- | --- |
| None | 19.4% | 89.5% | 14.8% | 90.1% |
| Instructions only | 18.3% | 87.9% | 13.6% | 90.4% |
| Writing samples | 25.4% | 80.6% | 16.8% | 68.4% |
| Both | 24.5% | 80.4% | 17.5% | 72.0% |

Samples help. Instructions alone do not, because these are base models that continue text and do not follow orders. With samples, suggestions appear less often.

The live checklist in [the previous release notes](archive/0.2.0-release.md) still applies.
