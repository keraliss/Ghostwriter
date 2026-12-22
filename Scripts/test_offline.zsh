#!/bin/zsh
# Run on macOS without an Xcode test host or Accessibility permission.
set -euo pipefail
cd "${0:A:h:h}"
swift test --package-path Packages/CompletionCore "$@"

# A standalone package includes the production integration code, excluding
# the app entry point. Only the two tests requiring embedded XPC are skipped.
work=$(mktemp -d "${TMPDIR:-/tmp}/ghostwriter-tests.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Ghostwriter/Ghostwriter/App"
cp -R Fixtures "$work/"
cp -R Ghostwriter/{GhostwriterTests,Shared} "$work/Ghostwriter/"
rm "$work/Ghostwriter/GhostwriterTests/DashboardTests.swift"
cp -R Ghostwriter/Ghostwriter/MacIntegration "$work/Ghostwriter/Ghostwriter/"
cp Ghostwriter/Ghostwriter/App/{SettingsStore,XPCInferenceProvider}.swift "$work/Ghostwriter/Ghostwriter/App/"
ln -s "$PWD/Packages" "$work/Packages"
cat > "$work/Package.swift" <<'EOF'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OfflineChecks", platforms: [.macOS("14.4")],
    dependencies: [.package(path: "Packages/CompletionCore")],
    targets: [
        .target(name: "Ghostwriter", dependencies: ["CompletionCore"], path: "Ghostwriter",
                exclude: ["GhostwriterTests"], sources: ["Ghostwriter", "Shared"]),
        .testTarget(name: "AppTests", dependencies: ["Ghostwriter", "CompletionCore"],
                    path: "Ghostwriter/GhostwriterTests")
    ])
EOF
swift test --package-path "$work" --skip 'xpcFakeStreamAndCancel|xpcRealQwenMetalCompletion' "$@"
