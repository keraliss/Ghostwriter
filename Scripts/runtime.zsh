#!/bin/zsh
set -euo pipefail
src="$PWD/.local/src/llama.cpp"
out="$PWD/.local/build/llama"
rev=620d2225cc436ab0b001e3200e590e3b286ef9ab
if [[ ! -d "$src/.git" ]]; then
  git clone --branch v0.7.0 --depth 1 \
    https://github.com/ggml-org/llama.cpp.git "$src"
fi
[[ "$(git -C "$src" rev-parse HEAD)" == "$rev" ]] || { echo "Revision mismatch"; exit 1; }
[[ -z "$(git -C "$src" status --porcelain)" ]] || { echo "Dirty llama.cpp checkout"; exit 1; }
cmake -S "$src" -B "$out" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.4 \
  -DBUILD_SHARED_LIBS=OFF -DGGML_BACKEND_DL=OFF -DGGML_NATIVE=OFF \
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_BLAS=ON \
  -DGGML_OPENMP=OFF -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=OFF
cmake --build "$out" --target llama --parallel 4
setopt nullglob
libs=("$out"/**/libllama.a "$out"/**/libggml*.a)
printf '%s\n' "${libs[@]}"
xcrun libtool -static -o "$out/libGWInference.a" "${libs[@]}"
xcrun lipo -info "$out/libGWInference.a"
xcrun nm -gU "$out/libGWInference.a" | grep -E \
  '_(llama_decode|llama_model_load_from_file|ggml_backend_metal_init)$'
