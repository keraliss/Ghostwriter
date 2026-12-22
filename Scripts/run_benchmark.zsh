#!/bin/zsh
set -euo pipefail

cd "${0:A:h:h}"
mkdir -p .local/build/bench .local/results

xcrun clang++ -std=c++17 -O2 -arch arm64 -mmacosx-version-min=14.4 -fobjc-arc \
  -I "$PWD/.local/src/llama.cpp/include" \
  -I "$PWD/.local/src/llama.cpp/ggml/include" \
  -I "$PWD/Ghostwriter/InferenceService" \
  Scripts/bench_engine.mm \
  Ghostwriter/InferenceService/GWEngine.mm \
  -L "$PWD/.local/build/llama" -lGWInference \
  -framework Foundation -framework Accelerate -framework Metal -framework MetalKit \
  -Wl,-ObjC -o .local/build/bench/bench_engine

model=${1:-qwen}
split=${2:-heldout}
[[ "$model" == "qwen" || "$model" == "gemma" ]] || exit 2
[[ "$split" == "tune" || "$split" == "heldout" ]] || exit 2
weights="${MODEL_PATH:-$HOME/Library/Application Support/Ghostwriter/Models/$model.gguf}"
expected=$(plutil -extract sha256 raw "Config/$model.lock.json")
[[ "$(shasum -a 256 "$weights" | cut -d ' ' -f 1)" == "$expected" ]] || {
  echo "Missing or unverified model" >&2
  exit 1
}
.local/build/bench/bench_engine "$model" "$weights" Fixtures/eval_120.jsonl "$split" \
  ".local/results/engine-$split-$model.csv" ".local/results/engine-$split-$model-lat.csv" 0
