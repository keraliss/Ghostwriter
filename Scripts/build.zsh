#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
(cd Ghostwriter && xcodegen generate)
swift test --package-path Packages/CompletionCore
xcodebuild -project Ghostwriter/Ghostwriter.xcodeproj \
  -scheme Ghostwriter -configuration "${1:-Debug}" \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$PWD/.local/build/dd" "${2:-test}"
