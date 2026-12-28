#!/bin/zsh
# Builds and runs the replay benchmark. Arguments go to the replay binary, see --help.
# Example: zsh Scripts/replay.zsh --pace 70 --out .local/results/heldout-70
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p .local/build/bench .local/results
engine=Ghostwriter/InferenceService/GWEngine
out=.local/build/bench
xcrun clang++ -std=c++17 -O2 -arch arm64 -mmacosx-version-min=14.4 -fobjc-arc \
  -I .local/src/llama.cpp/include -I .local/src/llama.cpp/ggml/include \
  -c "$engine.mm" -o "$out/engine.o"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos14.4 -module-cache-path "$out/modules" \
  -import-objc-header "$engine.h" Scripts/Replay.swift Ghostwriter/Shared/InferenceProtocol.swift \
  Packages/CompletionCore/Sources/CompletionCore/*.swift "$out/engine.o" \
  -L .local/build/llama -lGWInference -lc++ -framework Accelerate -framework Metal -framework MetalKit \
  -Xlinker -ObjC -o "$out/replay"
"$out/replay" --model "${MODEL_PATH:-$HOME/Library/Application Support/Ghostwriter/Models/qwen.gguf}" "$@"
