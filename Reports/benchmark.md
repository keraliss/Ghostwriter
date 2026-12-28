# Ghostwriter 0.2.0 benchmark

22 December 2026 · Apple M5 MacBook Air · 16 GB · macOS 27.3 · Qwen3 0.6B Base Q4_K_M

## Paced replay

[Scripts/Replay.swift](../Scripts/Replay.swift) ran all 40 held-out cases from `Fixtures/eval_120.jsonl` through the production model, Swift reducer, segmenter and acceptance reservations. The script verified the model digest, used a 35 ms debounce and a 70 WPM target pace, and ignored frames after the next decision deadline. Metal could not create a command queue in this environment, so the engine used its CPU path. The model was loaded before measurement.

| Measure | Result |
| --- | ---: |
| Reference keystrokes counted by Swift Character | 567 |
| Assisted keystrokes including accept actions | 481 |
| Keys saved | 86 (15.17%) |
| Accept actions | 24 |
| Drafts with at least one acceptance | 20 / 40 |
| Steps with an available suggestion | 439 / 481 |
| Median time to available suggestion | 62.06 ms |
| 95th percentile, nearest rank | 84.93 ms |

[Case results](heldout-70.csv) and [step timing](heldout-70-steps.csv) contain fixture IDs and counts. Timing includes reused suggestions and remaining words after a commit. Blank timing means no offer. The script sleeps until the target interval when work finishes early. Generation can overrun that interval. Each step chooses the whole suggestion or next word only if it matches the known target and saves a key. Otherwise the script types a character. Exact final text is a replay invariant. Human decisions, repairs, XPC delivery, window rendering, keyboard capture and Accessibility are outside this measurement.

The separate unpaced Objective-C++ engine probe saved 87 of 567 keys and observed 20.16 ms median and 44.80 ms p95 to its first qualifying frame. That probe uses a simpler filter and waits for decoding. Prefer the paced replay when comparing code changes. Neither test establishes a win over Cotypist.

## Reproduce

```sh
zsh Scripts/replay.zsh --pace 70 --cases Fixtures/eval_120.jsonl --exclude none --out .local/results/heldout-70
zsh Scripts/run_benchmark.zsh qwen heldout
```

The figures above come from 0.2.0. The 0.2.0 replay script stops on current code, because the word shortcut now inserts attached punctuation. `zsh Scripts/replay.zsh --help` lists the options: any model file, any case file, per-category results with a 95% interval, and an unpaced mode that gave the same result as 70 WPM on the 40 cases. The replay now puts the same opening text before the draft as a new user gets. The scripts expect the installed model. Set `MODEL_PATH="$PWD/.local/models/qwen.gguf"` in the environment to use a staged copy. CSV files are written under `.local/results`. Historical 0.1.0 reports under `archive` contain superseded UTF-16 counts and unsupported safety conclusions.
