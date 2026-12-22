#!/bin/zsh
# Build Release, sign it with a local identity and replace /Applications/Ghostwriter.app.
# macOS ties the Accessibility permission to the signature. An ad-hoc signature changes with
# every build, so the permission would be lost each time. This identity stays the same.
set -euo pipefail
cd "${0:A:h:h}"
app=/Applications/Ghostwriter.app
built=$PWD/.local/build/release/Build/Products/Release/Ghostwriter.app
keys=$PWD/.local/signing
chain=$keys/ghostwriter.keychain-db

if [[ ! -f $chain ]]; then
  mkdir -p "$keys"; chmod 700 "$keys"
  (umask 077; openssl rand -hex 24 > "$keys/password")
  pass=$(<"$keys/password")
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=Ghostwriter Local" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$keys/key.pem" -out "$keys/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$keys/key.pem" -in "$keys/cert.pem" -out "$keys/id.p12" -passout "pass:$pass"
  security create-keychain -p "$pass" "$chain"
  security set-keychain-settings "$chain"
  security import "$keys/id.p12" -k "$chain" -P "$pass" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple: -s -k "$pass" "$chain" >/dev/null
  rm -f "$keys/key.pem" "$keys/id.p12"
fi
security unlock-keychain -p "$(<"$keys/password")" "$chain"
identity=$(openssl x509 -in "$keys/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')

[[ ${1:-} == --no-build ]] || {
  (cd Ghostwriter && xcodegen generate >/dev/null)
  xcodebuild -project Ghostwriter/Ghostwriter.xcodeproj -scheme Ghostwriter -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath .local/build/release -quiet build
}

stage=$(mktemp -d "${TMPDIR:-/tmp}/ghostwriter-install.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
ditto "$built" "$stage/Ghostwriter.app"
sign=(codesign --force --options runtime --timestamp=none --preserve-metadata=entitlements,identifier --keychain "$chain" --sign "$identity")
$sign "$stage/Ghostwriter.app/Contents/XPCServices/InferenceService.xpc"
$sign "$stage/Ghostwriter.app"
codesign --verify --deep --strict "$stage/Ghostwriter.app"

pkill -TERM -f "^$app/Contents/MacOS/Ghostwriter" || true
for _ in {1..20}; do pgrep -f "^$app/Contents/MacOS/Ghostwriter" >/dev/null || break; sleep 0.2; done
[[ ! -e $app ]] || trash "$app"
ditto "$stage/Ghostwriter.app" "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$built" 2>/dev/null || true
codesign -d -r- "$app" 2>&1 | grep designated
echo "Installed $app"
