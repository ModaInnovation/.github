#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

output_dir="$MODA_OUTPUT_DIR"
key="$MODA_SIGNING_DIR/sparkle.ed25519"
version=$(plutil -extract CFBundleShortVersionString raw "$MODA_INFO_PLIST")
name="${MODA_APP_NAME}-${version}-arm64.dmg"
dmg="$output_dir/$name"
[[ -f "$key" && -f "$dmg" ]] || { echo "请检查更新签名密钥和安装包。" >&2; exit 1; }

sparkle=$(bash "$SCRIPT_DIR/sparkle.sh")
mount="$sparkle/volume"
cleanup() {
    if [[ -d "$mount/${MODA_APP_NAME}.app" ]]; then hdiutil detach -quiet "$mount" || return; fi
    rm -rf "$sparkle"
}
trap cleanup EXIT

hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$dmg"
app="$mount/${MODA_APP_NAME}.app"
codesign --verify --strict --deep "$app"
plist="$app/Contents/Info.plist"
for field in CFBundleVersion CFBundleShortVersionString CFBundleIdentifier SUPublicEDKey SUFeedURL; do
    [[ $(plutil -extract "$field" raw "$plist") == $(plutil -extract "$field" raw "$MODA_INFO_PLIST") ]] || exit 1
done
build=$(plutil -extract CFBundleVersion raw "$plist")
minimum=$(plutil -extract LSMinimumSystemVersion raw "$plist")
identifier=$(plutil -extract CFBundleIdentifier raw "$plist")
feed=$(plutil -extract SUFeedURL raw "$plist")
public_key=$(plutil -extract SUPublicEDKey raw "$plist")
hdiutil detach -quiet "$mount"

# 校验公私钥配对，避免发出旧版本无法验证的更新。
swift -e 'import Foundation
import CryptoKit
let seed = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: seed)!)
guard key.publicKey.rawRepresentation.base64EncodedString() == CommandLine.arguments[2] else { exit(1) }' "$key" "$public_key"

url="${feed%/latest/download/appcast.xml}/download/v$version/$name"
signer="$sparkle/bin/sign_update"
signature=$("$signer" -f "$key" -p "$dmg")
"$signer" --verify -f "$key" "$dmg" "$signature"
length=$(stat -f %z "$dmg")
xml="$sparkle/appcast.xml"
cat > "$xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>${MODA_APP_NAME}</title>
    <sparkle:bundleIdentifier>$identifier</sparkle:bundleIdentifier>
    <item>
      <title>${MODA_APP_NAME} $version</title>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$minimum</sparkle:minimumSystemVersion>
      <enclosure url="$url" length="$length" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
"$signer" -f "$key" "$xml"
"$signer" --verify -f "$key" "$xml"
mv "$xml" "$output_dir/appcast.xml"
echo "$output_dir/appcast.xml"
