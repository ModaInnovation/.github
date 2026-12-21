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
r2_base="${MODA_R2_PUBLIC_BASE_URL:-${R2_PUBLIC_BASE_URL:-https://dl.modainnovation.com}}"
r2_base="${r2_base%/}"
if [[ ! "$r2_base" =~ ^https://[^[:space:]]+$ ]]; then
    echo "无效的 R2 公网基址（必须以 https:// 开头）：$r2_base" >&2
    exit 1
fi
r2_slug="${MODA_R2_APP_SLUG:-${R2_APP_SLUG:-}}"
if [[ -z "$r2_slug" ]]; then
    repo_source="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
    if [[ -n "$repo_source" ]]; then
        r2_slug="${repo_source#*/}"
    else
        r2_slug="$MODA_APP_SLUG"
    fi
fi
r2_slug=$(printf '%s' "$r2_slug" | tr '[:upper:]' '[:lower:]')
if [[ ! "$r2_slug" =~ ^[a-z0-9][a-z0-9._-]*$ || "$r2_slug" == *".."* ]]; then
    echo "无效的 R2 应用 slug：$r2_slug" >&2
    exit 1
fi
encoded_name=$(jq -rn --arg s "$name" '$s | @uri')
r2_url="${r2_base}/${r2_slug}/v${version}/${encoded_name}"

signer="$sparkle/bin/sign_update"
signature=$("$signer" -f "$key" -p "$dmg")
"$signer" --verify -f "$key" "$dmg" "$signature"
length=$(stat -f %z "$dmg")

write_and_sign_appcast() {
    local enclosure_url=$1 xml_path=$2 dest_path=$3
    cat > "$xml_path" <<XML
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
      <enclosure url="$enclosure_url" length="$length" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
    "$signer" -f "$key" "$xml_path"
    "$signer" --verify -f "$key" "$xml_path"
    mv "$xml_path" "$dest_path"
}

write_and_sign_appcast "$url" "$sparkle/appcast.xml" "$output_dir/appcast.xml"
write_and_sign_appcast "$r2_url" "$sparkle/appcast-r2.xml" "$output_dir/appcast-r2.xml"
echo "$output_dir/appcast.xml"
